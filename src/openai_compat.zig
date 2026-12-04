const std = @import("std");
const provider_mod = @import("provider.zig");

const ChatProvider = provider_mod.ChatProvider;
const ChatRequest = provider_mod.ChatRequest;
const ChatResponse = provider_mod.ChatResponse;
const Message = provider_mod.Message;
const Role = provider_mod.Role;

pub const Config = struct {
    base_url: []const u8,
    model: []const u8,
    api_key: ?[]const u8 = null,
};

pub const OpenAiCompatProvider = struct {
    config: Config,

    pub fn init(config: Config) OpenAiCompatProvider {
        return .{ .config = config };
    }

    pub fn chatProvider(self: *OpenAiCompatProvider) ChatProvider {
        return .{
            .ptr = self,
            .vtable = &.{
                .complete = completeErased,
            },
        };
    }

    pub fn complete(
        self: *const OpenAiCompatProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        const url = try chatCompletionsUrl(allocator, self.config.base_url);
        defer allocator.free(url);

        const body = try encodeChatRequest(allocator, self.config.model, request);
        defer allocator.free(body);

        const auth_header = try bearerHeaderValue(allocator, self.config.api_key);
        defer if (auth_header) |header| allocator.free(header);

        var client: std.http.Client = .{
            .allocator = allocator,
            .io = io,
        };
        defer client.deinit();

        var response_body: std.Io.Writer.Allocating = .init(allocator);
        defer response_body.deinit();

        const started_at = std.Io.Clock.awake.now(io);
        const fetch_result = client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = if (auth_header) |header| .{ .override = header } else .omit,
            },
            .response_writer = &response_body.writer,
        }) catch |err| return mapFetchError(err);
        const elapsed_ms_signed = started_at.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        const elapsed_ms: u64 = if (elapsed_ms_signed > 0) @intCast(elapsed_ms_signed) else 0;

        try mapHttpStatus(fetch_result.status);
        var response = try parseChatResponse(allocator, self.config.model, response_body.written());
        response.duration_ms = elapsed_ms;
        return response;
    }

    fn completeErased(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        const self: *const OpenAiCompatProvider = @ptrCast(@alignCast(ptr));
        return self.complete(allocator, io, request);
    }
};

pub fn chatCompletionsUrl(allocator: std.mem.Allocator, base_url: []const u8) error{OutOfMemory}![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_url, "/");
    return std.fmt.allocPrint(allocator, "{s}/chat/completions", .{trimmed});
}

const WireMessage = struct {
    role: []const u8,
    content: []const u8,
};

const WireChatRequest = struct {
    model: []const u8,
    messages: []const WireMessage,
    stream: bool = false,
};

pub fn encodeChatRequest(
    allocator: std.mem.Allocator,
    model: []const u8,
    request: ChatRequest,
) error{OutOfMemory}![]u8 {
    const wire_messages = try allocator.alloc(WireMessage, request.messages.len);
    defer allocator.free(wire_messages);

    for (request.messages, 0..) |message, index| {
        wire_messages[index] = .{
            .role = message.role.wireName(),
            .content = message.content,
        };
    }

    const payload: WireChatRequest = .{
        .model = model,
        .messages = wire_messages,
    };
    return std.json.Stringify.valueAlloc(allocator, payload, .{});
}

const WireResponseMessage = struct {
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
};

const WireChoice = struct {
    message: ?WireResponseMessage = null,
};

const WireCompletionDetails = struct {
    reasoning_tokens: ?u64 = null,
};

const WireUsage = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    completion_tokens_details: ?WireCompletionDetails = null,
};

const WireChatResponse = struct {
    model: ?[]const u8 = null,
    choices: []const WireChoice = &.{},
    usage: ?WireUsage = null,
};

