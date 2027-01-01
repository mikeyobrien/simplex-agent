const std = @import("std");
const image = @import("../image.zig");

pub const Role = enum {
    system,
    user,
    assistant,
    tool,

    pub fn wireName(self: Role) []const u8 {
        return switch (self) {
            .system => "system",
            .user => "user",
            .assistant => "assistant",
            .tool => "tool",
        };
    }
};

pub const ToolCall = struct {
    id: []u8,
    name: []u8,
    arguments: []u8,

    pub fn deinit(self: ToolCall, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.arguments);
    }

    pub fn clone(self: ToolCall, allocator: std.mem.Allocator) error{OutOfMemory}!ToolCall {
        const id = try allocator.dupe(u8, self.id);
        errdefer allocator.free(id);
        const name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name);
        const arguments = try allocator.dupe(u8, self.arguments);
        return .{
            .id = id,
            .name = name,
            .arguments = arguments,
        };
    }
};

pub fn freeToolCalls(allocator: std.mem.Allocator, calls: []const ToolCall) void {
    for (calls) |call| call.deinit(allocator);
    if (calls.len > 0) allocator.free(calls);
}

pub fn cloneToolCalls(allocator: std.mem.Allocator, calls: []const ToolCall) error{OutOfMemory}![]ToolCall {
    if (calls.len == 0) return &.{};
    const copies = try allocator.alloc(ToolCall, calls.len);
    var built: usize = 0;
    errdefer {
        for (copies[0..built]) |call| call.deinit(allocator);
        allocator.free(copies);
    }
    for (calls, 0..) |call, index| {
        copies[index] = try call.clone(allocator);
        built += 1;
    }
    return copies;
}

pub const ToolDefinition = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
};

pub const Message = struct {
    role: Role,
    content: []const u8,
    images: []const image.Attachment = &.{},
    reasoning: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
};

pub fn allocImageDataUrl(allocator: std.mem.Allocator, attachment: image.Attachment) error{OutOfMemory}![]u8 {
    const encoder = std.base64.standard.Encoder;
    const mime = attachment.format.mimeType();
    const prefix_len = "data:".len + mime.len + ";base64,".len;
    const url = try allocator.alloc(u8, prefix_len + encoder.calcSize(attachment.bytes.len));
    _ = std.fmt.bufPrint(url[0..prefix_len], "data:{s};base64,", .{mime}) catch unreachable;
    _ = encoder.encode(url[prefix_len..], attachment.bytes);
    return url;
}

pub const StreamSink = struct {
    ctx: *anyopaque,
    onDelta: *const fn (ctx: *anyopaque, chunk: []const u8) bool,

    pub fn emit(self: StreamSink, chunk: []const u8) bool {
        return self.onDelta(self.ctx, chunk);
    }
};

pub const ReasoningEffort = enum {
    none,
    minimal,
    low,
    medium,
    high,
    max,

    pub fn parse(text: []const u8) ?ReasoningEffort {
        if (std.ascii.eqlIgnoreCase(text, "none") or std.ascii.eqlIgnoreCase(text, "off")) return .none;
        if (std.ascii.eqlIgnoreCase(text, "minimal") or std.ascii.eqlIgnoreCase(text, "min")) return .minimal;
        if (std.ascii.eqlIgnoreCase(text, "low")) return .low;
        if (std.ascii.eqlIgnoreCase(text, "medium") or std.ascii.eqlIgnoreCase(text, "med")) return .medium;
        if (std.ascii.eqlIgnoreCase(text, "high")) return .high;
        if (std.ascii.eqlIgnoreCase(text, "max") or std.ascii.eqlIgnoreCase(text, "xhigh")) return .max;
        return null;
    }

    pub fn name(self: ReasoningEffort) []const u8 {
        return @tagName(self);
    }

    pub fn wireName(self: ReasoningEffort) []const u8 {
        return switch (self) {
            .max => "xhigh",
            else => @tagName(self),
        };
    }
};

test "ReasoningEffort uses max as canonical name while preserving xhigh wireName and alias" {
    try std.testing.expectEqual(ReasoningEffort.max, ReasoningEffort.parse("max").?);
    try std.testing.expectEqual(ReasoningEffort.max, ReasoningEffort.parse("xhigh").?);
    try std.testing.expectEqualStrings("max", ReasoningEffort.max.name());
    try std.testing.expectEqualStrings("xhigh", ReasoningEffort.max.wireName());
}

