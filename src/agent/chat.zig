const std = @import("std");
const acp_client = @import("../acp/client.zig");
const app_mod = @import("../tui/app.zig");
const codemode_mod = @import("codemode.zig");
const codeshape_mod = @import("../codeshape/codeshape.zig");
const event_log = @import("../journal/event_log.zig");
const mcp_manager = @import("../mcp/manager.zig");
const provider_mod = @import("../providers/provider.zig");
const screen_mod = @import("../tui/screen.zig");
const tools_mod = @import("tools.zig");

const App = app_mod.App;
const ChatProvider = provider_mod.ChatProvider;
const ChatResponse = provider_mod.ChatResponse;
const Message = provider_mod.Message;
const Role = provider_mod.Role;
const ToolCall = provider_mod.ToolCall;
const ToolDefinition = provider_mod.ToolDefinition;

pub const max_parking_nudges: usize = 8;
pub const parking_limit_message = "Stopped because the parking lot still has unfinished items.";
pub const log_write_message = "[error: could not write the workspace event log; restart to check unresolved Bash calls]";
pub const TurnError = ChatProvider.Error || event_log.WriteError || tools_mod.BashError;

pub fn isCodemodeTools(tools: []const ToolDefinition) bool {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, "codemode")) return true;
    }
    return false;
}

