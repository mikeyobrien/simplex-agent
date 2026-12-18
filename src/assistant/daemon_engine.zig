const std = @import("std");
const builtin = @import("builtin");
const event_log = @import("../journal/event_log.zig");
const acp_client_mod = @import("../acp/client.zig");
const app_mod = @import("../tui/app.zig");
const better_prompt_mod = @import("../agent/better_prompt.zig");
const chat_mod = @import("../agent/chat.zig");
const commands_mod = @import("../agent/commands.zig");
const daemon_hub_mod = @import("daemon_hub.zig");
const image_mod = @import("../image.zig");
const provider_mod = @import("../providers/provider.zig");
const runner_mod = @import("runner.zig");
const side_chat_mod = @import("side_chat.zig");
const stdio_rpc = @import("../stdio_rpc.zig");
const store_mod = @import("store.zig");
const turn_worker_mod = @import("../agent/turn_worker.zig");
const wake_pipe_mod = @import("../tui/wake_pipe.zig");

const Allocator = std.mem.Allocator;
const App = app_mod.App;
const AssistantRunner = runner_mod.AssistantRunner;
const ChatProvider = provider_mod.ChatProvider;
const Io = std.Io;
const Session = chat_mod.Session;
const SurfaceHub = daemon_hub_mod.SurfaceHub;
const TurnWorker = turn_worker_mod.TurnWorker;
const WakePipe = wake_pipe_mod.WakePipe;

pub const UserProfileSync = struct {
    ctx: *anyopaque,
    sync: *const fn (ctx: *anyopaque) error{OutOfMemory}!void,
};

pub const CommandExecutor = struct {
    ctx: *anyopaque,
    execute: *const fn (ctx: *anyopaque, input: []const u8, provider_out: ?*ChatProvider) error{OutOfMemory}!commands_mod.Result,
};

pub const MetadataHook = struct {
    ctx: *anyopaque,
    refresh: *const fn (ctx: *anyopaque) error{OutOfMemory}!void,
};

pub const SetupNoticeHook = struct {
    ctx: *anyopaque,
    current: *const fn (ctx: *anyopaque) ?[]const u8,
};

pub const ModelHook = struct {
    ctx: *anyopaque,
    list_models: ?*const fn (ctx: *anyopaque, allocator: Allocator) Allocator.Error!?[][]u8 = null,
    set_model: ?*const fn (
        ctx: *anyopaque,
        allocator: Allocator,
        model_opt: ?[]const u8,
        effort_opt: ?[]const u8,
        provider_out: *ChatProvider,
    ) Allocator.Error!daemon_hub_mod.ModelSelectionResult = null,
};

const ModelRequest = struct {
    const Operation = union(enum) {
        list,
        select: struct {
            model: ?[]const u8,
            effort: ?[]const u8,
        },
    };

    const Result = union(enum) {
        list: Allocator.Error!?[][]u8,
        select: Allocator.Error!daemon_hub_mod.ModelSelectionResult,
    };

    const State = enum { queued, in_flight, completed, cancelled };

    allocator: Allocator,
    operation: Operation,
    deadline: Io.Clock.Timestamp,
    changed: Io.Condition = .init,
    state: State = .queued,
    result: Result = undefined,
};

const model_queue_timeout = Io.Duration.fromSeconds(5);
const model_busy_message = "Cannot switch model or effort while a foreground turn is running.";
const model_provider_busy_message = "Cannot switch model until the previous foreground work has stopped.";

const PendingSubmit = struct {
    prompt: []u8,
    attachments: []daemon_hub_mod.UploadedAttachment = &.{},

    fn deinit(self: PendingSubmit, allocator: Allocator) void {
        allocator.free(self.prompt);
        daemon_hub_mod.freeAttachments(allocator, self.attachments);
    }
};

const PreparedSubmit = struct {
    display_text: []u8,
    model_text: []u8,
    images: []image_mod.Attachment,

    fn deinit(self: PreparedSubmit, allocator: Allocator) void {
        allocator.free(self.display_text);
        allocator.free(self.model_text);
        image_mod.free(allocator, self.images);
    }
};

const DaemonCommand = union(enum) {
    submit: struct {
        prompt: []u8,
        attachments: []daemon_hub_mod.UploadedAttachment = &.{},
        client_id: []u8,
    },
    cancel_turn: struct {
        client_id: []u8,
    },
    deepen_start: struct {
        draft: []u8,
        draft_rev: u64,
        client_id: []u8,
    },
    deepen_cancel: struct {
        client_id: []u8,
    },

    fn deinit(self: DaemonCommand, allocator: Allocator) void {
        switch (self) {
            .submit => |s| {
                allocator.free(s.prompt);
                daemon_hub_mod.freeAttachments(allocator, s.attachments);
                allocator.free(s.client_id);
            },
            .cancel_turn => |c| allocator.free(c.client_id),
            .deepen_start => |d| {
                allocator.free(d.draft);
                allocator.free(d.client_id);
            },
            .deepen_cancel => |c| allocator.free(c.client_id),
        }
    }
};

const AttentionKey = struct {
    seq: usize,
    rev: u64,
};

