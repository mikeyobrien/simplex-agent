const std = @import("std");
const app_mod = @import("../tui/app.zig");
const block_stream = @import("../codeshape/block_stream.zig");
const codemode_mod = @import("codemode.zig");
const codeshape_mod = @import("../codeshape/codeshape.zig");
const event_log = @import("../journal/event_log.zig");
const provider_mod = @import("../providers/provider.zig");
const screen_mod = @import("../tui/screen.zig");
const tools_mod = @import("tools.zig");
const wake_pipe_mod = @import("../tui/wake_pipe.zig");

const App = app_mod.App;
const ChatProvider = provider_mod.ChatProvider;
const ChatResponse = provider_mod.ChatResponse;
const Message = provider_mod.Message;
const Role = provider_mod.Role;
const ToolCall = provider_mod.ToolCall;
const ToolDefinition = provider_mod.ToolDefinition;
const WakePipe = wake_pipe_mod.WakePipe;

const max_parking_nudges: usize = 8;
pub const max_codemode_executions: usize = 16;
const parking_limit_message = "Stopped because the parking lot still has unfinished items.";
pub const codemode_limit_message = "Stopped after 16 consecutive codemode executions in one turn.";
pub const log_write_message = "[error: could not write the workspace event log; restart to check unresolved Bash calls]";
const TurnError = ChatProvider.Error || event_log.WriteError || tools_mod.BashError;

fn isCodemodeTools(tools: []const ToolDefinition) bool {
    return tools.len == 1 and std.mem.eql(u8, tools[0].name, "codemode");
}

fn validateAndRecordCallIds(
    allocator: std.mem.Allocator,
    used_ids: *std.StringHashMapUnmanaged(void),
    calls: []const ToolCall,
) error{ OutOfMemory, InvalidResponse }!void {
    var batch: std.StringHashMapUnmanaged(void) = .empty;
    defer batch.deinit(allocator);

    for (calls) |call| {
        if (std.mem.trim(u8, call.id, " \t\r\n").len == 0) return error.InvalidResponse;
        if (used_ids.contains(call.id)) return error.InvalidResponse;
        const entry = try batch.getOrPut(allocator, call.id);
        if (entry.found_existing) return error.InvalidResponse;
    }

    for (calls) |call| {
        const key = try allocator.dupe(u8, call.id);
        errdefer allocator.free(key);
        try used_ids.put(allocator, key, {});
    }
}

fn freeUsedCallIds(allocator: std.mem.Allocator, used_ids: *std.StringHashMapUnmanaged(void)) void {
    var it = used_ids.keyIterator();
    while (it.next()) |key| allocator.free(key.*);
    used_ids.deinit(allocator);
}

fn codemodeValidationError(
    allocator: std.mem.Allocator,
    calls: []const ToolCall,
) error{OutOfMemory}!?[]u8 {
    if (calls.len > 1) {
        return try std.json.Stringify.valueAlloc(allocator, .{
            .@"error" = "batched tool calls are not allowed; call codemode at most once per reply",
        }, .{});
    }
    const call = calls[0];
    if (!std.mem.eql(u8, call.name, "codemode")) {
        return try std.json.Stringify.valueAlloc(allocator, .{
            .@"error" = "unknown tool; only codemode is available",
            .tool = call.name,
        }, .{});
    }
    const maybe_code = try codemode_mod.extractCodemodeCode(allocator, call.arguments);
    if (maybe_code) |code| {
        allocator.free(code);
        return null;
    }
    return try std.json.Stringify.valueAlloc(allocator, .{
        .@"error" = "invalid codemode arguments; expected {\"code\":\"<non-blank string>\"}",
    }, .{});
}

fn formatCodemodeToolOutput(allocator: std.mem.Allocator, exec_res: codemode_mod.ExecutionResult) error{OutOfMemory}![]u8 {
    if (!exec_res.failed) return allocator.dupe(u8, exec_res.value);
    return std.json.Stringify.valueAlloc(allocator, .{ .@"error" = exec_res.value }, .{});
}

const SharedMessagePayload = struct {
    refs: std.atomic.Value(usize),
    content: []u8,
    tool_calls: []ToolCall = &.{},
    tool_call_id: ?[]u8 = null,
    tool_name: ?[]u8 = null,
};

const OwnedMessage = struct {
    role: Role,
    payload: *SharedMessagePayload,

    fn create(
        allocator: std.mem.Allocator,
        role: Role,
        content: []u8,
        tool_calls: []ToolCall,
        tool_call_id: ?[]u8,
        tool_name: ?[]u8,
    ) error{OutOfMemory}!OwnedMessage {
        const payload = allocator.create(SharedMessagePayload) catch |err| {
            allocator.free(content);
            provider_mod.freeToolCalls(allocator, tool_calls);
            if (tool_call_id) |id| allocator.free(id);
            if (tool_name) |name| allocator.free(name);
            return err;
        };
        payload.* = .{
            .refs = std.atomic.Value(usize).init(1),
            .content = content,
            .tool_calls = tool_calls,
            .tool_call_id = tool_call_id,
            .tool_name = tool_name,
        };
        return .{ .role = role, .payload = payload };
    }

    fn deinit(self: OwnedMessage, allocator: std.mem.Allocator) void {
        if (self.payload.refs.fetchSub(1, .acq_rel) == 1) {
            allocator.free(self.payload.content);
            provider_mod.freeToolCalls(allocator, self.payload.tool_calls);
            if (self.payload.tool_call_id) |id| allocator.free(id);
            if (self.payload.tool_name) |name| allocator.free(name);
            allocator.destroy(self.payload);
        }
    }

    fn clone(self: OwnedMessage, _: std.mem.Allocator) error{OutOfMemory}!OwnedMessage {
        _ = self.payload.refs.fetchAdd(1, .monotonic);
        return self;
    }

    fn contentSlice(self: OwnedMessage) []const u8 {
        return self.payload.content;
    }
};

fn freeOwnedMessages(allocator: std.mem.Allocator, messages: []OwnedMessage) void {
    for (messages) |message| {
        message.deinit(allocator);
    }
    if (messages.len > 0) allocator.free(messages);
}

fn toWireMessages(
    allocator: std.mem.Allocator,
    system_prompt: ?[]const u8,
    owned: []const OwnedMessage,
) error{OutOfMemory}![]Message {
    const extra: usize = if (system_prompt != null) 1 else 0;
    const slice = try allocator.alloc(Message, owned.len + extra);
    var offset: usize = 0;
    if (system_prompt) |prompt| {
        slice[0] = .{
            .role = .system,
            .content = prompt,
        };
        offset = 1;
    }
    for (owned, 0..) |item, index| {
        slice[offset + index] = .{
            .role = item.role,
            .content = item.payload.content,
            .tool_calls = item.payload.tool_calls,
            .tool_call_id = item.payload.tool_call_id,
            .tool_name = item.payload.tool_name,
        };
    }
    return slice;
}