pub const ErrorDetail = struct {
    buf: [384]u8 = undefined,
    len: usize = 0,
    retry_after_ms: ?u64 = null,

    pub fn clear(self: *ErrorDetail) void {
        self.len = 0;
        self.retry_after_ms = null;
    }

    pub fn set(self: *ErrorDetail, msg: []const u8) void {
        const trimmed = std.mem.trim(u8, msg, " \t\r\n");
        const take = @min(trimmed.len, self.buf.len);
        @memcpy(self.buf[0..take], trimmed[0..take]);
        self.len = take;
    }

    pub fn setFmt(self: *ErrorDetail, comptime fmt: []const u8, args: anytype) void {
        const printed = std.fmt.bufPrint(&self.buf, fmt, args) catch |err| switch (err) {
            error.NoSpaceLeft => self.buf[0..],
        };
        self.len = printed.len;
    }

    pub fn slice(self: *const ErrorDetail) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const StreamActivity = struct {
    ctx: *anyopaque,
    onBytes: *const fn (ctx: *anyopaque) void,
};

pub const ChatRequest = struct {
    messages: []const Message,
    tools: []const ToolDefinition = &.{},
    reasoning_effort: ?ReasoningEffort = null,
    prompt_cache_key: ?[]const u8 = null,
    include_reasoning_summary: bool = false,
    stream_sink: ?StreamSink = null,
    reasoning_sink: ?StreamSink = null,
    stream_activity: ?StreamActivity = null,
    error_detail: ?*ErrorDetail = null,
};

pub const Usage = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,
    cached_tokens: ?u64 = null,
};

pub const StopReason = enum {
    end_turn,
    tool_use,
    max_tokens,
    content_filtered,
    guardrail_intervened,
    other,

    pub fn isProviderBlock(self: StopReason) bool {
        return self == .content_filtered or self == .guardrail_intervened;
    }

    pub fn fromBedrock(raw: ?[]const u8) ?StopReason {
        const reason = raw orelse return null;
        if (std.mem.eql(u8, reason, "end_turn")) return .end_turn;
        if (std.mem.eql(u8, reason, "tool_use")) return .tool_use;
        if (std.mem.eql(u8, reason, "max_tokens")) return .max_tokens;
        if (std.mem.eql(u8, reason, "content_filtered")) return .content_filtered;
        if (std.mem.eql(u8, reason, "guardrail_intervened")) return .guardrail_intervened;
        return .other;
    }

    pub fn fromOpenAiFinishReason(raw: ?[]const u8) ?StopReason {
        const reason = raw orelse return null;
        if (std.mem.eql(u8, reason, "stop")) return .end_turn;
        if (std.mem.eql(u8, reason, "tool_calls")) return .tool_use;
        if (std.mem.eql(u8, reason, "length")) return .max_tokens;
        if (std.mem.eql(u8, reason, "content_filter")) return .content_filtered;
        return .other;
    }

    pub fn fromResponsesIncompleteReason(raw: ?[]const u8) ?StopReason {
        const reason = raw orelse return null;
        if (std.mem.eql(u8, reason, "max_output_tokens")) return .max_tokens;
        if (std.mem.eql(u8, reason, "content_filter")) return .content_filtered;
        return .other;
    }
};

test "stop reason wire values do not fold provider blocks into other" {
    try std.testing.expectEqual(StopReason.end_turn, StopReason.fromBedrock("end_turn").?);
    try std.testing.expectEqual(StopReason.tool_use, StopReason.fromBedrock("tool_use").?);
    try std.testing.expectEqual(StopReason.max_tokens, StopReason.fromBedrock("max_tokens").?);
    try std.testing.expectEqual(StopReason.content_filtered, StopReason.fromBedrock("content_filtered").?);
    try std.testing.expectEqual(StopReason.guardrail_intervened, StopReason.fromBedrock("guardrail_intervened").?);
    try std.testing.expectEqual(StopReason.other, StopReason.fromBedrock("stop_sequence").?);
    try std.testing.expect(StopReason.fromBedrock(null) == null);

    try std.testing.expectEqual(StopReason.end_turn, StopReason.fromOpenAiFinishReason("stop").?);
    try std.testing.expectEqual(StopReason.tool_use, StopReason.fromOpenAiFinishReason("tool_calls").?);
    try std.testing.expectEqual(StopReason.max_tokens, StopReason.fromOpenAiFinishReason("length").?);
    try std.testing.expectEqual(StopReason.content_filtered, StopReason.fromOpenAiFinishReason("content_filter").?);
    try std.testing.expectEqual(StopReason.other, StopReason.fromOpenAiFinishReason("function_call").?);
    try std.testing.expect(StopReason.fromOpenAiFinishReason(null) == null);

    try std.testing.expectEqual(StopReason.max_tokens, StopReason.fromResponsesIncompleteReason("max_output_tokens").?);
    try std.testing.expectEqual(StopReason.content_filtered, StopReason.fromResponsesIncompleteReason("content_filter").?);
    try std.testing.expectEqual(StopReason.other, StopReason.fromResponsesIncompleteReason("refusal").?);
    try std.testing.expect(StopReason.fromResponsesIncompleteReason(null) == null);

    try std.testing.expect(StopReason.content_filtered.isProviderBlock());
    try std.testing.expect(StopReason.guardrail_intervened.isProviderBlock());
    try std.testing.expect(!StopReason.max_tokens.isProviderBlock());
    try std.testing.expect(!StopReason.other.isProviderBlock());
}