fn sliceHash(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

const TrackedToolCard = struct {
    hub_entry_id: u64,
    state: app_mod.ToolState,
    reasoning_len: usize,
    reasoning_hash: u64,
    output_len: usize,
    output_hash: u64,
    command_len: usize,
    command_hash: u64,
    exit_code: ?i32,
    elapsed_ms: u64,

    fn fromCard(hub_entry_id: u64, card: app_mod.ToolCard) TrackedToolCard {
        return .{
            .hub_entry_id = hub_entry_id,
            .state = card.state,
            .reasoning_len = card.reasoning.len,
            .reasoning_hash = sliceHash(card.reasoning),
            .output_len = card.output.len,
            .output_hash = sliceHash(card.output),
            .command_len = card.command.len,
            .command_hash = sliceHash(card.command),
            .exit_code = card.exit_code,
            .elapsed_ms = card.elapsed_ms,
        };
    }

    fn differsFrom(self: TrackedToolCard, card: app_mod.ToolCard) bool {
        return self.state != card.state or
            self.reasoning_len != card.reasoning.len or
            self.reasoning_hash != sliceHash(card.reasoning) or
            self.output_len != card.output.len or
            self.output_hash != sliceHash(card.output) or
            self.command_len != card.command.len or
            self.command_hash != sliceHash(card.command) or
            self.exit_code != card.exit_code or
            (card.state != .running and self.elapsed_ms != card.elapsed_ms);
    }
};

const TurnPhase = enum {
    idle,
    thinking,
    streaming,
    running_tools,
};

pub const HubMirror = struct {
    allocator: Allocator,
    synced_entry_count: usize = 0,
    skipped_entries: std.AutoHashMapUnmanaged(usize, void) = .empty,
    active_stream_idx: ?usize = null,
    sent_stream_len: usize = 0,
    active_reasoning_idx: ?usize = null,
    sent_reasoning_len: usize = 0,
    tool_cards: std.AutoHashMapUnmanaged(usize, TrackedToolCard) = .empty,
    last_busy: bool = false,
    last_phase: TurnPhase = .idle,
    last_model: ?[]u8 = null,
    last_effort: ?[]u8 = null,
    last_layout_mode: ?[]u8 = null,
    last_tool_reasoning_mode: ?[]u8 = null,
    last_tool_reasoning_lines: ?usize = null,
    display_synced: bool = false,

    pub fn init(allocator: Allocator) HubMirror {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *HubMirror) void {
        self.skipped_entries.deinit(self.allocator);
        self.tool_cards.deinit(self.allocator);
        if (self.last_model) |m| self.allocator.free(m);
        if (self.last_effort) |e| self.allocator.free(e);
        if (self.last_layout_mode) |l| self.allocator.free(l);
        if (self.last_tool_reasoning_mode) |t| self.allocator.free(t);
    }

    pub fn markInitialEntriesSynced(self: *HubMirror, app: *const App, hub: *SurfaceHub) Allocator.Error!void {
        for (app.entries.items, 0..) |entry, idx| {
            if (entry.kind == .tool_card) {
                if (entry.tool_card) |card| {
                    const hub_id = try hub.appendToolCard(toolCardView(card));
                    try self.tool_cards.put(self.allocator, idx, TrackedToolCard.fromCard(hub_id, card));
                } else {
                    _ = try hub.appendEntry("notice", entry.text);
                }
            } else {
                try self.publishFinalEntry(entry, hub);
            }
        }
        self.synced_entry_count = app.entries.items.len;
        self.skipped_entries.clearRetainingCapacity();
        _ = try self.syncMetadata(app, hub);
    }

    pub fn skipPublishedEntry(self: *HubMirror, expected_index: usize) Allocator.Error!void {
        if (expected_index < self.synced_entry_count) return;
        if (self.synced_entry_count == expected_index) {
            self.synced_entry_count = expected_index + 1;
            while (self.skipped_entries.fetchRemove(self.synced_entry_count) != null) {
                self.synced_entry_count += 1;
            }
            return;
        }
        try self.skipped_entries.put(self.allocator, expected_index, {});
    }

    pub fn resetActiveStreams(self: *HubMirror) void {
        self.active_stream_idx = null;
        self.sent_stream_len = 0;
        self.active_reasoning_idx = null;
        self.sent_reasoning_len = 0;
    }

    pub fn sync(self: *HubMirror, app: *const App, session: *const Session, hub: *SurfaceHub) Allocator.Error!void {
        const meta_changed = try self.syncMetadata(app, hub);

        if (app.entries.items.len < self.synced_entry_count or
            (app.entries.items.len == 0 and self.skipped_entries.count() > 0))
        {
            self.synced_entry_count = 0;
            self.skipped_entries.clearRetainingCapacity();
            self.resetActiveStreams();
            self.tool_cards.clearRetainingCapacity();
            try hub.clearEntries();
        }

        if (session.reasoning_entry_index) |r_idx| {
            if (r_idx < app.entries.items.len) {
                if (self.active_reasoning_idx != r_idx) {
                    self.active_reasoning_idx = r_idx;
                    self.sent_reasoning_len = 0;
                }
                const txt = app.entries.items[r_idx].text;
                if (txt.len > self.sent_reasoning_len) {
                    const reset = self.sent_reasoning_len == 0;
                    try hub.publishStreamDelta(.reasoning, txt[self.sent_reasoning_len..], reset);
                    self.sent_reasoning_len = txt.len;
                }
            }
        }

        if (session.streaming_entry_index) |s_idx| {
            if (s_idx < app.entries.items.len) {
                if (self.active_stream_idx != s_idx) {
                    self.active_stream_idx = s_idx;
                    self.sent_stream_len = 0;
                }
                const txt = app.entries.items[s_idx].text;
                if (txt.len > self.sent_stream_len) {
                    const reset = self.sent_stream_len == 0;
                    try hub.publishStreamDelta(.text, txt[self.sent_stream_len..], reset);
                    self.sent_stream_len = txt.len;
                }
            }
        }

        while (self.synced_entry_count < app.entries.items.len) {
            const idx = self.synced_entry_count;
            if (self.skipped_entries.fetchRemove(idx) != null) {
                self.synced_entry_count += 1;
                continue;
            }
            if (session.streaming_entry_index != null and session.streaming_entry_index.? == idx) break;
            if (session.reasoning_entry_index != null and
                session.reasoning_entry_index.? == idx and
                session.streaming_entry_index == null and
                app.isBusy() and
                app.busyPhase() == .thinking)
            {
                break;
            }

            const entry = app.entries.items[idx];
            if (entry.kind == .tool_card) {
                if (entry.tool_card) |card| {
                    const view = toolCardView(card);
                    const hub_id = try hub.appendToolCard(view);
                    try self.tool_cards.put(self.allocator, idx, TrackedToolCard.fromCard(hub_id, card));
                } else {
                    _ = try hub.appendEntry("notice", entry.text);
                }
            } else {
                try self.publishFinalEntry(entry, hub);
                if (self.active_stream_idx != null and self.active_stream_idx.? == idx) {
                    self.active_stream_idx = null;
                    self.sent_stream_len = 0;
                    try hub.publishStreamDelta(.text, "", true);
                }
                if (self.active_reasoning_idx != null and self.active_reasoning_idx.? == idx) {
                    self.active_reasoning_idx = null;
                    self.sent_reasoning_len = 0;
                    try hub.publishStreamDelta(.reasoning, "", true);
                }
            }
            self.synced_entry_count += 1;
        }

        var has_running_tool = false;
        var tool_iter = self.tool_cards.iterator();
        while (tool_iter.next()) |kv| {
            const idx = kv.key_ptr.*;
            if (idx >= app.entries.items.len) continue;
            const entry = app.entries.items[idx];
            const card = entry.tool_card orelse continue;
            if (card.state == .running) has_running_tool = true;
            const tracked = kv.value_ptr;
            if (tracked.differsFrom(card)) {
                try hub.updateToolCard(tracked.hub_entry_id, toolCardView(card));
                tracked.* = TrackedToolCard.fromCard(tracked.hub_entry_id, card);
            }
        }

        const busy = app.isBusy();
        const phase: TurnPhase = if (!busy)
            .idle
        else if (has_running_tool)
            .running_tools
        else if (session.streaming_entry_index != null)
            .streaming
        else
            .thinking;

        if (!busy) {
            self.resetActiveStreams();
        }
        if (busy != self.last_busy or phase != self.last_phase or meta_changed) {
            try hub.setTurnState(busy, @tagName(phase));
            self.last_busy = busy;
            self.last_phase = phase;
        }
    }

    fn syncMetadata(self: *HubMirror, app: *const App, hub: *SurfaceHub) Allocator.Error!bool {
        var changed = false;

        const model = app.model_label orelse "default";
        const effort = app.effort_label orelse "medium";
        const model_same = if (self.last_model) |m| std.mem.eql(u8, m, model) else false;
        const effort_same = if (self.last_effort) |e| std.mem.eql(u8, e, effort) else false;
        if (!model_same or !effort_same) {
            try hub.setMetadata(model, effort);
            const model_copy = try self.allocator.dupe(u8, model);
            errdefer self.allocator.free(model_copy);
            const effort_copy = try self.allocator.dupe(u8, effort);
            if (self.last_model) |old| self.allocator.free(old);
            if (self.last_effort) |old| self.allocator.free(old);
            self.last_model = model_copy;
            self.last_effort = effort_copy;
            changed = true;
        }

        const layout_mode = app.layout_mode.name();
        const tool_reasoning_mode = app.tool_reasoning_mode.name();
        const tool_reasoning_lines = app.tool_reasoning_lines;
        const layout_same = if (self.last_layout_mode) |l| std.mem.eql(u8, l, layout_mode) else false;
        const tool_reasoning_same = if (self.last_tool_reasoning_mode) |t| std.mem.eql(u8, t, tool_reasoning_mode) else false;
        const lines_same = self.display_synced and self.last_tool_reasoning_lines == tool_reasoning_lines;
        if (!layout_same or !tool_reasoning_same or !lines_same) {
            try hub.setDisplayConfig(layout_mode, tool_reasoning_mode, tool_reasoning_lines);
            const layout_copy = try self.allocator.dupe(u8, layout_mode);
            errdefer self.allocator.free(layout_copy);
            const tool_reasoning_copy = try self.allocator.dupe(u8, tool_reasoning_mode);
            if (self.last_layout_mode) |old| self.allocator.free(old);
            if (self.last_tool_reasoning_mode) |old| self.allocator.free(old);
            self.last_layout_mode = layout_copy;
            self.last_tool_reasoning_mode = tool_reasoning_copy;
            self.last_tool_reasoning_lines = tool_reasoning_lines;
            self.display_synced = true;
            changed = true;
        }

        return changed;
    }

    fn publishFinalEntry(_: *HubMirror, entry: app_mod.Entry, hub: *SurfaceHub) Allocator.Error!void {
        switch (entry.kind) {
            .user_prose => _ = try hub.appendEntry("user", entry.text),
            .assistant_prose => _ = try hub.appendEntry("assistant", entry.text),
            .assistant_reasoning => _ = try hub.appendEntry("reasoning", entry.text),
            .literal => _ = try hub.appendEntry("notice", entry.text),
            .turn_summary => _ = try hub.appendEntry("turn_summary", entry.text),
            .handoff_sent => _ = try hub.appendEntry("handoff_sent", entry.text),
            .delegation_queued => _ = try hub.appendEntryWithDelegation("delegation_queued", entry.text, entry.delegation_id),
            .tool_card => {
                if (entry.tool_card) |card| {
                    _ = try hub.appendToolCard(toolCardView(card));
                } else {
                    _ = try hub.appendEntry("notice", entry.text);
                }
            },
        }
    }

    fn toolCardView(card: app_mod.ToolCard) daemon_hub_mod.ToolCardView {
        return .{
            .tool_name = card.tool_name,
            .reasoning = card.reasoning,
            .command = card.command,
            .output = card.output,
            .state = @tagName(card.state),
            .exit_code = card.exit_code,
            .started_at_ms = card.started_at_ms,
            .elapsed_ms = card.elapsed_ms,
            .depth = card.depth,
        };
    }
};

pub const DaemonEngine = struct {
    allocator: Allocator,
    io: Io,
    runner: *AssistantRunner,
    session: *Session,
    worker: *TurnWorker,
    app: *App,
    provider: ChatProvider,
    acp_client: ?*acp_client_mod.AcpClient = null,
    user_profile_sync: ?UserProfileSync = null,
    command_executor: ?CommandExecutor = null,
    metadata_hook: ?MetadataHook = null,
    setup_notice_hook: ?SetupNoticeHook = null,
    model_hook: ?ModelHook = null,
    setup_notice: ?[]const u8 = null,
    external_stop: ?*const std.atomic.Value(bool) = null,
    command_pipe: WakePipe,
    cmd_mutex: Io.Mutex = .init,
    pending_cmds: std.ArrayList(DaemonCommand) = .empty,
    model_requests: std.ArrayList(*ModelRequest) = .empty,
    model_queue_closed: bool = false,
    pending_submits: std.ArrayList(PendingSubmit) = .empty,
    pending_submit_count: std.atomic.Value(usize) = .init(0),
    foreground_busy: std.atomic.Value(bool) = .init(false),
    shutdown_requested: std.atomic.Value(bool) = .init(false),
    deepen: better_prompt_mod.DeepenWorker = .{},
    deepen_origin_rev: ?u64 = null,
    mirror: HubMirror,
    test_stop_before_mirror: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},
    last_work_version: u64 = 0,
    attention_snapshot_version: ?u64 = null,
    shown_attention: std.AutoHashMapUnmanaged(u64, AttentionKey) = .empty,
    side_chat_provider_factory: ?side_chat_mod.ProviderFactory = null,
    side_chat_pool: ?*side_chat_mod.SideChatPool = null,
    fork_cache_mutex: Io.Mutex = .init,
    fork_cache_system_prompt: ?[]u8 = null,
    fork_cache_history: []chat_mod.OwnedMessage = &.{},
    fork_cache_tools: []const provider_mod.ToolDefinition = &.{},
    fork_cache_reasoning_effort: ?provider_mod.ReasoningEffort = null,
    fork_cache_context_window_tokens: ?usize = null,
    fork_cache_prompt_cache_key: ?[]u8 = null,
    fork_cache_synced_version: u64 = 0,
    fork_cache_initialized: bool = false,

    pub const InitOptions = struct {
        runner: *AssistantRunner,
        session: *Session,
        worker: *TurnWorker,
        app: *App,
        provider: ChatProvider,
        acp_client: ?*acp_client_mod.AcpClient = null,
        user_profile_sync: ?UserProfileSync = null,
        command_executor: ?CommandExecutor = null,
        metadata_hook: ?MetadataHook = null,
        setup_notice_hook: ?SetupNoticeHook = null,
        model_hook: ?ModelHook = null,
        setup_notice: ?[]const u8 = null,
        external_stop: ?*const std.atomic.Value(bool) = null,
        side_chat_provider_factory: ?side_chat_mod.ProviderFactory = null,
    };

    pub fn init(allocator: Allocator, io: Io, opts: InitOptions) DaemonEngine {
        return .{
            .allocator = allocator,
            .io = io,
            .runner = opts.runner,
            .session = opts.session,
            .worker = opts.worker,
            .app = opts.app,
            .provider = opts.provider,
            .acp_client = opts.acp_client,
            .user_profile_sync = opts.user_profile_sync,
            .command_executor = opts.command_executor,
            .metadata_hook = opts.metadata_hook,
            .setup_notice_hook = opts.setup_notice_hook,
            .model_hook = opts.model_hook,
            .setup_notice = opts.setup_notice,
            .external_stop = opts.external_stop,
            .side_chat_provider_factory = opts.side_chat_provider_factory,
            .command_pipe = WakePipe.init(),
            .mirror = HubMirror.init(allocator),
            .last_work_version = opts.runner.store.currentVersion(),
        };
    }

    pub fn deinit(self: *DaemonEngine) void {
        self.closeModelQueue();
        self.runner.setDaemonCallbacks(.{});
        if (self.runner.surfaceHub()) |hub| {
            hub.setSideChatBridge(null);
            hub.setTranscriptJournal(null);
        }
        if (self.side_chat_pool) |pool| {
            pool.deinit();
            self.allocator.destroy(pool);
            self.side_chat_pool = null;
        }
        self.clearForkCache();
        self.deepen.deinit(self.allocator);
        self.cmd_mutex.lockUncancelable(self.io);
        for (self.pending_cmds.items) |cmd| cmd.deinit(self.allocator);
        self.pending_cmds.deinit(self.allocator);
        self.model_requests.deinit(self.allocator);
        self.cmd_mutex.unlock(self.io);
        self.clearPendingSubmits();
        self.pending_submits.deinit(self.allocator);
        self.shown_attention.deinit(self.allocator);
        self.mirror.deinit();
        self.command_pipe.deinit();
    }

    pub fn attachToRunner(self: *DaemonEngine) Allocator.Error!void {
        try self.refreshForkCache();
        try self.ensureSideChatPool();
        if (self.runner.surfaceHub()) |hub| {
            try self.mirror.markInitialEntriesSynced(self.app, hub);
            hub.setTranscriptJournal(self.session.journal);
            if (self.side_chat_pool) |pool| {
                pool.setEventSink(.{
                    .ctx = hub,
                    .publish = publishSideChatToHub,
                });
            }
            hub.setSideChatBridge(.{
                .ctx = self,
                .on_start = sideChatStartBridge,
                .on_message = sideChatMessageBridge,
                .on_cancel = sideChatCancelBridge,
                .on_escalate = sideChatEscalateBridge,
                .on_close = sideChatCloseBridge,
                .on_undo_close = sideChatUndoCloseBridge,
                .on_erase = sideChatEraseBridge,
                .on_promote = sideChatPromoteBridge,
                .on_list = sideChatListBridge,
                .on_get = sideChatGetBridge,
                .on_snapshot_array = sideChatSnapshotArrayBridge,
            });
        }
        self.runner.setDaemonCallbacks(.{
            .ctx = self,
            .on_submit = onSubmitCallback,
            .on_cancel_turn = onCancelTurnCallback,
            .on_deepen_start = onDeepenStartCallback,
            .on_deepen_cancel = onDeepenCancelCallback,
            .on_shutdown = onShutdownCallback,
            .on_list_models = onListModelsCallback,
            .on_set_model = onSetModelCallback,
        });
    }

    pub fn shouldStop(self: *const DaemonEngine) bool {
        if (self.shutdown_requested.load(.acquire)) return true;
        if (self.external_stop) |flag| {
            if (flag.load(.acquire)) return true;
        }
        return false;
    }

    pub fn requestStop(self: *DaemonEngine) void {
        self.shutdown_requested.store(true, .release);
        self.closeModelQueue();
        self.command_pipe.notify();
    }

    pub fn wakeWriteFd(self: *const DaemonEngine) std.posix.fd_t {
        return self.command_pipe.write_fd;
    }

    pub fn run(self: *DaemonEngine) !void {
        defer self.closeModelQueue();
        try self.step();
        while (!self.shouldStop()) {
            self.waitForActivity(100);
            try self.step();
        }
        if (self.deepen.isBusy()) {
            if (self.deepen.cancel(self.allocator) catch null) |orig| self.allocator.free(orig);
        }
        if (self.worker.isBusy()) {
            _ = self.worker.cancel(self.session, self.app) catch {};
        }
    }

    pub fn step(self: *DaemonEngine) !void {
        self.command_pipe.drain();
        self.runner.drainWake();

        try self.processPendingCommands();
        try self.pollDeepen();

        if (try self.worker.pollCompletion(self.session, self.app)) {
            if (self.metadata_hook) |hook| {
                hook.refresh(hook.ctx) catch {};
            }
        }
        try self.drainPendingSubmits();

        const current_work_version = self.runner.store.currentVersion();
        if (current_work_version != self.last_work_version) {
            self.last_work_version = current_work_version;
            self.runner.notifyControlSocketWorkUpdate();
        }

        try self.showWorkAttention();
        try self.dispatchReadyHandoffs();

        const post_work_version = self.runner.store.currentVersion();
        if (post_work_version != self.last_work_version) {
            self.last_work_version = post_work_version;
            self.runner.notifyControlSocketWorkUpdate();
        }

        self.foreground_busy.store(self.worker.isBusy() or self.deepen.isBusy(), .release);

        if (builtin.is_test and self.test_stop_before_mirror) return error.TestInterruptedBeforeMirror;
        try self.refreshForkCache();
        if (self.runner.surfaceHub()) |hub| {
            try self.mirror.sync(self.app, self.session, hub);
        }
    }

    fn waitForActivity(self: *DaemonEngine, timeout_ms: i32) void {
        var pfds: [3]std.posix.pollfd = undefined;
        var count: usize = 0;

        if (self.command_pipe.readFd()) |fd| {
            pfds[count] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            count += 1;
        }
        if (self.worker.wakeFd()) |fd| {
            pfds[count] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            count += 1;
        }
        if (self.runner.wakeFd()) |fd| {
            pfds[count] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            count += 1;
        }

        if (count == 0) {
            self.io.sleep(.fromMilliseconds(@intCast(@max(timeout_ms, 1))), .awake) catch {};
            return;
        }
        _ = std.posix.poll(pfds[0..count], timeout_ms) catch 0;
    }

    fn onSubmitCallback(
        ctx: *anyopaque,
        prompt: []const u8,
        attachments: []const daemon_hub_mod.UploadedAttachmentView,
        client_id: []const u8,
        commit: daemon_hub_mod.SubmitCommit,
    ) daemon_hub_mod.SubmitError!bool {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        if (self.shouldStop()) return false;
        const prompt_copy = try self.allocator.dupe(u8, prompt);
        errdefer self.allocator.free(prompt_copy);
        const client_copy = try self.allocator.dupe(u8, client_id);
        errdefer self.allocator.free(client_copy);
        const att_copies = try daemon_hub_mod.cloneAttachments(self.allocator, attachments);
        errdefer daemon_hub_mod.freeAttachments(self.allocator, att_copies);

        self.cmd_mutex.lockUncancelable(self.io);
        {
            defer self.cmd_mutex.unlock(self.io);
            try self.pending_cmds.ensureUnusedCapacity(self.allocator, 1);
            try commit.persist();
            self.pending_cmds.appendAssumeCapacity(.{
                .submit = .{
                    .prompt = prompt_copy,
                    .attachments = att_copies,
                    .client_id = client_copy,
                },
            });
        }
        self.command_pipe.notify();
        return true;
    }

    fn onCancelTurnCallback(ctx: *anyopaque, client_id: []const u8) bool {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const client_copy = self.allocator.dupe(u8, client_id) catch return false;

        self.cmd_mutex.lockUncancelable(self.io);
        self.pending_cmds.append(self.allocator, .{
            .cancel_turn = .{ .client_id = client_copy },
        }) catch {
            self.cmd_mutex.unlock(self.io);
            self.allocator.free(client_copy);
            return false;
        };
        self.cmd_mutex.unlock(self.io);
        self.command_pipe.notify();
        return true;
    }

    fn onDeepenStartCallback(ctx: *anyopaque, draft: []const u8, draft_rev: u64, client_id: []const u8) bool {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const draft_copy = self.allocator.dupe(u8, draft) catch return false;
        const client_copy = self.allocator.dupe(u8, client_id) catch {
            self.allocator.free(draft_copy);
            return false;
        };

        self.cmd_mutex.lockUncancelable(self.io);
        self.pending_cmds.append(self.allocator, .{
            .deepen_start = .{
                .draft = draft_copy,
                .draft_rev = draft_rev,
                .client_id = client_copy,
            },
        }) catch {
            self.cmd_mutex.unlock(self.io);
            self.allocator.free(draft_copy);
            self.allocator.free(client_copy);
            return false;
        };
        self.cmd_mutex.unlock(self.io);
        self.command_pipe.notify();
        return true;
    }

    fn onDeepenCancelCallback(ctx: *anyopaque, client_id: []const u8) bool {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const client_copy = self.allocator.dupe(u8, client_id) catch return false;

        self.cmd_mutex.lockUncancelable(self.io);
        self.pending_cmds.append(self.allocator, .{
            .deepen_cancel = .{ .client_id = client_copy },
        }) catch {
            self.cmd_mutex.unlock(self.io);
            self.allocator.free(client_copy);
            return false;
        };
        self.cmd_mutex.unlock(self.io);
        self.command_pipe.notify();
        return true;
    }

    fn onShutdownCallback(ctx: *anyopaque) void {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        self.requestStop();
    }

    fn onListModelsCallback(ctx: *anyopaque, allocator: Allocator) Allocator.Error!?[][]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const result = try self.requestModelOperation(allocator, .list, model_queue_timeout) orelse return null;
        return result.list;
    }

    fn onSetModelCallback(
        ctx: *anyopaque,
        allocator: Allocator,
        model_opt: ?[]const u8,
        effort_opt: ?[]const u8,
        _: []const u8,
    ) Allocator.Error!daemon_hub_mod.ModelSelectionResult {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        if (self.foreground_busy.load(.acquire) or self.pending_submit_count.load(.acquire) > 0) {
            return makeModelError(allocator, "turn_busy", model_busy_message, "", "");
        }

        const result = try self.requestModelOperation(allocator, .{ .select = .{
            .model = model_opt,
            .effort = effort_opt,
        } }, model_queue_timeout) orelse {
            return makeModelError(allocator, "timeout", "Model switch was not started before the daemon stopped or the queue wait expired.", "", "");
        };
        return result.select;
    }

    fn requestModelOperation(
        self: *DaemonEngine,
        allocator: Allocator,
        operation: ModelRequest.Operation,
        queue_timeout: Io.Duration,
    ) Allocator.Error!?ModelRequest.Result {
        var request = ModelRequest{
            .allocator = allocator,
            .operation = operation,
            .deadline = Io.Clock.Timestamp.now(self.io, .awake).addDuration(.{ .raw = queue_timeout, .clock = .awake }),
        };
        self.cmd_mutex.lockUncancelable(self.io);
        defer self.cmd_mutex.unlock(self.io);
        if (self.model_queue_closed or self.shouldStop()) return null;
        try self.model_requests.append(self.allocator, &request);
        self.command_pipe.notify();

        while (request.state == .queued) {
            request.changed.waitTimeout(self.io, &self.cmd_mutex, .{ .deadline = request.deadline }) catch {
                if (request.state == .queued) {
                    const index = std.mem.indexOfScalar(*ModelRequest, self.model_requests.items, &request).?;
                    _ = self.model_requests.orderedRemove(index);
                    return null;
                }
            };
        }
        while (request.state == .in_flight) request.changed.waitUncancelable(self.io, &self.cmd_mutex);
        return if (request.state == .completed) request.result else null;
    }

    fn closeModelQueue(self: *DaemonEngine) void {
        self.cmd_mutex.lockUncancelable(self.io);
        defer self.cmd_mutex.unlock(self.io);
        self.model_queue_closed = true;
        for (self.model_requests.items) |request| {
            request.state = .cancelled;
            request.changed.signal(self.io);
        }
        self.model_requests.clearRetainingCapacity();
    }

    fn processModelRequests(self: *DaemonEngine, count: usize) void {
        for (0..count) |_| {
            self.cmd_mutex.lockUncancelable(self.io);
            if (self.model_requests.items.len == 0 or self.shouldStop()) {
                self.cmd_mutex.unlock(self.io);
                return;
            }
            const request = self.model_requests.orderedRemove(0);
            if (request.deadline.untilNow(self.io).raw.nanoseconds >= 0) {
                request.state = .cancelled;
                request.changed.signal(self.io);
                self.cmd_mutex.unlock(self.io);
                continue;
            }
            request.state = .in_flight;
            request.changed.signal(self.io);
            self.cmd_mutex.unlock(self.io);

            const result: ModelRequest.Result = switch (request.operation) {
                .list => .{ .list = self.executeListModels(request.allocator) },
                .select => |selection| .{ .select = self.applyModelSelection(request.allocator, selection.model, selection.effort) },
            };
            self.cmd_mutex.lockUncancelable(self.io);
            request.result = result;
            request.state = .completed;
            request.changed.signal(self.io);
            self.cmd_mutex.unlock(self.io);
        }
    }

    fn executeListModels(self: *DaemonEngine, allocator: Allocator) Allocator.Error!?[][]u8 {
        if (self.model_hook) |hook| {
            if (hook.list_models) |list_fn| {
                return try list_fn(hook.ctx, allocator);
            }
        }
        const cur = self.app.model_label orelse self.session.model_name orelse return null;
        if (cur.len == 0) return null;
        const out = try allocator.alloc([]u8, 1);
        errdefer allocator.free(out);
        out[0] = try allocator.dupe(u8, cur);
        return out;
    }

    fn applyModelSelection(
        self: *DaemonEngine,
        allocator: Allocator,
        model_opt: ?[]const u8,
        effort_opt: ?[]const u8,
    ) Allocator.Error!daemon_hub_mod.ModelSelectionResult {
        if (self.modelBusyReason(model_opt != null)) |reason| {
            return self.makeCurrentModelError(allocator, "turn_busy", reason);
        }
        if (self.model_hook) |hook| {
            if (hook.set_model) |set_fn| {
                const res = try set_fn(hook.ctx, allocator, model_opt, effort_opt, &self.provider);
                if (res.ok) {
                    if (self.metadata_hook) |meta| {
                        meta.refresh(meta.ctx) catch {};
                    }
                }
                return res;
            }
        }
        if (model_opt != null) {
            return self.makeCurrentModelError(allocator, "unsupported", "Model switching requires a configured provider bridge.");
        }
        if (effort_opt) |eff_str| {
            const parsed = provider_mod.ReasoningEffort.parse(eff_str) orelse {
                return self.makeCurrentModelError(allocator, "invalid_effort", "Invalid reasoning effort.");
            };
            self.session.reasoning_effort = parsed;
            if (self.acp_client) |acp| {
                acp.setEffort(parsed.name()) catch {};
            }
            if (!self.session.use_acp) {
                self.runner.publishNativeEffort(parsed);
            }
            self.app.setEffortLabel(parsed.name());
            const m_copy = try allocator.dupe(u8, self.app.model_label orelse "default");
            errdefer allocator.free(m_copy);
            const e_copy = try allocator.dupe(u8, parsed.name());
            return .{
                .ok = true,
                .model = m_copy,
                .effort = e_copy,
            };
        }
        return self.makeCurrentModelError(allocator, "invalid_request", "At least one of 'model' or 'effort' must be provided.");
    }

    fn modelBusyReason(self: *DaemonEngine, changes_model: bool) ?[]const u8 {
        if (self.worker.isBusy() or self.deepen.isBusy() or self.pending_submits.items.len > 0) return model_busy_message;
        if (changes_model and self.providerInUse()) return model_provider_busy_message;
        return null;
    }

    fn makeCurrentModelError(
        self: *const DaemonEngine,
        allocator: Allocator,
        code: []const u8,
        msg: []const u8,
    ) Allocator.Error!daemon_hub_mod.ModelSelectionResult {
        return makeModelError(allocator, code, msg, self.app.model_label orelse "default", self.app.effort_label orelse "medium");
    }

    fn makeModelError(
        allocator: Allocator,
        code: []const u8,
        msg: []const u8,
        model: []const u8,
        effort: []const u8,
    ) Allocator.Error!daemon_hub_mod.ModelSelectionResult {
        const m_copy = try allocator.dupe(u8, model);
        errdefer allocator.free(m_copy);
        const e_copy = try allocator.dupe(u8, effort);
        errdefer allocator.free(e_copy);
        const msg_copy = try allocator.dupe(u8, msg);
        return .{
            .ok = false,
            .code = code,
            .message = msg_copy,
            .model = m_copy,
            .effort = e_copy,
        };
    }

    fn providerInUse(self: *DaemonEngine) bool {
        return self.worker.hasInFlightThreads() or self.deepen.hasOutstandingRuns();
    }

    fn activeSetupNotice(self: *const DaemonEngine) ?[]const u8 {
        if (self.setup_notice_hook) |hook| return hook.current(hook.ctx);
        return self.setup_notice;
    }

    fn processPendingCommands(self: *DaemonEngine) !void {
        var batch: std.ArrayList(DaemonCommand) = .empty;
        defer {
            for (batch.items) |cmd| cmd.deinit(self.allocator);
            batch.deinit(self.allocator);
        }

        self.cmd_mutex.lockUncancelable(self.io);
        std.mem.swap(std.ArrayList(DaemonCommand), &self.pending_cmds, &batch);
        const model_count = self.model_requests.items.len;
        self.cmd_mutex.unlock(self.io);

        self.processModelRequests(model_count);

        for (batch.items) |cmd| {
            switch (cmd) {
                .submit => |s| try self.handleSubmit(s.prompt, s.attachments),
                .cancel_turn => try self.handleCancelTurn(),
                .deepen_start => |d| try self.handleDeepenStart(d.draft, d.draft_rev),
                .deepen_cancel => try self.handleDeepenCancel(),
            }
        }
    }

    pub fn pendingSubmitCount(self: *const DaemonEngine) usize {
        return self.pending_submit_count.load(.acquire);
    }

    fn clearPendingSubmits(self: *DaemonEngine) void {
        for (self.pending_submits.items) |item| item.deinit(self.allocator);
        self.pending_submits.clearRetainingCapacity();
        self.pending_submit_count.store(0, .release);
    }

    fn enqueuePendingSubmit(
        self: *DaemonEngine,
        trimmed: []const u8,
        attachments: []const daemon_hub_mod.UploadedAttachment,
    ) Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, trimmed);
        errdefer self.allocator.free(copy);
        const att_copies = try daemon_hub_mod.cloneOwnedAttachments(self.allocator, attachments);
        errdefer daemon_hub_mod.freeAttachments(self.allocator, att_copies);
        try self.pending_submits.append(self.allocator, .{
            .prompt = copy,
            .attachments = att_copies,
        });
        self.pending_submit_count.store(self.pending_submits.items.len, .release);
    }

    fn drainPendingSubmits(self: *DaemonEngine) !void {
        while (self.pending_submits.items.len > 0) {
            const next = self.pending_submits.items[0];
            if (!try self.tryDispatchSubmit(next.prompt, next.attachments)) break;
            _ = self.pending_submits.orderedRemove(0);
            self.pending_submit_count.store(self.pending_submits.items.len, .release);
            next.deinit(self.allocator);
        }
    }

    fn handleCancelTurn(self: *DaemonEngine) !void {
        self.clearPendingSubmits();
        if (try self.worker.cancel(self.session, self.app)) {
            self.mirror.resetActiveStreams();
        }
    }

    fn handleDeepenStart(self: *DaemonEngine, draft: []const u8, draft_rev: u64) !void {
        const hub = self.runner.surfaceHub();
        if (self.deepen.isBusy()) return;
        if (self.worker.isBusy() or self.pending_submits.items.len > 0) {
            if (hub) |h| {
                try h.finishDeepenFailed(draft_rev, "Wait for the current turn to finish (or press Ctrl+C) before deepening a prompt.");
            }
            return;
        }
        if (self.activeSetupNotice()) |notice| {
            if (hub) |h| try h.finishDeepenFailed(draft_rev, notice);
            return;
        }
        const started = self.deepen.start(
            self.allocator,
            self.io,
            self.session,
            self.provider,
            draft,
            self.command_pipe.write_fd,
        ) catch |err| {
            if (hub) |h| {
                const msg: []const u8 = switch (err) {
                    error.OutOfMemory => "Deepen failed to start: out of memory.",
                    else => "Deepen failed to start background worker.",
                };
                try h.finishDeepenFailed(draft_rev, msg);
            }
            return;
        };
        if (!started) {
            if (hub) |h| {
                try h.finishDeepenFailed(draft_rev, "Type a draft prompt first, then press Ctrl+D or run /deepen <draft>.");
            }
            return;
        }
        self.deepen_origin_rev = draft_rev;
    }

    fn handleDeepenCancel(self: *DaemonEngine) !void {
        const origin_rev = self.deepen_origin_rev;
        self.deepen_origin_rev = null;
        if (try self.deepen.cancel(self.allocator)) |orig| {
            self.allocator.free(orig);
        }
        if (origin_rev) |rev| {
            if (self.runner.surfaceHub()) |hub| {
                try hub.finishDeepenCancelled(rev);
            }
        }
    }

    fn pollDeepen(self: *DaemonEngine) !void {
        const res = try self.deepen.poll(self.allocator);
        defer res.deinit(self.allocator);
        const origin_rev = self.deepen_origin_rev orelse return;
        if (res.progress_changed) {
            if (self.runner.surfaceHub()) |hub| {
                try hub.updateDeepenProgress(origin_rev, res.progress.activity, res.progress.tool_count);
            }
        }
        if (res.outcome) |deepen_out| {
            self.deepen_origin_rev = null;
            if (self.runner.surfaceHub()) |hub| {
                switch (deepen_out) {
                    .improved => |v| {
                        _ = try hub.finishDeepenImproved(origin_rev, v.prompt, v.original_draft);
                    },
                    .failed => |v| {
                        try hub.finishDeepenFailed(origin_rev, v.message);
                    },
                    .cancelled => {
                        try hub.finishDeepenCancelled(origin_rev);
                    },
                }
            }
        }
    }

    fn formatAttachmentSize(buf: []u8, bytes: u64) []const u8 {
        if (bytes < 1024) {
            return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "0 B";
        }
        if (bytes < 1024 * 1024) {
            const tenths = (bytes * 10 + 512) / 1024;
            return std.fmt.bufPrint(buf, "{d}.{d} KiB", .{ tenths / 10, tenths % 10 }) catch "1 KiB";
        }
        const tenths = (bytes * 10 + (512 * 1024)) / (1024 * 1024);
        return std.fmt.bufPrint(buf, "{d}.{d} MiB", .{ tenths / 10, tenths % 10 }) catch "1 MiB";
    }

    fn readAttachmentBytes(self: *DaemonEngine, abs_path: []const u8, limit: usize) ?[]u8 {
        const file = std.Io.Dir.openFileAbsolute(self.io, abs_path, .{}) catch return null;
        defer file.close(self.io);
        var read_buf: [4096]u8 = undefined;
        var reader = file.reader(self.io, &read_buf);
        return reader.interface.allocRemaining(self.allocator, .limited(limit)) catch null;
    }

    fn prepareSubmitPayload(
        self: *DaemonEngine,
        trimmed: []const u8,
        attachments: []const daemon_hub_mod.UploadedAttachment,
    ) Allocator.Error!PreparedSubmit {
        if (attachments.len == 0) {
            const display = try self.allocator.dupe(u8, trimmed);
            errdefer self.allocator.free(display);
            const model = try self.allocator.dupe(u8, trimmed);
            return .{ .display_text = display, .model_text = model, .images = &.{} };
        }

        var loaded_images: std.ArrayList(image_mod.Attachment) = .empty;
        errdefer {
            for (loaded_images.items) |img| self.allocator.free(img.bytes);
            loaded_images.deinit(self.allocator);
        }
        var total_image_bytes: usize = 0;

        var context_buf: std.ArrayList(u8) = .empty;
        defer context_buf.deinit(self.allocator);

        for (attachments) |att| {
            var loaded_as_image = false;
            var effective_mime: []const u8 = att.mime;

            if (att.path.len > 0 and (att.is_image or std.mem.startsWith(u8, att.mime, "image/"))) {
                if (loaded_images.items.len < image_mod.max_attachments and total_image_bytes < image_mod.max_bytes) {
                    const remaining_budget = image_mod.max_bytes - total_image_bytes;
                    if (self.readAttachmentBytes(att.path, remaining_budget)) |bytes| {
                        if (image_mod.Format.sniff(bytes)) |fmt| {
                            try loaded_images.append(self.allocator, .{ .format = fmt, .bytes = bytes });
                            total_image_bytes += bytes.len;
                            effective_mime = fmt.mimeType();
                            loaded_as_image = true;
                        } else {
                            self.allocator.free(bytes);
                        }
                    }
                }
            }

            if (context_buf.items.len > 0) try context_buf.append(self.allocator, '\n');
            var size_buf: [32]u8 = undefined;
            const size_str = formatAttachmentSize(&size_buf, att.size);
            const label: []const u8 = if (loaded_as_image) "Attached image" else "Attached file";
            try context_buf.print(
                self.allocator,
                "[{s}: {s} ({s}, {s}) at {s}]",
                .{ label, att.name, effective_mime, size_str, att.path },
            );
        }

        const model_text = if (trimmed.len > 0 and context_buf.items.len > 0)
            try std.fmt.allocPrint(self.allocator, "{s}\n\n{s}", .{ trimmed, context_buf.items })
        else if (context_buf.items.len > 0)
            try self.allocator.dupe(u8, context_buf.items)
        else
            try self.allocator.dupe(u8, trimmed);
        errdefer self.allocator.free(model_text);

        const display_text = if (trimmed.len > 0)
            try self.allocator.dupe(u8, trimmed)
        else if (loaded_images.items.len > 0)
            try self.allocator.dupe(u8, "")
        else
            try self.allocator.dupe(u8, context_buf.items);
        errdefer self.allocator.free(display_text);

        const images_slice = try loaded_images.toOwnedSlice(self.allocator);
        return .{
            .display_text = display_text,
            .model_text = model_text,
            .images = images_slice,
        };
    }

    fn handleSubmit(
        self: *DaemonEngine,
        raw_prompt: []const u8,
        attachments: []const daemon_hub_mod.UploadedAttachment,
    ) !void {
        const trimmed = std.mem.trim(u8, raw_prompt, " \t\r\n");
        if (trimmed.len == 0 and attachments.len == 0) return;

        if (attachments.len == 0 and std.mem.eql(u8, trimmed, "/shutdown")) {
            if (self.runner.surfaceHub()) |hub| {
                hub.publishNotice("Assistant daemon shutting down.") catch {};
            }
            self.requestStop();
            return;
        }

        if (attachments.len == 0) {
            if (commands_mod.parse(trimmed)) |command| {
                if (command == .model) return self.handleModelCommand(trimmed, command.model != null);
            }
        }

        if (self.pending_submits.items.len > 0) {
            try self.enqueuePendingSubmit(trimmed, attachments);
            try self.drainPendingSubmits();
            return;
        }

        if (!try self.tryDispatchSubmit(trimmed, attachments)) {
            try self.enqueuePendingSubmit(trimmed, attachments);
        }
    }

    fn handleModelCommand(self: *DaemonEngine, input: []const u8, changes_model: bool) Allocator.Error!void {
        if (changes_model) {
            if (self.modelBusyReason(true)) |reason| return self.app.appendNotice(reason);
        }
        if (self.command_executor != null and (changes_model or !self.providerInUse())) {
            const exec = self.command_executor.?;
            const result = try exec.execute(exec.ctx, input, if (changes_model) &self.provider else null);
            switch (result) {
                .handled => {
                    if (changes_model) {
                        if (self.metadata_hook) |hook| hook.refresh(hook.ctx) catch {};
                    }
                    return;
                },
                .deepen => |draft| self.allocator.free(draft),
                .prompt => |prompt| prompt.deinit(self.allocator),
                else => {},
            }
        }
        if (changes_model) return self.app.appendNotice("Model switching is unavailable.");
        const model = self.app.model_label orelse "default";
        const provider = self.session.provider_name;
        const notice = if (provider != null and !std.mem.eql(u8, model, "no model"))
            try std.fmt.allocPrint(self.allocator, "Model: {s}/{s}", .{ provider.?, model })
        else
            try std.fmt.allocPrint(self.allocator, "Model: {s}", .{model});
        defer self.allocator.free(notice);
        try self.app.appendNotice(notice);
    }

    fn tryDispatchSubmit(
        self: *DaemonEngine,
        trimmed: []const u8,
        attachments: []const daemon_hub_mod.UploadedAttachment,
    ) !bool {
        if (self.worker.isBusy()) {
            if (self.worker.isAdvisoryTurn()) {
                try self.app.appendNotice("Waiting for scheduled wake turn to finish before accepting new prompts.");
                return true;
            }
            const prepared = try self.prepareSubmitPayload(trimmed, attachments);
            defer prepared.deinit(self.allocator);

            const pre_len = self.app.entries.items.len;
            const enqueued = self.worker.enqueueUserMessageWithImages(prepared.model_text, prepared.images) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => false,
            };
            if (enqueued) {
                try self.app.appendQueuedUserWithImages(prepared.display_text, prepared.images);
                try self.mirror.skipPublishedEntry(pre_len);
                return true;
            }
            if (try self.worker.pollCompletion(self.session, self.app)) {
                if (self.metadata_hook) |hook| {
                    hook.refresh(hook.ctx) catch {};
                }
            }
            if (self.worker.isBusy()) return false;
        }

        if (attachments.len == 0 and trimmed.len > 0 and trimmed[0] == '/') {
            if (self.command_executor) |exec| {
                const provider_out = if (self.providerInUse()) null else &self.provider;
                switch (try exec.execute(exec.ctx, trimmed, provider_out)) {
                    .not_a_command => {},
                    .handled => {
                        if (self.metadata_hook) |hook| hook.refresh(hook.ctx) catch {};
                        return true;
                    },
                    .quit => return true,
                    .shutdown => {
                        if (self.runner.surfaceHub()) |hub| {
                            hub.publishNotice("Assistant daemon shutting down.") catch {};
                        }
                        self.requestStop();
                        return true;
                    },
                    .deepen => |draft| {
                        self.allocator.free(draft);
                        try self.app.appendNotice("Use Ctrl+D or /deepen in an interactive pane (or the deepen_start control op) to deepen drafts.");
                        return true;
                    },
                    .prompt => |expanded| {
                        defer expanded.deinit(self.allocator);
                        _ = try self.startForegroundTurn(expanded.display_text, expanded.model_text, &.{}, true);
                        return true;
                    },
                }
            }
        }

        if (self.activeSetupNotice()) |notice| {
            try self.app.appendNotice(notice);
            return true;
        }

        const prepared = try self.prepareSubmitPayload(trimmed, attachments);
        defer prepared.deinit(self.allocator);

        const started = try self.startForegroundTurn(prepared.display_text, prepared.model_text, prepared.images, true);
        if (!started and self.worker.isBusy()) return false;
        return true;
    }

    fn startForegroundTurn(
        self: *DaemonEngine,
        display_text: []const u8,
        model_text: []const u8,
        images: []const image_mod.Attachment,
        user_already_in_hub: bool,
    ) !bool {
        if (self.user_profile_sync) |up| {
            try up.sync(up.ctx);
        }
        const pre_len = self.app.entries.items.len;
        const started = if (images.len > 0 or display_text.len == 0)
            try self.worker.startWithPromptAndImages(
                self.io,
                self.session,
                self.app,
                self.provider,
                display_text,
                model_text,
                images,
            )
        else
            try self.worker.startWithPrompt(
                self.io,
                self.session,
                self.app,
                self.provider,
                display_text,
                model_text,
            );
        if (started and user_already_in_hub and self.app.entries.items.len > pre_len and self.app.entries.items[pre_len].kind == .user_prose) {
            try self.mirror.skipPublishedEntry(pre_len);
        }
        return started;
    }

    fn showWorkAttention(self: *DaemonEngine) !void {
        if (!self.runner.isSchedulerOwner()) return;
        const version = self.runner.store.currentVersion();
        if (self.attention_snapshot_version == version) return;
        var projection = try self.runner.store.workProjection();
        defer projection.deinit();
        for (projection.entries) |entry| {
            if (entry.attention_seq == 0) continue;
            const seq = entry.attention_seq;
            const rev = entry.guard.rev;
            if (self.shown_attention.get(entry.numeric_id)) |prior| {
                if (prior.seq == seq and prior.rev == rev) continue;
            }
            if (!entry.report_pending and !(entry.obligation == .overdue_wake and self.attention_snapshot_version == null)) {
                const notice = if (entry.obligation == .answer) blk: {
                    if (entry.question_choices.len == 0) {
                        break :blk try std.fmt.allocPrint(self.allocator, "Worker #{d} · {s} needs your decision:\n{s}\nReply in the composer: /answer #{d} <your decision>", .{ entry.numeric_id, entry.title, entry.context, entry.numeric_id });
                    }
                    var buf: std.ArrayList(u8) = .empty;
                    errdefer buf.deinit(self.allocator);
                    try buf.print(self.allocator, "Worker #{d} · {s} needs your decision:\n{s}", .{ entry.numeric_id, entry.title, entry.context });
                    for (entry.question_choices, 0..) |choice, idx| {
                        try buf.print(self.allocator, "\n  {d}. {s}", .{ idx + 1, choice });
                    }
                    try buf.print(self.allocator, "\nPress Ctrl+T to quick-pick or reply: /answer #{d} <your decision>", .{entry.numeric_id});
                    break :blk try buf.toOwnedSlice(self.allocator);
                } else try std.fmt.allocPrint(self.allocator, "Work #{d} · {s} · {s}\n{s}\nPress Ctrl+T to inspect.", .{
                    entry.numeric_id,
                    entry.title,
                    if (entry.obligation == .review) "ready for review" else if (entry.obligation != null or entry.guard.state == .needs_you) entry.guard.state.shortLabel() else "wake fired",
                    entry.context,
                });
                defer self.allocator.free(notice);
                try self.app.appendNotice(notice);
            }
            try self.shown_attention.put(self.allocator, entry.numeric_id, .{ .seq = seq, .rev = rev });
        }
        self.attention_snapshot_version = projection.version;
    }

    fn dispatchReadyHandoffs(self: *DaemonEngine) !void {
        if (self.setup_notice != null) return;
        const events = try self.runner.store.pendingReadyHandoffs();
        defer {
            for (events) |event| event.deinit(self.runner.allocator);
            self.runner.allocator.free(events);
        }
        for (events) |event| {
            if (self.worker.isBusy()) {
                if (event.scheduled_wake) continue;
                _ = try self.worker.enqueueHandoff(&self.runner.store, event);
            } else {
                if (self.user_profile_sync) |up| {
                    try up.sync(up.ctx);
                }
                _ = try self.worker.startHandoff(self.io, self.session, self.app, self.provider, &self.runner.store, event);
            }
        }
    }

    pub fn sideChatPool(self: *DaemonEngine) ?*side_chat_mod.SideChatPool {
        return self.side_chat_pool;
    }

    fn ensureSideChatPool(self: *DaemonEngine) Allocator.Error!void {
        if (self.side_chat_pool != null) return;
        const pool = try self.allocator.create(side_chat_mod.SideChatPool);
        errdefer self.allocator.destroy(pool);
        const factory = self.side_chat_provider_factory orelse side_chat_mod.ProviderFactory{
            .ctx = self,
            .create = defaultSideChatProvider,
        };
        pool.* = side_chat_mod.SideChatPool.init(self.allocator, self.io, .{
            .provider_factory = factory,
        });
        pool.startPoller() catch {};
        self.side_chat_pool = pool;
    }

    fn defaultSideChatProvider(
        ctx: *anyopaque,
        allocator: Allocator,
        requested_model: ?[]const u8,
        _: bool,
    ) anyerror!side_chat_mod.OwnedProvider {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const model_src = requested_model orelse (self.session.model_name orelse "default");
        const provider_src = self.session.provider_name orelse "native";
        const model_label = try allocator.dupe(u8, model_src);
        errdefer allocator.free(model_label);
        const provider_name = try allocator.dupe(u8, provider_src);
        return .{
            .chat = self.provider,
            .model_label = model_label,
            .provider_name = provider_name,
            .context_window_tokens = self.session.context_window_tokens,
        };
    }

    fn publishSideChatToHub(ctx: *anyopaque, event_type: []const u8, payload_raw_json: []const u8) void {
        const hub: *SurfaceHub = @ptrCast(@alignCast(ctx));
        hub.publishSideChatEvent(event_type, payload_raw_json) catch {};
    }

    fn clearForkCache(self: *DaemonEngine) void {
        self.fork_cache_mutex.lockUncancelable(self.io);
        defer self.fork_cache_mutex.unlock(self.io);
        if (self.fork_cache_system_prompt) |sp| {
            self.allocator.free(sp);
            self.fork_cache_system_prompt = null;
        }
        if (self.fork_cache_prompt_cache_key) |key| {
            self.allocator.free(key);
            self.fork_cache_prompt_cache_key = null;
        }
        chat_mod.freeOwnedMessages(self.allocator, self.fork_cache_history);
        self.fork_cache_history = &.{};
        self.fork_cache_tools = &.{};
        self.fork_cache_reasoning_effort = null;
        self.fork_cache_context_window_tokens = null;
        self.fork_cache_synced_version = 0;
        self.fork_cache_initialized = false;
    }

    fn refreshForkCache(self: *DaemonEngine) Allocator.Error!void {
        const cur_key = try self.session.ensurePromptCacheKey(self.io);
        const up_to_date = blk: {
            self.fork_cache_mutex.lockUncancelable(self.io);
            defer self.fork_cache_mutex.unlock(self.io);
            if (!self.fork_cache_initialized) break :blk false;
            if (self.session.history_version != self.fork_cache_synced_version) break :blk false;
            if (self.session.tools.ptr != self.fork_cache_tools.ptr or self.session.tools.len != self.fork_cache_tools.len) break :blk false;
            if (self.session.reasoning_effort != self.fork_cache_reasoning_effort) break :blk false;
            if (self.session.context_window_tokens != self.fork_cache_context_window_tokens) break :blk false;
            const cur_sys = self.session.system_prompt;
            const cached_sys = self.fork_cache_system_prompt;
            const sys_same = (cur_sys == null and cached_sys == null) or
                (cur_sys != null and cached_sys != null and std.mem.eql(u8, cur_sys.?, cached_sys.?));
            if (!sys_same) break :blk false;
            const key_same = self.fork_cache_prompt_cache_key != null and std.mem.eql(u8, cur_key, self.fork_cache_prompt_cache_key.?);
            break :blk key_same;
        };
        if (up_to_date) return;

        const next_history = try self.session.snapshotHistory(self.allocator);
        errdefer chat_mod.freeOwnedMessages(self.allocator, next_history);
        const next_sys = if (self.session.system_prompt) |sp| try self.allocator.dupe(u8, sp) else null;
        errdefer if (next_sys) |sp| self.allocator.free(sp);
        const next_key = try self.allocator.dupe(u8, cur_key);

        self.fork_cache_mutex.lockUncancelable(self.io);
        const old_sys = self.fork_cache_system_prompt;
        const old_history = self.fork_cache_history;
        const old_key = self.fork_cache_prompt_cache_key;
        self.fork_cache_system_prompt = next_sys;
        self.fork_cache_history = next_history;
        self.fork_cache_tools = self.session.tools;
        self.fork_cache_reasoning_effort = self.session.reasoning_effort;
        self.fork_cache_context_window_tokens = self.session.context_window_tokens;
        self.fork_cache_prompt_cache_key = next_key;
        self.fork_cache_synced_version = self.session.history_version;
        self.fork_cache_initialized = true;
        self.fork_cache_mutex.unlock(self.io);

        if (old_sys) |sp| self.allocator.free(sp);
        if (old_key) |key| self.allocator.free(key);
        chat_mod.freeOwnedMessages(self.allocator, old_history);
    }

    fn snapshotForkCache(self: *DaemonEngine, allocator: Allocator) Allocator.Error!side_chat_mod.ParentSnapshot {
        self.fork_cache_mutex.lockUncancelable(self.io);
        defer self.fork_cache_mutex.unlock(self.io);
        const sys_copy = if (self.fork_cache_system_prompt) |sp| try allocator.dupe(u8, sp) else null;
        errdefer if (sys_copy) |sp| allocator.free(sp);
        const key_copy = if (self.fork_cache_prompt_cache_key) |key| try allocator.dupe(u8, key) else null;
        errdefer if (key_copy) |key| allocator.free(key);
        const hist_copy = if (self.fork_cache_history.len == 0)
            @as([]chat_mod.OwnedMessage, &.{})
        else blk: {
            const out = try allocator.alloc(chat_mod.OwnedMessage, self.fork_cache_history.len);
            var copied: usize = 0;
            errdefer {
                for (out[0..copied]) |msg| msg.deinit(allocator);
                allocator.free(out);
            }
            for (self.fork_cache_history, 0..) |msg, idx| {
                out[idx] = try msg.clone(allocator);
                copied += 1;
            }
            break :blk out;
        };
        return .{
            .system_prompt = sys_copy,
            .history = hist_copy,
            .tools = self.fork_cache_tools,
            .reasoning_effort = self.fork_cache_reasoning_effort,
            .context_window_tokens = self.fork_cache_context_window_tokens,
            .prompt_cache_key = key_copy,
        };
    }

    fn encodeSideChatErrorLine(allocator: Allocator, err: anyerror) Allocator.Error![]u8 {
        const code: []const u8 = switch (err) {
            error.PoolFull => "pool_full",
            error.NotFound => "not_found",
            error.SideChatGone => "gone",
            error.SideChatBusy => "side_chat_busy",
            error.SideChatFrozen => "side_chat_frozen",
            error.SideChatClosed => "side_chat_closed",
            error.SideChatNotClosed => "side_chat_not_closed",
            error.EmptyMessage => "invalid_request",
            error.InvalidMode => "invalid_request",
            error.ProviderUnavailable => "provider_unavailable",
            else => "side_chat_error",
        };
        const msg: []const u8 = switch (err) {
            error.PoolFull => "Side chat pool is full (maximum concurrent ephemeral chats reached).",
            error.NotFound => "Side chat not found.",
            error.SideChatGone => "Side chat was erased and purged from RAM.",
            error.SideChatBusy => "Side chat already has a turn in progress.",
            error.SideChatFrozen => "Side chat was promoted to main and is frozen (read-only).",
            error.SideChatClosed => "Side chat is closing; undo close before sending new messages.",
            error.SideChatNotClosed => "Side chat is not in the undo-close grace window.",
            error.EmptyMessage => "Side chat message cannot be empty.",
            error.InvalidMode => "Side chat mode must be 'fork' or 'blank'.",
            error.ProviderUnavailable => "Side chat model provider is unavailable.",
            else => "Side chat operation failed.",
        };
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = false,
            .@"error" = code,
            .message = msg,
        });
    }

    fn sideChatStartBridge(
        ctx: *anyopaque,
        allocator: Allocator,
        mode_raw: []const u8,
        model_opt: ?[]const u8,
        initial_prompt: ?[]const u8,
    ) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return encodeSideChatErrorLine(allocator, error.ProviderUnavailable);
        const mode = side_chat_mod.ContextMode.parse(mode_raw) orelse return encodeSideChatErrorLine(allocator, error.InvalidMode);
        var snap_opt: ?side_chat_mod.ParentSnapshot = null;
        defer {
            if (snap_opt) |*snap| {
                if (snap.system_prompt) |sp| allocator.free(sp);
                if (snap.prompt_cache_key) |key| allocator.free(key);
                snap.deinit(allocator);
            }
        }
        if (mode == .fork) {
            snap_opt = try self.snapshotForkCache(allocator);
        }
        const started = pool.startChat(.{
            .mode = mode,
            .requested_model = model_opt,
            .parent_snapshot = snap_opt,
            .initial_prompt = initial_prompt,
            .environ_map = self.session.environ_map,
        }) catch |err| return encodeSideChatErrorLine(allocator, err);
        defer started.deinit(pool.allocator);

        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_start",
            .side_chat_id = started.id,
            .side_chat = stdio_rpc.RawJson{ .raw = started.state_json },
        });
    }

    fn sideChatMessageBridge(ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8, text: []const u8) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return encodeSideChatErrorLine(allocator, error.ProviderUnavailable);
        const state_json = pool.sendMessage(side_chat_id, text) catch |err| return encodeSideChatErrorLine(allocator, err);
        defer pool.allocator.free(state_json);
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_message",
            .side_chat_id = side_chat_id,
            .side_chat = stdio_rpc.RawJson{ .raw = state_json },
        });
    }

    fn sideChatCancelBridge(ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return encodeSideChatErrorLine(allocator, error.ProviderUnavailable);
        const state_json = pool.cancelTurn(side_chat_id) catch |err| return encodeSideChatErrorLine(allocator, err);
        defer pool.allocator.free(state_json);
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_cancel",
            .side_chat_id = side_chat_id,
            .side_chat = stdio_rpc.RawJson{ .raw = state_json },
        });
    }

    fn sideChatEscalateBridge(ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8, model_opt: ?[]const u8) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return encodeSideChatErrorLine(allocator, error.ProviderUnavailable);
        const state_json = pool.escalate(side_chat_id, model_opt) catch |err| return encodeSideChatErrorLine(allocator, err);
        defer pool.allocator.free(state_json);
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_escalate",
            .side_chat_id = side_chat_id,
            .side_chat = stdio_rpc.RawJson{ .raw = state_json },
        });
    }

    fn sideChatCloseBridge(ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return encodeSideChatErrorLine(allocator, error.ProviderUnavailable);
        const state_json = pool.closeChat(side_chat_id) catch |err| return encodeSideChatErrorLine(allocator, err);
        defer pool.allocator.free(state_json);
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_close",
            .side_chat_id = side_chat_id,
            .side_chat = stdio_rpc.RawJson{ .raw = state_json },
        });
    }

    fn sideChatUndoCloseBridge(ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return encodeSideChatErrorLine(allocator, error.ProviderUnavailable);
        const state_json = pool.undoClose(side_chat_id) catch |err| return encodeSideChatErrorLine(allocator, err);
        defer pool.allocator.free(state_json);
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_undo_close",
            .side_chat_id = side_chat_id,
            .side_chat = stdio_rpc.RawJson{ .raw = state_json },
        });
    }

    fn sideChatEraseBridge(ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return encodeSideChatErrorLine(allocator, error.ProviderUnavailable);
        const purged_json = pool.eraseChat(side_chat_id) catch |err| return encodeSideChatErrorLine(allocator, err);
        defer pool.allocator.free(purged_json);
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_erase",
            .side_chat_id = side_chat_id,
            .erased = true,
            .side_chat = stdio_rpc.RawJson{ .raw = purged_json },
        });
    }

    fn sideChatPromoteBridge(
        ctx: *anyopaque,
        allocator: Allocator,
        side_chat_id: []const u8,
        summary_opt: ?[]const u8,
        submit_to_main: bool,
        client_id: []const u8,
    ) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return encodeSideChatErrorLine(allocator, error.ProviderUnavailable);
        const promoted = pool.promoteChat(side_chat_id, summary_opt) catch |err| return encodeSideChatErrorLine(allocator, err);
        defer promoted.deinit(pool.allocator);

        var submitted = false;
        if (submit_to_main) {
            if (self.runner.surfaceHub()) |hub| {
                if (hub.submitWithIdentity(promoted.framed_text, client_id, null, &.{}, null)) |res| {
                    submitted = res.accepted;
                } else |_| {}
            }
        }
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_promote",
            .side_chat_id = promoted.id,
            .frozen = true,
            .submitted_to_main = submitted,
            .summary = promoted.summary_text,
            .framed_text = promoted.framed_text,
            .side_chat = stdio_rpc.RawJson{ .raw = promoted.state_json },
        });
    }

    fn sideChatListBridge(ctx: *anyopaque, allocator: Allocator) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_list",
            .side_chats = stdio_rpc.RawJson{ .raw = "[]" },
        });
        const list_json = try pool.encodeListJson(allocator);
        defer allocator.free(list_json);
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .op = "side_chat_list",
            .side_chats = stdio_rpc.RawJson{ .raw = list_json },
        });
    }

    fn sideChatGetBridge(ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return encodeSideChatErrorLine(allocator, error.NotFound);
        const chat_json = pool.encodeChatJson(allocator, side_chat_id) catch |err| return encodeSideChatErrorLine(allocator, err);
        defer allocator.free(chat_json);
        return stdio_rpc.encodeJsonLine(allocator, .{
            .ok = true,
            .side_chat = stdio_rpc.RawJson{ .raw = chat_json },
        });
    }

    fn sideChatSnapshotArrayBridge(ctx: *anyopaque, allocator: Allocator) Allocator.Error![]u8 {
        const self: *DaemonEngine = @ptrCast(@alignCast(ctx));
        const pool = self.side_chat_pool orelse return allocator.dupe(u8, "[]");
        return pool.encodeListJson(allocator);
    }
};