const UiUpdate = union(enum) {
    thinking_started,
    reasoning_prefix: []u8,
    finish_reasoning: []u8,
    stream_prefix: []u8,
    finish_stream: []u8,
    tool_started: tools_mod.ToolCard,
    tool_finished: tools_mod.ToolCard,
    nested_tool_started: tools_mod.ToolCard,
    nested_tool_finished: tools_mod.ToolCard,
    parked_count: usize,

    fn deinit(self: UiUpdate, allocator: std.mem.Allocator) void {
        switch (self) {
            .reasoning_prefix, .finish_reasoning, .stream_prefix, .finish_stream => |text| allocator.free(text),
            .tool_started, .tool_finished, .nested_tool_started, .nested_tool_finished => |card| card.deinit(allocator),
            .thinking_started, .parked_count => {},
        }
    }
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    history: std.ArrayList(OwnedMessage) = .empty,
    journal: ?*event_log.SessionWriter = null,
    tools: []const ToolDefinition = tools_mod.default_tools[0..],
    system_prompt: ?[]const u8 = null,
    provider_name: ?[]const u8 = null,
    reasoning_effort: ?provider_mod.ReasoningEffort = null,
    reasoning_entry_index: ?usize = null,
    streaming_entry_index: ?usize = null,
    active_tool_entry_index: ?usize = null,
    active_nested_tool_entry_index: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) Session {
        return .{ .allocator = allocator };
    }

    pub fn attachJournal(self: *Session, app: *App, journal: *event_log.SessionWriter) !void {
        const unresolved = try journal.unknownBashCalls(self.allocator);
        defer {
            for (unresolved) |item| item.deinit(self.allocator);
            self.allocator.free(unresolved);
        }
        for (unresolved) |item| {
            var buf: [256]u8 = undefined;
            const notice = try std.fmt.bufPrint(
                &buf,
                "Bash call in session {s} at event offset {d}: outcome unknown. Not retried.",
                .{ item.session_id, item.offset },
            );
            try app.appendEntry(.literal, notice);
        }
        self.journal = journal;
    }

    pub fn deinit(self: *Session) void {
        for (self.history.items) |message| {
            message.deinit(self.allocator);
        }
        self.history.deinit(self.allocator);
    }

    pub fn clearHistory(self: *Session) void {
        for (self.history.items) |message| {
            message.deinit(self.allocator);
        }
        self.history.clearRetainingCapacity();
        self.resetTurnEntries();
    }

    pub fn beginTurn(self: *Session, app: *App) error{OutOfMemory}!bool {
        self.resetTurnEntries();
        const pending_notes = app.pendingAnnotationCount();
        if (pending_notes > 0) {
            const expanded_pending = try app.expandPendingText(self.allocator);
            defer self.allocator.free(expanded_pending);
            const summary = try self.allocator.dupe(u8, std.mem.trim(u8, expanded_pending, " \t\r\n"));
            defer self.allocator.free(summary);

            const review = (try app.takePendingReview(self.allocator)) orelse return false;
            defer self.allocator.free(review);

            try self.appendHistory(.user, review);
            if (summary.len > 0) {
                try app.appendEntry(.user_prose, summary);
            } else {
                var label_buf: [32]u8 = undefined;
                const noun = if (pending_notes == 1) "note" else "notes";
                const label = std.fmt.bufPrint(&label_buf, "Sent {d} {s}", .{ pending_notes, noun }) catch "Sent notes";
                try app.appendEntry(.user_prose, label);
            }
            app.setBusy(true);
            return true;
        }

        const text = app.pendingText();
        if (text.len == 0) return false;

        const expanded = try app.expandPendingText(self.allocator);
        defer self.allocator.free(expanded);

        try self.appendHistory(.user, expanded);
        try app.send();
        app.setBusy(true);
        return true;
    }

    pub fn finishTurn(self: *Session, io: std.Io, app: *App, provider: ChatProvider) error{OutOfMemory}!void {
        var never_cancelled = std.atomic.Value(bool).init(false);
        var parking_lot = tools_mod.ParkingLot{};
        defer parking_lot.deinit(self.allocator);

        var working: std.ArrayList(OwnedMessage) = .empty;
        defer {
            for (working.items) |msg| msg.deinit(self.allocator);
            working.deinit(self.allocator);
        }
        for (self.history.items) |msg| {
            try working.append(self.allocator, try msg.clone(self.allocator));
        }

        var parking_nudges: usize = 0;
        var codemode_executions: usize = 0;
        var used_call_ids: std.StringHashMapUnmanaged(void) = .empty;
        defer freeUsedCallIds(self.allocator, &used_call_ids);
        while (true) {
            const messages = try toWireMessages(self.allocator, self.system_prompt, working.items);
            defer self.allocator.free(messages);

            const result = provider.complete(self.allocator, io, .{
                .messages = messages,
                .tools = self.tools,
                .reasoning_effort = self.reasoning_effort,
                .include_reasoning_summary = true,
            });
            const response = result catch |err| {
                try self.applyResult(app, err);
                return;
            };

            if (response.tool_calls.len == 0) {
                if (parking_lot.count() > 0) {
                    defer response.deinit(self.allocator);
                    try appendTrimmedReasoning(app, response.reasoning);
                    if (std.mem.trim(u8, response.text, " \t\r\n").len > 0) {
                        try app.appendEntry(.assistant_prose, response.text);
                        try self.appendHistory(.assistant, response.text);
                        try working.append(self.allocator, try self.history.items[self.history.items.len - 1].clone(self.allocator));
                    }
                    parking_nudges += 1;
                    if (parking_nudges > max_parking_nudges) break;
                    const reminder = try parking_lot.formatUnfinishedPrompt(self.allocator);
                    const msg = try OwnedMessage.create(self.allocator, .user, reminder, &.{}, null, null);
                    errdefer msg.deinit(self.allocator);
                    try working.append(self.allocator, msg);
                    continue;
                }
                try self.applyResult(app, response);
                return;
            }
            defer response.deinit(self.allocator);
            validateAndRecordCallIds(self.allocator, &used_call_ids, response.tool_calls) catch |err| {
                try self.applyResult(app, err);
                return;
            };
            parking_nudges = 0;

            try appendTrimmedReasoning(app, response.reasoning);
            if (std.mem.trim(u8, response.text, " \t\r\n").len > 0) {
                try app.appendEntry(.assistant_prose, response.text);
            }

            if (isCodemodeTools(self.tools)) {
                if (try codemodeValidationError(self.allocator, response.tool_calls)) |err_json| {
                    defer self.allocator.free(err_json);
                    try self.appendAssistantToolCalls(response.text, response.tool_calls);
                    try working.append(self.allocator, try self.history.items[self.history.items.len - 1].clone(self.allocator));
                    for (response.tool_calls) |call| {
                        try self.appendToolResult(call.id, call.name, err_json);
                        try working.append(self.allocator, try self.history.items[self.history.items.len - 1].clone(self.allocator));
                    }
                    continue;
                }
                if (codemode_executions >= max_codemode_executions) {
                    defer app.setBusy(false);
                    try self.appendHistory(.assistant, codemode_limit_message);
                    try app.appendEntry(.assistant_prose, codemode_limit_message);
                    return;
                }
                codemode_executions += 1;

                const call = response.tool_calls[0];
                const code = (try codemode_mod.extractCodemodeCode(self.allocator, call.arguments)).?;
                defer self.allocator.free(code);

                try self.appendAssistantToolCalls(response.text, response.tool_calls);
                try working.append(self.allocator, try self.history.items[self.history.items.len - 1].clone(self.allocator));

                const start_card = try tools_mod.makeRunningCard(self.allocator, io, call);
                const tool_idx = try app.upsertToolCard(null, start_card);

                const SyncObserver = struct {
                    app: *App,
                    nested_idx: ?usize = null,

                    fn onStart(ctx: *anyopaque, card: tools_mod.ToolCard) void {
                        const obs: *@This() = @ptrCast(@alignCast(ctx));
                        obs.nested_idx = obs.app.upsertToolCard(null, card) catch blk: {
                            card.deinit(obs.app.allocator);
                            break :blk null;
                        };
                    }

                    fn onFinish(ctx: *anyopaque, card: tools_mod.ToolCard) void {
                        const obs: *@This() = @ptrCast(@alignCast(ctx));
                        _ = obs.app.upsertToolCard(obs.nested_idx, card) catch {
                            card.deinit(obs.app.allocator);
                        };
                        obs.nested_idx = null;
                    }
                };
                var sync_obs = SyncObserver{ .app = app };
                const exec_res = codemode_mod.execute(self.allocator, io, code, .{
                    .workspace = if (self.journal) |w| w.workspace else null,
                    .journal = self.journal,
                    .call_id = call.id,
                    .cancelled = &never_cancelled,
                    .observer = .{
                        .ctx = &sync_obs,
                        .onToolStarted = SyncObserver.onStart,
                        .onToolFinished = SyncObserver.onFinish,
                    },
                }) catch |err| {
                    try self.applyResult(app, err);
                    return;
                };
                defer exec_res.deinit(self.allocator);

                const output_json = try formatCodemodeToolOutput(self.allocator, exec_res);
                defer self.allocator.free(output_json);
                const done_card = try tools_mod.makeFinishedCard(self.allocator, call, .{
                    .output_json = output_json,
                    .output_preview = exec_res.value,
                    .ok = !exec_res.failed,
                    .elapsed_ms = exec_res.elapsed_ms,
                });
                _ = try app.upsertToolCard(tool_idx, done_card);

                try self.appendToolResult(call.id, call.name, output_json);
                try working.append(self.allocator, try self.history.items[self.history.items.len - 1].clone(self.allocator));
                continue;
            }

            try self.appendAssistantToolCalls(response.text, response.tool_calls);
            try working.append(self.allocator, try self.history.items[self.history.items.len - 1].clone(self.allocator));

            for (response.tool_calls) |call| {
                const start_card = try tools_mod.makeRunningCard(self.allocator, io, call);
                const tool_idx = try app.upsertToolCard(null, start_card);

                const exec = tools_mod.executeToolCallWithParkingLot(
                    self.allocator,
                    io,
                    call,
                    &never_cancelled,
                    &parking_lot,
                ) catch |err| {
                    try self.applyResult(app, err);
                    return;
                };
                defer exec.deinit(self.allocator);

                app.setParkedCount(parking_lot.count());
                const done_card = try tools_mod.makeFinishedCard(self.allocator, call, exec);
                _ = try app.upsertToolCard(tool_idx, done_card);

                try self.appendToolResult(call.id, call.name, exec.output_json);
                try working.append(self.allocator, try self.history.items[self.history.items.len - 1].clone(self.allocator));
            }
        }

        defer app.setBusy(false);
        try self.appendHistory(.assistant, parking_limit_message);
        try app.appendEntry(.assistant_prose, parking_limit_message);
    }

    fn resetTurnEntries(self: *Session) void {
        self.reasoning_entry_index = null;
        self.streaming_entry_index = null;
        self.active_tool_entry_index = null;
        self.active_nested_tool_entry_index = null;
    }

    fn appendTrimmedReasoning(app: *App, reasoning: ?[]const u8) error{OutOfMemory}!void {
        const raw = reasoning orelse return;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) try app.appendEntry(.assistant_reasoning, trimmed);
    }

    pub fn applyReasoningPrefix(self: *Session, app: *App, text: []const u8) error{OutOfMemory}!void {
        const trimmed = std.mem.trimEnd(u8, text, "\r\n");
        if (trimmed.len == 0) return;
        self.reasoning_entry_index = try app.upsertStreamingReasoning(self.reasoning_entry_index, trimmed);
    }

    pub fn applyStreamingPrefix(self: *Session, app: *App, text: []const u8) error{OutOfMemory}!void {
        const trimmed = std.mem.trimEnd(u8, text, "\r\n");
        if (trimmed.len == 0) return;
        self.streaming_entry_index = try app.upsertStreamingAssistant(self.streaming_entry_index, trimmed);
    }

    fn applyUiUpdate(self: *Session, app: *App, update: UiUpdate) error{OutOfMemory}!void {
        switch (update) {
            .thinking_started => app.setBusyPhase(.thinking),
            .reasoning_prefix => |text| {
                app.setBusyPhase(.thinking);
                try self.applyReasoningPrefix(app, text);
            },
            .finish_reasoning => |text| {
                if (std.mem.trim(u8, text, " \t\r\n").len > 0) {
                    try self.applyReasoningPrefix(app, text);
                }
                app.setBusyPhase(.working);
            },
            .stream_prefix => |text| {
                app.setBusyPhase(.working);
                try self.applyStreamingPrefix(app, text);
            },
            .finish_stream => |text| {
                app.setBusyPhase(.working);
                if (std.mem.trim(u8, text, " \t\r\n").len > 0) {
                    try self.applyStreamingPrefix(app, text);
                }
                self.reasoning_entry_index = null;
                self.streaming_entry_index = null;
            },
            .tool_started => |card| {
                app.setBusyPhase(.working);
                self.reasoning_entry_index = null;
                self.streaming_entry_index = null;
                self.active_nested_tool_entry_index = null;
                self.active_tool_entry_index = try app.upsertToolCard(null, try card.clone(app.allocator));
            },
            .tool_finished => |card| {
                self.active_tool_entry_index = try app.upsertToolCard(self.active_tool_entry_index, try card.clone(app.allocator));
                self.active_tool_entry_index = null;
                self.active_nested_tool_entry_index = null;
            },
            .nested_tool_started => |card| {
                app.setBusyPhase(.working);
                self.active_nested_tool_entry_index = try app.upsertToolCard(null, try card.clone(app.allocator));
            },
            .nested_tool_finished => |card| {
                _ = try app.upsertToolCard(self.active_nested_tool_entry_index, try card.clone(app.allocator));
                self.active_nested_tool_entry_index = null;
            },
            .parked_count => |count| app.setParkedCount(count),
        }
    }

    pub fn applyResult(
        self: *Session,
        app: *App,
        result: TurnError!ChatResponse,
    ) error{OutOfMemory}!void {
        defer app.setBusy(false);
        const reasoning_index = self.reasoning_entry_index;
        const stream_index = self.streaming_entry_index;
        self.resetTurnEntries();

        const response = result catch |err| {
            self.popLastMessage();
            const message = switch (err) {
                error.EventLogWriteFailed => log_write_message,
                error.BashOutcomeUnknown => "[error: Bash outcome unknown; not retried. Restart to see the event offset.]",
                else => |provider_err| formatProviderError(provider_err),
            };
            try app.appendEntry(.literal, message);
            return;
        };
        defer response.deinit(self.allocator);

        if (response.reasoning) |reasoning| {
            const trimmed = std.mem.trim(u8, reasoning, " \t\r\n");
            if (trimmed.len > 0) {
                if (reasoning_index) |index| {
                    try app.setEntryText(index, trimmed);
                } else {
                    try app.appendEntry(.assistant_reasoning, trimmed);
                }
            }
        }

        try self.appendHistory(.assistant, response.text);
        if (stream_index) |index| {
            try app.setEntryText(index, response.text);
        } else {
            try app.appendEntry(.assistant_prose, response.text);
        }
    }

    pub fn cancelPendingTurn(self: *Session, app: *App) error{OutOfMemory}!void {
        self.resetTurnEntries();
        self.popLastMessage();
        app.setBusy(false);
        try app.appendEntry(.literal, "[cancelled]");
    }

    pub fn snapshotHistory(self: *const Session, allocator: std.mem.Allocator) error{OutOfMemory}![]OwnedMessage {
        if (self.history.items.len == 0) return &.{};
        const copies = try allocator.alloc(OwnedMessage, self.history.items.len);
        var copied: usize = 0;
        errdefer {
            for (copies[0..copied]) |message| message.deinit(allocator);
            allocator.free(copies);
        }

        for (self.history.items, 0..) |item, index| {
            copies[index] = try item.clone(allocator);
            copied += 1;
        }
        return copies;
    }

    fn appendHistory(self: *Session, role: Role, content: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, content);
        const msg = try OwnedMessage.create(self.allocator, role, owned, &.{}, null, null);
        errdefer msg.deinit(self.allocator);
        try self.history.append(self.allocator, msg);
    }

    fn appendAssistantToolCalls(self: *Session, content: []const u8, calls: []const ToolCall) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(owned);
        const owned_calls = try provider_mod.cloneToolCalls(self.allocator, calls);
        const msg = OwnedMessage.create(self.allocator, .assistant, owned, owned_calls, null, null) catch |err| {
            return err;
        };
        errdefer msg.deinit(self.allocator);
        try self.history.append(self.allocator, msg);
    }

    fn appendToolResult(self: *Session, call_id: []const u8, tool_name: []const u8, output: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, output);
        errdefer self.allocator.free(owned);
        const owned_id = try self.allocator.dupe(u8, call_id);
        errdefer self.allocator.free(owned_id);
        const owned_name = try self.allocator.dupe(u8, tool_name);
        const msg = OwnedMessage.create(self.allocator, .tool, owned, &.{}, owned_id, owned_name) catch |err| {
            return err;
        };
        errdefer msg.deinit(self.allocator);
        try self.history.append(self.allocator, msg);
    }

    fn appendOwnedMessages(self: *Session, items: []const OwnedMessage) error{OutOfMemory}!void {
        for (items) |item| {
            const copy = try item.clone(self.allocator);
            errdefer copy.deinit(self.allocator);
            try self.history.append(self.allocator, copy);
        }
    }

    fn popLastMessage(self: *Session) void {
        if (self.history.pop()) |removed| {
            removed.deinit(self.allocator);
        }
    }
};

