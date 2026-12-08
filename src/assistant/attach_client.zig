const std = @import("std");
const app_mod = @import("../tui/app.zig");
const chat_mod = @import("../agent/chat.zig");
const control_socket_mod = @import("control_socket.zig");
const daemon_engine_mod = @import("daemon_engine.zig");
const daemon_hub_mod = @import("daemon_hub.zig");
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

pub const PollResult = struct {
    dirty: bool = false,
    disconnected: bool = false,
    work_updated: bool = false,
};

pub const SpawnDaemonOptions = struct {
    executable: []const u8,
    assistant_dir_path: []const u8,
    environ_map: *const std.process.Environ.Map,
    max_workers: ?usize = null,
    model_arg: ?[]const u8 = null,
    effort_arg: ?[]const u8 = null,
    region_arg: ?[]const u8 = null,
    wait_timeout_ms: i64 = default_spawn_wait_ms,
};

pub const AttachClient = struct {
    allocator: Allocator,
    io: Io,
    socket_path: []u8,
    client_id: []u8,
    sub: Subscription,
    connected: bool = true,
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
    observer_store: ?*store_mod.Store = null,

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
    }

    pub fn wakeFd(self: *const AttachClient) ?std.posix.fd_t {
        if (!self.connected) return null;
        return self.sub.socketFd();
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
        if (!self.connected or app.composer.paste_active) return;
        if (app.composer.revision == self.last_synced_composer_rev) return;
        self.last_synced_composer_rev = app.composer.revision;
        if (!self.draft_dirty) {
            self.draft_dirty = true;
            self.draft_dirty_since_ms = now_ms;
        }
    }

    pub fn nextDraftFlushTimeoutMs(self: *const AttachClient, now_ms: i64) ?i32 {
        if (!self.connected or !self.draft_dirty) return null;
        const elapsed = now_ms - self.draft_dirty_since_ms;
        if (elapsed >= self.draft_debounce_ms) return 1;
        return @intCast(@max(@as(i64, 1), self.draft_debounce_ms - elapsed));
    }

    pub fn flushDraftIfDue(self: *AttachClient, app: *const App, now_ms: i64) !void {
        if (!self.connected or !self.draft_dirty) return;
        if (now_ms - self.draft_dirty_since_ms < self.draft_debounce_ms) return;
        try self.flushDraftNow(app);
    }

    pub fn flushDraftNow(self: *AttachClient, app: *const App) !void {
        if (!self.connected) return;
        self.draft_dirty = false;
        self.last_synced_composer_rev = app.composer.revision;

        const text = app.composer.text();
        const cursor = app.composer.cursor;
        if (cursor == self.last_sent_cursor and std.mem.eql(u8, text, self.last_sent_text.items)) {
            return;
        }

        self.sub.sendCommand(.{
            .op = "draft_update",
            .text = text,
            .cursor = cursor,
            .client_id = self.client_id,
        }) catch {
            self.connected = false;
            return;
        };

        self.last_sent_text.clearRetainingCapacity();
        try self.last_sent_text.appendSlice(self.allocator, text);
        self.last_sent_cursor = cursor;
    }

    pub fn sendSubmit(self: *AttachClient, app: *App, text: []const u8) !void {
        if (!self.connected) return error.AssistantUnavailable;
        app.clearPending();
        self.last_synced_composer_rev = app.composer.revision;
        self.draft_dirty = false;
        self.last_sent_text.clearRetainingCapacity();
        self.last_sent_cursor = 0;

        self.sub.sendCommand(.{
            .op = "submit",
            .text = text,
            .client_id = self.client_id,
        }) catch |err| {
            self.connected = false;
            return err;
        };
    }

    pub fn isLocalDeepenOrigin(self: *const AttachClient) bool {
        return self.deepen_origin_is_self;
    }

    pub fn sendCancelTurn(self: *AttachClient) !void {
        if (!self.connected) return;
        self.sub.sendCommand(.{
            .op = "cancel_turn",
            .client_id = self.client_id,
        }) catch {
            self.connected = false;
        };
    }

    pub fn sendDeepenStart(self: *AttachClient, app: *App, draft: []const u8) !void {
        if (!self.connected) return error.AssistantUnavailable;
        if (draft.len > daemon_hub_mod.max_draft_bytes) return error.DraftTooLong;
        if (!std.mem.eql(u8, app.composer.text(), draft)) {
            app.setComposerDraftAndCursor(draft, draft.len);
        }
        self.last_synced_composer_rev = app.composer.revision;
        self.draft_dirty = false;
        self.last_sent_text.clearRetainingCapacity();
        try self.last_sent_text.appendSlice(self.allocator, app.composer.text());
        self.last_sent_cursor = app.composer.cursor;

        self.sub.sendCommand(.{
            .op = "deepen_start",
            .text = draft,
            .base_rev = self.draft_rev,
            .client_id = self.client_id,
        }) catch |err| {
            self.connected = false;
            return err;
        };
        self.deepen_origin_is_self = true;
        app.beginDeepen(std.Io.Clock.awake.now(self.io).toMilliseconds());
    }

    pub fn sendDeepenCancel(self: *AttachClient) !void {
        if (!self.connected) return;
        self.sub.sendCommand(.{
            .op = "deepen_cancel",
            .client_id = self.client_id,
        }) catch {
            self.connected = false;
        };
    }

    pub fn sendDeepenUndo(self: *AttachClient) !void {
        if (!self.connected) return;
        self.sub.sendCommand(.{
            .op = "deepen_undo",
            .base_rev = self.draft_rev,
            .client_id = self.client_id,
        }) catch {
            self.connected = false;
        };
    }

    pub fn sendShutdown(self: *AttachClient) !void {
        const resp = try control_socket_mod.sendRequest(self.allocator, self.io, self.socket_path, .{
            .op = "shutdown",
        });
        self.allocator.free(resp);
    }

    pub fn pollEvents(self: *AttachClient, app: *App) !PollResult {
        var result = PollResult{};
        if (!self.connected) {
            result.disconnected = true;
            return result;
        }
        while (true) {
            const line_opt = self.sub.tryReadEvent() catch {
                self.connected = false;
                result.disconnected = true;
                return result;
            };
            const line = line_opt orelse break;
            defer self.allocator.free(line);
            if (line.len == 0) continue;
            const step = try self.applyEventLine(app, line);
            result.dirty = result.dirty or step.dirty;
            result.work_updated = result.work_updated or step.work_updated;
        }
        return result;
    }

    fn applyEventLine(self: *AttachClient, app: *App, line: []const u8) !PollResult {
        var result = PollResult{};
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return result;
        defer parsed.deinit();
        if (parsed.value != .object) return result;
        const obj = parsed.value.object;
        const event_type = getStr(obj, "type") orelse return result;
        if (getInt(obj, "seq")) |seq_i| {
            if (seq_i >= 0) self.last_seq = @intCast(seq_i);
        }

        if (std.mem.eql(u8, event_type, "snapshot")) {
            try self.applySnapshot(app, obj);
            result.dirty = true;
            result.work_updated = true;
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
        } else if (std.mem.eql(u8, event_type, "entries_clear")) {
            self.resetStreamingState();
            self.hub_entry_map.clearRetainingCapacity();
            app.clearTranscript();
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "stream_delta")) {
            try self.applyStreamDelta(app, obj);
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "turn_state")) {
            try self.applyTurnState(app, obj);
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "work_update")) {
            self.refreshObserverStore(app);
            result.dirty = true;
            result.work_updated = true;
        } else if (std.mem.eql(u8, event_type, "draft_update")) {
            if (try self.applyDraftUpdate(app, obj, false)) {
                result.dirty = true;
            }
        } else if (std.mem.eql(u8, event_type, "deepen_state")) {
            try self.applyDeepenState(app, obj);
            result.dirty = true;
        } else if (std.mem.eql(u8, event_type, "notice")) {
            if (getStr(obj, "text")) |text| {
                try app.appendNotice(text);
                result.dirty = true;
            }
        }
        return result;
    }

    fn applySnapshot(self: *AttachClient, app: *App, obj: std.json.ObjectMap) !void {
        if (obj.get("daemon")) |dv| {
            if (dv == .object) {
                if (getInt(dv.object, "pid")) |pid| self.daemon_pid = pid;
                if (getInt(dv.object, "epoch")) |ep| {
                    if (ep >= 0) self.daemon_epoch = @intCast(ep);
                }
            }
        }

        self.resetStreamingState();
        self.hub_entry_map.clearRetainingCapacity();
        app.clearTranscript();

        if (getStr(obj, "model")) |model| try app.setModelLabel(model);
        if (getStr(obj, "effort")) |effort| app.setEffortLabel(effort);

        if (obj.get("entries")) |ev| {
            if (ev == .array) {
                for (ev.array.items) |item| {
                    if (item == .object) {
                        try self.applyEntryAppend(app, item.object);
                    }
                }
            }
        }

        if (obj.get("turn")) |tv| {
            if (tv == .object) {
                const turn_obj = tv.object;
                const busy = getBool(turn_obj, "busy") orelse false;
                const phase = getStr(turn_obj, "phase") orelse "idle";
                if (getStr(turn_obj, "streaming_reasoning")) |sr| {
                    if (sr.len > 0) {
                        try self.reasoning_buf.appendSlice(self.allocator, sr);
                        self.reasoning_entry_index = try app.upsertStreamingReasoning(null, self.reasoning_buf.items);
                    }
                }
                if (getStr(turn_obj, "streaming_text")) |st| {
                    if (st.len > 0) {
                        try self.streaming_buf.appendSlice(self.allocator, st);
                        self.streaming_entry_index = try app.upsertStreamingAssistant(null, self.streaming_buf.items);
                    }
                }
                app.setBusy(busy);
                if (busy) {
                    app.setBusyPhase(if (std.mem.eql(u8, phase, "thinking")) .thinking else .working);
                }
            }
        }

        if (obj.get("draft")) |dv| {
            if (dv == .object) {
                _ = try self.applyDraftUpdate(app, dv.object, true);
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

        self.refreshObserverStore(app);
    }

    fn applyEntryAppend(self: *AttachClient, app: *App, entry_obj: std.json.ObjectMap) !void {
        const role = getStr(entry_obj, "role") orelse return;
        const text = getStr(entry_obj, "text") orelse "";
        const hub_id: ?u64 = if (getInt(entry_obj, "id")) |id_i| (if (id_i >= 0) @intCast(id_i) else null) else null;
        if (hub_id) |id| {
            if (self.hub_entry_map.contains(id)) return;
        }

        if (std.mem.eql(u8, role, "user")) {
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

    fn applyDraftUpdate(self: *AttachClient, app: *App, obj: std.json.ObjectMap, is_snapshot: bool) !bool {
        const text = getStr(obj, "text") orelse "";
        const cursor: usize = if (getInt(obj, "cursor")) |c| (if (c >= 0) @intCast(c) else text.len) else text.len;
        const rev: u64 = if (getInt(obj, "rev")) |r| (if (r >= 0) @intCast(r) else 0) else 0;
        const origin = getStr(obj, "origin_client_id") orelse "";

        if (rev > self.draft_rev) self.draft_rev = rev;

        if (!is_snapshot and origin.len > 0 and std.mem.eql(u8, origin, self.client_id)) {
            return false;
        }

        const clamped_cursor = @min(cursor, text.len);
        const has_unsent_local = !is_snapshot and (self.draft_dirty or app.composer.revision != self.last_synced_composer_rev);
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

        const already_same = clamped_cursor == app.composer.cursor and std.mem.eql(u8, text, app.composer.text());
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