test "daemon restart restores an attributed one-shot trigger goal without adding it to model history" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const control_socket = @import("control_socket.zig");
    const goal = "engineering-lead: Check build logs\nReport the failure";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var provider = provider_mod.ScriptedChatProvider.init(allocator, "fake/foreground", &.{});
    defer provider.deinit();

    for (0..2) |start| {
        var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
        defer runner.deinit();
        const fork = try event_log.loadLatestSessionFork(allocator, io, tmp.dir);
        defer if (fork) |snapshot| snapshot.deinit(allocator);
        var journal = try event_log.SessionWriter.openLazyAt(allocator, io, tmp.dir, tmp.dir, .{
            .forked_from = if (fork) |snapshot| snapshot.parent_session_id else null,
        });
        defer journal.close();
        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        if (fork) |snapshot| try session.attachFork(&app, snapshot);
        try session.attachJournal(&app, &journal);
        var worker = TurnWorker.init(allocator);
        defer worker.deinit();
        try runner.startControlSocketDeferred();
        var engine = DaemonEngine.init(allocator, io, .{
            .runner = &runner,
            .session = &session,
            .worker = &worker,
            .app = &app,
            .provider = provider.chatProvider(),
        });
        defer engine.deinit();
        defer runner.stopControlSocket();
        try engine.attachToRunner();
        try runner.bindControlSocket();

        if (start == 0) {
            try std.testing.expect(fork == null);
            const reply = try control_socket.sendRequest(allocator, io, runner.controlSocketPath().?, .{
                .op = "trigger",
                .source = "engineering-lead",
                .goal = "Check build logs\nReport the failure",
                .payload = "private payload",
            });
            defer allocator.free(reply);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, reply, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value.object.get("ok").?.bool);
        } else {
            try std.testing.expectEqual(@as(usize, 1), app.entryCount());
            try std.testing.expectEqualStrings(goal, app.entryText(0));
        }
        try engine.step();
        try std.testing.expect(!worker.isBusy());
        try std.testing.expectEqual(@as(usize, 0), provider.recordedCount());
        try std.testing.expectEqual(@as(usize, 0), session.history.items.len);
        const json = try runner.surfaceHub().?.encodeSnapshotJson(allocator, "[]", true);
        defer allocator.free(json);
        const snapshot = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer snapshot.deinit();
        const entries = snapshot.value.object.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqualStrings("user", entries[0].object.get("role").?.string);
        try std.testing.expectEqualStrings(goal, entries[0].object.get("text").?.string);
    }
}