const BlockStreamBuffer = struct {
    bytes: std.ArrayList(u8) = .empty,
    committed_len: usize = 0,

    fn deinit(self: *BlockStreamBuffer, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
    }

    fn reset(self: *BlockStreamBuffer) void {
        self.bytes.clearRetainingCapacity();
        self.committed_len = 0;
    }

    fn appendAndTakePrefix(
        self: *BlockStreamBuffer,
        allocator: std.mem.Allocator,
        chunk: []const u8,
    ) error{OutOfMemory}!?[]u8 {
        try self.bytes.appendSlice(allocator, chunk);
        const next_committed = block_stream.completedPrefixLen(self.bytes.items);
        if (next_committed <= self.committed_len) return null;
        const copy = try allocator.dupe(u8, self.bytes.items[0..next_committed]);
        self.committed_len = next_committed;
        return copy;
    }
};

const ActiveTurn = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: ChatProvider,
    system_prompt: ?[]const u8,
    tools: []const ToolDefinition,
    provider_name: ?[]const u8 = null,
    reasoning_effort: ?provider_mod.ReasoningEffort = null,
    messages: []OwnedMessage,
    produced_messages: std.ArrayList(OwnedMessage) = .empty,
    journal: ?*event_log.SessionWriter,
    request_offset: ?event_log.Offset = null,
    inbox: std.ArrayList([]u8) = .empty,
    notify_write_fd: std.posix.fd_t,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.Io.Mutex = .init,
    reasoning_stream: BlockStreamBuffer = .{},
    notified_thinking: bool = false,
    text_stream: BlockStreamBuffer = .{},
    call_started_ts: ?std.Io.Timestamp = null,
    first_token_ms: ?u64 = null,
    ui_updates: std.ArrayList(UiUpdate) = .empty,
    result: ?(TurnError!ChatResponse) = null,
    thread: std.Thread = undefined,

    fn onNestedToolStarted(ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self: *ActiveTurn = @ptrCast(@alignCast(ctx));
        _ = self.pushUiUpdate(.{ .nested_tool_started = card });
    }

    fn onNestedToolFinished(ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self: *ActiveTurn = @ptrCast(@alignCast(ctx));
        _ = self.pushUiUpdate(.{ .nested_tool_finished = card });
    }

    fn pushUiUpdate(self: *ActiveTurn, update: UiUpdate) bool {
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            self.ui_updates.append(self.allocator, update) catch {
                update.deinit(self.allocator);
                return false;
            };
        }
        WakePipe.notifyFd(self.notify_write_fd);
        return true;
    }

    fn noteFirstTokenLocked(self: *ActiveTurn, chunk_len: usize) void {
        if (chunk_len == 0 or self.first_token_ms != null) return;
        const started = self.call_started_ts orelse return;
        const signed = started.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds();
        self.first_token_ms = if (signed > 0) @intCast(signed) else 0;
    }

    fn onReasoningDelta(ctx: *anyopaque, chunk: []const u8) bool {
        const self: *ActiveTurn = @ptrCast(@alignCast(ctx));
        if (self.cancelled.load(.acquire)) return false;

        var should_notify = false;
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            self.noteFirstTokenLocked(chunk.len);
            if (!self.notified_thinking) {
                self.ui_updates.append(self.allocator, .thinking_started) catch return false;
                self.notified_thinking = true;
                should_notify = true;
            }
            if (chunk.len > 0) {
                const maybe_prefix = self.reasoning_stream.appendAndTakePrefix(self.allocator, chunk) catch return false;
                if (maybe_prefix) |copy| {
                    self.ui_updates.append(self.allocator, .{ .reasoning_prefix = copy }) catch {
                        self.allocator.free(copy);
                        return false;
                    };
                    should_notify = true;
                }
            }
        }
        if (should_notify) {
            WakePipe.notifyFd(self.notify_write_fd);
        }
        return !self.cancelled.load(.acquire);
    }

    fn onStreamDelta(ctx: *anyopaque, chunk: []const u8) bool {
        const self: *ActiveTurn = @ptrCast(@alignCast(ctx));
        if (self.cancelled.load(.acquire)) return false;

        var should_notify = false;
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            self.noteFirstTokenLocked(chunk.len);
            if (self.notified_thinking or self.reasoning_stream.bytes.items.len > 0) {
                const reasoning_copy = self.allocator.dupe(u8, self.reasoning_stream.bytes.items) catch return false;
                self.ui_updates.append(self.allocator, .{ .finish_reasoning = reasoning_copy }) catch {
                    self.allocator.free(reasoning_copy);
                    return false;
                };
                self.reasoning_stream.reset();
                self.notified_thinking = false;
                should_notify = true;
            }
            const maybe_prefix = if (self.journal == null)
                self.text_stream.appendAndTakePrefix(self.allocator, chunk) catch return false
            else
                null;
            if (maybe_prefix) |copy| {
                self.ui_updates.append(self.allocator, .{ .stream_prefix = copy }) catch {
                    self.allocator.free(copy);
                    return false;
                };
                should_notify = true;
            }
        }
        if (should_notify) {
            WakePipe.notifyFd(self.notify_write_fd);
        }
        return !self.cancelled.load(.acquire);
    }

    fn takeUiUpdates(self: *ActiveTurn, allocator: std.mem.Allocator) error{OutOfMemory}![]UiUpdate {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.ui_updates.items.len == 0) return &.{};
        const out = try allocator.alloc(UiUpdate, self.ui_updates.items.len);
        @memcpy(out, self.ui_updates.items);
        self.ui_updates.clearRetainingCapacity();
        return out;
    }

    fn resetStreamBuffer(self: *ActiveTurn) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.reasoning_stream.reset();
        self.notified_thinking = false;
        self.text_stream.reset();
    }

    fn drainInboxInto(
        self: *ActiveTurn,
        working: *std.ArrayList(OwnedMessage),
    ) error{OutOfMemory}!bool {
        self.mutex.lockUncancelable(self.io);
        const drained = self.inbox.toOwnedSlice(self.allocator) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        self.mutex.unlock(self.io);

        defer self.allocator.free(drained);
        if (drained.len == 0) return false;

        for (drained, 0..) |text, idx| {
            errdefer {
                for (drained[idx + 1 ..]) |rem| self.allocator.free(rem);
            }
            const msg = try OwnedMessage.create(self.allocator, .user, text, &.{}, null, null);
            errdefer msg.deinit(self.allocator);
            try working.ensureUnusedCapacity(self.allocator, 1);
            try self.produced_messages.ensureUnusedCapacity(self.allocator, 1);
            const copy = try msg.clone(self.allocator);
            working.appendAssumeCapacity(msg);
            self.produced_messages.appendAssumeCapacity(copy);
        }
        return true;
    }

    fn hasPendingInbox(self: *ActiveTurn) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.inbox.items.len > 0;
    }

    fn recordTurnEnd(self: *ActiveTurn, outcome: event_log.TurnOutcome, elapsed_ms: u64, model_calls: usize) void {
        const journal = self.journal orelse return;
        const req = self.request_offset orelse return;
        _ = journal.append(.{ .turn_end = .{
            .request = req,
            .outcome = outcome,
            .elapsed_ms = elapsed_ms,
            .model_calls = model_calls,
        } }) catch {};
    }

    fn run(self: *ActiveTurn) void {
        const turn_started = std.Io.Clock.awake.now(self.io);
        defer {
            self.completed.store(true, .release);
            WakePipe.notifyFd(self.notify_write_fd);
        }
        var model_calls: usize = 0;
        const res = self.runLoop(&model_calls);
        const signed = turn_started.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds();
        const turn_elapsed_ms: u64 = if (signed > 0) @intCast(signed) else 0;
        if (res) |_| {
            self.recordTurnEnd(.completed, turn_elapsed_ms, model_calls);
        } else |err| {
            const outcome: event_log.TurnOutcome = if (err == error.Cancelled or self.cancelled.load(.acquire)) .cancelled else .failed;
            self.recordTurnEnd(outcome, turn_elapsed_ms, model_calls);
        }
        self.result = res;
    }

    fn appendTurnMessage(
        self: *ActiveTurn,
        working: *std.ArrayList(OwnedMessage),
        msg: OwnedMessage,
    ) error{OutOfMemory}!void {
        errdefer msg.deinit(self.allocator);
        try working.ensureUnusedCapacity(self.allocator, 1);
        try self.produced_messages.ensureUnusedCapacity(self.allocator, 1);
        const copy = try msg.clone(self.allocator);
        working.appendAssumeCapacity(msg);
        self.produced_messages.appendAssumeCapacity(copy);
    }

    fn flushInterimReasoning(self: *ActiveTurn, reasoning: ?[]const u8) error{OutOfMemory}!void {
        const text = reasoning orelse "";
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        var had_thinking = false;
        self.mutex.lockUncancelable(self.io);
        had_thinking = self.notified_thinking or self.reasoning_stream.bytes.items.len > 0;
        self.reasoning_stream.reset();
        self.notified_thinking = false;
        self.mutex.unlock(self.io);

        if (trimmed.len == 0 and !had_thinking) return;
        const copy = try self.allocator.dupe(u8, trimmed);
        if (!self.pushUiUpdate(.{ .finish_reasoning = copy })) return error.OutOfMemory;
    }

    fn flushInterimProse(self: *ActiveTurn, text: []const u8) error{OutOfMemory}!void {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
        const prose = try self.allocator.dupe(u8, text);
        if (!self.pushUiUpdate(.{ .finish_stream = prose })) return error.OutOfMemory;
    }

    fn executeTurnToolCalls(
        self: *ActiveTurn,
        working: *std.ArrayList(OwnedMessage),
        parking_lot: *tools_mod.ParkingLot,
        calls: []const ToolCall,
        bash_journal: ?tools_mod.BashJournal,
    ) TurnError!void {
        for (calls) |call| {
            if (self.cancelled.load(.acquire)) return error.Cancelled;

            const start_card = try tools_mod.makeRunningCard(self.allocator, self.io, call);
            if (!self.pushUiUpdate(.{ .tool_started = start_card })) return error.OutOfMemory;

            const exec = try tools_mod.executeTurnToolCall(
                self.allocator,
                self.io,
                call,
                &self.cancelled,
                parking_lot,
                bash_journal,
            );
            defer exec.deinit(self.allocator);

            if (std.mem.eql(u8, call.name, "park")) {
                if (!self.pushUiUpdate(.{ .parked_count = parking_lot.count() })) return error.OutOfMemory;
            }

            const done_card = try tools_mod.makeFinishedCard(self.allocator, call, exec);
            if (!self.pushUiUpdate(.{ .tool_finished = done_card })) return error.OutOfMemory;

            const message: OwnedMessage = blk: {
                const content = try self.allocator.dupe(u8, exec.output_json);
                errdefer self.allocator.free(content);
                const tool_call_id = try self.allocator.dupe(u8, call.id);
                errdefer self.allocator.free(tool_call_id);
                const tool_name = try self.allocator.dupe(u8, call.name);
                break :blk try OwnedMessage.create(self.allocator, .tool, content, &.{}, tool_call_id, tool_name);
            };
            try self.appendTurnMessage(working, message);
        }
    }

    fn recordReply(self: *ActiveTurn, response: ChatResponse, elapsed_ms: u64, ttft_ms: ?u64, is_final: bool) TurnError!?event_log.Offset {
        const journal = self.journal orelse return null;
        const calls = try self.allocator.alloc(event_log.ToolCall, response.tool_calls.len);
        defer self.allocator.free(calls);
        for (calls, response.tool_calls) |*dst, src| {
            dst.* = .{ .id = src.id, .name = src.name, .arguments = src.arguments };
        }
        const maybe_usage: ?event_log.Usage = if (response.usage.prompt_tokens != null or
            response.usage.completion_tokens != null or
            response.usage.reasoning_tokens != null or
            response.usage.cached_tokens != null)
            .{
                .prompt_tokens = response.usage.prompt_tokens,
                .completion_tokens = response.usage.completion_tokens,
                .reasoning_tokens = response.usage.reasoning_tokens,
                .cached_tokens = response.usage.cached_tokens,
            }
        else
            null;
        return try journal.append(.{ .model_reply = .{
            .model = response.model,
            .provider = self.provider_name,
            .kind = if (calls.len == 0)
                .answer
            else if (calls.len == 1 and std.mem.eql(u8, calls[0].name, "codemode"))
                .codemode
            else
                .tool_calls,
            .text = response.text,
            .tool_calls = calls,
            .request = self.request_offset,
            .reasoning = response.reasoning,
            .reasoning_effort = if (self.reasoning_effort) |e| e.wireName() else null,
            .usage = maybe_usage,
            .elapsed_ms = elapsed_ms,
            .ttft_ms = ttft_ms,
            .final = is_final,
        } });
    }

    fn runLoop(self: *ActiveTurn, model_calls: *usize) TurnError!ChatResponse {
        var parking_lot = tools_mod.ParkingLot{};
        defer parking_lot.deinit(self.allocator);

        var working: std.ArrayList(OwnedMessage) = .empty;
        defer {
            for (working.items) |msg| msg.deinit(self.allocator);
            working.deinit(self.allocator);
        }

        for (self.messages) |msg| {
            try working.append(self.allocator, try msg.clone(self.allocator));
        }

        var parking_nudges: usize = 0;
        var codemode_executions: usize = 0;
        var used_call_ids: std.StringHashMapUnmanaged(void) = .empty;
        defer freeUsedCallIds(self.allocator, &used_call_ids);
        while (true) {
            if (self.cancelled.load(.acquire)) return error.Cancelled;

            _ = try self.drainInboxInto(&working);
            self.resetStreamBuffer();

            const wire = try toWireMessages(self.allocator, self.system_prompt, working.items);
            defer self.allocator.free(wire);

            const call_started = std.Io.Clock.awake.now(self.io);
            model_calls.* += 1;
            self.mutex.lockUncancelable(self.io);
            self.call_started_ts = call_started;
            self.first_token_ms = null;
            self.mutex.unlock(self.io);
            const response = try self.provider.complete(self.allocator, self.io, .{
                .messages = wire,
                .tools = self.tools,
                .reasoning_effort = self.reasoning_effort,
                .include_reasoning_summary = true,
                .stream_sink = .{
                    .ctx = self,
                    .onDelta = ActiveTurn.onStreamDelta,
                },
                .reasoning_sink = .{
                    .ctx = self,
                    .onDelta = ActiveTurn.onReasoningDelta,
                },
            });
            const signed_ms = call_started.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds();
            const reply_elapsed_ms: u64 = if (signed_ms > 0) @intCast(signed_ms) else 0;
            self.mutex.lockUncancelable(self.io);
            const reply_ttft_ms = self.first_token_ms;
            self.mutex.unlock(self.io);

            var keep_response = false;
            defer if (!keep_response) response.deinit(self.allocator);
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            if (response.tool_calls.len > 0) {
                try validateAndRecordCallIds(self.allocator, &used_call_ids, response.tool_calls);
            }
            const lot_non_empty = parking_lot.count() > 0;
            const inbox_waiting = self.hasPendingInbox();
            const is_final = response.tool_calls.len == 0 and !inbox_waiting and !lot_non_empty;
            const reply = try self.recordReply(response, reply_elapsed_ms, reply_ttft_ms, is_final);

            if (response.tool_calls.len == 0) {
                if (is_final) {
                    keep_response = true;
                    return response;
                }

                try self.flushInterimReasoning(response.reasoning);
                if (std.mem.trim(u8, response.text, " \t\r\n").len > 0) {
                    try self.flushInterimProse(response.text);
                    const content = try self.allocator.dupe(u8, response.text);
                    try self.appendTurnMessage(&working, try OwnedMessage.create(self.allocator, .assistant, content, &.{}, null, null));
                }
                if (inbox_waiting) _ = try self.drainInboxInto(&working);
                if (lot_non_empty) {
                    parking_nudges += 1;
                    if (parking_nudges > max_parking_nudges) break;
                    const reminder = try parking_lot.formatUnfinishedPrompt(self.allocator);
                    const msg = try OwnedMessage.create(self.allocator, .user, reminder, &.{}, null, null);
                    errdefer msg.deinit(self.allocator);
                    try working.append(self.allocator, msg);
                }
                continue;
            }
            parking_nudges = 0;

            try self.flushInterimReasoning(response.reasoning);
            try self.flushInterimProse(response.text);

            const assistant: OwnedMessage = blk: {
                const content = try self.allocator.dupe(u8, response.text);
                errdefer self.allocator.free(content);
                const calls_copy = try provider_mod.cloneToolCalls(self.allocator, response.tool_calls);
                break :blk try OwnedMessage.create(self.allocator, .assistant, content, calls_copy, null, null);
            };
            try self.appendTurnMessage(&working, assistant);

            if (isCodemodeTools(self.tools)) {
                if (try codemodeValidationError(self.allocator, response.tool_calls)) |err_json| {
                    defer self.allocator.free(err_json);
                    for (response.tool_calls) |call| {
                        const message: OwnedMessage = blk: {
                            const content = try self.allocator.dupe(u8, err_json);
                            errdefer self.allocator.free(content);
                            const tool_call_id = try self.allocator.dupe(u8, call.id);
                            errdefer self.allocator.free(tool_call_id);
                            const tool_name = try self.allocator.dupe(u8, call.name);
                            break :blk try OwnedMessage.create(self.allocator, .tool, content, &.{}, tool_call_id, tool_name);
                        };
                        try self.appendTurnMessage(&working, message);
                    }
                    continue;
                }
                if (codemode_executions >= max_codemode_executions) {
                    const model_copy = try self.allocator.dupe(u8, response.model);
                    errdefer self.allocator.free(model_copy);
                    const text_copy = try self.allocator.dupe(u8, codemode_limit_message);
                    return .{
                        .model = model_copy,
                        .text = text_copy,
                    };
                }
                codemode_executions += 1;

                const call = response.tool_calls[0];
                const code = (try codemode_mod.extractCodemodeCode(self.allocator, call.arguments)).?;
                defer self.allocator.free(code);

                const exec_off: ?event_log.Offset = if (self.journal) |writer|
                    try writer.append(.{ .execution = .{ .reply = reply.? } })
                else
                    null;

                const start_card = try tools_mod.makeRunningCard(self.allocator, self.io, call);
                if (!self.pushUiUpdate(.{ .tool_started = start_card })) return error.OutOfMemory;

                const exec_res = try codemode_mod.execute(self.allocator, self.io, code, .{
                    .workspace = if (self.journal) |writer| writer.workspace else null,
                    .journal = self.journal,
                    .execution_offset = exec_off,
                    .call_id = call.id,
                    .cancelled = &self.cancelled,
                    .observer = .{
                        .ctx = self,
                        .onToolStarted = ActiveTurn.onNestedToolStarted,
                        .onToolFinished = ActiveTurn.onNestedToolFinished,
                    },
                });
                defer exec_res.deinit(self.allocator);

                if (self.journal) |writer| {
                    _ = try writer.append(.{ .execution_result = .{
                        .execution = exec_off.?,
                        .value = exec_res.value,
                        .failed = exec_res.failed,
                        .invoked_recall = exec_res.invoked_recall,
                        .elapsed_ms = exec_res.elapsed_ms,
                        .bash_calls = exec_res.bash_calls,
                    } });
                }

                const output_json = try formatCodemodeToolOutput(self.allocator, exec_res);
                defer self.allocator.free(output_json);

                const done_card = try tools_mod.makeFinishedCard(self.allocator, call, .{
                    .output_json = output_json,
                    .output_preview = exec_res.value,
                    .ok = !exec_res.failed,
                    .elapsed_ms = exec_res.elapsed_ms,
                });
                if (!self.pushUiUpdate(.{ .tool_finished = done_card })) return error.OutOfMemory;

                const message: OwnedMessage = blk: {
                    const content = try self.allocator.dupe(u8, output_json);
                    errdefer self.allocator.free(content);
                    const tool_call_id = try self.allocator.dupe(u8, call.id);
                    errdefer self.allocator.free(tool_call_id);
                    const tool_name = try self.allocator.dupe(u8, call.name);
                    break :blk try OwnedMessage.create(self.allocator, .tool, content, &.{}, tool_call_id, tool_name);
                };
                try self.appendTurnMessage(&working, message);
                continue;
            }

            const bash_journal: ?tools_mod.BashJournal = if (self.journal) |writer| .{
                .writer = writer,
                .execution = try writer.append(.{ .execution = .{ .reply = reply.? } }),
            } else null;
            try self.executeTurnToolCalls(&working, &parking_lot, response.tool_calls, bash_journal);
        }

        const model_copy = try self.allocator.dupe(u8, "simplex");
        errdefer self.allocator.free(model_copy);
        const text_copy = try self.allocator.dupe(u8, parking_limit_message);
        return .{
            .model = model_copy,
            .text = text_copy,
        };
    }

    fn deinit(self: *ActiveTurn) void {
        if (self.result) |res| {
            if (res) |response| {
                response.deinit(self.allocator);
            } else |_| {}
            self.result = null;
        }
        for (self.ui_updates.items) |update| update.deinit(self.allocator);
        self.ui_updates.deinit(self.allocator);
        for (self.produced_messages.items) |msg| msg.deinit(self.allocator);
        self.produced_messages.deinit(self.allocator);
        for (self.inbox.items) |msg| self.allocator.free(msg);
        self.inbox.deinit(self.allocator);
        self.reasoning_stream.deinit(self.allocator);
        self.text_stream.deinit(self.allocator);
        freeOwnedMessages(self.allocator, self.messages);
        self.allocator.destroy(self);
    }
};

