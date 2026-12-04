const std = @import("std");
const app_mod = @import("app.zig");
const block_stream = @import("block_stream.zig");
const codeshape_mod = @import("codeshape.zig");
const provider_mod = @import("provider.zig");
const screen_mod = @import("screen.zig");
const tools_mod = @import("tools.zig");
const wake_pipe_mod = @import("wake_pipe.zig");

const App = app_mod.App;
const ChatProvider = provider_mod.ChatProvider;
const ChatResponse = provider_mod.ChatResponse;
const Message = provider_mod.Message;
const Role = provider_mod.Role;
const ToolCall = provider_mod.ToolCall;
const ToolDefinition = provider_mod.ToolDefinition;
const WakePipe = wake_pipe_mod.WakePipe;

const max_tool_steps: usize = 16;

const OwnedMessage = struct {
    role: Role,
    content: []u8,
    tool_calls: []ToolCall = &.{},
    tool_call_id: ?[]u8 = null,
    tool_name: ?[]u8 = null,

    fn deinit(self: OwnedMessage, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
        provider_mod.freeToolCalls(allocator, self.tool_calls);
        if (self.tool_call_id) |id| allocator.free(id);
        if (self.tool_name) |name| allocator.free(name);
    }

    fn clone(self: OwnedMessage, allocator: std.mem.Allocator) error{OutOfMemory}!OwnedMessage {
        const content = try allocator.dupe(u8, self.content);
        errdefer allocator.free(content);
        const tool_calls = try provider_mod.cloneToolCalls(allocator, self.tool_calls);
        errdefer provider_mod.freeToolCalls(allocator, tool_calls);
        const tool_call_id = if (self.tool_call_id) |id| try allocator.dupe(u8, id) else null;
        errdefer if (tool_call_id) |id| allocator.free(id);
        const tool_name = if (self.tool_name) |name| try allocator.dupe(u8, name) else null;
        return .{
            .role = self.role,
            .content = content,
            .tool_calls = tool_calls,
            .tool_call_id = tool_call_id,
            .tool_name = tool_name,
        };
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
            .content = item.content,
            .tool_calls = item.tool_calls,
            .tool_call_id = item.tool_call_id,
            .tool_name = item.tool_name,
        };
    }
    return slice;
}

