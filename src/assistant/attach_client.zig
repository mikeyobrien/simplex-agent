const std = @import("std");
const app_mod = @import("../tui/app.zig");
const chat_mod = @import("../agent/chat.zig");
const control_socket_mod = @import("control_socket.zig");
const daemon_engine_mod = @import("daemon_engine.zig");
const daemon_hub_mod = @import("daemon_hub.zig");
const event_log_mod = @import("../journal/event_log.zig");
const provider_mod = @import("../providers/provider.zig");
const runner_mod = @import("runner.zig");
const store_mod = @import("store.zig");
const tool_card_mod = @import("../tui/tool_card.zig");
const turn_worker_mod = @import("../agent/turn_worker.zig");

const Allocator = std.mem.Allocator;
const App = app_mod.App;
const Io = std.Io;
const Subscription = control_socket_mod.Subscription;

pub const default_draft_debounce_ms: i64 = 25;
pub const default_spawn_wait_ms: i64 = 5_000;
pub const default_max_events_per_poll: usize = 32;
pub const default_max_poll_budget_ms: i64 = 8;
pub const default_reconnect_initial_backoff_ms: i64 = 50;
pub const default_reconnect_max_backoff_ms: i64 = 1_000;
pub const default_max_reconnect_attempts: u32 = 12;
pub const default_upgrade_reconnect_attempts: u32 = 30;
pub const default_reconnect_handshake_timeout_ms: i64 = 2_000;

pub const ConnectionState = enum {
    connected,
    reconnecting,
    disconnected,
};

pub const PollResult = struct {
    dirty: bool = false,
    disconnected: bool = false,
    work_updated: bool = false,
    has_more: bool = false,
    reconnected: bool = false,
    daemon_upgraded: bool = false,
};

const PendingSubmission = struct {
    submission_id: []u8,
    text: []u8,
    entry_index: ?usize = null,
    hub_entry_id: ?u64 = null,
    entry_seen: bool = false,
    acked: bool = false,

    fn deinit(self: PendingSubmission, allocator: Allocator) void {
        allocator.free(self.submission_id);
        allocator.free(self.text);
    }
};

pub const FailedSubmission = struct {
    text: []u8,
    reason: []u8,
    entry_index: ?usize = null,

    pub fn deinit(self: FailedSubmission, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.reason);
    }
};

pub const SpawnDaemonOptions = struct {
    executable: []const u8,
    assistant_dir_path: []const u8,
    environ_map: *const std.process.Environ.Map,
    max_workers: ?usize = null,
    model_arg: ?[]const u8 = null,
    effort_arg: ?[]const u8 = null,
    region_arg: ?[]const u8 = null,
    web: bool = false,
    web_bind: ?[]const u8 = null,
    web_port: ?u16 = null,
    web_tailscale_auth: bool = false,
    wait_timeout_ms: i64 = default_spawn_wait_ms,
};

