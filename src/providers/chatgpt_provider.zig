const std = @import("std");
const http_stream = @import("http_stream.zig");
const model_catalog = @import("model_catalog.zig");
const oauth = @import("chatgpt_oauth.zig");
const provider_mod = @import("provider.zig");

const ChatProvider = provider_mod.ChatProvider;
const ChatRequest = provider_mod.ChatRequest;
const ChatResponse = provider_mod.ChatResponse;
const Message = provider_mod.Message;
const StreamSink = provider_mod.StreamSink;

pub const default_endpoint = "https://chatgpt.com/backend-api/codex/responses";
pub const default_models_endpoint = "https://chatgpt.com/backend-api/codex/models?client_version=1.0.0";
pub const default_user_agent = "codex_cli_rs/1.0.0";
pub const default_instructions = "You are a helpful assistant.";

pub const Config = struct {
    endpoint: []const u8 = default_endpoint,
    models_endpoint: []const u8 = default_models_endpoint,
    model: []const u8 = "",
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
        if (self.config.model.len == 0) {
            if (request.error_detail) |d| {
                d.set("ChatGPT provider requires a model (select /model chatgpt/<model>)");
            }
            return error.InvalidResponse;
        }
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

        var extra_headers_buf: [6]std.http.Header = undefined;
        const extra_headers = buildChatGptHeaders(
            &extra_headers_buf,
            "text/event-stream",
            self.config.oauth_config.originator,
            creds.account_id,
            request.prompt_cache_key,
        );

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
            .extra_headers = extra_headers,
        }) catch |err| return http_stream.mapClientError(err);
        defer req.deinit();

        try http_stream.sendRequestBody(&req, body);

        var redirect_buf: [4096]u8 = undefined;
        var http_response = req.receiveHead(&redirect_buf) catch |err| return http_stream.mapClientError(err);
        try http_stream.checkHttpResponseStatus(allocator, &http_response, request.error_detail, "run `/login` or `simplex-agent login`");

        var body_reader: http_stream.BodyReader = undefined;
        const reader = try body_reader.initWithActivity(allocator, &http_response, request.stream_activity);
        defer body_reader.deinit(allocator);

        var sse = ResponsesSseAccumulator.init(allocator);
        defer sse.deinit();

        try http_stream.drainSseLines(allocator, reader, &sse, request.stream_sink, request.reasoning_sink);

        var response = try sse.toResponse(allocator, self.config.model);
        response.duration_ms = provider_mod.elapsedMsSince(io, started_at);
        return response;
    }

    pub fn fetchModels(self: *ChatGptProvider, allocator: std.mem.Allocator, io: std.Io) ChatProvider.Error![][]u8 {
        var creds = try self.acquireValidCredentials(allocator, io, false);
        defer creds.deinit(allocator);

        const bearer = try std.fmt.allocPrint(allocator, "Bearer {s}", .{creds.access_token});
        defer allocator.free(bearer);

        var extra_headers_buf: [6]std.http.Header = undefined;
        const extra_headers = buildChatGptHeaders(
            &extra_headers_buf,
            "application/json",
            self.config.oauth_config.originator,
            creds.account_id,
            null,
        );

        var client: std.http.Client = .{
            .allocator = allocator,
            .io = io,
        };
        defer client.deinit();

        var response_body: std.Io.Writer.Allocating = .init(allocator);
        defer response_body.deinit();

        const fetch_result = client.fetch(.{
            .location = .{ .url = self.config.models_endpoint },
            .method = .GET,
            .headers = .{
                .authorization = .{ .override = bearer },
            },
            .extra_headers = extra_headers,
            .response_writer = &response_body.writer,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unavailable,
        };

        try http_stream.mapHttpStatus(fetch_result.status);
        return parseModelSlugs(allocator, response_body.written());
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

pub fn encodeResponsesRequest(
    allocator: std.mem.Allocator,
    model: []const u8,
    request: ChatRequest,
) error{OutOfMemory}![]u8 {
    var instructions_buf: std.ArrayList(u8) = .empty;
    defer instructions_buf.deinit(allocator);

    for (request.messages) |message| {
        if (message.role == .system) {
            if (instructions_buf.items.len > 0) try instructions_buf.appendSlice(allocator, "\n\n");
            try instructions_buf.appendSlice(allocator, message.content);
        }
    }

    const instructions = if (instructions_buf.items.len > 0)
        instructions_buf.items
    else
        default_instructions;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;

    jw.objectField("model") catch return error.OutOfMemory;
    jw.write(model) catch return error.OutOfMemory;

    jw.objectField("instructions") catch return error.OutOfMemory;
    jw.write(instructions) catch return error.OutOfMemory;

    try writeResponsesInputMessages(allocator, &jw, request.messages);

    if (request.tools.len > 0) {
        try writeResponsesTools(&jw, request.tools);
    }

    if (request.reasoning_effort != null or request.include_reasoning_summary) {
        jw.objectField("reasoning") catch return error.OutOfMemory;
        jw.beginObject() catch return error.OutOfMemory;
        if (request.reasoning_effort) |effort| {
            jw.objectField("effort") catch return error.OutOfMemory;
            jw.write(effort.wireName()) catch return error.OutOfMemory;
        }
        if (request.include_reasoning_summary) {
            jw.objectField("summary") catch return error.OutOfMemory;
            jw.write("auto") catch return error.OutOfMemory;
        }
        jw.endObject() catch return error.OutOfMemory;
    }

    if (request.prompt_cache_key) |cache_key| {
        if (cache_key.len > 0) {
            jw.objectField("prompt_cache_key") catch return error.OutOfMemory;
            jw.write(cache_key) catch return error.OutOfMemory;
        }
    }

    jw.objectField("store") catch return error.OutOfMemory;
    jw.write(false) catch return error.OutOfMemory;
    jw.objectField("stream") catch return error.OutOfMemory;
    jw.write(true) catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;

    return out.toOwnedSlice();
}

fn writeResponsesMessage(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    message: Message,
) error{OutOfMemory}!void {
    const has_images = message.role == .user and message.images.len > 0;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("type") catch return error.OutOfMemory;
    jw.write("message") catch return error.OutOfMemory;
    jw.objectField("role") catch return error.OutOfMemory;
    jw.write(message.role.wireName()) catch return error.OutOfMemory;
    jw.objectField("content") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    if (message.content.len > 0 or !has_images) {
        const content_type = if (message.role == .user) "input_text" else "output_text";
        jw.write(.{ .type = content_type, .text = message.content }) catch return error.OutOfMemory;
    }
    if (has_images) {
        for (message.images) |attachment| {
            const url = try provider_mod.allocImageDataUrl(allocator, attachment);
            defer allocator.free(url);
            jw.write(.{ .type = "input_image", .image_url = url, .detail = "auto" }) catch return error.OutOfMemory;
        }
    }
    jw.endArray() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
}

fn writeResponsesInputMessages(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    messages: []const Message,
) error{OutOfMemory}!void {
    jw.objectField("input") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    for (messages) |message| {
        switch (message.role) {
            .system => {},
            .user => try writeResponsesMessage(allocator, jw, message),
            .assistant => {
                if (message.content.len > 0 or message.tool_calls.len == 0) {
                    try writeResponsesMessage(allocator, jw, message);
                }
                for (message.tool_calls) |tc| {
                    jw.beginObject() catch return error.OutOfMemory;
                    jw.objectField("type") catch return error.OutOfMemory;
                    jw.write("function_call") catch return error.OutOfMemory;
                    jw.objectField("call_id") catch return error.OutOfMemory;
                    jw.write(tc.id) catch return error.OutOfMemory;
                    jw.objectField("name") catch return error.OutOfMemory;
                    jw.write(tc.name) catch return error.OutOfMemory;
                    jw.objectField("arguments") catch return error.OutOfMemory;
                    jw.write(tc.arguments) catch return error.OutOfMemory;
                    jw.endObject() catch return error.OutOfMemory;
                }
            },
            .tool => {
                jw.beginObject() catch return error.OutOfMemory;
                jw.objectField("type") catch return error.OutOfMemory;
                jw.write("function_call_output") catch return error.OutOfMemory;
                jw.objectField("call_id") catch return error.OutOfMemory;
                jw.write(message.tool_call_id orelse "") catch return error.OutOfMemory;
                jw.objectField("output") catch return error.OutOfMemory;
                jw.write(message.content) catch return error.OutOfMemory;
                jw.endObject() catch return error.OutOfMemory;
            },
        }
    }
    jw.endArray() catch return error.OutOfMemory;
}

fn writeResponsesTools(jw: *std.json.Stringify, tools: []const provider_mod.ToolDefinition) error{OutOfMemory}!void {
    jw.objectField("tools") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    for (tools) |tool| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("type") catch return error.OutOfMemory;
        jw.write("function") catch return error.OutOfMemory;
        jw.objectField("name") catch return error.OutOfMemory;
        jw.write(tool.name) catch return error.OutOfMemory;
        jw.objectField("description") catch return error.OutOfMemory;
        jw.write(tool.description) catch return error.OutOfMemory;
        jw.objectField("parameters") catch return error.OutOfMemory;
        jw.beginWriteRaw() catch return error.OutOfMemory;
        jw.writer.writeAll(tool.parameters_json) catch return error.OutOfMemory;
        jw.endWriteRaw();
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
}

const PendingResponseToolCall = struct {
    output_index: ?usize = null,
    item_id: std.ArrayList(u8) = .empty,
    call_id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *PendingResponseToolCall, allocator: std.mem.Allocator) void {
        self.item_id.deinit(allocator);
        self.call_id.deinit(allocator);
        self.name.deinit(allocator);
        self.arguments.deinit(allocator);
    }
};

pub const ResponsesSseAccumulator = struct {
    allocator: std.mem.Allocator,
    model: ?[]u8 = null,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tool_calls: std.ArrayList(PendingResponseToolCall) = .empty,
    usage: provider_mod.Usage = .{},
    stop_reason: ?provider_mod.StopReason = null,
    saw_event: bool = false,

    pub fn init(allocator: std.mem.Allocator) ResponsesSseAccumulator {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ResponsesSseAccumulator) void {
        if (self.model) |model| self.allocator.free(model);
        self.text.deinit(self.allocator);
        self.reasoning.deinit(self.allocator);
        for (self.tool_calls.items) |*tc| tc.deinit(self.allocator);
        self.tool_calls.deinit(self.allocator);
    }

    pub fn feedLine(
        self: *ResponsesSseAccumulator,
        line: []const u8,
        sink: ?StreamSink,
        reasoning_sink: ?StreamSink,
    ) ChatProvider.Error!http_stream.SseStatus {
        const payload = switch (http_stream.SseLine.parse(line)) {
            .ignore => return .more,
            .done => return .done,
            .data => |data| data,
        };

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
                try self.appendDelta(&self.text, delta, sink);
            }
            return .more;
        }

        if (std.mem.eql(u8, event_type, "response.reasoning_summary_text.delta") or
            std.mem.eql(u8, event_type, "response.reasoning_text.delta"))
        {
            if (getString(root, "delta")) |delta| {
                try self.appendDelta(&self.reasoning, delta, reasoning_sink);
            }
            return .more;
        }

        if (std.mem.eql(u8, event_type, "response.reasoning_summary_part.done")) {
            if (self.reasoning.items.len > 0 and !std.mem.endsWith(u8, self.reasoning.items, "\n\n")) {
                try self.appendDelta(&self.reasoning, "\n\n", reasoning_sink);
            }
            return .more;
        }

        if (std.mem.eql(u8, event_type, "response.output_item.added") or std.mem.eql(u8, event_type, "response.output_item.done")) {
            if (root.get("item")) |item_val| {
                if (item_val == .object) {
                    if (std.mem.eql(u8, event_type, "response.output_item.added")) {
                        if (getString(item_val.object, "type")) |item_type| {
                            if (std.mem.eql(u8, item_type, "reasoning")) {
                                if (reasoning_sink) |r_sink| {
                                    if (!r_sink.emit("")) return error.Cancelled;
                                }
                            }
                        }
                    }
                    const out_idx = getUsize(root, "output_index");
                    try self.recordFunctionCallItem(item_val.object, out_idx);
                }
            }
            return .more;
        }

        if (std.mem.eql(u8, event_type, "response.function_call_arguments.delta")) {
            if (getString(root, "delta")) |delta| {
                if (delta.len > 0) {
                    const slot = try self.findOrCreateToolCallSlot(getUsize(root, "output_index"), getString(root, "item_id"));
                    try slot.arguments.appendSlice(self.allocator, delta);
                }
            }
            return .more;
        }

        if (std.mem.eql(u8, event_type, "response.function_call_arguments.done")) {
            if (getString(root, "arguments")) |args| {
                const slot = try self.findOrCreateToolCallSlot(getUsize(root, "output_index"), getString(root, "item_id"));
                slot.arguments.clearRetainingCapacity();
                try slot.arguments.appendSlice(self.allocator, args);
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

        if (std.mem.eql(u8, event_type, "response.incomplete")) {
            if (root.get("response")) |resp_val| {
                if (resp_val == .object) {
                    try self.extractCompletedResponse(resp_val.object, sink);
                    const incomplete_reason = if (resp_val.object.get("incomplete_details")) |details|
                        if (details == .object) getString(details.object, "reason") else null
                    else
                        null;
                    self.stop_reason = provider_mod.StopReason.fromResponsesIncompleteReason(incomplete_reason) orelse .other;
                }
            }
            return .done;
        }

        return .more;
    }

    fn appendDelta(
        self: *ResponsesSseAccumulator,
        buffer: *std.ArrayList(u8),
        delta: []const u8,
        sink: ?StreamSink,
    ) ChatProvider.Error!void {
        if (delta.len == 0) return;
        try buffer.appendSlice(self.allocator, delta);
        if (sink) |active_sink| {
            if (!active_sink.emit(delta)) return error.Cancelled;
        }
    }

    fn findOrCreateToolCallSlot(
        self: *ResponsesSseAccumulator,
        output_index: ?usize,
        item_id: ?[]const u8,
    ) error{OutOfMemory}!*PendingResponseToolCall {
        if (item_id) |wanted_id| {
            if (wanted_id.len > 0) {
                for (self.tool_calls.items) |*slot| {
                    if (std.mem.eql(u8, slot.item_id.items, wanted_id)) return slot;
                }
            }
        }
        if (output_index) |wanted_idx| {
            for (self.tool_calls.items) |*slot| {
                if (slot.output_index == wanted_idx) return slot;
            }
        }
        try self.tool_calls.append(self.allocator, .{ .output_index = output_index });
        const slot = &self.tool_calls.items[self.tool_calls.items.len - 1];
        if (item_id) |id| {
            if (id.len > 0) try slot.item_id.appendSlice(self.allocator, id);
        }
        return slot;
    }

    fn recordFunctionCallItem(
        self: *ResponsesSseAccumulator,
        item: std.json.ObjectMap,
        output_index: ?usize,
    ) error{OutOfMemory}!void {
        const item_type = getString(item, "type") orelse return;
        if (!std.mem.eql(u8, item_type, "function_call")) return;

        const item_id = getString(item, "id");
        const slot = try self.findOrCreateToolCallSlot(output_index, item_id);
        if (output_index != null) slot.output_index = output_index;
        if (item_id) |id| {
            if (id.len > 0 and slot.item_id.items.len == 0) {
                try slot.item_id.appendSlice(self.allocator, id);
            }
        }
        if (getString(item, "call_id") orelse item_id) |call_id| {
            if (call_id.len > 0) {
                slot.call_id.clearRetainingCapacity();
                try slot.call_id.appendSlice(self.allocator, call_id);
            }
        }
        if (getString(item, "name")) |name| {
            if (name.len > 0) {
                slot.name.clearRetainingCapacity();
                try slot.name.appendSlice(self.allocator, name);
            }
        }
        if (getString(item, "arguments")) |args| {
            if (args.len > 0) {
                slot.arguments.clearRetainingCapacity();
                try slot.arguments.appendSlice(self.allocator, args);
            }
        }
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
                if (u.get("input_tokens_details")) |in_details| {
                    if (in_details == .object) {
                        self.usage.cached_tokens = getU64(in_details.object, "cached_tokens");
                    }
                }
                if (u.get("output_tokens_details")) |details_val| {
                    if (details_val == .object) {
                        self.usage.reasoning_tokens = getU64(details_val.object, "reasoning_tokens");
                    }
                }
            }
        }

        if (resp.get("output")) |output_val| {
            if (output_val == .array) {
                for (output_val.array.items, 0..) |item, idx| {
                    if (item != .object) continue;
                    const item_type = getString(item.object, "type") orelse "";
                    if (std.mem.eql(u8, item_type, "function_call")) {
                        try self.recordFunctionCallItem(item.object, idx);
                        continue;
                    }
                    if (self.text.items.len > 0) continue;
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
        errdefer if (owned_reasoning) |r| allocator.free(r);

        var materialized: std.ArrayList(provider_mod.ToolCall) = .empty;
        errdefer {
            for (materialized.items) |tc| tc.deinit(allocator);
            materialized.deinit(allocator);
        }
        for (self.tool_calls.items, 0..) |slot, idx| {
            if (slot.name.items.len == 0) continue;
            const id = if (slot.call_id.items.len > 0)
                try allocator.dupe(u8, slot.call_id.items)
            else if (slot.item_id.items.len > 0)
                try allocator.dupe(u8, slot.item_id.items)
            else
                try std.fmt.allocPrint(allocator, "call_{d}", .{idx});
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, slot.name.items);
            errdefer allocator.free(name);
            const arguments = try allocator.dupe(u8, if (slot.arguments.items.len > 0) slot.arguments.items else "{}");
            try materialized.append(allocator, .{
                .id = id,
                .name = name,
                .arguments = arguments,
            });
        }

        return .{
            .model = owned_model,
            .text = owned_text,
            .reasoning = owned_reasoning,
            .tool_calls = try materialized.toOwnedSlice(allocator),
            .usage = self.usage,
            .stop_reason = self.stop_reason,
        };
    }
};

fn getUsize(obj: std.json.ObjectMap, key: []const u8) ?usize {
    const val = obj.get(key) orelse return null;
    if (val != .integer or val.integer < 0) return null;
    return @intCast(val.integer);
}

pub fn parseModelSlugs(allocator: std.mem.Allocator, body: []const u8) ChatProvider.Error![][]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    defer parsed.deinit();
    return model_catalog.collectModelIds(allocator, parsed.value, "models", &.{ "slug", "id" });
}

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