const UiUpdate = union(enum) {
    stream_prefix: []u8,
    finish_stream: []u8,
    tool_started: tools_mod.ToolCard,
    tool_finished: tools_mod.ToolCard,
    parked_count: usize,

    fn deinit(self: UiUpdate, allocator: std.mem.Allocator) void {
        switch (self) {
            .stream_prefix, .finish_stream => |text| allocator.free(text),
            .tool_started, .tool_finished => |card| card.deinit(allocator),
            .parked_count => {},
        }
    }
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    history: std.ArrayList(OwnedMessage) = .empty,
    tools: []const ToolDefinition = tools_mod.default_tools[0..],
    system_prompt: ?[]const u8 = null,
    reasoning_effort: ?provider_mod.ReasoningEffort = null,
    streaming_entry_index: ?usize = null,
    active_tool_entry_index: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) Session {
        return .{ .allocator = allocator };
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
        self.streaming_entry_index = null;
        self.active_tool_entry_index = null;
    }

    pub fn beginTurn(self: *Session, app: *App) error{OutOfMemory}!bool {
        self.streaming_entry_index = null;
        self.active_tool_entry_index = null;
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

        var step: usize = 0;
        while (step < max_tool_steps) : (step += 1) {
            const messages = try toWireMessages(self.allocator, self.system_prompt, working.items);
            defer self.allocator.free(messages);

            const result = provider.complete(self.allocator, io, .{
                .messages = messages,
                .tools = self.tools,
                .reasoning_effort = self.reasoning_effort,
            });
            const response = result catch |err| {
                try self.applyResult(app, err);
                return;
            };

            if (response.tool_calls.len == 0) {
                if (parking_lot.count() > 0) {
                    defer response.deinit(self.allocator);
                    if (std.mem.trim(u8, response.text, " \t\r\n").len > 0) {
                        try app.appendEntry(.assistant_prose, response.text);
                        try self.appendHistory(.assistant, response.text);
                        try working.append(self.allocator, .{
                            .role = .assistant,
                            .content = try self.allocator.dupe(u8, response.text),
                        });
                    }
                    const reminder = try parking_lot.formatUnfinishedPrompt(self.allocator);
                    try working.append(self.allocator, .{
                        .role = .user,
                        .content = reminder,
                    });
                    continue;
                }
                try self.applyResult(app, response);
                return;
            }
            defer response.deinit(self.allocator);

            if (std.mem.trim(u8, response.text, " \t\r\n").len > 0) {
                try app.appendEntry(.assistant_prose, response.text);
            }
            try self.appendAssistantToolCalls(response.text, response.tool_calls);
            try working.append(self.allocator, .{
                .role = .assistant,
                .content = try self.allocator.dupe(u8, response.text),
                .tool_calls = try provider_mod.cloneToolCalls(self.allocator, response.tool_calls),
            });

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
                try working.append(self.allocator, .{
                    .role = .tool,
                    .content = try self.allocator.dupe(u8, exec.output_json),
                    .tool_call_id = try self.allocator.dupe(u8, call.id),
                    .tool_name = try self.allocator.dupe(u8, call.name),
                });
            }
        }

        defer app.setBusy(false);
        const limit_msg = "Stopped after 16 consecutive tool steps.";
        try self.appendHistory(.assistant, limit_msg);
        try app.appendEntry(.assistant_prose, limit_msg);
    }

    pub fn applyStreamingPrefix(self: *Session, app: *App, text: []const u8) error{OutOfMemory}!void {
        const trimmed = std.mem.trimEnd(u8, text, "\r\n");
        if (trimmed.len == 0) return;
        self.streaming_entry_index = try app.upsertStreamingAssistant(self.streaming_entry_index, trimmed);
    }

    fn applyUiUpdate(self: *Session, app: *App, update: UiUpdate) error{OutOfMemory}!void {
        switch (update) {
            .stream_prefix => |text| try self.applyStreamingPrefix(app, text),
            .finish_stream => |text| {
                if (std.mem.trim(u8, text, " \t\r\n").len > 0) {
                    try self.applyStreamingPrefix(app, text);
                }
                self.streaming_entry_index = null;
            },
            .tool_started => |card| {
                self.streaming_entry_index = null;
                self.active_tool_entry_index = try app.upsertToolCard(null, try card.clone(app.allocator));
            },
            .tool_finished => |card| {
                self.active_tool_entry_index = try app.upsertToolCard(self.active_tool_entry_index, try card.clone(app.allocator));
                self.active_tool_entry_index = null;
            },
            .parked_count => |count| app.setParkedCount(count),
        }
    }

    pub fn applyResult(
        self: *Session,
        app: *App,
        result: ChatProvider.Error!ChatResponse,
    ) error{OutOfMemory}!void {
        defer app.setBusy(false);
        const stream_index = self.streaming_entry_index;
        self.streaming_entry_index = null;
        self.active_tool_entry_index = null;

        const response = result catch |err| {
            self.popLastMessage();
            try app.appendEntry(.literal, formatProviderError(err));
            return;
        };
        defer response.deinit(self.allocator);

        try self.appendHistory(.assistant, response.text);
        if (stream_index) |index| {
            try app.setEntryText(index, response.text);
        } else {
            try app.appendEntry(.assistant_prose, response.text);
        }
    }

    pub fn cancelPendingTurn(self: *Session, app: *App) error{OutOfMemory}!void {
        self.streaming_entry_index = null;
        self.active_tool_entry_index = null;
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
        errdefer self.allocator.free(owned);
        try self.history.append(self.allocator, .{
            .role = role,
            .content = owned,
        });
    }

    fn appendAssistantToolCalls(self: *Session, content: []const u8, calls: []const ToolCall) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(owned);
        const owned_calls = try provider_mod.cloneToolCalls(self.allocator, calls);
        errdefer provider_mod.freeToolCalls(self.allocator, owned_calls);
        try self.history.append(self.allocator, .{
            .role = .assistant,
            .content = owned,
            .tool_calls = owned_calls,
        });
    }

    fn appendToolResult(self: *Session, call_id: []const u8, tool_name: []const u8, output: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, output);
        errdefer self.allocator.free(owned);
        const owned_id = try self.allocator.dupe(u8, call_id);
        errdefer self.allocator.free(owned_id);
        const owned_name = try self.allocator.dupe(u8, tool_name);
        errdefer self.allocator.free(owned_name);
        try self.history.append(self.allocator, .{
            .role = .tool,
            .content = owned,
            .tool_call_id = owned_id,
            .tool_name = owned_name,
        });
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

