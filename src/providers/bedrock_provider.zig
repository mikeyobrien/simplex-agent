const std = @import("std");
const http_stream = @import("http_stream.zig");
const openai_compat_mod = @import("openai_compat.zig");
const provider_mod = @import("provider.zig");
const image = @import("../image.zig");

const ChatProvider = provider_mod.ChatProvider;
const ChatRequest = provider_mod.ChatRequest;
const ChatResponse = provider_mod.ChatResponse;
const Message = provider_mod.Message;
const StreamSink = provider_mod.StreamSink;
const ToolCall = provider_mod.ToolCall;
const Usage = provider_mod.Usage;

pub const default_max_tokens: u32 = 8192;
const context_margin_min_tokens: u64 = 4096;
const context_margin_percent: u64 = 15;
const input_bytes_per_token: u64 = 3;
const image_input_bytes: u64 = 4800;
const sigv4_converse_service = "bedrock";
const sigv4_mantle_service = "bedrock-mantle";
const max_event_frame_bytes: usize = 16 * 1024 * 1024;

pub const ApiMode = enum {
    auto,
    converse,
    mantle,

    pub fn parse(raw: []const u8) ?ApiMode {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(trimmed, "converse")) return .converse;
        if (std.ascii.eqlIgnoreCase(trimmed, "mantle")) return .mantle;
        return null;
    }

    pub fn sigv4Service(self: ApiMode) []const u8 {
        return switch (self) {
            .mantle => sigv4_mantle_service,
            .auto, .converse => sigv4_converse_service,
        };
    }
};

pub const Auth = struct {
    bearer_token: ?[]const u8 = null,
    access_key_id: ?[]const u8 = null,
    secret_access_key: ?[]const u8 = null,
    session_token: ?[]const u8 = null,
    aws_profile: ?[]const u8 = null,
    allow_cli_credentials: bool = true,
};

pub const Config = struct {
    region: []const u8,
    model: []const u8,
    api_mode: ApiMode = .auto,
    runtime_endpoint: ?[]const u8 = null,
    mantle_endpoint: ?[]const u8 = null,
    control_endpoint: ?[]const u8 = null,
    max_tokens: ?u32 = null,
    auth: Auth = .{},
};

pub const ModelLimits = struct {
    max_output_tokens: u32,
    context_window_tokens: u32,
};

const KnownModelLimits = struct {
    base_id: []const u8,
    limits: ModelLimits,
};

const limits_128k_output: ModelLimits = .{ .max_output_tokens = 128_000, .context_window_tokens = 1_000_000 };
const limits_64k_output_1m_context: ModelLimits = .{ .max_output_tokens = 64_000, .context_window_tokens = 1_000_000 };
const limits_64k_output: ModelLimits = .{ .max_output_tokens = 64_000, .context_window_tokens = 200_000 };
const limits_32k_output: ModelLimits = .{ .max_output_tokens = 32_000, .context_window_tokens = 200_000 };

const known_model_limits = [_]KnownModelLimits{
    .{ .base_id = "claude-fable-5", .limits = limits_128k_output },
    .{ .base_id = "claude-fable-5-1", .limits = limits_128k_output },
    .{ .base_id = "claude-fable-5-2", .limits = limits_128k_output },
    .{ .base_id = "claude-haiku-5-5", .limits = limits_128k_output },
    .{ .base_id = "claude-opus-4-6", .limits = limits_128k_output },
    .{ .base_id = "claude-opus-4-7", .limits = limits_128k_output },
    .{ .base_id = "claude-opus-4-8", .limits = limits_128k_output },
    .{ .base_id = "claude-opus-5", .limits = limits_128k_output },
    .{ .base_id = "claude-opus-5-5", .limits = limits_128k_output },
    .{ .base_id = "claude-sonnet-5", .limits = limits_128k_output },
    .{ .base_id = "claude-sonnet-5-5", .limits = limits_128k_output },
    .{ .base_id = "claude-sonnet-4-6", .limits = limits_64k_output_1m_context },
    .{ .base_id = "claude-haiku-4-5", .limits = limits_64k_output },
    .{ .base_id = "claude-opus-4-5", .limits = limits_64k_output },
    .{ .base_id = "claude-sonnet-4-5", .limits = limits_64k_output },
    .{ .base_id = "claude-opus-4-1", .limits = limits_32k_output },
};

pub fn converseModelLimits(model: []const u8) ?ModelLimits {
    const marker = "anthropic.";
    const start = std.mem.lastIndexOf(u8, model, marker) orelse return null;
    const base_id = stripModelVersion(model[start + marker.len ..]);
    for (known_model_limits) |entry| {
        if (std.mem.eql(u8, entry.base_id, base_id)) return entry.limits;
    }
    return null;
}

fn stripModelVersion(id: []const u8) []const u8 {
    var rest = id;
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon| {
        if (isAllDigits(rest[colon + 1 ..])) rest = rest[0..colon];
    }
    if (std.mem.lastIndexOfScalar(u8, rest, '-')) |dash| {
        const tail = rest[dash + 1 ..];
        if (tail.len > 1 and tail[0] == 'v' and isAllDigits(tail[1..])) rest = rest[0..dash];
    }
    if (std.mem.lastIndexOfScalar(u8, rest, '-')) |dash| {
        const tail = rest[dash + 1 ..];
        if (tail.len == 8 and isAllDigits(tail)) rest = rest[0..dash];
    }
    return rest;
}

fn isAllDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

pub fn converseMaxTokens(override: ?u32, model: []const u8, request: ChatRequest) u32 {
    const limits = converseModelLimits(model);
    const wanted = override orelse if (limits) |known| known.max_output_tokens else default_max_tokens;
    const known = limits orelse return wanted;
    return fitOutputToContext(wanted, known.context_window_tokens, estimateConverseInputTokens(request));
}

fn fitOutputToContext(wanted: u32, context_window_tokens: u32, input_tokens: u64) u32 {
    const margin = @max(context_margin_min_tokens, input_tokens * context_margin_percent / 100);
    const used = input_tokens + margin;
    const room: u64 = if (context_window_tokens > used) context_window_tokens - used else 0;
    const floor: u64 = @min(wanted, default_max_tokens);
    return @intCast(@min(@as(u64, wanted), @max(room, floor)));
}

fn estimateConverseInputTokens(request: ChatRequest) u64 {
    var bytes: u64 = 0;
    for (request.messages) |message| {
        bytes += message.content.len;
        bytes += message.images.len * image_input_bytes;
        for (message.tool_calls) |call| bytes += call.name.len + call.arguments.len;
    }
    for (request.tools) |tool| bytes += tool.name.len + tool.description.len + tool.parameters_json.len;
    return (bytes + input_bytes_per_token - 1) / input_bytes_per_token;
}

fn isMaxTokensRejection(detail: []const u8) bool {
    return provider_mod.containsAsciiIgnoreCase(detail, "maximum tokens");
}

fn statedMaxTokensLimit(detail: []const u8) ?u32 {
    const marker = "limit of ";
    const start = std.mem.indexOf(u8, detail, marker) orelse return null;
    const digits = detail[start + marker.len ..];
    var end: usize = 0;
    while (end < digits.len and std.ascii.isDigit(digits[end])) end += 1;
    const limit = std.fmt.parseInt(u32, digits[0..end], 10) catch return null;
    return if (limit > 0) limit else null;
}

fn explainMaxTokensRejection(detail: *provider_mod.ErrorDetail, sent: u32, model: []const u8) void {
    var original: @TypeOf(detail.buf) = undefined;
    const reason = original[0..detail.len];
    @memcpy(reason, detail.slice());
    detail.setFmt("Bedrock refused maxTokens {d} for {s}; set SIMPLEX_BEDROCK_MAX_TOKENS below the model's limit. {s}", .{ sent, model, reason });
}

const ResolvedAuth = union(enum) {
    bearer: []u8,
    sigv4: struct {
        access_key_id: []u8,
        secret_access_key: []u8,
        session_token: ?[]u8,
    },

    fn deinit(self: ResolvedAuth, allocator: std.mem.Allocator) void {
        switch (self) {
            .bearer => |t| allocator.free(t),
            .sigv4 => |creds| {
                allocator.free(creds.access_key_id);
                allocator.free(creds.secret_access_key);
                if (creds.session_token) |tok| allocator.free(tok);
            },
        }
    }
};

const SignedRequestHeaders = struct {
    authorization: []u8,
    amz_date: ?[16]u8 = null,
    payload_hash: ?[64]u8 = null,
    session_token: ?[]u8 = null,

    fn extraHeaders(self: *const SignedRequestHeaders, buffer: *[4]std.http.Header, accept: []const u8) []const std.http.Header {
        buffer[0] = .{ .name = "accept", .value = accept };
        var count: usize = 1;
        if (self.amz_date) |*date| {
            buffer[count] = .{ .name = "x-amz-date", .value = date };
            count += 1;
        }
        if (self.payload_hash) |*hash| {
            buffer[count] = .{ .name = "x-amz-content-sha256", .value = hash };
            count += 1;
        }
        if (self.session_token) |token| {
            buffer[count] = .{ .name = "x-amz-security-token", .value = token };
            count += 1;
        }
        return buffer[0..count];
    }

    fn deinit(self: SignedRequestHeaders, allocator: std.mem.Allocator) void {
        allocator.free(self.authorization);
        if (self.session_token) |tok| allocator.free(tok);
    }
};