pub fn validateAndRecordCallIds(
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

pub fn freeUsedCallIds(allocator: std.mem.Allocator, used_ids: *std.StringHashMapUnmanaged(void)) void {
    var it = used_ids.keyIterator();
    while (it.next()) |key| allocator.free(key.*);
    used_ids.deinit(allocator);
}

pub fn codemodeValidationError(
    allocator: std.mem.Allocator,
    calls: []const ToolCall,
) error{OutOfMemory}!?[]u8 {
    if (calls.len > 1) {
        return try std.json.Stringify.valueAlloc(allocator, .{
            .@"error" = "batched tool calls are not allowed; call codemode or park at most once per reply",
        }, .{});
    }
    const call = calls[0];
    if (std.mem.eql(u8, call.name, "park")) {
        return null;
    }
    if (!std.mem.eql(u8, call.name, "codemode")) {
        return try std.json.Stringify.valueAlloc(allocator, .{
            .@"error" = "unknown tool; only codemode and park are available",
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

pub fn formatCodemodeToolOutput(allocator: std.mem.Allocator, exec_res: codemode_mod.ExecutionResult) error{OutOfMemory}![]u8 {
    if (!exec_res.failed) return allocator.dupe(u8, exec_res.value);
    return std.json.Stringify.valueAlloc(allocator, .{ .@"error" = exec_res.value }, .{});
}

const SharedMessagePayload = struct {
    refs: std.atomic.Value(usize),
    content: []u8,
    reasoning: ?[]u8 = null,
    tool_calls: []ToolCall = &.{},
    tool_call_id: ?[]u8 = null,
    tool_name: ?[]u8 = null,
};

pub const OwnedMessage = struct {
    role: Role,
    payload: *SharedMessagePayload,

    pub fn create(
        allocator: std.mem.Allocator,
        role: Role,
        content: []u8,
        tool_calls: []ToolCall,
        tool_call_id: ?[]u8,
        tool_name: ?[]u8,
    ) error{OutOfMemory}!OwnedMessage {
        return createWithReasoning(allocator, role, content, null, tool_calls, tool_call_id, tool_name);
    }

    pub fn createWithReasoning(
        allocator: std.mem.Allocator,
        role: Role,
        content: []u8,
        reasoning: ?[]u8,
        tool_calls: []ToolCall,
        tool_call_id: ?[]u8,
        tool_name: ?[]u8,
    ) error{OutOfMemory}!OwnedMessage {
        const payload = allocator.create(SharedMessagePayload) catch |err| {
            allocator.free(content);
            if (reasoning) |r| allocator.free(r);
            provider_mod.freeToolCalls(allocator, tool_calls);
            if (tool_call_id) |id| allocator.free(id);
            if (tool_name) |name| allocator.free(name);
            return err;
        };
        payload.* = .{
            .refs = std.atomic.Value(usize).init(1),
            .content = content,
            .reasoning = reasoning,
            .tool_calls = tool_calls,
            .tool_call_id = tool_call_id,
            .tool_name = tool_name,
        };
        return .{ .role = role, .payload = payload };
    }

    pub fn deinit(self: OwnedMessage, allocator: std.mem.Allocator) void {
        if (self.payload.refs.fetchSub(1, .acq_rel) == 1) {
            allocator.free(self.payload.content);
            if (self.payload.reasoning) |r| allocator.free(r);
            provider_mod.freeToolCalls(allocator, self.payload.tool_calls);
            if (self.payload.tool_call_id) |id| allocator.free(id);
            if (self.payload.tool_name) |name| allocator.free(name);
            allocator.destroy(self.payload);
        }
    }

    pub fn clone(self: OwnedMessage, _: std.mem.Allocator) error{OutOfMemory}!OwnedMessage {
        _ = self.payload.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn contentSlice(self: OwnedMessage) []const u8 {
        return self.payload.content;
    }
};

pub fn freeOwnedMessages(allocator: std.mem.Allocator, messages: []OwnedMessage) void {
    for (messages) |message| {
        message.deinit(allocator);
    }
    if (messages.len > 0) allocator.free(messages);
}

pub fn toWireMessages(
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
            .reasoning = item.payload.reasoning,
            .tool_calls = item.payload.tool_calls,
            .tool_call_id = item.payload.tool_call_id,
            .tool_name = item.payload.tool_name,
        };
    }
    return slice;
}

pub const UiUpdate = union(enum) {
    thinking_started,
    reasoning_prefix: []u8,
    finish_reasoning: []u8,
    stream_prefix: []u8,
    finish_stream: []u8,
    tool_started: tools_mod.ToolCard,
    tool_finished: tools_mod.ToolCard,
    nested_tool_started: tools_mod.ToolCard,
    nested_tool_finished: tools_mod.ToolCard,
    delegation_queued: codemode_mod.DelegationQueued,
    parked_count: usize,

    pub fn deinit(self: UiUpdate, allocator: std.mem.Allocator) void {
        switch (self) {
            .reasoning_prefix, .finish_reasoning, .stream_prefix, .finish_stream => |text| allocator.free(text),
            .tool_started, .tool_finished, .nested_tool_started, .nested_tool_finished => |card| card.deinit(allocator),
            .delegation_queued => |queued| queued.deinit(allocator),
            .thinking_started, .parked_count => {},
        }
    }
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    history: std.ArrayList(OwnedMessage) = .empty,
    journal: ?*event_log.SessionWriter = null,
    mcp: ?*mcp_manager.Manager = null,
    delegation: ?codemode_mod.DelegationBridge = null,
    acp: ?*acp_client.AcpClient = null,
    use_acp: bool = false,
    tools: []const ToolDefinition = tools_mod.default_tools[0..],
    system_prompt: ?[]const u8 = null,
    provider_name: ?[]const u8 = null,
    reasoning_effort: ?provider_mod.ReasoningEffort = null,
    max_steps: ?usize = null,
    environ_map: ?*const std.process.Environ.Map = null,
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
        const unresolved_mcp = try journal.unknownMcpCalls(self.allocator);
        defer {
            for (unresolved_mcp) |item| item.deinit(self.allocator);
            self.allocator.free(unresolved_mcp);
        }
        for (unresolved_mcp) |item| {
            var buf: [256]u8 = undefined;
            const notice = try std.fmt.bufPrint(
                &buf,
                "MCP call {s}.{s} in session {s} at event offset {d}: outcome unknown. Not retried.",
                .{ item.server, item.tool, item.session_id, item.offset },
            );
            try app.appendEntry(.literal, notice);
        }
        self.journal = journal;
    }

    pub fn attachFork(self: *Session, app: *App, fork: event_log.ForkSnapshot) error{OutOfMemory}!void {
        for (fork.entries) |entry| {
            switch (entry) {
                .user => |text| {
                    try self.appendHistory(.user, text);
                    try app.appendEntry(.user_prose, text);
                },
                .assistant => |text| {
                    try self.appendHistory(.assistant, text);
                    try app.appendEntry(.assistant_prose, text);
                },
                .delegation_queued => |queued| try app.appendDelegationQueued(queued),
            }
        }
        app.scroll.pinAuto();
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
        if (self.acp) |acp| acp.resetSession();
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

    pub fn beginTurnWithPrompt(
        self: *Session,
        app: *App,
        display_text: []const u8,
        model_text: []const u8,
    ) error{OutOfMemory}!bool {
        if (display_text.len == 0 or model_text.len == 0) return false;
        self.resetTurnEntries();
        try self.appendHistory(.user, model_text);
        _ = try app.recordPromptHistory(display_text);
        try app.appendEntry(.user_prose, display_text);
        app.clearPending();
        app.setBusy(true);
        return true;
    }

    pub fn beginHandoffTurn(self: *Session, app: *App) void {
        self.resetTurnEntries();
        app.setBusy(true);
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
        var used_call_ids: std.StringHashMapUnmanaged(void) = .empty;
        defer freeUsedCallIds(self.allocator, &used_call_ids);
        while (true) {
            const messages = try toWireMessages(self.allocator, self.system_prompt, working.items);
            defer self.allocator.free(messages);

            const response = provider.complete(self.allocator, io, .{
                .messages = messages,
                .tools = self.tools,
                .reasoning_effort = self.reasoning_effort,
                .include_reasoning_summary = true,
            }) catch |err| {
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
                        try self.cloneLatestHistoryInto(&working);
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

            try self.appendAssistantToolCalls(response.text, response.tool_calls);
            try self.cloneLatestHistoryInto(&working);

            if (isCodemodeTools(self.tools)) {
                if (try codemodeValidationError(self.allocator, response.tool_calls)) |err_json| {
                    defer self.allocator.free(err_json);
                    for (response.tool_calls) |call| {
                        try self.appendToolResult(call.id, call.name, err_json);
                        try self.cloneLatestHistoryInto(&working);
                    }
                    continue;
                }

                const call = response.tool_calls[0];
                if (std.mem.eql(u8, call.name, "codemode")) {
                    if (!try self.executeSyncCodemodeCall(io, app, &working, call, &never_cancelled)) return;
                    continue;
                }
            }

            if (!try self.executeSyncToolCalls(io, app, &working, &parking_lot, response.tool_calls, &never_cancelled)) {
                return;
            }
        }

        defer app.setBusy(false);
        try self.appendHistory(.assistant, parking_limit_message);
        try app.appendEntry(.assistant_prose, parking_limit_message);
    }

    fn cloneLatestHistoryInto(self: *const Session, working: *std.ArrayList(OwnedMessage)) error{OutOfMemory}!void {
        const latest = self.history.items[self.history.items.len - 1];
        try working.append(self.allocator, try latest.clone(self.allocator));
    }

    fn executeSyncCodemodeCall(
        self: *Session,
        io: std.Io,
        app: *App,
        working: *std.ArrayList(OwnedMessage),
        call: provider_mod.ToolCall,
        never_cancelled: *std.atomic.Value(bool),
    ) error{OutOfMemory}!bool {
        const code = (try codemode_mod.extractCodemodeCode(self.allocator, call.arguments)).?;
        defer self.allocator.free(code);

        const start_card = try tools_mod.makeRunningCard(self.allocator, io, call);
        const tool_idx = try app.upsertToolCard(null, start_card);

        var sync_obs = SyncCodemodeObserver{ .app = app };
        const exec_res = codemode_mod.execute(self.allocator, io, code, .{
            .workspace = if (self.journal) |w| w.workspace else null,
            .journal = self.journal,
            .call_id = call.id,
            .cancelled = never_cancelled,
            .mcp = self.mcp,
            .delegation = self.delegation,
            .observer = .{
                .ctx = &sync_obs,
                .onToolStarted = SyncCodemodeObserver.onStart,
                .onToolFinished = SyncCodemodeObserver.onFinish,
                .onDelegationQueued = SyncCodemodeObserver.onDelegationQueued,
            },
        }) catch |err| {
            try self.applyResult(app, err);
            return false;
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
        try self.cloneLatestHistoryInto(working);
        return true;
    }

    fn executeSyncToolCalls(
        self: *Session,
        io: std.Io,
        app: *App,
        working: *std.ArrayList(OwnedMessage),
        parking_lot: *tools_mod.ParkingLot,
        tool_calls: []const provider_mod.ToolCall,
        never_cancelled: *std.atomic.Value(bool),
    ) error{OutOfMemory}!bool {
        for (tool_calls) |call| {
            const start_card = try tools_mod.makeRunningCard(self.allocator, io, call);
            const tool_idx = try app.upsertToolCard(null, start_card);

            const exec = tools_mod.executeToolCallWithParkingLot(
                self.allocator,
                io,
                call,
                never_cancelled,
                parking_lot,
            ) catch |err| {
                try self.applyResult(app, err);
                return false;
            };
            defer exec.deinit(self.allocator);

            app.setParkedCount(parking_lot.count());
            const done_card = try tools_mod.makeFinishedCard(self.allocator, call, exec);
            _ = try app.upsertToolCard(tool_idx, done_card);

            try self.appendToolResult(call.id, call.name, exec.output_json);
            try self.cloneLatestHistoryInto(working);
        }
        return true;
    }

    const SyncCodemodeObserver = struct {
        app: *App,
        nested_idx: ?usize = null,

        fn onDelegationQueued(ctx: *anyopaque, queued: codemode_mod.DelegationQueued) void {
            const obs: *SyncCodemodeObserver = @ptrCast(@alignCast(ctx));
            obs.app.appendDelegationQueued(queued) catch {};
        }

        fn onStart(ctx: *anyopaque, card: tools_mod.ToolCard) void {
            const obs: *SyncCodemodeObserver = @ptrCast(@alignCast(ctx));
            obs.nested_idx = obs.app.upsertToolCard(null, card) catch blk: {
                card.deinit(obs.app.allocator);
                break :blk null;
            };
        }

        fn onFinish(ctx: *anyopaque, card: tools_mod.ToolCard) void {
            const obs: *SyncCodemodeObserver = @ptrCast(@alignCast(ctx));
            _ = obs.app.upsertToolCard(obs.nested_idx, card) catch {
                card.deinit(obs.app.allocator);
            };
            obs.nested_idx = null;
        }
    };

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

    pub fn applyUiUpdate(self: *Session, app: *App, update: UiUpdate) error{OutOfMemory}!void {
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
                const target_idx = self.active_tool_entry_index orelse app.findRunningToolCard(card.tool_name, card.depth);
                self.active_tool_entry_index = try app.upsertToolCard(target_idx, try card.clone(app.allocator));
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
            .delegation_queued => |queued| try app.appendDelegationQueued(queued),
            .parked_count => |count| app.setParkedCount(count),
        }
    }

    pub fn applyResult(
        self: *Session,
        app: *App,
        result: TurnError!ChatResponse,
    ) error{OutOfMemory}!void {
        return self.applyResultWithDetail(app, result, null, true);
    }

    pub fn applyResultWithDetail(
        self: *Session,
        app: *App,
        result: TurnError!ChatResponse,
        error_detail: ?[]const u8,
        has_initial_user: bool,
    ) error{OutOfMemory}!void {
        defer app.setBusy(false);
        const reasoning_index = self.reasoning_entry_index;
        const stream_index = self.streaming_entry_index;
        self.resetTurnEntries();

        const response = result catch |err| {
            app.finalizeRunningToolCards(true);
            if (has_initial_user) self.popLastMessage();
            if (self.use_acp) {
                if (self.acp) |acp| {
                    if (acp.lastErrorMessage()) |detail| {
                        if (detail.len > 0) {
                            const formatted = try std.fmt.allocPrint(self.allocator, "[error: agy: {s}]", .{detail});
                            defer self.allocator.free(formatted);
                            try app.appendNotice(formatted);
                            return;
                        }
                    }
                }
            }
            if (error_detail) |detail| {
                const trimmed = std.mem.trim(u8, detail, " \t\r\n");
                if (trimmed.len > 0) {
                    const label = switch (err) {
                        error.EventLogWriteFailed => "event log",
                        error.BashOutcomeUnknown => "bash",
                        else => |provider_err| formatProviderErrorLabel(provider_err),
                    };
                    const formatted = try std.fmt.allocPrint(self.allocator, "[error: {s} — {s}]", .{ label, trimmed });
                    defer self.allocator.free(formatted);
                    try app.appendNotice(formatted);
                    return;
                }
            }
            const message = switch (err) {
                error.EventLogWriteFailed => log_write_message,
                error.BashOutcomeUnknown => "[error: Bash outcome unknown; not retried. Restart to see the event offset.]",
                else => |provider_err| formatProviderError(provider_err),
            };
            try app.appendNotice(message);
            return;
        };
        defer response.deinit(self.allocator);
        app.finalizeRunningToolCards(false);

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

    pub fn cancelPendingTurn(self: *Session, app: *App, has_initial_user: bool) error{OutOfMemory}!void {
        self.resetTurnEntries();
        if (has_initial_user) self.popLastMessage();
        app.finalizeRunningToolCards(true);
        app.setBusy(false);
        try app.appendNotice("[cancelled]");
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

    pub fn appendHistory(self: *Session, role: Role, content: []const u8) error{OutOfMemory}!void {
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

    pub fn appendOwnedMessages(self: *Session, items: []const OwnedMessage) error{OutOfMemory}!void {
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

fn formatProviderErrorLabel(err: ChatProvider.Error) []const u8 {
    return switch (err) {
        error.Unavailable => "provider unavailable",
        error.Unauthorized => "unauthorized",
        error.RateLimited => "rate limited",
        error.InvalidResponse => "invalid response",
        error.Cancelled => "cancelled",
        error.OutOfMemory => "out of memory",
    };
}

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