pub const AttachClient = struct {
    allocator: Allocator,
    io: Io,
    socket_path: []u8,
    client_id: []u8,
    sub: Subscription,
    connected: bool = true,
    connection_state: ConnectionState = .connected,
    awaiting_reconnect_snapshot: bool = false,
    reconnect_attempts: u32 = 0,
    next_reconnect_at_ms: i64 = 0,
    reconnect_handshake_deadline_ms: i64 = 0,
    reconnect_initial_backoff_ms: i64 = default_reconnect_initial_backoff_ms,
    reconnect_max_backoff_ms: i64 = default_reconnect_max_backoff_ms,
    max_reconnect_attempts: u32 = default_max_reconnect_attempts,
    upgrade_reconnect_attempts: u32 = default_upgrade_reconnect_attempts,
    daemon_restarting: bool = false,
    reconnect_handshake_timeout_ms: i64 = default_reconnect_handshake_timeout_ms,
    max_events_per_poll: usize = default_max_events_per_poll,
    max_poll_budget_ms: i64 = default_max_poll_budget_ms,
    defer_observer_refresh: bool = false,
    daemon_pid: i64 = 0,
    daemon_epoch: u64 = 0,
    last_seq: u64 = 0,
    draft_rev: u64 = 0,
    deepen_origin_is_self: bool = false,
    draft_debounce_ms: i64 = default_draft_debounce_ms,
    last_synced_composer_rev: u64 = 0,
    draft_dirty: bool = false,
    draft_dirty_since_ms: i64 = 0,
    last_sent_text: std.ArrayList(u8) = .empty,
    last_sent_cursor: usize = 0,
    streaming_entry_index: ?usize = null,
    reasoning_entry_index: ?usize = null,
    streaming_buf: std.ArrayList(u8) = .empty,
    reasoning_buf: std.ArrayList(u8) = .empty,
    hub_entry_map: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    oldest_cursor: ?[]u8 = null,
    has_more_history: bool = false,
    loading_older_history: bool = false,
    next_submission_seq: u64 = 1,
    pending_submissions: std.ArrayList(PendingSubmission) = .empty,
    failed_submissions: std.ArrayList(FailedSubmission) = .empty,
    observer_store: ?*store_mod.Store = null,

    fn nowMs(self: *const AttachClient) i64 {
        return std.Io.Clock.awake.now(self.io).toMilliseconds();
    }

    pub fn connectAndApply(
        allocator: Allocator,
        io: Io,
        socket_path: []const u8,
        client_id_opt: ?[]const u8,
        app: *App,
        observer_store: ?*store_mod.Store,
    ) !AttachClient {
        const effective_id = if (client_id_opt) |cid|
            try allocator.dupe(u8, cid)
        else blk: {
            const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
            break :blk try std.fmt.allocPrint(allocator, "tui-{d}-{d}", .{ std.c.getpid(), now_ms });
        };
        errdefer allocator.free(effective_id);

        const sock_copy = try allocator.dupe(u8, socket_path);
        errdefer allocator.free(sock_copy);

        var sub = try Subscription.connect(allocator, io, socket_path, effective_id);
        errdefer sub.close();

        var self = AttachClient{
            .allocator = allocator,
            .io = io,
            .socket_path = sock_copy,
            .client_id = effective_id,
            .sub = sub,
            .observer_store = observer_store,
        };
        errdefer {
            self.last_sent_text.deinit(allocator);
            self.streaming_buf.deinit(allocator);
            self.reasoning_buf.deinit(allocator);
            self.hub_entry_map.deinit(allocator);
            if (self.oldest_cursor) |cur| allocator.free(cur);
            for (self.pending_submissions.items) |p| p.deinit(allocator);
            self.pending_submissions.deinit(allocator);
            for (self.failed_submissions.items) |f| f.deinit(allocator);
            self.failed_submissions.deinit(allocator);
        }

        const first_line = try self.sub.nextEvent(control_socket_mod.client_timeout_ms);
        defer allocator.free(first_line);
        _ = try self.applyEventLine(app, first_line);
        return self;
    }

    pub fn connectOrSpawnDaemon(
        allocator: Allocator,
        io: Io,
        socket_path: []const u8,
        client_id_opt: ?[]const u8,
        app: *App,
        observer_store: ?*store_mod.Store,
        spawn_opts: SpawnDaemonOptions,
    ) !AttachClient {
        if (connectAndApply(allocator, io, socket_path, client_id_opt, app, observer_store)) |client| {
            return client;
        } else |err| switch (err) {
            error.AssistantUnavailable => {},
            else => return err,
        }

        try spawnDetachedDaemon(allocator, io, spawn_opts);

        const deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + spawn_opts.wait_timeout_ms;
        while (true) {
            if (connectAndApply(allocator, io, socket_path, client_id_opt, app, observer_store)) |client| {
                return client;
            } else |err| switch (err) {
                error.AssistantUnavailable => {},
                else => return err,
            }
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline_ms) {
                return error.AssistantUnavailable;
            }
            io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
    }

    pub fn deinit(self: *AttachClient) void {
        self.sub.close();
        self.allocator.free(self.socket_path);
        self.allocator.free(self.client_id);
        self.last_sent_text.deinit(self.allocator);
        self.streaming_buf.deinit(self.allocator);
        self.reasoning_buf.deinit(self.allocator);
        self.hub_entry_map.deinit(self.allocator);
        if (self.oldest_cursor) |cur| self.allocator.free(cur);
        for (self.pending_submissions.items) |p| p.deinit(self.allocator);
        self.pending_submissions.deinit(self.allocator);
        for (self.failed_submissions.items) |f| f.deinit(self.allocator);
        self.failed_submissions.deinit(self.allocator);
    }

    pub fn wakeFd(self: *const AttachClient) ?std.posix.fd_t {
        if (self.connection_state == .disconnected) return null;
        return self.sub.socketFd();
    }

    pub fn wantsWrite(self: *const AttachClient) bool {
        if (self.connection_state == .disconnected) return false;
        return self.sub.hasPendingWrite();
    }

    pub fn hasBufferedEvents(self: *const AttachClient) bool {
        return self.sub.hasBufferedEvent();
    }

    pub fn isReconnecting(self: *const AttachClient) bool {
        return self.connection_state == .reconnecting;
    }

    pub fn pendingSubmissionCount(self: *const AttachClient) usize {
        return self.pending_submissions.items.len;
    }

    pub fn failedSubmissionCount(self: *const AttachClient) usize {
        return self.failed_submissions.items.len;
    }

    pub fn failedSubmissions(self: *const AttachClient) []const FailedSubmission {
        return self.failed_submissions.items;
    }

    pub fn hasMoreHistory(self: *const AttachClient) bool {
        return self.has_more_history;
    }

    pub fn oldestCursor(self: *const AttachClient) ?[]const u8 {
        return self.oldest_cursor;
    }

    pub fn isLoadingOlderHistory(self: *const AttachClient) bool {
        return self.loading_older_history;
    }

    pub fn requestOlderHistoryPage(self: *AttachClient, limit_opt: ?usize) !bool {
        if (self.connection_state != .connected or !self.has_more_history or self.loading_older_history) return false;
        const cursor = self.oldest_cursor orelse return false;
        const limit = limit_opt orelse daemon_hub_mod.default_snapshot_entries;

        self.sub.enqueueCommandNonBlocking(.{
            .op = "transcript_page",
            .before = cursor,
            .limit = limit,
        }, .ordered) catch return false;
        self.loading_older_history = true;
        self.sub.flushNonBlocking() catch {};
        return true;
    }

    pub fn loadOlderHistoryPage(self: *AttachClient, app: *App, limit_opt: ?usize) !bool {
        if (!self.has_more_history) return false;
        const cursor = self.oldest_cursor orelse return false;
        const limit = limit_opt orelse daemon_hub_mod.default_snapshot_entries;

        const resp_line = try control_socket_mod.sendRequest(self.allocator, self.io, self.socket_path, .{
            .op = "transcript_page",
            .before = cursor,
            .limit = limit,
        });
        defer self.allocator.free(resp_line);

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, resp_line, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        return self.applyTranscriptPage(app, parsed.value.object);
    }

    pub fn workActionBridge(self: *AttachClient) app_mod.WorkActionBridge {
        return .{
            .ctx = self,
            .answer = bridgeAnswer,
            .steer = bridgeSteer,
            .done = bridgeDone,
            .cancel = bridgeCancel,
            .control_wake = bridgeControlWake,
        };
    }

    pub fn noteLocalComposerChange(self: *AttachClient, app: *const App, now_ms: i64) void {
        if (self.connection_state == .disconnected or app.composer.paste_active) return;
        if (app.composer.revision == self.last_synced_composer_rev) return;
        self.last_synced_composer_rev = app.composer.revision;
        if (!self.draft_dirty) {
            self.draft_dirty = true;
            self.draft_dirty_since_ms = now_ms;
        }
    }

    pub fn nextDraftFlushTimeoutMs(self: *const AttachClient, now_ms: i64) ?i32 {
        if (self.connection_state != .connected or !self.draft_dirty) return null;
        const elapsed = now_ms - self.draft_dirty_since_ms;
        if (elapsed >= self.draft_debounce_ms) return 1;
        return @intCast(@max(@as(i64, 1), self.draft_debounce_ms - elapsed));
    }

    pub fn nextPollTimeoutMs(self: *const AttachClient, now_ms: i64) ?i32 {
        if (self.connection_state == .disconnected) return null;
        if (self.sub.hasBufferedEvent()) return 0;
        if (self.connection_state == .reconnecting) {
            if (self.sub.socketFd() == null) {
                const remaining = self.next_reconnect_at_ms - now_ms;
                return @intCast(@max(@as(i64, 1), @min(remaining, 1_000)));
            }
            const remaining = self.reconnect_handshake_deadline_ms - now_ms;
            return @intCast(@max(@as(i64, 1), @min(remaining, 100)));
        }
        return self.nextDraftFlushTimeoutMs(now_ms);
    }

    pub fn flushDraftIfDue(self: *AttachClient, app: *const App, now_ms: i64) !void {
        if (self.connection_state != .connected or !self.draft_dirty) return;
        if (now_ms - self.draft_dirty_since_ms < self.draft_debounce_ms) return;
        try self.flushDraftNow(app);
    }

    pub fn flushDraftNow(self: *AttachClient, app: *const App) !void {
        if (self.connection_state != .connected) return;
        self.draft_dirty = false;
        self.last_synced_composer_rev = app.composer.revision;

        const text = app.composer.text();
        const cursor = app.composer.cursor;
        if (text.len > daemon_hub_mod.max_draft_bytes or std.mem.indexOfScalar(u8, text, 0) != null) {
            return;
        }
        if (cursor == self.last_sent_cursor and std.mem.eql(u8, text, self.last_sent_text.items)) {
            return;
        }

        self.sub.enqueueCommandNonBlocking(.{
            .op = "draft_update",
            .text = text,
            .cursor = cursor,
            .client_id = self.client_id,
        }, .draft_update) catch |err| switch (err) {
            error.RequestTooLarge => return,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.draft_dirty = true;
                self.beginReconnect(null, self.nowMs());
                return;
            },
        };

        self.last_sent_text.clearRetainingCapacity();
        try self.last_sent_text.appendSlice(self.allocator, text);
        self.last_sent_cursor = cursor;
    }

    pub fn sendSubmit(self: *AttachClient, app: *App, text: []const u8) !void {
        return self.sendSubmitInternal(app, text, true);
    }

    fn sendSubmitInternal(self: *AttachClient, app: *App, text: []const u8, clear_composer: bool) !void {
        try control_socket_mod.validateSubmitText(text);
        if (self.connection_state == .disconnected) return error.AssistantUnavailable;

        const submission_id = try std.fmt.allocPrint(self.allocator, "{s}-sub-{d}", .{
            self.client_id,
            self.next_submission_seq,
        });
        errdefer self.allocator.free(submission_id);

        const encoded = try encodeSubmitFrame(self.allocator, text, self.client_id, submission_id);
        var encoded_owned = true;
        errdefer if (encoded_owned) self.allocator.free(encoded);

        if (encoded.len > control_socket_mod.max_request_bytes) {
            return error.SubmitTooLong;
        }

        const text_copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(text_copy);

        try self.pending_submissions.ensureUnusedCapacity(self.allocator, 1);

        self.next_submission_seq += 1;
        if (clear_composer) {
            app.clearPending();
            self.last_synced_composer_rev = app.composer.revision;
            self.draft_dirty = false;
            self.last_sent_text.clearRetainingCapacity();
            self.last_sent_cursor = 0;
        }

        const entry_idx = try app.appendPendingUserEntry(text);
        self.pending_submissions.appendAssumeCapacity(.{
            .submission_id = submission_id,
            .text = text_copy,
            .entry_index = entry_idx,
        });

        if (self.connection_state == .connected) {
            encoded_owned = false;
            self.sub.enqueueEncodedLineNonBlocking(encoded, .ordered) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    self.beginReconnect(app, self.nowMs());
                    if (self.connection_state == .disconnected) {
                        return error.AssistantUnavailable;
                    }
                    return;
                },
            };
        } else {
            self.allocator.free(encoded);
            encoded_owned = false;
        }
    }

    pub fn reconnectNow(self: *AttachClient, app: *App) !void {
        if (self.connection_state == .connected) return;
        const now_ms = self.nowMs();
        self.sub.close();
        self.connected = false;
        self.awaiting_reconnect_snapshot = false;

        const new_sub = Subscription.connectNonBlocking(
            self.allocator,
            self.io,
            self.socket_path,
            self.client_id,
        ) catch {
            if (self.max_reconnect_attempts > 0) {
                self.connection_state = .reconnecting;
                self.reconnect_attempts = 0;
                self.next_reconnect_at_ms = now_ms + self.reconnect_initial_backoff_ms;
                _ = app.setDisconnected(false);
                _ = app.setReconnecting(true);
                return;
            }
            self.connection_state = .disconnected;
            _ = app.setReconnecting(false);
            _ = app.setDisconnected(true);
            return error.AssistantUnavailable;
        };

        self.sub = new_sub;
        self.connection_state = .reconnecting;
        self.reconnect_attempts = 0;
        self.awaiting_reconnect_snapshot = true;
        self.reconnect_handshake_deadline_ms = now_ms + self.reconnect_handshake_timeout_ms;
        _ = app.setDisconnected(false);
        _ = app.setReconnecting(true);
    }

    pub fn retryFailedSubmission(self: *AttachClient, app: *App, failed_idx: usize) !void {
        if (failed_idx >= self.failed_submissions.items.len) return;
        if (self.connection_state == .disconnected) {
            try self.reconnectNow(app);
        }
        const failed = self.failed_submissions.orderedRemove(failed_idx);
        defer failed.deinit(self.allocator);
        if (failed.entry_index) |entry_idx| {
            self.removeLocalEntry(app, entry_idx);
        }
        const failed_before = self.failed_submissions.items.len;
        self.sendSubmitInternal(app, failed.text, false) catch |err| {
            if (self.failed_submissions.items.len == failed_before) {
                self.retainFailedSubmission(app, null, failed.text, failed.reason) catch {};
            }
            return err;
        };
    }

    pub fn retryFailedSubmissions(self: *AttachClient, app: *App) !usize {
        if (self.failed_submissions.items.len == 0) return 0;
        if (self.connection_state == .disconnected) {
            try self.reconnectNow(app);
        }
        var retried: usize = 0;
        const count = self.failed_submissions.items.len;
        while (retried < count and self.failed_submissions.items.len > 0) : (retried += 1) {
            try self.retryFailedSubmission(app, 0);
        }
        return retried;
    }

    pub fn loadFailedIntoComposer(self: *AttachClient, app: *App, failed_idx: usize) !bool {
        if (failed_idx >= self.failed_submissions.items.len) return false;
        if (!app.composer.isEmpty()) return false;
        const failed = self.failed_submissions.orderedRemove(failed_idx);
        defer failed.deinit(self.allocator);
        if (failed.entry_index) |entry_idx| {
            self.removeLocalEntry(app, entry_idx);
        }
        app.setComposerDraftAndCursor(failed.text, failed.text.len);
        self.last_synced_composer_rev = app.composer.revision;
        self.draft_dirty = self.connection_state == .connected;
        if (self.draft_dirty) {
            self.draft_dirty_since_ms = self.nowMs();
        }
        return true;
    }

    fn encodeSubmitFrame(
        allocator: Allocator,
        text: []const u8,
        client_id: []const u8,
        submission_id: []const u8,
    ) Allocator.Error![]u8 {
        return @import("../stdio_rpc.zig").encodeJsonLine(allocator, .{
            .op = "submit",
            .text = text,
            .client_id = client_id,
            .submission_id = submission_id,
        });
    }

    pub fn isLocalDeepenOrigin(self: *const AttachClient) bool {
        return self.deepen_origin_is_self;
    }

    pub fn sendCancelTurn(self: *AttachClient) !void {
        if (self.connection_state != .connected) return;
        self.sub.enqueueCommandNonBlocking(.{
            .op = "cancel_turn",
            .client_id = self.client_id,
        }, .ordered) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => self.beginReconnect(null, self.nowMs()),
        };
    }

    pub fn sendDeepenStart(self: *AttachClient, app: *App, draft: []const u8) !void {
        if (self.connection_state != .connected) return error.AssistantUnavailable;
        if (draft.len > daemon_hub_mod.max_draft_bytes) return error.DraftTooLong;
        if (!std.mem.eql(u8, app.composer.text(), draft)) {
            app.setComposerDraftAndCursor(draft, draft.len);
        }
        self.last_synced_composer_rev = app.composer.revision;
        self.draft_dirty = false;
        self.last_sent_text.clearRetainingCapacity();
        try self.last_sent_text.appendSlice(self.allocator, app.composer.text());
        self.last_sent_cursor = app.composer.cursor;

        self.sub.enqueueCommandNonBlocking(.{
            .op = "deepen_start",
            .text = draft,
            .base_rev = self.draft_rev,
            .client_id = self.client_id,
        }, .ordered) catch |err| switch (err) {
            error.RequestTooLarge => return error.DraftTooLong,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.beginReconnect(app, self.nowMs());
                return err;
            },
        };
        self.deepen_origin_is_self = true;
        app.beginDeepen(std.Io.Clock.awake.now(self.io).toMilliseconds());
    }

    pub fn sendDeepenCancel(self: *AttachClient) !void {
        if (self.connection_state != .connected) return;
        self.sub.enqueueCommandNonBlocking(.{
            .op = "deepen_cancel",
            .client_id = self.client_id,
        }, .ordered) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => self.beginReconnect(null, self.nowMs()),
        };
    }

    pub fn sendDeepenUndo(self: *AttachClient) !void {
        if (self.connection_state != .connected) return;
        self.sub.enqueueCommandNonBlocking(.{
            .op = "deepen_undo",
            .base_rev = self.draft_rev,
            .client_id = self.client_id,
        }, .ordered) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => self.beginReconnect(null, self.nowMs()),
        };
    }

    pub fn sendShutdown(self: *AttachClient) !void {
        const resp = try control_socket_mod.sendRequest(self.allocator, self.io, self.socket_path, .{
            .op = "shutdown",
        });
        self.allocator.free(resp);
    }

    fn beginReconnect(self: *AttachClient, app_opt: ?*App, now_ms: i64) void {
        self.sub.close();
        self.connected = false;
        self.awaiting_reconnect_snapshot = false;

        if (self.max_reconnect_attempts == 0) {
            self.daemon_restarting = false;
            self.connection_state = .disconnected;
            if (app_opt) |app| {
                _ = app.setReconnecting(false);
                _ = app.setDisconnected(true);
                self.recoverPendingOnPermanentDisconnect(app);
            }
            return;
        }

        if (self.connection_state != .reconnecting) {
            self.connection_state = .reconnecting;
            self.reconnect_attempts = 0;
            self.next_reconnect_at_ms = now_ms + self.reconnect_initial_backoff_ms;
            if (app_opt) |app| {
                if (app.composer.text().len > 0) {
                    self.draft_dirty = true;
                    self.draft_dirty_since_ms = now_ms;
                }
                _ = app.setDisconnected(false);
                _ = app.setReconnecting(true);
            }
            return;
        }

        const effective_max_attempts: u32 = if (self.daemon_restarting)
            @max(self.max_reconnect_attempts, self.upgrade_reconnect_attempts)
        else
            self.max_reconnect_attempts;

        self.reconnect_attempts += 1;
        if (self.reconnect_attempts >= effective_max_attempts) {
            self.daemon_restarting = false;
            self.connection_state = .disconnected;
            if (app_opt) |app| {
                _ = app.setReconnecting(false);
                _ = app.setDisconnected(true);
                self.recoverPendingOnPermanentDisconnect(app);
            }
            return;
        }

        const shift: u6 = @intCast(@min(self.reconnect_attempts - 1, 10));
        const scaled = self.reconnect_initial_backoff_ms << shift;
        const backoff = @min(self.reconnect_max_backoff_ms, scaled);
        self.next_reconnect_at_ms = now_ms + backoff;
    }

    fn retainFailedSubmission(
        self: *AttachClient,
        app: *App,
        existing_entry_idx: ?usize,
        text: []const u8,
        reason: []const u8,
    ) Allocator.Error!void {
        const text_copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(text_copy);
        const reason_copy = try self.allocator.dupe(u8, reason);
        errdefer self.allocator.free(reason_copy);
        try self.failed_submissions.ensureUnusedCapacity(self.allocator, 1);

        const final_idx: usize = if (existing_entry_idx) |idx| blk: {
            if (idx < app.entries.items.len) {
                try app.markEntryFailed(idx, reason);
                break :blk idx;
            }
            break :blk try app.appendFailedUserEntry(text, reason);
        } else try app.appendFailedUserEntry(text, reason);

        self.failed_submissions.appendAssumeCapacity(.{
            .text = text_copy,
            .reason = reason_copy,
            .entry_index = final_idx,
        });
    }

    fn recoverPendingOnPermanentDisconnect(self: *AttachClient, app: *App) void {
        const disconnect_reason = "Assistant daemon disconnected.";
        while (self.pending_submissions.items.len > 0) {
            const pending = self.pending_submissions.orderedRemove(0);
            defer pending.deinit(self.allocator);
            self.retainFailedSubmission(app, pending.entry_index, pending.text, disconnect_reason) catch {
                if (pending.entry_index) |idx| {
                    app.setEntryQueued(idx, false);
                }
            };
        }
    }

    fn stepReconnect(self: *AttachClient, app: *App, now_ms: i64) void {
        if (self.connection_state != .reconnecting) return;
        _ = app.setReconnecting(true);

        if (self.sub.socketFd() != null) {
            if (self.sub.isConnecting()) {
                const ready = self.sub.checkConnectNonBlocking() catch {
                    self.beginReconnect(app, now_ms);
                    return;
                };
                if (!ready) {
                    if (now_ms >= self.reconnect_handshake_deadline_ms) {
                        self.beginReconnect(app, now_ms);
                    }
                    return;
                }
            }
            if (now_ms >= self.reconnect_handshake_deadline_ms) {
                self.beginReconnect(app, now_ms);
            }
            return;
        }

        if (now_ms < self.next_reconnect_at_ms) return;

        const new_sub = Subscription.connectNonBlocking(
            self.allocator,
            self.io,
            self.socket_path,
            self.client_id,
        ) catch {
            self.beginReconnect(app, now_ms);
            return;
        };
        self.sub = new_sub;
        self.awaiting_reconnect_snapshot = true;
        self.reconnect_handshake_deadline_ms = now_ms + self.reconnect_handshake_timeout_ms;
    }

    pub fn pollEvents(self: *AttachClient, app: *App) !PollResult {
        var result = PollResult{};
        if (self.connection_state == .disconnected) {
            _ = app.setReconnecting(false);
            if (app.setDisconnected(true)) result.dirty = true;
            if (self.pending_submissions.items.len > 0) {
                self.recoverPendingOnPermanentDisconnect(app);
                result.dirty = true;
            }
            result.disconnected = true;
            return result;
        }

        const start_ms = self.nowMs();
        if (self.connection_state == .reconnecting) {
            const was_reconnecting_ui = app.isReconnecting();
            self.stepReconnect(app, start_ms);
            if (app.isReconnecting() != was_reconnecting_ui) result.dirty = true;
            if (self.connection_state == .disconnected) {
                result.dirty = true;
                result.disconnected = true;
                return result;
            }
            if (self.sub.socketFd() == null) {
                return result;
            }
        }

        if (self.sub.hasPendingWrite()) {
            self.sub.flushNonBlocking() catch {
                self.beginReconnect(app, self.nowMs());
                result.dirty = true;
                result.disconnected = (self.connection_state == .disconnected);
                return result;
            };
        }

        var processed: usize = 0;
        const limit = @max(self.max_events_per_poll, 1);
        while (processed < limit) {
            if (processed > 0 and self.max_poll_budget_ms > 0 and (self.nowMs() - start_ms) >= self.max_poll_budget_ms) {
                break;
            }
            const line_opt = self.sub.tryReadEvent() catch {
                self.beginReconnect(app, self.nowMs());
                result.dirty = true;
                result.disconnected = (self.connection_state == .disconnected);
                return result;
            };
            const line = line_opt orelse break;
            defer self.allocator.free(line);
            if (line.len == 0) continue;
            processed += 1;
            const step = try self.applyEventLine(app, line);
            result.dirty = result.dirty or step.dirty;
            result.work_updated = result.work_updated or step.work_updated;
            result.reconnected = result.reconnected or step.reconnected;
            result.daemon_upgraded = result.daemon_upgraded or step.daemon_upgraded;
            if (self.connection_state != .connected and !self.awaiting_reconnect_snapshot) break;
        }

        if (self.connection_state == .connected and
            self.has_more_history and
            !self.loading_older_history and
            self.oldest_cursor != null and
            app.entries.items.len > 0)
        {
            const near_top = switch (app.scroll) {
                .manual => |m| m.top <= 3,
                .auto, .follow_bottom => false,
            };
            if (near_top) {
                _ = self.requestOlderHistoryPage(null) catch {};
            }
        }

        if (self.connection_state == .connected and self.sub.hasPendingWrite()) {
            self.sub.flushNonBlocking() catch {
                self.beginReconnect(app, self.nowMs());
                result.dirty = true;
                result.disconnected = (self.connection_state == .disconnected);
                return result;
            };
        }

        result.has_more = self.sub.hasBufferedEvent() or processed >= limit;
        result.disconnected = (self.connection_state == .disconnected);
        return result;
    }

    fn applyEventLine(self: *AttachClient, app: *App, line: []const u8) !PollResult {
        var result = PollResult{};
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return result;
        defer parsed.deinit();
        if (parsed.value != .object) return result;
        const obj = parsed.value.object;
        const event_type = getStr(obj, "type") orelse {
            if (getBool(obj, "ok")) |ok| {
                if (!ok) self.loading_older_history = false;
            }
            return result;
        };
        if (getInt(obj, "seq")) |seq_i| {
            if (seq_i >= 0) self.last_seq = @intCast(seq_i);
        }

        if (std.mem.eql(u8, event_type, "snapshot")) {
            const was_reconnect = self.awaiting_reconnect_snapshot;
            const prev_epoch = self.daemon_epoch;
            const prev_pid = self.daemon_pid;
            self.awaiting_reconnect_snapshot = false;
            self.daemon_restarting = false;
            self.connection_state = .connected;
            self.connected = true;
            self.reconnect_attempts = 0;
            _ = app.setReconnecting(false);
            _ = app.setDisconnected(false);
            try self.applySnapshot(app, obj, was_reconnect);
            const upgraded = was_reconnect and
                ((prev_epoch != 0 and self.daemon_epoch != prev_epoch) or
                    (prev_pid != 0 and self.daemon_pid != prev_pid));
            if (was_reconnect) {
                try self.resendUnconfirmedSubmissions(app);
                if (self.draft_dirty) {
                    try self.flushDraftNow(app);
                }
            }
            result.dirty = true;
            result.work_updated = true;
            result.reconnected = was_reconnect;
            result.daemon_upgraded = upgraded;
        } else if (std.mem.eql(u8, event_type, "daemon_restarting")) {
            self.daemon_restarting = true;
            if (app.composer.text().len > 0) {
                self.draft_dirty = true;
                self.draft_dirty_since_ms = self.nowMs();
            }
            _ = app.setReconnecting(true);
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "entry_append")) {
            if (obj.get("entry")) |ev| {
                if (ev == .object) {
                    try self.applyEntryAppend(app, ev.object);
                    result.dirty = true;
                }
            }
        } else if (std.mem.eql(u8, event_type, "entry_update")) {
            if (obj.get("entry")) |ev| {
                if (ev == .object) {
                    try self.applyEntryUpdate(app, ev.object);
                    result.dirty = true;
                }
            }
        } else if (std.mem.eql(u8, event_type, "transcript_page")) {
            if (try self.applyTranscriptPage(app, obj)) {
                result.dirty = true;
            }
        } else if (std.mem.eql(u8, event_type, "entries_clear")) {
            self.resetStreamingState();
            self.hub_entry_map.clearRetainingCapacity();
            self.clearHistoryCursor();
            for (self.pending_submissions.items) |*p| p.entry_index = null;
            for (self.failed_submissions.items) |*f| f.entry_index = null;
            app.clearTranscript();
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "stream_delta")) {
            try self.applyStreamDelta(app, obj);
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "turn_state")) {
            try self.applyTurnState(app, obj);
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "work_update")) {
            if (!self.defer_observer_refresh) {
                self.refreshObserverStore(app);
            }
            result.dirty = true;
            result.work_updated = true;
        } else if (std.mem.eql(u8, event_type, "draft_update")) {
            if (try self.applyDraftUpdate(app, obj, false, false)) {
                result.dirty = true;
            }
        } else if (std.mem.eql(u8, event_type, "deepen_state")) {
            try self.applyDeepenState(app, obj);
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "submit_ack")) {
            try self.applySubmitAck(app, obj);
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "submit_nack")) {
            try self.applySubmitNack(app, obj);
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "metadata_update")) {
            if (getStr(obj, "model")) |model| {
                try app.setModelLabel(model);
                result.dirty = true;
            }
            if (getStr(obj, "effort")) |effort| {
                app.setEffortLabel(effort);
                result.dirty = true;
            }
        } else if (std.mem.eql(u8, event_type, "notice")) {
            if (getStr(obj, "text")) |text| {
                try app.appendNotice(text);
                result.dirty = true;
            }
        }
        return result;
    }

    fn resendUnconfirmedSubmissions(self: *AttachClient, app: *App) !void {
        if (self.connection_state != .connected) return;
        for (self.pending_submissions.items) |pending| {
            const encoded = try encodeSubmitFrame(self.allocator, pending.text, self.client_id, pending.submission_id);
            self.sub.enqueueEncodedLineNonBlocking(encoded, .ordered) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    self.beginReconnect(app, self.nowMs());
                    return;
                },
            };
        }
    }

    fn applySubmitAck(self: *AttachClient, app: *App, obj: std.json.ObjectMap) !void {
        if (getInt(obj, "draft_rev")) |r| {
            if (r >= 0) {
                const rev: u64 = @intCast(r);
                if (rev > self.draft_rev) self.draft_rev = rev;
            }
        }
        const sid = getStr(obj, "submission_id");
        const entry_id: ?u64 = if (getInt(obj, "entry_id")) |id_i| (if (id_i >= 0) @intCast(id_i) else null) else null;

        const match_idx = self.findPendingSubmissionIndex(sid, entry_id) orelse return;
        const pending = self.pending_submissions.items[match_idx];
        if (pending.entry_index) |idx| {
            if (idx < app.entries.items.len) {
                app.setEntryQueued(idx, false);
                if (entry_id) |eid| {
                    if (!self.hub_entry_map.contains(eid)) {
                        try self.hub_entry_map.put(self.allocator, eid, idx);
                    }
                }
            }
        }
        const removed = self.pending_submissions.orderedRemove(match_idx);
        removed.deinit(self.allocator);
    }

    fn applySubmitNack(self: *AttachClient, app: *App, obj: std.json.ObjectMap) !void {
        const sid = getStr(obj, "submission_id");
        const reason = getStr(obj, "message") orelse "Message rejected by daemon.";

        const match_idx = self.findPendingSubmissionIndex(sid, null) orelse
            (if (sid == null and self.pending_submissions.items.len > 0) @as(?usize, 0) else null);

        var restored = false;
        var kept_failed_row = false;
        if (match_idx) |idx| {
            const pending = self.pending_submissions.orderedRemove(idx);
            defer pending.deinit(self.allocator);

            if (app.composer.isEmpty()) {
                if (pending.entry_index) |entry_idx| {
                    self.removeLocalEntry(app, entry_idx);
                }
                app.setComposerDraftAndCursor(pending.text, pending.text.len);
                self.last_synced_composer_rev = app.composer.revision;
                self.draft_dirty = false;
                restored = true;
            } else {
                try self.retainFailedSubmission(app, pending.entry_index, pending.text, reason);
                kept_failed_row = true;
            }
        }

        const notice = if (restored)
            try std.fmt.allocPrint(self.allocator, "Message not sent: {s} Restored to composer.", .{reason})
        else if (kept_failed_row)
            try std.fmt.allocPrint(self.allocator, "Message not sent: {s} Kept in transcript (/retry to resend, /retry edit to edit).", .{reason})
        else
            try std.fmt.allocPrint(self.allocator, "Message not sent: {s}", .{reason});
        defer self.allocator.free(notice);
        try app.appendNotice(notice);
    }

    fn findPendingSubmissionIndex(self: *const AttachClient, submission_id: ?[]const u8, hub_entry_id: ?u64) ?usize {
        if (submission_id) |sid| {
            if (sid.len > 0) {
                for (self.pending_submissions.items, 0..) |pending, idx| {
                    if (std.mem.eql(u8, pending.submission_id, sid)) return idx;
                }
            }
        }
        if (hub_entry_id) |eid| {
            for (self.pending_submissions.items, 0..) |pending, idx| {
                if (pending.hub_entry_id) |peid| {
                    if (peid == eid) return idx;
                }
            }
        }
        return null;
    }

    fn removeLocalEntry(self: *AttachClient, app: *App, idx: usize) void {
        if (idx >= app.entries.items.len) return;
        app.removeEntry(idx);

        if (self.streaming_entry_index) |sidx| {
            if (sidx == idx) {
                self.streaming_entry_index = null;
                self.streaming_buf.clearRetainingCapacity();
            } else if (sidx > idx) {
                self.streaming_entry_index = sidx - 1;
            }
        }
        if (self.reasoning_entry_index) |ridx| {
            if (ridx == idx) {
                self.reasoning_entry_index = null;
                self.reasoning_buf.clearRetainingCapacity();
            } else if (ridx > idx) {
                self.reasoning_entry_index = ridx - 1;
            }
        }
        for (self.pending_submissions.items) |*p| {
            if (p.entry_index) |pidx| {
                if (pidx == idx) {
                    p.entry_index = null;
                } else if (pidx > idx) {
                    p.entry_index = pidx - 1;
                }
            }
        }
        for (self.failed_submissions.items) |*f| {
            if (f.entry_index) |fidx| {
                if (fidx == idx) {
                    f.entry_index = null;
                } else if (fidx > idx) {
                    f.entry_index = fidx - 1;
                }
            }
        }
        var stale_hub_id: ?u64 = null;
        var it = self.hub_entry_map.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* == idx) {
                stale_hub_id = kv.key_ptr.*;
            } else if (kv.value_ptr.* > idx) {
                kv.value_ptr.* -= 1;
            }
        }
        if (stale_hub_id) |hid| _ = self.hub_entry_map.remove(hid);
    }

    fn applySnapshot(self: *AttachClient, app: *App, obj: std.json.ObjectMap, is_reconnect: bool) !void {
        const prev_epoch = self.daemon_epoch;
        const prev_pid = self.daemon_pid;
        if (obj.get("daemon")) |dv| {
            if (dv == .object) {
                if (getInt(dv.object, "pid")) |pid| self.daemon_pid = pid;
                if (getInt(dv.object, "epoch")) |ep| {
                    if (ep >= 0) self.daemon_epoch = @intCast(ep);
                }
            }
        }

        const daemon_changed = is_reconnect and
            ((prev_epoch != 0 and self.daemon_epoch != prev_epoch) or
                (prev_pid != 0 and self.daemon_pid != prev_pid));
        if (daemon_changed) {
            self.draft_rev = 0;
        }

        const snap_entries: []const std.json.Value = if (obj.get("entries")) |ev|
            (if (ev == .array) ev.array.items else &.{})
        else
            &.{};

        var can_merge = is_reconnect and !daemon_changed and prev_epoch != 0 and self.daemon_epoch == prev_epoch;
        if (can_merge and snap_entries.len == 0 and self.hub_entry_map.count() > 0) {
            can_merge = false;
        }
        if (can_merge) {
            var it = self.hub_entry_map.valueIterator();
            while (it.next()) |entry_idx| {
                if (entry_idx.* >= app.entries.items.len) {
                    can_merge = false;
                    break;
                }
            }
        }

        if (!can_merge) {
            self.resetStreamingState();
            self.hub_entry_map.clearRetainingCapacity();
            self.clearHistoryCursor();
            for (self.pending_submissions.items) |*p| p.entry_index = null;
            for (self.failed_submissions.items) |*f| f.entry_index = null;
            app.clearTranscript();
        }

        if (getStr(obj, "model")) |model| try app.setModelLabel(model);
        if (getStr(obj, "effort")) |effort| app.setEffortLabel(effort);

        for (snap_entries) |item| {
            if (item == .object) {
                const entry_obj = item.object;
                const hub_id: ?u64 = if (getInt(entry_obj, "id")) |id_i| (if (id_i >= 0) @intCast(id_i) else null) else null;
                if (can_merge and hub_id != null and self.hub_entry_map.contains(hub_id.?)) {
                    try self.applyEntryUpdate(app, entry_obj);
                    if (getStr(entry_obj, "submission_id")) |sid| {
                        if (self.findPendingSubmissionIndex(sid, hub_id)) |pidx| {
                            const removed = self.pending_submissions.orderedRemove(pidx);
                            removed.deinit(self.allocator);
                        }
                    }
                    continue;
                }
                try self.applyEntryAppend(app, entry_obj);
                if (getStr(entry_obj, "submission_id")) |sid| {
                    if (self.findPendingSubmissionIndex(sid, hub_id)) |pidx| {
                        const removed = self.pending_submissions.orderedRemove(pidx);
                        removed.deinit(self.allocator);
                    }
                }
            }
        }

        const snap_has_more = getBool(obj, "has_more") orelse getBool(obj, "has_earlier") orelse false;
        const snap_oldest_cursor = getStr(obj, "oldest_cursor");
        var keep_existing_cursor = false;
        if (can_merge and self.oldest_cursor != null and snap_entries.len > 0) {
            if (snap_entries[0] == .object) {
                if (getInt(snap_entries[0].object, "id")) |id_i| {
                    if (id_i >= 0) {
                        if (self.hub_entry_map.get(@intCast(id_i))) |mapped_idx| {
                            if (mapped_idx > 0) keep_existing_cursor = true;
                        }
                    }
                }
            }
        }
        if (!keep_existing_cursor) {
            try self.setHistoryCursor(snap_oldest_cursor, snap_has_more);
        }

        if (!can_merge) {
            for (self.failed_submissions.items) |*failed| {
                if (failed.entry_index == null) {
                    failed.entry_index = try app.appendFailedUserEntry(failed.text, failed.reason);
                }
            }
            for (self.pending_submissions.items) |*pending| {
                if (pending.entry_index == null) {
                    pending.entry_index = try app.appendPendingUserEntry(pending.text);
                }
            }
        }

        if (obj.get("turn")) |tv| {
            if (tv == .object) {
                const turn_obj = tv.object;
                const busy = getBool(turn_obj, "busy") orelse false;
                const phase = getStr(turn_obj, "phase") orelse "idle";

                const sr = getStr(turn_obj, "streaming_reasoning") orelse "";
                if (sr.len > 0) {
                    self.reasoning_buf.clearRetainingCapacity();
                    try self.reasoning_buf.appendSlice(self.allocator, sr);
                    self.reasoning_entry_index = try app.upsertStreamingReasoning(self.reasoning_entry_index, self.reasoning_buf.items);
                } else if (self.reasoning_entry_index) |ridx| {
                    self.removeLocalEntry(app, ridx);
                }

                const st = getStr(turn_obj, "streaming_text") orelse "";
                if (st.len > 0) {
                    self.streaming_buf.clearRetainingCapacity();
                    try self.streaming_buf.appendSlice(self.allocator, st);
                    self.streaming_entry_index = try app.upsertStreamingAssistant(self.streaming_entry_index, self.streaming_buf.items);
                } else if (self.streaming_entry_index) |sidx| {
                    self.removeLocalEntry(app, sidx);
                }

                app.setBusy(busy);
                if (busy) {
                    app.setBusyPhase(if (std.mem.eql(u8, phase, "thinking")) .thinking else .working);
                }
            }
        }

        if (obj.get("draft")) |dv| {
            if (dv == .object) {
                _ = try self.applyDraftUpdate(app, dv.object, true, is_reconnect);
            }
        }

        if (obj.get("deepen")) |dv| {
            if (dv == .object) {
                try self.applyDeepenState(app, dv.object);
            } else {
                self.deepen_origin_is_self = false;
                app.setDeepenAvailable(false);
            }
        } else {
            self.deepen_origin_is_self = false;
            app.setDeepenAvailable(false);
        }

        if (!self.defer_observer_refresh) {
            self.refreshObserverStore(app);
        }
    }

    fn clearHistoryCursor(self: *AttachClient) void {
        if (self.oldest_cursor) |cur| {
            self.allocator.free(cur);
            self.oldest_cursor = null;
        }
        self.has_more_history = false;
        self.loading_older_history = false;
    }

    fn setHistoryCursor(self: *AttachClient, cursor_opt: ?[]const u8, has_more: bool) Allocator.Error!void {
        const next_cursor: ?[]u8 = if (cursor_opt) |cur|
            if (cur.len > 0) try self.allocator.dupe(u8, cur) else null
        else
            null;
        if (self.oldest_cursor) |old| self.allocator.free(old);
        self.oldest_cursor = next_cursor;
        self.has_more_history = has_more;
    }

    fn freeDetachedEntry(allocator: Allocator, entry: *const app_mod.Entry) void {
        allocator.free(entry.text);
        if (entry.failed_reason) |reason| allocator.free(reason);
        if (entry.tool_card) |*card| card.deinit(allocator);
        if (entry.delegation_id) |id| allocator.free(id);
    }

    fn buildAppEntryFromJson(app: *App, entry_obj: std.json.ObjectMap) Allocator.Error!?app_mod.Entry {
        const role = getStr(entry_obj, "role") orelse return null;
        const text = getStr(entry_obj, "text") orelse "";

        if (std.mem.eql(u8, role, "user")) {
            return .{ .kind = .user_prose, .text = try app.allocator.dupe(u8, text) };
        }
        if (std.mem.eql(u8, role, "assistant")) {
            return .{ .kind = .assistant_prose, .text = try app.allocator.dupe(u8, text) };
        }
        if (std.mem.eql(u8, role, "reasoning")) {
            return .{ .kind = .assistant_reasoning, .text = try app.allocator.dupe(u8, text) };
        }
        if (std.mem.eql(u8, role, "tool")) {
            if (entry_obj.get("tool_card")) |cv| {
                if (cv == .object) {
                    const card = try parseToolCard(app.allocator, cv.object);
                    errdefer card.deinit(app.allocator);
                    return .{
                        .kind = .tool_card,
                        .text = try app.allocator.dupe(u8, ""),
                        .tool_card = card,
                    };
                }
            }
            return .{ .kind = .literal, .text = try app.allocator.dupe(u8, text) };
        }
        if (std.mem.eql(u8, role, "turn_summary")) {
            return .{ .kind = .turn_summary, .text = try app.allocator.dupe(u8, text) };
        }
        if (std.mem.eql(u8, role, "handoff_sent")) {
            return .{ .kind = .handoff_sent, .text = try app.allocator.dupe(u8, text) };
        }
        if (std.mem.eql(u8, role, "delegation_queued")) {
            const text_copy = try app.allocator.dupe(u8, text);
            errdefer app.allocator.free(text_copy);
            const did_copy: ?[]u8 = if (getStr(entry_obj, "delegation_id")) |did|
                try app.allocator.dupe(u8, did)
            else
                null;
            return .{ .kind = .delegation_queued, .text = text_copy, .delegation_id = did_copy };
        }
        return .{ .kind = .literal, .text = try app.allocator.dupe(u8, text) };
    }

    fn applyTranscriptPage(self: *AttachClient, app: *App, obj: std.json.ObjectMap) !bool {
        self.loading_older_history = false;
        if (getBool(obj, "ok")) |ok| {
            if (!ok) return false;
        }

        const page_entries: []const std.json.Value = if (obj.get("entries")) |ev|
            (if (ev == .array) ev.array.items else &.{})
        else
            &.{};
        const has_more = getBool(obj, "has_more") orelse getBool(obj, "has_earlier") orelse false;
        const next_cursor = getStr(obj, "oldest_cursor");

        var new_entries: std.ArrayList(app_mod.Entry) = .empty;
        var ownership_transferred = false;
        defer {
            if (!ownership_transferred) {
                for (new_entries.items) |*e| freeDetachedEntry(app.allocator, e);
            }
            new_entries.deinit(self.allocator);
        }

        var new_ids: std.ArrayList(?u64) = .empty;
        defer new_ids.deinit(self.allocator);

        var batch_seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer batch_seen.deinit(self.allocator);

        for (page_entries) |item| {
            if (item != .object) continue;
            const entry_obj = item.object;
            const hub_id: ?u64 = if (getInt(entry_obj, "id")) |id_i| (if (id_i >= 0) @intCast(id_i) else null) else null;
            if (hub_id) |id| {
                if (self.hub_entry_map.contains(id) or batch_seen.contains(id)) continue;
            }
            const built = (try buildAppEntryFromJson(app, entry_obj)) orelse continue;
            errdefer freeDetachedEntry(app.allocator, &built);

            try new_entries.append(self.allocator, built);
            try new_ids.append(self.allocator, hub_id);
            if (hub_id) |id| try batch_seen.put(self.allocator, id, {});
        }

        if (next_cursor != null or !has_more) {
            try self.setHistoryCursor(next_cursor, has_more);
        } else {
            self.has_more_history = has_more;
        }

        const prepended = new_entries.items.len;
        if (prepended == 0) return false;

        var manual_anchor_entry: ?usize = null;
        var manual_anchor_row_offset: usize = 0;
        if (app.scroll == .manual and app.rendered_rows.items.len > 0) {
            const first = @min(app.scroll.manual.top, app.rendered_rows.items.len - 1);
            var row_idx = first;
            while (row_idx < app.rendered_rows.items.len) : (row_idx += 1) {
                if (app.rendered_rows.items[row_idx].entry_index) |entry_idx| {
                    manual_anchor_entry = entry_idx;
                    var start_idx = row_idx;
                    while (start_idx > 0 and app.rendered_rows.items[start_idx - 1].entry_index == entry_idx) {
                        start_idx -= 1;
                    }
                    manual_anchor_row_offset = if (row_idx == first) first - start_idx else 0;
                    break;
                }
            }
        }

        try self.hub_entry_map.ensureUnusedCapacity(self.allocator, @intCast(prepended));
        try app.entries.insertSlice(app.allocator, 0, new_entries.items);
        ownership_transferred = true;

        if (self.streaming_entry_index) |*idx| idx.* += prepended;
        if (self.reasoning_entry_index) |*idx| idx.* += prepended;
        for (self.pending_submissions.items) |*p| {
            if (p.entry_index) |*idx| idx.* += prepended;
        }
        for (self.failed_submissions.items) |*f| {
            if (f.entry_index) |*idx| idx.* += prepended;
        }

        var map_it = self.hub_entry_map.valueIterator();
        while (map_it.next()) |mapped_idx| {
            mapped_idx.* += prepended;
        }
        for (new_ids.items, 0..) |hub_id_opt, idx| {
            if (hub_id_opt) |id| {
                self.hub_entry_map.putAssumeCapacity(id, idx);
            }
        }

        if (app.auto_anchor_entry) |*idx| {
            idx.* += prepended;
            app.auto_anchor_row = null;
            app.auto_anchor_end = null;
        }
        for (app.annotations.items) |*ann| {
            ann.entry_index += prepended;
        }
        if (app.selection_anchor) |*sel| {
            sel.entry_index += prepended;
        }
        if (app.focused_file_link) |*fl| {
            fl.entry_index += prepended;
        }
        if (app.stream_cache.active) {
            app.stream_cache.entry_index += prepended;
            app.stream_cache.rendered_in_place = false;
        }

        if (manual_anchor_entry) |anchor_entry| {
            app.pending_viewport_anchor = .{
                .was_at_bottom = false,
                .was_auto = false,
                .entry_index = anchor_entry + prepended,
                .row_offset = manual_anchor_row_offset,
            };
        } else if (app.pending_viewport_anchor) |*pending| {
            if (pending.entry_index) |*eidx| eidx.* += prepended;
        }

        app.needs_full_layout = true;
        app.version += 1;
        return true;
    }

    fn applyEntryAppend(self: *AttachClient, app: *App, entry_obj: std.json.ObjectMap) !void {
        const role = getStr(entry_obj, "role") orelse return;
        const text = getStr(entry_obj, "text") orelse "";
        const hub_id: ?u64 = if (getInt(entry_obj, "id")) |id_i| (if (id_i >= 0) @intCast(id_i) else null) else null;
        if (hub_id) |id| {
            if (self.hub_entry_map.contains(id)) return;
        }

        if (std.mem.eql(u8, role, "user")) {
            if (getStr(entry_obj, "submission_id")) |sid| {
                if (self.findPendingSubmissionIndex(sid, hub_id)) |pidx| {
                    var pending = &self.pending_submissions.items[pidx];
                    if (pending.entry_index) |existing_idx| {
                        if (existing_idx < app.entries.items.len) {
                            app.setEntryQueued(existing_idx, false);
                            if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, existing_idx);
                            pending.hub_entry_id = hub_id;
                            pending.entry_seen = true;
                            if (pending.acked) {
                                const removed = self.pending_submissions.orderedRemove(pidx);
                                removed.deinit(self.allocator);
                            }
                            return;
                        }
                    }
                    const idx = app.entries.items.len;
                    try app.appendEntry(.user_prose, text);
                    if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
                    pending.entry_index = idx;
                    pending.hub_entry_id = hub_id;
                    pending.entry_seen = true;
                    if (pending.acked) {
                        const removed = self.pending_submissions.orderedRemove(pidx);
                        removed.deinit(self.allocator);
                    }
                    return;
                }
            }
            const idx = app.entries.items.len;
            try app.appendEntry(.user_prose, text);
            if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
            return;
        }
        if (std.mem.eql(u8, role, "assistant")) {
            if (self.streaming_entry_index) |idx| {
                if (idx < app.entries.items.len) {
                    try app.setEntryText(idx, text);
                    if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
                    self.streaming_entry_index = null;
                    self.streaming_buf.clearRetainingCapacity();
                    return;
                }
            }
            const idx = app.entries.items.len;
            try app.appendEntry(.assistant_prose, text);
            if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
            return;
        }
        if (std.mem.eql(u8, role, "reasoning")) {
            if (self.reasoning_entry_index) |idx| {
                if (idx < app.entries.items.len) {
                    try app.setEntryText(idx, text);
                    if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
                    self.reasoning_entry_index = null;
                    self.reasoning_buf.clearRetainingCapacity();
                    return;
                }
            }
            const idx = app.entries.items.len;
            try app.appendEntry(.assistant_reasoning, text);
            if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
            return;
        }
        if (std.mem.eql(u8, role, "tool")) {
            if (entry_obj.get("tool_card")) |cv| {
                if (cv == .object) {
                    const card = try parseToolCard(app.allocator, cv.object);
                    const idx = try app.upsertToolCard(null, card);
                    if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
                    return;
                }
            }
            const idx = app.entries.items.len;
            try app.appendNotice(text);
            if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
            return;
        }
        if (std.mem.eql(u8, role, "turn_summary")) {
            const idx = app.entries.items.len;
            try app.appendEntry(.turn_summary, text);
            if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
            return;
        }
        if (std.mem.eql(u8, role, "handoff_sent")) {
            const idx = app.entries.items.len;
            try app.appendHandoffSentRaw(text);
            if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
            return;
        }
        if (std.mem.eql(u8, role, "delegation_queued")) {
            const idx = app.entries.items.len;
            try app.appendDelegationQueuedRaw(text, getStr(entry_obj, "delegation_id"));
            if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
            return;
        }

        const idx = app.entries.items.len;
        try app.appendNotice(text);
        if (hub_id) |id| try self.hub_entry_map.put(self.allocator, id, idx);
    }

    fn applyEntryUpdate(self: *AttachClient, app: *App, entry_obj: std.json.ObjectMap) !void {
        const hub_id: u64 = if (getInt(entry_obj, "id")) |id_i| (if (id_i >= 0) @intCast(id_i) else return) else return;
        const role = getStr(entry_obj, "role") orelse return;
        if (std.mem.eql(u8, role, "tool")) {
            if (entry_obj.get("tool_card")) |cv| {
                if (cv == .object) {
                    const card = try parseToolCard(app.allocator, cv.object);
                    const existing_idx = self.hub_entry_map.get(hub_id);
                    const idx = try app.upsertToolCard(existing_idx, card);
                    try self.hub_entry_map.put(self.allocator, hub_id, idx);
                }
            }
        }
    }

    fn applyStreamDelta(self: *AttachClient, app: *App, obj: std.json.ObjectMap) !void {
        const channel = getStr(obj, "channel") orelse return;
        const delta = getStr(obj, "delta") orelse "";
        const reset = getBool(obj, "reset") orelse false;

        if (std.mem.eql(u8, channel, "text")) {
            if (reset) {
                self.streaming_buf.clearRetainingCapacity();
                self.streaming_entry_index = null;
            }
            if (delta.len > 0) {
                try self.streaming_buf.appendSlice(self.allocator, delta);
                self.streaming_entry_index = try app.upsertStreamingAssistant(
                    self.streaming_entry_index,
                    self.streaming_buf.items,
                );
            }
        } else if (std.mem.eql(u8, channel, "reasoning")) {
            if (reset) {
                self.reasoning_buf.clearRetainingCapacity();
                self.reasoning_entry_index = null;
            }
            if (delta.len > 0) {
                try self.reasoning_buf.appendSlice(self.allocator, delta);
                self.reasoning_entry_index = try app.upsertStreamingReasoning(
                    self.reasoning_entry_index,
                    self.reasoning_buf.items,
                );
            }
        }
    }

    fn applyTurnState(self: *AttachClient, app: *App, obj: std.json.ObjectMap) !void {
        if (getStr(obj, "model")) |model| try app.setModelLabel(model);
        if (getStr(obj, "effort")) |effort| app.setEffortLabel(effort);

        const busy = getBool(obj, "busy") orelse false;
        const phase = getStr(obj, "phase") orelse "idle";
        app.setBusy(busy);
        if (busy) {
            app.setBusyPhase(if (std.mem.eql(u8, phase, "thinking")) .thinking else .working);
        } else {
            self.resetStreamingState();
            app.finalizeRunningToolCards(false);
        }
    }

    fn applyDraftUpdate(
        self: *AttachClient,
        app: *App,
        obj: std.json.ObjectMap,
        is_snapshot: bool,
        is_reconnect: bool,
    ) !bool {
        const text = getStr(obj, "text") orelse "";
        const cursor: usize = if (getInt(obj, "cursor")) |c| (if (c >= 0) @intCast(c) else text.len) else text.len;
        const rev: u64 = if (getInt(obj, "rev")) |r| (if (r >= 0) @intCast(r) else 0) else 0;
        const origin = getStr(obj, "origin_client_id") orelse "";

        if (rev > self.draft_rev) self.draft_rev = rev;

        if (!is_snapshot and origin.len > 0 and std.mem.eql(u8, origin, self.client_id)) {
            return false;
        }

        if (is_reconnect and self.pending_submissions.items.len > 0) {
            return false;
        }
        const clamped_cursor = @min(cursor, text.len);
        const local_text = app.composer.text();
        const preserve_on_reconnect = is_reconnect and
            (self.draft_dirty or
                app.composer.revision != self.last_synced_composer_rev or
                (local_text.len > 0 and !std.mem.eql(u8, local_text, text)));
        const has_unsent_local = (!is_snapshot and (self.draft_dirty or app.composer.revision != self.last_synced_composer_rev)) or
            preserve_on_reconnect;
        if (has_unsent_local) {
            if (!self.draft_dirty and !app.composer.paste_active) {
                self.draft_dirty = true;
                self.draft_dirty_since_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
            }
            self.last_sent_text.clearRetainingCapacity();
            try self.last_sent_text.appendSlice(self.allocator, text);
            self.last_sent_cursor = clamped_cursor;
            return false;
        }

        const already_same = clamped_cursor == app.composer.cursor and std.mem.eql(u8, text, local_text);
        if (!already_same) {
            app.setComposerDraftAndCursor(text, clamped_cursor);
        }
        self.last_synced_composer_rev = app.composer.revision;
        self.draft_dirty = false;
        self.last_sent_text.clearRetainingCapacity();
        try self.last_sent_text.appendSlice(self.allocator, app.composer.text());
        self.last_sent_cursor = app.composer.cursor;
        return !already_same;
    }

    fn applyDeepenState(self: *AttachClient, app: *App, obj: std.json.ObjectMap) !void {
        const available = getBool(obj, "available") orelse true;
        const running = getBool(obj, "running") orelse false;
        const can_undo = getBool(obj, "can_undo") orelse false;
        const activity = getStr(obj, "activity");
        const tool_count: usize = if (getInt(obj, "tool_count")) |tc| (if (tc >= 0) @intCast(tc) else 0) else 0;
        const origin = getStr(obj, "origin_client_id") orelse "";
        if (getInt(obj, "draft_rev")) |r| {
            if (r >= 0) {
                const rev: u64 = @intCast(r);
                if (rev > self.draft_rev) self.draft_rev = rev;
            }
        }

        self.deepen_origin_is_self = running and origin.len > 0 and std.mem.eql(u8, origin, self.client_id);
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        try app.applyRemoteDeepenState(available, running, activity, tool_count, can_undo and !self.draft_dirty, now_ms);
    }

    fn resetStreamingState(self: *AttachClient) void {
        self.streaming_entry_index = null;
        self.reasoning_entry_index = null;
        self.streaming_buf.clearRetainingCapacity();
        self.reasoning_buf.clearRetainingCapacity();
    }

    fn refreshObserverStore(self: *AttachClient, app: *App) void {
        if (self.observer_store) |store| {
            _ = store.refreshObserver() catch {};
            app.refreshWorkProjection() catch {};
        }
    }

    fn bridgeAnswer(ctx: *anyopaque, allocator: Allocator, id: []const u8, rev: u64, answer: []const u8) anyerror![]u8 {
        const self: *AttachClient = @ptrCast(@alignCast(ctx));
        const resp = try control_socket_mod.sendRequest(self.allocator, self.io, self.socket_path, .{
            .op = "approve",
            .id = id,
            .answer = answer,
            .rev = rev,
        });
        defer self.allocator.free(resp);
        return parseWorkActionResponse(allocator, self, resp, "Answered");
    }

    fn bridgeSteer(ctx: *anyopaque, allocator: Allocator, id: []const u8, rev: u64, instruction: []const u8) anyerror![]u8 {
        const self: *AttachClient = @ptrCast(@alignCast(ctx));
        const resp = try control_socket_mod.sendRequest(self.allocator, self.io, self.socket_path, .{
            .op = "steer",
            .id = id,
            .instruction = instruction,
            .rev = rev,
        });
        defer self.allocator.free(resp);
        return parseWorkActionResponse(allocator, self, resp, "Steered");
    }

    fn bridgeDone(ctx: *anyopaque, allocator: Allocator, id: []const u8, rev: u64) anyerror![]u8 {
        const self: *AttachClient = @ptrCast(@alignCast(ctx));
        const resp = try control_socket_mod.sendRequest(self.allocator, self.io, self.socket_path, .{
            .op = "done",
            .id = id,
            .rev = rev,
        });
        defer self.allocator.free(resp);
        const msg = try parseWorkActionResponse(allocator, self, resp, "Handled");
        allocator.free(msg);
        return allocator.dupe(u8, "Handled. No changes applied.");
    }

    fn bridgeCancel(ctx: *anyopaque, allocator: Allocator, id: []const u8) anyerror![]u8 {
        const self: *AttachClient = @ptrCast(@alignCast(ctx));
        const resp = try control_socket_mod.sendRequest(self.allocator, self.io, self.socket_path, .{
            .op = "cancel",
            .id = id,
        });
        defer self.allocator.free(resp);
        const msg = try parseWorkActionResponse(allocator, self, resp, "Cancelled");
        allocator.free(msg);
        return allocator.dupe(u8, "Cancelled.");
    }

    fn bridgeControlWake(ctx: *anyopaque, allocator: Allocator, id: []const u8, action: store_mod.Store.WakeAction) anyerror![]u8 {
        const self: *AttachClient = @ptrCast(@alignCast(ctx));
        const action_name: []const u8 = switch (action) {
            .run_now => "run_now",
            .snooze => "snooze",
            .drop => "drop",
        };
        const resp = try control_socket_mod.sendRequest(self.allocator, self.io, self.socket_path, .{
            .op = "wake_control",
            .id = id,
            .action = action_name,
        });
        defer self.allocator.free(resp);
        const msg = try parseWorkActionResponse(allocator, self, resp, "Updated");
        allocator.free(msg);
        return allocator.dupe(u8, switch (action) {
            .run_now => "Wake released to run.",
            .snooze => "Snoozed for 30 minutes.",
            .drop => "Wake dismissed.",
        });
    }

    fn parseWorkActionResponse(allocator: Allocator, self: *AttachClient, resp: []const u8, verb: []const u8) anyerror![]u8 {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.ProtocolError;
        const obj = parsed.value.object;
        if (!(getBool(obj, "ok") orelse false)) {
            const code = getStr(obj, "error") orelse "";
            if (std.mem.eql(u8, code, "stale_revision")) return error.StaleRevision;
            if (std.mem.eql(u8, code, "not_found")) return error.DelegationUnavailable;
            if (std.mem.eql(u8, code, "lineage_cap")) return error.LineageCapReached;
            return error.WorkActionFailed;
        }
        if (self.observer_store) |store| {
            _ = store.refreshObserver() catch {};
        }
        if (getStr(obj, "handle")) |handle| {
            return std.fmt.allocPrint(allocator, "{s} {s}", .{ verb, handle });
        }
        return allocator.dupe(u8, verb);
    }
};

