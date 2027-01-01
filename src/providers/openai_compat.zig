const std = @import("std");
const http_stream = @import("http_stream.zig");
const model_catalog = @import("model_catalog.zig");
const provider_mod = @import("provider.zig");

const ChatProvider = provider_mod.ChatProvider;
const ChatRequest = provider_mod.ChatRequest;
const ChatResponse = provider_mod.ChatResponse;
const Message = provider_mod.Message;
const Role = provider_mod.Role;

const auth_hint = "check SIMPLEX_API_KEY / OPENAI_API_KEY";

pub const ReasoningMode = enum {
    reasoning_effort,
    chat_template_kwargs,
    reasoning_object,
    omit,

    pub fn parse(text: []const u8) ?ReasoningMode {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "reasoning_effort") or
            std.ascii.eqlIgnoreCase(trimmed, "openai") or
            std.ascii.eqlIgnoreCase(trimmed, "default"))
        {
            return .reasoning_effort;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "chat_template_kwargs") or
            std.ascii.eqlIgnoreCase(trimmed, "enable_thinking") or
            std.ascii.eqlIgnoreCase(trimmed, "qwen"))
        {
            return .chat_template_kwargs;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "reasoning_object") or
            std.ascii.eqlIgnoreCase(trimmed, "reasoning"))
        {
            return .reasoning_object;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "omit") or
            std.ascii.eqlIgnoreCase(trimmed, "none") or
            std.ascii.eqlIgnoreCase(trimmed, "off"))
        {
            return .omit;
        }
        return null;
    }

    pub fn name(self: ReasoningMode) []const u8 {
        return @tagName(self);
    }
};

pub const Config = struct {
    base_url: []const u8,
    model: []const u8,
    api_key: ?[]const u8 = null,
    extra_headers: []const std.http.Header = &.{},
    reasoning_mode: ReasoningMode = .reasoning_effort,
};

pub const ModelInfo = provider_mod.ModelInfo;

const ContextWindowCache = struct {
    mutex: std.Io.Mutex = .init,
    valid: bool = false,
    model_buf: [256]u8 = undefined,
    model_len: usize = 0,
    context_window_tokens: ?usize = null,

    fn get(self: *ContextWindowCache, io: std.Io, model: []const u8) struct { hit: bool, value: ?usize } {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.valid) return .{ .hit = false, .value = null };
        if (model.len > self.model_buf.len) return .{ .hit = false, .value = null };
        if (!std.mem.eql(u8, self.model_buf[0..self.model_len], model)) {
            return .{ .hit = false, .value = null };
        }
        return .{ .hit = true, .value = self.context_window_tokens };
    }

    fn put(self: *ContextWindowCache, io: std.Io, model: []const u8, value: ?usize) void {
        if (model.len > self.model_buf.len) return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        @memcpy(self.model_buf[0..model.len], model);
        self.model_len = model.len;
        self.context_window_tokens = value;
        self.valid = true;
    }
};

pub const OpenAiCompatProvider = struct {
    config: Config,
    context_cache: ContextWindowCache = .{},

    pub fn init(config: Config) OpenAiCompatProvider {
        return .{ .config = config };
    }

    pub fn chatProvider(self: *OpenAiCompatProvider) ChatProvider {
        return .{
            .ptr = self,
            .vtable = &.{
                .complete = completeErased,
                .cachedContextWindowTokens = cachedContextWindowTokensErased,
                .contextWindowTokens = contextWindowTokensErased,
                .endpointUrl = endpointUrlErased,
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

        const body = try encodeChatRequestWithMode(allocator, self.config.model, request, self.config.reasoning_mode);
        defer allocator.free(body);

        const auth_header = try bearerHeaderValue(allocator, self.config.api_key);
        defer if (auth_header) |header| allocator.free(header);

        if (request.stream_sink) |sink| {
            return self.completeStreaming(allocator, io, url, body, auth_header, sink, request);
        }

        const extra_headers = try allocRequestHeaders(allocator, null, self.config.extra_headers, auth_header != null);
        defer allocator.free(extra_headers);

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
            .extra_headers = extra_headers,
            .response_writer = &response_body.writer,
        }) catch |err| {
            if (request.error_detail) |d| {
                d.setFmt("could not reach {s} ({s})", .{ self.config.base_url, @errorName(err) });
            }
            return http_stream.mapClientError(err);
        };
        const elapsed_ms = provider_mod.elapsedMsSince(io, started_at);

        try http_stream.checkHttpStatus(allocator, fetch_result.status, request.error_detail, response_body.written(), auth_hint);
        var response = try parseChatResponse(allocator, self.config.model, response_body.written());
        response.duration_ms = elapsed_ms;
        return response;
    }

    fn completeStreaming(
        self: *const OpenAiCompatProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        url: []const u8,
        body: []const u8,
        auth_header: ?[]const u8,
        sink: provider_mod.StreamSink,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        const error_detail = request.error_detail;
        const uri = std.Uri.parse(url) catch return error.InvalidResponse;

        var client: std.http.Client = .{
            .allocator = allocator,
            .io = io,
        };
        defer client.deinit();

        const extra_headers = try allocRequestHeaders(
            allocator,
            "text/event-stream, application/json",
            self.config.extra_headers,
            auth_header != null,
        );
        defer allocator.free(extra_headers);

        const started_at = std.Io.Clock.awake.now(io);
        var req = client.request(.POST, uri, .{
            .redirect_behavior = .init(3),
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = if (auth_header) |header| .{ .override = header } else .omit,
            },
            .extra_headers = extra_headers,
        }) catch |err| {
            if (error_detail) |d| d.setFmt("could not reach {s} ({s})", .{ self.config.base_url, @errorName(err) });
            return http_stream.mapClientError(err);
        };
        defer req.deinit();

        try http_stream.sendRequestBody(&req, body);

        var redirect_buf: [4096]u8 = undefined;
        var http_response = req.receiveHead(&redirect_buf) catch |err| {
            if (error_detail) |d| d.setFmt("could not read response from {s} ({s})", .{ self.config.base_url, @errorName(err) });
            return http_stream.mapClientError(err);
        };
        try http_stream.checkHttpResponseStatus(allocator, &http_response, error_detail, auth_hint);
        const is_event_stream = http_stream.contentTypeStartsWith(http_response.head.content_type, "text/event-stream");

        var body_reader: http_stream.BodyReader = undefined;
        const reader = try body_reader.initWithActivity(allocator, &http_response, request.stream_activity);
        defer body_reader.deinit(allocator);

        if (!is_event_stream) {
            var response_body: std.Io.Writer.Allocating = .init(allocator);
            defer response_body.deinit();
            _ = reader.streamRemaining(&response_body.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => return error.Unavailable,
            };
            var response = try parseChatResponse(allocator, self.config.model, response_body.written());
            errdefer response.deinit(allocator);
            if (response.text.len > 0 and !sink.emit(response.text)) {
                return error.Cancelled;
            }
            response.duration_ms = provider_mod.elapsedMsSince(io, started_at);
            return response;
        }

        var sse = SseAccumulator.init(allocator);
        defer sse.deinit();

        try http_stream.drainSseLines(allocator, reader, &sse, sink, request.reasoning_sink);

        var response = try sse.toResponse(allocator, self.config.model);
        response.duration_ms = provider_mod.elapsedMsSince(io, started_at);
        return response;
    }

    pub fn fetchModelInfos(
        self: *const OpenAiCompatProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) ChatProvider.Error![]ModelInfo {
        if (self.config.base_url.len == 0) return error.InvalidResponse;
        const url = try modelsUrl(allocator, self.config.base_url);
        defer allocator.free(url);

        const auth_header = try bearerHeaderValue(allocator, self.config.api_key);
        defer if (auth_header) |header| allocator.free(header);

        var client: std.http.Client = .{
            .allocator = allocator,
            .io = io,
        };
        defer client.deinit();

        var response_body: std.Io.Writer.Allocating = .init(allocator);
        defer response_body.deinit();

        const extra_headers = try allocRequestHeaders(
            allocator,
            "application/json",
            self.config.extra_headers,
            auth_header != null,
        );
        defer allocator.free(extra_headers);

        const fetch_result = client.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .headers = .{
                .authorization = if (auth_header) |header| .{ .override = header } else .omit,
            },
            .extra_headers = extra_headers,
            .response_writer = &response_body.writer,
        }) catch |err| return http_stream.mapClientError(err);

        try http_stream.mapHttpStatus(fetch_result.status);
        return parseModelsInfoResponse(allocator, response_body.written());
    }

    pub fn fetchModels(
        self: *OpenAiCompatProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) ChatProvider.Error![][]u8 {
        const infos = try self.fetchModelInfos(allocator, io);
        var moved: usize = 0;
        errdefer {
            for (infos[moved..]) |info| info.deinit(allocator);
            allocator.free(infos);
        }
        if (self.config.model.len > 0) {
            self.context_cache.put(io, self.config.model, lookupModelContextWindow(infos, self.config.model));
        }
        const ids = try allocator.alloc([]u8, infos.len);
        for (infos, 0..) |info, idx| {
            ids[idx] = info.id;
            moved += 1;
        }
        allocator.free(infos);
        return ids;
    }

    pub fn discoverContextWindowTokens(
        self: *OpenAiCompatProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) ?usize {
        if (self.config.base_url.len == 0) return null;
        const cached = self.context_cache.get(io, self.config.model);
        if (cached.hit) return cached.value;

        const infos = self.fetchModelInfos(allocator, io) catch |err| {
            if (err != error.OutOfMemory) {
                self.context_cache.put(io, self.config.model, null);
            }
            return null;
        };
        defer provider_mod.freeModelInfos(allocator, infos);

        const resolved = lookupModelContextWindow(infos, self.config.model);
        self.context_cache.put(io, self.config.model, resolved);
        return resolved;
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

    pub fn cachedContextWindowTokens(self: *OpenAiCompatProvider, io: std.Io) ?usize {
        const cached = self.context_cache.get(io, self.config.model);
        return if (cached.hit) cached.value else null;
    }

    fn cachedContextWindowTokensErased(ptr: *anyopaque, io: std.Io) ?usize {
        const self: *OpenAiCompatProvider = @ptrCast(@alignCast(ptr));
        return self.cachedContextWindowTokens(io);
    }

    fn contextWindowTokensErased(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) ?usize {
        const self: *OpenAiCompatProvider = @ptrCast(@alignCast(ptr));
        return self.discoverContextWindowTokens(allocator, io);
    }

    fn endpointUrlErased(ptr: *anyopaque) ?[]const u8 {
        const self: *const OpenAiCompatProvider = @ptrCast(@alignCast(ptr));
        return if (self.config.base_url.len > 0) self.config.base_url else null;
    }
};