test "HubMirror skips already-published user entries preceded by unsynced reasoning or notice entries and clears skips on transcript reset" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var hub = try SurfaceHub.start(allocator, io, "/tmp/test-hub-mirror");
    defer hub.stop();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var mirror = HubMirror.init(allocator);
    defer mirror.deinit();

    app.setBusy(true);
    app.setBusyPhase(.thinking);
    try session.applyReasoningPrefix(&app, "thinking through options");
    try mirror.sync(&app, &session, hub);
    try std.testing.expectEqual(@as(usize, 0), mirror.synced_entry_count);

    const queued_idx = app.entries.items.len;
    try app.appendQueuedUserWithImages("follow-up during thinking", &.{});
    try mirror.skipPublishedEntry(queued_idx);

    try app.appendNotice("background note");
    const second_user_idx = app.entries.items.len;
    try app.appendQueuedUserWithImages("second follow-up", &.{});
    try mirror.skipPublishedEntry(second_user_idx);

    session.reasoning_entry_index = null;
    app.setBusyPhase(.working);
    try mirror.sync(&app, &session, hub);

    try std.testing.expectEqual(@as(usize, 4), mirror.synced_entry_count);
    try std.testing.expectEqual(@as(usize, 0), mirror.skipped_entries.count());

    {
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        try std.testing.expectEqual(@as(usize, 2), hub.entries.items.len);
        try std.testing.expectEqualStrings("reasoning", hub.entries.items[0].role);
        try std.testing.expectEqualStrings("notice", hub.entries.items[1].role);
    }

    try mirror.skipPublishedEntry(app.entries.items.len + 1);
    app.clearTranscript();
    app.setBusy(false);
    try mirror.sync(&app, &session, hub);
    try std.testing.expectEqual(@as(usize, 0), mirror.synced_entry_count);
    try std.testing.expectEqual(@as(usize, 0), mirror.skipped_entries.count());

    try app.appendNotice("post-clear notice");
    try mirror.sync(&app, &session, hub);
    {
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        try std.testing.expectEqual(@as(usize, 1), hub.entries.items.len);
        try std.testing.expectEqualStrings("post-clear notice", hub.entries.items[0].text);
    }
}