const ActiveTurn = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: ChatProvider,
    system_prompt: ?[]const u8,
    tools: []const ToolDefinition,
    reasoning_effort: ?provider_mod.ReasoningEffort = null,
    messages: []OwnedMessage,
    produced_messages: std.ArrayList(OwnedMessage) = .empty,
    inbox: std.ArrayList([]u8) = .empty,
    notify_write_fd: std.posix.fd_t,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.Io.Mutex = .init,
    stream_buffer: std.ArrayList(u8) = .empty,
    committed_len: usize = 0,
    ui_updates: std.ArrayList(UiUpdate) = .empty,
    result: ?(ChatProvider.Error!ChatResponse) = null,
    thread: std.Thread = undefined,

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

    fn onStreamDelta(ctx: *anyopaque, chunk: []const u8) bool {
        const self: *ActiveTurn = @ptrCast(@alignCast(ctx));
        if (self.cancelled.load(.acquire)) return false;

        var should_notify = false;
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            self.stream_buffer.appendSlice(self.allocator, chunk) catch return false;
            const next_committed = block_stream.completedPrefixLen(self.stream_buffer.items);
            if (next_committed > self.committed_len) {
                const copy = self.allocator.dupe(u8, self.stream_buffer.items[0..next_committed]) catch return false;
                self.ui_updates.append(self.allocator, .{ .stream_prefix = copy }) catch {
                    self.allocator.free(copy);
                    return false;
                };
                self.committed_len = next_committed;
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
        self.stream_buffer.clearRetainingCapacity();
        self.committed_len = 0;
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
                for (drained[idx..]) |rem| self.allocator.free(rem);
            }
            const copy = try self.allocator.dupe(u8, text);
            errdefer self.allocator.free(copy);
            try working.append(self.allocator, .{ .role = .user, .content = text });
            try self.produced_messages.append(self.allocator, .{ .role = .user, .content = copy });
        }
        return true;
    }

    fn hasPendingInbox(self: *ActiveTurn) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.inbox.items.len > 0;
    }

    fn run(self: *ActiveTurn) void {
        defer {
            self.completed.store(true, .release);
            WakePipe.notifyFd(self.notify_write_fd);
        }

        var parking_lot = tools_mod.ParkingLot{};
        defer parking_lot.deinit(self.allocator);

        var working: std.ArrayList(OwnedMessage) = .empty;
        defer {
            for (working.items) |msg| msg.deinit(self.allocator);
            working.deinit(self.allocator);
        }

        for (self.messages) |msg| {
            const copy = msg.clone(self.allocator) catch {
                self.result = error.OutOfMemory;
                return;
            };
            working.append(self.allocator, copy) catch {
                copy.deinit(self.allocator);
                self.result = error.OutOfMemory;
                return;
            };
        }

        var step: usize = 0;
        while (step < max_tool_steps) : (step += 1) {
            if (self.cancelled.load(.acquire)) {
                self.result = error.Cancelled;
                return;
            }

            _ = self.drainInboxInto(&working) catch {
                self.result = error.OutOfMemory;
                return;
            };

            self.resetStreamBuffer();

            const wire = toWireMessages(self.allocator, self.system_prompt, working.items) catch {
                self.result = error.OutOfMemory;
                return;
            };
            defer self.allocator.free(wire);

            const step_result = self.provider.complete(self.allocator, self.io, .{
                .messages = wire,
                .tools = self.tools,
                .reasoning_effort = self.reasoning_effort,
                .stream_sink = .{
                    .ctx = self,
                    .onDelta = ActiveTurn.onStreamDelta,
                },
            });
            const response = step_result catch |err| {
                self.result = err;
                return;
            };

            if (response.tool_calls.len == 0) {
                const inbox_waiting = self.hasPendingInbox();
                const lot_non_empty = parking_lot.count() > 0;

                if (!inbox_waiting and !lot_non_empty) {
                    self.result = response;
                    return;
                }
                defer response.deinit(self.allocator);

                if (std.mem.trim(u8, response.text, " \t\r\n").len > 0) {
                    const prose = self.allocator.dupe(u8, response.text) catch {
                        self.result = error.OutOfMemory;
                        return;
                    };
                    if (!self.pushUiUpdate(.{ .finish_stream = prose })) {
                        self.result = error.OutOfMemory;
                        return;
                    }
                    const assistant_text = self.allocator.dupe(u8, response.text) catch {
                        self.result = error.OutOfMemory;
                        return;
                    };
                    const assistant_copy = self.allocator.dupe(u8, response.text) catch {
                        self.allocator.free(assistant_text);
                        self.result = error.OutOfMemory;
                        return;
                    };
                    working.append(self.allocator, .{ .role = .assistant, .content = assistant_text }) catch {
                        self.allocator.free(assistant_text);
                        self.allocator.free(assistant_copy);
                        self.result = error.OutOfMemory;
                        return;
                    };
                    self.produced_messages.append(self.allocator, .{ .role = .assistant, .content = assistant_copy }) catch {
                        self.allocator.free(assistant_copy);
                        self.result = error.OutOfMemory;
                        return;
                    };
                }

                if (inbox_waiting) {
                    _ = self.drainInboxInto(&working) catch {
                        self.result = error.OutOfMemory;
                        return;
                    };
                }
                if (lot_non_empty) {
                    const reminder = parking_lot.formatUnfinishedPrompt(self.allocator) catch {
                        self.result = error.OutOfMemory;
                        return;
                    };
                    working.append(self.allocator, .{ .role = .user, .content = reminder }) catch {
                        self.allocator.free(reminder);
                        self.result = error.OutOfMemory;
                        return;
                    };
                }
                continue;
            }
            defer response.deinit(self.allocator);

            if (std.mem.trim(u8, response.text, " \t\r\n").len > 0) {
                const prose = self.allocator.dupe(u8, response.text) catch {
                    self.result = error.OutOfMemory;
                    return;
                };
                if (!self.pushUiUpdate(.{ .finish_stream = prose })) {
                    self.result = error.OutOfMemory;
                    return;
                }
            }

            const assistant_msg = OwnedMessage{
                .role = .assistant,
                .content = self.allocator.dupe(u8, response.text) catch {
                    self.result = error.OutOfMemory;
                    return;
                },
                .tool_calls = provider_mod.cloneToolCalls(self.allocator, response.tool_calls) catch {
                    self.result = error.OutOfMemory;
                    return;
                },
            };
            const assistant_copy = assistant_msg.clone(self.allocator) catch {
                assistant_msg.deinit(self.allocator);
                self.result = error.OutOfMemory;
                return;
            };
            working.append(self.allocator, assistant_msg) catch {
                assistant_msg.deinit(self.allocator);
                assistant_copy.deinit(self.allocator);
                self.result = error.OutOfMemory;
                return;
            };
            self.produced_messages.append(self.allocator, assistant_copy) catch {
                assistant_copy.deinit(self.allocator);
                self.result = error.OutOfMemory;
                return;
            };

            for (response.tool_calls) |call| {
                if (self.cancelled.load(.acquire)) {
                    self.result = error.Cancelled;
                    return;
                }

                const start_card = tools_mod.makeRunningCard(self.allocator, self.io, call) catch {
                    self.result = error.OutOfMemory;
                    return;
                };
                if (!self.pushUiUpdate(.{ .tool_started = start_card })) {
                    self.result = error.OutOfMemory;
                    return;
                }

                const exec = tools_mod.executeToolCallWithParkingLot(
                    self.allocator,
                    self.io,
                    call,
                    &self.cancelled,
                    &parking_lot,
                ) catch |err| {
                    self.result = err;
                    return;
                };
                defer exec.deinit(self.allocator);

                if (std.mem.eql(u8, call.name, "park")) {
                    if (!self.pushUiUpdate(.{ .parked_count = parking_lot.count() })) {
                        self.result = error.OutOfMemory;
                        return;
                    }
                }

                const done_card = tools_mod.makeFinishedCard(self.allocator, call, exec) catch {
                    self.result = error.OutOfMemory;
                    return;
                };
                if (!self.pushUiUpdate(.{ .tool_finished = done_card })) {
                    self.result = error.OutOfMemory;
                    return;
                }

                const tool_msg = OwnedMessage{
                    .role = .tool,
                    .content = self.allocator.dupe(u8, exec.output_json) catch {
                        self.result = error.OutOfMemory;
                        return;
                    },
                    .tool_call_id = self.allocator.dupe(u8, call.id) catch {
                        self.result = error.OutOfMemory;
                        return;
                    },
                    .tool_name = self.allocator.dupe(u8, call.name) catch {
                        self.result = error.OutOfMemory;
                        return;
                    },
                };
                const tool_copy = tool_msg.clone(self.allocator) catch {
                    tool_msg.deinit(self.allocator);
                    self.result = error.OutOfMemory;
                    return;
                };
                working.append(self.allocator, tool_msg) catch {
                    tool_msg.deinit(self.allocator);
                    tool_copy.deinit(self.allocator);
                    self.result = error.OutOfMemory;
                    return;
                };
                self.produced_messages.append(self.allocator, tool_copy) catch {
                    tool_copy.deinit(self.allocator);
                    self.result = error.OutOfMemory;
                    return;
                };
            }
        }

        const model_copy = self.allocator.dupe(u8, "simplex") catch {
            self.result = error.OutOfMemory;
            return;
        };
        const text_copy = self.allocator.dupe(u8, "Stopped after 16 consecutive tool steps.") catch {
            self.allocator.free(model_copy);
            self.result = error.OutOfMemory;
            return;
        };
        self.result = .{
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
        self.stream_buffer.deinit(self.allocator);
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
        if (!try session.beginTurn(app)) return false;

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
            .reasoning_effort = session.reasoning_effort,
            .messages = snapshot,
            .notify_write_fd = self.wake_pipe.write_fd,
        };

        turn.thread = try std.Thread.spawn(.{}, ActiveTurn.run, .{turn});
        self.active = turn;
        return true;
    }

    pub fn enqueueUserMessage(self: *TurnWorker, text: []const u8) error{OutOfMemory}!bool {
        const turn = self.active orelse return false;
        if (turn.completed.load(.acquire)) return false;

        const duped = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(duped);

        turn.mutex.lockUncancelable(turn.io);
        defer turn.mutex.unlock(turn.io);
        if (turn.completed.load(.acquire)) {
            self.allocator.free(duped);
            return false;
        }
        try turn.inbox.append(self.allocator, duped);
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
    const clause_row: usize = 10;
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

test "executes scripted multi-step bash tool call, feeds output back to model, and displays final answer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const tool_calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{
        .{
            .id = "call_echo",
            .name = "bash",
            .arguments = "{\"reasoning\":\"verify printf output\",\"command\":\"printf simplex_tool_ok\"}",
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
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "run echo");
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