pub const TurnWorker = struct {
    allocator: std.mem.Allocator,
    wake_pipe: WakePipe = .{},
    active: ?*ActiveTurn = null,
    retired: std.ArrayList(*ActiveTurn) = .empty,

    pub fn init(allocator: std.mem.Allocator) TurnWorker {
        return .{
            .allocator = allocator,
            .wake_pipe = WakePipe.init(),
        };
    }

    pub fn deinit(self: *TurnWorker) void {
        if (self.active) |turn| {
            turn.cancelled.store(true, .release);
            turn.thread.join();
            turn.deinit();
            self.active = null;
        }
        for (self.retired.items) |turn| {
            turn.cancelled.store(true, .release);
            turn.thread.join();
            turn.deinit();
        }
        self.retired.deinit(self.allocator);
        self.wake_pipe.deinit();
    }

    pub fn wakeFd(self: *const TurnWorker) ?std.posix.fd_t {
        return self.wake_pipe.readFd();
    }

    pub fn isBusy(self: *const TurnWorker) bool {
        return self.active != null;
    }

    pub fn hasInFlightThreads(self: *TurnWorker) bool {
        self.reapRetired();
        return self.active != null or self.retired.items.len > 0;
    }

    pub fn start(
        self: *TurnWorker,
        io: std.Io,
        session: *Session,
        app: *App,
        provider: ChatProvider,
    ) !bool {
        if (self.active != null) return false;
        const had_review_notes = app.pendingAnnotationCount() > 0;
        if (!try session.beginTurn(app)) return false;
        var req_offset: ?event_log.Offset = null;
        if (session.journal) |journal| {
            const user = session.history.items[session.history.items.len - 1];
            req_offset = journal.append(.{ .user_request = .{
                .text = user.contentSlice(),
                .source = if (had_review_notes) .review else .prompt,
            } }) catch |err| {
                try session.applyResult(app, err);
                return true;
            };
        }

        const snapshot = try session.snapshotHistory(self.allocator);
        errdefer freeOwnedMessages(self.allocator, snapshot);

        const turn = try self.allocator.create(ActiveTurn);
        errdefer self.allocator.destroy(turn);

        turn.* = .{
            .allocator = self.allocator,
            .io = io,
            .provider = provider,
            .system_prompt = session.system_prompt,
            .tools = session.tools,
            .provider_name = session.provider_name,
            .reasoning_effort = session.reasoning_effort,
            .messages = snapshot,
            .journal = session.journal,
            .request_offset = req_offset,
            .notify_write_fd = self.wake_pipe.write_fd,
        };

        turn.thread = try std.Thread.spawn(.{}, ActiveTurn.run, .{turn});
        self.active = turn;
        return true;
    }

    pub fn enqueueUserMessage(self: *TurnWorker, text: []const u8) (error{OutOfMemory} || event_log.WriteError)!bool {
        const turn = self.active orelse return false;
        if (turn.completed.load(.acquire)) return false;

        turn.mutex.lockUncancelable(turn.io);
        defer turn.mutex.unlock(turn.io);
        if (turn.completed.load(.acquire)) return false;
        try turn.inbox.ensureUnusedCapacity(self.allocator, 1);
        const duped = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(duped);
        if (turn.journal) |journal| _ = try journal.append(.{ .user_request = .{
            .text = text,
            .source = .mid_turn,
        } });
        turn.inbox.appendAssumeCapacity(duped);
        return true;
    }

    pub fn cancel(self: *TurnWorker, session: *Session, app: *App) error{OutOfMemory}!bool {
        const turn = self.active orelse return false;
        turn.cancelled.store(true, .release);
        try self.retired.append(self.allocator, turn);
        self.active = null;
        try session.cancelPendingTurn(app);
        return true;
    }

    pub fn pollCompletion(self: *TurnWorker, session: *Session, app: *App) error{OutOfMemory}!bool {
        self.wake_pipe.drain();
        self.reapRetired();

        const turn = self.active orelse return false;
        var changed = false;

        const updates = try turn.takeUiUpdates(self.allocator);
        defer {
            for (updates) |update| update.deinit(self.allocator);
            if (updates.len > 0) self.allocator.free(updates);
        }
        for (updates) |update| {
            try session.applyUiUpdate(app, update);
            changed = true;
        }

        if (!turn.completed.load(.acquire)) return changed;

        turn.thread.join();
        self.active = null;

        const final_updates = try turn.takeUiUpdates(self.allocator);
        defer {
            for (final_updates) |update| update.deinit(self.allocator);
            if (final_updates.len > 0) self.allocator.free(final_updates);
        }
        for (final_updates) |update| {
            try session.applyUiUpdate(app, update);
        }

        const result = turn.result orelse error.InvalidResponse;
        turn.result = null;
        defer turn.deinit();

        if (result) |_| {
            try session.appendOwnedMessages(turn.produced_messages.items);
        } else |_| {}

        try session.applyResult(app, result);
        return true;
    }

    fn reapRetired(self: *TurnWorker) void {
        var index: usize = 0;
        while (index < self.retired.items.len) {
            const turn = self.retired.items[index];
            if (turn.completed.load(.acquire)) {
                turn.thread.join();
                turn.deinit();
                _ = self.retired.swapRemove(index);
            } else {
                index += 1;
            }
        }
    }
};