fn readHubEventsForTest(
    allocator: Allocator,
    io: Io,
    fd: std.posix.fd_t,
    buf: *std.ArrayList(u8),
) Allocator.Error!void {
    var chunk: [4096]u8 = undefined;
    var waited: usize = 0;
    while (waited < 50) : (waited += 5) {
        var got_any = false;
        while (true) {
            const n = std.posix.read(fd, &chunk) catch break;
            if (n == 0) break;
            try buf.appendSlice(allocator, chunk[0..n]);
            got_any = true;
        }
        if (got_any) return;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
}

fn setFdNonBlockingForTest(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        _ = std.c.fcntl(fd, std.posix.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true })));
    }
}

test "HubMirror emits entry_update when tool card reasoning populates or changes after creation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var hub = try SurfaceHub.start(allocator, io, "/tmp/test-hub-mirror-reasoning");
    defer hub.stop();

    var peer: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &peer));
    defer _ = std.c.close(peer[1]);
    setFdNonBlockingForTest(peer[0]);
    setFdNonBlockingForTest(peer[1]);
    _ = try hub.addSubscriber(peer[0], "web-test", "{\"counts\":{},\"jobs\":[]}", true, "");

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var mirror = HubMirror.init(allocator);
    defer mirror.deinit();

    const card_idx = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, ""),
        .command = try allocator.dupe(u8, "git status -sb"),
        .output = try allocator.dupe(u8, ""),
        .state = .running,
        .started_at_ms = 1000,
    });
    try mirror.sync(&app, &session, hub);

    _ = try app.upsertToolCard(card_idx, .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, "Check git status before staging changes"),
        .command = try allocator.dupe(u8, "git status -sb"),
        .output = try allocator.dupe(u8, ""),
        .state = .running,
        .started_at_ms = 1000,
    });
    try mirror.sync(&app, &session, hub);

    _ = try app.upsertToolCard(card_idx, .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, "Check git branch before staging edits!!"),
        .command = try allocator.dupe(u8, "git status -sb"),
        .output = try allocator.dupe(u8, ""),
        .state = .running,
        .started_at_ms = 1000,
    });
    try mirror.sync(&app, &session, hub);

    var raw_buf: std.ArrayList(u8) = .empty;
    defer raw_buf.deinit(allocator);
    var saw_first_update = false;
    var saw_second_update = false;
    var rounds: usize = 0;
    while (rounds < 20 and !(saw_first_update and saw_second_update)) : (rounds += 1) {
        try readHubEventsForTest(allocator, io, peer[1], &raw_buf);
        var line_iter = std.mem.splitScalar(u8, raw_buf.items, '\n');
        while (line_iter.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0) continue;
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch continue;
            defer parsed.deinit();
            const obj = parsed.value.object;
            const ev_type = if (obj.get("type")) |v| (if (v == .string) v.string else "") else "";
            if (!std.mem.eql(u8, ev_type, "entry_update")) continue;
            const entry_obj = obj.get("entry").?.object;
            const tc = entry_obj.get("tool_card").?.object;
            const reasoning = tc.get("reasoning").?.string;
            if (std.mem.eql(u8, reasoning, "Check git status before staging changes")) saw_first_update = true;
            if (std.mem.eql(u8, reasoning, "Check git branch before staging edits!!")) saw_second_update = true;
        }
    }

    try std.testing.expect(saw_first_update);
    try std.testing.expect(saw_second_update);

    const snap_json = try hub.encodeSnapshotJson(allocator, "{\"counts\":{},\"jobs\":[]}", true);
    defer allocator.free(snap_json);
    const snap_parsed = try std.json.parseFromSlice(std.json.Value, allocator, snap_json, .{});
    defer snap_parsed.deinit();
    const entries = snap_parsed.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const snap_tc = entries[0].object.get("tool_card").?.object;
    try std.testing.expectEqualStrings("Check git branch before staging edits!!", snap_tc.get("reasoning").?.string);
}

test "HubMirror propagates layout_mode, tool_reasoning_mode, and tool_reasoning_lines to snapshot and turn_state" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var hub = try SurfaceHub.start(allocator, io, "/tmp/test-hub-mirror-display");
    defer hub.stop();

    var peer: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &peer));
    defer _ = std.c.close(peer[1]);
    setFdNonBlockingForTest(peer[0]);
    setFdNonBlockingForTest(peer[1]);
    _ = try hub.addSubscriber(peer[0], "web-display", "{\"counts\":{},\"jobs\":[]}", true, "");

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var mirror = HubMirror.init(allocator);
    defer mirror.deinit();

    app.setLayoutMode(.calm);
    app.setToolReasoningMode(.codeshape);
    app.setToolReasoningLines(3);
    try mirror.sync(&app, &session, hub);

    {
        const snap_json = try hub.encodeSnapshotJson(allocator, "{\"counts\":{},\"jobs\":[]}", true);
        defer allocator.free(snap_json);
        const snap = try std.json.parseFromSlice(std.json.Value, allocator, snap_json, .{});
        defer snap.deinit();
        const obj = snap.value.object;
        try std.testing.expectEqualStrings("calm", obj.get("layout_mode").?.string);
        try std.testing.expectEqualStrings("codeshape", obj.get("tool_reasoning_mode").?.string);
        try std.testing.expectEqual(@as(i64, 3), obj.get("tool_reasoning_lines").?.integer);
    }

    app.setLayoutMode(.plain);
    app.setToolReasoningMode(.compact);
    app.setToolReasoningLines(null);
    try mirror.sync(&app, &session, hub);

    var raw_buf: std.ArrayList(u8) = .empty;
    defer raw_buf.deinit(allocator);
    var saw_calm_event = false;
    var saw_plain_event = false;
    var rounds: usize = 0;
    while (rounds < 20 and !(saw_calm_event and saw_plain_event)) : (rounds += 1) {
        try readHubEventsForTest(allocator, io, peer[1], &raw_buf);
        var line_iter = std.mem.splitScalar(u8, raw_buf.items, '\n');
        while (line_iter.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0) continue;
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch continue;
            defer parsed.deinit();
            const obj = parsed.value.object;
            const ev_type = if (obj.get("type")) |v| (if (v == .string) v.string else "") else "";
            if (!std.mem.eql(u8, ev_type, "turn_state")) continue;
            const lm = obj.get("layout_mode").?.string;
            const trm = obj.get("tool_reasoning_mode").?.string;
            const trl = obj.get("tool_reasoning_lines");
            if (std.mem.eql(u8, lm, "calm") and std.mem.eql(u8, trm, "codeshape") and trl != null and trl.? == .integer and trl.?.integer == 3) {
                saw_calm_event = true;
            }
            if (std.mem.eql(u8, lm, "plain") and std.mem.eql(u8, trm, "compact") and (trl == null or trl.? == .null)) {
                saw_plain_event = true;
            }
        }
    }

    try std.testing.expect(saw_calm_event);
    try std.testing.expect(saw_plain_event);
}

test "DaemonEngine loads PNG upload as native image.Attachment and injects path context for attachment-only submit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const hub = runner.surfaceHub().?;
    const assistant_dir = hub.assistantDirPath();

    var uploads_dir = try tmp.dir.createDirPathOpen(io, daemon_hub_mod.uploads_dir_name, .{ .permissions = .fromMode(0o700) });
    uploads_dir.close(io);

    const png_bytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89";
    const log_bytes = "ERROR: connection refused\n";

    const uploads_path = try std.fs.path.join(allocator, &.{ assistant_dir, daemon_hub_mod.uploads_dir_name });
    defer allocator.free(uploads_path);
    const png_path = try std.fs.path.join(allocator, &.{ uploads_path, "abc12345-shot.png" });
    defer allocator.free(png_path);
    const log_path = try std.fs.path.join(allocator, &.{ uploads_path, "def67890-error.log" });
    defer allocator.free(log_path);

    try tmp.dir.writeFile(io, .{ .sub_path = "uploads/abc12345-shot.png", .data = png_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "uploads/def67890-error.log", .data = log_bytes });

    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = "Inspected both attachments." },
    };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "fake/vision", &steps);
    defer scripted.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    var engine = DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &app,
        .provider = scripted.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const atts = [_]daemon_hub_mod.UploadedAttachmentView{
        .{
            .id = "abc12345",
            .name = "shot.png",
            .mime = "image/png",
            .size = png_bytes.len,
            .path = png_path,
            .url = "/api/uploads/abc12345",
            .is_image = true,
        },
        .{
            .id = "def67890",
            .name = "error.log",
            .mime = "text/plain",
            .size = log_bytes.len,
            .path = log_path,
            .url = "/api/uploads/def67890",
            .is_image = false,
        },
    };
    const sub_res = try hub.submitWithAttachments("", "web-1", "sub-img-only", &atts);
    try std.testing.expect(sub_res.accepted);

    var ticks: usize = 0;
    while (ticks < 200) : (ticks += 1) {
        try engine.step();
        if (scripted.recordedCount() > 0 and !worker.isBusy()) break;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), scripted.recordedCount());
    const msgs = scripted.recordedMessages(0);
    try std.testing.expect(msgs.len >= 1);
    const user_msg = msgs[msgs.len - 1];
    try std.testing.expectEqual(provider_mod.Role.user, user_msg.role);
    try std.testing.expectEqual(@as(usize, 1), user_msg.images.len);
    try std.testing.expectEqual(image_mod.Format.png, user_msg.images[0].format);
    try std.testing.expectEqualSlices(u8, png_bytes, user_msg.images[0].bytes);
    try std.testing.expect(std.mem.indexOf(u8, user_msg.content, png_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, user_msg.content, log_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, user_msg.content, "[Attached file: error.log") != null);
}