pub fn parseChatResponse(
    allocator: std.mem.Allocator,
    fallback_model: []const u8,
    body: []const u8,
) ChatProvider.Error!ChatResponse {
    const parsed = std.json.parseFromSlice(WireChatResponse, allocator, body, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    defer parsed.deinit();

    if (parsed.value.choices.len == 0) return error.InvalidResponse;
    const message = parsed.value.choices[0].message orelse return error.InvalidResponse;
    const content = message.content orelse return error.InvalidResponse;

    const model_name = if (parsed.value.model) |model|
        if (model.len > 0) model else fallback_model
    else
        fallback_model;

    const owned_model = try allocator.dupe(u8, model_name);
    errdefer allocator.free(owned_model);
    const owned_text = try allocator.dupe(u8, content);
    errdefer allocator.free(owned_text);

    const raw_reasoning = message.reasoning orelse message.reasoning_content;
    const owned_reasoning = if (raw_reasoning) |text| blk: {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) break :blk null;
        break :blk try allocator.dupe(u8, trimmed);
    } else null;

    const usage: provider_mod.Usage = if (parsed.value.usage) |u| .{
        .prompt_tokens = u.prompt_tokens,
        .completion_tokens = u.completion_tokens,
        .reasoning_tokens = if (u.completion_tokens_details) |d| d.reasoning_tokens else null,
    } else .{};

    return .{
        .model = owned_model,
        .text = owned_text,
        .reasoning = owned_reasoning,
        .usage = usage,
    };
}

pub fn mapHttpStatus(status: std.http.Status) ChatProvider.Error!void {
    const code: u16 = @backingInt(status);
    if (code >= 200 and code < 300) return;
    if (status == .unauthorized or status == .forbidden) return error.Unauthorized;
    if (status == .too_many_requests) return error.RateLimited;
    if (code >= 500 and code < 600) return error.Unavailable;
    return error.InvalidResponse;
}

fn bearerHeaderValue(allocator: std.mem.Allocator, api_key: ?[]const u8) error{OutOfMemory}!?[]u8 {
    const key = api_key orelse return null;
    if (key.len == 0) return null;
    return try std.fmt.allocPrint(allocator, "Bearer {s}", .{key});
}

fn mapFetchError(err: std.http.Client.FetchError) ChatProvider.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Cancelled,
        error.InvalidFormat,
        error.InvalidPort,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        => error.InvalidResponse,
        else => error.Unavailable,
    };
}

test "builds chat completions url with or without trailing slash" {
    const allocator = std.testing.allocator;

    const without_slash = try chatCompletionsUrl(allocator, "http://localhost:11434/v1");
    defer allocator.free(without_slash);
    try std.testing.expectEqualStrings("http://localhost:11434/v1/chat/completions", without_slash);

    const with_slash = try chatCompletionsUrl(allocator, "http://localhost:11434/v1/");
    defer allocator.free(with_slash);
    try std.testing.expectEqualStrings("http://localhost:11434/v1/chat/completions", with_slash);
}