fn buildChatGptHeaders(
    buf: *[6]std.http.Header,
    accept: []const u8,
    originator: []const u8,
    account_id: ?[]const u8,
    session_id: ?[]const u8,
) []const std.http.Header {
    var len: usize = 0;
    buf[len] = .{ .name = "accept", .value = accept };
    len += 1;
    buf[len] = .{ .name = "openai-beta", .value = "responses=experimental" };
    len += 1;
    buf[len] = .{ .name = "originator", .value = originator };
    len += 1;
    buf[len] = .{ .name = "user-agent", .value = default_user_agent };
    len += 1;
    if (account_id) |id| {
        if (id.len > 0) {
            buf[len] = .{ .name = "chatgpt-account-id", .value = id };
            len += 1;
        }
    }
    if (session_id) |sid| {
        if (sid.len > 0) {
            buf[len] = .{ .name = "session_id", .value = sid };
            len += 1;
        }
    }
    return buf[0..len];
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

test "Responses SSE accepts terminal events without a trailing newline and preserves sink cancellation" {
    const allocator = std.testing.allocator;
    const delta = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"OK\"}\n\n";
    const Case = struct { terminal: []const u8, reason: ?provider_mod.StopReason };
    for ([_]Case{
        .{ .terminal = "data: {\"type\":\"response.completed\"}", .reason = null },
        .{ .terminal = "data: {\"type\":\"response.done\"}", .reason = null },
        .{ .terminal = "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}", .reason = .max_tokens },
        .{ .terminal = "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"content_filter\"}}}", .reason = .content_filtered },
    }) |case| {
        const body = try std.mem.concat(allocator, u8, &.{ delta, case.terminal });
        defer allocator.free(body);
        var reader = std.Io.Reader.fixed(body);
        var sse = ResponsesSseAccumulator.init(allocator);
        defer sse.deinit();
        try http_stream.drainSseLines(allocator, &reader, &sse, null, null);
        const response = try sse.toResponse(allocator, "fixture");
        defer response.deinit(allocator);
        try std.testing.expectEqualStrings("OK", response.text);
        try std.testing.expectEqual(case.reason, response.stop_reason);
    }

    const Cancel = struct {
        fn onDelta(_: *anyopaque, _: []const u8) bool {
            return false;
        }
    };
    var reader = std.Io.Reader.fixed(delta);
    var sse = ResponsesSseAccumulator.init(allocator);
    defer sse.deinit();
    const sink = StreamSink{ .ctx = &sse, .onDelta = Cancel.onDelta };
    try std.testing.expectError(error.Cancelled, http_stream.drainSseLines(allocator, &reader, &sse, sink, null));
}

test "ChatGPT response.incomplete content_filter is a provider block" {
    const allocator = std.testing.allocator;
    var sse = ResponsesSseAccumulator.init(allocator);
    defer sse.deinit();

    const line = "data: {\"type\":\"response.incomplete\",\"response\":{\"model\":\"gpt-5.3-codex\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"output\":[]}}";
    try std.testing.expectEqual(http_stream.SseStatus.done, try sse.feedLine(line, null, null));

    const response = try sse.toResponse(allocator, "fallback");
    defer response.deinit(allocator);
    try std.testing.expectEqualStrings("", response.text);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .content_filtered), response.stop_reason);
    try std.testing.expect(response.stop_reason.?.isProviderBlock());
}

