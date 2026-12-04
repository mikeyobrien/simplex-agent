const std = @import("std");
const oauth = @import("chatgpt_oauth.zig");
const openai_compat = @import("openai_compat.zig");
const provider_mod = @import("provider.zig");

const ChatProvider = provider_mod.ChatProvider;
const ChatRequest = provider_mod.ChatRequest;
const ChatResponse = provider_mod.ChatResponse;
const Message = provider_mod.Message;
const StreamSink = provider_mod.StreamSink;

pub const default_endpoint = "https://chatgpt.com/backend-api/codex/responses";
pub const default_model = "gpt-5.3-codex";
pub const default_instructions = "You are a helpful assistant.";

pub const Config = struct {
    endpoint: []const u8 = default_endpoint,
    model: []const u8 = default_model,
    oauth_config: oauth.OAuthConfig = .{},
    auth_path: ?[]const u8 = null,
};

pub const ChatGptProvider = struct {
    allocator: std.mem.Allocator,
    config: Config,
    creds: oauth.Credentials,
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator, config: Config, creds: oauth.Credentials) ChatGptProvider {
        return .{
            .allocator = allocator,
            .config = config,
            .creds = creds,
        };
    }

    pub fn deinit(self: *ChatGptProvider) void {
        self.creds.deinit(self.allocator);
    }

    pub fn chatProvider(self: *ChatGptProvider) ChatProvider {
        return .{
            .ptr = self,
            .vtable = &.{
                .complete = completeErased,
            },
        };
    }

    pub fn complete(
        self: *ChatGptProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        var active_creds = try self.acquireValidCredentials(allocator, io, false);
        defer active_creds.deinit(allocator);

        return self.executeRequest(allocator, io, active_creds, request) catch |err| switch (err) {
            error.Unauthorized => {
                var refreshed = try self.acquireValidCredentials(allocator, io, true);
                defer refreshed.deinit(allocator);
                return self.executeRequest(allocator, io, refreshed, request);
            },
            else => return err,
        };
    }

    fn acquireValidCredentials(
        self: *ChatGptProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        force_refresh: bool,
    ) ChatProvider.Error!oauth.Credentials {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
        if (force_refresh or self.creds.isExpired(now_ms, oauth.refresh_leeway_ms)) {
            const refreshed = oauth.refreshCredentials(
                self.allocator,
                io,
                self.config.oauth_config,
                self.creds,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unauthorized => return error.Unauthorized,
                else => return error.Unavailable,
            };
            self.creds.deinit(self.allocator);
            self.creds = refreshed;

            if (self.config.auth_path) |path| {
                oauth.saveCredentials(self.allocator, io, path, self.creds) catch {};
            }
        }

        return self.creds.clone(allocator);
    }

    fn executeRequest(
        self: *const ChatGptProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        creds: oauth.Credentials,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        const uri = std.Uri.parse(self.config.endpoint) catch return error.InvalidResponse;
        const body = try encodeResponsesRequest(allocator, self.config.model, request);
        defer allocator.free(body);

        const bearer = try std.fmt.allocPrint(allocator, "Bearer {s}", .{creds.access_token});
        defer allocator.free(bearer);

        var extra_headers_buf: [4]std.http.Header = undefined;
        var extra_len: usize = 0;
        extra_headers_buf[extra_len] = .{ .name = "accept", .value = "text/event-stream" };
        extra_len += 1;
        extra_headers_buf[extra_len] = .{ .name = "openai-beta", .value = "responses=experimental" };
        extra_len += 1;
        extra_headers_buf[extra_len] = .{ .name = "originator", .value = self.config.oauth_config.originator };
        extra_len += 1;
        if (creds.account_id) |account_id| {
            if (account_id.len > 0) {
                extra_headers_buf[extra_len] = .{ .name = "chatgpt-account-id", .value = account_id };
                extra_len += 1;
            }
        }

        var client: std.http.Client = .{
            .allocator = allocator,
            .io = io,
        };
        defer client.deinit();

        const started_at = std.Io.Clock.awake.now(io);
        var req = client.request(.POST, uri, .{
            .redirect_behavior = .init(3),
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = .{ .override = bearer },
            },
            .extra_headers = extra_headers_buf[0..extra_len],
        }) catch |err| return mapRequestError(err);
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = body.len };
        var body_writer = req.sendBodyUnflushed(&.{}) catch return error.Unavailable;
        body_writer.writer.writeAll(body) catch return error.Unavailable;
        body_writer.end() catch return error.Unavailable;
        if (req.connection) |conn| {
            conn.flush() catch return error.Unavailable;
        }

        var redirect_buf: [4096]u8 = undefined;
        var http_response = req.receiveHead(&redirect_buf) catch |err| return mapReceiveHeadError(err);
        try openai_compat.mapHttpStatus(http_response.head.status);

        const decompress_buffer: []u8 = switch (http_response.head.content_encoding) {
            .identity => &.{},
            .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.InvalidResponse,
        };
        defer if (decompress_buffer.len > 0) allocator.free(decompress_buffer);

        var transfer_buffer: [256]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = http_response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

        var sse = ResponsesSseAccumulator.init(allocator);
        defer sse.deinit();

        var line_buf: std.Io.Writer.Allocating = .init(allocator);
        defer line_buf.deinit();

        while (true) {
            line_buf.clearRetainingCapacity();
            _ = reader.streamDelimiterEnding(&line_buf.writer, '\n') catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => return error.Unavailable,
            };
            const hit_delimiter = reader.seek < reader.end;
            if (hit_delimiter) reader.toss(1);

            const line = std.mem.trimEnd(u8, line_buf.written(), "\r");
            if (line.len > 0) {
                const status = try sse.feedLine(line, request.stream_sink);
                if (status == .done) break;
            }
            if (!hit_delimiter) break;
        }

        var response = try sse.toResponse(allocator, self.config.model);
        const elapsed_ms_signed = started_at.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        response.duration_ms = if (elapsed_ms_signed > 0) @intCast(elapsed_ms_signed) else 0;
        return response;
    }

    fn completeErased(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        const self: *ChatGptProvider = @ptrCast(@alignCast(ptr));
        return self.complete(allocator, io, request);
    }
};