pub fn spawnDetachedDaemon(allocator: Allocator, io: Io, opts: SpawnDaemonOptions) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    var max_workers_buf: [32]u8 = undefined;
    var web_port_buf: [16]u8 = undefined;

    try argv.appendSlice(allocator, &.{ opts.executable, "assistant", "daemon", "--assistant-dir", opts.assistant_dir_path });
    if (opts.max_workers) |mw| {
        const mw_str = std.fmt.bufPrint(&max_workers_buf, "{d}", .{mw}) catch unreachable;
        try argv.appendSlice(allocator, &.{ "--max-workers", mw_str });
    }
    if (opts.model_arg) |model| {
        try argv.appendSlice(allocator, &.{ "--model", model });
    }
    if (opts.effort_arg) |effort| {
        try argv.appendSlice(allocator, &.{ "--effort", effort });
    }
    if (opts.region_arg) |region| {
        try argv.appendSlice(allocator, &.{ "--region", region });
    }
    if (opts.web) {
        try argv.append(allocator, "--web");
    }
    if (opts.web_bind) |bind| {
        try argv.appendSlice(allocator, &.{ "--web-bind", bind });
    }
    if (opts.web_port) |port| {
        const port_str = std.fmt.bufPrint(&web_port_buf, "{d}", .{port}) catch unreachable;
        try argv.appendSlice(allocator, &.{ "--web-port", port_str });
    }
    if (opts.web_tailscale_auth) {
        try argv.append(allocator, "--web-tailscale-auth");
    }

    _ = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = opts.environ_map,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