pub fn chatCompletionsUrl(allocator: std.mem.Allocator, base_url: []const u8) error{OutOfMemory}![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_url, "/");
    return std.fmt.allocPrint(allocator, "{s}/chat/completions", .{trimmed});
}

pub fn modelsUrl(allocator: std.mem.Allocator, base_url: []const u8) error{OutOfMemory}![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_url, "/");
    return std.fmt.allocPrint(allocator, "{s}/models", .{trimmed});
}

pub fn parseModelsInfoResponse(allocator: std.mem.Allocator, body: []const u8) ChatProvider.Error![]ModelInfo {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return error.InvalidResponse;
    defer parsed.deinit();
    return model_catalog.collectModelInfos(allocator, parsed.value, "data", &.{"id"});
}

pub fn lookupModelContextWindow(infos: []const ModelInfo, model_name: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, model_name, " \t\r\n");
    if (trimmed.len == 0) {
        return if (infos.len == 1) infos[0].context_window_tokens else null;
    }
    for (infos) |info| {
        if (std.mem.eql(u8, info.id, trimmed)) return info.context_window_tokens;
    }
    for (infos) |info| {
        if (std.ascii.eqlIgnoreCase(info.id, trimmed)) return info.context_window_tokens;
    }
    if (std.mem.indexOfScalar(u8, trimmed, '/')) |slash| {
        const bare = trimmed[slash + 1 ..];
        if (bare.len > 0) {
            for (infos) |info| {
                if (std.mem.eql(u8, info.id, bare)) return info.context_window_tokens;
            }
            for (infos) |info| {
                if (std.ascii.eqlIgnoreCase(info.id, bare)) return info.context_window_tokens;
            }
        }
    }
    return null;
}

pub fn parseModelsResponse(allocator: std.mem.Allocator, body: []const u8) ChatProvider.Error![][]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return error.InvalidResponse;
    defer parsed.deinit();
    return model_catalog.collectModelIds(allocator, parsed.value, "data", &.{"id"});
}

fn allocRequestHeaders(
    allocator: std.mem.Allocator,
    default_accept: ?[]const u8,
    custom_headers: []const std.http.Header,
    has_bearer_auth: bool,
) error{OutOfMemory}![]std.http.Header {
    var headers: std.ArrayList(std.http.Header) = .empty;
    errdefer headers.deinit(allocator);

    var custom_has_accept = false;
    for (custom_headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "accept")) {
            custom_has_accept = true;
            break;
        }
    }
    if (default_accept) |accept| {
        if (!custom_has_accept) {
            try headers.append(allocator, .{ .name = "accept", .value = accept });
        }
    }
    for (custom_headers) |header| {
        if (header.name.len == 0) continue;
        if (has_bearer_auth and std.ascii.eqlIgnoreCase(header.name, "authorization")) continue;
        if (std.ascii.eqlIgnoreCase(header.name, "content-type")) continue;
        try headers.append(allocator, header);
    }
    return headers.toOwnedSlice(allocator);
}

pub fn encodeChatRequest(
    allocator: std.mem.Allocator,
    model: []const u8,
    request: ChatRequest,
) error{OutOfMemory}![]u8 {
    return encodeChatRequestWithMode(allocator, model, request, .reasoning_effort);
}