const WireInputContent = struct {
    type: []const u8,
    text: []const u8,
};

const WireInputItem = struct {
    type: []const u8 = "message",
    role: []const u8,
    content: []const WireInputContent,
};

const WireResponsesRequest = struct {
    model: []const u8,
    instructions: []const u8,
    input: []const WireInputItem,
    store: bool = false,
    stream: bool = true,
};

pub fn encodeResponsesRequest(
    allocator: std.mem.Allocator,
    model: []const u8,
    request: ChatRequest,
) error{OutOfMemory}![]u8 {
    var instructions_buf: std.ArrayList(u8) = .empty;
    defer instructions_buf.deinit(allocator);

    var input_count: usize = 0;
    for (request.messages) |message| {
        if (message.role == .system) {
            if (instructions_buf.items.len > 0) try instructions_buf.appendSlice(allocator, "\n\n");
            try instructions_buf.appendSlice(allocator, message.content);
        } else {
            input_count += 1;
        }
    }

    const content_items = try allocator.alloc(WireInputContent, input_count);
    defer allocator.free(content_items);
    const input_items = try allocator.alloc(WireInputItem, input_count);
    defer allocator.free(input_items);

    var idx: usize = 0;
    for (request.messages) |message| {
        if (message.role == .system) continue;
        content_items[idx] = .{
            .type = if (message.role == .assistant) "output_text" else "input_text",
            .text = message.content,
        };
        input_items[idx] = .{
            .role = message.role.wireName(),
            .content = content_items[idx .. idx + 1],
        };
        idx += 1;
    }

    const instructions = if (instructions_buf.items.len > 0)
        instructions_buf.items
    else
        default_instructions;

    return std.json.Stringify.valueAlloc(allocator, WireResponsesRequest{
        .model = model,
        .instructions = instructions,
        .input = input_items,
    }, .{});
}

const SseStatus = enum {
    more,
    done,
};