test "DaemonEngine reports an idle packet handback once without a user prompt or Work review" {
    try testProactiveHandback(.idle);
}

test "DaemonEngine queues a busy packet handback once and reports it at the next provider boundary" {
    try testProactiveHandback(.busy);
}

test "DaemonEngine reports an explicitly addressed default worker handoff and delivers user review without another assistant turn" {
    try testProactiveHandback(.addressed);
}

test "DaemonEngine retries a transient pre-prose provider failure without duplicating the handoff or report" {
    try testProactiveHandback(.retry);
}

test "DaemonEngine stops after one retry on a persistent handback provider failure" {
    try testProactiveHandback(.retry_exhausted);
}

test "DaemonEngine retries a second fresh busy handback after the first submission used its retry" {
    try testProactiveHandback(.two_submissions);
}

test "DaemonEngine retries the report after a tool-only response without executing the tool again" {
    try testProactiveHandback(.tool_then_retry);
}

fn testProactiveHandback(scenario: enum { idle, busy, addressed, retry, retry_exhausted, two_submissions, tool_then_retry }) !void {
    const busy = scenario == .busy;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const outcome = "The packet-bearing worker finished its checks.";
    const report = "Checks passed [[delegation:dlg_1]].";
    const second_outcome = "The next worker finished.";
    const second_report = "Checks passed [[delegation:dlg_2]].";
    const two_submissions = scenario == .two_submissions;
    const exhausted = scenario == .retry_exhausted;
    const BlockingProvider = struct {
        scripted: *provider_mod.ScriptedChatProvider,
        hold_call: ?usize,
        calls: usize = 0,
        entered: std.atomic.Value(bool) = .init(false),
        release_reply: std.atomic.Value(bool) = .init(false),

        fn complete(ptr: *anyopaque, alloc: Allocator, test_io: Io, request: provider_mod.ChatRequest) ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            if (self.hold_call == self.calls) {
                self.entered.store(true, .release);
                while (!self.release_reply.load(.acquire)) {
                    test_io.sleep(.fromMilliseconds(1), .awake) catch return error.Cancelled;
                }
            }
            return self.scripted.chatProvider().complete(alloc, test_io, request);
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const hub = runner.surfaceHub().?;

    const calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{ .id = "tool-once", .name = "codemode", .arguments = "{\"reasoning\":\"Check marker\",\"code\":\"return 'marker';\"}" }};
    const steps: []const provider_mod.ScriptedChatProvider.Step = switch (scenario) {
        .idle, .addressed => &.{.{ .reply = report }},
        .busy => &.{ .{ .reply = "Initial reply, before the worker evidence." }, .{ .reply = report } },
        .retry => &.{ .{ .err = error.Unavailable }, .{ .reply = report } },
        .retry_exhausted => &.{ .{ .err = error.Unavailable }, .{ .err = error.Unavailable } },
        .tool_then_retry => &.{ .{ .tool_calls = .{ .tool_calls = &calls } }, .{ .err = error.Unavailable }, .{ .reply = report } },
        .two_submissions => &.{ .{ .err = error.Unavailable }, .{ .reply = report }, .{ .err = error.Unavailable }, .{ .reply = second_report } },
    };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "fake/foreground", steps);
    defer scripted.deinit();
    var provider: BlockingProvider = .{ .scripted = &scripted, .hold_call = if (busy) 1 else if (two_submissions) 2 else null };
    var app = App.init(allocator);
    defer app.deinit();
    var journal = try event_log.SessionWriter.openLazyAt(allocator, io, tmp.dir, tmp.dir, .{});
    defer journal.close();
    var session = Session.init(allocator);
    defer session.deinit();
    try session.attachJournal(&app, &journal);
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();
    defer provider.release_reply.store(true, .release);
    var engine = DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &app,
        .provider = .{ .ptr = &provider, .vtable = &.{ .complete = BlockingProvider.complete } },
    });
    defer engine.deinit();
    try engine.attachToRunner();

    if (busy) {
        const submitted = try hub.submitWithAttachments("Initial user request", "test", "busy-handback", &.{});
        try std.testing.expect(submitted.accepted);
        for (0..200) |_| {
            try engine.step();
            if (provider.entered.load(.acquire)) break;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        try std.testing.expect(provider.entered.load(.acquire));
    }

    if (scenario == .addressed) {
        const codemode = @import("../agent/codemode.zig");
        const cancelled = std.atomic.Value(bool).init(false);
        const res = try codemode.execute(allocator, io,
            \\delegate.handoff({ goal: 'Run checks', recipient: 'main_thread' });
            \\delegate.handoff({ goal: 'User review', recipient: 'user' });
            \\delegate.handoff({ goal: 'Implicit ambient' });
            \\delegate.wake({ goal: 'Routine timer', inMs: 0 });
        , .{ .workspace = tmp.dir, .cancelled = &cancelled, .delegation = runner.foregroundBridge() });
        defer res.deinit(allocator);
        try std.testing.expect(!res.failed);
        try std.testing.expect((try runner.store.evaluateWakes()).changed);
    } else {
        const created = try runner.store.createJob(.{
            .title = "Packet-bearing worker",
            .goal = "Run checks",
            .recipient_kind = .main_thread,
            .workflow = .{ .attention = .interrupting, .handoff_packet = if (scenario == .retry) null else .{ .goal = "Run checks" } },
        });
        created.deinit(allocator);
    }
    const job_id = "dlg_1";
    const work = (try runner.store.claimNextQueued()).?;
    defer work.deinit(allocator);
    try std.testing.expectEqualStrings(job_id, work.id);
    try std.testing.expectEqual(store_mod.StepApplyResult.applied, try runner.store.applyStepOutcome(work.id, work.rev, .{ .finish = outcome }));

    if (scenario == .addressed) {
        for ([_][]const u8{ "dlg_2", "dlg_3", "dlg_4" }) |expected_id| {
            const other = (try runner.store.claimNextQueued()).?;
            defer other.deinit(allocator);
            try std.testing.expectEqualStrings(expected_id, other.id);
            try std.testing.expectEqual(.applied, try runner.store.applyStepOutcome(other.id, other.rev, .{ .finish = "Other result" }));
        }
    }

    var ready = try runner.store.workProjection();
    defer ready.deinit();
    try std.testing.expectEqual(@as(usize, if (scenario == .addressed) 1 else 0), ready.need_you);
    try std.testing.expect(ready.find(job_id).?.obligation == null);
    try std.testing.expect(ready.find(job_id).?.report_pending);

    if (busy) {
        for (0..5) |_| try engine.step();
        try std.testing.expect(worker.isBusy());
        try std.testing.expectEqual(@as(usize, 1), app.pending_inputs.handoffs);
        try std.testing.expect(runner.store.isPendingReadyHandoff(.{ .id = work.id, .rev = work.rev }));
        provider.release_reply.store(true, .release);
    }
    if (two_submissions) {
        for (0..200) |_| {
            try engine.step();
            if (provider.entered.load(.acquire)) break;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        try std.testing.expect(provider.entered.load(.acquire));
        const second = try runner.store.createJob(.{ .goal = "Run next checks", .workflow = .{ .attention = .interrupting } });
        defer second.deinit(allocator);
        const next = (try runner.store.claimNextQueued()).?;
        defer next.deinit(allocator);
        try std.testing.expectEqual(.applied, try runner.store.applyStepOutcome(next.id, next.rev, .{ .finish = second_outcome }));
        for (0..5) |_| try engine.step();
        try std.testing.expectEqual(@as(usize, 1), app.pending_inputs.handoffs);
        provider.release_reply.store(true, .release);
    }
    for (0..200) |_| {
        try engine.step();
        if (!worker.isBusy()) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(!worker.isBusy());
    for (0..5) |_| try engine.step();
    try std.testing.expect(!worker.isBusy());

    try std.testing.expectEqual(@as(usize, steps.len), scripted.recordedCount());
    var evidence_count: usize = 0;
    var tool_results: usize = 0;
    for (scripted.recordedMessages(steps.len - 1)) |msg| {
        if (msg.role == .tool and std.mem.containsAtLeast(u8, msg.content, 1, "marker")) tool_results += 1;
        if (msg.role != .tool or !std.mem.containsAtLeast(u8, msg.content, 1, outcome)) continue;
        try std.testing.expect(std.mem.containsAtLeast(u8, msg.content, 1, "delegation_ready"));
        evidence_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), evidence_count);
    if (scenario == .tool_then_retry) try std.testing.expectEqual(@as(usize, 1), tool_results);

    const transcript = (try runner.store.snapshotTranscript(job_id)).?;
    defer transcript.deinit(allocator);
    const expected_state: store_mod.JobState = if (exhausted) .ready else .handled;
    try std.testing.expectEqual(expected_state, transcript.state);
    try std.testing.expect((try runner.store.claimNextQueued()) == null);
    if (two_submissions) {
        const second = (try runner.store.snapshotTranscript("dlg_2")).?;
        defer second.deinit(allocator);
        try std.testing.expectEqual(.handled, second.state);
        var second_reported: usize = 0;
        for (second.events) |event| {
            if (event.kind == .reported) second_reported += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), second_reported);
    }
    var reported_count: usize = 0;
    for (transcript.events) |event| {
        if (event.kind == .reported) reported_count += 1;
    }
    try std.testing.expectEqual(@as(usize, if (exhausted) 0 else 1), reported_count);

    const json = try hub.encodeSnapshotJson(allocator, "[]", true);
    defer allocator.free(json);
    const snapshot = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer snapshot.deinit();
    var user_count: usize = 0;
    var handoff_count: usize = 0;
    var report_count: usize = 0;
    var review_count: usize = 0;
    for (snapshot.value.object.get("entries").?.array.items) |entry| {
        const role = entry.object.get("role").?.string;
        const text = entry.object.get("text").?.string;
        if (std.mem.eql(u8, role, "user")) user_count += 1;
        if (std.mem.eql(u8, role, "handoff_sent")) handoff_count += 1;
        if (std.mem.eql(u8, role, "assistant") and std.mem.containsAtLeast(u8, text, 1, "Checks passed")) report_count += 1;
        if (std.mem.containsAtLeast(u8, text, 1, "ready for review")) {
            try std.testing.expect(std.mem.containsAtLeast(u8, text, 1, "User review"));
            review_count += 1;
        }
        try std.testing.expect(!std.mem.containsAtLeast(u8, text, 1, "wake fired"));
    }
    try std.testing.expectEqual(@as(usize, if (busy) 1 else 0), user_count);
    try std.testing.expectEqual(@as(usize, if (two_submissions) 2 else 1), handoff_count);
    try std.testing.expectEqual(@as(usize, if (two_submissions) 2 else if (exhausted) 0 else 1), report_count);
    try std.testing.expectEqual(@as(usize, if (scenario == .addressed) 1 else 0), review_count);
}

test "daemon restart replays one idle handback after acknowledgment but before broadcast" {
    try testHandbackCrashReplay(.after_ack);
}

test "daemon restart reconciles a durable handback before acknowledgment without regenerating it" {
    try testHandbackCrashReplay(.before_ack);
}

test "daemon does not acknowledge an unjournaled report against persistent Work" {
    try testHandbackCrashReplay(.no_journal);
}

test "daemon refuses to regenerate a committed report while receipt recovery is unavailable" {
    try testHandbackCrashReplay(.unreadable);
}

test "daemon restart replays native report prose from a tool-call response once" {
    try testHandbackCrashReplay(.with_tool);
}

test "daemon reconnect restores an acknowledged report outside the selected fork after a second stop" {
    try testHandbackCrashReplay(.other_fork);
}

fn testHandbackCrashReplay(scenario: enum { after_ack, before_ack, no_journal, unreadable, with_tool, other_fork }) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const report = "Checks passed after the worker ran [[delegation:dlg_1]].";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const steps: []const provider_mod.ScriptedChatProvider.Step = if (scenario == .with_tool) &.{
        .{ .tool_calls = .{ .text = report, .tool_calls = &.{.{ .id = "crash-check", .name = "codemode", .arguments = "{\"reasoning\":\"Checkpoint\",\"code\":\"return 1;\"}" }} } },
        .{ .reply = "Post-tool reply." },
    } else &.{.{ .reply = report }};
    var provider = provider_mod.ScriptedChatProvider.init(allocator, "fake/foreground", steps);
    defer provider.deinit();

    {
        var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
        defer runner.deinit();
        try runner.startControlSocket();
        const hub = runner.surfaceHub().?;
        var journal = try event_log.SessionWriter.openLazyAt(allocator, io, tmp.dir, tmp.dir, .{});
        defer journal.close();
        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        if (scenario != .no_journal) try session.attachJournal(&app, &journal);
        if (scenario == .with_tool) session.tools = @import("../agent/tools.zig").assistant_tools[0..];
        var worker = TurnWorker.init(allocator);
        defer worker.deinit();
        var engine = DaemonEngine.init(allocator, io, .{
            .runner = &runner,
            .session = &session,
            .worker = &worker,
            .app = &app,
            .provider = provider.chatProvider(),
        });
        defer engine.deinit();
        try engine.attachToRunner();
        const ref = try runner.store.createJob(.{ .goal = "Check the handback", .workflow = .{ .attention = .interrupting, .handoff_packet = .{ .goal = "Check" } } });
        defer ref.deinit(allocator);
        const work = (try runner.store.claimNextQueued()).?;
        defer work.deinit(allocator);
        try std.testing.expectEqual(.applied, try runner.store.applyStepOutcome(work.id, work.rev, .{ .finish = "Checks passed." }));
        try engine.step();
        try worker.waitForCompletionWithoutApplyingForTest(io);
        if (scenario == .after_ack or scenario == .no_journal) {
            engine.test_stop_before_mirror = true;
            try std.testing.expectError(error.TestInterruptedBeforeMirror, engine.step());
        }
        const checked = (try runner.store.snapshotTranscript(ref.id)).?;
        defer checked.deinit(allocator);
        try std.testing.expectEqual(if (scenario == .after_ack) store_mod.JobState.handled else .ready, checked.state);
        const before = try hub.encodeSnapshotJson(allocator, "[]", true);
        defer allocator.free(before);
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, before, report));
    }

    if (scenario == .no_journal) {
        try std.testing.expect((try event_log.loadLatestSessionFork(allocator, io, tmp.dir)) == null);
        return;
    }
    if (scenario == .unreadable) {
        const ids = try event_log.listSessionIds(allocator, io, tmp.dir);
        defer event_log.freeSessionIds(allocator, ids);
        try std.testing.expectEqual(@as(usize, 1), ids.len);
        var sessions = try tmp.dir.openDir(io, ".simplex/sessions", .{});
        defer sessions.close(io);
        const file_name = try std.fmt.allocPrint(allocator, "{s}.jsonl", .{ids[0]});
        defer allocator.free(file_name);
        const file = try sessions.openFile(io, file_name, .{ .mode = .read_write });
        defer file.close(io);
        const saved_len = try file.length(io);
        try file.writePositionalAll(io, "invalid-record\n", saved_len);
        {
            var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
            defer runner.deinit();
            var app = App.init(allocator);
            defer app.deinit();
            var session = Session.init(allocator);
            defer session.deinit();
            try session.recoverAssistantReports(&app, io, tmp.dir, &runner.store, null);
            var worker = TurnWorker.init(allocator);
            defer worker.deinit();
            var engine = DaemonEngine.init(allocator, io, .{
                .runner = &runner,
                .session = &session,
                .worker = &worker,
                .app = &app,
                .provider = provider.chatProvider(),
            });
            defer engine.deinit();
            try engine.attachToRunner();
            for (0..5) |_| try engine.step();
            try std.testing.expect(!worker.isBusy());
            try std.testing.expectEqual(@as(usize, 1), provider.recordedCount());
        }
        try file.setLength(io, saved_len);
    }
    if (scenario == .other_fork) {
        var unrelated = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .session_id = "ffffffff-ffff-7fff-bfff-ffffffffffff" });
        defer unrelated.close();
        _ = try unrelated.append(.{ .user_request = .{ .text = "An unrelated conversation." } });
    }
    for (0..if (scenario == .other_fork) @as(usize, 3) else 2) |reopen_index| {
        var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
        defer runner.deinit();
        try runner.startControlSocket();
        const hub = runner.surfaceHub().?;
        const fork = (try event_log.loadLatestSessionFork(allocator, io, tmp.dir)) orelse return error.MissingReportTranscript;
        defer fork.deinit(allocator);
        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        try session.attachFork(&app, fork);
        if (scenario == .other_fork) {
            try std.testing.expectEqual(@as(usize, 1), app.entryCount());
            try std.testing.expectEqualStrings("An unrelated conversation.", app.entryText(0));
        }
        try session.recoverAssistantReports(&app, io, tmp.dir, &runner.store, fork);
        if (scenario == .other_fork and reopen_index == 0) {
            const checked = (try runner.store.snapshotTranscript("dlg_1")).?;
            defer checked.deinit(allocator);
            try std.testing.expectEqual(.handled, checked.state);
            try std.testing.expectEqualStrings(report, app.entryText(1));
            const before = try hub.encodeSnapshotJson(allocator, "[]", true);
            defer allocator.free(before);
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, before, report));
            continue;
        }
        var worker = TurnWorker.init(allocator);
        defer worker.deinit();
        var engine = DaemonEngine.init(allocator, io, .{
            .runner = &runner,
            .session = &session,
            .worker = &worker,
            .app = &app,
            .provider = provider.chatProvider(),
        });
        defer engine.deinit();
        try engine.attachToRunner();
        for (0..5) |_| try engine.step();
        try std.testing.expect(!worker.isBusy());
        try std.testing.expect((try runner.store.claimNextQueued()) == null);
        try std.testing.expectEqual(steps.len, provider.recordedCount());
        const checked = (try runner.store.snapshotTranscript("dlg_1")).?;
        defer checked.deinit(allocator);
        try std.testing.expectEqual(.handled, checked.state);
        var dispositions: usize = 0;
        for (checked.events) |evt| {
            if (evt.kind == .reported) dispositions += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), dispositions);
        const snapshot = try hub.encodeSnapshotJson(allocator, "[]", true);
        defer allocator.free(snapshot);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, snapshot, report));
        const page = try hub.encodeTranscriptPageJson(allocator, null, 40);
        defer allocator.free(page);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, page, report));
    }
}