pub fn encodeChatRequestWithMode(
    allocator: std.mem.Allocator,
    model: []const u8,
    request: ChatRequest,
    reasoning_mode: ReasoningMode,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;

    jw.objectField("model") catch return error.OutOfMemory;
    jw.write(model) catch return error.OutOfMemory;

    jw.objectField("messages") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    for (request.messages) |message| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("role") catch return error.OutOfMemory;
        jw.write(message.role.wireName()) catch return error.OutOfMemory;

        if (message.role == .assistant) {
            if (message.reasoning) |reasoning| {
                if (reasoning.len > 0) {
                    jw.objectField("reasoning_content") catch return error.OutOfMemory;
                    jw.write(reasoning) catch return error.OutOfMemory;
                }
            }
        }

        if (message.role == .assistant and message.tool_calls.len > 0) {
            jw.objectField("content") catch return error.OutOfMemory;
            if (message.content.len > 0) {
                jw.write(message.content) catch return error.OutOfMemory;
            } else {
                jw.write(null) catch return error.OutOfMemory;
            }
            jw.objectField("tool_calls") catch return error.OutOfMemory;
            jw.beginArray() catch return error.OutOfMemory;
            for (message.tool_calls) |tc| {
                jw.beginObject() catch return error.OutOfMemory;
                jw.objectField("id") catch return error.OutOfMemory;
                jw.write(tc.id) catch return error.OutOfMemory;
                jw.objectField("type") catch return error.OutOfMemory;
                jw.write("function") catch return error.OutOfMemory;
                jw.objectField("function") catch return error.OutOfMemory;
                jw.beginObject() catch return error.OutOfMemory;
                jw.objectField("name") catch return error.OutOfMemory;
                jw.write(tc.name) catch return error.OutOfMemory;
                jw.objectField("arguments") catch return error.OutOfMemory;
                jw.write(tc.arguments) catch return error.OutOfMemory;
                jw.endObject() catch return error.OutOfMemory;
                jw.endObject() catch return error.OutOfMemory;
            }
            jw.endArray() catch return error.OutOfMemory;
        } else {
            jw.objectField("content") catch return error.OutOfMemory;
            if (message.role == .user and message.images.len > 0) {
                jw.beginArray() catch return error.OutOfMemory;
                if (message.content.len > 0) {
                    jw.write(.{ .type = "text", .text = message.content }) catch return error.OutOfMemory;
                }
                for (message.images) |attachment| {
                    const url = try provider_mod.allocImageDataUrl(allocator, attachment);
                    defer allocator.free(url);
                    jw.write(.{ .type = "image_url", .image_url = .{ .url = url } }) catch return error.OutOfMemory;
                }
                jw.endArray() catch return error.OutOfMemory;
            } else {
                jw.write(message.content) catch return error.OutOfMemory;
            }
            if (message.role == .tool) {
                if (message.tool_call_id) |call_id| {
                    jw.objectField("tool_call_id") catch return error.OutOfMemory;
                    jw.write(call_id) catch return error.OutOfMemory;
                }
            }
        }
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;

    if (request.tools.len > 0) {
        jw.objectField("tools") catch return error.OutOfMemory;
        jw.beginArray() catch return error.OutOfMemory;
        for (request.tools) |tool| {
            jw.beginObject() catch return error.OutOfMemory;
            jw.objectField("type") catch return error.OutOfMemory;
            jw.write("function") catch return error.OutOfMemory;
            jw.objectField("function") catch return error.OutOfMemory;
            jw.beginObject() catch return error.OutOfMemory;
            jw.objectField("name") catch return error.OutOfMemory;
            jw.write(tool.name) catch return error.OutOfMemory;
            jw.objectField("description") catch return error.OutOfMemory;
            jw.write(tool.description) catch return error.OutOfMemory;
            jw.objectField("parameters") catch return error.OutOfMemory;
            jw.beginWriteRaw() catch return error.OutOfMemory;
            jw.writer.writeAll(tool.parameters_json) catch return error.OutOfMemory;
            jw.endWriteRaw();
            jw.endObject() catch return error.OutOfMemory;
            jw.endObject() catch return error.OutOfMemory;
        }
        jw.endArray() catch return error.OutOfMemory;
    }

    if (request.reasoning_effort) |effort| {
        switch (reasoning_mode) {
            .reasoning_effort => {
                jw.objectField("reasoning_effort") catch return error.OutOfMemory;
                jw.write(effort.wireName()) catch return error.OutOfMemory;
            },
            .chat_template_kwargs => {
                jw.objectField("chat_template_kwargs") catch return error.OutOfMemory;
                jw.beginObject() catch return error.OutOfMemory;
                jw.objectField("enable_thinking") catch return error.OutOfMemory;
                jw.write(effort != .none) catch return error.OutOfMemory;
                jw.endObject() catch return error.OutOfMemory;
            },
            .reasoning_object => {
                jw.objectField("reasoning") catch return error.OutOfMemory;
                jw.beginObject() catch return error.OutOfMemory;
                jw.objectField("effort") catch return error.OutOfMemory;
                jw.write(effort.wireName()) catch return error.OutOfMemory;
                jw.endObject() catch return error.OutOfMemory;
            },
            .omit => {},
        }
    }

    if (request.prompt_cache_key) |cache_key| {
        if (cache_key.len > 0) {
            jw.objectField("prompt_cache_key") catch return error.OutOfMemory;
            jw.write(cache_key) catch return error.OutOfMemory;
        }
    }

    const streaming = request.stream_sink != null;
    jw.objectField("stream") catch return error.OutOfMemory;
    jw.write(streaming) catch return error.OutOfMemory;
    if (streaming) {
        jw.objectField("stream_options") catch return error.OutOfMemory;
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("include_usage") catch return error.OutOfMemory;
        jw.write(true) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endObject() catch return error.OutOfMemory;

    return out.toOwnedSlice();
}

const WireToolFunction = struct {
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const WireResponseToolCall = struct {
    id: ?[]const u8 = null,
    function: ?WireToolFunction = null,
};

const WireResponseMessage = struct {
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    tool_calls: []const WireResponseToolCall = &.{},
};

const WireChoice = struct {
    message: ?WireResponseMessage = null,
    finish_reason: ?[]const u8 = null,
};

fn parseFinishReason(finish_reason: ?[]const u8) ?provider_mod.StopReason {
    return provider_mod.StopReason.fromOpenAiFinishReason(finish_reason);
}

const WirePromptDetails = struct {
    cached_tokens: ?u64 = null,
};

const WireCompletionDetails = struct {
    reasoning_tokens: ?u64 = null,
};

const WireUsage = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    prompt_tokens_details: ?WirePromptDetails = null,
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
    const stop_reason = parseFinishReason(parsed.value.choices[0].finish_reason);
    if (message.content == null and message.tool_calls.len == 0) {
        const classified = if (stop_reason) |reason| reason.isProviderBlock() or reason == .max_tokens else false;
        if (!classified) return error.InvalidResponse;
    }
    const content = message.content orelse "";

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
        break :blk try allocator.dupe(u8, text);
    } else null;
    errdefer if (owned_reasoning) |r| allocator.free(r);

    var tool_calls_list: std.ArrayList(provider_mod.ToolCall) = .empty;
    errdefer {
        for (tool_calls_list.items) |tc| tc.deinit(allocator);
        tool_calls_list.deinit(allocator);
    }
    for (message.tool_calls, 0..) |wire_tc, idx| {
        const func = wire_tc.function orelse continue;
        const func_name = func.name orelse continue;
        if (func_name.len == 0) continue;

        const id = if (wire_tc.id) |raw_id|
            if (raw_id.len > 0) try allocator.dupe(u8, raw_id) else try std.fmt.allocPrint(allocator, "call_{d}", .{idx})
        else
            try std.fmt.allocPrint(allocator, "call_{d}", .{idx});
        errdefer allocator.free(id);

        const name = try allocator.dupe(u8, func_name);
        errdefer allocator.free(name);
        const arguments = try allocator.dupe(u8, func.arguments orelse "{}");
        try tool_calls_list.append(allocator, .{
            .id = id,
            .name = name,
            .arguments = arguments,
        });
    }

    const usage: provider_mod.Usage = if (parsed.value.usage) |u| .{
        .prompt_tokens = u.prompt_tokens,
        .completion_tokens = u.completion_tokens,
        .reasoning_tokens = if (u.completion_tokens_details) |d| d.reasoning_tokens else null,
        .cached_tokens = if (u.prompt_tokens_details) |d| d.cached_tokens else null,
    } else .{};

    return .{
        .model = owned_model,
        .text = owned_text,
        .reasoning = owned_reasoning,
        .tool_calls = try tool_calls_list.toOwnedSlice(allocator),
        .usage = usage,
        .stop_reason = stop_reason,
    };
}