fn parseToolCard(allocator: Allocator, obj: std.json.ObjectMap) Allocator.Error!tool_card_mod.ToolCard {
    const tool_name = try allocator.dupe(u8, getStr(obj, "tool_name") orelse "tool");
    errdefer allocator.free(tool_name);
    const reasoning = try allocator.dupe(u8, getStr(obj, "reasoning") orelse "");
    errdefer allocator.free(reasoning);
    const command = try allocator.dupe(u8, getStr(obj, "command") orelse "");
    errdefer allocator.free(command);
    const output = try allocator.dupe(u8, getStr(obj, "output") orelse "");
    errdefer allocator.free(output);

    const state_str = getStr(obj, "state") orelse "running";
    const state: tool_card_mod.ToolState = if (std.mem.eql(u8, state_str, "success"))
        .success
    else if (std.mem.eql(u8, state_str, "failed"))
        .failed
    else
        .running;

    const exit_code: ?i32 = if (getInt(obj, "exit_code")) |code| @intCast(code) else null;
    const started_at_ms: i64 = getInt(obj, "started_at_ms") orelse 0;
    const elapsed_ms: u64 = if (getInt(obj, "elapsed_ms")) |e| (if (e >= 0) @intCast(e) else 0) else 0;
    const depth: u8 = if (getInt(obj, "depth")) |d| (if (d >= 0 and d <= 255) @intCast(d) else 0) else 0;

    return .{
        .tool_name = tool_name,
        .reasoning = reasoning,
        .command = command,
        .output = output,
        .state = state,
        .exit_code = exit_code,
        .started_at_ms = started_at_ms,
        .elapsed_ms = elapsed_ms,
        .depth = depth,
    };
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return if (val == .integer) val.integer else null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const val = obj.get(key) orelse return null;
    return if (val == .bool) val.bool else null;
}