pub const BedrockProvider = struct {
    allocator: std.mem.Allocator,
    config: Config,
    mutex: std.Io.Mutex = .init,
    mantle_models: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(allocator: std.mem.Allocator, config: Config) BedrockProvider {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    pub fn deinit(self: *BedrockProvider) void {
        var it = self.mantle_models.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.mantle_models.deinit(self.allocator);
    }

    pub fn chatProvider(self: *BedrockProvider) ChatProvider {
        return .{
            .ptr = self,
            .vtable = &.{
                .complete = completeErased,
                .cachedContextWindowTokens = cachedContextWindowTokensErased,
                .contextWindowTokens = contextWindowTokensErased,
            },
        };
    }

    fn cachedContextWindowTokensErased(
        ptr: *anyopaque,
        _: std.Io,
    ) ?usize {
        const self: *const BedrockProvider = @ptrCast(@alignCast(ptr));
        const limits = converseModelLimits(self.config.model) orelse return null;
        return @as(usize, limits.context_window_tokens);
    }

    fn contextWindowTokensErased(
        ptr: *anyopaque,
        _: std.mem.Allocator,
        io: std.Io,
    ) ?usize {
        return cachedContextWindowTokensErased(ptr, io);
    }

    fn isKnownMantleModel(self: *BedrockProvider, io: std.Io, model: []const u8) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.mantle_models.contains(model);
    }

    fn rememberMantleModel(self: *BedrockProvider, io: std.Io, model: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.mantle_models.contains(model)) return;
        const copy = self.allocator.dupe(u8, model) catch return;
        self.mantle_models.put(self.allocator, copy, {}) catch {
            self.allocator.free(copy);
        };
    }

    pub fn routesToMantle(self: *BedrockProvider, io: std.Io, model: []const u8) bool {
        if (self.config.api_mode == .mantle) return true;
        if (self.config.api_mode == .converse) return false;
        if (self.config.runtime_endpoint) |ep| {
            if (std.mem.indexOf(u8, ep, "bedrock-mantle") != null) return true;
        }
        return self.isKnownMantleModel(io, model);
    }

    pub fn supportedEfforts(self: *BedrockProvider, io: std.Io, model: []const u8) []const provider_mod.ReasoningEffort {
        const is_openai_gpt = isOpenAiGptModel(model);
        if (self.routesToMantle(io, model)) {
            if (is_openai_gpt) return &.{};
            return std.enums.values(provider_mod.ReasoningEffort);
        }
        if (is_openai_gpt) return &converse_openai_gpt_efforts;
        return &.{};
    }

    pub fn complete(
        self: *BedrockProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        if (self.config.region.len == 0 or self.config.model.len == 0) {
            if (request.error_detail) |d| d.set("Bedrock requires both region and model");
            return error.Unauthorized;
        }

        const auth = resolveAuth(allocator, io, self.config.auth) catch |err| {
            if (request.error_detail) |d| d.set("no AWS credentials found; run `aws login` or set AWS_BEARER_TOKEN_BEDROCK");
            return err;
        };
        defer auth.deinit(allocator);

        if (self.routesToMantle(io, self.config.model)) {
            return self.completeMantle(allocator, io, auth, request);
        }

        var local_detail: provider_mod.ErrorDetail = .{};
        var converse_request = request;
        if (converse_request.error_detail == null) converse_request.error_detail = &local_detail;
        const max_tokens = converseMaxTokens(self.config.max_tokens, self.config.model, request);
        return self.completeConverse(allocator, io, auth, converse_request, max_tokens) catch |err| {
            if (err == error.InvalidResponse and isMaxTokensRejection(converse_request.error_detail.?.slice())) {
                return self.retryConverseUnderStatedLimit(allocator, io, auth, converse_request, max_tokens);
            }
            const can_fallback = self.config.api_mode == .auto and
                err == error.InvalidResponse and
                !provider_mod.isContextOverflowError(converse_request.error_detail.?.slice()) and
                (self.config.runtime_endpoint == null or self.config.mantle_endpoint != null);
            if (!can_fallback) return err;
            const response = try self.completeMantle(allocator, io, auth, request);
            self.rememberMantleModel(io, self.config.model);
            return response;
        };
    }

    fn retryConverseUnderStatedLimit(
        self: *const BedrockProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        auth: ResolvedAuth,
        request: ChatRequest,
        rejected: u32,
    ) ChatProvider.Error!ChatResponse {
        const detail = request.error_detail.?;
        const stated = statedMaxTokensLimit(detail.slice()) orelse rejected;
        if (stated >= rejected) {
            explainMaxTokensRejection(detail, rejected, self.config.model);
            return error.InvalidResponse;
        }
        detail.clear();
        return self.completeConverse(allocator, io, auth, request, stated) catch |err| {
            if (err == error.InvalidResponse and isMaxTokensRejection(detail.slice())) {
                explainMaxTokensRejection(detail, stated, self.config.model);
            }
            return err;
        };
    }

    fn completeConverse(
        self: *const BedrockProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        auth: ResolvedAuth,
        request: ChatRequest,
        max_tokens: u32,
    ) ChatProvider.Error!ChatResponse {
        const body = try encodeConverseRequest(allocator, self.config.model, request, max_tokens);
        defer allocator.free(body);

        const streaming = request.stream_sink != null;
        const url = try converseUrl(allocator, self.config.region, self.config.runtime_endpoint, self.config.model, streaming);
        defer allocator.free(url);

        const uri = std.Uri.parse(url) catch return error.InvalidResponse;
        const now_secs = currentUtcEpochSeconds(io);
        const signed = try signRequest(allocator, auth, "POST", uri, body, self.config.region, sigv4_converse_service, now_secs);
        defer signed.deinit(allocator);

        var extra_buf: [4]std.http.Header = undefined;
        const accept = if (streaming)
            "application/vnd.amazon.eventstream, application/json"
        else
            "application/json";
        const extra_headers = signed.extraHeaders(&extra_buf, accept);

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
                .authorization = .{ .override = signed.authorization },
            },
            .extra_headers = extra_headers,
        }) catch |err| return http_stream.mapClientError(err);
        defer req.deinit();

        try http_stream.sendRequestBody(&req, body);

        var redirect_buf: [4096]u8 = undefined;
        var http_response = req.receiveHead(&redirect_buf) catch |err| return http_stream.mapClientError(err);
        try http_stream.checkHttpResponseStatus(allocator, &http_response, request.error_detail, "check Bedrock model access or run `aws login`");
        const is_event_stream = http_stream.contentTypeStartsWith(http_response.head.content_type, "application/vnd.amazon.eventstream");

        var body_reader: http_stream.BodyReader = undefined;
        const reader = try body_reader.initWithActivity(allocator, &http_response, request.stream_activity);
        defer body_reader.deinit(allocator);

        const event_sink = if (is_event_stream) request.stream_sink else null;
        if (event_sink) |sink| {
            var acc = ConverseStreamAccumulator.init(allocator);
            defer acc.deinit();
            acc.error_detail = request.error_detail;
            try drainEventStream(allocator, reader, &acc, sink, request.reasoning_sink);
            var response = try acc.finish(self.config.model);
            response.duration_ms = provider_mod.elapsedMsSince(io, started_at);
            return response;
        }

        var raw_body: std.Io.Writer.Allocating = .init(allocator);
        defer raw_body.deinit();
        _ = reader.streamRemaining(&raw_body.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => return error.Unavailable,
        };
        const elapsed_ms = provider_mod.elapsedMsSince(io, started_at);
        var response = try parseConverseResponse(allocator, self.config.model, raw_body.written());
        response.duration_ms = elapsed_ms;
        if (request.stream_sink) |sink| {
            if (response.text.len > 0 and !sink.emit(response.text)) {
                response.deinit(allocator);
                return error.Cancelled;
            }
        }
        return response;
    }

    fn mantleEndpointOverride(self: *const BedrockProvider) ?[]const u8 {
        if (self.config.mantle_endpoint) |endpoint| return endpoint;
        const runtime_endpoint = self.config.runtime_endpoint orelse return null;
        if (std.mem.indexOf(u8, runtime_endpoint, "bedrock-mantle") != null) return runtime_endpoint;
        return null;
    }

    fn completeMantle(
        self: *const BedrockProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        auth: ResolvedAuth,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        const url = try mantleChatCompletionsUrl(allocator, self.config.region, self.mantleEndpointOverride(), self.config.model);
        defer allocator.free(url);

        const body = try openai_compat_mod.encodeChatRequest(allocator, self.config.model, request);
        defer allocator.free(body);

        const uri = std.Uri.parse(url) catch return error.InvalidResponse;
        const now_secs = currentUtcEpochSeconds(io);
        const signed = try signRequest(allocator, auth, "POST", uri, body, self.config.region, sigv4_mantle_service, now_secs);
        defer signed.deinit(allocator);

        var extra_buf: [4]std.http.Header = undefined;
        const accept = if (request.stream_sink != null)
            "text/event-stream, application/json"
        else
            "application/json";
        const extra_headers = signed.extraHeaders(&extra_buf, accept);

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
                .authorization = .{ .override = signed.authorization },
            },
            .extra_headers = extra_headers,
        }) catch |err| return http_stream.mapClientError(err);
        defer req.deinit();

        try http_stream.sendRequestBody(&req, body);

        var redirect_buf: [4096]u8 = undefined;
        var http_response = req.receiveHead(&redirect_buf) catch |err| return http_stream.mapClientError(err);
        http_stream.checkHttpResponseStatus(allocator, &http_response, request.error_detail, "check Bedrock credentials or run `aws login`") catch |err| {
            if (err == error.InvalidResponse) nameEffortCapableProfile(request.error_detail, self.config.model);
            return err;
        };
        const is_sse = http_stream.contentTypeStartsWith(http_response.head.content_type, "text/event-stream");

        var body_reader: http_stream.BodyReader = undefined;
        const reader = try body_reader.initWithActivity(allocator, &http_response, request.stream_activity);
        defer body_reader.deinit(allocator);

        const sse_sink = if (is_sse) request.stream_sink else null;
        if (sse_sink) |sink| {
            var sse = openai_compat_mod.SseAccumulator.init(allocator);
            defer sse.deinit();
            try http_stream.drainSseLines(allocator, reader, &sse, sink, request.reasoning_sink);
            var response = try sse.toResponse(allocator, self.config.model);
            response.duration_ms = provider_mod.elapsedMsSince(io, started_at);
            return response;
        }

        var raw_body: std.Io.Writer.Allocating = .init(allocator);
        defer raw_body.deinit();
        _ = reader.streamRemaining(&raw_body.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => return error.Unavailable,
        };
        var response = try openai_compat_mod.parseChatResponse(allocator, self.config.model, raw_body.written());
        response.duration_ms = provider_mod.elapsedMsSince(io, started_at);
        if (request.stream_sink) |sink| {
            if (response.text.len > 0 and !sink.emit(response.text)) {
                response.deinit(allocator);
                return error.Cancelled;
            }
        }
        return response;
    }

    pub fn fetchModels(
        self: *BedrockProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) ChatProvider.Error![][]u8 {
        if (self.config.region.len == 0) return error.Unauthorized;
        const auth = try resolveAuth(allocator, io, self.config.auth);
        defer auth.deinit(allocator);

        var ids: std.ArrayList([]u8) = .empty;
        errdefer {
            for (ids.items) |id| allocator.free(id);
            ids.deinit(allocator);
        }

        var saw_unauthorized = false;
        if (self.config.api_mode != .mantle) {
            const profiles_url = try controlPlaneUrl(allocator, self.config.region, self.config.control_endpoint, "/inference-profiles");
            defer allocator.free(profiles_url);
            if (fetchSignedJson(allocator, io, auth, self.config.region, sigv4_converse_service, profiles_url)) |body| {
                defer allocator.free(body);
                try appendInferenceProfileIds(allocator, &ids, body);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unauthorized => saw_unauthorized = true,
                else => {},
            }

            const fm_url = try controlPlaneUrl(allocator, self.config.region, self.config.control_endpoint, "/foundation-models?byOutputModality=TEXT&byInferenceType=ON_DEMAND");
            defer allocator.free(fm_url);
            if (fetchSignedJson(allocator, io, auth, self.config.region, sigv4_converse_service, fm_url)) |body| {
                defer allocator.free(body);
                try appendFoundationModelIds(allocator, &ids, body);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unauthorized => saw_unauthorized = true,
                else => {},
            }
        }

        const converse_count = ids.items.len;
        if (self.config.api_mode != .converse and (self.config.control_endpoint == null or self.config.mantle_endpoint != null)) {
            const base = try mantleBaseUrl(allocator, self.config.region, self.mantleEndpointOverride());
            defer allocator.free(base);
            const url = try openai_compat_mod.modelsUrl(allocator, base);
            defer allocator.free(url);
            if (fetchSignedJson(allocator, io, auth, self.config.region, sigv4_mantle_service, url)) |body| {
                defer allocator.free(body);
                const mantle_ids = openai_compat_mod.parseModelsResponse(allocator, body) catch null;
                if (mantle_ids) |mids| {
                    defer {
                        for (mids) |id| allocator.free(id);
                        allocator.free(mids);
                    }
                    for (mids) |id| {
                        var in_converse = false;
                        for (ids.items[0..converse_count]) |cid| {
                            if (std.mem.eql(u8, cid, id)) {
                                in_converse = true;
                                break;
                            }
                        }
                        if (!in_converse) {
                            self.rememberMantleModel(io, id);
                            try appendUniqueString(allocator, &ids, id);
                        }
                    }
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unauthorized => saw_unauthorized = true,
                else => {},
            }
        }

        if (ids.items.len == 0) {
            return if (saw_unauthorized) error.Unauthorized else error.Unavailable;
        }
        return try ids.toOwnedSlice(allocator);
    }

    fn completeErased(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        const self: *BedrockProvider = @ptrCast(@alignCast(ptr));
        return self.complete(allocator, io, request);
    }
};

fn fetchSignedJson(
    allocator: std.mem.Allocator,
    io: std.Io,
    auth: ResolvedAuth,
    region: []const u8,
    service: []const u8,
    url: []const u8,
) ChatProvider.Error![]u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidResponse;
    const now_secs = currentUtcEpochSeconds(io);
    const signed = try signRequest(allocator, auth, "GET", uri, "", region, service, now_secs);
    defer signed.deinit(allocator);

    var extra_buf: [4]std.http.Header = undefined;
    const extra_headers = signed.extraHeaders(&extra_buf, "application/json");

    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
    };
    defer client.deinit();

    var response_body: std.Io.Writer.Allocating = .init(allocator);
    defer response_body.deinit();

    const fetch_result = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .headers = .{
            .authorization = .{ .override = signed.authorization },
        },
        .extra_headers = extra_headers,
        .response_writer = &response_body.writer,
    }) catch |err| return http_stream.mapClientError(err);

    try http_stream.mapHttpStatus(fetch_result.status);
    return try allocator.dupe(u8, response_body.written());
}

fn appendUniqueString(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), value: []const u8) error{OutOfMemory}!void {
    if (value.len == 0) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    try list.ensureUnusedCapacity(allocator, 1);
    list.appendAssumeCapacity(try allocator.dupe(u8, value));
}

fn appendInferenceProfileIds(allocator: std.mem.Allocator, ids: *std.ArrayList([]u8), body: []const u8) error{OutOfMemory}!void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const arr = parsed.value.object.get("inferenceProfileSummaries") orelse return;
    if (arr != .array) return;
    for (arr.array.items) |item| {
        if (item != .object) continue;
        if (item.object.get("status")) |st| {
            if (st == .string and !std.mem.eql(u8, st.string, "ACTIVE")) continue;
        }
        const id_val = item.object.get("inferenceProfileId") orelse continue;
        if (id_val == .string) try appendUniqueString(allocator, ids, id_val.string);
    }
}

fn appendFoundationModelIds(allocator: std.mem.Allocator, ids: *std.ArrayList([]u8), body: []const u8) error{OutOfMemory}!void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const arr = parsed.value.object.get("modelSummaries") orelse return;
    if (arr != .array) return;
    for (arr.array.items) |item| {
        if (item != .object) continue;
        if (item.object.get("modelLifecycle")) |lc| {
            if (lc == .object) {
                if (lc.object.get("status")) |st| {
                    if (st == .string and !std.mem.eql(u8, st.string, "ACTIVE")) continue;
                }
            }
        }
        const id_val = item.object.get("modelId") orelse continue;
        if (id_val == .string) try appendUniqueString(allocator, ids, id_val.string);
    }
}

fn resolveAuth(
    allocator: std.mem.Allocator,
    io: std.Io,
    auth: Auth,
) ChatProvider.Error!ResolvedAuth {
    if (auth.bearer_token) |tok| {
        const trimmed = std.mem.trim(u8, tok, " \t\r\n");
        if (trimmed.len > 0) return .{ .bearer = try allocator.dupe(u8, trimmed) };
    }
    if (auth.access_key_id) |ak| {
        if (auth.secret_access_key) |sk| {
            if (ak.len > 0 and sk.len > 0) {
                const ak_copy = try allocator.dupe(u8, ak);
                errdefer allocator.free(ak_copy);
                const sk_copy = try allocator.dupe(u8, sk);
                errdefer allocator.free(sk_copy);
                const tok_copy = if (auth.session_token) |t|
                    (if (t.len > 0) try allocator.dupe(u8, t) else null)
                else
                    null;
                return .{ .sigv4 = .{
                    .access_key_id = ak_copy,
                    .secret_access_key = sk_copy,
                    .session_token = tok_copy,
                } };
            }
        }
    }
    if (auth.allow_cli_credentials) {
        if (try resolveAwsCliCredentials(allocator, io, auth.aws_profile)) |creds| {
            return creds;
        }
    }
    return error.Unauthorized;
}