const TestModelGate = struct {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const queue_timeout = Io.Duration.fromSeconds(2);

    started: Io.Event = .unset,
    release: Io.Event = .unset,
    selections: usize = 0,

    fn list(ctx: *anyopaque, alloc: Allocator) Allocator.Error!?[][]u8 {
        const self: *TestModelGate = @ptrCast(@alignCast(ctx));
        self.started.set(io);
        self.release.waitUncancelable(io);
        const models = try alloc.alloc([]u8, 1);
        errdefer alloc.free(models);
        models[0] = try alloc.dupe(u8, "fake/current");
        return models;
    }

    fn select(ctx: *anyopaque, alloc: Allocator, model: ?[]const u8, effort: ?[]const u8, _: *ChatProvider) Allocator.Error!daemon_hub_mod.ModelSelectionResult {
        const self: *TestModelGate = @ptrCast(@alignCast(ctx));
        self.started.set(io);
        self.release.waitUncancelable(io);
        self.selections += 1;
        const model_copy = try alloc.dupe(u8, model.?);
        errdefer alloc.free(model_copy);
        return .{ .ok = true, .model = model_copy, .effort = try alloc.dupe(u8, effort.?) };
    }

    fn waitForQueue(engine: *DaemonEngine) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = engine.command_pipe.readFd().?, .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 2000));
    }

    fn call(engine: *DaemonEngine, operation: ModelRequest.Operation) !?ModelRequest.Result {
        return engine.requestModelOperation(allocator, operation, queue_timeout);
    }

    fn exercise(comptime kind: std.meta.Tag(ModelRequest.Operation)) !void {
        var gate: TestModelGate = .{};
        var runner = AssistantRunner.initInMemory(allocator, io, .{});
        defer runner.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        var worker = TurnWorker.init(allocator);
        defer worker.deinit();
        var app = App.init(allocator);
        defer app.deinit();
        var engine = DaemonEngine.init(allocator, io, .{
            .runner = &runner,
            .session = &session,
            .worker = &worker,
            .app = &app,
            .provider = undefined,
            .model_hook = .{ .ctx = &gate, .list_models = list, .set_model = select },
        });
        defer engine.deinit();

        const operation: ModelRequest.Operation = switch (kind) {
            .list => .list,
            .select => .{ .select = .{ .model = "fake/after", .effort = "high" } },
        };
        var first = try io.concurrent(call, .{ &engine, operation });
        var first_joined = false;
        defer if (!first_joined) {
            gate.release.set(io);
            if (first.cancel(io) catch null) |result| switch (result) {
                .list => |out| if (out catch null) |models| {
                    for (models) |model| allocator.free(model);
                    allocator.free(models);
                },
                .select => |out| if (out catch null) |selection| selection.deinit(allocator),
            };
        };
        try waitForQueue(&engine);
        var step = try io.concurrent(DaemonEngine.step, .{&engine});
        defer {
            gate.release.set(io);
            step.cancel(io) catch {};
        }
        try gate.started.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });

        const queued = try call(&engine, .{ .select = .{ .model = "fake/must-not-apply", .effort = "low" } });
        try std.testing.expect(queued == null);
        if (kind == .select) engine.requestStop();
        gate.release.set(io);
        try step.await(io);

        first_joined = true;
        const result = (try first.await(io)) orelse return error.InFlightRequestLost;
        switch (kind) {
            .list => {
                const models = (try result.list) orelse return error.ModelCatalogLost;
                defer {
                    for (models) |model| allocator.free(model);
                    allocator.free(models);
                }
                try std.testing.expectEqual(@as(usize, 1), models.len);
                try std.testing.expectEqualStrings("fake/current", models[0]);
                try engine.step();
                try std.testing.expectEqual(@as(usize, 0), gate.selections);
            },
            .select => {
                const selection = try result.select;
                defer selection.deinit(allocator);
                try std.testing.expect(selection.ok);
                try std.testing.expectEqualStrings("fake/after", selection.model);
                try std.testing.expectEqualStrings("high", selection.effort);
                try std.testing.expectEqual(@as(usize, 1), gate.selections);
                try std.testing.expect((try call(&engine, operation)) == null);
            },
        }
    }
};

test "daemon model RPC: slow listing completes but a queued selection times out without switching" {
    try TestModelGate.exercise(.list);
}

test "daemon model RPC: a dequeued selection returns its actual result after the queue deadline and shutdown" {
    try TestModelGate.exercise(.select);
}

test "DaemonEngine with attached journal broadcasts live prose stream_delta chunks and deduplicates final entry_append" {
    const GatedJournalStreamProvider = struct {
        block1_sent: std.atomic.Value(bool) = .init(false),
        release_block2: std.atomic.Value(bool) = .init(false),
        block2_sent: std.atomic.Value(bool) = .init(false),
        release_finish: std.atomic.Value(bool) = .init(false),

        fn chatProvider(self: *@This()) ChatProvider {
            return .{
                .ptr = self,
                .vtable = &.{ .complete = completeErased },
            };
        }

        fn completeErased(
            ptr: *anyopaque,
            alloc: Allocator,
            call_io: Io,
            request: provider_mod.ChatRequest,
        ) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const sink = request.stream_sink orelse return error.InvalidResponse;

            _ = sink.emit("First live paragraph.\n\n");
            self.block1_sent.store(true, .release);
            while (!self.release_block2.load(.acquire)) {
                call_io.sleep(.fromMilliseconds(2), .awake) catch {};
            }

            _ = sink.emit("Second live paragraph.\n\n");
            self.block2_sent.store(true, .release);
            while (!self.release_finish.load(.acquire)) {
                call_io.sleep(.fromMilliseconds(2), .awake) catch {};
            }

            _ = sink.emit("Final tail.");
            return .{
                .model = try alloc.dupe(u8, "fake/journal-stream"),
                .text = try alloc.dupe(u8, "First live paragraph.\n\nSecond live paragraph.\n\nFinal tail."),
            };
        }
    };

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const hub = runner.surfaceHub().?;

    var peer: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &peer));
    defer _ = std.c.close(peer[1]);
    setFdNonBlockingForTest(peer[0]);
    setFdNonBlockingForTest(peer[1]);
    _ = try hub.addSubscriber(peer[0], "web-stream-test", "{\"counts\":{},\"jobs\":[]}", true, "");

    var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer journal.close();

    var fake = GatedJournalStreamProvider{};
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    try session.attachJournal(&app, &journal);
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    var engine = DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &app,
        .provider = fake.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const sub = try hub.submit("stream prose in journaled daemon", "web-stream-test");
    try std.testing.expect(sub.accepted);

    var live_buf: std.ArrayList(u8) = .empty;
    defer live_buf.deinit(allocator);

    var ticks: usize = 0;
    while (ticks < 200) : (ticks += 1) {
        try engine.step();
        try readHubEventsForTest(allocator, io, peer[1], &live_buf);
        if (fake.block1_sent.load(.acquire) and std.mem.indexOf(u8, live_buf.items, "First live paragraph.") != null) break;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(worker.isBusy());
    try std.testing.expect(std.mem.indexOf(u8, live_buf.items, "\"type\":\"stream_delta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, live_buf.items, "First live paragraph.") != null);
    try std.testing.expect(std.mem.indexOf(u8, live_buf.items, "\"role\":\"assistant\"") == null);

    fake.release_block2.store(true, .release);
    ticks = 0;
    while (ticks < 200) : (ticks += 1) {
        try engine.step();
        try readHubEventsForTest(allocator, io, peer[1], &live_buf);
        if (fake.block2_sent.load(.acquire) and std.mem.indexOf(u8, live_buf.items, "Second live paragraph.") != null) break;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(worker.isBusy());
    try std.testing.expect(std.mem.indexOf(u8, live_buf.items, "Second live paragraph.") != null);
    try std.testing.expect(std.mem.indexOf(u8, live_buf.items, "\"role\":\"assistant\"") == null);

    fake.release_finish.store(true, .release);
    ticks = 0;
    while (ticks < 200) : (ticks += 1) {
        try engine.step();
        try readHubEventsForTest(allocator, io, peer[1], &live_buf);
        if (!worker.isBusy() and std.mem.indexOf(u8, live_buf.items, "\"role\":\"assistant\"") != null) break;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(!worker.isBusy());

    var assistant_entry_appends: usize = 0;
    var text_stream_deltas: usize = 0;
    var lines = std.mem.splitScalar(u8, live_buf.items, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, "\"type\":\"stream_delta\"") != null and
            std.mem.indexOf(u8, line, "\"channel\":\"text\"") != null and
            std.mem.indexOf(u8, line, "\"delta\":\"\"") == null)
        {
            text_stream_deltas += 1;
        }
        if (std.mem.indexOf(u8, line, "\"type\":\"entry_append\"") != null and
            std.mem.indexOf(u8, line, "\"role\":\"assistant\"") != null)
        {
            assistant_entry_appends += 1;
            try std.testing.expect(std.mem.indexOf(u8, line, "First live paragraph.\\n\\nSecond live paragraph.\\n\\nFinal tail.") != null);
        }
    }
    try std.testing.expect(text_stream_deltas >= 2);
    try std.testing.expectEqual(@as(usize, 1), assistant_entry_appends);

    hub.mutex.lockUncancelable(io);
    defer hub.mutex.unlock(io);
    try std.testing.expectEqual(@as(usize, 0), hub.streaming_text.items.len);
    var hub_assistant_entries: usize = 0;
    for (hub.entries.items) |entry| {
        if (std.mem.eql(u8, entry.role, "assistant")) hub_assistant_entries += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), hub_assistant_entries);
}

test "keyed foreground submit replays the original receipt after daemon restart and transcript eviction" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const control_socket = @import("control_socket.zig");
    const Attachment = struct {
        id: []const u8 = "0123456789abcdef",
        name: ?[]const u8 = null,
    };
    const upload_file = "uploads/0123456789abcdef-example.txt";
    const Request = struct {
        op: []const u8 = "submit",
        text: []const u8 = "Remember this request",
        client_id: []const u8 = "test-pane",
        submission_id: ?[]const u8 = "lost-reply",
        attachments: []const Attachment = &.{.{}},
    };
    const Client = struct {
        fn call(path: []const u8, req: Request) !daemon_hub_mod.SubmitResult {
            const line = try control_socket.sendRequest(allocator, io, path, req);
            defer allocator.free(line);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            const obj = parsed.value.object;
            if (!obj.get("ok").?.bool) {
                const code = obj.get("error").?.string;
                if (std.mem.eql(u8, code, "internal_error")) return error.Unavailable;
                try std.testing.expectEqualStrings("idempotency_conflict", code);
                return error.KeyConflict;
            }
            return .{
                .accepted = obj.get("accepted").?.bool,
                .seq = @intCast(obj.get("seq").?.integer),
                .draft_rev = @intCast(obj.get("draft_rev").?.integer),
                .entry_id = @intCast(obj.get("entry_id").?.integer),
            };
        }
        fn race(path: []const u8, result: *anyerror!daemon_hub_mod.SubmitResult) void {
            result.* = call(path, .{});
        }
        fn waitFor(sub: *control_socket.Subscription, event_type: []const u8) !std.json.Parsed(std.json.Value) {
            while (true) {
                const line = try sub.nextEvent(2000);
                defer allocator.free(line);
                var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{ .allocate = .alloc_always });
                if (std.mem.eql(u8, parsed.value.object.get("type").?.string, event_type)) return parsed;
                parsed.deinit();
            }
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "uploads");
    try tmp.dir.writeFile(io, .{ .sub_path = upload_file, .data = "fixture" });
    var provider = provider_mod.ScriptedChatProvider.init(allocator, "fake/foreground", &.{.{ .reply = "received" }});
    defer provider.deinit();
    var original: daemon_hub_mod.SubmitResult = undefined;

    for (0..2) |startup| {
        var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
        defer runner.deinit();
        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        var worker = TurnWorker.init(allocator);
        defer worker.deinit();
        try runner.startControlSocketDeferred();
        var engine = DaemonEngine.init(allocator, io, .{
            .runner = &runner,
            .session = &session,
            .worker = &worker,
            .app = &app,
            .provider = provider.chatProvider(),
        });
        defer engine.deinit();
        defer runner.stopControlSocket();
        try engine.attachToRunner();
        try runner.bindControlSocket();
        const path = runner.controlSocketPath().?;
        if (startup == 0) {
            {
                var sub = try control_socket.Subscription.connect(allocator, io, path, "test-pane");
                defer sub.close();
                (try Client.waitFor(&sub, "snapshot")).deinit();
                try sub.sendCommand(Request{});
                var retried: anyerror!daemon_hub_mod.SubmitResult = undefined;
                const thread = try std.Thread.spawn(.{}, Client.race, .{ path, &retried });
                const entry = Client.waitFor(&sub, "entry_append");
                thread.join();
                const accepted_entry = try entry;
                defer accepted_entry.deinit();
                original = try retried;
                try std.testing.expect(original.accepted);
                try std.testing.expectEqual(original.entry_id, @as(u64, @intCast(accepted_entry.value.object.get("entry").?.object.get("id").?.integer)));
            }
            try std.testing.expectEqual(original, try Client.call(path, .{}));
            try engine.step();
            for (0..400) |_| {
                if (!worker.isBusy()) break;
                try io.sleep(.fromMilliseconds(5), .awake);
                try engine.step();
            }
            try std.testing.expect(!worker.isBusy());
            try std.testing.expectEqual(@as(usize, 1), provider.recordedCount());

            for (0..daemon_hub_mod.max_transcript_entries) |index| {
                const key = try std.fmt.allocPrint(allocator, "filler-{d}", .{index});
                defer allocator.free(key);
                try std.testing.expect((try Client.call(path, .{ .text = "/model", .submission_id = key, .attachments = &.{} })).accepted);
            }
            try std.testing.expectEqual(original, try Client.call(path, .{}));
            try tmp.dir.deleteFile(io, upload_file);
            try std.testing.expectEqual(original, try Client.call(path, .{}));
        } else {
            try std.testing.expectEqual(original, try Client.call(path, .{}));
            try std.testing.expectError(error.KeyConflict, Client.call(path, .{ .text = "Changed payload" }));
            try std.testing.expectError(error.KeyConflict, Client.call(path, .{ .attachments = &.{.{ .name = "changed.txt" }} }));
            var sub = try control_socket.Subscription.connect(allocator, io, path, "test-pane");
            defer sub.close();
            (try Client.waitFor(&sub, "snapshot")).deinit();
            try sub.sendCommand(Request{});
            const ack = try Client.waitFor(&sub, "submit_ack");
            defer ack.deinit();
            const fields = ack.value.object;
            try std.testing.expectEqual(original, daemon_hub_mod.SubmitResult{
                .accepted = fields.get("accepted").?.bool,
                .entry_id = @intCast(fields.get("entry_id").?.integer),
                .seq = @intCast(fields.get("seq").?.integer),
                .draft_rev = @intCast(fields.get("draft_rev").?.integer),
            });
            try sub.sendCommand(Request{ .text = "Changed payload" });
            const nack = try Client.waitFor(&sub, "submit_nack");
            defer nack.deinit();
            try std.testing.expectEqualStrings("idempotency_conflict", nack.value.object.get("code").?.string);
        }
        try engine.step();
        try std.testing.expect(!worker.isBusy());
        try std.testing.expectEqual(@as(usize, 1), provider.recordedCount());
        if (startup == 1) {
            runner.store.mutex.lockUncancelable(io);
            runner.store.journal_write_failed = true;
            runner.store.mutex.unlock(io);
            try std.testing.expectError(error.Unavailable, Client.call(path, .{ .submission_id = "will-not-commit", .attachments = &.{} }));
            try engine.step();
            try std.testing.expect(!worker.isBusy());
            try std.testing.expectEqual(@as(usize, 1), provider.recordedCount());
            runner.store.mutex.lockUncancelable(io);
            runner.store.journal_write_failed = false;
            runner.store.mutex.unlock(io);
            const other = try Client.call(path, .{ .client_id = "other-pane", .attachments = &.{} });
            try std.testing.expect(other.accepted and other.entry_id != original.entry_id);
            const unkeyed = try Client.call(path, .{ .submission_id = null, .attachments = &.{} });
            try std.testing.expect(unkeyed.entry_id != (try Client.call(path, .{ .submission_id = "", .attachments = &.{} })).entry_id);
        }
    }
}