test "encodes conversation roles and special characters as valid chat completions json" {
    const allocator = std.testing.allocator;
    const messages = [_]Message{
        .{ .role = .system, .content = "Use \"plain\" text." },
        .{ .role = .user, .content = "line1\nline2" },
        .{ .role = .assistant, .content = "ok" },
    };

    const json_body = try encodeChatRequest(allocator, "qwen2.5-coder", .{ .messages = &messages });
    defer allocator.free(json_body);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_body, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    try std.testing.expectEqualStrings("qwen2.5-coder", root.get("model").?.string);
    try std.testing.expectEqual(false, root.get("stream").?.bool);

    const parsed_messages = root.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), parsed_messages.len);
    try std.testing.expectEqualStrings("system", parsed_messages[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("Use \"plain\" text.", parsed_messages[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("user", parsed_messages[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("line1\nline2", parsed_messages[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("assistant", parsed_messages[2].object.get("role").?.string);
    try std.testing.expectEqualStrings("ok", parsed_messages[2].object.get("content").?.string);
}

test "parses OpenAI-compatible response with extra metadata fields and preserves markdown verbatim" {
    const allocator = std.testing.allocator;
    const body =
        \\{
        \\  "id": "chatcmpl-123",
        \\  "object": "chat.completion",
        \\  "created": 1700000000,
        \\  "model": "llama3.2",
        \\  "choices": [
        \\    {
        \\      "index": 0,
        \\      "message": {
        \\        "role": "assistant",
        \\        "content": "```bash\necho \"hello\"\n```"
        \\      },
        \\      "finish_reason": "stop"
        \\    }
        \\  ],
        \\  "usage": { "prompt_tokens": 10, "completion_tokens": 8, "total_tokens": 18 }
        \\}
    ;

    const response = try parseChatResponse(allocator, "fallback-model", body);
    defer response.deinit(allocator);

    try std.testing.expectEqualStrings("llama3.2", response.model);
    try std.testing.expectEqualStrings("```bash\necho \"hello\"\n```", response.text);
    try std.testing.expectEqual(@as(?u64, 10), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(?u64, 8), response.usage.completion_tokens);
}

test "extracts reasoning text and reasoning token count from vLLM responses" {
    const allocator = std.testing.allocator;
    const body =
        \\{
        \\  "model": "inkling-2-mini",
        \\  "choices": [{
        \\    "message": {
        \\      "role": "assistant",
        \\      "content": "ok",
        \\      "reasoning": "Keep the answer concise."
        \\    }
        \\  }],
        \\  "usage": {
        \\    "prompt_tokens": 20,
        \\    "completion_tokens": 70,
        \\    "completion_tokens_details": { "reasoning_tokens": 62 }
        \\  }
        \\}
    ;

    const response = try parseChatResponse(allocator, "fallback", body);
    defer response.deinit(allocator);

    try std.testing.expectEqualStrings("Keep the answer concise.", response.reasoning.?);
    try std.testing.expectEqual(@as(?u64, 20), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(?u64, 70), response.usage.completion_tokens);
    try std.testing.expectEqual(@as(?u64, 62), response.usage.reasoning_tokens);
}

test "falls back to configured model name when server omits model field" {
    const allocator = std.testing.allocator;
    const body =
        \\{"choices":[{"message":{"role":"assistant","content":"hello"}}]}
    ;

    const response = try parseChatResponse(allocator, "local-model", body);
    defer response.deinit(allocator);

    try std.testing.expectEqualStrings("local-model", response.model);
    try std.testing.expectEqualStrings("hello", response.text);
}

test "rejects malformed json, empty choices, and null content as InvalidResponse" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.InvalidResponse, parseChatResponse(allocator, "m", "not-json"));
    try std.testing.expectError(error.InvalidResponse, parseChatResponse(allocator, "m", "{\"choices\":[]}"));
    try std.testing.expectError(error.InvalidResponse, parseChatResponse(allocator, "m", "{\"choices\":[{\"message\":{\"content\":null}}]}"));
}

test "maps authentication, rate limit, client, and server HTTP statuses to provider errors" {
    try mapHttpStatus(.ok);
    try std.testing.expectError(error.Unauthorized, mapHttpStatus(.unauthorized));
    try std.testing.expectError(error.Unauthorized, mapHttpStatus(.forbidden));
    try std.testing.expectError(error.RateLimited, mapHttpStatus(.too_many_requests));
    try std.testing.expectError(error.InvalidResponse, mapHttpStatus(.bad_request));
    try std.testing.expectError(error.Unavailable, mapHttpStatus(.service_unavailable));
}

const StubHttpServer = struct {
    server: std.Io.net.Server,
    io: std.Io,
    status: std.http.Status,
    response_body: []const u8,
    received_method: ?std.http.Method = null,
    received_target: [128]u8 = undefined,
    received_target_len: usize = 0,
    received_auth: [128]u8 = undefined,
    received_auth_len: usize = 0,
    received_content_type: [128]u8 = undefined,
    received_content_type_len: usize = 0,
    received_body: [1024]u8 = undefined,
    received_body_len: usize = 0,

    fn start(io: std.Io, status: std.http.Status, response_body: []const u8) !StubHttpServer {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const server = try address.listen(io, .{ .reuse_address = true });
        return .{
            .server = server,
            .io = io,
            .status = status,
            .response_body = response_body,
        };
    }

    fn deinit(self: *StubHttpServer) void {
        self.server.deinit(self.io);
    }

    fn port(self: *const StubHttpServer) u16 {
        return self.server.socket.address.getPort();
    }

    fn serveOnce(self: *StubHttpServer) void {
        const stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);

        var read_buf: [4096]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var net_reader = stream.reader(self.io, &read_buf);
        var net_writer = stream.writer(self.io, &write_buf);
        var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);

        var request = http_server.receiveHead() catch return;
        self.received_method = request.head.method;
        self.received_target_len = @min(request.head.target.len, self.received_target.len);
        @memcpy(self.received_target[0..self.received_target_len], request.head.target[0..self.received_target_len]);

        if (request.head.content_type) |ct| {
            self.received_content_type_len = @min(ct.len, self.received_content_type.len);
            @memcpy(self.received_content_type[0..self.received_content_type_len], ct[0..self.received_content_type_len]);
        }

        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                self.received_auth_len = @min(header.value.len, self.received_auth.len);
                @memcpy(self.received_auth[0..self.received_auth_len], header.value[0..self.received_auth_len]);
            }
        }

        var body_buf: [1024]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buf);
        var body_out: std.Io.Writer = .fixed(&self.received_body);
        self.received_body_len = body_reader.streamRemaining(&body_out) catch 0;

        request.respond(self.response_body, .{
            .status = self.status,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
            },
        }) catch {};
    }
};