fn resolveAwsCliCredentials(
    allocator: std.mem.Allocator,
    io: std.Io,
    profile: ?[]const u8,
) error{OutOfMemory}!?ResolvedAuth {
    var argv_buf: [6][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = "aws";
    argc += 1;
    argv_buf[argc] = "configure";
    argc += 1;
    argv_buf[argc] = "export-credentials";
    argc += 1;
    argv_buf[argc] = "--format";
    argc += 1;
    argv_buf[argc] = "env-no-export";
    argc += 1;

    var child = blk: {
        if (profile) |p| {
            if (p.len > 0) {
                const args_with_profile = [_][]const u8{
                    "aws",
                    "configure",
                    "export-credentials",
                    "--profile",
                    p,
                    "--format",
                    "env-no-export",
                };
                break :blk std.process.spawn(io, .{
                    .argv = &args_with_profile,
                    .stdin = .ignore,
                    .stdout = .pipe,
                    .stderr = .ignore,
                }) catch return null;
            }
        }
        break :blk std.process.spawn(io, .{
            .argv = argv_buf[0..argc],
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return null;
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    if (child.stdout) |stdout_file| {
        var read_buf: [2048]u8 = undefined;
        var reader = stdout_file.reader(io, &read_buf);
        while (out.items.len < 16 * 1024) {
            const chunk = reader.interface.peekGreedy(1) catch break;
            if (chunk.len == 0) break;
            const take = @min(chunk.len, 16 * 1024 - out.items.len);
            try out.appendSlice(allocator, chunk[0..take]);
            reader.interface.toss(take);
        }
    }
    const term = child.wait(io) catch return null;
    switch (term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return try parseAwsExportEnv(allocator, out.items);
}

pub fn parseAwsExportEnv(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?ResolvedAuth {
    var access_key: ?[]const u8 = null;
    var secret_key: ?[]const u8 = null;
    var session_token: ?[]const u8 = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t\"'");
        if (std.mem.eql(u8, key, "AWS_ACCESS_KEY_ID")) {
            access_key = val;
        } else if (std.mem.eql(u8, key, "AWS_SECRET_ACCESS_KEY")) {
            secret_key = val;
        } else if (std.mem.eql(u8, key, "AWS_SESSION_TOKEN")) {
            session_token = val;
        }
    }

    const ak = access_key orelse return null;
    const sk = secret_key orelse return null;
    if (ak.len == 0 or sk.len == 0) return null;

    const ak_copy = try allocator.dupe(u8, ak);
    errdefer allocator.free(ak_copy);
    const sk_copy = try allocator.dupe(u8, sk);
    errdefer allocator.free(sk_copy);
    const tok_copy = if (session_token) |t| (if (t.len > 0) try allocator.dupe(u8, t) else null) else null;
    return .{ .sigv4 = .{
        .access_key_id = ak_copy,
        .secret_access_key = sk_copy,
        .session_token = tok_copy,
    } };
}

pub fn converseUrl(
    allocator: std.mem.Allocator,
    region: []const u8,
    endpoint_override: ?[]const u8,
    model_id: []const u8,
    streaming: bool,
) error{OutOfMemory}![]u8 {
    const encoded_model = try percentEncode(allocator, model_id, true);
    defer allocator.free(encoded_model);

    const suffix = if (streaming) "converse-stream" else "converse";
    if (endpoint_override) |ep| {
        const trimmed = std.mem.trimEnd(u8, ep, "/");
        return std.fmt.allocPrint(allocator, "{s}/model/{s}/{s}", .{ trimmed, encoded_model, suffix });
    }
    return std.fmt.allocPrint(allocator, "https://bedrock-runtime.{s}.amazonaws.com/model/{s}/{s}", .{
        region,
        encoded_model,
        suffix,
    });
}

pub fn mantleBaseUrl(
    allocator: std.mem.Allocator,
    region: []const u8,
    endpoint_override: ?[]const u8,
) error{OutOfMemory}![]u8 {
    if (endpoint_override) |ep| {
        const trimmed = std.mem.trimEnd(u8, ep, "/");
        if (std.mem.endsWith(u8, trimmed, "/v1")) return try allocator.dupe(u8, trimmed);
        return std.fmt.allocPrint(allocator, "{s}/v1", .{trimmed});
    }
    return std.fmt.allocPrint(allocator, "https://bedrock-mantle.{s}.api.aws/v1", .{region});
}

const converse_openai_gpt_efforts = [_]provider_mod.ReasoningEffort{ .low, .medium, .high, .max };

pub fn isOpenAiGptModel(model: []const u8) bool {
    if (std.mem.indexOf(u8, model, "openai.gpt-oss") != null) return false;
    return std.mem.indexOf(u8, model, "openai.gpt-") != null;
}

pub fn mantleChatCompletionsUrl(
    allocator: std.mem.Allocator,
    region: []const u8,
    endpoint_override: ?[]const u8,
    model: []const u8,
) error{OutOfMemory}![]u8 {
    const base = try mantleBaseUrl(allocator, region, endpoint_override);
    defer allocator.free(base);
    const needs_openai_prefix = isOpenAiGptModel(model) and !std.mem.endsWith(u8, base, "/openai/v1");
    if (!needs_openai_prefix) return openai_compat_mod.chatCompletionsUrl(allocator, base);
    const base_without_version = base[0 .. base.len - "/v1".len];
    return std.fmt.allocPrint(allocator, "{s}/openai/v1/chat/completions", .{base_without_version});
}

fn converseOpenAiGptEffort(effort: provider_mod.ReasoningEffort) ?[]const u8 {
    return switch (effort) {
        .none => null,
        .minimal => "low",
        .low, .medium, .high, .max => effort.wireName(),
    };
}

fn nameEffortCapableProfile(detail: ?*provider_mod.ErrorDetail, model: []const u8) void {
    const out = detail orelse return;
    if (!isOpenAiGptModel(model) or !std.mem.startsWith(u8, model, "openai.")) return;
    if (std.mem.indexOf(u8, out.slice(), "reasoning_effort") == null) return;
    var refusal_buf: @TypeOf(out.buf) = undefined;
    const refusal = refusal_buf[0..out.len];
    @memcpy(refusal, out.slice());
    out.setFmt("{s} To run this model at a chosen effort, use bedrock/global.{s}", .{ refusal, model });
}

pub fn controlPlaneUrl(
    allocator: std.mem.Allocator,
    region: []const u8,
    endpoint_override: ?[]const u8,
    path_and_query: []const u8,
) error{OutOfMemory}![]u8 {
    if (endpoint_override) |ep| {
        const trimmed = std.mem.trimEnd(u8, ep, "/");
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ trimmed, path_and_query });
    }
    return std.fmt.allocPrint(allocator, "https://bedrock.{s}.amazonaws.com{s}", .{ region, path_and_query });
}

fn isUnreservedUriByte(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or
        (b >= 'a' and b <= 'z') or
        (b >= '0' and b <= '9') or
        b == '-' or b == '_' or b == '.' or b == '~';
}

pub fn percentEncode(allocator: std.mem.Allocator, input: []const u8, encode_slash: bool) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const hex = "0123456789ABCDEF";
    for (input) |b| {
        if (isUnreservedUriByte(b) or (!encode_slash and b == '/')) {
            try out.append(allocator, b);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[b >> 4]);
            try out.append(allocator, hex[b & 0x0f]);
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn currentUtcEpochSeconds(io: std.Io) i64 {
    return @divFloor(std.Io.Clock.real.now(io).toMilliseconds(), 1000);
}

pub fn formatAmzDate(epoch_seconds: i64) [16]u8 {
    const secs = if (epoch_seconds >= 0) epoch_seconds else 0;
    const days: i64 = @divFloor(secs, 86400);
    const sod: u64 = @intCast(@mod(secs, 86400));
    const hour: u64 = sod / 3600;
    const minute: u64 = (sod % 3600) / 60;
    const second: u64 = sod % 60;

    const z = days + 719468;
    const era: i64 = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const day: u64 = doy - (153 * mp + 2) / 5 + 1;
    const month: u64 = if (mp < 10) mp + 3 else mp - 9;
    const year: u64 = @intCast(y + @as(i64, if (month <= 2) 1 else 0));

    var buf: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year,
        month,
        day,
        hour,
        minute,
        second,
    }) catch unreachable;
    return buf;
}

fn sha256HexLower(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn hmacSha256(key: []const u8, msg: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&out, msg, key);
    return out;
}

fn canonicalQueryString(allocator: std.mem.Allocator, raw_query: []const u8) error{OutOfMemory}![]u8 {
    if (raw_query.len == 0) return try allocator.dupe(u8, "");
    const Pair = struct {
        k: []u8,
        v: []u8,
    };
    var pairs: std.ArrayList(Pair) = .empty;
    defer {
        for (pairs.items) |p| {
            allocator.free(p.k);
            allocator.free(p.v);
        }
        pairs.deinit(allocator);
    }

    var it = std.mem.splitScalar(u8, raw_query, '&');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        if (std.mem.indexOfScalar(u8, part, '=')) |eq| {
            const k = try percentEncode(allocator, part[0..eq], true);
            errdefer allocator.free(k);
            const v = try percentEncode(allocator, part[eq + 1 ..], true);
            try pairs.append(allocator, .{ .k = k, .v = v });
        } else {
            const k = try percentEncode(allocator, part, true);
            errdefer allocator.free(k);
            const v = try allocator.dupe(u8, "");
            try pairs.append(allocator, .{ .k = k, .v = v });
        }
    }

    std.mem.sort(Pair, pairs.items, {}, struct {
        fn lessThan(_: void, a: Pair, b: Pair) bool {
            const ord = std.mem.order(u8, a.k, b.k);
            if (ord != .eq) return ord == .lt;
            return std.mem.order(u8, a.v, b.v) == .lt;
        }
    }.lessThan);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (pairs.items, 0..) |p, idx| {
        if (idx > 0) try out.append(allocator, '&');
        try out.appendSlice(allocator, p.k);
        try out.append(allocator, '=');
        try out.appendSlice(allocator, p.v);
    }
    return try out.toOwnedSlice(allocator);
}

fn hostHeaderValue(allocator: std.mem.Allocator, uri: std.Uri) error{OutOfMemory}![]u8 {
    const host = if (uri.host) |h| h.percent_encoded else "";
    const default_port: u16 = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
    if (uri.port) |port| {
        if (port != default_port) {
            return std.fmt.allocPrint(allocator, "{s}:{d}", .{ host, port });
        }
    }
    return try allocator.dupe(u8, host);
}

pub fn signSigV4(
    allocator: std.mem.Allocator,
    method: []const u8,
    uri: std.Uri,
    payload: []const u8,
    region: []const u8,
    service: []const u8,
    access_key_id: []const u8,
    secret_access_key: []const u8,
    session_token: ?[]const u8,
    epoch_seconds: i64,
) error{OutOfMemory}!SignedRequestHeaders {
    const amz_date = formatAmzDate(epoch_seconds);
    const date_stamp = amz_date[0..8];
    const payload_hash = sha256HexLower(payload);

    const raw_path = if (uri.path.percent_encoded.len > 0) uri.path.percent_encoded else "/";
    const canonical_uri = try percentEncode(allocator, raw_path, false);
    defer allocator.free(canonical_uri);

    const raw_query = if (uri.query) |q| q.percent_encoded else "";
    const canonical_query = try canonicalQueryString(allocator, raw_query);
    defer allocator.free(canonical_query);

    const host_val = try hostHeaderValue(allocator, uri);
    defer allocator.free(host_val);

    var canonical_headers: std.ArrayList(u8) = .empty;
    defer canonical_headers.deinit(allocator);
    try canonical_headers.appendSlice(allocator, "host:");
    try canonical_headers.appendSlice(allocator, host_val);
    try canonical_headers.appendSlice(allocator, "\nx-amz-content-sha256:");
    try canonical_headers.appendSlice(allocator, &payload_hash);
    try canonical_headers.appendSlice(allocator, "\nx-amz-date:");
    try canonical_headers.appendSlice(allocator, &amz_date);
    try canonical_headers.append(allocator, '\n');

    var signed_headers: []const u8 = "host;x-amz-content-sha256;x-amz-date";
    if (session_token) |tok| {
        try canonical_headers.appendSlice(allocator, "x-amz-security-token:");
        try canonical_headers.appendSlice(allocator, tok);
        try canonical_headers.append(allocator, '\n');
        signed_headers = "host;x-amz-content-sha256;x-amz-date;x-amz-security-token";
    }

    const canonical_request = try std.fmt.allocPrint(allocator, "{s}\n{s}\n{s}\n{s}\n{s}\n{s}", .{
        method,
        canonical_uri,
        canonical_query,
        canonical_headers.items,
        signed_headers,
        &payload_hash,
    });
    defer allocator.free(canonical_request);
    const canonical_request_hash = sha256HexLower(canonical_request);

    const credential_scope = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/aws4_request", .{
        date_stamp,
        region,
        service,
    });
    defer allocator.free(credential_scope);

    const string_to_sign = try std.fmt.allocPrint(allocator, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{
        &amz_date,
        credential_scope,
        &canonical_request_hash,
    });
    defer allocator.free(string_to_sign);

    const k_secret = try std.fmt.allocPrint(allocator, "AWS4{s}", .{secret_access_key});
    defer allocator.free(k_secret);
    const k_date = hmacSha256(k_secret, date_stamp);
    const k_region = hmacSha256(&k_date, region);
    const k_service = hmacSha256(&k_region, service);
    const k_signing = hmacSha256(&k_service, "aws4_request");
    const sig_bytes = hmacSha256(&k_signing, string_to_sign);
    const sig_hex = std.fmt.bytesToHex(sig_bytes, .lower);

    const authorization = try std.fmt.allocPrint(
        allocator,
        "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}",
        .{ access_key_id, credential_scope, signed_headers, &sig_hex },
    );
    errdefer allocator.free(authorization);

    const tok_copy = if (session_token) |tok| try allocator.dupe(u8, tok) else null;
    return .{
        .authorization = authorization,
        .amz_date = amz_date,
        .payload_hash = payload_hash,
        .session_token = tok_copy,
    };
}

fn signRequest(
    allocator: std.mem.Allocator,
    auth: ResolvedAuth,
    method: []const u8,
    uri: std.Uri,
    payload: []const u8,
    region: []const u8,
    service: []const u8,
    epoch_seconds: i64,
) error{OutOfMemory}!SignedRequestHeaders {
    return switch (auth) {
        .bearer => |tok| .{
            .authorization = try std.fmt.allocPrint(allocator, "Bearer {s}", .{tok}),
        },
        .sigv4 => |creds| try signSigV4(
            allocator,
            method,
            uri,
            payload,
            region,
            service,
            creds.access_key_id,
            creds.secret_access_key,
            creds.session_token,
            epoch_seconds,
        ),
    };
}

pub const ConverseCacheSupport = struct {
    system_and_messages: bool = false,
    tools: bool = false,
    tool_result_messages: bool = false,
};

pub fn converseCacheSupport(model: []const u8) ConverseCacheSupport {
    if (provider_mod.containsAsciiIgnoreCase(model, "anthropic.claude-")) {
        if (provider_mod.containsAsciiIgnoreCase(model, "claude-3-sonnet") or
            provider_mod.containsAsciiIgnoreCase(model, "claude-3-opus") or
            provider_mod.containsAsciiIgnoreCase(model, "claude-3-haiku") or
            provider_mod.containsAsciiIgnoreCase(model, "claude-2") or
            provider_mod.containsAsciiIgnoreCase(model, "claude-instant"))
        {
            return .{};
        }
        return .{
            .system_and_messages = true,
            .tools = true,
            .tool_result_messages = true,
        };
    }
    if (provider_mod.containsAsciiIgnoreCase(model, "amazon.nova-micro") or
        provider_mod.containsAsciiIgnoreCase(model, "amazon.nova-lite") or
        provider_mod.containsAsciiIgnoreCase(model, "amazon.nova-pro") or
        provider_mod.containsAsciiIgnoreCase(model, "amazon.nova-premier") or
        provider_mod.containsAsciiIgnoreCase(model, "amazon.nova-2-"))
    {
        return .{
            .system_and_messages = true,
            .tools = false,
            .tool_result_messages = false,
        };
    }
    return .{};
}

fn writeCachePoint(jw: *std.json.Stringify) error{OutOfMemory}!void {
    jw.write(.{ .cachePoint = .{ .type = "default" } }) catch return error.OutOfMemory;
}

pub fn encodeConverseRequest(
    allocator: std.mem.Allocator,
    model: []const u8,
    request: ChatRequest,
    max_tokens: u32,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const cache = converseCacheSupport(model);

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    try writeConverseSystem(&jw, request.messages, cache.system_and_messages);
    try writeConverseMessages(allocator, &jw, request.messages, cache);
    jw.objectField("inferenceConfig") catch return error.OutOfMemory;
    jw.write(.{ .maxTokens = max_tokens }) catch return error.OutOfMemory;
    if (request.tools.len > 0) try writeConverseTools(&jw, request.tools, cache.tools);
    if (std.mem.indexOf(u8, model, "anthropic.") != null) {
        jw.objectField("additionalModelRequestFields") catch return error.OutOfMemory;
        jw.write(.{ .anthropic_beta = .{"fine-grained-tool-streaming-2025-05-14"} }) catch return error.OutOfMemory;
    } else if (isOpenAiGptModel(model)) {
        const requested_effort = request.reasoning_effort orelse .none;
        if (converseOpenAiGptEffort(requested_effort)) |effort| {
            jw.objectField("additionalModelRequestFields") catch return error.OutOfMemory;
            jw.write(.{ .reasoning = .{ .effort = effort } }) catch return error.OutOfMemory;
        }
    }
    jw.endObject() catch return error.OutOfMemory;
    return try allocator.dupe(u8, out.written());
}

fn writeConverseSystem(
    jw: *std.json.Stringify,
    messages: []const Message,
    add_cache_point: bool,
) error{OutOfMemory}!void {
    var opened = false;
    for (messages) |message| {
        if (message.role != .system or message.content.len == 0) continue;
        if (!opened) {
            jw.objectField("system") catch return error.OutOfMemory;
            jw.beginArray() catch return error.OutOfMemory;
            opened = true;
        }
        jw.write(.{ .text = message.content }) catch return error.OutOfMemory;
    }
    if (opened) {
        if (add_cache_point) try writeCachePoint(jw);
        jw.endArray() catch return error.OutOfMemory;
    }
}

fn runSupportsCachePoint(run: []const Message, cache: ConverseCacheSupport) bool {
    if (!cache.system_and_messages) return false;
    if (cache.tool_result_messages) return true;
    for (run) |message| {
        if (message.role == .tool) return false;
    }
    return true;
}

fn writeConverseMessages(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    messages: []const Message,
    cache: ConverseCacheSupport,
) error{OutOfMemory}!void {
    var prev_cache_run_start: ?usize = null;
    var last_cache_run_start: ?usize = null;
    if (cache.system_and_messages) {
        var scan: usize = 0;
        while (scan < messages.len) {
            switch (messages[scan].role) {
                .system, .assistant => scan += 1,
                .user, .tool => {
                    var end = scan + 1;
                    while (end < messages.len) : (end += 1) {
                        const role = messages[end].role;
                        if (role != .user and role != .tool) break;
                    }
                    if (runSupportsCachePoint(messages[scan..end], cache)) {
                        prev_cache_run_start = last_cache_run_start;
                        last_cache_run_start = scan;
                    }
                    scan = end;
                },
            }
        }
    }

    jw.objectField("messages") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    var index: usize = 0;
    while (index < messages.len) {
        switch (messages[index].role) {
            .system => index += 1,
            .assistant => {
                try writeConverseAssistant(allocator, jw, messages[index]);
                index += 1;
            },
            .user, .tool => {
                var end = index + 1;
                while (end < messages.len) : (end += 1) {
                    const role = messages[end].role;
                    if (role != .user and role != .tool) break;
                }
                const add_cache_point = (last_cache_run_start != null and last_cache_run_start.? == index) or
                    (prev_cache_run_start != null and prev_cache_run_start.? == index);
                try writeConverseUserRun(allocator, jw, messages[index..end], add_cache_point);
                index = end;
            },
        }
    }
    jw.endArray() catch return error.OutOfMemory;
}