test "side chat completes full turn without blocking or being blocked by foreground_busy" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const GateProvider = struct {
        started: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        fn chatProvider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &.{ .complete = complete } };
        }

        fn complete(ptr: *anyopaque, alloc: Allocator, call_io: Io, _: provider_mod.ChatRequest) ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.started.store(true, .release);
            for (0..300) |_| {
                if (self.release.load(.acquire)) break;
                call_io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
            return .{
                .text = alloc.dupe(u8, "Main foreground reply") catch return error.OutOfMemory,
                .model = alloc.dupe(u8, "main-model") catch return error.OutOfMemory,
            };
        }
    };

    const FastSideProvider = struct {
        fn chatProvider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &.{ .complete = complete } };
        }

        fn complete(_: *anyopaque, alloc: Allocator, _: Io, _: provider_mod.ChatRequest) ChatProvider.Error!provider_mod.ChatResponse {
            return .{
                .text = alloc.dupe(u8, "Side reply while foreground busy") catch return error.OutOfMemory,
                .model = alloc.dupe(u8, "openai/qwen4-35b-a3b") catch return error.OutOfMemory,
            };
        }

        fn create(ctx: *anyopaque, alloc: Allocator, _: ?[]const u8, _: bool) anyerror!side_chat_mod.OwnedProvider {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return .{
                .chat = self.chatProvider(),
                .model_label = try alloc.dupe(u8, "openai/qwen4-35b-a3b"),
                .provider_name = try alloc.dupe(u8, "openai"),
            };
        }
    };

    var fg_gate = GateProvider{};
    var side_fast = FastSideProvider{};
    var session = Session.init(allocator);
    defer session.deinit();
    var app = App.init(allocator);
    defer app.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    var engine = DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &app,
        .provider = fg_gate.chatProvider(),
        .side_chat_provider_factory = .{
            .ctx = &side_fast,
            .create = FastSideProvider.create,
        },
    });
    defer engine.deinit();
    try engine.attachToRunner();

    try std.testing.expect(try worker.startWithPrompt(io, &session, &app, fg_gate.chatProvider(), "Long main turn", "Long main turn"));
    for (0..100) |_| {
        if (fg_gate.started.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(fg_gate.started.load(.acquire));
    try engine.step();
    try std.testing.expect(engine.foreground_busy.load(.acquire));

    const pool = engine.sideChatPool().?;
    const started = try pool.startChat(.{
        .mode = .blank,
        .initial_prompt = "Quick side question",
    });
    defer started.deinit(allocator);

    var side_done = false;
    for (0..200) |_| {
        const json = try pool.encodeChatJson(allocator, started.id);
        defer allocator.free(json);
        if (std.mem.indexOf(u8, json, "Side reply while foreground busy") != null) {
            side_done = true;
            break;
        }
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(side_done);
    try std.testing.expect(engine.foreground_busy.load(.acquire));

    fg_gate.release.store(true, .release);
    for (0..200) |_| {
        try engine.step();
        if (!engine.foreground_busy.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(!engine.foreground_busy.load(.acquire));
}

test "daemon restart preserves latest turns and does not replay aged-out historical handback reports or ancient unknown bash calls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const s1_id = "01900000-0000-7000-8000-000000000401";
    const s2_id = "01900000-0000-7000-8000-000000000402";
    const arena_1 = "Browser Arena Contender #1 — KasmVNC is LIVE right now.";
    const arena_2 = "Browser Arena Contender #2 — Neko v3 is LIVE right now.";
    const latest_user = "activate";
    const latest_reply = "Activated — cutover fires in ~14 seconds.";

    {
        var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
        defer runner.deinit();

        const j1 = try runner.store.createJob(.{ .goal = "Arena 1", .workflow = .{ .attention = .interrupting, .handoff_packet = .{ .goal = "Arena 1" } } });
        defer j1.deinit(allocator);
        const w1 = (try runner.store.claimNextQueued()).?;
        defer w1.deinit(allocator);
        try std.testing.expectEqual(.applied, try runner.store.applyStepOutcome(w1.id, w1.rev, .{ .finish = "Arena 1 done." }));
        const p1 = try runner.store.pendingReadyHandoffs();
        defer {
            for (p1) |item| item.deinit(allocator);
            allocator.free(p1);
        }
        try std.testing.expectEqual(@as(usize, 1), p1.len);
        const c1 = (try runner.store.claimReadyHandoff(allocator, p1[0])).?;
        defer {
            allocator.free(c1.title);
            allocator.free(c1.evidence);
            if (c1.packet) |pkt| pkt.deinit(allocator);
        }
        try std.testing.expect(try runner.store.finishReadyReport(p1[0], true));

        const j2 = try runner.store.createJob(.{ .goal = "Arena 2", .workflow = .{ .attention = .interrupting, .handoff_packet = .{ .goal = "Arena 2" } } });
        defer j2.deinit(allocator);
        const w2 = (try runner.store.claimNextQueued()).?;
        defer w2.deinit(allocator);
        try std.testing.expectEqual(.applied, try runner.store.applyStepOutcome(w2.id, w2.rev, .{ .finish = "Arena 2 done." }));
        const p2 = try runner.store.pendingReadyHandoffs();
        defer {
            for (p2) |item| item.deinit(allocator);
            allocator.free(p2);
        }
        try std.testing.expectEqual(@as(usize, 1), p2.len);
        const c2 = (try runner.store.claimReadyHandoff(allocator, p2[0])).?;
        defer {
            allocator.free(c2.title);
            allocator.free(c2.evidence);
            if (c2.packet) |pkt| pkt.deinit(allocator);
        }
        try std.testing.expect(try runner.store.finishReadyReport(p2[0], true));

        {
            var s1 = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .session_id = s1_id, .model = "stub" });
            defer s1.close();
            const req = try s1.append(.{ .user_request = .{ .text = "start arena" } });
            _ = try s1.append(.{ .model_reply = .{
                .model = "stub",
                .kind = .answer,
                .text = arena_1,
                .request = req,
                .handback_keys = &.{.{ .id = j1.id, .rev = 0 }},
                .final = true,
            } });
            const rep_call = try s1.append(.{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "bash()", .request = req } });
            const exec = try s1.append(.{ .execution = .{ .reply = rep_call } });
            _ = try s1.append(.{ .bash_call = .{ .execution = exec, .command = "systemctl restart daemon-old-1" } });
        }

        {
            var s2 = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
                .session_id = s2_id,
                .forked_from = s1_id,
                .model = "stub",
            });
            defer s2.close();
            const req = try s2.append(.{ .user_request = .{ .text = "continue arena" } });
            _ = try s2.append(.{ .model_reply = .{
                .model = "stub",
                .kind = .answer,
                .text = arena_2,
                .request = req,
                .handback_keys = &.{.{ .id = j2.id, .rev = 0 }},
                .final = true,
            } });
            const rep_call = try s2.append(.{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "bash()", .request = req } });
            const exec = try s2.append(.{ .execution = .{ .reply = rep_call } });
            _ = try s2.append(.{ .bash_call = .{ .execution = exec, .command = "systemctl restart daemon-old-2" } });
        }

        var prev: []u8 = try allocator.dupe(u8, s2_id);
        defer allocator.free(prev);

        var s_idx: usize = 3;
        while (s_idx <= 20) : (s_idx += 1) {
            var sid_buf: [36]u8 = undefined;
            const sid = try std.fmt.bufPrint(&sid_buf, "01900000-0000-7000-8000-{d:0>12}", .{400 + s_idx});
            var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
                .session_id = sid,
                .forked_from = prev,
                .model = "stub",
            });
            defer writer.close();

            var t: usize = 0;
            while (t < 2) : (t += 1) {
                var u_buf: [64]u8 = undefined;
                var a_buf: [64]u8 = undefined;
                const u_text = if (s_idx == 20 and t == 1)
                    latest_user
                else
                    try std.fmt.bufPrint(&u_buf, "recent prompt s{d}-t{d}", .{ s_idx, t });
                const a_text = if (s_idx == 20 and t == 1)
                    latest_reply
                else
                    try std.fmt.bufPrint(&a_buf, "recent reply s{d}-t{d}", .{ s_idx, t });
                const req = try writer.append(.{ .user_request = .{ .text = u_text } });
                _ = try writer.append(.{ .model_reply = .{
                    .model = "stub",
                    .kind = .answer,
                    .text = a_text,
                    .request = req,
                    .final = true,
                } });
            }

            allocator.free(prev);
            prev = try allocator.dupe(u8, sid);
        }
    }

    var provider = provider_mod.ScriptedChatProvider.init(allocator, "fake/foreground", &.{});
    defer provider.deinit();

    var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const hub = runner.surfaceHub().?;

    const fork = (try event_log.loadLatestSessionFork(allocator, io, tmp.dir)) orelse return error.MissingJournalReplay;
    defer fork.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 20), fork.chain_session_ids.len);

    var journal = try event_log.SessionWriter.openLazyWithMeta(allocator, io, tmp.dir, .{
        .forked_from = fork.parent_session_id,
        .model = "stub",
    });
    defer journal.close();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();

    try session.attachFork(&app, fork);
    try session.recoverAssistantReports(&app, io, tmp.dir, &runner.store, fork);
    try session.attachJournal(&app, &journal);

    try std.testing.expectEqual(@as(usize, 40), app.entryCount());
    try std.testing.expectEqualStrings(latest_user, app.entryText(app.entryCount() - 2));
    try std.testing.expectEqualStrings(latest_reply, app.entryText(app.entryCount() - 1));

    var worker = TurnWorker.init(allocator);
    defer worker.deinit();
    var engine = DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &app,
        .provider = provider.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();
    try engine.step();

    const snapshot = try hub.encodeSnapshotJson(allocator, "[]", true);
    defer allocator.free(snapshot);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, latest_reply) != null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, snapshot, arena_1));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, snapshot, arena_2));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, snapshot, "outcome unknown"));

    var found_arena_1: usize = 0;
    var found_arena_2: usize = 0;
    var found_latest_reply: usize = 0;
    var cursor: ?[]u8 = null;
    defer if (cursor) |c| allocator.free(c);

    var pages: usize = 0;
    while (pages < 10) : (pages += 1) {
        const page_json = try hub.encodeTranscriptPageJson(allocator, cursor, 20);
        defer allocator.free(page_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, page_json, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        for (obj.get("entries").?.array.items) |entry| {
            const txt = entry.object.get("text").?.string;
            if (std.mem.eql(u8, txt, arena_1)) found_arena_1 += 1;
            if (std.mem.eql(u8, txt, arena_2)) found_arena_2 += 1;
            if (std.mem.eql(u8, txt, latest_reply)) found_latest_reply += 1;
        }
        if (!obj.get("has_more").?.bool) break;
        const next_cur = obj.get("oldest_cursor").?.string;
        if (cursor) |old| allocator.free(old);
        cursor = try allocator.dupe(u8, next_cur);
    }

    try std.testing.expectEqual(@as(usize, 1), found_latest_reply);
    try std.testing.expectEqual(@as(usize, 1), found_arena_1);
    try std.testing.expectEqual(@as(usize, 1), found_arena_2);
}

test "daemon restart after /clear does not dump pre-clear historical handback reports into fresh root session" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const old_report = "Old pre-clear worker report.";

    {
        var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
        defer runner.deinit();

        const j1 = try runner.store.createJob(.{ .goal = "Old task", .workflow = .{ .attention = .interrupting, .handoff_packet = .{ .goal = "Old task" } } });
        defer j1.deinit(allocator);
        const w1 = (try runner.store.claimNextQueued()).?;
        defer w1.deinit(allocator);
        try std.testing.expectEqual(.applied, try runner.store.applyStepOutcome(w1.id, w1.rev, .{ .finish = "Old done." }));
        const p1 = try runner.store.pendingReadyHandoffs();
        defer {
            for (p1) |item| item.deinit(allocator);
            allocator.free(p1);
        }
        try std.testing.expectEqual(@as(usize, 1), p1.len);
        const c1 = (try runner.store.claimReadyHandoff(allocator, p1[0])).?;
        defer {
            allocator.free(c1.title);
            allocator.free(c1.evidence);
            if (c1.packet) |pkt| pkt.deinit(allocator);
        }
        try std.testing.expect(try runner.store.finishReadyReport(p1[0], true));

        var s1 = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = "01900000-0000-7000-8000-000000000501",
            .model = "stub",
        });
        defer s1.close();
        const r1 = try s1.append(.{ .user_request = .{ .text = "start old work" } });
        _ = try s1.append(.{ .model_reply = .{
            .model = "stub",
            .kind = .answer,
            .text = old_report,
            .request = r1,
            .handback_keys = &.{.{ .id = j1.id, .rev = 0 }},
            .final = true,
        } });
        _ = try s1.append(.{ .user_request = .{ .text = "thanks, clearing next" } });

        var s2 = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = "01900000-0000-7000-8000-000000000502",
            .forked_from = null,
            .model = "stub",
        });
        defer s2.close();
        const r2 = try s2.append(.{ .user_request = .{ .text = "fresh after clear" } });
        _ = try s2.append(.{ .model_reply = .{
            .model = "stub",
            .kind = .answer,
            .text = "fresh reply",
            .request = r2,
            .final = true,
        } });
    }

    var runner = (try AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    const fork = (try event_log.loadLatestSessionFork(allocator, io, tmp.dir)) orelse return error.MissingJournalReplay;
    defer fork.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    try session.attachFork(&app, fork);
    try session.recoverAssistantReports(&app, io, tmp.dir, &runner.store, fork);

    try std.testing.expectEqual(@as(usize, 2), app.entryCount());
    try std.testing.expectEqualStrings("fresh after clear", app.entryText(0));
    try std.testing.expectEqualStrings("fresh reply", app.entryText(1));
}
