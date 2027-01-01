const image = @import("../image.zig");
const std = @import("std");
const acp_client = @import("../acp/client.zig");
const app_mod = @import("../tui/app.zig");
const delegation_store = @import("../assistant/store.zig");
const codemode_mod = @import("codemode.zig");
const codeshape_mod = @import("../codeshape/codeshape.zig");
const event_log = @import("../journal/event_log.zig");
const hooks_mod = @import("../hooks.zig");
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
    switch (try codemode_mod.parseCodemodeArguments(allocator, call.arguments)) {
        .code => |code| {
            allocator.free(code);
            return null;
        },
        .problem => |problem| {
            const message = try std.fmt.allocPrint(
                allocator,
                "invalid codemode arguments: {s} ({d} bytes); expected {{\"code\":\"<non-blank string>\"}}. {s}",
                .{ problem.describe(), call.arguments.len, problem.hint() },
            );
            defer allocator.free(message);
            return try std.json.Stringify.valueAlloc(allocator, .{ .@"error" = message }, .{});
        },
    }
}

pub fn formatCodemodeToolOutput(allocator: std.mem.Allocator, exec_res: codemode_mod.ExecutionResult) error{OutOfMemory}![]u8 {
    const base = if (!exec_res.failed)
        try allocator.dupe(u8, exec_res.value)
    else
        try std.json.Stringify.valueAlloc(allocator, .{ .@"error" = exec_res.value }, .{});
    const extra = exec_res.additional_context orelse return base;
    if (extra.len == 0) return base;
    defer allocator.free(base);
    return std.fmt.allocPrint(allocator, "{s}\n\n[hook additional_context]\n{s}", .{ base, extra });
}