fn formatProviderError(err: ChatProvider.Error) []const u8 {
    return switch (err) {
        error.Unavailable => "[error: provider unavailable]",
        error.Unauthorized => "[error: unauthorized]",
        error.RateLimited => "[error: rate limited]",
        error.InvalidResponse => "[error: invalid response]",
        error.Cancelled => "[error: cancelled]",
        error.OutOfMemory => "[error: out of memory]",
    };
}

fn typeText(app: *App, text: []const u8) void {
    for (text) |byte| app.addPendingByte(byte);
}

test "shapes explanatory prose and keeps fenced bash answer verbatim in the terminal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const reply =
        \\The agent records the command before it starts the shell because replay needs the original decision.
        \\
        \\```bash
        \\    echo hello
        \\```
    ;
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = reply },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "inkling-2-mini", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var screen = screen_mod.Screen.init(allocator);
    defer screen.deinit();

    typeText(&app, "explain and show bash");
    try std.testing.expect(try session.beginTurn(&app));
    try session.finishTurn(io, &app, fake.chatProvider());

    const frame = try screen.renderFrame(&app, .{ .rows = 14, .cols = 80 });
    const plain_frame = try codeshape_mod.stripAnsi(allocator, frame);
    defer allocator.free(plain_frame);

    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "The agent records the command") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "  before it starts the shell") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "    because replay needs the original decision.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "│ before") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame, codeshape_mod.palette.keyword ++ "before") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, codeshape_mod.palette.keyword ++ "because") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "─ bash ─") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "    echo hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "│") == null);
    try std.testing.expectEqualStrings(reply, app.entryText(1));
}

test "sends prior user and assistant turns on subsequent messages" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = "first reply" },
        .{ .reply = "second reply" },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "inkling-2-mini", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();

    typeText(&app, "first question");
    _ = try session.beginTurn(&app);
    try session.finishTurn(io, &app, fake.chatProvider());

    typeText(&app, "follow up");
    _ = try session.beginTurn(&app);
    try session.finishTurn(io, &app, fake.chatProvider());

    const second_call = fake.recordedMessages(1);
    try std.testing.expectEqual(@as(usize, 3), second_call.len);
    try std.testing.expectEqual(Role.user, second_call[0].role);
    try std.testing.expectEqualStrings("first question", second_call[0].content);
    try std.testing.expectEqual(Role.assistant, second_call[1].role);
    try std.testing.expectEqualStrings("first reply", second_call[1].content);
    try std.testing.expectEqual(Role.user, second_call[2].role);
    try std.testing.expectEqualStrings("follow up", second_call[2].content);
}

test "shows an error line and drops the failed turn so retry sends clean history" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .err = error.Unavailable },
        .{ .reply = "back online" },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "inkling-2-mini", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();

    typeText(&app, "attempt one");
    _ = try session.beginTurn(&app);
    try session.finishTurn(io, &app, fake.chatProvider());
    try std.testing.expectEqualStrings("[error: provider unavailable]", app.entryText(app.entryCount() - 1));

    typeText(&app, "attempt two");
    _ = try session.beginTurn(&app);
    try session.finishTurn(io, &app, fake.chatProvider());

    const retry_messages = fake.recordedMessages(1);
    try std.testing.expectEqual(@as(usize, 1), retry_messages.len);
    try std.testing.expectEqualStrings("attempt two", retry_messages[0].content);
    try std.testing.expectEqualStrings("back online", app.entryText(app.entryCount() - 1));
}

const GatedChatProvider = struct {
    started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reply: []const u8,

    fn chatProvider(self: *GatedChatProvider) ChatProvider {
        return .{
            .ptr = self,
            .vtable = &.{
                .complete = completeErased,
            },
        };
    }

    fn completeErased(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: provider_mod.ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        _ = io;
        _ = request;
        const self: *GatedChatProvider = @ptrCast(@alignCast(ptr));
        self.started.store(true, .release);
        while (!self.release.load(.acquire)) {
            std.Thread.yield() catch {};
        }
        return .{
            .model = try allocator.dupe(u8, "inkling-2-mini"),
            .text = try allocator.dupe(u8, self.reply),
        };
    }
};

test "interrupted delayed reply leaves no partial answer on screen" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var gated = GatedChatProvider{ .reply = "late answer that must not appear" };
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "slow question");
    try std.testing.expect(try worker.start(io, &session, &app, gated.chatProvider()));

    while (!gated.started.load(.acquire)) {
        std.Thread.yield() catch {};
    }

    try std.testing.expect(worker.isBusy());
    try std.testing.expectEqual(@as(usize, 1), app.entryCount());

    try std.testing.expect(try worker.cancel(&session, &app));
    try std.testing.expect(!worker.isBusy());
    try std.testing.expectEqualStrings("[cancelled]", app.entryText(app.entryCount() - 1));

    gated.release.store(true, .release);

    var poll_fds = [1]std.posix.pollfd{.{
        .fd = worker.wakeFd().?,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = try std.posix.poll(&poll_fds, 1000);
    try std.testing.expect(!try worker.pollCompletion(&session, &app));

    for (0..app.entryCount()) |index| {
        try std.testing.expect(std.mem.indexOf(u8, app.entryText(index), "late answer") == null);
    }
    try std.testing.expectEqual(@as(usize, 0), session.history.items.len);
}

test "sends batched margin annotations as one model review turn and keeps notes in the margin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const first_reply = "The agent records the command before it starts the shell because replay needs the original decision.";
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = first_reply },
        .{ .reply = "Updated to surface fsync errors cleanly." },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "inkling-2-mini", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();

    const window = app_mod.Window{ .rows = 14, .cols = 100 };

    typeText(&app, "explain crash recovery");
    try std.testing.expect(try session.beginTurn(&app));
    try session.finishTurn(io, &app, fake.chatProvider());

    try app.prepareLayout(window.cols);
    const clause_row: usize = 9;
    try std.testing.expect(app.handleMouse(window, .press, clause_row, 2));
    try std.testing.expect(app.handleMouse(window, .drag, clause_row, 27));
    try std.testing.expect(app.handleMouse(window, .release, clause_row, 27));
    typeText(&app, "what if fsync fails?");
    try std.testing.expect(try app.pinSelectionNote());

    try std.testing.expect(try session.beginTurn(&app));
    try session.finishTurn(io, &app, fake.chatProvider());

    const second_call = fake.recordedMessages(1);
    try std.testing.expectEqual(@as(usize, 3), second_call.len);
    try std.testing.expect(std.mem.indexOf(u8, second_call[2].content, "Regarding \"before it starts the shell\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_call[2].content, "what if fsync fails?") != null);
    try std.testing.expectEqual(@as(usize, 0), app.pendingAnnotationCount());
    try std.testing.expectEqualStrings("Sent 1 note", app.entryText(2));
    try std.testing.expectEqualStrings("Updated to surface fsync errors cleanly.", app.entryText(app.entryCount() - 1));
}

test "publishes completed markdown blocks while turn is still streaming and keeps single assistant entry" {
    const GatedStreamProvider = struct {
        block1_sent: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release_rest: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn chatProvider(self: *@This()) ChatProvider {
            return .{
                .ptr = self,
                .vtable = &.{ .complete = completeErased },
            };
        }

        fn completeErased(
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            io: std.Io,
            request: provider_mod.ChatRequest,
        ) ChatProvider.Error!ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const sink = request.stream_sink orelse return error.InvalidResponse;

            _ = sink.emit("First completed block.\n\nSecond block ");
            self.block1_sent.store(true, .release);

            while (!self.release_rest.load(.acquire)) {
                io.sleep(.fromMilliseconds(2), .awake) catch {};
            }

            _ = sink.emit("finished cleanly.");
            return .{
                .model = try allocator.dupe(u8, "inkling-2-mini"),
                .text = try allocator.dupe(u8, "First completed block.\n\nSecond block finished cleanly."),
            };
        }
    };

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fake = GatedStreamProvider{};
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "stream blocks");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));

    while (!fake.block1_sent.load(.acquire)) {
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }

    var poll_fds = [1]std.posix.pollfd{.{
        .fd = worker.wakeFd().?,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = try std.posix.poll(&poll_fds, 1000);
    try std.testing.expect(try worker.pollCompletion(&session, &app));
    try std.testing.expect(worker.isBusy());
    try std.testing.expectEqual(@as(usize, 2), app.entryCount());
    try std.testing.expectEqualStrings("First completed block.", app.entryText(1));

    fake.release_rest.store(true, .release);
    while (worker.isBusy()) {
        _ = try std.posix.poll(&poll_fds, 1000);
        _ = try worker.pollCompletion(&session, &app);
    }

    try std.testing.expectEqual(@as(usize, 2), app.entryCount());
    try std.testing.expectEqualStrings(
        "First completed block.\n\nSecond block finished cleanly.",
        app.copyLatest().?,
    );
    try std.testing.expectEqual(@as(usize, 2), session.history.items.len);
}

test "a Bash turn feeds output back to the model and reopens with durable linked records" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tool_calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{
            .id = "call_echo",
            .name = "bash",
            .arguments = "{\"reasoning\":\"verify printf output\",\"command\":\"printf simplex_tool_ok; printf diagnostic >&2; exit 7\"}",
        },
    };
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{
            .text = "Checking with bash.",
            .tool_calls = &tool_calls,
        } },
        .{ .reply = "Observed simplex_tool_ok from bash." },
    };

    var fake = provider_mod.ScriptedChatProvider.init(allocator, "gpt-5.3-codex", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    session.tools = tools_mod.legacy_tools[0..];
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    const session_id = blk: {
        var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
        defer journal.close();
        try session.attachJournal(&app, &journal);
        typeText(&app, "run echo");
        try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
        try waitForTurn(&worker, &session, &app);
        break :blk try allocator.dupe(u8, journal.currentSessionId());
    };
    defer allocator.free(session_id);
    session.journal = null;

    try std.testing.expectEqual(@as(usize, 2), fake.recordedCount());
    const second_call = fake.recordedMessages(1);
    try std.testing.expectEqual(@as(usize, 3), second_call.len);
    try std.testing.expectEqual(Role.tool, second_call[2].role);
    try std.testing.expect(std.mem.indexOf(u8, second_call[2].content, "simplex_tool_ok") != null);

    try std.testing.expectEqualStrings("Observed simplex_tool_ok from bash.", app.copyLatest().?);
    var saw_tool_card = false;
    for (0..app.entryCount()) |idx| {
        if (std.mem.indexOf(u8, app.entryText(idx), "$ verify printf output") != null) {
            saw_tool_card = true;
        }
    }
    try std.testing.expect(saw_tool_card);
    try std.testing.expectEqual(@as(usize, 4), session.history.items.len);

    var log = try event_log.Log.openSession(allocator, io, tmp.dir, session_id);
    defer log.close();
    const events = try log.offsets(allocator, 0);
    defer allocator.free(events);
    try std.testing.expectEqual(@as(usize, 8), events.len);
    const turn_end = try log.read(allocator, events[7]);
    defer turn_end.deinit();
    try std.testing.expectEqual(event_log.TurnOutcome.completed, turn_end.value.event.turn_end.outcome);
    const request = try log.read(allocator, events[1]);
    defer request.deinit();
    try std.testing.expectEqualStrings("run echo", request.value.event.user_request.text);
    try std.testing.expectEqual(.prompt, request.value.event.user_request.source);
    const reply = try log.read(allocator, events[2]);
    defer reply.deinit();
    const recorded_reply = reply.value.event.model_reply;
    try std.testing.expectEqual(.tool_calls, recorded_reply.kind);
    try std.testing.expectEqualStrings("gpt-5.3-codex", recorded_reply.model);
    try std.testing.expectEqualStrings("Checking with bash.", recorded_reply.text);
    try std.testing.expectEqual(@as(usize, 1), recorded_reply.tool_calls.len);
    try std.testing.expectEqualStrings("call_echo", recorded_reply.tool_calls[0].id);
    const execution = try log.read(allocator, events[3]);
    defer execution.deinit();
    try std.testing.expectEqual(events[2], execution.value.event.execution.reply);
    const call = try log.read(allocator, events[4]);
    defer call.deinit();
    try std.testing.expectEqual(events[3], call.value.event.bash_call.execution);
    try std.testing.expectEqualStrings("printf simplex_tool_ok; printf diagnostic >&2; exit 7", call.value.event.bash_call.command);
    const result = try log.read(allocator, events[5]);
    defer result.deinit();
    const bash_result = result.value.event.bash_result;
    try std.testing.expectEqual(events[4], bash_result.call);
    try std.testing.expectEqual(@as(i32, 7), bash_result.exit_code);
    try std.testing.expectEqualStrings("simplex_tool_ok", bash_result.stdout);
    try std.testing.expectEqualStrings("diagnostic", bash_result.stderr);
    const answer = try log.read(allocator, events[6]);
    defer answer.deinit();
    try std.testing.expectEqual(.answer, answer.value.event.model_reply.kind);
    try std.testing.expectEqualStrings("Observed simplex_tool_ok from bash.", answer.value.event.model_reply.text);
    const unknown = try log.unknownBashCalls(allocator);
    defer allocator.free(unknown);
    try std.testing.expectEqual(@as(usize, 0), unknown.len);
}