const ScriptedStreamProvider = struct {
    allocator: Allocator,
    io: Io,
    call_count: std.atomic.Value(usize) = .init(0),
    chunks_by_call: []const []const []const u8,

    const vtable = provider_mod.ChatProvider.VTable{
        .complete = completeErased,
    };

    fn chatProvider(self: *ScriptedStreamProvider) provider_mod.ChatProvider {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn completeErased(
        ptr: *anyopaque,
        allocator: Allocator,
        io: Io,
        request: provider_mod.ChatRequest,
    ) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
        const self: *ScriptedStreamProvider = @ptrCast(@alignCast(ptr));
        const idx = self.call_count.fetchAdd(1, .acq_rel);
        const chunks = if (idx < self.chunks_by_call.len)
            self.chunks_by_call[idx]
        else
            &[_][]const u8{"fallback"};

        var full: std.ArrayList(u8) = .empty;
        errdefer full.deinit(allocator);
        for (chunks) |chunk| {
            if (request.stream_sink) |sink| {
                _ = sink.emit(chunk);
            }
            try full.appendSlice(allocator, chunk);
            io.sleep(.fromMilliseconds(15), .awake) catch {};
        }

        return .{
            .text = try full.toOwnedSlice(allocator),
            .model = try allocator.dupe(u8, "fake/stream-1"),
        };
    }
};

fn waitUntil(io: Io, timeout_ms: usize, ctx: anytype, pred: anytype) !void {
    var waited: usize = 0;
    while (waited < timeout_ms) : (waited += 5) {
        if (try pred(ctx)) return;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    return error.TimedOut;
}

test "two attached TUI surfaces mirror live draft, single foreground streaming turn, detach survival, and explicit shutdown" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const scripted_chunks = [_][]const []const u8{
        &.{ "All ", "systems ", "green!" },
        &.{ "Second ", "turn ", "complete." },
    };
    var fake_provider = ScriptedStreamProvider{
        .allocator = allocator,
        .io = io,
        .chunks_by_call = &scripted_chunks,
    };

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    var daemon_app = App.init(allocator);
    defer daemon_app.deinit();
    daemon_app.setAssistantMode(true);
    try daemon_app.setModelLabel("fake/stream-1");
    daemon_app.setEffortLabel("high");

    var session = chat_mod.Session.init(allocator);
    defer session.deinit();
    session.model_name = "fake/stream-1";

    var worker = turn_worker_mod.TurnWorker.init(allocator);
    defer worker.deinit();

    var engine = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &daemon_app,
        .provider = fake_provider.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const sock_path = runner.controlSocketPath().?;
    const daemon_thread = try std.Thread.spawn(.{}, struct {
        fn run(eng: *daemon_engine_mod.DaemonEngine) void {
            eng.run() catch {};
        }
    }.run, .{&engine});
    var daemon_joined = false;
    defer {
        if (!daemon_joined) {
            engine.requestStop();
            daemon_thread.join();
        }
    }

    var app_a = App.init(allocator);
    defer app_a.deinit();
    app_a.setAssistantMode(true);
    app_a.setAttachedDaemonMode(true);

    var app_b = App.init(allocator);
    defer app_b.deinit();
    app_b.setAssistantMode(true);
    app_b.setAttachedDaemonMode(true);

    var client_a = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-a", &app_a, null);
    var client_a_open = true;
    defer if (client_a_open) client_a.deinit();
    client_a.draft_debounce_ms = 0;

    var client_b = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-b", &app_b, null);
    defer client_b.deinit();
    client_b.draft_debounce_ms = 0;

    try std.testing.expectEqualStrings("fake/stream-1", app_a.model_label.?);
    try std.testing.expectEqualStrings("high", app_a.effort_label.?);
    try std.testing.expectEqualStrings("fake/stream-1", app_b.model_label.?);
    try std.testing.expectEqualStrings("high", app_b.effort_label.?);

    for ("check status") |ch| app_a.addPendingByte(ch);
    while (app_a.composer.cursor > 5) _ = app_a.composer.moveLeft();
    client_a.noteLocalComposerChange(&app_a, 100);
    try client_a.flushDraftNow(&app_a);

    const SyncCtx = struct {
        ca: *AttachClient,
        aa: *App,
        cb: *AttachClient,
        ab: *App,
    };
    var sync_ctx = SyncCtx{ .ca = &client_a, .aa = &app_a, .cb = &client_b, .ab = &app_b };

    try waitUntil(io, 2000, &sync_ctx, struct {
        fn check(c: *SyncCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            return std.mem.eql(u8, c.ab.composer.text(), "check status") and c.ab.composer.cursor == 5;
        }
    }.check);

    client_b.noteLocalComposerChange(&app_b, 110);
    try std.testing.expect(!client_b.draft_dirty);
    try std.testing.expectEqual(@as(u64, 1), client_b.draft_rev);

    try client_b.sendSubmit(&app_b, "check status");

    const TurnCheckCtx = struct {
        ca: *AttachClient,
        aa: *App,
        cb: *AttachClient,
        ab: *App,
        saw_streaming_a: bool = false,
        saw_streaming_b: bool = false,

        fn hasFinalAssistant(app: *const App, expected: []const u8) bool {
            if (app.isBusy()) return false;
            for (app.entries.items) |entry| {
                if (entry.kind == .assistant_prose and std.mem.eql(u8, entry.text, expected)) return true;
            }
            return false;
        }
    };
    var turn_ctx = TurnCheckCtx{ .ca = &client_a, .aa = &app_a, .cb = &client_b, .ab = &app_b };
    try waitUntil(io, 3000, &turn_ctx, struct {
        fn check(c: *TurnCheckCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            if (c.ca.streaming_entry_index != null) c.saw_streaming_a = true;
            if (c.cb.streaming_entry_index != null) c.saw_streaming_b = true;
            return TurnCheckCtx.hasFinalAssistant(c.aa, "All systems green!") and
                TurnCheckCtx.hasFinalAssistant(c.ab, "All systems green!");
        }
    }.check);

    try std.testing.expectEqual(@as(usize, 1), fake_provider.call_count.load(.acquire));

    try std.testing.expectEqualStrings("", app_a.composer.text());
    try std.testing.expectEqual(@as(usize, 0), app_a.composer.cursor);
    try std.testing.expectEqualStrings("", app_b.composer.text());
    try std.testing.expectEqual(@as(usize, 0), app_b.composer.cursor);

    var user_count_a: usize = 0;
    var assistant_count_a: usize = 0;
    for (app_a.entries.items) |e| {
        if (e.kind == .user_prose) user_count_a += 1;
        if (e.kind == .assistant_prose) assistant_count_a += 1;
    }
    var user_count_b: usize = 0;
    var assistant_count_b: usize = 0;
    for (app_b.entries.items) |e| {
        if (e.kind == .user_prose) user_count_b += 1;
        if (e.kind == .assistant_prose) assistant_count_b += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), user_count_a);
    try std.testing.expectEqual(@as(usize, 1), assistant_count_a);
    try std.testing.expectEqual(@as(usize, 1), user_count_b);
    try std.testing.expectEqual(@as(usize, 1), assistant_count_b);

    client_a.deinit();
    client_a_open = false;

    const hub = runner.surfaceHub().?;
    try waitUntil(io, 2000, hub, struct {
        fn check(h: *daemon_hub_mod.SurfaceHub) !bool {
            return h.subscriberCount() == 1;
        }
    }.check);
    try std.testing.expect(!engine.shouldStop());

    try client_b.sendSubmit(&app_b, "second turn");
    const SecondCtx = struct {
        cb: *AttachClient,
        ab: *App,
    };
    var second_ctx = SecondCtx{ .cb = &client_b, .ab = &app_b };
    try waitUntil(io, 3000, &second_ctx, struct {
        fn check(c: *SecondCtx) !bool {
            _ = try c.cb.pollEvents(c.ab);
            return TurnCheckCtx.hasFinalAssistant(c.ab, "Second turn complete.");
        }
    }.check);
    try std.testing.expectEqual(@as(usize, 2), fake_provider.call_count.load(.acquire));

    const sock_path_copy = try allocator.dupe(u8, sock_path);
    defer allocator.free(sock_path_copy);

    try client_b.sendShutdown();
    daemon_thread.join();
    daemon_joined = true;
    runner.stopControlSocket();

    const stat_after = std.Io.Dir.cwd().statFile(io, sock_path_copy, .{});
    try std.testing.expectError(error.FileNotFound, stat_after);

    const poll_after = try client_b.pollEvents(&app_b);
    try std.testing.expect(poll_after.disconnected or !client_b.connected);
}

test "attached surface routes work rail approve, steer, done, and cancel RPCs over control.sock" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const sock_path = runner.controlSocketPath().?;

    const auth = try runner.createForegroundJob(.{
        .title = "Review deployment",
        .goal = "Check rollout plan",
    });
    defer auth.deinit(allocator);
    const claimed = (try runner.store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    try std.testing.expectEqual(
        store_mod.StepApplyResult.applied,
        try runner.store.applyStepOutcome(claimed.id, claimed.rev, .{
            .question = "Approve staging deploy?",
        }),
    );

    const ready_auth = try runner.createForegroundJob(.{
        .title = "Finished audit",
        .goal = "Audit config",
    });
    defer ready_auth.deinit(allocator);
    const ready_claimed = (try runner.store.claimNextQueued()).?;
    defer ready_claimed.deinit(allocator);
    try std.testing.expectEqual(
        store_mod.StepApplyResult.applied,
        try runner.store.applyStepOutcome(ready_claimed.id, ready_claimed.rev, .{
            .finish = "Audit clean",
        }),
    );

    var observer_store = try store_mod.Store.openObserver(allocator, io, tmp.dir);
    defer observer_store.deinit();
    observer_store.allow_remote_actions = true;
    try std.testing.expect(!observer_store.is_scheduler_owner);

    var app = App.init(allocator);
    defer app.deinit();
    app.setAssistantMode(true);
    app.attachDelegationStore(&observer_store);

    var client = try AttachClient.connectAndApply(allocator, io, sock_path, "work-surface", &app, &observer_store);
    defer client.deinit();
    const bridge = client.workActionBridge();
    app.setWorkActionBridge(bridge);

    const tr_before = (try runner.store.snapshotTranscript(claimed.id)).?;
    defer tr_before.deinit(allocator);
    const approve_msg = try bridge.answer(bridge.ctx, allocator, claimed.id, tr_before.rev, "Yes, proceed");
    defer allocator.free(approve_msg);
    try std.testing.expect(std.mem.indexOf(u8, approve_msg, "Answered") != null);

    const tr_after_approve = (try runner.store.snapshotTranscript(claimed.id)).?;
    defer tr_after_approve.deinit(allocator);
    const steer_msg = try bridge.steer(bridge.ctx, allocator, claimed.id, tr_after_approve.rev, "Also verify health checks");
    defer allocator.free(steer_msg);
    try std.testing.expect(std.mem.indexOf(u8, steer_msg, "Steered") != null);

    const ready_snap = (try runner.store.snapshotTranscript(ready_claimed.id)).?;
    defer ready_snap.deinit(allocator);
    const done_msg = try bridge.done(bridge.ctx, allocator, ready_claimed.id, ready_snap.rev);
    defer allocator.free(done_msg);
    const ready_after = (try runner.store.snapshotTranscript(ready_claimed.id)).?;
    defer ready_after.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.handled, ready_after.state);

    const cancel_msg = try bridge.cancel(bridge.ctx, allocator, claimed.id);
    defer allocator.free(cancel_msg);
    const tr_after_cancel = (try runner.store.snapshotTranscript(claimed.id)).?;
    defer tr_after_cancel.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.failed, tr_after_cancel.state);
}

test "daemon automatically mirrors delegation_ready handback to all attached surfaces" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const scripted_chunks = [_][]const []const u8{
        &.{ "Worker #1 ", "finished cleanly." },
    };
    var fake_provider = ScriptedStreamProvider{
        .allocator = allocator,
        .io = io,
        .chunks_by_call = &scripted_chunks,
    };

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    var daemon_app = App.init(allocator);
    defer daemon_app.deinit();
    daemon_app.setAssistantMode(true);
    try daemon_app.setModelLabel("fake/stream-1");

    var session = chat_mod.Session.init(allocator);
    defer session.deinit();
    session.model_name = "fake/stream-1";

    var worker = turn_worker_mod.TurnWorker.init(allocator);
    defer worker.deinit();

    var engine = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &daemon_app,
        .provider = fake_provider.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const sock_path = runner.controlSocketPath().?;
    const daemon_thread = try std.Thread.spawn(.{}, struct {
        fn run(eng: *daemon_engine_mod.DaemonEngine) void {
            eng.run() catch {};
        }
    }.run, .{&engine});
    defer {
        engine.requestStop();
        daemon_thread.join();
    }

    var app_a = App.init(allocator);
    defer app_a.deinit();
    var app_b = App.init(allocator);
    defer app_b.deinit();

    var client_a = try AttachClient.connectAndApply(allocator, io, sock_path, "handoff-a", &app_a, null);
    defer client_a.deinit();
    var client_b = try AttachClient.connectAndApply(allocator, io, sock_path, "handoff-b", &app_b, null);
    defer client_b.deinit();

    const auth = try runner.createForegroundJob(.{
        .title = "Nightly check",
        .goal = "Check build status",
    });
    defer auth.deinit(allocator);
    const claimed = (try runner.store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    try std.testing.expectEqual(
        store_mod.StepApplyResult.applied,
        try runner.store.applyStepOutcome(claimed.id, claimed.rev, .{
            .finish = "Nightly build passed.",
        }),
    );
    runner.signalWake();

    const HandoffCtx = struct {
        ca: *AttachClient,
        aa: *App,
        cb: *AttachClient,
        ab: *App,

        fn hasReply(app: *const App) bool {
            if (app.isBusy()) return false;
            for (app.entries.items) |e| {
                if (e.kind == .assistant_prose and std.mem.eql(u8, e.text, "Worker #1 finished cleanly.")) return true;
            }
            return false;
        }
    };
    var ctx = HandoffCtx{ .ca = &client_a, .aa = &app_a, .cb = &client_b, .ab = &app_b };
    try waitUntil(io, 3000, &ctx, struct {
        fn check(c: *HandoffCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            return HandoffCtx.hasReply(c.aa) and HandoffCtx.hasReply(c.ab);
        }
    }.check);

    try std.testing.expectEqual(@as(usize, 1), fake_provider.call_count.load(.acquire));
}