fn bearerHeaderValue(allocator: std.mem.Allocator, api_key: ?[]const u8) error{OutOfMemory}!?[]u8 {
    const key = api_key orelse return null;
    if (key.len == 0) return null;
    return try std.fmt.allocPrint(allocator, "Bearer {s}", .{key});
}

const WireStreamToolCall = struct {
    index: usize = 0,
    id: ?[]const u8 = null,
    function: ?WireToolFunction = null,
};

const WireStreamDelta = struct {
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    tool_calls: []const WireStreamToolCall = &.{},
};

const WireStreamChoice = struct {
    delta: ?WireStreamDelta = null,
    finish_reason: ?[]const u8 = null,
};

const WireStreamChunk = struct {
    model: ?[]const u8 = null,
    choices: []const WireStreamChoice = &.{},
    usage: ?WireUsage = null,
};

const PendingToolCall = struct {
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *PendingToolCall, allocator: std.mem.Allocator) void {
        self.id.deinit(allocator);
        self.name.deinit(allocator);
        self.arguments.deinit(allocator);
    }
};

pub const SseAccumulator = struct {
    allocator: std.mem.Allocator,
    model: ?[]u8 = null,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tool_calls: std.ArrayList(PendingToolCall) = .empty,
    usage: provider_mod.Usage = .{},
    stop_reason: ?provider_mod.StopReason = null,
    saw_chunk: bool = false,

    pub fn init(allocator: std.mem.Allocator) SseAccumulator {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SseAccumulator) void {
        if (self.model) |model| self.allocator.free(model);
        self.text.deinit(self.allocator);
        self.reasoning.deinit(self.allocator);
        for (self.tool_calls.items) |*tc| tc.deinit(self.allocator);
        self.tool_calls.deinit(self.allocator);
    }

    pub fn feedLine(
        self: *SseAccumulator,
        line: []const u8,
        sink: ?provider_mod.StreamSink,
        reasoning_sink: ?provider_mod.StreamSink,
    ) ChatProvider.Error!http_stream.SseStatus {
        const payload = switch (http_stream.SseLine.parse(line)) {
            .ignore => return .more,
            .done => return .done,
            .data => |data| data,
        };

        const parsed = std.json.parseFromSlice(WireStreamChunk, self.allocator, payload, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        defer parsed.deinit();

        self.saw_chunk = true;

        if (parsed.value.model) |model| {
            if (model.len > 0 and self.model == null) {
                self.model = try self.allocator.dupe(u8, model);
            }
        }

        if (parsed.value.usage) |u| {
            self.usage = .{
                .prompt_tokens = u.prompt_tokens,
                .completion_tokens = u.completion_tokens,
                .reasoning_tokens = if (u.completion_tokens_details) |d| d.reasoning_tokens else null,
                .cached_tokens = if (u.prompt_tokens_details) |d| d.cached_tokens else null,
            };
        }

        if (self.stop_reason != null) return .drain_usage;
        if (parsed.value.choices.len > 0) {
            if (parsed.value.choices[0].finish_reason) |reason| {
                if (std.mem.trim(u8, reason, " \t\r\n").len > 0) self.stop_reason = parseFinishReason(reason);
            }
            if (parsed.value.choices[0].delta) |delta| {
                if (delta.reasoning orelse delta.reasoning_content) |reasoning_chunk| {
                    if (reasoning_chunk.len > 0) {
                        try self.reasoning.appendSlice(self.allocator, reasoning_chunk);
                        if (reasoning_sink) |r_sink| {
                            if (!r_sink.emit(reasoning_chunk)) return error.Cancelled;
                        }
                    }
                }
                if (delta.content) |content_chunk| {
                    if (content_chunk.len > 0) {
                        try self.text.appendSlice(self.allocator, content_chunk);
                        if (sink) |active_sink| {
                            if (!active_sink.emit(content_chunk)) return error.Cancelled;
                        }
                    }
                }
                for (delta.tool_calls) |tc_delta| {
                    while (self.tool_calls.items.len <= tc_delta.index) {
                        try self.tool_calls.append(self.allocator, .{});
                    }
                    var slot = &self.tool_calls.items[tc_delta.index];
                    if (tc_delta.id) |id| {
                        if (id.len > 0) {
                            slot.id.clearRetainingCapacity();
                            try slot.id.appendSlice(self.allocator, id);
                        }
                    }
                    if (tc_delta.function) |func| {
                        if (func.name) |name| {
                            if (name.len > 0) try slot.name.appendSlice(self.allocator, name);
                        }
                        if (func.arguments) |args| {
                            if (args.len > 0) try slot.arguments.appendSlice(self.allocator, args);
                        }
                    }
                }
            }
        }

        return if (self.stop_reason != null) .drain_usage else .more;
    }

    pub fn toResponse(
        self: *SseAccumulator,
        allocator: std.mem.Allocator,
        fallback_model: []const u8,
    ) ChatProvider.Error!ChatResponse {
        if (!self.saw_chunk) return error.InvalidResponse;

        const model_name = self.model orelse fallback_model;
        const owned_model = try allocator.dupe(u8, model_name);
        errdefer allocator.free(owned_model);
        const owned_text = try allocator.dupe(u8, self.text.items);
        errdefer allocator.free(owned_text);

        const trimmed_reasoning = std.mem.trim(u8, self.reasoning.items, " \t\r\n");
        const owned_reasoning = if (trimmed_reasoning.len > 0)
            try allocator.dupe(u8, self.reasoning.items)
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
            const id = if (slot.id.items.len > 0)
                try allocator.dupe(u8, slot.id.items)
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

test "content_filter and length survive empty chat-completions bodies" {
    const allocator = std.testing.allocator;

    const filtered = try parseChatResponse(allocator, "m",
        \\{"choices":[{"message":{"content":null},"finish_reason":"content_filter"}]}
    );
    defer filtered.deinit(allocator);
    try std.testing.expectEqualStrings("", filtered.text);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .content_filtered), filtered.stop_reason);
    try std.testing.expect(filtered.stop_reason.?.isProviderBlock());

    const refused = try parseChatResponse(allocator, "m",
        \\{"choices":[{"message":{"content":"I can't help with that."},"finish_reason":"content_filter"}]}
    );
    defer refused.deinit(allocator);
    try std.testing.expectEqualStrings("I can't help with that.", refused.text);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .content_filtered), refused.stop_reason);

    const cut = try parseChatResponse(allocator, "m",
        \\{"choices":[{"message":{"content":null},"finish_reason":"length"}]}
    );
    defer cut.deinit(allocator);
    try std.testing.expectEqualStrings("", cut.text);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .max_tokens), cut.stop_reason);

    var sse = SseAccumulator.init(allocator);
    defer sse.deinit();
    const lines = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"content_filter\"}]}",
        "data: [DONE]",
    };
    for (lines) |line| {
        if (try sse.feedLine(line, null, null) == .done) break;
    }
    const streamed = try sse.toResponse(allocator, "fallback");
    defer streamed.deinit(allocator);
    try std.testing.expectEqualStrings("", streamed.text);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .content_filtered), streamed.stop_reason);
    try std.testing.expect(streamed.stop_reason.?.isProviderBlock());
}