test "ChatGPT response.incomplete at max_output_tokens marks tool calls as truncated" {
    const allocator = std.testing.allocator;
    var sse = ResponsesSseAccumulator.init(allocator);
    defer sse.deinit();

    const line = "data: {\"type\":\"response.incomplete\",\"response\":{\"model\":\"gpt-5.3-codex\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"usage\":{\"output_tokens\":128},\"output\":[{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"codemode\",\"arguments\":\"{\\\"code\\\":\"}]}}";
    try std.testing.expectEqual(http_stream.SseStatus.done, try sse.feedLine(line, null, null));

    const response = try sse.toResponse(allocator, "fallback");
    defer response.deinit(allocator);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .max_tokens), response.stop_reason);
    try std.testing.expect(response.hasTruncatedToolCalls());
    try std.testing.expectEqual(@as(?u64, 128), response.usage.completion_tokens);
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
        const status = try sse.feedLine(line, .{ .ctx = &collector, .onDelta = Collector.onDelta }, null);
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
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Refreshed reply.\"}\r\n\r\n" ++
                    "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"response-model\"}}";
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
    try std.testing.expectEqualStrings("response-model", response.model);
    try std.testing.expectEqualStrings("acct_live", stub.seen_account_id[0..stub.seen_account_id_len]);
    try std.testing.expectEqualStrings("Bearer fresh_tok", stub.seen_retry_auth[0..stub.seen_retry_auth_len]);

    const persisted = (try oauth.loadCredentials(allocator, io, auth_path)) orelse return error.TestUnexpectedResult;
    defer persisted.deinit(allocator);
    try std.testing.expectEqualStrings("fresh_tok", persisted.access_token);
    try std.testing.expectEqualStrings("rt_2", persisted.refresh_token);
}