fn writeConverseUserRun(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    messages: []const Message,
    add_cache_point: bool,
) error{OutOfMemory}!void {
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("role") catch return error.OutOfMemory;
    jw.write("user") catch return error.OutOfMemory;
    jw.objectField("content") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    for (messages) |message| {
        if (message.role == .tool) {
            const text = if (message.content.len > 0) message.content else "ok";
            jw.write(.{ .toolResult = .{
                .toolUseId = message.tool_call_id orelse "",
                .content = .{.{ .text = text }},
            } }) catch return error.OutOfMemory;
            continue;
        }
        if (message.content.len > 0 or message.images.len == 0) {
            const text = if (message.content.len > 0) message.content else " ";
            jw.write(.{ .text = text }) catch return error.OutOfMemory;
        }
        for (message.images) |attachment| {
            const encoder = std.base64.standard.Encoder;
            const buffer = try allocator.alloc(u8, encoder.calcSize(attachment.bytes.len));
            defer allocator.free(buffer);
            jw.write(.{ .image = .{
                .format = @tagName(attachment.format),
                .source = .{ .bytes = encoder.encode(buffer, attachment.bytes) },
            } }) catch return error.OutOfMemory;
        }
    }
    if (add_cache_point) try writeCachePoint(jw);
    jw.endArray() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
}

fn writeConverseAssistant(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    message: Message,
) error{OutOfMemory}!void {
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("role") catch return error.OutOfMemory;
    jw.write("assistant") catch return error.OutOfMemory;
    jw.objectField("content") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    if (message.content.len > 0 or message.tool_calls.len == 0) {
        const text = if (message.content.len > 0) message.content else " ";
        jw.write(.{ .text = text }) catch return error.OutOfMemory;
    }
    for (message.tool_calls) |call| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("toolUse") catch return error.OutOfMemory;
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("toolUseId") catch return error.OutOfMemory;
        jw.write(call.id) catch return error.OutOfMemory;
        jw.objectField("name") catch return error.OutOfMemory;
        jw.write(call.name) catch return error.OutOfMemory;
        jw.objectField("input") catch return error.OutOfMemory;
        try writeJsonObjectOrEmpty(allocator, jw, call.arguments);
        jw.endObject() catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
}

fn writeConverseTools(
    jw: *std.json.Stringify,
    tools: []const provider_mod.ToolDefinition,
    add_cache_point: bool,
) error{OutOfMemory}!void {
    jw.objectField("toolConfig") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("tools") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    for (tools) |tool| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("toolSpec") catch return error.OutOfMemory;
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("name") catch return error.OutOfMemory;
        jw.write(tool.name) catch return error.OutOfMemory;
        jw.objectField("description") catch return error.OutOfMemory;
        jw.write(tool.description) catch return error.OutOfMemory;
        jw.objectField("inputSchema") catch return error.OutOfMemory;
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("json") catch return error.OutOfMemory;
        jw.print("{s}", .{tool.parameters_json}) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
    }
    if (add_cache_point) try writeCachePoint(jw);
    jw.endArray() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
}

fn writeJsonObjectOrEmpty(allocator: std.mem.Allocator, jw: *std.json.Stringify, raw_args: []const u8) error{OutOfMemory}!void {
    const trimmed = std.mem.trim(u8, raw_args, " \t\r\n");
    if (trimmed.len > 0) {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch null;
        if (parsed) |p| {
            defer p.deinit();
            if (p.value == .object) {
                jw.print("{s}", .{trimmed}) catch return error.OutOfMemory;
                return;
            }
        }
    }
    jw.beginObject() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
}

pub fn parseConverseResponse(
    allocator: std.mem.Allocator,
    model_id: []const u8,
    body: []const u8,
) ChatProvider.Error!ChatResponse {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
        return error.InvalidResponse;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const root = parsed.value.object;

    const output = root.get("output") orelse return error.InvalidResponse;
    if (output != .object) return error.InvalidResponse;
    const message = output.object.get("message") orelse return error.InvalidResponse;
    if (message != .object) return error.InvalidResponse;
    const content = message.object.get("content") orelse return error.InvalidResponse;
    if (content != .array) return error.InvalidResponse;

    var text_buf: std.ArrayList(u8) = .empty;
    errdefer text_buf.deinit(allocator);
    var reasoning_buf: std.ArrayList(u8) = .empty;
    errdefer reasoning_buf.deinit(allocator);
    var calls: std.ArrayList(ToolCall) = .empty;
    errdefer {
        for (calls.items) |c| c.deinit(allocator);
        calls.deinit(allocator);
    }

    for (content.array.items) |block| {
        if (block != .object) continue;
        if (block.object.get("text")) |t| {
            if (t == .string) try text_buf.appendSlice(allocator, t.string);
        }
        if (block.object.get("reasoningContent")) |rc| {
            if (rc == .object) {
                if (rc.object.get("reasoningText")) |rt| {
                    if (rt == .object) {
                        if (rt.object.get("text")) |t| {
                            if (t == .string) try reasoning_buf.appendSlice(allocator, t.string);
                        }
                    }
                } else if (rc.object.get("text")) |t| {
                    if (t == .string) try reasoning_buf.appendSlice(allocator, t.string);
                }
            }
        }
        if (block.object.get("toolUse")) |tu| {
            if (tu != .object) continue;
            const id_val = tu.object.get("toolUseId") orelse continue;
            const name_val = tu.object.get("name") orelse continue;
            if (id_val != .string or name_val != .string) continue;
            const args_json = if (tu.object.get("input")) |input_val|
                std.json.Stringify.valueAlloc(allocator, input_val, .{}) catch return error.OutOfMemory
            else
                try allocator.dupe(u8, "{}");
            errdefer allocator.free(args_json);
            const id_copy = try allocator.dupe(u8, id_val.string);
            errdefer allocator.free(id_copy);
            const name_copy = try allocator.dupe(u8, name_val.string);
            errdefer allocator.free(name_copy);
            try calls.append(allocator, .{
                .id = id_copy,
                .name = name_copy,
                .arguments = args_json,
            });
        }
    }

    var usage: Usage = .{};
    if (root.get("usage")) |u| {
        usage = parseBedrockUsage(u);
    }
    const stop_reason = parseBedrockStopReason(root.get("stopReason"));

    const owned_model = try allocator.dupe(u8, model_id);
    errdefer allocator.free(owned_model);
    const owned_text = try text_buf.toOwnedSlice(allocator);
    errdefer allocator.free(owned_text);
    const owned_reasoning: ?[]u8 = if (reasoning_buf.items.len > 0)
        try reasoning_buf.toOwnedSlice(allocator)
    else blk: {
        reasoning_buf.deinit(allocator);
        break :blk null;
    };
    errdefer if (owned_reasoning) |r| allocator.free(r);

    return .{
        .model = owned_model,
        .text = owned_text,
        .reasoning = owned_reasoning,
        .tool_calls = try calls.toOwnedSlice(allocator),
        .usage = usage,
        .stop_reason = stop_reason,
    };
}

fn parseBedrockStopReason(maybe_val: ?std.json.Value) ?provider_mod.StopReason {
    const val = maybe_val orelse return null;
    if (val != .string) return null;
    return provider_mod.StopReason.fromBedrock(val.string);
}

fn parseBedrockUsage(val: std.json.Value) Usage {
    if (val != .object) return .{};
    return .{
        .prompt_tokens = jsonU64(val.object.get("inputTokens")),
        .completion_tokens = jsonU64(val.object.get("outputTokens")),
        .cached_tokens = jsonU64(val.object.get("cacheReadInputTokens")),
    };
}