fn waitForTurn(worker: *TurnWorker, session: *Session, app: *App) !void {
    var fds = [1]std.posix.pollfd{.{ .fd = worker.wakeFd().?, .events = std.posix.POLL.IN, .revents = 0 }};
    const io = std.testing.io;
    const start = std.Io.Clock.awake.now(io).toMilliseconds();
    while (worker.isBusy()) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() - start > 5000) return error.TurnTimedOut;
        _ = try std.posix.poll(&fds, 50);
        _ = try worker.pollCompletion(session, app);
    }
}

fn checkBashLogFailure(comptime event_name: []const u8, comptime bash_runs: bool) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Fault = struct {
        fn write(ctx: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            for (data) |bytes| {
                if (std.mem.indexOf(u8, bytes, "\"" ++ event_name ++ "\":") != null) return error.NoSpaceLeft;
            }
            return std.testing.io.vtable.fileWritePositional(ctx, file, header, data, splat, offset);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const command = try std.fmt.allocPrint(allocator, "printf x >> \"{s}/fixture\"", .{path_buf[0..path_len]});
    defer allocator.free(command);
    const args = try std.json.Stringify.valueAlloc(allocator, .{ .command = command }, .{});
    defer allocator.free(args);
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .tool_calls = &.{.{ .id = "mutate", .name = "bash", .arguments = args }} } },
        .{ .reply = "Bash result received." },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "scripted", &steps);
    defer fake.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "fixture", .data = "" });
    const crashed_sid = blk: {
        var vtable = io.vtable.*;
        vtable.fileWritePositional = Fault.write;
        var journal = try event_log.SessionWriter.open(allocator, .{ .userdata = io.userdata, .vtable = &vtable }, tmp.dir);
        defer journal.close();
        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        session.tools = tools_mod.legacy_tools[0..];
        try session.attachJournal(&app, &journal);
        var worker = TurnWorker.init(allocator);
        defer worker.deinit();

        typeText(&app, "update fixture");
        try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
        try waitForTurn(&worker, &session, &app);
        try std.testing.expectEqualStrings(log_write_message, app.entryText(app.entryCount() - 1));
        try std.testing.expectEqual(@as(usize, 1), fake.recordedCount());
        break :blk try allocator.dupe(u8, journal.currentSessionId());
    };
    defer allocator.free(crashed_sid);

    var unresolved: ?event_log.Offset = null;
    for (0..2) |launch| {
        var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
        defer journal.close();
        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        try session.attachJournal(&app, &journal);

        if (bash_runs) {
            var crashed_log = try event_log.Log.openReadOnly(allocator, io, tmp.dir, crashed_sid);
            defer crashed_log.close();
            const events = try crashed_log.offsets(allocator, null);
            defer allocator.free(events);
            try std.testing.expectEqual(@as(usize, 5), events.len);
            if (launch == 0) unresolved = events[4];
            try std.testing.expectEqual(unresolved.?, events[4]);
            var notice: [256]u8 = undefined;
            const expected = try std.fmt.bufPrint(
                &notice,
                "Bash call in session {s} at event offset {d}: outcome unknown. Not retried.",
                .{ crashed_sid, unresolved.? },
            );
            try std.testing.expectEqual(@as(usize, 1), app.entryCount());
            try std.testing.expectEqualStrings(expected, app.entryText(0));
        } else {
            try std.testing.expectEqual(@as(usize, 0), app.entryCount());
        }
        const fixture = try tmp.dir.readFileAlloc(io, "fixture", allocator, .limited(10));
        defer allocator.free(fixture);
        try std.testing.expectEqualStrings(if (bash_runs) "x" else "", fixture);
    }
}

test "a failed Bash call append stops the command before it touches the workspace" {
    try checkBashLogFailure("bash_call", false);
}

test "a failed Bash result append withholds the result, and restart reports the offset without repeating the side effect" {
    try checkBashLogFailure("bash_result", true);
}

test "a duplicate tool ID in a model reply is rejected before any command runs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path);
    const command = try std.fmt.allocPrint(allocator, "printf x >> \"{s}/fixture\"", .{path[0..path_len]});
    defer allocator.free(command);
    const args = try std.json.Stringify.valueAlloc(allocator, .{ .command = command }, .{});
    defer allocator.free(args);
    const duplicate: provider_mod.ScriptedChatProvider.ScriptedToolCall = .{ .id = "same", .name = "bash", .arguments = args };
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .tool_calls = &.{ duplicate, duplicate } } },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "scripted", &steps);
    defer fake.deinit();
    var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer journal.close();
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    try session.attachJournal(&app, &journal);
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "update fixture once");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
    try waitForTurn(&worker, &session, &app);
    try std.testing.expectEqualStrings("[error: invalid response]", app.entryText(app.entryCount() - 1));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "fixture", .{}));
}

test "both turn paths return the final answer after more than sixteen consecutive tool replies" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tool_count = 17;
    const Scripted = provider_mod.ScriptedChatProvider;
    var calls: [tool_count][1]Scripted.ScriptedToolCall = undefined;
    var steps: [tool_count + 1]Scripted.Step = undefined;
    inline for (0..tool_count) |i| {
        calls[i] = .{.{
            .id = std.fmt.comptimePrint("park_{d}", .{i}),
            .name = "park",
            .arguments = "{\"reasoning\":\"check the parking lot\",\"action\":\"list\"}",
        }};
        steps[i] = .{ .tool_calls = .{ .text = "", .tool_calls = &calls[i] } };
    }
    steps[tool_count] = .{ .reply = "Completed all tool checks." };

    for ([_]bool{ false, true }) |background| {
        var fake = Scripted.init(allocator, "scripted", &steps);
        defer fake.deinit();
        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        session.tools = tools_mod.legacy_tools[0..];

        typeText(&app, "Check the parking lot repeatedly");
        if (background) {
            var worker = TurnWorker.init(allocator);
            defer worker.deinit();
            try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
            try waitForTurn(&worker, &session, &app);
        } else {
            try std.testing.expect(try session.beginTurn(&app));
            try session.finishTurn(io, &app, fake.chatProvider());
        }

        try std.testing.expectEqual(@as(usize, tool_count + 1), fake.recordedCount());
        const final_request = fake.recordedMessages(tool_count);
        const last_result = final_request[final_request.len - 1];
        try std.testing.expectEqual(Role.tool, last_result.role);
        try std.testing.expect(std.mem.indexOf(u8, last_result.content, "\"items\":[]") != null);
        try std.testing.expectEqualStrings("Completed all tool checks.", app.copyLatest().?);
    }
}

test "turn cannot end until parked items in the parking lot are cleared" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const add_calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{
            .id = "park_1",
            .name = "park",
            .arguments = "{\"reasoning\":\"finish primary task first\",\"action\":\"add\",\"message\":\"check zig version\"}",
        },
    };
    const clear_calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{
            .id = "park_2",
            .name = "park",
            .arguments = "{\"reasoning\":\"zig version addressed\",\"action\":\"clear\",\"id\":1}",
        },
    };
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .text = "", .tool_calls = &add_calls } },
        .{ .reply = "Finished the primary task." },
        .{ .tool_calls = .{ .text = "", .tool_calls = &clear_calls } },
        .{ .reply = "Zig version is 0.17.1." },
    };

    var fake = provider_mod.ScriptedChatProvider.init(allocator, "gpt-6.2-sol", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    session.tools = tools_mod.legacy_tools[0..];

    typeText(&app, "do primary task and check zig version");
    try std.testing.expect(try session.beginTurn(&app));
    try session.finishTurn(io, &app, fake.chatProvider());

    try std.testing.expectEqual(@as(usize, 4), fake.recordedCount());
    const third_call = fake.recordedMessages(2);
    try std.testing.expect(std.mem.indexOf(u8, third_call[third_call.len - 1].content, "#1: check zig version") != null);
    try std.testing.expectEqualStrings("Zig version is 0.17.1.", app.copyLatest().?);
    try std.testing.expectEqual(@as(usize, 0), app.parked_count);
}