test "mid-turn submit during active thinking and streaming renders each user message exactly once across attached panes and reconnect snapshot" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const GatedProvider = struct {
        entered_thinking: std.atomic.Value(bool) = .init(false),
        release_thinking: std.atomic.Value(bool) = .init(false),
        entered_streaming: std.atomic.Value(bool) = .init(false),
        release_streaming: std.atomic.Value(bool) = .init(false),
        saw_both_mid_turn_messages: std.atomic.Value(bool) = .init(false),
        call_count: std.atomic.Value(usize) = .init(0),

        const vtable = provider_mod.ChatProvider.VTable{
            .complete = complete,
        };

        fn chatProvider(self: *@This()) provider_mod.ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn complete(
            ptr: *anyopaque,
            alloc: Allocator,
            call_io: Io,
            request: provider_mod.ChatRequest,
        ) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const idx = self.call_count.fetchAdd(1, .acq_rel);
            if (idx == 0) {
                if (request.reasoning_sink) |rs| {
                    _ = rs.emit("");
                    _ = rs.emit("Comparing voice sample quality.\n\n");
                }
                self.entered_thinking.store(true, .release);
                while (!self.release_thinking.load(.acquire)) {
                    call_io.sleep(.fromMilliseconds(2), .awake) catch {};
                }
                if (request.stream_sink) |ss| {
                    _ = ss.emit("Generating voice samples now.\n\n");
                }
                self.entered_streaming.store(true, .release);
                while (!self.release_streaming.load(.acquire)) {
                    call_io.sleep(.fromMilliseconds(2), .awake) catch {};
                }
                return .{
                    .model = try alloc.dupe(u8, "fake/stream-1"),
                    .reasoning = try alloc.dupe(u8, "Comparing voice sample quality."),
                    .text = try alloc.dupe(u8, "Generating voice samples now."),
                };
            }

            var saw_first = false;
            var saw_second = false;
            for (request.messages) |msg| {
                if (msg.role == .user and std.mem.eql(u8, msg.content, "The sidebar isn't great, can you take inspiration from T3Code?")) {
                    saw_first = true;
                }
                if (msg.role == .user and std.mem.eql(u8, msg.content, "Also tighten spacing.")) {
                    saw_second = true;
                }
            }
            if (saw_first and saw_second) {
                self.saw_both_mid_turn_messages.store(true, .release);
            }
            return .{
                .model = try alloc.dupe(u8, "fake/stream-1"),
                .text = try alloc.dupe(u8, "Handled both follow-ups."),
            };
        }
    };

    var fake_provider = GatedProvider{};

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    var daemon_app = App.init(allocator);
    defer daemon_app.deinit();
    daemon_app.setAssistantMode(true);
    try daemon_app.setModelLabel("fake/stream-1");
    daemon_app.setEffortLabel("high");

    var session = chat_mod.Session.init(allocator);
    defer session.deinit();
    session.model_name = "fake/stream-1";

    var worker = turn_worker_mod.TurnWorker.init(allocator);
    defer worker.deinit();

    var engine = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &daemon_app,
        .provider = fake_provider.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const sock_path = runner.controlSocketPath().?;
    const daemon_thread = try std.Thread.spawn(.{}, struct {
        fn run(eng: *daemon_engine_mod.DaemonEngine) void {
            eng.run() catch {};
        }
    }.run, .{&engine});
    var daemon_joined = false;
    defer {
        if (!daemon_joined) {
            engine.requestStop();
            daemon_thread.join();
        }
    }

    var app_a = App.init(allocator);
    defer app_a.deinit();
    app_a.setAssistantMode(true);
    app_a.setAttachedDaemonMode(true);

    var app_b = App.init(allocator);
    defer app_b.deinit();
    app_b.setAssistantMode(true);
    app_b.setAttachedDaemonMode(true);

    var client_a = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-a", &app_a, null);
    defer client_a.deinit();
    var client_b = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-b", &app_b, null);
    defer client_b.deinit();

    const prompt_1 = "can you just send me some voice audio samples";
    const prompt_2 = "The sidebar isn't great, can you take inspiration from T3Code?";
    const prompt_3 = "Also tighten spacing.";

    try client_a.sendSubmit(&app_a, prompt_1);

    const ThinkingCtx = struct {
        provider: *GatedProvider,
        ca: *AttachClient,
        aa: *App,
        cb: *AttachClient,
        ab: *App,
    };
    var think_ctx = ThinkingCtx{ .provider = &fake_provider, .ca = &client_a, .aa = &app_a, .cb = &client_b, .ab = &app_b };
    try waitUntil(io, 3000, &think_ctx, struct {
        fn check(c: *ThinkingCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            return c.provider.entered_thinking.load(.acquire) and c.ca.reasoning_entry_index != null;
        }
    }.check);

    try client_a.sendSubmit(&app_a, prompt_2);
    try waitUntil(io, 3000, &think_ctx, struct {
        fn check(c: *ThinkingCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            for (c.aa.entries.items) |e| {
                if (e.kind == .user_prose and std.mem.eql(u8, e.text, "The sidebar isn't great, can you take inspiration from T3Code?")) return true;
            }
            return false;
        }
    }.check);
    io.sleep(.fromMilliseconds(40), .awake) catch {};

    fake_provider.release_thinking.store(true, .release);
    try waitUntil(io, 3000, &think_ctx, struct {
        fn check(c: *ThinkingCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            return c.provider.entered_streaming.load(.acquire) and c.ca.streaming_entry_index != null;
        }
    }.check);

    try client_b.sendSubmit(&app_b, prompt_3);
    try waitUntil(io, 3000, &think_ctx, struct {
        fn check(c: *ThinkingCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            for (c.ab.entries.items) |e| {
                if (e.kind == .user_prose and std.mem.eql(u8, e.text, "Also tighten spacing.")) return true;
            }
            return false;
        }
    }.check);
    io.sleep(.fromMilliseconds(40), .awake) catch {};

    fake_provider.release_streaming.store(true, .release);

    const DoneCtx = struct {
        ca: *AttachClient,
        aa: *App,
        cb: *AttachClient,
        ab: *App,

        fn hasFinal(app: *const App) bool {
            if (app.isBusy()) return false;
            for (app.entries.items) |e| {
                if (e.kind == .assistant_prose and std.mem.eql(u8, e.text, "Handled both follow-ups.")) return true;
            }
            return false;
        }
    };
    var done_ctx = DoneCtx{ .ca = &client_a, .aa = &app_a, .cb = &client_b, .ab = &app_b };
    try waitUntil(io, 4000, &done_ctx, struct {
        fn check(c: *DoneCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            return DoneCtx.hasFinal(c.aa) and DoneCtx.hasFinal(c.ab);
        }
    }.check);

    try std.testing.expect(fake_provider.saw_both_mid_turn_messages.load(.acquire));

    var app_c = App.init(allocator);
    defer app_c.deinit();
    app_c.setAssistantMode(true);
    app_c.setAttachedDaemonMode(true);
    var client_c = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-c", &app_c, null);
    defer client_c.deinit();

    const expectSingleUserEntries = struct {
        fn check(app: *const App, p1: []const u8, p2: []const u8, p3: []const u8) !void {
            var total_users: usize = 0;
            var c1: usize = 0;
            var c2: usize = 0;
            var c3: usize = 0;
            for (app.entries.items) |e| {
                if (e.kind != .user_prose) continue;
                total_users += 1;
                if (std.mem.eql(u8, e.text, p1)) c1 += 1;
                if (std.mem.eql(u8, e.text, p2)) c2 += 1;
                if (std.mem.eql(u8, e.text, p3)) c3 += 1;
            }
            try std.testing.expectEqual(@as(usize, 3), total_users);
            try std.testing.expectEqual(@as(usize, 1), c1);
            try std.testing.expectEqual(@as(usize, 1), c2);
            try std.testing.expectEqual(@as(usize, 1), c3);
        }
    }.check;

    try expectSingleUserEntries(&app_a, prompt_1, prompt_2, prompt_3);
    try expectSingleUserEntries(&app_b, prompt_1, prompt_2, prompt_3);
    try expectSingleUserEntries(&app_c, prompt_1, prompt_2, prompt_3);

    engine.requestStop();
    daemon_thread.join();
    daemon_joined = true;
    try expectSingleUserEntries(&daemon_app, prompt_1, prompt_2, prompt_3);
}

test "closing-turn follow-up prompt is retained until completion and delivered once to provider with single copy per pane and reconnect snapshot" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const prompt_1 = "draft the initial release note";
    const prompt_2 = "also mention the daemon reconnect fix";
    const reply_1 = "Initial reply finished.";
    const reply_2 = "Handled closing follow-up.";

    const ClosingGate = struct {
        io: Io,
        hold_first_turn: std.atomic.Value(bool) = .init(true),
        entered_closing: std.atomic.Value(bool) = .init(false),
        release_closing: std.atomic.Value(bool) = .init(false),

        fn gate(self: *@This()) turn_worker_mod.TurnWorker.TestClosingGate {
            return .{
                .ctx = self,
                .on_closing = onClosing,
            };
        }

        fn onClosing(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.hold_first_turn.swap(false, .acq_rel)) {
                self.entered_closing.store(true, .release);
                while (!self.release_closing.load(.acquire)) {
                    self.io.sleep(.fromMilliseconds(2), .awake) catch {};
                }
            }
        }
    };

    const CountingProvider = struct {
        call_count: std.atomic.Value(usize) = .init(0),
        followup_deliveries: std.atomic.Value(usize) = .init(0),
        followup_in_turn1: std.atomic.Value(bool) = .init(false),
        followup_count_in_turn2: std.atomic.Value(usize) = .init(0),

        const vtable = provider_mod.ChatProvider.VTable{
            .complete = complete,
        };

        fn chatProvider(self: *@This()) provider_mod.ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn complete(
            ptr: *anyopaque,
            alloc: Allocator,
            _: Io,
            request: provider_mod.ChatRequest,
        ) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const idx = self.call_count.fetchAdd(1, .acq_rel);

            var followup_hits: usize = 0;
            for (request.messages) |msg| {
                if (msg.role == .user and std.mem.eql(u8, msg.content, prompt_2)) {
                    followup_hits += 1;
                }
            }
            if (followup_hits > 0) {
                _ = self.followup_deliveries.fetchAdd(followup_hits, .acq_rel);
            }

            if (idx == 0) {
                if (followup_hits > 0) {
                    self.followup_in_turn1.store(true, .release);
                }
                if (request.reasoning_sink) |rs| {
                    _ = rs.emit("");
                    _ = rs.emit("Drafting initial response.\n\n");
                }
                if (request.stream_sink) |ss| {
                    _ = ss.emit("Initial reply finished.\n\n");
                }
                return .{
                    .model = try alloc.dupe(u8, "fake/closing-1"),
                    .reasoning = try alloc.dupe(u8, "Drafting initial response."),
                    .text = try alloc.dupe(u8, reply_1),
                };
            }

            if (idx == 1) {
                self.followup_count_in_turn2.store(followup_hits, .release);
                if (request.stream_sink) |ss| {
                    _ = ss.emit("Handled closing follow-up.\n\n");
                }
                return .{
                    .model = try alloc.dupe(u8, "fake/closing-1"),
                    .text = try alloc.dupe(u8, reply_2),
                };
            }

            return .{
                .model = try alloc.dupe(u8, "fake/closing-1"),
                .text = try alloc.dupe(u8, "Unexpected extra turn."),
            };
        }
    };

    var closing_gate = ClosingGate{ .io = io };
    var fake_provider = CountingProvider{};

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    var daemon_app = App.init(allocator);
    defer daemon_app.deinit();
    daemon_app.setAssistantMode(true);
    try daemon_app.setModelLabel("fake/closing-1");
    daemon_app.setEffortLabel("high");

    var session = chat_mod.Session.init(allocator);
    defer session.deinit();
    session.model_name = "fake/closing-1";

    var worker = turn_worker_mod.TurnWorker.init(allocator);
    defer worker.deinit();
    worker.test_closing_gate = closing_gate.gate();

    var engine = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &daemon_app,
        .provider = fake_provider.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const sock_path = runner.controlSocketPath().?;
    const daemon_thread = try std.Thread.spawn(.{}, struct {
        fn run(eng: *daemon_engine_mod.DaemonEngine) void {
            eng.run() catch {};
        }
    }.run, .{&engine});
    var daemon_joined = false;
    defer {
        if (!daemon_joined) {
            engine.requestStop();
            daemon_thread.join();
        }
    }
    defer closing_gate.release_closing.store(true, .release);

    var app_a = App.init(allocator);
    defer app_a.deinit();
    app_a.setAssistantMode(true);
    app_a.setAttachedDaemonMode(true);

    var app_b = App.init(allocator);
    defer app_b.deinit();
    app_b.setAssistantMode(true);
    app_b.setAttachedDaemonMode(true);

    var client_a = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-a", &app_a, null);
    defer client_a.deinit();
    var client_b = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-b", &app_b, null);
    defer client_b.deinit();

    try client_a.sendSubmit(&app_a, prompt_1);

    const ClosingCtx = struct {
        gate: *ClosingGate,
        engine: *daemon_engine_mod.DaemonEngine,
        ca: *AttachClient,
        aa: *App,
        cb: *AttachClient,
        ab: *App,

        fn hasPrompt(app: *const App, text: []const u8) bool {
            for (app.entries.items) |e| {
                if (e.kind == .user_prose and std.mem.eql(u8, e.text, text)) return true;
            }
            return false;
        }
    };
    var closing_ctx = ClosingCtx{
        .gate = &closing_gate,
        .engine = &engine,
        .ca = &client_a,
        .aa = &app_a,
        .cb = &client_b,
        .ab = &app_b,
    };
    try waitUntil(io, 3000, &closing_ctx, struct {
        fn check(c: *ClosingCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            return c.gate.entered_closing.load(.acquire);
        }
    }.check);

    try client_b.sendSubmit(&app_b, prompt_2);

    try waitUntil(io, 3000, &closing_ctx, struct {
        fn check(c: *ClosingCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            return c.engine.pendingSubmitCount() == 1 and
                ClosingCtx.hasPrompt(c.aa, prompt_2) and
                ClosingCtx.hasPrompt(c.ab, prompt_2);
        }
    }.check);

    try std.testing.expectEqual(@as(usize, 1), fake_provider.call_count.load(.acquire));

    closing_gate.release_closing.store(true, .release);

    const DoneCtx = struct {
        ca: *AttachClient,
        aa: *App,
        cb: *AttachClient,
        ab: *App,

        fn hasFinal(app: *const App) bool {
            if (app.isBusy()) return false;
            for (app.entries.items) |e| {
                if (e.kind == .assistant_prose and std.mem.eql(u8, e.text, reply_2)) return true;
            }
            return false;
        }
    };
    var done_ctx = DoneCtx{ .ca = &client_a, .aa = &app_a, .cb = &client_b, .ab = &app_b };
    try waitUntil(io, 4000, &done_ctx, struct {
        fn check(c: *DoneCtx) !bool {
            _ = try c.ca.pollEvents(c.aa);
            _ = try c.cb.pollEvents(c.ab);
            return DoneCtx.hasFinal(c.aa) and DoneCtx.hasFinal(c.ab);
        }
    }.check);

    try std.testing.expectEqual(@as(usize, 2), fake_provider.call_count.load(.acquire));
    try std.testing.expect(!fake_provider.followup_in_turn1.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), fake_provider.followup_count_in_turn2.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), fake_provider.followup_deliveries.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), engine.pendingSubmitCount());

    var app_c = App.init(allocator);
    defer app_c.deinit();
    app_c.setAssistantMode(true);
    app_c.setAttachedDaemonMode(true);
    var client_c = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-c", &app_c, null);
    defer client_c.deinit();

    const expectExactTranscript = struct {
        fn check(app: *const App) !void {
            var total_users: usize = 0;
            var user_1_count: usize = 0;
            var user_2_count: usize = 0;
            var total_assistants: usize = 0;
            var reply_1_count: usize = 0;
            var reply_2_count: usize = 0;
            for (app.entries.items) |e| {
                switch (e.kind) {
                    .user_prose => {
                        total_users += 1;
                        if (std.mem.eql(u8, e.text, prompt_1)) user_1_count += 1;
                        if (std.mem.eql(u8, e.text, prompt_2)) user_2_count += 1;
                    },
                    .assistant_prose => {
                        total_assistants += 1;
                        if (std.mem.eql(u8, e.text, reply_1)) reply_1_count += 1;
                        if (std.mem.eql(u8, e.text, reply_2)) reply_2_count += 1;
                    },
                    else => {},
                }
            }
            try std.testing.expectEqual(@as(usize, 2), total_users);
            try std.testing.expectEqual(@as(usize, 1), user_1_count);
            try std.testing.expectEqual(@as(usize, 1), user_2_count);
            try std.testing.expectEqual(@as(usize, 2), total_assistants);
            try std.testing.expectEqual(@as(usize, 1), reply_1_count);
            try std.testing.expectEqual(@as(usize, 1), reply_2_count);
        }
    }.check;

    try expectExactTranscript(&app_a);
    try expectExactTranscript(&app_b);
    try expectExactTranscript(&app_c);

    engine.requestStop();
    daemon_thread.join();
    daemon_joined = true;
    try expectExactTranscript(&daemon_app);
}

test "attach client reconciles submit ack to single row and restores composer on submit nack" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ControllableSubmit = struct {
        accept: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
        fn onSubmit(ctx: *anyopaque, _: []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.accept.load(.acquire);
        }
    };
    var cb: ControllableSubmit = .{};

    var runner = (try @import("runner.zig").AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    runner.setDaemonCallbacks(.{
        .ctx = &cb,
        .on_submit = ControllableSubmit.onSubmit,
    });
    const sock_path = runner.controlSocketPath().?;

    var app = App.init(allocator);
    defer app.deinit();
    app.setAttachedDaemonMode(true);

    var client = try AttachClient.connectAndApply(allocator, io, sock_path, "pane-reconcile", &app, null);
    defer client.deinit();

    try client.sendSubmit(&app, "hello reconciled");
    try std.testing.expectEqual(@as(usize, 1), client.pendingSubmissionCount());
    try std.testing.expectEqualStrings("", app.pendingText());
    try std.testing.expectEqual(@as(usize, 1), app.entries.items.len);
    try std.testing.expectEqual(app_mod.EntryKind.user_prose, app.entries.items[0].kind);
    try std.testing.expect(app.entries.items[0].queued);

    var waited: usize = 0;
    while (waited < 2000 and client.pendingSubmissionCount() > 0) : (waited += 5) {
        _ = try client.pollEvents(&app);
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 0), client.pendingSubmissionCount());
    var user_rows: usize = 0;
    for (app.entries.items) |entry| {
        if (entry.kind == .user_prose) {
            user_rows += 1;
            try std.testing.expect(!entry.queued);
            try std.testing.expectEqualStrings("hello reconciled", entry.text);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), user_rows);

    cb.accept.store(false, .release);
    try client.sendSubmit(&app, "retryable prompt");
    try std.testing.expectEqual(@as(usize, 1), client.pendingSubmissionCount());
    try std.testing.expectEqualStrings("", app.pendingText());

    waited = 0;
    while (waited < 2000 and client.pendingSubmissionCount() > 0) : (waited += 5) {
        _ = try client.pollEvents(&app);
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 0), client.pendingSubmissionCount());
    try std.testing.expect(client.connected);
    try std.testing.expectEqualStrings("retryable prompt", app.pendingText());

    user_rows = 0;
    var saw_nack_notice = false;
    for (app.entries.items) |entry| {
        if (entry.kind == .user_prose) user_rows += 1;
        if (entry.kind == .literal and std.mem.indexOf(u8, entry.text, "Message not sent") != null) {
            saw_nack_notice = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), user_rows);
    try std.testing.expect(saw_nack_notice);
}