fn jsonU64(maybe_val: ?std.json.Value) ?u64 {
    const val = maybe_val orelse return null;
    return switch (val) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

const EventFrameHeaders = struct {
    message_type: ?[]const u8 = null,
    event_type: ?[]const u8 = null,
    exception_type: ?[]const u8 = null,
};

fn parseEventHeaders(bytes: []const u8) ChatProvider.Error!EventFrameHeaders {
    var out = EventFrameHeaders{};
    var pos: usize = 0;
    while (pos < bytes.len) {
        const name_len: usize = bytes[pos];
        pos += 1;
        if (pos + name_len + 1 > bytes.len) return error.InvalidResponse;
        const name = bytes[pos .. pos + name_len];
        pos += name_len;
        const val_type = bytes[pos];
        pos += 1;
        switch (val_type) {
            0, 1 => {},
            2 => {
                if (pos + 1 > bytes.len) return error.InvalidResponse;
                pos += 1;
            },
            3 => {
                if (pos + 2 > bytes.len) return error.InvalidResponse;
                pos += 2;
            },
            4 => {
                if (pos + 4 > bytes.len) return error.InvalidResponse;
                pos += 4;
            },
            5, 8 => {
                if (pos + 8 > bytes.len) return error.InvalidResponse;
                pos += 8;
            },
            6, 7 => {
                if (pos + 2 > bytes.len) return error.InvalidResponse;
                const vlen = std.mem.readInt(u16, bytes[pos..][0..2], .big);
                pos += 2;
                if (pos + vlen > bytes.len) return error.InvalidResponse;
                const val = bytes[pos .. pos + vlen];
                pos += vlen;
                if (val_type == 7) {
                    if (std.mem.eql(u8, name, ":message-type")) {
                        out.message_type = val;
                    } else if (std.mem.eql(u8, name, ":event-type")) {
                        out.event_type = val;
                    } else if (std.mem.eql(u8, name, ":exception-type")) {
                        out.exception_type = val;
                    }
                }
            },
            9 => {
                if (pos + 16 > bytes.len) return error.InvalidResponse;
                pos += 16;
            },
            else => return error.InvalidResponse,
        }
    }
    return out;
}

const PendingToolUse = struct {
    block_index: i64,
    id: []u8,
    name: []u8,
    input: std.ArrayList(u8) = .empty,

    fn deinit(self: *PendingToolUse, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        self.input.deinit(allocator);
    }
};

pub const ConverseStreamAccumulator = struct {
    allocator: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(PendingToolUse) = .empty,
    usage: Usage = .{},
    stop_reason: ?provider_mod.StopReason = null,
    error_detail: ?*provider_mod.ErrorDetail = null,

    pub fn init(allocator: std.mem.Allocator) ConverseStreamAccumulator {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ConverseStreamAccumulator) void {
        self.text.deinit(self.allocator);
        self.reasoning.deinit(self.allocator);
        for (self.tools.items) |*t| t.deinit(self.allocator);
        self.tools.deinit(self.allocator);
    }

    pub fn feedFrame(
        self: *ConverseStreamAccumulator,
        frame: []const u8,
        sink: StreamSink,
        reasoning_sink: ?StreamSink,
    ) ChatProvider.Error!void {
        if (frame.len < 16) return error.InvalidResponse;
        const total_len = std.mem.readInt(u32, frame[0..4], .big);
        const headers_len = std.mem.readInt(u32, frame[4..8], .big);
        const prelude_crc = std.mem.readInt(u32, frame[8..12], .big);
        if (total_len != frame.len or 12 + headers_len + 4 > total_len) return error.InvalidResponse;
        if (std.hash.Crc32.hash(frame[0..8]) != prelude_crc) return error.InvalidResponse;
        const msg_crc = std.mem.readInt(u32, frame[total_len - 4 ..][0..4], .big);
        if (std.hash.Crc32.hash(frame[0 .. total_len - 4]) != msg_crc) return error.InvalidResponse;

        const headers_slice = frame[12 .. 12 + headers_len];
        const payload = frame[12 + headers_len .. total_len - 4];
        const hdrs = try parseEventHeaders(headers_slice);

        if (hdrs.message_type) |mtype| {
            if (std.mem.eql(u8, mtype, "exception") or std.mem.eql(u8, mtype, "error")) {
                if (self.error_detail) |detail| recordStreamException(self.allocator, detail, hdrs.exception_type, payload);
                return mapBedrockException(hdrs.exception_type);
            }
        }
        const ev_type = hdrs.event_type orelse return;
        if (payload.len == 0) return;

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{}) catch {
            return error.InvalidResponse;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidResponse;
        const obj = parsed.value.object;

        if (std.mem.eql(u8, ev_type, "contentBlockStart")) {
            const idx_val = obj.get("contentBlockIndex") orelse return;
            if (idx_val != .integer) return;
            const start = obj.get("start") orelse return;
            if (start != .object) return;
            const tu = start.object.get("toolUse") orelse return;
            if (tu != .object) return;
            const id_val = tu.object.get("toolUseId") orelse return;
            const name_val = tu.object.get("name") orelse return;
            if (id_val != .string or name_val != .string) return;

            const id_copy = try self.allocator.dupe(u8, id_val.string);
            errdefer self.allocator.free(id_copy);
            const name_copy = try self.allocator.dupe(u8, name_val.string);
            errdefer self.allocator.free(name_copy);
            try self.tools.append(self.allocator, .{
                .block_index = idx_val.integer,
                .id = id_copy,
                .name = name_copy,
            });
            return;
        }

        if (std.mem.eql(u8, ev_type, "contentBlockDelta")) {
            const delta = obj.get("delta") orelse return;
            if (delta != .object) return;
            if (delta.object.get("text")) |t| {
                if (t == .string and t.string.len > 0) {
                    try self.text.appendSlice(self.allocator, t.string);
                    if (!sink.emit(t.string)) return error.Cancelled;
                }
            }
            if (delta.object.get("reasoningContent")) |rc| {
                if (rc == .object) {
                    if (rc.object.get("text")) |t| {
                        if (t == .string and t.string.len > 0) {
                            try self.reasoning.appendSlice(self.allocator, t.string);
                            if (reasoning_sink) |rs| {
                                if (!rs.emit(t.string)) return error.Cancelled;
                            }
                        }
                    }
                }
            }
            if (delta.object.get("toolUse")) |tu| {
                if (tu == .object) {
                    if (tu.object.get("input")) |inp| {
                        if (inp == .string) {
                            const idx_val = obj.get("contentBlockIndex") orelse return;
                            if (idx_val == .integer) {
                                for (self.tools.items) |*tool| {
                                    if (tool.block_index == idx_val.integer) {
                                        try tool.input.appendSlice(self.allocator, inp.string);
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, ev_type, "messageStop")) {
            self.stop_reason = parseBedrockStopReason(obj.get("stopReason"));
            return;
        }

        if (std.mem.eql(u8, ev_type, "metadata")) {
            if (obj.get("usage")) |u| {
                self.usage = parseBedrockUsage(u);
            }
            return;
        }
    }

    pub fn finish(self: *ConverseStreamAccumulator, model_id: []const u8) error{OutOfMemory}!ChatResponse {
        const owned_model = try self.allocator.dupe(u8, model_id);
        errdefer self.allocator.free(owned_model);
        const owned_text = try self.text.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_text);
        const owned_reasoning: ?[]u8 = if (self.reasoning.items.len > 0)
            try self.reasoning.toOwnedSlice(self.allocator)
        else
            null;
        errdefer if (owned_reasoning) |r| self.allocator.free(r);

        var calls: std.ArrayList(ToolCall) = .empty;
        errdefer {
            for (calls.items) |c| c.deinit(self.allocator);
            calls.deinit(self.allocator);
        }
        for (self.tools.items) |*tool| {
            const id = try self.allocator.dupe(u8, tool.id);
            errdefer self.allocator.free(id);
            const name = try self.allocator.dupe(u8, tool.name);
            errdefer self.allocator.free(name);
            const args = if (tool.input.items.len > 0)
                try self.allocator.dupe(u8, tool.input.items)
            else
                try self.allocator.dupe(u8, "{}");
            try calls.append(self.allocator, .{
                .id = id,
                .name = name,
                .arguments = args,
            });
        }

        return .{
            .model = owned_model,
            .text = owned_text,
            .reasoning = owned_reasoning,
            .tool_calls = try calls.toOwnedSlice(self.allocator),
            .usage = self.usage,
            .stop_reason = self.stop_reason,
        };
    }
};

fn recordStreamException(
    allocator: std.mem.Allocator,
    detail: *provider_mod.ErrorDetail,
    exception_type: ?[]const u8,
    payload: []const u8,
) void {
    const name = exception_type orelse "stream error";
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch {
        detail.set(name);
        return;
    };
    defer parsed.deinit();
    if (parsed.value == .object) {
        if (parsed.value.object.get("message")) |message| {
            if (message == .string and message.string.len > 0) {
                detail.setFmt("{s}: {s}", .{ name, message.string });
                return;
            }
        }
    }
    detail.set(name);
}

fn mapBedrockException(exception_type: ?[]const u8) ChatProvider.Error {
    const name = exception_type orelse return error.Unavailable;
    if (std.mem.eql(u8, name, "throttlingException") or std.mem.eql(u8, name, "ThrottlingException")) {
        return error.RateLimited;
    }
    if (std.mem.eql(u8, name, "accessDeniedException") or
        std.mem.eql(u8, name, "AccessDeniedException") or
        std.mem.eql(u8, name, "UnrecognizedClientException") or
        std.mem.eql(u8, name, "ExpiredTokenException"))
    {
        return error.Unauthorized;
    }
    if (std.mem.eql(u8, name, "validationException") or std.mem.eql(u8, name, "ValidationException")) {
        return error.InvalidResponse;
    }
    return error.Unavailable;
}

fn readExactBytes(reader: *std.Io.Reader, dest: []u8) ChatProvider.Error!usize {
    var filled: usize = 0;
    while (filled < dest.len) {
        const chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return filled,
            error.ReadFailed => return error.Unavailable,
        };
        if (chunk.len == 0) return filled;
        const take = @min(chunk.len, dest.len - filled);
        @memcpy(dest[filled .. filled + take], chunk[0..take]);
        reader.toss(take);
        filled += take;
    }
    return filled;
}

fn drainEventStream(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    acc: *ConverseStreamAccumulator,
    sink: StreamSink,
    reasoning_sink: ?StreamSink,
) ChatProvider.Error!void {
    var frame_buf: std.ArrayList(u8) = .empty;
    defer frame_buf.deinit(allocator);

    while (true) {
        var prelude: [12]u8 = undefined;
        const got_prelude = try readExactBytes(reader, &prelude);
        if (got_prelude == 0) break;
        if (got_prelude < 12) return error.InvalidResponse;

        const total_len: usize = std.mem.readInt(u32, prelude[0..4], .big);
        if (total_len < 16 or total_len > max_event_frame_bytes) return error.InvalidResponse;

        frame_buf.clearRetainingCapacity();
        try frame_buf.resize(allocator, total_len);
        @memcpy(frame_buf.items[0..12], &prelude);

        const remaining = total_len - 12;
        const got_rest = try readExactBytes(reader, frame_buf.items[12..]);
        if (got_rest < remaining) return error.InvalidResponse;

        try acc.feedFrame(frame_buf.items, sink, reasoning_sink);
    }
}

pub fn testRequestAsksForFineGrainedToolStreaming(allocator: std.mem.Allocator, body: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const fields = parsed.value.object.get("additionalModelRequestFields") orelse return false;
    if (fields != .object) return false;
    const betas = fields.object.get("anthropic_beta") orelse return false;
    if (betas != .array) return false;
    for (betas.array.items) |beta| {
        if (beta == .string and std.mem.eql(u8, beta.string, "fine-grained-tool-streaming-2025-05-14")) return true;
    }
    return false;
}

pub fn buildTestEventFrame(
    allocator: std.mem.Allocator,
    message_type: []const u8,
    event_or_exc_key: []const u8,
    event_or_exc_val: []const u8,
    payload: []const u8,
) ![]u8 {
    var hdrs: std.ArrayList(u8) = .empty;
    defer hdrs.deinit(allocator);

    const pairs = [_][2][]const u8{
        .{ ":message-type", message_type },
        .{ event_or_exc_key, event_or_exc_val },
        .{ ":content-type", "application/json" },
    };
    for (pairs) |pair| {
        try hdrs.append(allocator, @intCast(pair[0].len));
        try hdrs.appendSlice(allocator, pair[0]);
        try hdrs.append(allocator, 7);
        var len_buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &len_buf, @intCast(pair[1].len), .big);
        try hdrs.appendSlice(allocator, &len_buf);
        try hdrs.appendSlice(allocator, pair[1]);
    }

    const total_len: u32 = @intCast(12 + hdrs.items.len + payload.len + 4);
    const headers_len: u32 = @intCast(hdrs.items.len);

    var frame = try allocator.alloc(u8, total_len);
    std.mem.writeInt(u32, frame[0..4], total_len, .big);
    std.mem.writeInt(u32, frame[4..8], headers_len, .big);
    std.mem.writeInt(u32, frame[8..12], std.hash.Crc32.hash(frame[0..8]), .big);
    @memcpy(frame[12 .. 12 + hdrs.items.len], hdrs.items);
    @memcpy(frame[12 + hdrs.items.len .. 12 + hdrs.items.len + payload.len], payload);
    std.mem.writeInt(u32, frame[total_len - 4 ..][0..4], std.hash.Crc32.hash(frame[0 .. total_len - 4]), .big);
    return frame;
}

test "SigV4 signs Bedrock Converse requests with double-encoded model ID and session token" {
    const allocator = std.testing.allocator;
    const url = try converseUrl(allocator, "us-east-1", null, "anthropic.claude-3-5-sonnet:0", true);
    defer allocator.free(url);
    try std.testing.expectEqualStrings(
        "https://bedrock-runtime.us-east-1.amazonaws.com/model/anthropic.claude-3-5-sonnet%3A0/converse-stream",
        url,
    );

    const uri = try std.Uri.parse(url);
    const signed = try signSigV4(
        allocator,
        "POST",
        uri,
        "{\"messages\":[]}",
        "us-east-1",
        sigv4_converse_service,
        "AKIAIOSFODNN7EXAMPLE",
        "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        "IQoJb3JpZ2luX2VjEC",
        1735689600,
    );
    defer signed.deinit(allocator);

    try std.testing.expectEqualStrings("20250101T000000Z", &signed.amz_date.?);
    try std.testing.expectEqualStrings("IQoJb3JpZ2luX2VjEC", signed.session_token.?);
    try std.testing.expect(std.mem.startsWith(
        u8,
        signed.authorization,
        "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20250101/us-east-1/bedrock/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=",
    ));
    try std.testing.expectEqual(@as(usize, 64), signed.payload_hash.?.len);
}

test "encodeConverseRequest sets explicit maxTokens, system prompt, tools, and merges consecutive tool results" {
    const allocator = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = @constCast("tu_1"),
        .name = @constCast("codemode"),
        .arguments = @constCast("{\"code\":\"return 1;\"}"),
    }};
    const messages = [_]Message{
        .{ .role = .system, .content = "Be concise." },
        .{ .role = .user, .content = "Run check" },
        .{ .role = .assistant, .content = "", .tool_calls = &calls },
        .{ .role = .tool, .content = "{\"value\":1}", .tool_call_id = "tu_1", .tool_name = "codemode" },
        .{ .role = .tool, .content = "{\"value\":2}", .tool_call_id = "tu_2", .tool_name = "codemode" },
    };
    const tools = [_]provider_mod.ToolDefinition{.{
        .name = "codemode",
        .description = "Run JS",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"string\"}}}",
    }};

    const body = try encodeConverseRequest(allocator, "us.amazon.nova-pro-v1:0", .{
        .messages = &messages,
        .tools = &tools,
    }, 4096);
    defer allocator.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    try std.testing.expectEqual(@as(i64, 4096), root.get("inferenceConfig").?.object.get("maxTokens").?.integer);
    try std.testing.expectEqualStrings("Be concise.", root.get("system").?.array.items[0].object.get("text").?.string);

    const msgs = root.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), msgs.len);
    try std.testing.expectEqualStrings("user", msgs[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("assistant", msgs[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("codemode", msgs[1].object.get("content").?.array.items[0].object.get("toolUse").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("user", msgs[2].object.get("role").?.string);
    try std.testing.expectEqual(@as(usize, 2), msgs[2].object.get("content").?.array.items.len);
    try std.testing.expectEqualStrings("tu_1", msgs[2].object.get("content").?.array.items[0].object.get("toolResult").?.object.get("toolUseId").?.string);
    try std.testing.expectEqualStrings("tu_2", msgs[2].object.get("content").?.array.items[1].object.get("toolResult").?.object.get("toolUseId").?.string);

    const tool_spec = root.get("toolConfig").?.object.get("tools").?.array.items[0].object.get("toolSpec").?.object;
    try std.testing.expectEqualStrings("codemode", tool_spec.get("name").?.string);
    try std.testing.expectEqualStrings("object", tool_spec.get("inputSchema").?.object.get("json").?.object.get("type").?.string);
}

test "ConverseStreamAccumulator decodes binary EventStream reasoning, text, chunked toolUse, usage, and throttling errors" {
    const allocator = std.testing.allocator;
    const SinkRecorder = struct {
        buf: std.ArrayList(u8) = .empty,
        allocator: std.mem.Allocator,
        fn onDelta(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.buf.appendSlice(self.allocator, chunk) catch return false;
            return true;
        }
    };
    var text_rec = SinkRecorder{ .allocator = allocator };
    defer text_rec.buf.deinit(allocator);
    var reason_rec = SinkRecorder{ .allocator = allocator };
    defer reason_rec.buf.deinit(allocator);

    const text_sink = StreamSink{ .ctx = &text_rec, .onDelta = SinkRecorder.onDelta };
    const reason_sink = StreamSink{ .ctx = &reason_rec, .onDelta = SinkRecorder.onDelta };

    var acc = ConverseStreamAccumulator.init(allocator);
    defer acc.deinit();

    const f1 = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"reasoningContent\":{\"text\":\"plan\"}}}");
    defer allocator.free(f1);
    const f2 = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockDelta", "{\"contentBlockIndex\":1,\"delta\":{\"text\":\"Hello \"}}");
    defer allocator.free(f2);
    const f3 = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockDelta", "{\"contentBlockIndex\":1,\"delta\":{\"text\":\"Bedrock\"}}");
    defer allocator.free(f3);
    const f4 = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockStart", "{\"contentBlockIndex\":2,\"start\":{\"toolUse\":{\"toolUseId\":\"tu_9\",\"name\":\"codemode\"}}}");
    defer allocator.free(f4);
    const f5 = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockDelta", "{\"contentBlockIndex\":2,\"delta\":{\"toolUse\":{\"input\":\"{\\\"code\\\":\"}}}");
    defer allocator.free(f5);
    const f6 = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockDelta", "{\"contentBlockIndex\":2,\"delta\":{\"toolUse\":{\"input\":\"\\\"1+1\\\"}\"}}}");
    defer allocator.free(f6);
    const f7 = try buildTestEventFrame(allocator, "event", ":event-type", "metadata", "{\"usage\":{\"inputTokens\":120,\"outputTokens\":35,\"cacheReadInputTokens\":80}}");
    defer allocator.free(f7);

    try acc.feedFrame(f1, text_sink, reason_sink);
    try acc.feedFrame(f2, text_sink, reason_sink);
    try acc.feedFrame(f3, text_sink, reason_sink);
    try acc.feedFrame(f4, text_sink, reason_sink);
    try acc.feedFrame(f5, text_sink, reason_sink);
    try acc.feedFrame(f6, text_sink, reason_sink);
    try acc.feedFrame(f7, text_sink, reason_sink);

    const resp = try acc.finish("us.anthropic.claude-sonnet-4-6");
    defer resp.deinit(allocator);

    try std.testing.expectEqualStrings("Hello Bedrock", text_rec.buf.items);
    try std.testing.expectEqualStrings("plan", reason_rec.buf.items);
    try std.testing.expectEqualStrings("Hello Bedrock", resp.text);
    try std.testing.expectEqualStrings("plan", resp.reasoning.?);
    try std.testing.expectEqual(@as(usize, 1), resp.tool_calls.len);
    try std.testing.expectEqualStrings("tu_9", resp.tool_calls[0].id);
    try std.testing.expectEqualStrings("codemode", resp.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"code\":\"1+1\"}", resp.tool_calls[0].arguments);
    try std.testing.expectEqual(@as(?u64, 120), resp.usage.prompt_tokens);
    try std.testing.expectEqual(@as(?u64, 35), resp.usage.completion_tokens);
    try std.testing.expectEqual(@as(?u64, 80), resp.usage.cached_tokens);

    const err_frame = try buildTestEventFrame(allocator, "exception", ":exception-type", "throttlingException", "{\"message\":\"slow down\"}");
    defer allocator.free(err_frame);
    var detail: provider_mod.ErrorDetail = .{};
    acc.error_detail = &detail;
    try std.testing.expectError(error.RateLimited, acc.feedFrame(err_frame, text_sink, reason_sink));
    try std.testing.expectEqualStrings("throttlingException: slow down", detail.slice());
}

test "ConverseStream that spends max_tokens before any content returns no text, no tool call and stop reason max_tokens" {
    const allocator = std.testing.allocator;
    const NullSink = struct {
        fn onDelta(_: *anyopaque, _: []const u8) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    const sink = StreamSink{ .ctx = &dummy, .onDelta = NullSink.onDelta };

    var acc = ConverseStreamAccumulator.init(allocator);
    defer acc.deinit();

    const start = try buildTestEventFrame(allocator, "event", ":event-type", "messageStart", "{\"role\":\"assistant\"}");
    defer allocator.free(start);
    const stop = try buildTestEventFrame(allocator, "event", ":event-type", "messageStop", "{\"stopReason\":\"max_tokens\"}");
    defer allocator.free(stop);
    const metadata = try buildTestEventFrame(allocator, "event", ":event-type", "metadata", "{\"usage\":{\"inputTokens\":150000,\"outputTokens\":8192}}");
    defer allocator.free(metadata);

    try acc.feedFrame(start, sink, null);
    try acc.feedFrame(stop, sink, null);
    try acc.feedFrame(metadata, sink, null);

    const resp = try acc.finish("us.anthropic.claude-fable-5-2");
    defer resp.deinit(allocator);

    try std.testing.expectEqualStrings("", resp.text);
    try std.testing.expectEqual(@as(usize, 0), resp.tool_calls.len);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .max_tokens), resp.stop_reason);
    try std.testing.expectEqual(@as(?u64, 8192), resp.usage.completion_tokens);
    try std.testing.expect(!resp.hasTruncatedToolCalls());
}

test "ConverseStream stopped by a content filter or guardrail reports that reason instead of a generic one" {
    const allocator = std.testing.allocator;
    const NullSink = struct {
        fn onDelta(_: *anyopaque, _: []const u8) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    const sink = StreamSink{ .ctx = &dummy, .onDelta = NullSink.onDelta };

    const Case = struct { stop_frame: []const u8, reason: []const u8 };
    const cases = [_]Case{
        .{ .stop_frame = "{\"stopReason\":\"content_filtered\"}", .reason = "content_filtered" },
        .{ .stop_frame = "{\"stopReason\":\"guardrail_intervened\"}", .reason = "guardrail_intervened" },
        .{ .stop_frame = "{\"stopReason\":\"stop_sequence\"}", .reason = "other" },
    };
    for (cases) |case| {
        var acc = ConverseStreamAccumulator.init(allocator);
        defer acc.deinit();

        const start = try buildTestEventFrame(allocator, "event", ":event-type", "messageStart", "{\"role\":\"assistant\"}");
        defer allocator.free(start);
        const stop = try buildTestEventFrame(allocator, "event", ":event-type", "messageStop", case.stop_frame);
        defer allocator.free(stop);

        try acc.feedFrame(start, sink, null);
        try acc.feedFrame(stop, sink, null);

        const resp = try acc.finish("us.anthropic.claude-fable-5-2");
        defer resp.deinit(allocator);

        try std.testing.expectEqualStrings("", resp.text);
        try std.testing.expectEqualStrings(case.reason, @tagName(resp.stop_reason.?));
    }
}

test "ConverseStream ending in max_tokens mid tool-use reports truncated tool calls with output token count" {
    const allocator = std.testing.allocator;
    const NullSink = struct {
        fn onDelta(_: *anyopaque, _: []const u8) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    const sink = StreamSink{ .ctx = &dummy, .onDelta = NullSink.onDelta };

    var acc = ConverseStreamAccumulator.init(allocator);
    defer acc.deinit();

    const start = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockStart", "{\"contentBlockIndex\":0,\"start\":{\"toolUse\":{\"toolUseId\":\"tu_big\",\"name\":\"codemode\"}}}");
    defer allocator.free(start);
    const partial = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{\\\"code\\\":\\\"writeFile(\"}}}");
    defer allocator.free(partial);
    const stop = try buildTestEventFrame(allocator, "event", ":event-type", "messageStop", "{\"stopReason\":\"max_tokens\"}");
    defer allocator.free(stop);
    const metadata = try buildTestEventFrame(allocator, "event", ":event-type", "metadata", "{\"usage\":{\"inputTokens\":900,\"outputTokens\":8192}}");
    defer allocator.free(metadata);

    try acc.feedFrame(start, sink, null);
    try acc.feedFrame(partial, sink, null);
    try acc.feedFrame(stop, sink, null);
    try acc.feedFrame(metadata, sink, null);

    const resp = try acc.finish("us.anthropic.claude-sonnet-4-6");
    defer resp.deinit(allocator);

    try std.testing.expectEqual(@as(?provider_mod.StopReason, .max_tokens), resp.stop_reason);
    try std.testing.expect(resp.hasTruncatedToolCalls());
    const tool_error = try provider_mod.formatTruncatedToolCallError(allocator, resp.usage);
    defer allocator.free(tool_error);
    try std.testing.expectEqualStrings(
        "{\"error\":\"Your response was truncated at the output token limit (8192 tokens). Split the work into smaller tool calls.\"}",
        tool_error,
    );
}

test "ConverseStream ending in tool_use keeps complete tool calls executable" {
    const allocator = std.testing.allocator;
    const NullSink = struct {
        fn onDelta(_: *anyopaque, _: []const u8) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    const sink = StreamSink{ .ctx = &dummy, .onDelta = NullSink.onDelta };

    var acc = ConverseStreamAccumulator.init(allocator);
    defer acc.deinit();

    const start = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockStart", "{\"contentBlockIndex\":0,\"start\":{\"toolUse\":{\"toolUseId\":\"tu_ok\",\"name\":\"codemode\"}}}");
    defer allocator.free(start);
    const input = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{\\\"code\\\":\\\"1+1\\\"}\"}}}");
    defer allocator.free(input);
    const stop = try buildTestEventFrame(allocator, "event", ":event-type", "messageStop", "{\"stopReason\":\"tool_use\"}");
    defer allocator.free(stop);

    try acc.feedFrame(start, sink, null);
    try acc.feedFrame(input, sink, null);
    try acc.feedFrame(stop, sink, null);

    const resp = try acc.finish("us.anthropic.claude-sonnet-4-6");
    defer resp.deinit(allocator);

    try std.testing.expectEqual(@as(?provider_mod.StopReason, .tool_use), resp.stop_reason);
    try std.testing.expect(!resp.hasTruncatedToolCalls());
    try std.testing.expectEqualStrings("{\"code\":\"1+1\"}", resp.tool_calls[0].arguments);
}

test "parseConverseResponse surfaces max_tokens and end_turn stop reasons" {
    const allocator = std.testing.allocator;

    const truncated = try parseConverseResponse(allocator, "m",
        \\{"output":{"message":{"role":"assistant","content":[{"toolUse":{"toolUseId":"tu_1","name":"codemode","input":{}}}]}},
        \\ "stopReason":"max_tokens","usage":{"inputTokens":5,"outputTokens":4096}}
    );
    defer truncated.deinit(allocator);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .max_tokens), truncated.stop_reason);
    try std.testing.expect(truncated.hasTruncatedToolCalls());
    try std.testing.expectEqual(@as(?u64, 4096), truncated.usage.completion_tokens);

    const finished = try parseConverseResponse(allocator, "m",
        \\{"output":{"message":{"role":"assistant","content":[{"text":"done"}]}},"stopReason":"end_turn"}
    );
    defer finished.deinit(allocator);
    try std.testing.expectEqual(@as(?provider_mod.StopReason, .end_turn), finished.stop_reason);
    try std.testing.expect(!finished.hasTruncatedToolCalls());
    try std.testing.expectEqualStrings("done", finished.text);
}

test "BedrockProvider streams ConverseStream over HTTP with Bearer auth and lists inference profiles" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const f1 = try buildTestEventFrame(allocator, "event", ":event-type", "contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"Hi from Bedrock\"}}");
    defer allocator.free(f1);
    const f2 = try buildTestEventFrame(allocator, "event", ":event-type", "metadata", "{\"usage\":{\"inputTokens\":10,\"outputTokens\":4}}");
    defer allocator.free(f2);
    const stream_body = try std.mem.concat(allocator, u8, &.{ f1, f2 });
    defer allocator.free(stream_body);

    const LocalServer = struct {
        server: std.Io.net.Server,
        io: std.Io,
        body: []const u8,
        content_type: []const u8,
        saw_auth: [256]u8 = undefined,
        saw_auth_len: usize = 0,
        saw_target: [256]u8 = undefined,
        saw_target_len: usize = 0,

        fn serveOne(self: *@This()) void {
            var stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var rb: [4096]u8 = undefined;
            var wb: [4096]u8 = undefined;
            var r = stream.reader(self.io, &rb);
            var w = stream.writer(self.io, &wb);
            var http_server = std.http.Server.init(&r.interface, &w.interface);
            var req = http_server.receiveHead() catch return;

            const tlen = @min(req.head.target.len, self.saw_target.len);
            @memcpy(self.saw_target[0..tlen], req.head.target[0..tlen]);
            self.saw_target_len = tlen;

            var it = req.iterateHeaders();
            while (it.next()) |hdr| {
                if (std.ascii.eqlIgnoreCase(hdr.name, "authorization")) {
                    const alen = @min(hdr.value.len, self.saw_auth.len);
                    @memcpy(self.saw_auth[0..alen], hdr.value[0..alen]);
                    self.saw_auth_len = alen;
                }
            }

            var br_buf: [1024]u8 = undefined;
            const br = req.readerExpectNone(&br_buf);
            var discard: [512]u8 = undefined;
            while (true) {
                const n = br.readSliceShort(&discard) catch break;
                if (n == 0) break;
            }

            req.respond(self.body, .{
                .status = .ok,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = self.content_type },
                },
            }) catch return;
        }
    };

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    const srv_socket = try addr.listen(io, .{ .reuse_address = true });
    var srv = LocalServer{
        .server = srv_socket,
        .io = io,
        .body = stream_body,
        .content_type = "application/vnd.amazon.eventstream",
    };
    defer srv.server.deinit(io);
    const port = srv.server.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, LocalServer.serveOne, .{&srv});

    const endpoint = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{port});
    defer allocator.free(endpoint);

    var provider = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "us.anthropic.claude-sonnet-4-6",
        .runtime_endpoint = endpoint,
        .auth = .{
            .bearer_token = "test-bedrock-key",
            .allow_cli_credentials = false,
        },
    });
    defer provider.deinit();

    const StreamRec = struct {
        chunks: std.ArrayList(u8) = .empty,
        allocator: std.mem.Allocator,
        fn onDelta(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.chunks.appendSlice(self.allocator, chunk) catch return false;
            return true;
        }
    };
    var rec = StreamRec{ .allocator = allocator };
    defer rec.chunks.deinit(allocator);

    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};
    const resp = try provider.complete(allocator, io, .{
        .messages = &msgs,
        .stream_sink = .{ .ctx = &rec, .onDelta = StreamRec.onDelta },
    });
    defer resp.deinit(allocator);
    thread.join();

    try std.testing.expectEqualStrings("Bearer test-bedrock-key", srv.saw_auth[0..srv.saw_auth_len]);
    try std.testing.expectEqualStrings("/model/us.anthropic.claude-sonnet-4-6/converse-stream", srv.saw_target[0..srv.saw_target_len]);
    try std.testing.expectEqualStrings("Hi from Bedrock", resp.text);
    try std.testing.expectEqualStrings("Hi from Bedrock", rec.chunks.items);
    try std.testing.expectEqual(@as(?u64, 10), resp.usage.prompt_tokens);

    const profile_json =
        \\{"inferenceProfileSummaries":[{"inferenceProfileId":"us.anthropic.claude-sonnet-4-6","status":"ACTIVE"},{"inferenceProfileId":"us.amazon.nova-pro-v1:0","status":"ACTIVE"}]}
    ;
    var parsed_ids: std.ArrayList([]u8) = .empty;
    defer {
        for (parsed_ids.items) |id| allocator.free(id);
        parsed_ids.deinit(allocator);
    }
    try appendInferenceProfileIds(allocator, &parsed_ids, profile_json);
    try std.testing.expectEqual(@as(usize, 2), parsed_ids.items.len);
    try std.testing.expectEqualStrings("us.anthropic.claude-sonnet-4-6", parsed_ids.items[0]);
    try std.testing.expectEqualStrings("us.amazon.nova-pro-v1:0", parsed_ids.items[1]);
}