const StubHttpServer = struct {
    server: std.Io.net.Server,
    io: std.Io,
    status: std.http.Status,
    response_body: []const u8,
    response_content_type: []const u8 = "application/json",
    response_content_encoding: []const u8 = "identity",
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
                .{ .name = "content-type", .value = self.response_content_type },
                .{ .name = "content-encoding", .value = self.response_content_encoding },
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

test "returns Unauthorized with the API key hint for buffered and streaming requests" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Sink = struct {
        fn onDelta(ctx: *anyopaque, _: []const u8) bool {
            const emitted: *bool = @ptrCast(@alignCast(ctx));
            emitted.* = true;
            return true;
        }
    };

    for ([_]bool{ false, true }) |streaming| {
        var stub = try StubHttpServer.start(io, .unauthorized, "{\"error\":\"invalid key\"}");
        defer stub.deinit();
        const server_thread = try std.Thread.spawn(.{}, StubHttpServer.serveOnce, .{&stub});
        defer server_thread.join();

        var url_buf: [64]u8 = undefined;
        const base_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{stub.port()});
        var concrete = OpenAiCompatProvider.init(.{ .base_url = base_url, .model = "qwen2.5", .api_key = "bad-key" });
        const messages = [_]Message{.{ .role = .user, .content = "ping" }};
        var detail = provider_mod.ErrorDetail{};
        var emitted = false;

        try std.testing.expectError(error.Unauthorized, concrete.complete(allocator, io, .{
            .messages = &messages,
            .stream_sink = if (streaming) .{ .ctx = &emitted, .onDelta = Sink.onDelta } else null,
            .error_detail = &detail,
        }));
        try std.testing.expectEqualStrings("HTTP 401: invalid key (check SIMPLEX_API_KEY / OPENAI_API_KEY)", detail.slice());
        try std.testing.expect(!emitted);
    }
}

test "SSE accumulator streams content deltas, preserves reasoning, and honors sink cancellation" {
    const allocator = std.testing.allocator;
    const SinkCollector = struct {
        out: std.ArrayList(u8) = .empty,
        allocator: std.mem.Allocator,
        cancel_after: ?usize = null,

        fn onDelta(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.out.appendSlice(self.allocator, chunk) catch return false;
            if (self.cancel_after) |limit| {
                if (self.out.items.len >= limit) return false;
            }
            return true;
        }
    };

    var collector = SinkCollector{ .allocator = allocator };
    defer collector.out.deinit(allocator);
    const sink = provider_mod.StreamSink{
        .ctx = &collector,
        .onDelta = SinkCollector.onDelta,
    };

    const messages = [_]Message{.{ .role = .user, .content = "hi" }};
    const encoded = try encodeChatRequest(allocator, "inkling-2-mini", .{
        .messages = &messages,
        .stream_sink = sink,
    });
    defer allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"stream\":true") != null);

    var sse = SseAccumulator.init(allocator);
    defer sse.deinit();

    const lines = [_][]const u8{
        ": keepalive",
        "data: {\"model\":\"inkling-2-mini\",\"choices\":[{\"delta\":{\"reasoning\":\"think \"}}]}",
        "data: {\"choices\":[{\"delta\":{\"content\":\"First block.\\n\\n\"}}]}",
        "data: {\"choices\":[{\"delta\":{\"content\":\"Second block.\"}}]}",
        "data: [DONE]",
    };
    for (lines) |line| {
        const status = try sse.feedLine(line, sink, null);
        if (status == .done) break;
    }

    const response = try sse.toResponse(allocator, "fallback");
    defer response.deinit(allocator);

    try std.testing.expectEqualStrings("inkling-2-mini", response.model);
    try std.testing.expectEqualStrings("First block.\n\nSecond block.", response.text);
    try std.testing.expectEqualStrings("First block.\n\nSecond block.", collector.out.items);
    try std.testing.expectEqualStrings("think ", response.reasoning.?);

    var cancel_collector = SinkCollector{ .allocator = allocator, .cancel_after = 3 };
    defer cancel_collector.out.deinit(allocator);
    const cancel_sink = provider_mod.StreamSink{
        .ctx = &cancel_collector,
        .onDelta = SinkCollector.onDelta,
    };
    var cancel_sse = SseAccumulator.init(allocator);
    defer cancel_sse.deinit();
    try std.testing.expectError(
        error.Cancelled,
        cancel_sse.feedLine("data: {\"choices\":[{\"delta\":{\"content\":\"abort\"}}]}", cancel_sink, null),
    );
}