pub const ResponsesSseAccumulator = struct {
    allocator: std.mem.Allocator,
    model: ?[]u8 = null,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    usage: provider_mod.Usage = .{},
    saw_event: bool = false,

    pub fn init(allocator: std.mem.Allocator) ResponsesSseAccumulator {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ResponsesSseAccumulator) void {
        if (self.model) |model| self.allocator.free(model);
        self.text.deinit(self.allocator);
        self.reasoning.deinit(self.allocator);
    }

    pub fn feedLine(
        self: *ResponsesSseAccumulator,
        line: []const u8,
        sink: ?StreamSink,
    ) ChatProvider.Error!SseStatus {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len == 0 or trimmed[0] == ':') return .more;
        if (!std.mem.startsWith(u8, trimmed, "data:")) return .more;

        const payload = std.mem.trim(u8, trimmed["data:".len..], " \t");
        if (payload.len == 0) return .more;
        if (std.mem.eql(u8, payload, "[DONE]")) return .done;

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        defer parsed.deinit();

        if (parsed.value != .object) return error.InvalidResponse;
        const root = parsed.value.object;
        const event_type = getString(root, "type") orelse return .more;
        self.saw_event = true;

        if (std.mem.eql(u8, event_type, "response.output_text.delta")) {
            if (getString(root, "delta")) |delta| {
                if (delta.len > 0) {
                    try self.text.appendSlice(self.allocator, delta);
                    if (sink) |active_sink| {
                        if (!active_sink.emit(delta)) return error.Cancelled;
                    }
                }
            }
            return .more;
        }

        if (std.mem.eql(u8, event_type, "response.reasoning_summary_text.delta")) {
            if (getString(root, "delta")) |delta| {
                if (delta.len > 0) {
                    try self.reasoning.appendSlice(self.allocator, delta);
                }
            }
            return .more;
        }

        if (std.mem.eql(u8, event_type, "response.failed") or std.mem.eql(u8, event_type, "error")) {
            return error.Unavailable;
        }

        if (std.mem.eql(u8, event_type, "response.completed") or std.mem.eql(u8, event_type, "response.done")) {
            if (root.get("response")) |resp_val| {
                if (resp_val == .object) {
                    try self.extractCompletedResponse(resp_val.object, sink);
                }
            }
            return .done;
        }

        return .more;
    }

    fn extractCompletedResponse(
        self: *ResponsesSseAccumulator,
        resp: std.json.ObjectMap,
        sink: ?StreamSink,
    ) ChatProvider.Error!void {
        if (self.model == null) {
            if (getString(resp, "model")) |model| {
                if (model.len > 0) self.model = try self.allocator.dupe(u8, model);
            }
        }

        if (resp.get("usage")) |usage_val| {
            if (usage_val == .object) {
                const u = usage_val.object;
                self.usage.prompt_tokens = getU64(u, "input_tokens");
                self.usage.completion_tokens = getU64(u, "output_tokens");
                if (u.get("output_tokens_details")) |details_val| {
                    if (details_val == .object) {
                        self.usage.reasoning_tokens = getU64(details_val.object, "reasoning_tokens");
                    }
                }
            }
        }

        if (self.text.items.len == 0) {
            if (resp.get("output")) |output_val| {
                if (output_val == .array) {
                    for (output_val.array.items) |item| {
                        if (item != .object) continue;
                        const content_val = item.object.get("content") orelse continue;
                        if (content_val != .array) continue;
                        for (content_val.array.items) |part| {
                            if (part != .object) continue;
                            const part_text = getString(part.object, "text") orelse continue;
                            if (part_text.len > 0) {
                                try self.text.appendSlice(self.allocator, part_text);
                                if (sink) |active_sink| {
                                    if (!active_sink.emit(part_text)) return error.Cancelled;
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    pub fn toResponse(
        self: *ResponsesSseAccumulator,
        allocator: std.mem.Allocator,
        fallback_model: []const u8,
    ) ChatProvider.Error!ChatResponse {
        if (!self.saw_event) return error.InvalidResponse;

        const model_name = self.model orelse fallback_model;
        const owned_model = try allocator.dupe(u8, model_name);
        errdefer allocator.free(owned_model);
        const owned_text = try allocator.dupe(u8, self.text.items);
        errdefer allocator.free(owned_text);

        const trimmed_reasoning = std.mem.trim(u8, self.reasoning.items, " \t\r\n");
        const owned_reasoning = if (trimmed_reasoning.len > 0)
            try allocator.dupe(u8, trimmed_reasoning)
        else
            null;

        return .{
            .model = owned_model,
            .text = owned_text,
            .reasoning = owned_reasoning,
            .usage = self.usage,
        };
    }
};

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    if (val != .string) return null;
    return val.string;
}

fn getU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const val = obj.get(key) orelse return null;
    if (val != .integer or val.integer < 0) return null;
    return @intCast(val.integer);
}

fn mapRequestError(err: std.http.Client.RequestError) ChatProvider.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Cancelled,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        => error.InvalidResponse,
        else => error.Unavailable,
    };
}

fn mapReceiveHeadError(err: std.http.Client.Request.ReceiveHeadError) ChatProvider.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Cancelled,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        => error.InvalidResponse,
        else => error.Unavailable,
    };
}

test "encodes ChatGPT Responses API request with instructions, message input roles, store=false, and stream=true" {
    const allocator = std.testing.allocator;
    const messages = [_]Message{
        .{ .role = .system, .content = "Be concise." },
        .{ .role = .user, .content = "hello" },
        .{ .role = .assistant, .content = "hi there" },
        .{ .role = .user, .content = "explain" },
    };

    const encoded = try encodeResponsesRequest(allocator, "gpt-5.3-codex", .{ .messages = &messages });
    defer allocator.free(encoded);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    try std.testing.expectEqualStrings("gpt-5.3-codex", root.get("model").?.string);
    try std.testing.expectEqualStrings("Be concise.", root.get("instructions").?.string);
    try std.testing.expectEqual(false, root.get("store").?.bool);
    try std.testing.expectEqual(true, root.get("stream").?.bool);

    const input = root.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), input.len);
    try std.testing.expectEqualStrings("user", input[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("input_text", input[0].object.get("content").?.array.items[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("assistant", input[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("output_text", input[1].object.get("content").?.array.items[0].object.get("type").?.string);
}

test "parses ChatGPT Responses SSE deltas, reasoning, usage, and propagates sink cancellation" {
    const allocator = std.testing.allocator;
    const Collector = struct {
        allocator: std.mem.Allocator,
        out: std.ArrayList(u8) = .empty,

        fn onDelta(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.out.appendSlice(self.allocator, chunk) catch return false;
            return true;
        }
    };

    var collector = Collector{ .allocator = allocator };
    defer collector.out.deinit(allocator);

    var sse = ResponsesSseAccumulator.init(allocator);
    defer sse.deinit();

    const lines = [_][]const u8{
        "event: response.reasoning_summary_text.delta",
        "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"thinking\"}",
        "event: response.output_text.delta",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Block one.\\n\\n\"}",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Block two.\"}",
        "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-5.3-codex\",\"usage\":{\"input_tokens\":12,\"output_tokens\":20,\"output_tokens_details\":{\"reasoning_tokens\":5}}}}",
    };

    for (lines) |line| {
        const status = try sse.feedLine(line, .{ .ctx = &collector, .onDelta = Collector.onDelta });
        if (status == .done) break;
    }

    const response = try sse.toResponse(allocator, "fallback");
    defer response.deinit(allocator);

    try std.testing.expectEqualStrings("gpt-5.3-codex", response.model);
    try std.testing.expectEqualStrings("Block one.\n\nBlock two.", response.text);
    try std.testing.expectEqualStrings("Block one.\n\nBlock two.", collector.out.items);
    try std.testing.expectEqualStrings("thinking", response.reasoning.?);
    try std.testing.expectEqual(@as(?u64, 12), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(?u64, 20), response.usage.completion_tokens);
    try std.testing.expectEqual(@as(?u64, 5), response.usage.reasoning_tokens);
}

test "refreshes expired OAuth token on 401 and sends ChatGPT-Account-Id header to Responses endpoint" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const StubBackend = struct {
        server: std.Io.net.Server,
        io: std.Io,
        seen_account_id: [64]u8 = undefined,
        seen_account_id_len: usize = 0,
        seen_retry_auth: [64]u8 = undefined,
        seen_retry_auth_len: usize = 0,

        fn serveThree(self: *@This()) void {
            self.handleRequest(0);
            self.handleRequest(1);
            self.handleRequest(2);
        }

        fn handleRequest(self: *@This(), step: usize) void {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);

            var read_buf: [4096]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var net_reader = stream.reader(self.io, &read_buf);
            var net_writer = stream.writer(self.io, &write_buf);
            var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);

            var req = http_server.receiveHead() catch return;
            var headers = req.iterateHeaders();
            while (headers.next()) |header| {
                if (step == 2 and std.ascii.eqlIgnoreCase(header.name, "chatgpt-account-id")) {
                    self.seen_account_id_len = @min(header.value.len, self.seen_account_id.len);
                    @memcpy(self.seen_account_id[0..self.seen_account_id_len], header.value[0..self.seen_account_id_len]);
                }
                if (step == 2 and std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                    self.seen_retry_auth_len = @min(header.value.len, self.seen_retry_auth.len);
                    @memcpy(self.seen_retry_auth[0..self.seen_retry_auth_len], header.value[0..self.seen_retry_auth_len]);
                }
            }

            var body_buf: [1024]u8 = undefined;
            const body_reader = req.readerExpectNone(&body_buf);
            _ = body_reader.discardRemaining() catch {};

            if (step == 0) {
                req.respond("{\"error\":\"expired\"}", .{
                    .status = .unauthorized,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                }) catch {};
            } else if (step == 1) {
                req.respond("{\"access_token\":\"fresh_tok\",\"refresh_token\":\"rt_2\",\"expires_in\":3600}", .{
                    .status = .ok,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                }) catch {};
            } else {
                const sse_reply =
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Refreshed reply.\"}\n\n" ++
                    "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-5.3-codex\"}}\n\n";
                req.respond(sse_reply, .{
                    .status = .ok,
                    .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
                }) catch {};
            }
        }
    };

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var stub = StubBackend{
        .server = try addr.listen(io, .{ .reuse_address = true }),
        .io = io,
    };
    defer stub.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, StubBackend.serveThree, .{&stub});

    const port = stub.server.socket.address.getPort();
    var endpoint_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "http://127.0.0.1:{d}/responses", .{port});
    var token_buf: [64]u8 = undefined;
    const token_url = try std.fmt.bufPrint(&token_buf, "http://127.0.0.1:{d}/oauth/token", .{port});

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const auth_path = try std.fmt.allocPrint(allocator, "{s}/auth.json", .{dir_buf[0..dir_len]});
    defer allocator.free(auth_path);

    const initial_creds = oauth.Credentials{
        .access_token = try allocator.dupe(u8, "stale_tok"),
        .refresh_token = try allocator.dupe(u8, "rt_1"),
        .expires_at_ms = std.Io.Clock.real.now(io).toMilliseconds() + 3_600_000,
        .account_id = try allocator.dupe(u8, "acct_live"),
    };

    var chatgpt = ChatGptProvider.init(allocator, .{
        .endpoint = endpoint,
        .model = "gpt-5.3-codex",
        .oauth_config = .{ .token_url = token_url },
        .auth_path = auth_path,
    }, initial_creds);
    defer chatgpt.deinit();

    const messages = [_]Message{.{ .role = .user, .content = "hello" }};
    const response = try chatgpt.chatProvider().complete(allocator, io, .{ .messages = &messages });
    defer response.deinit(allocator);
    thread.join();

    try std.testing.expectEqualStrings("Refreshed reply.", response.text);
    try std.testing.expectEqualStrings("acct_live", stub.seen_account_id[0..stub.seen_account_id_len]);
    try std.testing.expectEqualStrings("Bearer fresh_tok", stub.seen_retry_auth[0..stub.seen_retry_auth_len]);

    const persisted = (try oauth.loadCredentials(allocator, io, auth_path)) orelse return error.TestUnexpectedResult;
    defer persisted.deinit(allocator);
    try std.testing.expectEqualStrings("fresh_tok", persisted.access_token);
    try std.testing.expectEqualStrings("rt_2", persisted.refresh_token);
}