test "BedrockProvider supports bedrock-mantle OpenAI-compatible URLs and SigV4 bedrock-mantle signing" {
    const allocator = std.testing.allocator;
    const base = try mantleBaseUrl(allocator, "us-west-2", null);
    defer allocator.free(base);
    try std.testing.expectEqualStrings("https://bedrock-mantle.us-west-2.api.aws/v1", base);

    const url = try openai_compat_mod.chatCompletionsUrl(allocator, base);
    defer allocator.free(url);
    const uri = try std.Uri.parse(url);
    const signed = try signSigV4(
        allocator,
        "POST",
        uri,
        "{\"model\":\"qwen.qwen3-coder\"}",
        "us-west-2",
        ApiMode.mantle.sigv4Service(),
        "AKIAIOSFODNN7EXAMPLE",
        "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        null,
        1735689600,
    );
    defer signed.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, signed.authorization, "/20250101/us-west-2/bedrock-mantle/aws4_request") != null);
}

test "BedrockProvider auto-routes Mantle-only models on Converse rejection and caches routing for subsequent turns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const CounterServer = struct {
        server: std.Io.net.Server,
        io: std.Io,
        status: std.http.Status,
        body: []const u8,
        content_type: []const u8,
        expected_hits: usize,
        hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn serve(self: *@This()) void {
            var count: usize = 0;
            while (count < self.expected_hits) : (count += 1) {
                var stream = self.server.accept(self.io) catch return;
                defer stream.close(self.io);
                _ = self.hits.fetchAdd(1, .acq_rel);
                var rb: [4096]u8 = undefined;
                var wb: [4096]u8 = undefined;
                var r = stream.reader(self.io, &rb);
                var w = stream.writer(self.io, &wb);
                var http_server = std.http.Server.init(&r.interface, &w.interface);
                var req = http_server.receiveHead() catch return;
                var br_buf: [1024]u8 = undefined;
                const br = req.readerExpectNone(&br_buf);
                var discard: [512]u8 = undefined;
                while (true) {
                    const n = br.readSliceShort(&discard) catch break;
                    if (n == 0) break;
                }
                req.respond(self.body, .{
                    .status = self.status,
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = self.content_type },
                    },
                }) catch return;
            }
        }
    };

    const addr1 = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var converse_srv = CounterServer{
        .server = try addr1.listen(io, .{ .reuse_address = true }),
        .io = io,
        .status = .bad_request,
        .body = "{\"message\":\"Model not supported on Converse\"}",
        .content_type = "application/json",
        .expected_hits = 1,
    };
    defer converse_srv.server.deinit(io);

    const addr2 = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    const mantle_sse =
        "data: {\"model\":\"qwen.qwen3-coder\",\"choices\":[{\"delta\":{\"content\":\"from mantle\"}}]}\n\n" ++
        "data: [DONE]\n\n";
    var mantle_srv = CounterServer{
        .server = try addr2.listen(io, .{ .reuse_address = true }),
        .io = io,
        .status = .ok,
        .body = mantle_sse,
        .content_type = "text/event-stream",
        .expected_hits = 2,
    };
    defer mantle_srv.server.deinit(io);

    const t1 = try std.Thread.spawn(.{}, CounterServer.serve, .{&converse_srv});
    const t2 = try std.Thread.spawn(.{}, CounterServer.serve, .{&mantle_srv});

    const conv_ep = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{converse_srv.server.socket.address.getPort()});
    defer allocator.free(conv_ep);
    const mantle_ep = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{mantle_srv.server.socket.address.getPort()});
    defer allocator.free(mantle_ep);

    var provider = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "qwen.qwen3-coder",
        .api_mode = .auto,
        .runtime_endpoint = conv_ep,
        .mantle_endpoint = mantle_ep,
        .auth = .{
            .bearer_token = "tok",
            .allow_cli_credentials = false,
        },
    });
    defer provider.deinit();

    const SinkNoop = struct {
        fn onDelta(_: *anyopaque, _: []const u8) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    const sink = StreamSink{ .ctx = &dummy, .onDelta = SinkNoop.onDelta };
    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};

    const r1 = try provider.complete(allocator, io, .{ .messages = &msgs, .stream_sink = sink });
    defer r1.deinit(allocator);
    try std.testing.expectEqualStrings("from mantle", r1.text);

    const r2 = try provider.complete(allocator, io, .{ .messages = &msgs, .stream_sink = sink });
    defer r2.deinit(allocator);
    try std.testing.expectEqualStrings("from mantle", r2.text);

    t1.join();
    t2.join();

    try std.testing.expectEqual(@as(usize, 1), converse_srv.hits.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), mantle_srv.hits.load(.acquire));
}