test "sends bearer auth and json payload over HTTP and returns parsed chat reply" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const reply_json =
        \\{"model":"qwen2.5","choices":[{"message":{"role":"assistant","content":"pong"}}]}
    ;
    var stub = try StubHttpServer.start(io, .ok, reply_json);
    defer stub.deinit();

    const server_thread = try std.Thread.spawn(.{}, StubHttpServer.serveOnce, .{&stub});

    var url_buf: [64]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{stub.port()});

    var concrete = OpenAiCompatProvider.init(.{
        .base_url = base_url,
        .model = "qwen2.5",
        .api_key = "test-secret",
    });
    const provider = concrete.chatProvider();
    const messages = [_]Message{
        .{ .role = .user, .content = "ping" },
    };

    const response = try provider.complete(allocator, io, .{ .messages = &messages });
    defer response.deinit(allocator);
    server_thread.join();

    try std.testing.expectEqualStrings("qwen2.5", response.model);
    try std.testing.expectEqualStrings("pong", response.text);
    try std.testing.expectEqual(std.http.Method.POST, stub.received_method.?);
    try std.testing.expectEqualStrings("/v1/chat/completions", stub.received_target[0..stub.received_target_len]);
    try std.testing.expectEqualStrings("application/json", stub.received_content_type[0..stub.received_content_type_len]);
    try std.testing.expectEqualStrings("Bearer test-secret", stub.received_auth[0..stub.received_auth_len]);
    try std.testing.expect(std.mem.indexOf(u8, stub.received_body[0..stub.received_body_len], "\"content\":\"ping\"") != null);
}

test "returns Unauthorized when HTTP endpoint responds with 401" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var stub = try StubHttpServer.start(io, .unauthorized, "{\"error\":\"invalid key\"}");
    defer stub.deinit();

    const server_thread = try std.Thread.spawn(.{}, StubHttpServer.serveOnce, .{&stub});

    var url_buf: [64]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{stub.port()});

    var concrete = OpenAiCompatProvider.init(.{
        .base_url = base_url,
        .model = "qwen2.5",
        .api_key = "bad-key",
    });
    const provider = concrete.chatProvider();
    const messages = [_]Message{
        .{ .role = .user, .content = "ping" },
    };

    try std.testing.expectError(
        error.Unauthorized,
        provider.complete(allocator, io, .{ .messages = &messages }),
    );
    server_thread.join();
}