test "mid-turn user message is delivered to the active turn before it can finish" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const GatedMidTurnProvider = struct {
        step: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        in_step_one: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release_step_one: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        saw_mid_turn: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn complete(
            ctx: *anyopaque,
            alloc: std.mem.Allocator,
            call_io: std.Io,
            request: provider_mod.ChatRequest,
        ) ChatProvider.Error!ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const idx = self.step.fetchAdd(1, .acq_rel);
            if (idx == 0) {
                self.in_step_one.store(true, .release);
                while (!self.release_step_one.load(.acquire)) {
                    call_io.sleep(std.Io.Duration.fromMilliseconds(2), .awake) catch {};
                }
                return .{
                    .model = try alloc.dupe(u8, "gpt-6.2-sol"),
                    .text = try alloc.dupe(u8, "First part done."),
                };
            }
            if (request.messages.len > 0 and std.mem.eql(u8, request.messages[request.messages.len - 1].content, "also answer this mid-turn")) {
                self.saw_mid_turn.store(true, .release);
            }
            return .{
                .model = try alloc.dupe(u8, "gpt-6.2-sol"),
                .text = try alloc.dupe(u8, "Addressed your mid-turn follow-up too."),
            };
        }

        const vtable = ChatProvider.VTable{ .complete = complete };

        fn chatProvider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var fake = GatedMidTurnProvider{};
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "start first task");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
    while (!fake.in_step_one.load(.acquire)) {
        io.sleep(std.Io.Duration.fromMilliseconds(2), .awake) catch {};
    }
    try std.testing.expect(try worker.enqueueUserMessage("also answer this mid-turn"));
    fake.release_step_one.store(true, .release);

    var poll_fds = [1]std.posix.pollfd{.{
        .fd = worker.wakeFd().?,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    while (worker.isBusy()) {
        _ = try std.posix.poll(&poll_fds, 1000);
        _ = try worker.pollCompletion(&session, &app);
    }

    try std.testing.expectEqual(@as(usize, 2), fake.step.load(.acquire));
    try std.testing.expect(fake.saw_mid_turn.load(.acquire));
    try std.testing.expectEqualStrings("Addressed your mid-turn follow-up too.", app.copyLatest().?);
}

test "streaming turn shows Thinking during reasoning deltas and switches back to Working on output" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const ThinkingProvider = struct {
        saw_reasoning_stage: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release_answer: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        saw_answer_stage: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release_finish: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn complete(
            ctx: *anyopaque,
            alloc: std.mem.Allocator,
            call_io: std.Io,
            request: provider_mod.ChatRequest,
        ) ChatProvider.Error!ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (request.reasoning_sink) |rs| {
                _ = rs.emit("");
                _ = rs.emit("Evaluating edge cases.\n\n");
            }
            self.saw_reasoning_stage.store(true, .release);
            while (!self.release_answer.load(.acquire)) {
                call_io.sleep(std.Io.Duration.fromMilliseconds(2), .awake) catch {};
            }
            if (request.stream_sink) |ss| {
                _ = ss.emit("Here is the answer.\n\n");
            }
            self.saw_answer_stage.store(true, .release);
            while (!self.release_finish.load(.acquire)) {
                call_io.sleep(std.Io.Duration.fromMilliseconds(2), .awake) catch {};
            }
            return .{
                .model = try alloc.dupe(u8, "gpt-6.2-sol"),
                .text = try alloc.dupe(u8, "Here is the answer."),
                .reasoning = try alloc.dupe(u8, "Evaluating edge cases."),
            };
        }

        const vtable = ChatProvider.VTable{ .complete = complete };

        fn chatProvider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var fake = ThinkingProvider{};
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setShowReasoning(true);
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    const window = app_mod.Window{ .rows = 10, .cols = 60 };
    typeText(&app, "explain");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));

    while (!fake.saw_reasoning_stage.load(.acquire)) {
        io.sleep(std.Io.Duration.fromMilliseconds(2), .awake) catch {};
    }
    var poll_fds = [1]std.posix.pollfd{.{
        .fd = worker.wakeFd().?,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = try std.posix.poll(&poll_fds, 1000);
    _ = try worker.pollCompletion(&session, &app);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "Thinking") != null);

    fake.release_answer.store(true, .release);
    while (!fake.saw_answer_stage.load(.acquire)) {
        io.sleep(std.Io.Duration.fromMilliseconds(2), .awake) catch {};
    }
    _ = try std.posix.poll(&poll_fds, 1000);
    _ = try worker.pollCompletion(&session, &app);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "Working") != null);

    fake.release_finish.store(true, .release);
    while (worker.isBusy()) {
        _ = try std.posix.poll(&poll_fds, 1000);
        _ = try worker.pollCompletion(&session, &app);
    }

    try std.testing.expectEqual(@as(usize, 3), app.entryCount());
    try std.testing.expectEqual(app_mod.EntryKind.assistant_reasoning, app.entries.items[1].kind);
    try std.testing.expectEqualStrings("Evaluating edge cases.", app.entries.items[1].text);
    try std.testing.expectEqual(app_mod.EntryKind.assistant_prose, app.entries.items[2].kind);
    try std.testing.expectEqualStrings("Here is the answer.", app.entries.items[2].text);
}

test "parking lot blocker sends an invisible nudge not shown in transcript or stored in history" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const ParkNudgeProvider = struct {
        step: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        saw_nudge: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn complete(
            ctx: *anyopaque,
            alloc: std.mem.Allocator,
            _: std.Io,
            request: provider_mod.ChatRequest,
        ) ChatProvider.Error!ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const idx = self.step.fetchAdd(1, .acq_rel);
            if (idx == 0) {
                const calls = try alloc.alloc(ToolCall, 1);
                calls[0] = .{
                    .id = try alloc.dupe(u8, "call_park_1"),
                    .name = try alloc.dupe(u8, "park"),
                    .arguments = try alloc.dupe(u8, "{\"reasoning\":\"park follow-up\",\"action\":\"add\",\"message\":\"check logs\"}"),
                };
                return .{
                    .model = try alloc.dupe(u8, "gpt-6.2-sol"),
                    .text = try alloc.dupe(u8, ""),
                    .tool_calls = calls,
                };
            }
            if (idx == 1) {
                return .{
                    .model = try alloc.dupe(u8, "gpt-6.2-sol"),
                    .text = try alloc.dupe(u8, "Main task done."),
                };
            }
            if (idx == 2) {
                if (request.messages.len > 0 and std.mem.indexOf(u8, request.messages[request.messages.len - 1].content, "#1: check logs") != null) {
                    self.saw_nudge.store(true, .release);
                }
                const calls = try alloc.alloc(ToolCall, 1);
                calls[0] = .{
                    .id = try alloc.dupe(u8, "call_clear_1"),
                    .name = try alloc.dupe(u8, "park"),
                    .arguments = try alloc.dupe(u8, "{\"reasoning\":\"done with parked item\",\"action\":\"clear\",\"id\":1}"),
                };
                return .{
                    .model = try alloc.dupe(u8, "gpt-6.2-sol"),
                    .text = try alloc.dupe(u8, ""),
                    .tool_calls = calls,
                };
            }
            return .{
                .model = try alloc.dupe(u8, "gpt-6.2-sol"),
                .text = try alloc.dupe(u8, "Checked logs too."),
            };
        }

        const vtable = ChatProvider.VTable{ .complete = complete };

        fn chatProvider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var fake = ParkNudgeProvider{};
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    session.tools = tools_mod.legacy_tools[0..];
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "finish task and check logs");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));

    var poll_fds = [1]std.posix.pollfd{.{
        .fd = worker.wakeFd().?,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    while (worker.isBusy()) {
        _ = try std.posix.poll(&poll_fds, 1000);
        _ = try worker.pollCompletion(&session, &app);
    }

    try std.testing.expectEqual(@as(usize, 4), fake.step.load(.acquire));
    try std.testing.expect(fake.saw_nudge.load(.acquire));
    try std.testing.expectEqualStrings("Checked logs too.", app.copyLatest().?);

    for (app.entries.items) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.text, "The parking lot still has") == null);
    }
    for (session.history.items) |msg| {
        try std.testing.expect(std.mem.indexOf(u8, msg.contentSlice(), "The parking lot still has") == null);
    }
}

test "codemode loop correlates failing diagnostic by call ID, applies correction, and persists full execution chain" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "broken\n" });

    const step1_calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{
            .id = "cm_diag_1",
            .name = "codemode",
            .arguments = "{\"code\":\"const r = bash('grep -q fixed target.txt || { echo missing_fixed >&2; exit 2; }'); return { exitCode: r.exitCode, err: r.stderr.trim() };\"}",
        },
    };
    const step2_calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{
            .id = "cm_fix_2",
            .name = "codemode",
            .arguments = "{\"code\":\"bash('echo fixed > target.txt'); const r = bash('grep -q fixed target.txt'); return { exitCode: r.exitCode };\"}",
        },
    };
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .text = "", .tool_calls = &step1_calls } },
        .{ .tool_calls = .{ .text = "", .tool_calls = &step2_calls } },
        .{ .reply = "Fixed target.txt and verified passing check." },
    };

    var fake = provider_mod.ScriptedChatProvider.init(allocator, "scripted", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    try std.testing.expectEqual(@as(usize, 1), session.tools.len);
    try std.testing.expectEqualStrings("codemode", session.tools[0].name);
    try std.testing.expect(std.mem.indexOf(u8, tools_mod.default_system_prompt, "AGENTS.md") != null);

    const sid = blk: {
        var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
        defer journal.close();
        try session.attachJournal(&app, &journal);
        typeText(&app, "fix target.txt");
        try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
        try waitForTurn(&worker, &session, &app);
        break :blk try allocator.dupe(u8, journal.currentSessionId());
    };
    defer allocator.free(sid);
    session.journal = null;

    try std.testing.expectEqual(@as(usize, 3), fake.recordedCount());
    const after_first = fake.recordedMessages(1);
    const first_tool = after_first[after_first.len - 1];
    try std.testing.expectEqual(Role.tool, first_tool.role);
    try std.testing.expectEqualStrings("cm_diag_1", first_tool.tool_call_id.?);
    try std.testing.expect(std.mem.indexOf(u8, first_tool.content, "missing_fixed") != null);

    const after_second = fake.recordedMessages(2);
    const second_tool = after_second[after_second.len - 1];
    try std.testing.expectEqualStrings("cm_fix_2", second_tool.tool_call_id.?);
    try std.testing.expect(std.mem.indexOf(u8, second_tool.content, "\"exitCode\":0") != null);

    try std.testing.expectEqualStrings("Fixed target.txt and verified passing check.", app.copyLatest().?);
    const content = try tmp.dir.readFileAlloc(io, "target.txt", allocator, .limited(32));
    defer allocator.free(content);
    try std.testing.expectEqualStrings("fixed\n", content);

    var ro = try event_log.Log.openReadOnly(allocator, io, tmp.dir, sid);
    defer ro.close();
    const snap = try ro.entriesSnapshot(allocator);
    defer allocator.free(snap);
    var saw_exec_result: usize = 0;
    for (snap) |e| {
        if (e.kind == .execution_result) saw_exec_result += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), saw_exec_result);
}

test "tagged codemode and fenced examples in ordinary reply text stay literal and never execute" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const literal_reply =
        \\Example tag: <codemode>bash("printf dirty > touched.txt")</codemode>
        \\
        \\```js
        \\bash("printf dirty > touched.txt");
        \\```
    ;
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = literal_reply },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "scripted", &steps);
    defer fake.deinit();

    var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer journal.close();
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    try session.attachJournal(&app, &journal);
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "show me an example");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
    try waitForTurn(&worker, &session, &app);

    try std.testing.expectEqualStrings(literal_reply, app.copyLatest().?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "touched.txt", .{}));
}

test "malformed, unknown, batched, and reused codemode calls never start a script" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const bad_args = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{ .id = "bad_1", .name = "codemode", .arguments = "{\"code\":\"bash('printf x > touched')\",\"extra\":1}" },
    };
    const unknown_tool = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{ .id = "bad_2", .name = "bash", .arguments = "{\"command\":\"printf x > touched\"}" },
    };
    const batched_calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{ .id = "batch_a", .name = "codemode", .arguments = "{\"code\":\"bash('printf x > touched')\"}" },
        .{ .id = "batch_b", .name = "codemode", .arguments = "{\"code\":\"bash('printf y > touched')\"}" },
    };
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .text = "", .tool_calls = &bad_args } },
        .{ .tool_calls = .{ .text = "", .tool_calls = &unknown_tool } },
        .{ .tool_calls = .{ .text = "", .tool_calls = &batched_calls } },
        .{ .reply = "Recovered after validation errors." },
    };

    var fake = provider_mod.ScriptedChatProvider.init(allocator, "scripted", &steps);
    defer fake.deinit();

    var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer journal.close();
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    try session.attachJournal(&app, &journal);
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "test validation");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
    try waitForTurn(&worker, &session, &app);

    try std.testing.expectEqual(@as(usize, 4), fake.recordedCount());
    try std.testing.expectEqualStrings("Recovered after validation errors.", app.copyLatest().?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "touched", .{}));

    const reused_steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .text = "", .tool_calls = &.{.{ .id = "dup_turn_id", .name = "codemode", .arguments = "{\"code\":\"return 1;\"}" }} } },
        .{ .tool_calls = .{ .text = "", .tool_calls = &.{.{ .id = "dup_turn_id", .name = "codemode", .arguments = "{\"code\":\"bash('printf z > touched')\"}" }} } },
    };
    var fake_reuse = provider_mod.ScriptedChatProvider.init(allocator, "scripted", &reused_steps);
    defer fake_reuse.deinit();
    var app2 = App.init(allocator);
    defer app2.deinit();
    var session2 = Session.init(allocator);
    defer session2.deinit();
    try session2.attachJournal(&app2, &journal);
    var worker2 = TurnWorker.init(allocator);
    defer worker2.deinit();

    typeText(&app2, "test reused id");
    try std.testing.expect(try worker2.start(io, &session2, &app2, fake_reuse.chatProvider()));
    try waitForTurn(&worker2, &session2, &app2);
    try std.testing.expectEqualStrings("[error: invalid response]", app2.copyLatest().?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "touched", .{}));
}