test "chat SSE accepts a final sentinel or finish reason and drains trailing usage" {
    const allocator = std.testing.allocator;
    const text = "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}\r\n\r\n";
    const stop = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}";
    const usage = "\ndata: {\"choices\":[],\"usage\":{\"completion_tokens\":7}}";
    const Case = struct { body: []const u8, reason: ?provider_mod.StopReason, tokens: ?u64 = null };
    for ([_]Case{
        .{ .body = text ++ "data: [DONE]", .reason = null },
        .{ .body = text ++ stop, .reason = .end_turn },
        .{ .body = text ++ stop ++ usage, .reason = .end_turn, .tokens = 7 },
        .{ .body = text ++ stop ++ usage ++ "\n\ndata: [DONE]", .reason = .end_turn, .tokens = 7 },
        .{ .body = text ++ "data: {\"choices\":[{\"finish_reason\":\"length\"}]}\n\n", .reason = .max_tokens },
        .{ .body = text ++ "data: {\"choices\":[{\"finish_reason\":\"content_filter\"}]}", .reason = .content_filtered },
    }) |case| {
        var reader = std.Io.Reader.fixed(case.body);
        var sse = SseAccumulator.init(allocator);
        defer sse.deinit();
        try http_stream.drainSseLines(allocator, &reader, &sse, null, null);
        const response = try sse.toResponse(allocator, "fixture");
        defer response.deinit(allocator);
        try std.testing.expectEqualStrings("OK", response.text);
        try std.testing.expectEqual(case.reason, response.stop_reason);
        try std.testing.expectEqual(case.tokens, response.usage.completion_tokens);
    }
}

test "chat SSE does not mistake usage or an empty finish reason for completion" {
    const allocator = std.testing.allocator;
    var reader = std.Io.Reader.fixed(
        \\data: {"choices":[{"delta":{"content":"partial"},"finish_reason":""}]}
        \\data: {"choices":[],"usage":{"completion_tokens":7}}
    );
    var sse = SseAccumulator.init(allocator);
    defer sse.deinit();
    try std.testing.expectError(error.StreamInterrupted, http_stream.drainSseLines(allocator, &reader, &sse, null, null));
}

test "streams gzip SSE responses over HTTP and falls back cleanly when server returns JSON" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Collector = struct {
        allocator: std.mem.Allocator,
        received: std.ArrayList(u8) = .empty,

        fn onDelta(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.received.appendSlice(self.allocator, chunk) catch return false;
            return true;
        }
    };

    const sse_body =
        "data: {\"model\":\"inkling-2-mini\",\"choices\":[{\"delta\":{\"content\":\"Block 1.\\n\\n\"}}]}\r\n\r\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"Block 2.\"}}]}\r\n\r\n" ++
        "data: [DONE]\r\ndata: must not be parsed\r\n";

    var gzip_buf: [512]u8 = undefined;
    var gzip_writer: std.Io.Writer = .fixed(&gzip_buf);
    var compress_buf: [256]u8 = undefined;
    var gzip = try std.compress.flate.Compress.Raw.init(&gzip_writer, &compress_buf, .gzip);
    try gzip.writer.writeAll(sse_body);
    try gzip.finish();

    var sse_stub = try StubHttpServer.start(io, .ok, gzip_writer.buffered());
    sse_stub.response_content_type = "text/event-stream; charset=utf-8";
    sse_stub.response_content_encoding = "gzip";
    defer sse_stub.deinit();

    const sse_thread = try std.Thread.spawn(.{}, StubHttpServer.serveOnce, .{&sse_stub});
    var url_buf: [64]u8 = undefined;
    const sse_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{sse_stub.port()});

    var sse_provider = OpenAiCompatProvider.init(.{ .base_url = sse_url, .model = "fallback" });
    var sse_collector = Collector{ .allocator = allocator };
    defer sse_collector.received.deinit(allocator);

    const messages = [_]Message{.{ .role = .user, .content = "hi" }};
    const sse_response = try sse_provider.chatProvider().complete(allocator, io, .{
        .messages = &messages,
        .stream_sink = .{ .ctx = &sse_collector, .onDelta = Collector.onDelta },
    });
    defer sse_response.deinit(allocator);
    sse_thread.join();

    try std.testing.expectEqualStrings("inkling-2-mini", sse_response.model);
    try std.testing.expectEqualStrings("Block 1.\n\nBlock 2.", sse_response.text);
    try std.testing.expectEqualStrings("Block 1.\n\nBlock 2.", sse_collector.received.items);

    const json_body = "{\"model\":\"qwen2.5\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"full json\"}}]}";
    var json_stub = try StubHttpServer.start(io, .ok, json_body);
    defer json_stub.deinit();

    const json_thread = try std.Thread.spawn(.{}, StubHttpServer.serveOnce, .{&json_stub});
    const json_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{json_stub.port()});

    var json_provider = OpenAiCompatProvider.init(.{ .base_url = json_url, .model = "fallback" });
    var json_collector = Collector{ .allocator = allocator };
    defer json_collector.received.deinit(allocator);

    const json_response = try json_provider.chatProvider().complete(allocator, io, .{
        .messages = &messages,
        .stream_sink = .{ .ctx = &json_collector, .onDelta = Collector.onDelta },
    });
    defer json_response.deinit(allocator);
    json_thread.join();

    try std.testing.expectEqualStrings("full json", json_response.text);
    try std.testing.expectEqualStrings("full json", json_collector.received.items);
}