test "attach client bounds inbound drain per poll and keeps draft updates non-blocking under socket backpressure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[1]);

    for ([_]std.posix.fd_t{ fds[0], fds[1] }) |fd| {
        const flags = std.c.fcntl(fd, std.posix.F.GETFL);
        const nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
        _ = std.c.fcntl(fd, std.posix.F.SETFL, flags | nonblock);
    }

    var app = App.init(allocator);
    defer app.deinit();
    app.setAttachedDaemonMode(true);

    var client = AttachClient{
        .allocator = allocator,
        .io = io,
        .socket_path = try allocator.dupe(u8, "/tmp/backpressure-test.sock"),
        .client_id = try allocator.dupe(u8, "pane-bp"),
        .sub = .{
            .allocator = allocator,
            .io = io,
            .fd = fds[0],
        },
        .max_events_per_poll = 3,
        .max_poll_budget_ms = 1_000,
    };
    defer client.deinit();

    var idx: usize = 0;
    while (idx < 10) : (idx += 1) {
        const line = try std.fmt.allocPrint(allocator, "{{\"type\":\"notice\",\"seq\":{d},\"text\":\"notice-{d}\"}}\n", .{ idx + 1, idx });
        defer allocator.free(line);
        try std.testing.expectEqual(@as(isize, @intCast(line.len)), std.c.send(fds[1], line.ptr, line.len, std.posix.MSG.NOSIGNAL));
    }

    const first_poll = try client.pollEvents(&app);
    try std.testing.expect(first_poll.dirty);
    try std.testing.expect(!first_poll.disconnected);
    try std.testing.expect(first_poll.has_more);
    try std.testing.expect(client.hasBufferedEvents());
    try std.testing.expectEqual(@as(?i32, 0), client.nextPollTimeoutMs(client.nowMs()));
    try std.testing.expectEqual(@as(usize, 3), app.entries.items.len);

    var polls: usize = 1;
    while (polls < 10) : (polls += 1) {
        const step = try client.pollEvents(&app);
        if (!step.has_more) break;
    }
    try std.testing.expectEqual(@as(usize, 10), app.entries.items.len);
    try std.testing.expectEqualStrings("notice-0", app.entries.items[0].text);
    try std.testing.expectEqualStrings("notice-9", app.entries.items[9].text);

    const big_draft = try allocator.alloc(u8, 16 * 1024);
    defer allocator.free(big_draft);
    @memset(big_draft, 'd');

    const start_ms = client.nowMs();
    var fill_round: usize = 0;
    while (fill_round < 64 and !client.wantsWrite()) : (fill_round += 1) {
        big_draft[0] = @intCast('a' + (fill_round % 26));
        app.setComposerDraftAndCursor(big_draft, big_draft.len);
        try client.flushDraftNow(&app);
    }
    try std.testing.expect(client.wantsWrite());

    var edit_idx: usize = 0;
    while (edit_idx < 20) : (edit_idx += 1) {
        const draft = try std.fmt.allocPrint(allocator, "rapid-draft-{d}", .{edit_idx});
        defer allocator.free(draft);
        app.setComposerDraftAndCursor(draft, draft.len);
        try client.flushDraftNow(&app);
    }
    app.setComposerDraftAndCursor("final coalesced draft", "final coalesced draft".len);
    try client.flushDraftNow(&app);

    const elapsed_ms = client.nowMs() - start_ms;
    try std.testing.expect(elapsed_ms < 500);
    try std.testing.expect(client.connected);
    try std.testing.expect(client.sub.queuedOutboundCount() <= 2);

    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(allocator);
    var drain_buf: [16384]u8 = undefined;
    var flush_rounds: usize = 0;
    while (flush_rounds < 64) : (flush_rounds += 1) {
        while (true) {
            const n = std.posix.read(fds[1], &drain_buf) catch break;
            if (n == 0) break;
            try received.appendSlice(allocator, drain_buf[0..n]);
        }
        _ = try client.pollEvents(&app);
        if (!client.wantsWrite() and std.mem.indexOf(u8, received.items, "final coalesced draft") != null) break;
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    try std.testing.expect(!client.wantsWrite());
    try std.testing.expect(std.mem.indexOf(u8, received.items, "final coalesced draft") != null);
}

test "submit nack while composer has a new draft preserves draft B and retains rejected prompt A as a visible retryable row" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ControllableSubmit = struct {
        accept: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn onSubmit(ctx: *anyopaque, _: []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.accept.load(.acquire);
        }
    };
    var cb: ControllableSubmit = .{};

    var runner = (try @import("runner.zig").AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    runner.setDaemonCallbacks(.{
        .ctx = &cb,
        .on_submit = ControllableSubmit.onSubmit,
    });
    const sock_path = runner.controlSocketPath().?;

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAttachedDaemonMode(true);

    var client = try AttachClient.connectAndApply(allocator, io, sock_path, "pane-nack-draft-b", &app, null);
    defer client.deinit();

    try client.sendSubmit(&app, "prompt A needs retry");
    try std.testing.expectEqual(@as(usize, 1), client.pendingSubmissionCount());
    try std.testing.expectEqualStrings("", app.pendingText());

    app.setComposerDraftAndCursor("draft B in progress", "draft B in progress".len);

    var waited: usize = 0;
    while (waited < 2000 and client.pendingSubmissionCount() > 0) : (waited += 5) {
        _ = try client.pollEvents(&app);
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }

    try std.testing.expectEqual(@as(usize, 0), client.pendingSubmissionCount());
    try std.testing.expect(client.connected);
    try std.testing.expectEqualStrings("draft B in progress", app.pendingText());

    try std.testing.expectEqual(@as(usize, 1), client.failedSubmissionCount());
    try std.testing.expectEqualStrings("prompt A needs retry", client.failedSubmissions()[0].text);
    try std.testing.expect(client.failedSubmissions()[0].reason.len > 0);
    const failed_entry_idx = client.failedSubmissions()[0].entry_index.?;
    try std.testing.expect(app.isEntryFailed(failed_entry_idx));
    try std.testing.expectEqual(app_mod.EntryKind.user_prose, app.entries.items[failed_entry_idx].kind);
    try std.testing.expect(!app.entries.items[failed_entry_idx].queued);
    try std.testing.expectEqualStrings("prompt A needs retry", app.entries.items[failed_entry_idx].text);
    try std.testing.expect(app.entries.items[failed_entry_idx].failed_reason != null);

    const window: app_mod.Window = .{ .rows = 24, .cols = 100 };
    var saw_prompt_a = false;
    var saw_not_sent = false;
    var saw_retry_hint = false;
    for (0..window.rows) |row_idx| {
        const row = app.rowText(window, row_idx);
        if (std.mem.indexOf(u8, row, "prompt A needs retry") != null) saw_prompt_a = true;
        if (std.mem.indexOf(u8, row, "Not sent:") != null) saw_not_sent = true;
        if (std.mem.indexOf(u8, row, "/retry") != null) saw_retry_hint = true;
    }
    try std.testing.expect(saw_prompt_a);
    try std.testing.expect(saw_not_sent);
    try std.testing.expect(saw_retry_hint);

    cb.accept.store(true, .release);
    try client.retryFailedSubmission(&app, 0);
    try std.testing.expectEqual(@as(usize, 0), client.failedSubmissionCount());
    try std.testing.expectEqual(@as(usize, 1), client.pendingSubmissionCount());
    try std.testing.expectEqualStrings("draft B in progress", app.pendingText());

    waited = 0;
    while (waited < 2000 and client.pendingSubmissionCount() > 0) : (waited += 5) {
        _ = try client.pollEvents(&app);
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 0), client.pendingSubmissionCount());
    try std.testing.expectEqualStrings("draft B in progress", app.pendingText());

    var committed_a = false;
    for (app.entries.items) |entry| {
        if (entry.kind == .user_prose and std.mem.eql(u8, entry.text, "prompt A needs retry")) {
            try std.testing.expect(!entry.queued);
            try std.testing.expect(entry.failed_reason == null);
            committed_a = true;
        }
    }
    try std.testing.expect(committed_a);
}

test "attach client stepReconnect polls non-blocking connecting socket and times out stalled connect without blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[1]);

    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
    for ([_]std.posix.fd_t{ fds[0], fds[1] }) |fd| {
        const flags = std.c.fcntl(fd, std.posix.F.GETFL);
        _ = std.c.fcntl(fd, std.posix.F.SETFL, flags | nonblock);
    }

    var filler: [4096]u8 = undefined;
    @memset(&filler, 'z');
    var filled = false;
    var rounds: usize = 0;
    while (rounds < 256) : (rounds += 1) {
        const rc = std.c.send(fds[0], &filler, filler.len, std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT);
        if (rc < 0 and std.c.errno(rc) == .AGAIN) {
            filled = true;
            break;
        }
        try std.testing.expect(rc > 0);
    }
    try std.testing.expect(filled);

    var app = App.init(allocator);
    defer app.deinit();
    app.setAttachedDaemonMode(true);

    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    var client = AttachClient{
        .allocator = allocator,
        .io = io,
        .socket_path = try allocator.dupe(u8, "/tmp/nonexistent-stalled-connect.sock"),
        .client_id = try allocator.dupe(u8, "pane-connecting"),
        .sub = .{
            .allocator = allocator,
            .io = io,
            .fd = fds[0],
            .connecting = true,
        },
        .connected = false,
        .connection_state = .reconnecting,
        .awaiting_reconnect_snapshot = true,
        .max_reconnect_attempts = 1,
        .reconnect_handshake_timeout_ms = 5_000,
        .reconnect_handshake_deadline_ms = now_ms + 5_000,
    };
    defer client.deinit();

    const start_ms = client.nowMs();
    const poll_waiting = try client.pollEvents(&app);
    try std.testing.expect((client.nowMs() - start_ms) < 250);
    try std.testing.expect(!poll_waiting.disconnected);
    try std.testing.expect(client.isReconnecting());
    try std.testing.expect(client.sub.isConnecting());
    try std.testing.expect(client.wantsWrite());

    client.reconnect_handshake_deadline_ms = client.nowMs() - 1;
    const poll_expired = try client.pollEvents(&app);
    try std.testing.expect(poll_expired.disconnected);
    try std.testing.expectEqual(ConnectionState.disconnected, client.connection_state);
    try std.testing.expect(app.isDisconnected());
    try std.testing.expect(client.wakeFd() == null);
}