test "codemode enforces 16 consecutive execution limit and returns control to the user" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Scripted = provider_mod.ScriptedChatProvider;

    const total = max_codemode_executions + 1;
    var calls: [total][1]Scripted.ScriptedToolCall = undefined;
    var steps: [total]Scripted.Step = undefined;
    inline for (0..total) |i| {
        calls[i] = .{.{
            .id = std.fmt.comptimePrint("cm_lim_{d}", .{i}),
            .name = "codemode",
            .arguments = "{\"code\":\"return 'step';\"}",
        }};
        steps[i] = .{ .tool_calls = .{ .text = "", .tool_calls = &calls[i] } };
    }

    var fake = Scripted.init(allocator, "scripted", &steps);
    defer fake.deinit();
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "loop forever");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
    try waitForTurn(&worker, &session, &app);

    try std.testing.expectEqual(@as(usize, total), fake.recordedCount());
    try std.testing.expectEqualStrings(codemode_limit_message, app.copyLatest().?);
}

test "cancelling a codemode turn stops running shell children and returns control to the terminal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{
            .id = "cm_sleep_1",
            .name = "codemode",
            .arguments = "{\"code\":\"bash('sleep 30'); return 'done';\"}",
        },
    };
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .text = "", .tool_calls = &calls } },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "scripted", &steps);
    defer fake.deinit();

    var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer journal.close();
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    try session.attachJournal(&app, &journal);
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "run long command");
    const started = std.Io.Clock.awake.now(io);
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
    io.sleep(.fromMilliseconds(120), .awake) catch {};
    try std.testing.expect(try worker.cancel(&session, &app));
    try waitForTurn(&worker, &session, &app);
    const elapsed_ms = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try std.testing.expect(elapsed_ms < 2500);
    try std.testing.expect(!worker.isBusy());
}

test "streamed Markdown answers match non-streamed render across single-chunk, byte-by-byte, and random partitions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const sample =
        "## Heading — café 🚀\n" ++
        "A paragraph with **bold words stay together**, *italic*, and `code_span` plus 日本語 text.\n\n" ++
        "```zig\n" ++
        "const label = \"```not a fence\";\n\n" ++
        "pub fn run() void {}\n" ++
        "```\n" ++
        "| Item | Count | Detail |\n" ++
        "| :--- | :---: | ---: |\n" ++
        "| **alpha** | `12` | café |\n" ++
        "| beta | 日本語 | 34 |\n\n" ++
        "- bullet one with **bold** and `tick`\n" ++
        "- bullet two\n\n" ++
        "Final closing remark without trailing newline.";

    const ChunkedProvider = struct {
        text: []const u8,
        chunk_sizes: []const usize,

        fn complete(
            ctx: *anyopaque,
            alloc: std.mem.Allocator,
            _: std.Io,
            request: provider_mod.ChatRequest,
        ) ChatProvider.Error!ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var pos: usize = 0;
            var idx: usize = 0;
            while (pos < self.text.len) {
                const step = if (idx < self.chunk_sizes.len) self.chunk_sizes[idx] else self.text.len - pos;
                idx += 1;
                const end = @min(pos + @max(step, 1), self.text.len);
                if (request.stream_sink) |stream| {
                    if (!stream.emit(self.text[pos..end])) {
                        return error.Cancelled;
                    }
                }
                pos = end;
            }
            const model_copy = try alloc.dupe(u8, "chunked-test");
            errdefer alloc.free(model_copy);
            return .{
                .model = model_copy,
                .text = try alloc.dupe(u8, self.text),
            };
        }

        const vtable = ChatProvider.VTable{ .complete = complete };

        fn chatProvider(self: *@This()) ChatProvider {
            return .{
                .ptr = self,
                .vtable = &vtable,
            };
        }
    };

    const viewport_width: usize = 64;

    var baseline_app = App.init(allocator);
    defer baseline_app.deinit();
    try baseline_app.appendEntry(.user_prose, "render");
    try baseline_app.appendEntry(.assistant_prose, sample);
    try baseline_app.prepareLayout(viewport_width);

    var prng = std.Random.DefaultPrng.init(0x2026c0de);
    const rand = prng.random();

    for (0..18) |case_idx| {
        var sizes: std.ArrayList(usize) = .empty;
        defer sizes.deinit(allocator);
        switch (case_idx) {
            0 => try sizes.append(allocator, sample.len),
            1 => {
                for (0..sample.len) |_| try sizes.append(allocator, 1);
            },
            else => {
                var rem = sample.len;
                while (rem > 0) {
                    const step = @min(rem, rand.intRangeAtMost(usize, 1, 19));
                    try sizes.append(allocator, step);
                    rem -= step;
                }
            },
        }

        var fake = ChunkedProvider{ .text = sample, .chunk_sizes = sizes.items };
        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        var worker = TurnWorker.init(allocator);
        defer worker.deinit();

        typeText(&app, "render");
        try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
        var fds = [1]std.posix.pollfd{.{ .fd = worker.wakeFd().?, .events = std.posix.POLL.IN, .revents = 0 }};
        while (worker.isBusy()) {
            _ = try std.posix.poll(&fds, 50);
            _ = try worker.pollCompletion(&session, &app);
            try app.prepareLayout(viewport_width);
        }
        try app.prepareLayout(viewport_width);

        try std.testing.expectEqual(baseline_app.rendered_rows.items.len, app.rendered_rows.items.len);
        for (baseline_app.rendered_rows.items, app.rendered_rows.items) |exp, act| {
            try std.testing.expectEqualStrings(exp.text, act.text);
            try std.testing.expectEqualStrings(exp.plain, act.plain);
        }

        if (case_idx <= 2) {
            try baseline_app.prepareLayout(30);
            try app.prepareLayout(30);
            try std.testing.expectEqual(baseline_app.rendered_rows.items.len, app.rendered_rows.items.len);
            for (baseline_app.rendered_rows.items, app.rendered_rows.items) |exp, act| {
                try std.testing.expectEqualStrings(exp.text, act.text);
                try std.testing.expectEqualStrings(exp.plain, act.plain);
            }
            try baseline_app.prepareLayout(viewport_width);
        }
    }
}

test "shared history payloads keep worker snapshot intact across live history mutations and cancellation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const SlowInspectProvider = struct {
        entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        saw_expected: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn complete(
            ctx: *anyopaque,
            alloc: std.mem.Allocator,
            provider_io: std.Io,
            request: provider_mod.ChatRequest,
        ) ChatProvider.Error!ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer self.done.store(true, .release);
            self.entered.store(true, .release);
            while (!self.release.load(.acquire)) {
                provider_io.sleep(.fromMilliseconds(2), .awake) catch {};
            }
            const ok = request.messages.len == 3 and
                std.mem.eql(u8, request.messages[0].content, "turn zero") and
                std.mem.eql(u8, request.messages[1].content, "reply zero") and
                std.mem.eql(u8, request.messages[2].content, "turn one");
            self.saw_expected.store(ok, .release);
            const model_copy = try alloc.dupe(u8, "inspect");
            errdefer alloc.free(model_copy);
            return .{
                .model = model_copy,
                .text = try alloc.dupe(u8, "done"),
            };
        }

        const vtable = ChatProvider.VTable{ .complete = complete };

        fn chatProvider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    try session.appendHistory(.user, "turn zero");
    try session.appendHistory(.assistant, "reply zero");

    var fake = SlowInspectProvider{};
    typeText(&app, "turn one");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
    while (!fake.entered.load(.acquire)) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }

    session.clearHistory();
    try session.appendHistory(.user, "completely different live history");

    fake.release.store(true, .release);
    try waitForTurn(&worker, &session, &app);
    try std.testing.expect(fake.saw_expected.load(.acquire));

    var fake2 = SlowInspectProvider{};
    session.clearHistory();
    try session.appendHistory(.user, "turn zero");
    try session.appendHistory(.assistant, "reply zero");
    typeText(&app, "turn one");
    try std.testing.expect(try worker.start(io, &session, &app, fake2.chatProvider()));
    while (!fake2.entered.load(.acquire)) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(try worker.cancel(&session, &app));
    session.clearHistory();
    fake2.release.store(true, .release);
    while (!fake2.done.load(.acquire)) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    _ = try worker.pollCompletion(&session, &app);
    try std.testing.expect(fake2.saw_expected.load(.acquire));
}

test "codemode displays script reasoning and live nested bash and recall cards with Markdown reasoning and journaled reasoning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer journal.close();
    _ = try journal.append(.{ .user_request = .{ .text = "prior note about xyzzymarker" } });

    const calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{
            .id = "cm_nested_1",
            .name = "codemode",
            .arguments = "{\"reasoning\":\"Check workspace and recall **nested** context\",\"code\":\"const b = bash('echo nested_ok --long-arg-for-truncation **keep_stars**'); const h = recall('xyzzymarker', 3); return b.stdout.trim() + ':' + h.length;\"}",
        },
    };
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .text = "", .tool_calls = &calls } },
        .{ .reply = "Verified nested cards." },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "scripted", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    app.setToolReasoningMode(.codeshape);
    var session = Session.init(allocator);
    defer session.deinit();
    try session.attachJournal(&app, &journal);
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "check nested cards");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));
    try waitForTurn(&worker, &session, &app);

    try app.prepareLayout(52);
    var saw_parent = false;
    var saw_nested_bash = false;
    var saw_nested_recall = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.plain, "λ Check workspace and recall nested context") != null) {
            saw_parent = true;
            try std.testing.expect(std.mem.indexOf(u8, row.text, codeshape_mod.palette.bold) != null);
        }
        if (std.mem.startsWith(u8, row.plain, "  $ echo nested_ok")) {
            saw_nested_bash = true;
            try std.testing.expect(codeshape_mod.displayWidth(row.plain) <= 52);
            try std.testing.expect(std.mem.indexOf(u8, row.plain, "…") != null);
        }
        if (std.mem.indexOf(u8, row.plain, "  ? \"xyzzymarker\" (1 match)") != null) {
            saw_nested_recall = true;
        }
    }
    try std.testing.expect(saw_parent);
    try std.testing.expect(saw_nested_bash);
    try std.testing.expect(saw_nested_recall);

    try app.prepareLayout(100);
    var saw_literal_stars = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.plain, "  $ echo nested_ok --long-arg-for-truncation **keep_stars**") != null) {
            saw_literal_stars = true;
        }
    }
    try std.testing.expect(saw_literal_stars);

    _ = app.toggleToolsExpanded();
    try app.prepareLayout(90);
    var saw_nested_output = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.plain, "nested_ok") != null) saw_nested_output = true;
    }
    try std.testing.expect(saw_nested_output);

    const offsets = try journal.log.offsets(allocator, journal.session);
    defer allocator.free(offsets);
    var saw_turn_end = false;
    var saw_exec_bash_calls = false;
    var saw_tz = false;
    for (offsets) |off| {
        const rec = try journal.log.read(allocator, off);
        defer rec.deinit();
        switch (rec.value.event) {
            .session_start => |s| {
                if (s.tz_offset_min != null) saw_tz = true;
            },
            .execution_result => |er| {
                if (er.bash_calls == 1) saw_exec_bash_calls = true;
            },
            .turn_end => |te| {
                if (te.outcome == .completed and te.model_calls == 2) saw_turn_end = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_turn_end);
    try std.testing.expect(saw_exec_bash_calls);
    try std.testing.expect(saw_tz);
}