const ScriptedConverseServer = struct {
    const Reply = struct {
        status: std.http.Status,
        body: []const u8,
        content_type: []const u8 = "application/json",
    };

    server: std.Io.net.Server,
    io: std.Io,
    replies: []const Reply,
    max_tokens_seen: [8]?u32 = @splat(null),
    fine_grained_seen: [8]bool = @splat(false),
    hits: usize = 0,

    fn listen(io: std.Io, replies: []const Reply) !ScriptedConverseServer {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return .{ .server = try addr.listen(io, .{ .reuse_address = true }), .io = io, .replies = replies };
    }

    fn endpoint(self: *const ScriptedConverseServer, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{self.server.socket.address.getPort()});
    }

    fn serve(self: *ScriptedConverseServer) void {
        for (self.replies) |reply| {
            var stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var rb: [4096]u8 = undefined;
            var wb: [4096]u8 = undefined;
            var r = stream.reader(self.io, &rb);
            var w = stream.writer(self.io, &wb);
            var http_server = std.http.Server.init(&r.interface, &w.interface);
            var req = http_server.receiveHead() catch return;
            var br_buf: [1024]u8 = undefined;
            const br = req.readerExpectNone(&br_buf);
            var body: [16 * 1024]u8 = undefined;
            const len = br.readSliceShort(&body) catch 0;
            self.max_tokens_seen[self.hits] = sentMaxTokens(body[0..len]);
            self.fine_grained_seen[self.hits] = testRequestAsksForFineGrainedToolStreaming(std.testing.allocator, body[0..len]);
            self.hits += 1;
            req.respond(reply.body, .{
                .status = reply.status,
                .extra_headers = &.{.{ .name = "content-type", .value = reply.content_type }},
            }) catch return;
        }
    }

    fn sentMaxTokens(body: []const u8) ?u32 {
        const marker = "\"maxTokens\":";
        const start = std.mem.indexOf(u8, body, marker) orelse return null;
        const digits = body[start + marker.len ..];
        var end: usize = 0;
        while (end < digits.len and std.ascii.isDigit(digits[end])) end += 1;
        return std.fmt.parseInt(u32, digits[0..end], 10) catch null;
    }
};

const converse_ok_reply: ScriptedConverseServer.Reply = .{
    .status = .ok,
    .body = "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"text\":\"ok\"}]}},\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":5,\"outputTokens\":2}}",
};

const closed_mantle_endpoint = "http://127.0.0.1:1";

test "Converse asks for the model's output ceiling and keeps 8192 for models Simplex does not know" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_]struct { model: []const u8, expected: u32 }{
        .{ .model = "us.anthropic.claude-fable-5-2", .expected = 128_000 },
        .{ .model = "global.anthropic.claude-opus-4-6-v1", .expected = 128_000 },
        .{ .model = "anthropic.claude-sonnet-4-5-20250929-v1:0", .expected = 64_000 },
        .{ .model = "us.anthropic.claude-opus-4-1-20250805-v1:0", .expected = 32_000 },
        .{ .model = "us.amazon.nova-pro-v1:0", .expected = 8192 },
    };
    const replies: [cases.len]ScriptedConverseServer.Reply = @splat(converse_ok_reply);
    var srv = try ScriptedConverseServer.listen(io, &replies);
    defer srv.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, ScriptedConverseServer.serve, .{&srv});
    const runtime_endpoint = try srv.endpoint(allocator);
    defer allocator.free(runtime_endpoint);

    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};
    for (cases) |case| {
        var provider = BedrockProvider.init(allocator, .{
            .region = "us-east-1",
            .model = case.model,
            .api_mode = .converse,
            .runtime_endpoint = runtime_endpoint,
            .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
        });
        defer provider.deinit();
        const resp = try provider.complete(allocator, io, .{ .messages = &msgs });
        defer resp.deinit(allocator);
        try std.testing.expectEqualStrings("ok", resp.text);
    }
    thread.join();

    for (cases, 0..) |case, index| {
        try std.testing.expectEqual(@as(?u32, case.expected), srv.max_tokens_seen[index]);
    }
}

test "Converse asks Anthropic models for fine-grained tool streaming and sends other model families no beta" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_]struct { model: []const u8, fine_grained: bool }{
        .{ .model = "global.anthropic.claude-opus-5-5", .fine_grained = true },
        .{ .model = "us.anthropic.claude-haiku-4-5-20251001-v1:0", .fine_grained = true },
        .{ .model = "arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-sonnet-4-6", .fine_grained = true },
        .{ .model = "us.amazon.nova-pro-v1:0", .fine_grained = false },
        .{ .model = "us.meta.llama3-3-70b-instruct-v1:0", .fine_grained = false },
        .{ .model = "mistral.mistral-large-2407-v1:0", .fine_grained = false },
    };
    const replies: [cases.len]ScriptedConverseServer.Reply = @splat(converse_ok_reply);
    var srv = try ScriptedConverseServer.listen(io, &replies);
    defer srv.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, ScriptedConverseServer.serve, .{&srv});
    const runtime_endpoint = try srv.endpoint(allocator);
    defer allocator.free(runtime_endpoint);

    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};
    for (cases) |case| {
        var provider = BedrockProvider.init(allocator, .{
            .region = "us-east-1",
            .model = case.model,
            .api_mode = .converse,
            .runtime_endpoint = runtime_endpoint,
            .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
        });
        defer provider.deinit();
        const resp = try provider.complete(allocator, io, .{ .messages = &msgs });
        defer resp.deinit(allocator);
        try std.testing.expectEqualStrings("ok", resp.text);
    }
    thread.join();

    for (cases, 0..) |case, index| {
        try std.testing.expectEqual(case.fine_grained, srv.fine_grained_seen[index]);
    }
}

test "Converse retries once at the limit Bedrock states when it refuses maxTokens, instead of falling back to Mantle" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const replies = [_]ScriptedConverseServer.Reply{
        .{ .status = .bad_request, .body = "{\"message\":\"The maximum tokens you requested exceeds the model limit of 64000. Try again with a maximum tokens value that is lower than 64000.\"}" },
        converse_ok_reply,
    };
    var srv = try ScriptedConverseServer.listen(io, &replies);
    defer srv.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, ScriptedConverseServer.serve, .{&srv});
    const runtime_endpoint = try srv.endpoint(allocator);
    defer allocator.free(runtime_endpoint);

    var provider = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "us.anthropic.claude-fable-5-2",
        .api_mode = .auto,
        .runtime_endpoint = runtime_endpoint,
        .mantle_endpoint = closed_mantle_endpoint,
        .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
    });
    defer provider.deinit();

    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};
    const resp = try provider.complete(allocator, io, .{ .messages = &msgs });
    defer resp.deinit(allocator);
    thread.join();

    try std.testing.expectEqualStrings("ok", resp.text);
    try std.testing.expectEqual(@as(usize, 2), srv.hits);
    try std.testing.expectEqual(@as(?u32, 128_000), srv.max_tokens_seen[0]);
    try std.testing.expectEqual(@as(?u32, 64_000), srv.max_tokens_seen[1]);
    try std.testing.expect(!provider.routesToMantle(io, "us.anthropic.claude-fable-5-2"));
}

test "Converse reports a refused maxTokens by name after one lower retry and never treats it as context overflow" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const refusal: ScriptedConverseServer.Reply = .{
        .status = .bad_request,
        .body = "{\"message\":\"The maximum tokens you requested exceeds the model limit of 64000. Try again with a maximum tokens value that is lower than 64000.\"}",
    };
    const replies = [_]ScriptedConverseServer.Reply{ refusal, refusal };
    var srv = try ScriptedConverseServer.listen(io, &replies);
    defer srv.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, ScriptedConverseServer.serve, .{&srv});
    const runtime_endpoint = try srv.endpoint(allocator);
    defer allocator.free(runtime_endpoint);

    var provider = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "us.anthropic.claude-fable-5-2",
        .api_mode = .auto,
        .runtime_endpoint = runtime_endpoint,
        .mantle_endpoint = closed_mantle_endpoint,
        .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
    });
    defer provider.deinit();

    var detail: provider_mod.ErrorDetail = .{};
    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};
    try std.testing.expectError(error.InvalidResponse, provider.complete(allocator, io, .{ .messages = &msgs, .error_detail = &detail }));
    thread.join();

    try std.testing.expectEqual(@as(usize, 2), srv.hits);
    try std.testing.expectEqual(@as(?u32, 64_000), srv.max_tokens_seen[1]);
    try std.testing.expectEqualStrings(
        "Bedrock refused maxTokens 64000 for us.anthropic.claude-fable-5-2; set SIMPLEX_BEDROCK_MAX_TOKENS below the model's limit. " ++
            "HTTP 400: The maximum tokens you requested exceeds the model limit of 64000. Try again with a maximum tokens value that is lower than 64000.",
        detail.slice(),
    );
    try std.testing.expect(!provider_mod.isContextOverflowError(detail.slice()));
    try std.testing.expect(!provider.routesToMantle(io, "us.anthropic.claude-fable-5-2"));
}

test "Converse input-too-long rejection in auto mode returns the overflow error for compaction instead of trying Mantle" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const replies = [_]ScriptedConverseServer.Reply{
        .{ .status = .bad_request, .body = "{\"message\":\"Input is too long for requested model.\"}" },
    };
    var srv = try ScriptedConverseServer.listen(io, &replies);
    defer srv.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, ScriptedConverseServer.serve, .{&srv});
    const runtime_endpoint = try srv.endpoint(allocator);
    defer allocator.free(runtime_endpoint);

    var provider = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "us.anthropic.claude-sonnet-4-5-20250929-v1:0",
        .api_mode = .auto,
        .runtime_endpoint = runtime_endpoint,
        .mantle_endpoint = closed_mantle_endpoint,
        .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
    });
    defer provider.deinit();

    var detail: provider_mod.ErrorDetail = .{};
    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};
    const result = provider.complete(allocator, io, .{ .messages = &msgs, .error_detail = &detail });
    thread.join();

    try std.testing.expectError(error.InvalidResponse, result);
    try std.testing.expectEqual(@as(usize, 1), srv.hits);
    try std.testing.expectEqualStrings("HTTP 400: Input is too long for requested model.", detail.slice());
    try std.testing.expect(provider_mod.isContextOverflowError(detail.slice()));
    try std.testing.expect(!provider.routesToMantle(io, "us.anthropic.claude-sonnet-4-5-20250929-v1:0"));
}

test "ConverseStream validation exception refusing maxTokens is retried at the limit Bedrock states" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const refusal_frame = try buildTestEventFrame(
        allocator,
        "exception",
        ":exception-type",
        "validationException",
        "{\"message\":\"The maximum tokens you requested exceeds the model limit of 64000. Try again with a maximum tokens value that is lower than 64000.\"}",
    );
    defer allocator.free(refusal_frame);
    const replies = [_]ScriptedConverseServer.Reply{
        .{ .status = .ok, .body = refusal_frame, .content_type = "application/vnd.amazon.eventstream" },
        converse_ok_reply,
    };
    var srv = try ScriptedConverseServer.listen(io, &replies);
    defer srv.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, ScriptedConverseServer.serve, .{&srv});
    const runtime_endpoint = try srv.endpoint(allocator);
    defer allocator.free(runtime_endpoint);

    var provider = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "us.anthropic.claude-fable-5-2",
        .api_mode = .auto,
        .runtime_endpoint = runtime_endpoint,
        .mantle_endpoint = closed_mantle_endpoint,
        .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
    });
    defer provider.deinit();

    const NullSink = struct {
        fn onDelta(_: *anyopaque, _: []const u8) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    const sink = StreamSink{ .ctx = &dummy, .onDelta = NullSink.onDelta };
    const msgs = [_]Message{.{ .role = .user, .content = "hi" }};
    const resp = try provider.complete(allocator, io, .{ .messages = &msgs, .stream_sink = sink });
    defer resp.deinit(allocator);
    thread.join();

    try std.testing.expectEqualStrings("ok", resp.text);
    try std.testing.expectEqual(@as(usize, 2), srv.hits);
    try std.testing.expectEqual(@as(?u32, 128_000), srv.max_tokens_seen[0]);
    try std.testing.expectEqual(@as(?u32, 64_000), srv.max_tokens_seen[1]);
    try std.testing.expect(!provider.routesToMantle(io, "us.anthropic.claude-fable-5-2"));
}

test "converseModelLimits matches region prefixes, ARNs, and versioned ids exactly and ignores unknown models" {
    const known = [_]struct { model: []const u8, max_output: u32, context: u32 }{
        .{ .model = "us.anthropic.claude-fable-5-2", .max_output = 128_000, .context = 1_000_000 },
        .{ .model = "us.anthropic.claude-sonnet-4-6", .max_output = 64_000, .context = 1_000_000 },
        .{ .model = "eu.anthropic.claude-haiku-4-5-20251001-v1:0", .max_output = 64_000, .context = 200_000 },
        .{ .model = "arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-opus-4-5-20251101-v1:0", .max_output = 64_000, .context = 200_000 },
        .{ .model = "anthropic.claude-opus-4-1", .max_output = 32_000, .context = 200_000 },
    };
    for (known) |case| {
        const limits = converseModelLimits(case.model) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.max_output, limits.max_output_tokens);
        try std.testing.expectEqual(case.context, limits.context_window_tokens);
    }
    for ([_][]const u8{
        "us.anthropic.claude-opus-6",
        "us.anthropic.claude-opus-4",
        "us.anthropic.claude-fable-5-2x",
        "us.amazon.nova-pro-v1:0",
        "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/abc123",
        "",
    }) |model| {
        try std.testing.expectEqual(@as(?ModelLimits, null), converseModelLimits(model));
    }
}

test "converseMaxTokens fits output beside the estimated input but never below the old 8192 default" {
    const allocator = std.testing.allocator;
    const text = try allocator.alloc(u8, 570_000);
    defer allocator.free(text);
    @memset(text, 'a');
    const large_input = [_]Message{.{ .role = .user, .content = text[0..420_000] }};
    const nearly_full = [_]Message{.{ .role = .user, .content = text }};
    const images: [100]image.Attachment = @splat(.{ .format = .png, .bytes = "\x89PNG" });
    const image_heavy = [_]Message{.{ .role = .user, .content = "", .images = &images }};

    try std.testing.expectEqual(@as(u32, 39_000), converseMaxTokens(null, "us.anthropic.claude-sonnet-4-5-20250929-v1:0", .{ .messages = &large_input }));
    try std.testing.expectEqual(@as(u32, 128_000), converseMaxTokens(null, "us.anthropic.claude-fable-5-2", .{ .messages = &large_input }));
    try std.testing.expectEqual(@as(u32, 8192), converseMaxTokens(null, "us.anthropic.claude-sonnet-4-5-20250929-v1:0", .{ .messages = &nearly_full }));
    try std.testing.expectEqual(@as(u32, 16_000), converseMaxTokens(null, "us.anthropic.claude-sonnet-4-5-20250929-v1:0", .{ .messages = &image_heavy }));
    try std.testing.expectEqual(@as(u32, 39_000), converseMaxTokens(100_000, "us.anthropic.claude-sonnet-4-5-20250929-v1:0", .{ .messages = &large_input }));
    try std.testing.expectEqual(@as(u32, 4096), converseMaxTokens(4096, "us.anthropic.claude-sonnet-4-5-20250929-v1:0", .{ .messages = &nearly_full }));
    try std.testing.expectEqual(@as(u32, 50_000), converseMaxTokens(50_000, "us.amazon.nova-pro-v1:0", .{ .messages = &nearly_full }));
    try std.testing.expectEqual(@as(u32, 8192), converseMaxTokens(null, "us.amazon.nova-pro-v1:0", .{ .messages = &nearly_full }));
}