test "daemon upgrade on idle hands off cleanly and attached TUI surfaces auto-reconnect preserving Work rail, transcript history, and active composer draft" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fake_bin = try tmp.dir.createFile(io, "simplex-agent-next", .{ .permissions = .fromMode(0o755) });
    fake_bin.close(io);
    const fake_bin_path = try tmp.dir.realPathFileAlloc(io, "simplex-agent-next", allocator);
    defer allocator.free(fake_bin_path);

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const sock_path = try control_socket_mod.socketPathForDir(allocator, dir_buf[0..dir_len]);
    defer allocator.free(sock_path);

    const RunnerFn = struct {
        fn run(eng: *daemon_engine_mod.DaemonEngine) void {
            eng.run() catch {};
        }
    };

    const countEntriesContaining = struct {
        fn count(app: *const App, role_match: app_mod.EntryKind, needle: []const u8) usize {
            var n: usize = 0;
            for (app.entries.items) |entry| {
                if (entry.kind == role_match and std.mem.indexOf(u8, entry.text, needle) != null) n += 1;
            }
            return n;
        }
    }.count;

    var observer1 = try store_mod.Store.openObserver(allocator, io, tmp.dir);
    defer observer1.deinit();
    var observer2 = try store_mod.Store.openObserver(allocator, io, tmp.dir);
    defer observer2.deinit();

    var tui1 = App.init(allocator);
    defer tui1.deinit();
    tui1.setAssistantMode(true);
    tui1.attachDelegationStore(&observer1);

    var tui2 = App.init(allocator);
    defer tui2.deinit();
    tui2.setAssistantMode(true);
    tui2.attachDelegationStore(&observer2);

    var client1: AttachClient = undefined;
    var client2: AttachClient = undefined;
    var clients_initialized = false;
    defer if (clients_initialized) {
        client1.deinit();
        client2.deinit();
    };

    var old_epoch: u64 = 0;

    {
        var runner1 = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
        defer runner1.deinit();

        const work_job = try runner1.store.createJob(.{
            .title = "Upgrade survival job",
            .goal = "Remain visible in Work rail after daemon upgrade",
            .next_action = "Wait for review",
            .isolation = .readonly,
        });
        defer work_job.deinit(allocator);

        var daemon_app1 = App.init(allocator);
        defer daemon_app1.deinit();
        daemon_app1.setAssistantMode(true);
        daemon_app1.attachDelegationStore(&runner1.store);
        try daemon_app1.setModelLabel("fake/v1");
        daemon_app1.setEffortLabel("medium");

        var session1 = chat_mod.Session.init(allocator);
        defer session1.deinit();

        var journal1 = try event_log_mod.SessionWriter.openLazyAt(allocator, io, tmp.dir, tmp.dir, .{
            .provider = "fake",
            .model = "fake/v1",
            .effort = "medium",
        });
        var journal1_closed = false;
        defer if (!journal1_closed) journal1.close();
        try session1.attachJournal(&daemon_app1, &journal1);

        try runner1.startControlSocketDeferred();
        defer runner1.stopControlSocket();

        var worker1 = turn_worker_mod.TurnWorker.init(allocator);
        defer worker1.deinit();

        var prov1 = ScriptedStreamProvider{
            .allocator = allocator,
            .io = io,
            .chunks_by_call = &.{&.{ "Turn persisted ", "safely." }},
        };
        var engine1 = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
            .runner = &runner1,
            .session = &session1,
            .worker = &worker1,
            .app = &daemon_app1,
            .provider = prov1.chatProvider(),
        });
        defer engine1.deinit();
        try engine1.attachToRunner();
        try runner1.bindControlSocket();

        const thread1 = try std.Thread.spawn(.{}, RunnerFn.run, .{&engine1});
        var thread1_joined = false;
        defer if (!thread1_joined) {
            engine1.requestStop();
            thread1.join();
        };

        client1 = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-1", &tui1, &observer1);
        client2 = try AttachClient.connectAndApply(allocator, io, sock_path, "surface-2", &tui2, &observer2);
        clients_initialized = true;
        client1.reconnect_initial_backoff_ms = 20;
        client1.reconnect_max_backoff_ms = 50;
        client2.reconnect_initial_backoff_ms = 20;
        client2.reconnect_max_backoff_ms = 50;
        old_epoch = client1.daemon_epoch;
        try std.testing.expect(old_epoch > 0);

        try client1.sendSubmit(&tui1, "Remember this turn");
        const TurnCtx = struct {
            c1: *AttachClient,
            c2: *AttachClient,
            a1: *App,
            a2: *App,
            fn check(c: *@This()) !bool {
                _ = try c.c1.pollEvents(c.a1);
                _ = try c.c2.pollEvents(c.a2);
                const has1 = for (c.a1.entries.items) |e| {
                    if (e.kind == .assistant_prose and std.mem.indexOf(u8, e.text, "Turn persisted safely.") != null) break true;
                } else false;
                const has2 = for (c.a2.entries.items) |e| {
                    if (e.kind == .assistant_prose and std.mem.indexOf(u8, e.text, "Turn persisted safely.") != null) break true;
                } else false;
                return has1 and has2 and !c.a1.isBusy() and !c.a2.isBusy();
            }
        };
        var tctx = TurnCtx{ .c1 = &client1, .c2 = &client2, .a1 = &tui1, .a2 = &tui2 };
        try waitUntil(io, 5_000, &tctx, TurnCtx.check);

        const IdleCtx = struct {
            eng: *daemon_engine_mod.DaemonEngine,
            fn check(c: *@This()) !bool {
                return !c.eng.foreground_busy.load(.acquire) and c.eng.pendingSubmitCount() == 0;
            }
        };
        var ictx = IdleCtx{ .eng = &engine1 };
        try waitUntil(io, 2_000, &ictx, IdleCtx.check);

        tui1.setComposerDraftAndCursor("keep my active draft intact", 15);
        try client1.flushDraftNow(&tui1);

        const up_resp = try control_socket_mod.sendRequest(allocator, io, sock_path, .{
            .op = "upgrade",
            .bin = fake_bin_path,
            .wait_idle_ms = 5_000,
        });
        defer allocator.free(up_resp);
        const up_parsed = try std.json.parseFromSlice(std.json.Value, allocator, up_resp, .{});
        defer up_parsed.deinit();
        try std.testing.expect(up_parsed.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("upgrade", up_parsed.value.object.get("op").?.string);

        thread1.join();
        thread1_joined = true;

        const handoff_bin = engine1.takeUpgradeBinary() orelse return error.ExpectedUpgradeBinary;
        defer allocator.free(handoff_bin);
        try std.testing.expectEqualStrings(fake_bin_path, handoff_bin);

        if (runner1.surfaceHub()) |hub1| {
            try hub1.publishDaemonRestarting("upgrade");
            hub1.flushSubscribers(100);
        }
        runner1.stopControlSocket();
        runner1.store.closeCleanly();
        journal1.close();
        journal1_closed = true;
        runner1.store.releaseSchedulerLock();
    }

    const ReconnectingCtx = struct {
        c1: *AttachClient,
        c2: *AttachClient,
        a1: *App,
        a2: *App,
        fn check(c: *@This()) !bool {
            _ = try c.c1.pollEvents(c.a1);
            _ = try c.c2.pollEvents(c.a2);
            return c.c1.isReconnecting() and c.c2.isReconnecting();
        }
    };
    var rctx = ReconnectingCtx{ .c1 = &client1, .c2 = &client2, .a1 = &tui1, .a2 = &tui2 };
    try waitUntil(io, 2_000, &rctx, ReconnectingCtx.check);
    try std.testing.expect(!tui1.isDisconnected());
    try std.testing.expect(!tui2.isDisconnected());
    try std.testing.expectEqualStrings("keep my active draft intact", tui1.composer.text());
    try std.testing.expectEqual(@as(usize, 15), tui1.composer.cursor);

    {
        var runner2 = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
        defer runner2.deinit();

        var daemon_app2 = App.init(allocator);
        defer daemon_app2.deinit();
        daemon_app2.setAssistantMode(true);
        daemon_app2.attachDelegationStore(&runner2.store);
        try daemon_app2.setModelLabel("fake/v2");
        daemon_app2.setEffortLabel("medium");

        var session2 = chat_mod.Session.init(allocator);
        defer session2.deinit();

        const fork = (try event_log_mod.loadLatestSessionFork(allocator, io, tmp.dir)) orelse return error.MissingForkAfterUpgrade;
        defer fork.deinit(allocator);

        var journal2 = try event_log_mod.SessionWriter.openLazyAt(allocator, io, tmp.dir, tmp.dir, .{
            .provider = "fake",
            .model = "fake/v2",
            .effort = "medium",
            .forked_from = fork.parent_session_id,
        });
        defer journal2.close();
        try session2.attachFork(&daemon_app2, fork);
        try session2.attachJournal(&daemon_app2, &journal2);

        try runner2.startControlSocketDeferred();
        defer runner2.stopControlSocket();

        var worker2 = turn_worker_mod.TurnWorker.init(allocator);
        defer worker2.deinit();

        var prov2 = ScriptedStreamProvider{
            .allocator = allocator,
            .io = io,
            .chunks_by_call = &.{&.{"Post-upgrade reply."}},
        };
        var engine2 = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
            .runner = &runner2,
            .session = &session2,
            .worker = &worker2,
            .app = &daemon_app2,
            .provider = prov2.chatProvider(),
        });
        defer engine2.deinit();
        try engine2.attachToRunner();
        try runner2.bindControlSocket();

        const thread2 = try std.Thread.spawn(.{}, RunnerFn.run, .{&engine2});
        defer {
            engine2.requestStop();
            thread2.join();
        }

        const ResyncCtx = struct {
            c1: *AttachClient,
            c2: *AttachClient,
            a1: *App,
            a2: *App,
            saw_upgraded1: bool = false,
            saw_upgraded2: bool = false,
            fn check(c: *@This()) !bool {
                const p1 = try c.c1.pollEvents(c.a1);
                const p2 = try c.c2.pollEvents(c.a2);
                if (p1.daemon_upgraded) c.saw_upgraded1 = true;
                if (p2.daemon_upgraded) c.saw_upgraded2 = true;
                return c.c1.connection_state == .connected and
                    c.c2.connection_state == .connected and
                    std.mem.eql(u8, c.a2.composer.text(), "keep my active draft intact");
            }
        };
        var sctx = ResyncCtx{ .c1 = &client1, .c2 = &client2, .a1 = &tui1, .a2 = &tui2 };
        try waitUntil(io, 5_000, &sctx, ResyncCtx.check);

        try std.testing.expect(sctx.saw_upgraded1);
        try std.testing.expect(sctx.saw_upgraded2);
        try std.testing.expect(client1.daemon_epoch != old_epoch);
        try std.testing.expectEqual(client1.daemon_epoch, client2.daemon_epoch);
        try std.testing.expect(!tui1.isReconnecting());
        try std.testing.expect(!tui1.isDisconnected());
        try std.testing.expect(!tui2.isReconnecting());
        try std.testing.expect(!tui2.isDisconnected());

        try std.testing.expectEqual(@as(usize, 1), countEntriesContaining(&tui1, .user_prose, "Remember this turn"));
        try std.testing.expectEqual(@as(usize, 1), countEntriesContaining(&tui1, .assistant_prose, "Turn persisted safely."));
        try std.testing.expectEqual(@as(usize, 1), countEntriesContaining(&tui2, .user_prose, "Remember this turn"));
        try std.testing.expectEqual(@as(usize, 1), countEntriesContaining(&tui2, .assistant_prose, "Turn persisted safely."));

        try std.testing.expectEqualStrings("keep my active draft intact", tui1.composer.text());
        try std.testing.expectEqual(@as(usize, 15), tui1.composer.cursor);
        try std.testing.expectEqualStrings("keep my active draft intact", tui2.composer.text());

        var proj1 = try observer1.workProjection();
        defer proj1.deinit();
        var found_job = false;
        for (proj1.entries) |job| {
            if (std.mem.eql(u8, job.title, "Upgrade survival job")) {
                found_job = true;
                break;
            }
        }
        try std.testing.expect(found_job);

        try client1.sendSubmit(&tui1, "Post-upgrade check");
        const PostTurnCtx = struct {
            c1: *AttachClient,
            c2: *AttachClient,
            a1: *App,
            a2: *App,
            fn check(c: *@This()) !bool {
                _ = try c.c1.pollEvents(c.a1);
                _ = try c.c2.pollEvents(c.a2);
                const has1 = for (c.a1.entries.items) |e| {
                    if (e.kind == .assistant_prose and std.mem.indexOf(u8, e.text, "Post-upgrade reply.") != null) break true;
                } else false;
                const has2 = for (c.a2.entries.items) |e| {
                    if (e.kind == .assistant_prose and std.mem.indexOf(u8, e.text, "Post-upgrade reply.") != null) break true;
                } else false;
                return has1 and has2;
            }
        };
        var pctx = PostTurnCtx{ .c1 = &client1, .c2 = &client2, .a1 = &tui1, .a2 = &tui2 };
        try waitUntil(io, 5_000, &pctx, PostTurnCtx.check);
    }
}

test "daemon upgrade waits for busy foreground turn to drain on idle and cancels cleanly on timeout without force" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fake_bin = try tmp.dir.createFile(io, "simplex-agent-next", .{ .permissions = .fromMode(0o755) });
    fake_bin.close(io);
    const fake_bin_path = try tmp.dir.realPathFileAlloc(io, "simplex-agent-next", allocator);
    defer allocator.free(fake_bin_path);

    const GatedProvider = struct {
        io: Io,
        started: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        const vtable = provider_mod.ChatProvider.VTable{
            .complete = complete,
        };

        fn chatProvider(self: *@This()) provider_mod.ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn complete(
            ptr: *anyopaque,
            alloc: Allocator,
            _: Io,
            request: provider_mod.ChatRequest,
        ) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.started.store(true, .release);
            while (!self.release.load(.acquire)) {
                self.io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
            if (request.stream_sink) |sink| _ = sink.emit("Finished active turn.");
            return .{
                .text = try alloc.dupe(u8, "Finished active turn."),
                .model = try alloc.dupe(u8, "fake/gated"),
            };
        }
    };

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    var daemon_app = App.init(allocator);
    defer daemon_app.deinit();
    daemon_app.setAssistantMode(true);
    daemon_app.attachDelegationStore(&runner.store);

    var session = chat_mod.Session.init(allocator);
    defer session.deinit();

    var worker = turn_worker_mod.TurnWorker.init(allocator);
    defer worker.deinit();

    var gated = GatedProvider{ .io = io };
    var engine = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &daemon_app,
        .provider = gated.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const RunnerFn = struct {
        fn run(eng: *daemon_engine_mod.DaemonEngine) void {
            eng.run() catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, RunnerFn.run, .{&engine});
    var joined = false;
    defer if (!joined) {
        gated.release.store(true, .release);
        engine.requestStop();
        thread.join();
    };

    const sock_path = runner.controlSocketPath().?;

    const submit_resp = try control_socket_mod.sendRequest(allocator, io, sock_path, .{
        .op = "submit",
        .text = "Long running work",
        .client_id = "test-client",
    });
    defer allocator.free(submit_resp);

    const StartedCtx = struct {
        p: *GatedProvider,
        eng: *daemon_engine_mod.DaemonEngine,
        fn check(c: *@This()) !bool {
            return c.p.started.load(.acquire) and c.eng.foreground_busy.load(.acquire);
        }
    };
    var stctx = StartedCtx{ .p = &gated, .eng = &engine };
    try waitUntil(io, 3_000, &stctx, StartedCtx.check);

    {
        const resp = try control_socket_mod.sendRequest(allocator, io, sock_path, .{
            .op = "upgrade",
            .bin = fake_bin_path,
            .wait_idle_ms = 120,
            .force = false,
        });
        defer allocator.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("draining", parsed.value.object.get("status").?.string);
        try std.testing.expect(!parsed.value.object.get("idle").?.bool);
        try std.testing.expect(parsed.value.object.get("foreground_busy").?.bool);
    }

    const CancelledCtx = struct {
        eng: *daemon_engine_mod.DaemonEngine,
        r: *runner_mod.AssistantRunner,
        fn check(c: *@This()) !bool {
            return !c.eng.upgrade_active_flag.load(.acquire) and !c.r.isDraining();
        }
    };
    var cctx = CancelledCtx{ .eng = &engine, .r = &runner };
    try waitUntil(io, 2_000, &cctx, CancelledCtx.check);
    try std.testing.expect(!engine.shouldStop());
    try std.testing.expect(engine.takeUpgradeBinary() == null);

    {
        const resp = try control_socket_mod.sendRequest(allocator, io, sock_path, .{
            .op = "upgrade",
            .bin = fake_bin_path,
            .wait_idle_ms = 5_000,
            .force = false,
        });
        defer allocator.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("draining", parsed.value.object.get("status").?.string);
    }
    try std.testing.expect(runner.isDraining());
    try std.testing.expect(!engine.shouldStop());

    gated.release.store(true, .release);
    thread.join();
    joined = true;

    const handoff_bin = engine.takeUpgradeBinary() orelse return error.ExpectedUpgradeBinaryAfterDrain;
    defer allocator.free(handoff_bin);
    try std.testing.expectEqualStrings(fake_bin_path, handoff_bin);
}

test "attach client fresh connect on 51-message session exposes message 1 and supports control_socket transcript_page" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log_mod.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "test",
        .model = "test-model",
    });
    defer writer.close();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const hub = runner.surfaceHub().?;
    var i: usize = 1;
    while (i <= 51) : (i += 1) {
        var text_buf: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "msg-{d}", .{i});
        if (i % 2 == 1) {
            _ = try writer.appendUserRequest(allocator, text, .prompt, &.{});
            _ = try hub.appendEntry("user", text);
        } else {
            _ = try writer.append(.{
                .model_reply = .{
                    .model = "test-model",
                    .kind = .answer,
                    .text = text,
                    .final = true,
                },
            });
            _ = try hub.appendEntry("assistant", text);
        }
    }

    var app = App.init(allocator);
    defer app.deinit();

    const sock_path = runner.controlSocketPath().?;
    var client = try AttachClient.connectAndApply(allocator, io, sock_path, "tui-51", &app, null);
    defer client.deinit();

    try std.testing.expectEqual(@as(usize, 51), app.entries.items.len);
    try std.testing.expectEqualStrings("msg-1", app.entries.items[0].text);
    try std.testing.expectEqualStrings("msg-51", app.entries.items[50].text);
    try std.testing.expect(!client.hasMoreHistory());
    try std.testing.expect(client.oldestCursor() != null);

    {
        const resp = try control_socket_mod.sendRequest(allocator, io, sock_path, .{
            .op = "transcript_page",
            .before = "3",
            .limit = 2,
        });
        defer allocator.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expect(obj.get("ok").?.bool);
        try std.testing.expectEqualStrings("transcript_page", obj.get("op").?.string);
        const entries = obj.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqualStrings("msg-1", entries[0].object.get("text").?.string);
        try std.testing.expectEqualStrings("msg-2", entries[1].object.get("text").?.string);
        try std.testing.expect(!obj.get("has_more").?.bool);
        try std.testing.expect(obj.get("oldest_cursor").? == .string);
    }

    {
        const resp = try control_socket_mod.sendRequest(allocator, io, sock_path, .{
            .op = "transcript_page",
            .before = "not-a-valid-cursor",
            .limit = 2,
        });
        defer allocator.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expect(!obj.get("ok").?.bool);
        try std.testing.expectEqualStrings("invalid_cursor", obj.get("error").?.string);
    }
}

test "attach client retains cursor on >256-message session and prepends older pages without jumping viewport" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log_mod.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "test",
        .model = "test-model",
    });
    defer writer.close();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const hub = runner.surfaceHub().?;
    const total_msgs: usize = 270;
    var i: usize = 1;
    while (i <= total_msgs) : (i += 1) {
        var text_buf: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "hist-{d}", .{i});
        if (i % 2 == 1) {
            _ = try writer.appendUserRequest(allocator, text, .prompt, &.{});
            _ = try hub.appendEntry("user", text);
        } else {
            _ = try writer.append(.{
                .model_reply = .{
                    .model = "test-model",
                    .kind = .answer,
                    .text = text,
                    .final = true,
                },
            });
            _ = try hub.appendEntry("assistant", text);
        }
    }

    var app = App.init(allocator);
    defer app.deinit();

    const sock_path = runner.controlSocketPath().?;
    var client = try AttachClient.connectAndApply(allocator, io, sock_path, "tui-270", &app, null);
    defer client.deinit();

    try std.testing.expectEqual(@as(usize, daemon_hub_mod.max_transcript_entries), app.entries.items.len);
    try std.testing.expectEqualStrings("hist-15", app.entries.items[0].text);
    try std.testing.expectEqualStrings("hist-270", app.entries.items[app.entries.items.len - 1].text);
    try std.testing.expect(client.hasMoreHistory());
    try std.testing.expect(client.oldestCursor() != null);

    app.last_window = .{ .rows = 24, .cols = 80 };
    try app.prepareLayout(80);
    const reader_top: usize = 12;
    app.scroll = .{ .manual = .{ .top = reader_top, .target = reader_top } };
    var before_entry_idx: ?usize = null;
    var scan_row = reader_top;
    while (scan_row < app.rendered_rows.items.len) : (scan_row += 1) {
        if (app.rendered_rows.items[scan_row].entry_index) |eidx| {
            before_entry_idx = eidx;
            break;
        }
    }
    const anchored_before_idx = before_entry_idx orelse return error.ExpectedAnchoredEntry;
    const anchored_text = try allocator.dupe(u8, app.entries.items[anchored_before_idx].text);
    defer allocator.free(anchored_text);

    try std.testing.expect(try client.loadOlderHistoryPage(&app, 10));
    try std.testing.expectEqual(@as(usize, 266), app.entries.items.len);
    try std.testing.expectEqualStrings("hist-5", app.entries.items[0].text);
    try std.testing.expectEqualStrings("hist-14", app.entries.items[9].text);
    try std.testing.expectEqualStrings("hist-15", app.entries.items[10].text);
    try std.testing.expect(client.hasMoreHistory());

    try app.prepareLayout(80);
    const after_top = switch (app.scroll) {
        .manual => |m| m.top,
        else => return error.ExpectedManualScrollAfterPrepend,
    };
    try std.testing.expect(after_top > reader_top);
    var after_entry_idx: ?usize = null;
    var after_scan = after_top;
    while (after_scan < app.rendered_rows.items.len) : (after_scan += 1) {
        if (app.rendered_rows.items[after_scan].entry_index) |eidx| {
            after_entry_idx = eidx;
            break;
        }
    }
    const anchored_after_idx = after_entry_idx orelse return error.ExpectedAnchoredEntryAfterPrepend;
    try std.testing.expectEqualStrings(anchored_text, app.entries.items[anchored_after_idx].text);

    app.scroll = .{ .manual = .{ .top = 0, .target = 0 } };
    var waited: usize = 0;
    while (waited < 200 and app.entries.items.len < total_msgs) : (waited += 1) {
        _ = try client.pollEvents(&app);
        if (app.entries.items.len < total_msgs) io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    try std.testing.expectEqual(total_msgs, app.entries.items.len);
    try std.testing.expectEqualStrings("hist-1", app.entries.items[0].text);
    try std.testing.expectEqualStrings("hist-270", app.entries.items[total_msgs - 1].text);
    try std.testing.expect(!client.hasMoreHistory());
}