pub const ChatResponse = struct {
    model: []u8,
    text: []u8,
    reasoning: ?[]u8 = null,
    tool_calls: []ToolCall = &.{},
    usage: Usage = .{},
    duration_ms: ?u64 = null,
    stop_reason: ?StopReason = null,

    pub fn hasTruncatedToolCalls(self: ChatResponse) bool {
        return self.stop_reason == .max_tokens and self.tool_calls.len > 0;
    }

    pub fn deinit(self: ChatResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.model);
        allocator.free(self.text);
        if (self.reasoning) |reasoning| {
            allocator.free(reasoning);
        }
        freeToolCalls(allocator, self.tool_calls);
    }
};

pub fn formatTruncatedToolCallError(allocator: std.mem.Allocator, usage: Usage) error{OutOfMemory}![]u8 {
    const message = if (usage.completion_tokens) |tokens|
        try std.fmt.allocPrint(allocator, "Your response was truncated at the output token limit ({d} tokens). Split the work into smaller tool calls.", .{tokens})
    else
        try allocator.dupe(u8, "Your response was truncated at the output token limit. Split the work into smaller tool calls.");
    defer allocator.free(message);
    return std.json.Stringify.valueAlloc(allocator, .{ .@"error" = message }, .{});
}

pub const ModelInfo = struct {
    id: []u8,
    context_window_tokens: ?usize = null,

    pub fn deinit(self: ModelInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
    }
};

pub fn freeModelInfos(allocator: std.mem.Allocator, infos: []const ModelInfo) void {
    for (infos) |info| info.deinit(allocator);
    if (infos.len > 0) allocator.free(infos);
}

pub const ChatProvider = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const Error = error{
        Unavailable,
        Unauthorized,
        RateLimited,
        InvalidResponse,
        StreamInterrupted,
        Cancelled,
        OutOfMemory,
    };

    pub const VTable = struct {
        complete: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            io: std.Io,
            request: ChatRequest,
        ) Error!ChatResponse,
        cachedContextWindowTokens: ?*const fn (
            ptr: *anyopaque,
            io: std.Io,
        ) ?usize = null,
        contextWindowTokens: ?*const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            io: std.Io,
        ) ?usize = null,
        endpointUrl: ?*const fn (
            ptr: *anyopaque,
        ) ?[]const u8 = null,
    };

    pub fn complete(
        self: ChatProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: ChatRequest,
    ) Error!ChatResponse {
        return self.vtable.complete(self.ptr, allocator, io, request);
    }

    pub fn cachedContextWindowTokens(
        self: ChatProvider,
        io: std.Io,
    ) ?usize {
        const f = self.vtable.cachedContextWindowTokens orelse return null;
        return f(self.ptr, io);
    }

    pub fn contextWindowTokens(
        self: ChatProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) ?usize {
        const f = self.vtable.contextWindowTokens orelse return null;
        return f(self.ptr, allocator, io);
    }

    pub fn endpointUrl(self: ChatProvider) ?[]const u8 {
        const f = self.vtable.endpointUrl orelse return null;
        return f(self.ptr);
    }
};