test "encodes OpenAI tool schemas and tool messages and parses streaming tool_calls deltas" {
    const allocator = std.testing.allocator;
    const calls = [_]provider_mod.ToolCall{
        .{
            .id = @constCast("call_1"),
            .name = @constCast("bash"),
            .arguments = @constCast("{\"command\":\"pwd\"}"),
        },
    };
    const messages = [_]Message{
        .{ .role = .user, .content = "where am i?" },
        .{ .role = .assistant, .content = "", .tool_calls = &calls },
        .{ .role = .tool, .content = "{\"exit_code\":0,\"stdout\":\"/tmp\\n\"}", .tool_call_id = "call_1", .tool_name = "bash" },
    };
    const tools = [_]provider_mod.ToolDefinition{
        .{
            .name = "bash",
            .description = "Run shell command",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}}",
        },
    };

    const encoded = try encodeChatRequest(allocator, "inkling-2-mini", .{
        .messages = &messages,
        .tools = &tools,
    });
    defer allocator.free(encoded);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("bash", parsed.value.object.get("tools").?.array.items[0].object.get("function").?.object.get("name").?.string);
    const wire_msgs = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("call_1", wire_msgs[1].object.get("tool_calls").?.array.items[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("call_1", wire_msgs[2].object.get("tool_call_id").?.string);

    var sse = SseAccumulator.init(allocator);
    defer sse.deinit();
    const lines = [_][]const u8{
        "data: {\"model\":\"inkling-2-mini\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_9\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"ls\\\"}\"}}]}}]}",
        "data: [DONE]",
    };
    for (lines) |line| {
        if (try sse.feedLine(line, null, null) == .done) break;
    }
    const response = try sse.toResponse(allocator, "fallback");
    defer response.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.len);
    try std.testing.expectEqualStrings("call_9", response.tool_calls[0].id);
    try std.testing.expectEqualStrings("bash", response.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", response.tool_calls[0].arguments);
}

test "interleaved multi-index SSE tool calls keep distinct ids, names, and arguments without cross-merging" {
    const allocator = std.testing.allocator;
    var sse = SseAccumulator.init(allocator);
    defer sse.deinit();

    const lines = [_][]const u8{
        "data: {\"model\":\"inkling-2-mini\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_alpha\",\"function\":{\"name\":\"codemode\",\"arguments\":\"{\\\"code\\\":\\\"bash('touch \"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_beta\",\"function\":{\"name\":\"park\",\"arguments\":\"{\\\"reason\\\":\\\"wait\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"side_effect_0')\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"ing on review\\\"}\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"}\"}}]}}]}",
        "data: [DONE]",
    };

    for (lines) |line| {
        if (try sse.feedLine(line, null, null) == .done) break;
    }

    const response = try sse.toResponse(allocator, "fallback");
    defer response.deinit(allocator);

    try std.testing.expectEqualStrings("inkling-2-mini", response.model);
    try std.testing.expectEqual(@as(usize, 2), response.tool_calls.len);

    try std.testing.expectEqualStrings("call_alpha", response.tool_calls[0].id);
    try std.testing.expectEqualStrings("codemode", response.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"code\":\"bash('touch side_effect_0')\"}", response.tool_calls[0].arguments);

    try std.testing.expectEqualStrings("call_beta", response.tool_calls[1].id);
    try std.testing.expectEqualStrings("park", response.tool_calls[1].name);
    try std.testing.expectEqualStrings("{\"reason\":\"waiting on review\"}", response.tool_calls[1].arguments);
}

test "finish_reason length marks streamed and non-streamed tool calls as truncated" {
    const allocator = std.testing.allocator;

    var sse = SseAccumulator.init(allocator);
    defer sse.deinit();
    const lines = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"codemode\",\"arguments\":\"{\\\"code\\\":\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}",
        "data: [DONE]",
    };
    for (lines) |line| {
        if (try sse.feedLine(line, null, null) == .done) break;
    }
    const streamed = try sse.toResponse(allocator, "fallback");
    defer streamed.deinit(allocator);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .max_tokens), streamed.stop_reason);
    try std.testing.expect(streamed.hasTruncatedToolCalls());

    const complete = try parseChatResponse(allocator, "m",
        \\{"choices":[{"message":{"content":null,"tool_calls":[{"id":"c","function":{"name":"codemode","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}
    );
    defer complete.deinit(allocator);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .tool_use), complete.stop_reason);
    try std.testing.expect(!complete.hasTruncatedToolCalls());
}

test "encodes reasoning_effort in OpenAI-compat requests only when configured" {
    const allocator = std.testing.allocator;
    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};

    const with_effort = try encodeChatRequest(allocator, "inkling-2-mini", .{
        .messages = &msgs,
        .reasoning_effort = .medium,
    });
    defer allocator.free(with_effort);
    try std.testing.expect(std.mem.indexOf(u8, with_effort, "\"reasoning_effort\":\"medium\"") != null);

    const without_effort = try encodeChatRequest(allocator, "inkling-2-mini", .{
        .messages = &msgs,
    });
    defer allocator.free(without_effort);
    try std.testing.expect(std.mem.indexOf(u8, without_effort, "\"reasoning_effort\"") == null);
}

test "encodes assistant reasoning_content across tool-call turns when present" {
    const allocator = std.testing.allocator;
    const tool_calls = [_]provider_mod.ToolCall{.{
        .id = @constCast("call_r1"),
        .name = @constCast("codemode"),
        .arguments = @constCast("{\"code\":\"return 1;\"}"),
    }};
    const msgs = [_]Message{
        .{ .role = .user, .content = "solve it" },
        .{
            .role = .assistant,
            .content = "",
            .reasoning = "First inspect state, then compute.",
            .tool_calls = &tool_calls,
        },
        .{
            .role = .tool,
            .content = "{\"ok\":true,\"value\":\"1\"}",
            .tool_call_id = "call_r1",
            .tool_name = "codemode",
        },
    };
    const encoded = try encodeChatRequest(allocator, "inkling-2-mini", .{ .messages = &msgs });
    defer allocator.free(encoded);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});
    defer parsed.deinit();
    const wire_msgs = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings(
        "First inspect state, then compute.",
        wire_msgs[1].object.get("reasoning_content").?.string,
    );
    try std.testing.expect(wire_msgs[0].object.get("reasoning_content") == null);
}

test "chat completions send ordered image URL parts without changing text-only messages" {
    const allocator = std.testing.allocator;
    const messages = [_]Message{
        .{ .role = .user, .content = "plain text" },
        .{ .role = .user, .content = "compare", .images = &.{
            .{ .format = .png, .bytes = "\x00\xff" },
            .{ .format = .webp, .bytes = "abc" },
        } },
        .{ .role = .user, .content = "", .images = &.{.{ .format = .jpeg, .bytes = "\xff" }} },
    };
    const body = try encodeChatRequest(allocator, "vision", .{ .messages = &messages });
    defer allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();

    const wire_messages = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("plain text", wire_messages[0].object.get("content").?.string);
    const parts = wire_messages[1].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("text", parts[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("compare", parts[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("image_url", parts[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,AP8=", parts[1].object.get("image_url").?.object.get("url").?.string);
    try std.testing.expectEqualStrings("data:image/webp;base64,YWJj", parts[2].object.get("image_url").?.object.get("url").?.string);
    const image_only = wire_messages[2].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), image_only.len);
    try std.testing.expectEqualStrings("data:image/jpeg;base64,/w==", image_only[0].object.get("image_url").?.object.get("url").?.string);
}

test "encodeChatRequestWithMode adapts reasoning payload per dialect hint" {
    const allocator = std.testing.allocator;
    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};

    const default_body = try encodeChatRequestWithMode(allocator, "qwen4", .{
        .messages = &msgs,
        .reasoning_effort = .high,
    }, .reasoning_effort);
    defer allocator.free(default_body);
    try std.testing.expect(std.mem.indexOf(u8, default_body, "\"reasoning_effort\":\"high\"") != null);

    const kwargs_on = try encodeChatRequestWithMode(allocator, "qwen4", .{
        .messages = &msgs,
        .reasoning_effort = .medium,
    }, .chat_template_kwargs);
    defer allocator.free(kwargs_on);
    try std.testing.expect(std.mem.indexOf(u8, kwargs_on, "\"chat_template_kwargs\":{\"enable_thinking\":true}") != null);
    try std.testing.expect(std.mem.indexOf(u8, kwargs_on, "reasoning_effort") == null);

    const kwargs_off = try encodeChatRequestWithMode(allocator, "qwen4", .{
        .messages = &msgs,
        .reasoning_effort = .none,
    }, .chat_template_kwargs);
    defer allocator.free(kwargs_off);
    try std.testing.expect(std.mem.indexOf(u8, kwargs_off, "\"chat_template_kwargs\":{\"enable_thinking\":false}") != null);

    const obj_body = try encodeChatRequestWithMode(allocator, "qwen4", .{
        .messages = &msgs,
        .reasoning_effort = .max,
    }, .reasoning_object);
    defer allocator.free(obj_body);
    try std.testing.expect(std.mem.indexOf(u8, obj_body, "\"reasoning\":{\"effort\":\"xhigh\"}") != null);

    const omit_body = try encodeChatRequestWithMode(allocator, "qwen4", .{
        .messages = &msgs,
        .reasoning_effort = .high,
    }, .omit);
    defer allocator.free(omit_body);
    try std.testing.expect(std.mem.indexOf(u8, omit_body, "reasoning") == null);
    try std.testing.expect(std.mem.indexOf(u8, omit_body, "enable_thinking") == null);
}

test "parseModelsInfoResponse extracts vLLM, llama.cpp, and OpenRouter context-window limits" {
    const allocator = std.testing.allocator;
    const body =
        \\{
        \\  "object": "list",
        \\  "data": [
        \\    {"id": "qwen4-35b-a3b", "object": "model", "max_model_len": 262144},
        \\    {"id": "llama-runtime-capped", "max_model_len": 65536, "meta": {"n_ctx_train": 262144}},
        \\    {"id": "llama-train-only", "max_model_len": 0, "meta": {"n_ctx_train": 131072}},
        \\    {"id": "openrouter/qwen3-coder", "context_length": 262144, "top_provider": {"context_length": 131072}},
        \\    {"id": "generic-ctx-window", "context_window": 98304},
        \\    {"id": "no-limit-model"}
        \\  ]
        \\}
    ;

    const infos = try parseModelsInfoResponse(allocator, body);
    defer provider_mod.freeModelInfos(allocator, infos);

    try std.testing.expectEqual(@as(usize, 6), infos.len);
    try std.testing.expectEqual(@as(?usize, 262_144), lookupModelContextWindow(infos, "qwen4-35b-a3b"));
    try std.testing.expectEqual(@as(?usize, 262_144), lookupModelContextWindow(infos, "reef/qwen4-35b-a3b"));
    try std.testing.expectEqual(@as(?usize, 65_536), lookupModelContextWindow(infos, "llama-runtime-capped"));
    try std.testing.expectEqual(@as(?usize, 131_072), lookupModelContextWindow(infos, "llama-train-only"));
    try std.testing.expectEqual(@as(?usize, 131_072), lookupModelContextWindow(infos, "openrouter/qwen3-coder"));
    try std.testing.expectEqual(@as(?usize, 98_304), lookupModelContextWindow(infos, "generic-ctx-window"));
    try std.testing.expectEqual(@as(?usize, null), lookupModelContextWindow(infos, "no-limit-model"));
    try std.testing.expectEqual(@as(?usize, null), lookupModelContextWindow(infos, "missing-model"));
}

test "OpenAiCompatProvider discovers and caches context_window_tokens from /v1/models" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const ModelsServer = struct {
        server: std.Io.net.Server,
        hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        expected_hits: usize = 1,

        fn serve(self: *@This()) void {
            var served: usize = 0;
            while (served < self.expected_hits) : (served += 1) {
                var stream = self.server.accept(io) catch return;
                defer stream.close(io);
                var read_buf: [2048]u8 = undefined;
                var write_buf: [2048]u8 = undefined;
                var net_reader = stream.reader(io, &read_buf);
                var net_writer = stream.writer(io, &write_buf);
                var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
                var req = http_server.receiveHead() catch return;
                _ = self.hits.fetchAdd(1, .acq_rel);
                const payload = "{\"object\":\"list\",\"data\":[{\"id\":\"qwen4-35b-a3b\",\"max_model_len\":262144},{\"id\":\"small-model\",\"context_window\":32768}]}";
                req.respond(payload, .{
                    .status = .ok,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                }) catch return;
            }
        }
    };

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = ModelsServer{
        .server = try addr.listen(io, .{}),
        .expected_hits = 2,
    };
    defer srv.server.deinit(io);
    const port = srv.server.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, ModelsServer.serve, .{&srv});
    defer thread.join();

    const base_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1", .{port});
    defer allocator.free(base_url);

    var concrete = OpenAiCompatProvider.init(.{
        .base_url = base_url,
        .model = "qwen4-35b-a3b",
    });
    const chat = concrete.chatProvider();

    try std.testing.expectEqualStrings(base_url, chat.endpointUrl().?);
    try std.testing.expectEqual(@as(?usize, 262_144), chat.contextWindowTokens(allocator, io));
    try std.testing.expectEqual(@as(?usize, 262_144), chat.contextWindowTokens(allocator, io));
    try std.testing.expectEqual(@as(usize, 1), srv.hits.load(.acquire));

    concrete.config.model = "small-model";
    try std.testing.expectEqual(@as(?usize, 32_768), chat.contextWindowTokens(allocator, io));
    try std.testing.expectEqual(@as(usize, 2), srv.hits.load(.acquire));
}

test "encodeChatRequest emits prompt_cache_key only when non-empty" {
    const allocator = std.testing.allocator;
    const messages = [_]Message{.{ .role = .user, .content = "hello" }};

    const with_key = try encodeChatRequest(allocator, "qwen4-35b-a3b", .{
        .messages = &messages,
        .prompt_cache_key = "sess_affinity_42",
    });
    defer allocator.free(with_key);
    const parsed_with = try std.json.parseFromSlice(std.json.Value, allocator, with_key, .{});
    defer parsed_with.deinit();
    try std.testing.expectEqualStrings("sess_affinity_42", parsed_with.value.object.get("prompt_cache_key").?.string);

    const without_key = try encodeChatRequest(allocator, "qwen4-35b-a3b", .{
        .messages = &messages,
        .prompt_cache_key = null,
    });
    defer allocator.free(without_key);
    const parsed_without = try std.json.parseFromSlice(std.json.Value, allocator, without_key, .{});
    defer parsed_without.deinit();
    try std.testing.expect(parsed_without.value.object.get("prompt_cache_key") == null);

    const empty_key = try encodeChatRequest(allocator, "qwen4-35b-a3b", .{
        .messages = &messages,
        .prompt_cache_key = "",
    });
    defer allocator.free(empty_key);
    const parsed_empty = try std.json.parseFromSlice(std.json.Value, allocator, empty_key, .{});
    defer parsed_empty.deinit();
    try std.testing.expect(parsed_empty.value.object.get("prompt_cache_key") == null);
}

test "parseChatResponse preserves exact reasoning whitespace for prefix-stable echo while skipping whitespace-only" {
    const allocator = std.testing.allocator;
    const body =
        \\{
        \\  "model": "qwen4-35b-a3b",
        \\  "choices": [{
        \\    "message": {
        \\      "role": "assistant",
        \\      "content": "done",
        \\      "reasoning_content": "\nStep 1: inspect.\n"
        \\    }
        \\  }]
        \\}
    ;
    const resp = try parseChatResponse(allocator, "fallback", body);
    defer resp.deinit(allocator);
    try std.testing.expectEqualStrings("\nStep 1: inspect.\n", resp.reasoning.?);

    const ws_only =
        \\{
        \\  "model": "qwen4-35b-a3b",
        \\  "choices": [{
        \\    "message": {
        \\      "role": "assistant",
        \\      "content": "done",
        \\      "reasoning_content": "  \n\t  "
        \\    }
        \\  }]
        \\}
    ;
    const resp_ws = try parseChatResponse(allocator, "fallback", ws_only);
    defer resp_ws.deinit(allocator);
    try std.testing.expect(resp_ws.reasoning == null);
}