const SharedMessagePayload = struct {
    refs: std.atomic.Value(usize),
    content: []u8,
    images: []const image.Attachment = &.{},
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

    pub fn createUser(allocator: std.mem.Allocator, text: []const u8, attachments: []const image.Attachment) error{OutOfMemory}!OwnedMessage {
        const owned_images = try image.clone(allocator, attachments);
        errdefer image.free(allocator, owned_images);
        const message = try create(allocator, .user, try allocator.dupe(u8, text), &.{}, null, null);
        message.payload.images = owned_images;
        return message;
    }

    pub fn images(self: OwnedMessage) []const image.Attachment {
        return self.payload.images;
    }

    pub fn deinit(self: OwnedMessage, allocator: std.mem.Allocator) void {
        if (self.payload.refs.fetchSub(1, .acq_rel) == 1) {
            allocator.free(self.payload.content);
            image.free(allocator, self.payload.images);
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
            .images = item.images(),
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
    handoff_sent: struct { id: []u8, title: []u8 },
    handoff_reported: struct { store: *delegation_store.Store, event: delegation_store.ReadyHandoff, transcript_committed: bool },
    pending_inputs: app_mod.PendingInputs,
    queued_user_dequeued: usize,

    pub fn deinit(self: UiUpdate, allocator: std.mem.Allocator) void {
        switch (self) {
            .reasoning_prefix, .finish_reasoning, .stream_prefix, .finish_stream => |text| allocator.free(text),
            .tool_started, .tool_finished, .nested_tool_started, .nested_tool_finished => |card| card.deinit(allocator),
            .delegation_queued => |queued| queued.deinit(allocator),
            .handoff_reported => |handoff| handoff.event.deinit(allocator),
            .handoff_sent => |handoff| {
                allocator.free(handoff.id);
                allocator.free(handoff.title);
            },
            .thinking_started, .pending_inputs, .queued_user_dequeued => {},
        }
    }
};

pub const ActiveNestedToolCard = struct {
    tool_name: []u8,
    command: []u8,
    depth: u8,
    entry_index: usize,

    pub fn deinit(self: ActiveNestedToolCard, allocator: std.mem.Allocator) void {
        allocator.free(self.tool_name);
        allocator.free(self.command);
    }

    pub fn matches(self: ActiveNestedToolCard, card: tools_mod.ToolCard) bool {
        return self.depth == card.depth and
            std.mem.eql(u8, self.tool_name, card.tool_name) and
            std.mem.eql(u8, self.command, card.command);
    }
};

pub const ActiveToolUi = struct {
    card: ?usize = null,
    nested: std.ArrayList(ActiveNestedToolCard) = .empty,

    pub fn deinit(self: *ActiveToolUi, allocator: std.mem.Allocator) void {
        for (self.nested.items) |slot| slot.deinit(allocator);
        self.nested.deinit(allocator);
        self.card = null;
    }
};

pub const ActiveUiPhase = union(enum) {
    idle,
    thinking: usize,
    streaming: usize,
    tool: ActiveToolUi,

    pub fn deinit(self: *ActiveUiPhase, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .tool => |*tool| tool.deinit(allocator),
            else => {},
        }
        self.* = .idle;
    }
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    history: std.ArrayList(OwnedMessage) = .empty,
    history_version: u64 = 0,
    prompt_cache_key: ?[]u8 = null,
    journal: ?*event_log.SessionWriter = null,
    mcp: ?*mcp_manager.Manager = null,
    delegation: ?codemode_mod.DelegationBridge = null,
    hooks: ?*hooks_mod.Runner = null,
    acp: ?*acp_client.AcpClient = null,
    use_acp: bool = false,
    readonly_hat: bool = false,
    tools: []const ToolDefinition = tools_mod.default_tools[0..],
    system_prompt: ?[]const u8 = null,
    provider_name: ?[]const u8 = null,
    model_name: ?[]const u8 = null,
    context_window_tokens: ?usize = null,
    reasoning_effort: ?provider_mod.ReasoningEffort = null,
    max_steps: ?usize = null,
    environ_map: ?*const std.process.Environ.Map = null,
    reasoning_entry_index: ?usize = null,
    streaming_entry_index: ?usize = null,
    turn_completion: ?union(enum) {
        reply_entry: usize,
        error_entry: usize,
    } = null,
    active_ui_phase: ActiveUiPhase = .idle,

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
                .external_trigger_goal => |text| try app.appendEntry(.user_prose, text),
                .user_with_images => |user| {
                    if (user.text.len != 0 or user.attachments.len != 0) {
                        try self.appendUserHistory(user.text, user.attachments);
                    }
                    const display = if (user.text.len == 0 and user.attachments.len == 0) "[image unavailable]" else user.text;
                    try app.appendUserWithImages(display, user.attachments);
                },
                .assistant => |text| {
                    try self.appendHistory(.assistant, text);
                    try app.appendEntry(.assistant_prose, text);
                },
                .handback_report => |report| {
                    try self.appendHistory(.assistant, report.text);
                    try app.appendEntry(.assistant_prose, report.text);
                },
                .delegation_queued => |queued| try app.appendDelegationQueued(queued),
            }
        }
        app.scroll.pinAuto();
    }

    pub fn recoverAssistantReports(self: *Session, app: *App, io: std.Io, storage: std.Io.Dir, store: *delegation_store.Store, fork: ?event_log.ForkSnapshot) !void {
        if (!store.is_scheduler_owner or store.file == null) return;
        const receipts = event_log.loadHandbackReceipts(self.allocator, io, storage, store) catch |err| {
            if (err == error.OutOfMemory) return err;
            store.blockOrdinaryReportRecovery();
            try app.appendNotice("Could not verify saved worker reports. Automatic handback reports are paused until Assistant restarts with its transcript accessible.");
            return;
        };
        defer {
            for (receipts) |receipt| receipt.deinit(self.allocator);
            self.allocator.free(receipts);
        }
        for (receipts) |receipt| {
            const visible = if (fork) |snapshot|
                snapshot.containsSession(receipt.session_id) or for (snapshot.entries) |entry| {
                    if (entry == .handback_report and entry.handback_report.offset == receipt.offset and
                        std.mem.eql(u8, entry.handback_report.session_id, receipt.session_id)) break true;
                } else false
            else
                false;
            const has_pending_ready = blk: {
                for (receipt.keys) |key| {
                    if (store.isReadyReportPending(key.id, key.rev)) break :blk true;
                }
                break :blk false;
            };
            if (!visible and (has_pending_ready or !receipt.superseded)) {
                try app.appendEntry(.assistant_prose, receipt.text);
            }
            for (receipt.keys) |key| try store.recoverReadyReport(key.id, key.rev);
        }
    }

    pub fn deinit(self: *Session) void {
        self.active_ui_phase.deinit(self.allocator);
        if (self.prompt_cache_key) |key| {
            self.allocator.free(key);
            self.prompt_cache_key = null;
        }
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
        self.history_version +%= 1;
        if (self.prompt_cache_key) |key| {
            self.allocator.free(key);
            self.prompt_cache_key = null;
        }
        if (self.acp) |acp| acp.resetSession();
        self.resetTurnEntries();
    }

    pub fn currentPromptCacheKey(self: *const Session) ?[]const u8 {
        if (self.journal) |journal| {
            const sid = journal.currentSessionId();
            if (sid.len > 0) return sid;
        }
        if (self.prompt_cache_key) |key| {
            if (key.len > 0) return key;
        }
        return null;
    }

    pub fn ensurePromptCacheKey(self: *Session, io: std.Io) error{OutOfMemory}![]const u8 {
        if (self.currentPromptCacheKey()) |key| return key;
        var buf: [36]u8 = undefined;
        const generated = try self.allocator.dupe(u8, event_log.generateSessionId(io, &buf));
        self.prompt_cache_key = generated;
        return generated;
    }

    pub fn beginTurn(self: *Session, app: *App) error{OutOfMemory}!bool {
        self.resetTurnEntries();
        const pending_notes = app.pendingAnnotationCount();
        if (pending_notes > 0) {
            const expanded_pending = try app.expandPendingText(self.allocator);
            defer self.allocator.free(expanded_pending);
            const summary = try self.allocator.dupe(u8, std.mem.trim(u8, expanded_pending, " \t\r\n"));
            defer self.allocator.free(summary);

            const attachments = try image.clone(self.allocator, app.pendingImages());
            defer image.free(self.allocator, attachments);
            const review = (try app.takePendingReview(self.allocator)) orelse return false;
            defer self.allocator.free(review);

            try self.appendUserHistory(review, attachments);
            if (summary.len > 0) {
                try app.appendUserWithImages(summary, attachments);
            } else {
                var label_buf: [32]u8 = undefined;
                const noun = if (pending_notes == 1) "note" else "notes";
                const label = std.fmt.bufPrint(&label_buf, "Sent {d} {s}", .{ pending_notes, noun }) catch "Sent notes";
                try app.appendUserWithImages(label, attachments);
            }
            app.setBusy(true);
            return true;
        }

        const text = app.pendingText();
        if (text.len == 0 and app.pendingImages().len == 0) return false;

        const expanded = try app.expandPendingText(self.allocator);
        defer self.allocator.free(expanded);

        try self.appendUserHistory(expanded, app.pendingImages());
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
        if ((display_text.len == 0 or model_text.len == 0) and app.pendingImages().len == 0) return false;
        return self.beginTurnWithPromptAndImages(app, display_text, model_text, &.{});
    }

    pub fn beginTurnWithPromptAndImages(
        self: *Session,
        app: *App,
        display_text: []const u8,
        model_text: []const u8,
        attachments: []const image.Attachment,
    ) error{OutOfMemory}!bool {
        const effective_images = if (attachments.len > 0) attachments else app.pendingImages();
        if (display_text.len == 0 and model_text.len == 0 and effective_images.len == 0) return false;
        self.resetTurnEntries();
        try self.appendUserHistory(model_text, effective_images);
        if (display_text.len > 0) _ = try app.recordPromptHistory(display_text);
        try app.appendUserWithImages(display_text, effective_images);
        app.clearPending();
        app.setBusy(true);
        return true;
    }

    pub fn beginHandoffTurn(self: *Session, app: *App) void {
        self.resetTurnEntries();
        app.setBusy(true);
    }

    fn resetTurnEntries(self: *Session) void {
        self.reasoning_entry_index = null;
        self.streaming_entry_index = null;
        self.turn_completion = null;
        self.active_ui_phase.deinit(self.allocator);
    }

    pub fn clearActiveStreamEntries(self: *Session) void {
        self.reasoning_entry_index = null;
        self.streaming_entry_index = null;
        if (self.active_ui_phase != .tool) {
            self.active_ui_phase = .idle;
        }
    }

    pub fn applyReasoningPrefix(self: *Session, app: *App, text: []const u8) error{OutOfMemory}!void {
        const trimmed = std.mem.trimEnd(u8, text, "\r\n");
        if (trimmed.len == 0) return;
        const idx = try app.upsertStreamingReasoning(self.reasoning_entry_index, trimmed);
        self.reasoning_entry_index = idx;
        if (self.active_ui_phase != .tool) {
            self.active_ui_phase = .{ .thinking = idx };
        }
    }

    pub fn applyStreamingPrefix(self: *Session, app: *App, text: []const u8) error{OutOfMemory}!void {
        const trimmed = std.mem.trimEnd(u8, text, "\r\n");
        if (trimmed.len == 0) return;
        const idx = try app.upsertStreamingAssistant(self.streaming_entry_index, trimmed);
        self.streaming_entry_index = idx;
        if (self.active_ui_phase != .tool) {
            self.active_ui_phase = .{ .streaming = idx };
        }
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
                self.clearActiveStreamEntries();
            },
            .tool_started => |card| {
                app.setBusyPhase(.working);
                self.reasoning_entry_index = null;
                self.streaming_entry_index = null;
                self.active_ui_phase.deinit(self.allocator);
                const card_idx = try app.upsertToolCard(null, try card.clone(app.allocator));
                self.active_ui_phase = .{ .tool = .{ .card = card_idx } };
            },
            .tool_finished => |card| {
                const tracked_idx = if (self.active_ui_phase == .tool) self.active_ui_phase.tool.card else null;
                const target_idx = tracked_idx orelse app.findRunningToolCard(card.tool_name, card.depth);
                _ = try app.upsertToolCard(target_idx, try card.clone(app.allocator));
                self.active_ui_phase.deinit(self.allocator);
            },
            .nested_tool_started => |card| {
                app.setBusyPhase(.working);
                if (self.active_ui_phase != .tool) {
                    self.active_ui_phase = .{ .tool = .{} };
                }
                const tool_name_copy = try self.allocator.dupe(u8, card.tool_name);
                errdefer self.allocator.free(tool_name_copy);
                const command_copy = try self.allocator.dupe(u8, card.command);
                errdefer self.allocator.free(command_copy);
                try self.active_ui_phase.tool.nested.ensureUnusedCapacity(self.allocator, 1);
                const entry_idx = try app.upsertToolCard(null, try card.clone(app.allocator));
                self.active_ui_phase.tool.nested.appendAssumeCapacity(.{
                    .tool_name = tool_name_copy,
                    .command = command_copy,
                    .depth = card.depth,
                    .entry_index = entry_idx,
                });
            },
            .nested_tool_finished => |card| {
                if (std.mem.startsWith(u8, card.tool_name, codemode_mod.job_card_prefix)) {
                    _ = try app.upsertToolCard(null, try card.clone(app.allocator));
                    return;
                }
                if (self.active_ui_phase == .tool) {
                    const nested = &self.active_ui_phase.tool.nested;
                    for (nested.items, 0..) |slot, i| {
                        if (!slot.matches(card)) continue;
                        _ = try app.upsertToolCard(slot.entry_index, try card.clone(app.allocator));
                        const removed = nested.orderedRemove(i);
                        removed.deinit(self.allocator);
                        return;
                    }
                }
                _ = try app.upsertToolCard(null, try card.clone(app.allocator));
            },
            .delegation_queued => |queued| try app.appendDelegationQueued(queued),
            .handoff_sent => |handoff| try app.appendHandoffSent(handoff.id, handoff.title),
            .handoff_reported => |handoff| try applyHandoffReport(app, handoff.store, handoff.event, handoff.transcript_committed),
            .pending_inputs => |counts| app.pending_inputs = counts,
            .queued_user_dequeued => |count| _ = app.markQueuedUsersProcessed(count),
        }
    }

    pub fn applyHandoffReport(app: *App, store: *delegation_store.Store, event: delegation_store.ReadyHandoff, transcript_committed: bool) error{OutOfMemory}!void {
        _ = store.finishReadyReport(event, transcript_committed) catch {
            try app.appendNotice("The worker report is visible, but its Work status could not be updated.");
        };
    }

    pub fn applyResult(
        self: *Session,
        app: *App,
        result: TurnError!ChatResponse,
    ) error{OutOfMemory}!void {
        return self.applyResultWithDetail(app, result, null, true, true);
    }

    fn appendTurnError(self: *Session, app: *App, message: []const u8) error{OutOfMemory}!void {
        const index = app.entryCount();
        try app.appendNotice(message);
        self.turn_completion = .{ .error_entry = index };
    }

    pub fn applyResultWithDetail(
        self: *Session,
        app: *App,
        result: TurnError!ChatResponse,
        error_detail: ?[]const u8,
        has_initial_user: bool,
        record_assistant_history: bool,
    ) error{OutOfMemory}!void {
        defer app.setBusy(false);
        const reasoning_index = self.reasoning_entry_index;
        const stream_index = self.streaming_entry_index;
        self.resetTurnEntries();

        const response = result catch |err| {
            if (err == error.StreamInterrupted) {
                if (stream_index) |index| app.removeEntry(index);
            }
            app.finalizeRunningToolCards(true);
            app.clearQueuedUsers();
            if (has_initial_user) self.popLastMessage();
            if (self.use_acp) {
                if (self.acp) |acp| {
                    if (acp.lastErrorMessage()) |detail| {
                        if (detail.len > 0) {
                            const formatted = try std.fmt.allocPrint(self.allocator, "[error: {s}: {s}]", .{ acp.backend.name(), detail });
                            defer self.allocator.free(formatted);
                            return self.appendTurnError(app, formatted);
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
                    return self.appendTurnError(app, formatted);
                }
            }
            const message = switch (err) {
                error.EventLogWriteFailed => log_write_message,
                error.BashOutcomeUnknown => "[error: Bash outcome unknown; not retried. Restart to see the event offset.]",
                else => |provider_err| formatProviderError(provider_err),
            };
            return self.appendTurnError(app, message);
        };
        defer response.deinit(self.allocator);
        app.finalizeRunningToolCards(false);
        app.clearQueuedUsers();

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

        if (record_assistant_history) try self.appendHistory(.assistant, response.text);
        const reply_index = stream_index orelse app.entryCount();
        if (stream_index) |index| {
            try app.setEntryText(index, response.text);
        } else {
            try app.appendEntry(.assistant_prose, response.text);
        }
        self.turn_completion = .{ .reply_entry = reply_index };
    }

    pub fn cancelPendingTurn(self: *Session, app: *App, has_initial_user: bool) error{OutOfMemory}!void {
        self.resetTurnEntries();
        if (has_initial_user) self.popLastMessage();
        app.finalizeRunningToolCards(true);
        app.clearQueuedUsers();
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

    pub fn appendUserHistory(self: *Session, text: []const u8, attachments: []const image.Attachment) error{OutOfMemory}!void {
        const message = try OwnedMessage.createUser(self.allocator, text, attachments);
        errdefer message.deinit(self.allocator);
        try self.history.append(self.allocator, message);
        self.history_version +%= 1;
    }

    pub fn appendHistory(self: *Session, role: Role, content: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, content);
        const msg = try OwnedMessage.create(self.allocator, role, owned, &.{}, null, null);
        errdefer msg.deinit(self.allocator);
        try self.history.append(self.allocator, msg);
        self.history_version +%= 1;
    }

    pub fn appendOwnedMessages(self: *Session, items: []const OwnedMessage) error{OutOfMemory}!void {
        for (items) |item| {
            const copy = try item.clone(self.allocator);
            errdefer copy.deinit(self.allocator);
            try self.history.append(self.allocator, copy);
        }
        if (items.len > 0) self.history_version +%= 1;
    }

    pub fn replaceHistory(self: *Session, items: []const OwnedMessage) error{OutOfMemory}!void {
        var next: std.ArrayList(OwnedMessage) = .empty;
        errdefer {
            for (next.items) |msg| msg.deinit(self.allocator);
            next.deinit(self.allocator);
        }
        try next.ensureUnusedCapacity(self.allocator, items.len);
        for (items) |item| {
            next.appendAssumeCapacity(try item.clone(self.allocator));
        }
        for (self.history.items) |message| {
            message.deinit(self.allocator);
        }
        self.history.deinit(self.allocator);
        self.history = next;
        self.history_version +%= 1;
    }

    pub fn discardLastHistoryMessage(self: *Session) void {
        self.popLastMessage();
    }

    fn popLastMessage(self: *Session) void {
        if (self.history.pop()) |removed| {
            removed.deinit(self.allocator);
            self.history_version +%= 1;
        }
    }
};

fn formatProviderErrorLabel(err: ChatProvider.Error) []const u8 {
    return switch (err) {
        error.Unavailable => "provider unavailable",
        error.Unauthorized => "unauthorized",
        error.RateLimited => "rate limited",
        error.InvalidResponse => "invalid response",
        error.StreamInterrupted => "provider response interrupted",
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
        error.StreamInterrupted => "[error: provider response interrupted]",
        error.Cancelled => "[error: cancelled]",
        error.OutOfMemory => "[error: out of memory]",
    };
}

fn typeText(app: *App, text: []const u8) void {
    for (text) |byte| app.addPendingByte(byte);
}

fn submitTestTurn(io: std.Io, session: *Session, app: *App, provider: ChatProvider) !void {
    const turn_worker = @import("turn_worker.zig");
    var worker = turn_worker.TurnWorker.init(session.allocator);
    defer worker.deinit();
    try std.testing.expect(try worker.start(io, session, app, provider));
    try turn_worker.waitForTestTurn(&worker, session, app);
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
    try submitTestTurn(io, &session, &app, fake.chatProvider());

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
    try submitTestTurn(io, &session, &app, fake.chatProvider());

    typeText(&app, "follow up");
    try submitTestTurn(io, &session, &app, fake.chatProvider());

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
    try submitTestTurn(io, &session, &app, fake.chatProvider());
    try std.testing.expectEqualStrings("[error: provider unavailable]", app.entryText(app.entryCount() - 1));

    typeText(&app, "attempt two");
    try submitTestTurn(io, &session, &app, fake.chatProvider());

    const retry_messages = fake.recordedMessages(1);
    try std.testing.expectEqual(@as(usize, 1), retry_messages.len);
    try std.testing.expectEqualStrings("attempt two", retry_messages[0].content);
    try std.testing.expectEqualStrings("back online", app.copyLatest().?);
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
    try submitTestTurn(io, &session, &app, fake.chatProvider());

    try app.prepareLayout(window.cols);
    const clause_row: usize = 7;
    try std.testing.expect(app.handleMouse(window, .press, clause_row, 2));
    try std.testing.expect(app.handleMouse(window, .drag, clause_row, 27));
    try std.testing.expect(app.handleMouse(window, .release, clause_row, 27));
    typeText(&app, "what if fsync fails?");
    try std.testing.expect(try app.pinSelectionNote());

    try submitTestTurn(io, &session, &app, fake.chatProvider());

    const second_call = fake.recordedMessages(1);
    try std.testing.expectEqual(@as(usize, 3), second_call.len);
    try std.testing.expect(std.mem.indexOf(u8, second_call[2].content, "Regarding \"before it starts the shell\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_call[2].content, "what if fsync fails?") != null);
    try std.testing.expectEqual(@as(usize, 0), app.pendingAnnotationCount());
    try std.testing.expectEqualStrings("Sent 1 note", app.entryText(3));
    try std.testing.expectEqualStrings("Updated to surface fsync errors cleanly.", app.copyLatest().?);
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
    try submitTestTurn(io, &session, &app, fake.chatProvider());

    try std.testing.expectEqual(@as(usize, 4), fake.recordedCount());
    const third_call = fake.recordedMessages(2);
    try std.testing.expect(std.mem.indexOf(u8, third_call[third_call.len - 1].content, "#1: check zig version") != null);
    try std.testing.expectEqualStrings("Zig version is 0.17.1.", app.copyLatest().?);
    try std.testing.expectEqual(@as(usize, 0), app.pending_inputs.held);
    try std.testing.expectEqual(@as(usize, 0), app.pending_inputs.parked);
}

fn makeTestToolCard(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    command: []const u8,
    output: []const u8,
    state: @import("../tui/tool_card.zig").ToolState,
    depth: u8,
) !tools_mod.ToolCard {
    const name_copy = try allocator.dupe(u8, tool_name);
    errdefer allocator.free(name_copy);
    const reasoning_copy = try allocator.dupe(u8, "");
    errdefer allocator.free(reasoning_copy);
    const cmd_copy = try allocator.dupe(u8, command);
    errdefer allocator.free(cmd_copy);
    const out_copy = try allocator.dupe(u8, output);
    return .{
        .tool_name = name_copy,
        .reasoning = reasoning_copy,
        .command = cmd_copy,
        .output = out_copy,
        .state = state,
        .depth = depth,
    };
}

test "concurrent nested tool cards finish out of order without clobbering or stranding running cards" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();

    const parent_start = try makeTestToolCard(allocator, "codemode", "Promise.all([bash(), mcp()])", "", .running, 0);
    defer parent_start.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .tool_started = parent_start });

    const bash_a_start = try makeTestToolCard(allocator, "bash", "echo a", "", .running, 1);
    defer bash_a_start.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_started = bash_a_start });

    const mcp_start = try makeTestToolCard(allocator, "mcp", "srv.lookup {}", "", .running, 1);
    defer mcp_start.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_started = mcp_start });

    const bash_b_start = try makeTestToolCard(allocator, "bash", "echo b", "", .running, 1);
    defer bash_b_start.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_started = bash_b_start });

    const recall_done = try makeTestToolCard(allocator, "recall", "", "1 match", .success, 1);
    defer recall_done.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_finished = recall_done });

    const mcp_done = try makeTestToolCard(allocator, "mcp", "srv.lookup {}", "mcp-ok", .success, 1);
    defer mcp_done.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_finished = mcp_done });

    const bash_a_done = try makeTestToolCard(allocator, "bash", "echo a", "a", .success, 1);
    defer bash_a_done.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_finished = bash_a_done });

    const bash_b_done = try makeTestToolCard(allocator, "bash", "echo b", "b", .failed, 1);
    defer bash_b_done.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_finished = bash_b_done });

    const parent_done = try makeTestToolCard(allocator, "codemode", "Promise.all([bash(), mcp()])", "done", .success, 0);
    defer parent_done.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .tool_finished = parent_done });

    try std.testing.expectEqual(@as(usize, 5), app.entries.items.len);
    try std.testing.expectEqual(.success, app.entries.items[0].tool_card.?.state);
    try std.testing.expectEqualStrings("echo a", app.entries.items[1].tool_card.?.command);
    try std.testing.expectEqual(.success, app.entries.items[1].tool_card.?.state);
    try std.testing.expectEqualStrings("a", app.entries.items[1].tool_card.?.output);
    try std.testing.expectEqualStrings("srv.lookup {}", app.entries.items[2].tool_card.?.command);
    try std.testing.expectEqual(.success, app.entries.items[2].tool_card.?.state);
    try std.testing.expectEqualStrings("mcp-ok", app.entries.items[2].tool_card.?.output);
    try std.testing.expectEqualStrings("echo b", app.entries.items[3].tool_card.?.command);
    try std.testing.expectEqual(.failed, app.entries.items[3].tool_card.?.state);
    try std.testing.expectEqualStrings("b", app.entries.items[3].tool_card.?.output);
    try std.testing.expectEqualStrings("recall", app.entries.items[4].tool_card.?.tool_name);
    try std.testing.expectEqual(.success, app.entries.items[4].tool_card.?.state);
    try std.testing.expectEqual(ActiveUiPhase.idle, session.active_ui_phase);
}

test "concurrent identical nested tool commands update both cards in FIFO order" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();

    const start1 = try makeTestToolCard(allocator, "bash", "sleep 1", "", .running, 1);
    defer start1.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_started = start1 });

    const start2 = try makeTestToolCard(allocator, "bash", "sleep 1", "", .running, 1);
    defer start2.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_started = start2 });

    const done1 = try makeTestToolCard(allocator, "bash", "sleep 1", "first", .success, 1);
    defer done1.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_finished = done1 });

    const done2 = try makeTestToolCard(allocator, "bash", "sleep 1", "second", .success, 1);
    defer done2.deinit(allocator);
    try session.applyUiUpdate(&app, .{ .nested_tool_finished = done2 });

    try std.testing.expectEqual(@as(usize, 2), app.entries.items.len);
    try std.testing.expectEqual(.success, app.entries.items[0].tool_card.?.state);
    try std.testing.expectEqualStrings("first", app.entries.items[0].tool_card.?.output);
    try std.testing.expectEqual(.success, app.entries.items[1].tool_card.?.state);
    try std.testing.expectEqualStrings("second", app.entries.items[1].tool_card.?.output);
}