test "Bedrock Converse keeps user images alongside merged tool results with raw base64 bytes" {
    const allocator = std.testing.allocator;
    const messages = [_]Message{
        .{ .role = .tool, .content = "tool output", .tool_call_id = "tool-1" },
        .{ .role = .user, .content = "caption", .images = &.{.{ .format = .jpeg, .bytes = "\xff" }} },
        .{ .role = .user, .content = "", .images = &.{.{ .format = .webp, .bytes = "\x00\xff" }} },
    };
    const body = try encodeConverseRequest(allocator, "us.amazon.nova-pro-v1:0", .{ .messages = &messages }, 1024);
    defer allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();

    const wire_messages = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), wire_messages.len);
    try std.testing.expectEqualStrings("user", wire_messages[0].object.get("role").?.string);
    const parts = wire_messages[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), parts.len);
    try std.testing.expectEqualStrings("tool-1", parts[0].object.get("toolResult").?.object.get("toolUseId").?.string);
    try std.testing.expectEqualStrings("caption", parts[1].object.get("text").?.string);
    const jpeg = parts[2].object.get("image").?.object;
    try std.testing.expectEqualStrings("jpeg", jpeg.get("format").?.string);
    try std.testing.expectEqualStrings("/w==", jpeg.get("source").?.object.get("bytes").?.string);
    const webp = parts[3].object.get("image").?.object;
    try std.testing.expectEqualStrings("webp", webp.get("format").?.string);
    try std.testing.expectEqualStrings("AP8=", webp.get("source").?.object.get("bytes").?.string);
}

test "Converse keeps system boundaries between user runs and preserves raw tool JSON" {
    const allocator = std.testing.allocator;
    const messages = [_]Message{
        .{ .role = .user, .content = "" },
        .{ .role = .system, .content = "rules" },
        .{ .role = .tool, .content = "" },
        .{ .role = .assistant, .content = "", .tool_calls = &.{.{
            .id = @constCast("call"),
            .name = @constCast("tool"),
            .arguments = @constCast("  { \"key\": true }  "),
        }} },
        .{ .role = .assistant, .content = "" },
    };
    const body = try encodeConverseRequest(allocator, "us.amazon.nova-pro-v1:0", .{
        .messages = &messages,
        .tools = &.{.{ .name = "tool", .description = "desc", .parameters_json = "{ \"type\": \"object\" }" }},
    }, 1024);
    defer allocator.free(body);
    try std.testing.expectEqualStrings(
        "{\"system\":[{\"text\":\"rules\"},{\"cachePoint\":{\"type\":\"default\"}}],\"messages\":[" ++
            "{\"role\":\"user\",\"content\":[{\"text\":\" \"},{\"cachePoint\":{\"type\":\"default\"}}]}," ++
            "{\"role\":\"user\",\"content\":[{\"toolResult\":{\"toolUseId\":\"\",\"content\":[{\"text\":\"ok\"}]}}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"toolUse\":{\"toolUseId\":\"call\",\"name\":\"tool\",\"input\":{ \"key\": true }}}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"text\":\" \"}]}],\"inferenceConfig\":{\"maxTokens\":1024}," ++
            "\"toolConfig\":{\"tools\":[{\"toolSpec\":{\"name\":\"tool\",\"description\":\"desc\",\"inputSchema\":{\"json\":{ \"type\": \"object\" }}}}]}}",
        body,
    );
}

test "encodeConverseRequest emits up to 4 cachePoint checkpoints for Claude across system, tools, and sliding user/tool runs" {
    const allocator = std.testing.allocator;
    const calls_1 = [_]ToolCall{.{
        .id = @constCast("tu_1"),
        .name = @constCast("codemode"),
        .arguments = @constCast("{}"),
    }};
    const calls_2 = [_]ToolCall{.{
        .id = @constCast("tu_2"),
        .name = @constCast("codemode"),
        .arguments = @constCast("{}"),
    }};
    const messages = [_]Message{
        .{ .role = .system, .content = "System instructions." },
        .{ .role = .user, .content = "Turn 1" },
        .{ .role = .assistant, .content = "", .tool_calls = &calls_1 },
        .{ .role = .tool, .content = "result 1", .tool_call_id = "tu_1", .tool_name = "codemode" },
        .{ .role = .assistant, .content = "", .tool_calls = &calls_2 },
        .{ .role = .tool, .content = "result 2", .tool_call_id = "tu_2", .tool_name = "codemode" },
    };
    const tools = [_]provider_mod.ToolDefinition{.{
        .name = "codemode",
        .description = "Run JS",
        .parameters_json = "{\"type\":\"object\"}",
    }};

    const body = try encodeConverseRequest(allocator, "us.anthropic.claude-sonnet-4-6", .{
        .messages = &messages,
        .tools = &tools,
    }, 4096);
    defer allocator.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    const sys = root.get("system").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), sys.len);
    try std.testing.expectEqualStrings("default", sys[1].object.get("cachePoint").?.object.get("type").?.string);

    const wire_tools = root.get("toolConfig").?.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), wire_tools.len);
    try std.testing.expectEqualStrings("default", wire_tools[1].object.get("cachePoint").?.object.get("type").?.string);

    const msgs = root.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), msgs.len);
    const run0_content = msgs[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), run0_content.len);
    try std.testing.expect(run0_content[0].object.get("cachePoint") == null);

    const run2_content = msgs[2].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), run2_content.len);
    try std.testing.expectEqualStrings("default", run2_content[1].object.get("cachePoint").?.object.get("type").?.string);

    const run4_content = msgs[4].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), run4_content.len);
    try std.testing.expectEqualStrings("default", run4_content[1].object.get("cachePoint").?.object.get("type").?.string);

    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, body, "\"cachePoint\""));
}

test "encodeConverseRequest skips tools/toolResult cachePoints for Nova and emits zero cachePoints for unsupported models" {
    const allocator = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = @constCast("tu_1"),
        .name = @constCast("codemode"),
        .arguments = @constCast("{}"),
    }};
    const messages = [_]Message{
        .{ .role = .system, .content = "System." },
        .{ .role = .user, .content = "Hello" },
        .{ .role = .assistant, .content = "", .tool_calls = &calls },
        .{ .role = .tool, .content = "ok", .tool_call_id = "tu_1", .tool_name = "codemode" },
    };
    const tools = [_]provider_mod.ToolDefinition{.{
        .name = "codemode",
        .description = "Run JS",
        .parameters_json = "{\"type\":\"object\"}",
    }};

    const nova_body = try encodeConverseRequest(allocator, "us.amazon.nova-pro-v1:0", .{
        .messages = &messages,
        .tools = &tools,
    }, 1024);
    defer allocator.free(nova_body);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, nova_body, "\"cachePoint\""));

    const llama_body = try encodeConverseRequest(allocator, "meta.llama3-3-70b-instruct-v1:0", .{
        .messages = &messages,
        .tools = &tools,
    }, 1024);
    defer allocator.free(llama_body);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, llama_body, "\"cachePoint\""));

    const legacy_claude = try encodeConverseRequest(allocator, "anthropic.claude-3-haiku-20240307-v1:0", .{
        .messages = &messages,
        .tools = &tools,
    }, 1024);
    defer allocator.free(legacy_claude);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, legacy_claude, "\"cachePoint\""));
}

const FakeOpenAiGptMantle = struct {
    server: std.Io.net.Server,
    io: std.Io,
    expected_hits: usize,

    const json_content_type = [_]std.http.Header{.{ .name = "content-type", .value = "application/json" }};

    fn serve(self: *@This()) void {
        var count: usize = 0;
        while (count < self.expected_hits) : (count += 1) {
            var stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var read_buf: [4096]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var stream_reader = stream.reader(self.io, &read_buf);
            var stream_writer = stream.writer(self.io, &write_buf);
            var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
            var req = http_server.receiveHead() catch return;

            var target_buf: [256]u8 = undefined;
            const target = target_buf[0..@min(req.head.target.len, target_buf.len)];
            @memcpy(target, req.head.target[0..target.len]);

            var body_reader_buf: [1024]u8 = undefined;
            const body_reader = req.readerExpectNone(&body_reader_buf);
            var body_buf: [8192]u8 = undefined;
            var body_len: usize = 0;
            while (body_len < body_buf.len) {
                const n = body_reader.readSliceShort(body_buf[body_len..]) catch break;
                if (n == 0) break;
                body_len += n;
            }
            const body = body_buf[0..body_len];

            const asks_for_openai_gpt = std.mem.indexOf(u8, body, "\"model\":\"openai.gpt-6.2-astra\"") != null;
            const served_path = if (asks_for_openai_gpt) "/openai/v1/chat/completions" else "/v1/chat/completions";
            const sends_tools_with_effort = std.mem.indexOf(u8, body, "\"tools\":") != null and
                std.mem.indexOf(u8, body, "\"reasoning_effort\":") != null;

            if (!std.mem.eql(u8, target, served_path)) {
                req.respond("{\"error\":{\"code\":\"validation_error\",\"message\":\"model isn't supported on this route\"}}", .{
                    .status = .bad_request,
                    .extra_headers = &json_content_type,
                }) catch return;
            } else if (asks_for_openai_gpt and sends_tools_with_effort) {
                req.respond("{\"error\":{\"message\":\"Function tools with reasoning_effort are not supported for gpt-6.2-astra in /v1/chat/completions. To use function tools, use /v1/responses.\"}}", .{
                    .status = .bad_request,
                    .extra_headers = &json_content_type,
                }) catch return;
            } else {
                req.respond("{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"ok\"}}]}", .{
                    .status = .ok,
                    .extra_headers = &json_content_type,
                }) catch return;
            }
        }
    }
};

test "BedrockProvider reaches bare OpenAI GPT models on Mantle under /openai/v1 and keeps other models on /v1" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var mantle_server = FakeOpenAiGptMantle{
        .server = try address.listen(io, .{ .reuse_address = true }),
        .io = io,
        .expected_hits = 2,
    };
    defer mantle_server.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, FakeOpenAiGptMantle.serve, .{&mantle_server});

    const mantle_endpoint = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{mantle_server.server.socket.address.getPort()});
    defer allocator.free(mantle_endpoint);
    const messages = [_]Message{.{ .role = .user, .content = "hi" }};

    var astra = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "openai.gpt-6.2-astra",
        .api_mode = .mantle,
        .mantle_endpoint = mantle_endpoint,
        .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
    });
    defer astra.deinit();
    const astra_response = astra.complete(allocator, io, .{ .messages = &messages, .reasoning_effort = .high });

    var gpt_oss = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "openai.gpt-oss-120b",
        .api_mode = .mantle,
        .mantle_endpoint = mantle_endpoint,
        .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
    });
    defer gpt_oss.deinit();
    const gpt_oss_response = gpt_oss.complete(allocator, io, .{ .messages = &messages });

    server_thread.join();

    const astra_ok = try astra_response;
    defer astra_ok.deinit(allocator);
    try std.testing.expectEqualStrings("ok", astra_ok.text);

    const gpt_oss_ok = try gpt_oss_response;
    defer gpt_oss_ok.deinit(allocator);
    try std.testing.expectEqualStrings("ok", gpt_oss_ok.text);
}

test "BedrockProvider names the global inference profile when Mantle refuses an effort level alongside tools" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var mantle_server = FakeOpenAiGptMantle{
        .server = try address.listen(io, .{ .reuse_address = true }),
        .io = io,
        .expected_hits = 1,
    };
    defer mantle_server.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, FakeOpenAiGptMantle.serve, .{&mantle_server});

    const mantle_endpoint = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{mantle_server.server.socket.address.getPort()});
    defer allocator.free(mantle_endpoint);

    var astra = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "openai.gpt-6.2-astra",
        .api_mode = .mantle,
        .mantle_endpoint = mantle_endpoint,
        .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
    });
    defer astra.deinit();

    const messages = [_]Message{.{ .role = .user, .content = "hi" }};
    const tools = [_]provider_mod.ToolDefinition{.{
        .name = "codemode",
        .description = "Run JS",
        .parameters_json = "{\"type\":\"object\"}",
    }};
    var detail: provider_mod.ErrorDetail = .{};
    const refused = astra.complete(allocator, io, .{
        .messages = &messages,
        .tools = &tools,
        .reasoning_effort = .max,
        .error_detail = &detail,
    });
    server_thread.join();

    try std.testing.expectError(error.InvalidResponse, refused);
    try std.testing.expect(std.mem.indexOf(u8, detail.slice(), "Function tools with reasoning_effort are not supported") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.slice(), "bedrock/global.openai.gpt-6.2-astra") != null);
}

test "Converse sends the chosen effort as additionalModelRequestFields.reasoning.effort only for OpenAI GPT models" {
    const allocator = std.testing.allocator;
    const messages = [_]Message{.{ .role = .user, .content = "hi" }};

    const Case = struct {
        model: []const u8,
        effort: ?provider_mod.ReasoningEffort,
        expected: ?[]const u8,
    };
    const cases = [_]Case{
        .{ .model = "global.openai.gpt-6.2-astra", .effort = .high, .expected = "high" },
        .{ .model = "us.openai.gpt-6.2-astra", .effort = .max, .expected = "xhigh" },
        .{ .model = "global.openai.gpt-6.2-astra", .effort = .minimal, .expected = "low" },
        .{ .model = "global.openai.gpt-6.2-astra", .effort = .none, .expected = null },
        .{ .model = "global.openai.gpt-6.2-astra", .effort = null, .expected = null },
        .{ .model = "openai.gpt-oss-120b-1:0", .effort = .high, .expected = null },
        .{ .model = "us.anthropic.claude-sonnet-4-6", .effort = .high, .expected = null },
    };
    for (cases) |case| {
        const body = try encodeConverseRequest(allocator, case.model, .{ .messages = &messages, .reasoning_effort = case.effort }, 1024);
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        const extra_fields = parsed.value.object.get("additionalModelRequestFields");
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, extra_fields.?.object.get("reasoning").?.object.get("effort").?.string);
        } else if (extra_fields) |fields| {
            try std.testing.expect(fields.object.get("reasoning") == null);
        }
    }
}

test "BedrockProvider offers effort levels for OpenAI GPT models only on the inference profiles that accept them" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var provider = BedrockProvider.init(allocator, .{
        .region = "us-east-1",
        .model = "",
        .auth = .{ .bearer_token = "tok", .allow_cli_credentials = false },
    });
    defer provider.deinit();

    const converse_levels = [_]provider_mod.ReasoningEffort{ .low, .medium, .high, .max };
    try std.testing.expectEqualSlices(provider_mod.ReasoningEffort, &converse_levels, provider.supportedEfforts(io, "global.openai.gpt-6.2-astra"));
    try std.testing.expectEqualSlices(provider_mod.ReasoningEffort, &converse_levels, provider.supportedEfforts(io, "us.openai.gpt-6.2-astra"));
    try std.testing.expectEqual(@as(usize, 0), provider.supportedEfforts(io, "us.anthropic.claude-sonnet-4-6").len);
    try std.testing.expectEqual(@as(usize, 0), provider.supportedEfforts(io, "openai.gpt-oss-120b-1:0").len);

    provider.rememberMantleModel(io, "openai.gpt-6.2-astra");
    provider.rememberMantleModel(io, "qwen.qwen3-coder");
    try std.testing.expectEqual(@as(usize, 0), provider.supportedEfforts(io, "openai.gpt-6.2-astra").len);
    try std.testing.expectEqualSlices(
        provider_mod.ReasoningEffort,
        std.enums.values(provider_mod.ReasoningEffort),
        provider.supportedEfforts(io, "qwen.qwen3-coder"),
    );
}
