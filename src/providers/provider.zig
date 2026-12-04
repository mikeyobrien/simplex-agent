const std = @import("std");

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
    tool_calls: []const ToolCall = &.{},
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
};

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
    xhigh,

    pub fn parse(text: []const u8) ?ReasoningEffort {
        if (std.ascii.eqlIgnoreCase(text, "none") or std.ascii.eqlIgnoreCase(text, "off")) return .none;
        if (std.ascii.eqlIgnoreCase(text, "minimal") or std.ascii.eqlIgnoreCase(text, "min")) return .minimal;
        if (std.ascii.eqlIgnoreCase(text, "low")) return .low;
        if (std.ascii.eqlIgnoreCase(text, "medium") or std.ascii.eqlIgnoreCase(text, "med")) return .medium;
        if (std.ascii.eqlIgnoreCase(text, "high")) return .high;
        if (std.ascii.eqlIgnoreCase(text, "xhigh") or std.ascii.eqlIgnoreCase(text, "max")) return .xhigh;
        return null;
    }

    pub fn wireName(self: ReasoningEffort) []const u8 {
        return @tagName(self);
    }
};

pub const ChatRequest = struct {
    messages: []const Message,
    tools: []const ToolDefinition = &.{},
    reasoning_effort: ?ReasoningEffort = null,
    include_reasoning_summary: bool = false,
    stream_sink: ?StreamSink = null,
    reasoning_sink: ?StreamSink = null,
};

pub const Usage = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,
    cached_tokens: ?u64 = null,
};

pub const ChatResponse = struct {
    model: []u8,
    text: []u8,
    reasoning: ?[]u8 = null,
    tool_calls: []ToolCall = &.{},
    usage: Usage = .{},
    duration_ms: ?u64 = null,

    pub fn deinit(self: ChatResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.model);
        allocator.free(self.text);
        if (self.reasoning) |reasoning| {
            allocator.free(reasoning);
        }
        freeToolCalls(allocator, self.tool_calls);
    }
};

pub const ChatProvider = struct {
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
        complete: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            io: std.Io,
            request: ChatRequest,
        ) Error!ChatResponse,
    };

    pub fn complete(
        self: ChatProvider,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: ChatRequest,
    ) Error!ChatResponse {
        return self.vtable.complete(self.ptr, allocator, io, request);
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
        tool_call_id: ?[]u8 = null,
    };

    allocator: std.mem.Allocator,
    model: []const u8,
    steps: []const Step,
    next_index: usize = 0,
    recorded_requests: std.ArrayList([]RecordedMessage) = .empty,

    pub fn init(allocator: std.mem.Allocator, model: []const u8, steps: []const Step) ScriptedChatProvider {
        return .{
            .allocator = allocator,
            .model = model,
            .steps = steps,
        };
    }

    pub fn deinit(self: *ScriptedChatProvider) void {
        for (self.recorded_requests.items) |messages| {
            for (messages) |message| {
                self.allocator.free(message.content);
                if (message.tool_call_id) |id| self.allocator.free(id);
            }
            self.allocator.free(messages);
        }
        self.recorded_requests.deinit(self.allocator);
    }

    pub fn chatProvider(self: *ScriptedChatProvider) ChatProvider {
        return .{
            .ptr = self,
            .vtable = &.{
                .complete = completeErased,
            },
        };
    }

    pub fn recordedCount(self: *const ScriptedChatProvider) usize {
        return self.recorded_requests.items.len;
    }

    pub fn recordedMessages(self: *const ScriptedChatProvider, call_index: usize) []const RecordedMessage {
        return self.recorded_requests.items[call_index];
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
            for (copies[0..copied]) |message| {
                self.allocator.free(message.content);
                if (message.tool_call_id) |id| self.allocator.free(id);
            }
            self.allocator.free(copies);
        }

        for (request.messages, 0..) |message, index| {
            const content = try self.allocator.dupe(u8, message.content);
            errdefer self.allocator.free(content);
            const tool_call_id = if (message.tool_call_id) |id| try self.allocator.dupe(u8, id) else null;
            copies[index] = .{
                .role = message.role,
                .content = content,
                .tool_call_id = tool_call_id,
            };
            copied += 1;
        }

        try self.recorded_requests.append(self.allocator, copies);
    }
};

pub fn mapHttpStatus(status: std.http.Status) ChatProvider.Error!void {
    const code: u16 = @backingInt(status);
    if (code >= 200 and code < 300) return;
    if (status == .unauthorized or status == .forbidden) return error.Unauthorized;
    if (status == .too_many_requests) return error.RateLimited;
    if (code >= 500 and code < 600) return error.Unavailable;
    return error.InvalidResponse;
}

pub fn mapRequestError(err: std.http.Client.RequestError) ChatProvider.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Cancelled,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        => error.InvalidResponse,
        else => error.Unavailable,
    };
}

pub fn mapReceiveHeadError(err: std.http.Client.Request.ReceiveHeadError) ChatProvider.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Cancelled,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        => error.InvalidResponse,
        else => error.Unavailable,
    };
}

pub fn mapFetchError(err: std.http.Client.FetchError) ChatProvider.Error {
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

pub fn sendRequestBody(req: *std.http.Client.Request, body: []const u8) ChatProvider.Error!void {
    req.transfer_encoding = .{ .content_length = body.len };
    var body_writer = req.sendBodyUnflushed(&.{}) catch return error.Unavailable;
    body_writer.writer.writeAll(body) catch return error.Unavailable;
    body_writer.end() catch return error.Unavailable;
    if (req.connection) |conn| {
        conn.flush() catch return error.Unavailable;
    }
}

pub fn allocDecompressBuffer(
    allocator: std.mem.Allocator,
    content_encoding: std.http.ContentEncoding,
) ChatProvider.Error![]u8 {
    return switch (content_encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.InvalidResponse,
    };
}

pub fn elapsedMsSince(io: std.Io, started_at: std.Io.Timestamp) u64 {
    const signed = started_at.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    return if (signed > 0) @intCast(signed) else 0;
}

pub fn drainSseLines(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    sse: anytype,
    stream_sink: anytype,
    reasoning_sink: ?StreamSink,
) ChatProvider.Error!void {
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
            const status = try sse.feedLine(line, stream_sink, reasoning_sink);
            if (status == .done) break;
        }
        if (!hit_delimiter) break;
    }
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