test "encodes Responses API function tools and call outputs and parses streamed function_call events" {
    const allocator = std.testing.allocator;
    const calls = [_]provider_mod.ToolCall{
        .{
            .id = @constCast("fc_1"),
            .name = @constCast("bash"),
            .arguments = @constCast("{\"command\":\"git status\"}"),
        },
    };
    const messages = [_]Message{
        .{ .role = .user, .content = "check status" },
        .{ .role = .assistant, .content = "", .tool_calls = &calls },
        .{ .role = .tool, .content = "{\"exit_code\":0,\"stdout\":\"clean\"}", .tool_call_id = "fc_1", .tool_name = "bash" },
    };
    const tools = [_]provider_mod.ToolDefinition{
        .{
            .name = "bash",
            .description = "Run shell command",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}}",
        },
    };

    const encoded = try encodeResponsesRequest(allocator, "gpt-5.3-codex", .{
        .messages = &messages,
        .tools = &tools,
    });
    defer allocator.free(encoded);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("bash", root.get("tools").?.array.items[0].object.get("name").?.string);
    const input = root.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), input.len);
    try std.testing.expectEqualStrings("function_call", input[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("fc_1", input[1].object.get("call_id").?.string);
    try std.testing.expectEqualStrings("function_call_output", input[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("fc_1", input[2].object.get("call_id").?.string);

    var sse = ResponsesSseAccumulator.init(allocator);
    defer sse.deinit();
    const lines = [_][]const u8{
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"item_1\",\"call_id\":\"call_abc\",\"name\":\"bash\",\"arguments\":\"\"}}",
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"item_id\":\"item_1\",\"delta\":\"{\\\"command\\\":\\\"echo \"}",
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"item_id\":\"item_1\",\"delta\":\"hi\\\"}\"}",
        "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-5.3-codex\"}}",
    };
    for (lines) |line| {
        if (try sse.feedLine(line, null, null) == .done) break;
    }
    const response = try sse.toResponse(allocator, "fallback");
    defer response.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.len);
    try std.testing.expectEqualStrings("call_abc", response.tool_calls[0].id);
    try std.testing.expectEqualStrings("bash", response.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"echo hi\"}", response.tool_calls[0].arguments);
}

test "encodes reasoning.effort in ChatGPT Responses requests only when configured" {
    const allocator = std.testing.allocator;
    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};

    const with_effort = try encodeResponsesRequest(allocator, "test-codex-model", .{
        .messages = &msgs,
        .reasoning_effort = .high,
    });
    defer allocator.free(with_effort);
    try std.testing.expect(std.mem.indexOf(u8, with_effort, "\"reasoning\":{\"effort\":\"high\"}") != null);

    const without_effort = try encodeResponsesRequest(allocator, "test-codex-model", .{
        .messages = &msgs,
    });
    defer allocator.free(without_effort);
    try std.testing.expect(std.mem.indexOf(u8, without_effort, "\"reasoning\"") == null);

    const with_summary = try encodeResponsesRequest(allocator, "test-codex-model", .{
        .messages = &msgs,
        .reasoning_effort = .medium,
        .include_reasoning_summary = true,
    });
    defer allocator.free(with_summary);
    try std.testing.expect(std.mem.indexOf(u8, with_summary, "\"reasoning\":{\"effort\":\"medium\",\"summary\":\"auto\"}") != null);
}

test "streams ChatGPT Responses reasoning summary deltas to reasoning_sink and final response" {
    const allocator = std.testing.allocator;
    const Collector = struct {
        events: usize = 0,
        buf: std.ArrayList(u8) = .empty,
        alloc: std.mem.Allocator,

        fn onDelta(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.events += 1;
            self.buf.appendSlice(self.alloc, chunk) catch return false;
            return true;
        }
    };
    var collector = Collector{ .alloc = allocator };
    defer collector.buf.deinit(allocator);

    var sse = ResponsesSseAccumulator.init(allocator);
    defer sse.deinit();
    const lines = [_][]const u8{
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\"}}",
        "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"Checking \"}",
        "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"inputs.\"}",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Done.\"}",
        "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-6.2-sol\"}}",
    };
    const r_sink = provider_mod.StreamSink{ .ctx = &collector, .onDelta = Collector.onDelta };
    for (lines) |line| {
        if (try sse.feedLine(line, null, r_sink) == .done) break;
    }

    try std.testing.expectEqual(@as(usize, 3), collector.events);
    try std.testing.expectEqualStrings("Checking inputs.", collector.buf.items);

    const response = try sse.toResponse(allocator, "fallback");
    defer response.deinit(allocator);
    try std.testing.expectEqualStrings("Checking inputs.", response.reasoning.?);
    try std.testing.expectEqualStrings("Done.", response.text);
}

test "responses requests use input_image with a data URL and omit empty image captions" {
    const allocator = std.testing.allocator;
    const messages = [_]Message{
        .{ .role = .user, .content = "explain", .images = &.{.{ .format = .png, .bytes = "\x00\xff" }} },
        .{ .role = .assistant, .content = "the first one" },
        .{ .role = .user, .content = "", .images = &.{.{ .format = .gif, .bytes = "abc" }} },
    };
    const body = try encodeResponsesRequest(allocator, "vision", .{ .messages = &messages });
    defer allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();

    const items = parsed.value.object.get("input").?.array.items;
    const mixed = items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), mixed.len);
    try std.testing.expectEqualStrings("input_text", mixed[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("explain", mixed[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("input_image", mixed[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,AP8=", mixed[1].object.get("image_url").?.string);
    try std.testing.expectEqualStrings("auto", mixed[1].object.get("detail").?.string);
    try std.testing.expectEqualStrings("output_text", items[1].object.get("content").?.array.items[0].object.get("type").?.string);
    const image_only = items[2].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), image_only.len);
    try std.testing.expectEqualStrings("data:image/gif;base64,YWJj", image_only[0].object.get("image_url").?.string);
}

test "model listing prefers string slugs and preserves fallback IDs and order" {
    const allocator = std.testing.allocator;
    const slugs = try parseModelSlugs(allocator,
        \\{"models":[{"slug":"first","id":"ignored"},{"slug":17,"id":"second"},
        \\{"slug":"","id":"not used"},null,{"id":"first"},{"id":""}]}
    );
    defer {
        for (slugs) |slug| allocator.free(slug);
        allocator.free(slugs);
    }
    try std.testing.expectEqual(@as(usize, 3), slugs.len);
    try std.testing.expectEqualStrings("first", slugs[0]);
    try std.testing.expectEqualStrings("second", slugs[1]);
    try std.testing.expectEqualStrings("first", slugs[2]);
    try std.testing.expectError(error.InvalidResponse, parseModelSlugs(allocator, "{\"models\":null}"));
}

test "ChatGPT Responses emits prompt_cache_key in body and session_id header when provided" {
    const allocator = std.testing.allocator;
    const messages = [_]Message{
        .{ .role = .system, .content = "Be concise." },
        .{ .role = .user, .content = "hello" },
    };

    const encoded = try encodeResponsesRequest(allocator, "gpt-5.3-codex", .{
        .messages = &messages,
        .prompt_cache_key = "sess_codex_99",
    });
    defer allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("sess_codex_99", parsed.value.object.get("prompt_cache_key").?.string);

    const encoded_none = try encodeResponsesRequest(allocator, "gpt-5.3-codex", .{
        .messages = &messages,
    });
    defer allocator.free(encoded_none);
    const parsed_none = try std.json.parseFromSlice(std.json.Value, allocator, encoded_none, .{});
    defer parsed_none.deinit();
    try std.testing.expect(parsed_none.value.object.get("prompt_cache_key") == null);

    var buf: [6]std.http.Header = undefined;
    const headers = buildChatGptHeaders(&buf, "text/event-stream", "simplex", "acct_1", "sess_codex_99");
    try std.testing.expectEqual(@as(usize, 6), headers.len);
    try std.testing.expectEqualStrings("session_id", headers[5].name);
    try std.testing.expectEqualStrings("sess_codex_99", headers[5].value);

    const headers_no_sid = buildChatGptHeaders(&buf, "text/event-stream", "simplex", "acct_1", null);
    try std.testing.expectEqual(@as(usize, 5), headers_no_sid.len);
}