pub const EmbeddingProvider = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const Error = error{
        Unavailable,
        Unauthorized,
        RateLimited,
        InvalidResponse,
        Cancelled,
        OutOfMemory,
    };

    pub const VTable = struct {
        modelName: *const fn (ptr: *anyopaque) []const u8,
        embed: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            io: std.Io,
            inputs: []const []const u8,
        ) Error![][]f32,
    };

    pub fn modelName(self: EmbeddingProvider) []const u8 {
        return self.vtable.modelName(self.ptr);
    }

    pub fn embed(
        self: EmbeddingProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        inputs: []const []const u8,
    ) Error![][]f32 {
        return self.vtable.embed(self.ptr, allocator, io, inputs);
    }

    pub fn freeEmbeddings(allocator: std.mem.Allocator, vectors: [][]f32) void {
        for (vectors) |vector| {
            allocator.free(vector);
        }
        allocator.free(vectors);
    }
};

pub const ScriptedChatProvider = struct {
    pub const ScriptedToolCall = struct {
        id: []const u8,
        name: []const u8,
        arguments: []const u8,
    };

    pub const ToolCallReply = struct {
        text: []const u8 = "",
        tool_calls: []const ScriptedToolCall,
        stop_reason: ?StopReason = null,
        usage: Usage = .{},
    };

    pub const Step = union(enum) {
        reply: []const u8,
        stream: []const []const u8,
        tool_calls: ToolCallReply,
        detailed: DetailedReply,
        err: ChatProvider.Error,
    };

    pub const DetailedReply = struct {
        text: []const u8,
        reasoning: ?[]const u8 = null,
        usage: Usage = .{},
        duration_ms: ?u64 = null,
    };

    pub const RecordedMessage = struct {
        role: Role,
        content: []u8,
        images: []const image.Attachment = &.{},
        tool_call_id: ?[]u8 = null,

        fn deinit(self: RecordedMessage, allocator: std.mem.Allocator) void {
            allocator.free(self.content);
            for (self.images) |attachment| allocator.free(attachment.bytes);
            if (self.images.len > 0) allocator.free(self.images);
            if (self.tool_call_id) |id| allocator.free(id);
        }
    };

    pub const RecordedMeta = struct {
        tools: []const ToolDefinition = &.{},
        reasoning_effort: ?ReasoningEffort = null,
        prompt_cache_key: ?[]u8 = null,

        fn deinit(self: RecordedMeta, allocator: std.mem.Allocator) void {
            if (self.prompt_cache_key) |key| allocator.free(key);
        }
    };

    allocator: std.mem.Allocator,
    model: []const u8,
    steps: []const Step,
    next_index: usize = 0,
    context_window_tokens: ?usize = null,
    endpoint_url: ?[]const u8 = null,
    recorded_requests: std.ArrayList([]RecordedMessage) = .empty,
    recorded_meta: std.ArrayList(RecordedMeta) = .empty,

    pub fn init(allocator: std.mem.Allocator, model: []const u8, steps: []const Step) ScriptedChatProvider {
        return .{
            .allocator = allocator,
            .model = model,
            .steps = steps,
        };
    }

    pub fn deinit(self: *ScriptedChatProvider) void {
        for (self.recorded_requests.items) |messages| {
            for (messages) |message| message.deinit(self.allocator);
            self.allocator.free(messages);
        }
        self.recorded_requests.deinit(self.allocator);
        for (self.recorded_meta.items) |meta| meta.deinit(self.allocator);
        self.recorded_meta.deinit(self.allocator);
    }

    pub fn chatProvider(self: *ScriptedChatProvider) ChatProvider {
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

    fn cachedContextWindowTokensErased(
        ptr: *anyopaque,
        _: std.Io,
    ) ?usize {
        const self: *const ScriptedChatProvider = @ptrCast(@alignCast(ptr));
        return self.context_window_tokens;
    }

    fn contextWindowTokensErased(
        ptr: *anyopaque,
        _: std.mem.Allocator,
        _: std.Io,
    ) ?usize {
        const self: *const ScriptedChatProvider = @ptrCast(@alignCast(ptr));
        return self.context_window_tokens;
    }

    fn endpointUrlErased(ptr: *anyopaque) ?[]const u8 {
        const self: *const ScriptedChatProvider = @ptrCast(@alignCast(ptr));
        return self.endpoint_url;
    }

    pub fn recordedCount(self: *const ScriptedChatProvider) usize {
        return self.recorded_requests.items.len;
    }

    pub fn recordedMessages(self: *const ScriptedChatProvider, call_index: usize) []const RecordedMessage {
        return self.recorded_requests.items[call_index];
    }

    pub fn recordedMeta(self: *const ScriptedChatProvider, call_index: usize) RecordedMeta {
        return self.recorded_meta.items[call_index];
    }

    fn completeErased(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        _ = io;
        const self: *ScriptedChatProvider = @ptrCast(@alignCast(ptr));
        try self.recordRequest(request);

        if (self.next_index >= self.steps.len) return error.Unavailable;
        const step = self.steps[self.next_index];
        self.next_index += 1;

        return switch (step) {
            .reply => |text| blk: {
                if (request.stream_sink) |sink| {
                    if (text.len > 0 and !sink.emit(text)) return error.Cancelled;
                }
                break :blk .{
                    .model = try allocator.dupe(u8, self.model),
                    .text = try allocator.dupe(u8, text),
                };
            },
            .stream => |chunks| blk: {
                var assembled: std.ArrayList(u8) = .empty;
                errdefer assembled.deinit(allocator);
                for (chunks) |chunk| {
                    try assembled.appendSlice(allocator, chunk);
                    if (request.stream_sink) |sink| {
                        if (chunk.len > 0 and !sink.emit(chunk)) return error.Cancelled;
                    }
                }
                const owned_model = try allocator.dupe(u8, self.model);
                errdefer allocator.free(owned_model);
                break :blk .{
                    .model = owned_model,
                    .text = try assembled.toOwnedSlice(allocator),
                };
            },
            .tool_calls => |tc_reply| blk: {
                if (request.stream_sink) |sink| {
                    if (tc_reply.text.len > 0 and !sink.emit(tc_reply.text)) return error.Cancelled;
                }
                const owned_model = try allocator.dupe(u8, self.model);
                errdefer allocator.free(owned_model);
                const owned_text = try allocator.dupe(u8, tc_reply.text);
                errdefer allocator.free(owned_text);
                const owned_calls = try allocator.alloc(ToolCall, tc_reply.tool_calls.len);
                var built: usize = 0;
                errdefer {
                    for (owned_calls[0..built]) |call| call.deinit(allocator);
                    allocator.free(owned_calls);
                }
                for (tc_reply.tool_calls, 0..) |tc, idx| {
                    const id = try allocator.dupe(u8, tc.id);
                    errdefer allocator.free(id);
                    const name = try allocator.dupe(u8, tc.name);
                    errdefer allocator.free(name);
                    const arguments = try allocator.dupe(u8, tc.arguments);
                    owned_calls[idx] = .{
                        .id = id,
                        .name = name,
                        .arguments = arguments,
                    };
                    built += 1;
                }
                break :blk .{
                    .model = owned_model,
                    .text = owned_text,
                    .tool_calls = owned_calls,
                    .stop_reason = tc_reply.stop_reason,
                    .usage = tc_reply.usage,
                };
            },
            .detailed => |detail| blk: {
                const owned_model = try allocator.dupe(u8, self.model);
                errdefer allocator.free(owned_model);
                const owned_text = try allocator.dupe(u8, detail.text);
                errdefer allocator.free(owned_text);
                const owned_reasoning = if (detail.reasoning) |r|
                    try allocator.dupe(u8, r)
                else
                    null;
                break :blk .{
                    .model = owned_model,
                    .text = owned_text,
                    .reasoning = owned_reasoning,
                    .usage = detail.usage,
                    .duration_ms = detail.duration_ms,
                };
            },
            .err => |err| err,
        };
    }

    fn recordRequest(self: *ScriptedChatProvider, request: ChatRequest) error{OutOfMemory}!void {
        const copies = try self.allocator.alloc(RecordedMessage, request.messages.len);
        var copied: usize = 0;
        errdefer {
            for (copies[0..copied]) |message| message.deinit(self.allocator);
            self.allocator.free(copies);
        }

        for (request.messages, 0..) |message, index| {
            const content = try self.allocator.dupe(u8, message.content);
            errdefer self.allocator.free(content);
            const tool_call_id = if (message.tool_call_id) |id| try self.allocator.dupe(u8, id) else null;
            errdefer if (tool_call_id) |id| self.allocator.free(id);
            copies[index] = .{
                .role = message.role,
                .content = content,
                .images = try cloneRecordedImages(self.allocator, message.images),
                .tool_call_id = tool_call_id,
            };
            copied += 1;
        }

        const key_copy = if (request.prompt_cache_key) |key| try self.allocator.dupe(u8, key) else null;
        errdefer if (key_copy) |key| self.allocator.free(key);
        try self.recorded_meta.ensureUnusedCapacity(self.allocator, 1);
        try self.recorded_requests.append(self.allocator, copies);
        self.recorded_meta.appendAssumeCapacity(.{
            .tools = request.tools,
            .reasoning_effort = request.reasoning_effort,
            .prompt_cache_key = key_copy,
        });
    }

    fn cloneRecordedImages(allocator: std.mem.Allocator, images: []const image.Attachment) error{OutOfMemory}![]const image.Attachment {
        if (images.len == 0) return &.{};
        const copies = try allocator.alloc(image.Attachment, images.len);
        var copied: usize = 0;
        errdefer {
            for (copies[0..copied]) |attachment| allocator.free(attachment.bytes);
            allocator.free(copies);
        }
        for (images, 0..) |attachment, index| {
            copies[index] = .{
                .format = attachment.format,
                .bytes = try allocator.dupe(u8, attachment.bytes),
            };
            copied += 1;
        }
        return copies;
    }
};

pub fn isContextOverflowError(detail: []const u8) bool {
    if (detail.len == 0) return false;
    const patterns = [_][]const u8{
        "maximum context length",
        "context_length_exceeded",
        "context length",
        "context window",
        "prompt is too long",
        "input is too long",
        "too many tokens",
        "max_model_len",
        "exceeds the maximum",
        "reduce the length of the messages",
        "token limit",
        "input length and `max_tokens` exceed",
    };
    for (patterns) |pat| {
        if (containsAsciiIgnoreCase(detail, pat)) return true;
    }
    return false;
}

pub fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn elapsedMsSince(io: std.Io, started_at: std.Io.Timestamp) u64 {
    const signed = started_at.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    return if (signed > 0) @intCast(signed) else 0;
}

test "scripted provider replays replies and errors in order and records sent messages" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const steps = [_]ScriptedChatProvider.Step{
        .{ .reply = "```bash\necho hi\n```" },
        .{ .err = error.RateLimited },
    };
    var fake = ScriptedChatProvider.init(allocator, "test-model", &steps);
    defer fake.deinit();

    const provider = fake.chatProvider();
    const first_messages = [_]Message{
        .{ .role = .system, .content = "be concise" },
        .{ .role = .user, .content = "show echo example" },
    };

    const first_response = try provider.complete(allocator, io, .{ .messages = &first_messages });
    defer first_response.deinit(allocator);

    try std.testing.expectEqualStrings("test-model", first_response.model);
    try std.testing.expectEqualStrings("```bash\necho hi\n```", first_response.text);

    const second_messages = [_]Message{
        .{ .role = .user, .content = "retry" },
    };
    try std.testing.expectError(
        error.RateLimited,
        provider.complete(allocator, io, .{ .messages = &second_messages }),
    );
    try std.testing.expectError(
        error.Unavailable,
        provider.complete(allocator, io, .{ .messages = &second_messages }),
    );

    try std.testing.expectEqual(@as(usize, 3), fake.recordedCount());
    try std.testing.expectEqual(@as(usize, 2), fake.recordedMessages(0).len);
    try std.testing.expectEqual(Role.system, fake.recordedMessages(0)[0].role);
    try std.testing.expectEqualStrings("show echo example", fake.recordedMessages(0)[1].content);
    try std.testing.expectEqualStrings("retry", fake.recordedMessages(1)[0].content);
}

test "scripted provider retains recorded attachments after the request buffers change" {
    const allocator = std.testing.allocator;
    const steps = [_]ScriptedChatProvider.Step{.{ .reply = "ok" }};
    var fake = ScriptedChatProvider.init(allocator, "vision", &steps);
    defer fake.deinit();

    var bytes = [_]u8{ 0, 255 };
    var images = [_]image.Attachment{.{ .format = .png, .bytes = &bytes }};
    const messages = [_]Message{.{ .role = .user, .content = "describe", .images = &images }};
    const response = try fake.chatProvider().complete(allocator, std.testing.io, .{ .messages = &messages });
    defer response.deinit(allocator);
    bytes[0] = 3;
    images[0].format = .jpeg;

    const recorded = fake.recordedMessages(0)[0].images;
    try std.testing.expectEqual(@as(usize, 1), recorded.len);
    try std.testing.expectEqual(image.Format.png, recorded[0].format);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255 }, recorded[0].bytes);
}
