const std = @import("std");
const stdio_rpc = @import("../stdio_rpc.zig");
const WakePipe = @import("../tui/wake_pipe.zig").WakePipe;

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_transcript_entries: usize = 256;
pub const max_streaming_text_bytes: usize = 256 * 1024;
pub const max_streaming_reasoning_bytes: usize = 64 * 1024;
pub const max_draft_bytes: usize = 64 * 1024;
pub const max_client_id_bytes: usize = 128;
pub const max_subscribers: usize = 64;
pub const max_subscriber_queue_messages: usize = 256;
pub const max_subscriber_queue_bytes: usize = 2 * 1024 * 1024;
pub const max_inbound_line_bytes: usize = 256 * 1024;

pub const StreamChannel = enum {
    text,
    reasoning,
};

pub const DaemonInfo = struct {
    pid: i64,
    epoch: u64,
};

pub const Callbacks = struct {
    ctx: ?*anyopaque = null,
    on_submit: ?*const fn (ctx: *anyopaque, prompt: []const u8, client_id: []const u8) bool = null,
    on_cancel_turn: ?*const fn (ctx: *anyopaque, client_id: []const u8) bool = null,
    on_shutdown: ?*const fn (ctx: *anyopaque) void = null,
};

pub const InlineHandler = struct {
    ctx: *anyopaque,
    on_line: *const fn (ctx: *anyopaque, subscriber_id: u64, client_id: []const u8, line: []const u8) void,
};

pub const ToolCardSnapshot = struct {
    tool_name: []u8,
    reasoning: []u8,
    command: []u8,
    output: []u8,
    state: []u8,
    exit_code: ?i32 = null,
    started_at_ms: i64 = 0,
    elapsed_ms: u64 = 0,
    depth: u8 = 0,

    pub fn clone(self: ToolCardSnapshot, allocator: Allocator) Allocator.Error!ToolCardSnapshot {
        const tool_name = try allocator.dupe(u8, self.tool_name);
        errdefer allocator.free(tool_name);
        const reasoning = try allocator.dupe(u8, self.reasoning);
        errdefer allocator.free(reasoning);
        const command = try allocator.dupe(u8, self.command);
        errdefer allocator.free(command);
        const output = try allocator.dupe(u8, self.output);
        errdefer allocator.free(output);
        const state = try allocator.dupe(u8, self.state);
        return .{
            .tool_name = tool_name,
            .reasoning = reasoning,
            .command = command,
            .output = output,
            .state = state,
            .exit_code = self.exit_code,
            .started_at_ms = self.started_at_ms,
            .elapsed_ms = self.elapsed_ms,
            .depth = self.depth,
        };
    }

    pub fn deinit(self: ToolCardSnapshot, allocator: Allocator) void {
        allocator.free(self.tool_name);
        allocator.free(self.reasoning);
        allocator.free(self.command);
        allocator.free(self.output);
        allocator.free(self.state);
    }
};

pub const ToolCardView = struct {
    tool_name: []const u8,
    reasoning: []const u8,
    command: []const u8,
    output: []const u8,
    state: []const u8,
    exit_code: ?i32 = null,
    started_at_ms: i64 = 0,
    elapsed_ms: u64 = 0,
    depth: u8 = 0,

    pub fn fromSnapshot(card: ToolCardSnapshot) ToolCardView {
        return .{
            .tool_name = card.tool_name,
            .reasoning = card.reasoning,
            .command = card.command,
            .output = card.output,
            .state = card.state,
            .exit_code = card.exit_code,
            .started_at_ms = card.started_at_ms,
            .elapsed_ms = card.elapsed_ms,
            .depth = card.depth,
        };
    }
};

pub const TranscriptEntry = struct {
    id: u64,
    role: []u8,
    text: []u8,
    ts_ms: i64,
    delegation_id: ?[]u8 = null,
    tool_card: ?ToolCardSnapshot = null,

    pub fn deinit(self: TranscriptEntry, allocator: Allocator) void {
        allocator.free(self.role);
        allocator.free(self.text);
        if (self.delegation_id) |id| allocator.free(id);
        if (self.tool_card) |card| card.deinit(allocator);
    }
};

pub const DraftState = struct {
    text: []u8,
    cursor: usize = 0,
    rev: u64 = 0,
    origin_client_id: []u8,

    pub fn deinit(self: DraftState, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.origin_client_id);
    }
};

pub const DraftUpdateResult = struct {
    accepted: bool,
    seq: u64,
    rev: u64,
    cursor: usize,
    text: []u8,
    origin_client_id: []u8,

    pub fn deinit(self: DraftUpdateResult, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.origin_client_id);
    }
};

pub const SubmitResult = struct {
    accepted: bool,
    seq: u64,
    draft_rev: u64,
    entry_id: u64,
};

pub const CancelTurnResult = struct {
    cancelled: bool,
    busy: bool,
    seq: u64,
};

const OutboundChunk = struct {
    bytes: []u8,
    offset: usize = 0,
};

const InboundCommand = struct {
    subscriber_id: u64,
    client_id: []u8,
    line: []u8,

    fn deinit(self: InboundCommand, allocator: Allocator) void {
        allocator.free(self.client_id);
        allocator.free(self.line);
    }
};

const Subscriber = struct {
    id: u64,
    fd: std.posix.fd_t,
    client_id: []u8,
    queue: std.ArrayList(OutboundChunk) = .empty,
    queue_head: usize = 0,
    queued_bytes: usize = 0,
    inbound: std.ArrayList(u8) = .empty,
    evicted: bool = false,

    fn queuedCount(self: *const Subscriber) usize {
        return self.queue.items.len - self.queue_head;
    }

    fn hasPendingWrite(self: *const Subscriber) bool {
        return !self.evicted and self.queue_head < self.queue.items.len;
    }

    fn enqueue(self: *Subscriber, allocator: Allocator, line: []const u8) bool {
        if (self.evicted) return false;
        if (self.queuedCount() >= max_subscriber_queue_messages or
            self.queued_bytes + line.len > max_subscriber_queue_bytes)
        {
            self.evicted = true;
            return false;
        }
        const copy = allocator.dupe(u8, line) catch {
            self.evicted = true;
            return false;
        };
        self.queue.append(allocator, .{ .bytes = copy, .offset = 0 }) catch {
            allocator.free(copy);
            self.evicted = true;
            return false;
        };
        self.queued_bytes += copy.len;
        return true;
    }

    fn compactQueueIfNeeded(self: *Subscriber) void {
        if (self.queue_head == 0) return;
        if (self.queue_head >= self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.queue_head = 0;
            return;
        }
        if (self.queue_head >= 32 and self.queue_head * 2 >= self.queue.items.len) {
            const remaining = self.queue.items.len - self.queue_head;
            std.mem.copyForwards(
                OutboundChunk,
                self.queue.items[0..remaining],
                self.queue.items[self.queue_head..],
            );
            self.queue.items.len = remaining;
            self.queue_head = 0;
        }
    }

    fn flushNonBlocking(self: *Subscriber, allocator: Allocator) void {
        while (!self.evicted and self.queue_head < self.queue.items.len) {
            const chunk = &self.queue.items[self.queue_head];
            const remaining = chunk.bytes[chunk.offset..];
            const flags = std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT;
            const rc = std.c.send(self.fd, remaining.ptr, remaining.len, flags);
            if (rc > 0) {
                const written: usize = @intCast(rc);
                chunk.offset += written;
                self.queued_bytes -= written;
                if (chunk.offset >= chunk.bytes.len) {
                    allocator.free(chunk.bytes);
                    self.queue_head += 1;
                    self.compactQueueIfNeeded();
                }
                continue;
            }
            if (rc == 0) {
                self.evicted = true;
                return;
            }
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => return,
                else => {
                    self.evicted = true;
                    return;
                },
            }
        }
    }

    fn extractInboundLines(self: *Subscriber, allocator: Allocator, out: *std.ArrayList(InboundCommand)) void {
        while (std.mem.indexOfScalar(u8, self.inbound.items, '\n')) |nl| {
            const trimmed = std.mem.trim(u8, self.inbound.items[0..nl], " \t\r\n");
            const remaining = self.inbound.items.len - (nl + 1);
            if (trimmed.len > 0) {
                const line_copy = allocator.dupe(u8, trimmed) catch {
                    self.evicted = true;
                    return;
                };
                const client_copy = allocator.dupe(u8, self.client_id) catch {
                    allocator.free(line_copy);
                    self.evicted = true;
                    return;
                };
                out.append(allocator, .{
                    .subscriber_id = self.id,
                    .client_id = client_copy,
                    .line = line_copy,
                }) catch {
                    allocator.free(line_copy);
                    allocator.free(client_copy);
                    self.evicted = true;
                    return;
                };
            }
            if (remaining > 0) {
                std.mem.copyForwards(u8, self.inbound.items[0..remaining], self.inbound.items[nl + 1 ..]);
            }
            self.inbound.items.len = remaining;
        }
        if (self.inbound.items.len > max_inbound_line_bytes) {
            self.evicted = true;
        }
    }

    fn readNonBlocking(self: *Subscriber, allocator: Allocator, out: *std.ArrayList(InboundCommand)) void {
        var tmp: [4096]u8 = undefined;
        while (!self.evicted) {
            const n = std.posix.read(self.fd, &tmp) catch |err| switch (err) {
                error.WouldBlock => break,
                else => {
                    self.evicted = true;
                    return;
                },
            };
            if (n == 0) {
                self.evicted = true;
                return;
            }
            if (self.inbound.items.len + n > max_inbound_line_bytes * 2) {
                self.evicted = true;
                return;
            }
            self.inbound.appendSlice(allocator, tmp[0..n]) catch {
                self.evicted = true;
                return;
            };
            self.extractInboundLines(allocator, out);
        }
    }

    fn deinit(self: *Subscriber, allocator: Allocator) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        for (self.queue.items[self.queue_head..]) |chunk| {
            allocator.free(chunk.bytes);
        }
        self.queue.deinit(allocator);
        self.inbound.deinit(allocator);
        allocator.free(self.client_id);
    }
};

const TrackedFd = struct {
    sub_id: u64,
    pfd_index: usize,
};

pub const SurfaceHub = struct {
    allocator: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    wake: WakePipe,
    stopping: std.atomic.Value(bool) = .init(false),
    pump_thread: ?std.Thread = null,
    daemon_pid: i64,
    daemon_epoch: u64,
    assistant_dir_path: []u8,
    model_label: []u8,
    effort_label: []u8,
    seq: u64 = 0,
    next_entry_id: u64 = 1,
    next_subscriber_id: u64 = 1,
    entries: std.ArrayList(TranscriptEntry) = .empty,
    turn_busy: bool = false,
    turn_phase: []u8,
    streaming_text: std.ArrayList(u8) = .empty,
    streaming_reasoning: std.ArrayList(u8) = .empty,
    draft: DraftState,
    subscribers: std.ArrayList(Subscriber) = .empty,
    callbacks: Callbacks = .{},
    inline_handler: ?InlineHandler = null,

    pub fn start(allocator: Allocator, io: Io, assistant_dir_path: []const u8) !*SurfaceHub {
        const self = try allocator.create(SurfaceHub);
        errdefer allocator.destroy(self);

        const dir_copy = try allocator.dupe(u8, assistant_dir_path);
        errdefer allocator.free(dir_copy);
        const model_copy = try allocator.dupe(u8, "default");
        errdefer allocator.free(model_copy);
        const effort_copy = try allocator.dupe(u8, "medium");
        errdefer allocator.free(effort_copy);
        const phase_copy = try allocator.dupe(u8, "idle");
        errdefer allocator.free(phase_copy);
        const draft_text = try allocator.dupe(u8, "");
        errdefer allocator.free(draft_text);
        const draft_origin = try allocator.dupe(u8, "");
        errdefer allocator.free(draft_origin);

        const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
        const epoch: u64 = if (now_ms > 0) @intCast(now_ms) else 1;

        self.* = .{
            .allocator = allocator,
            .io = io,
            .wake = WakePipe.init(),
            .daemon_pid = @intCast(std.c.getpid()),
            .daemon_epoch = epoch,
            .assistant_dir_path = dir_copy,
            .model_label = model_copy,
            .effort_label = effort_copy,
            .turn_phase = phase_copy,
            .draft = .{
                .text = draft_text,
                .cursor = 0,
                .rev = 0,
                .origin_client_id = draft_origin,
            },
        };
        errdefer self.wake.deinit();

        self.pump_thread = try std.Thread.spawn(.{}, pumpLoop, .{self});
        return self;
    }

    pub fn stop(self: *SurfaceHub) void {
        self.stopping.store(true, .release);
        self.wake.notify();
        if (self.pump_thread) |t| {
            t.join();
            self.pump_thread = null;
        }
        self.wake.deinit();

        const allocator = self.allocator;
        for (self.subscribers.items) |*sub| sub.deinit(allocator);
        self.subscribers.deinit(allocator);
        for (self.entries.items) |entry| entry.deinit(allocator);
        self.entries.deinit(allocator);
        self.streaming_text.deinit(allocator);
        self.streaming_reasoning.deinit(allocator);
        self.draft.deinit(allocator);
        allocator.free(self.assistant_dir_path);
        allocator.free(self.model_label);
        allocator.free(self.effort_label);
        allocator.free(self.turn_phase);
        allocator.destroy(self);
    }

    pub fn daemonInfo(self: *const SurfaceHub) DaemonInfo {
        return .{
            .pid = self.daemon_pid,
            .epoch = self.daemon_epoch,
        };
    }

    pub fn setCallbacks(self: *SurfaceHub, callbacks: Callbacks) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.callbacks = callbacks;
    }

    pub fn setInlineHandler(self: *SurfaceHub, handler: ?InlineHandler) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.inline_handler = handler;
    }

    pub fn setMetadata(self: *SurfaceHub, model_label: []const u8, effort_label: []const u8) Allocator.Error!void {
        const model_copy = try self.allocator.dupe(u8, model_label);
        errdefer self.allocator.free(model_copy);
        const effort_copy = try self.allocator.dupe(u8, effort_label);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.allocator.free(self.model_label);
        self.allocator.free(self.effort_label);
        self.model_label = model_copy;
        self.effort_label = effort_copy;
    }

    pub fn subscriberCount(self: *SurfaceHub) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var active: usize = 0;
        for (self.subscribers.items) |sub| {
            if (!sub.evicted) active += 1;
        }
        return active;
    }

    pub fn evictSubscriber(self: *SurfaceHub, subscriber_id: u64) void {
        self.mutex.lockUncancelable(self.io);
        for (self.subscribers.items) |*sub| {
            if (sub.id == subscriber_id) {
                sub.evicted = true;
                break;
            }
        }
        self.mutex.unlock(self.io);
        self.wake.notify();
    }

    pub fn addSubscriber(
        self: *SurfaceHub,
        fd: std.posix.fd_t,
        client_id: ?[]const u8,
        work_raw_json: []const u8,
        scheduler_owner: bool,
        initial_inbound: []const u8,
    ) (Allocator.Error || error{TooManySubscribers})!u64 {
        self.mutex.lockUncancelable(self.io);
        var unlocked = false;
        errdefer if (!unlocked) self.mutex.unlock(self.io);

        var active_count: usize = 0;
        for (self.subscribers.items) |sub| {
            if (!sub.evicted) active_count += 1;
        }
        if (active_count >= max_subscribers) return error.TooManySubscribers;

        const sub_id = self.next_subscriber_id;
        self.next_subscriber_id += 1;

        const effective_client_id = if (client_id) |cid|
            if (cid.len > 0) try self.allocator.dupe(u8, cid) else try std.fmt.allocPrint(self.allocator, "surface-{d}", .{sub_id})
        else
            try std.fmt.allocPrint(self.allocator, "surface-{d}", .{sub_id});
        errdefer self.allocator.free(effective_client_id);

        const snapshot_line = try self.encodeSnapshotLocked(work_raw_json, scheduler_owner);
        defer self.allocator.free(snapshot_line);

        var sub = Subscriber{
            .id = sub_id,
            .fd = fd,
            .client_id = effective_client_id,
        };
        errdefer {
            sub.fd = -1;
            sub.deinit(self.allocator);
        }

        if (!sub.enqueue(self.allocator, snapshot_line)) return error.OutOfMemory;
        if (initial_inbound.len > 0) {
            try sub.inbound.appendSlice(self.allocator, initial_inbound);
        }

        try self.subscribers.append(self.allocator, sub);
        self.mutex.unlock(self.io);
        unlocked = true;

        self.wake.notify();
        return sub_id;
    }

    pub fn updateDraft(
        self: *SurfaceHub,
        text: []const u8,
        cursor_opt: ?usize,
        base_rev: ?u64,
        client_id: []const u8,
    ) Allocator.Error!DraftUpdateResult {
        self.mutex.lockUncancelable(self.io);
        var should_wake = false;
        const result: DraftUpdateResult = blk: {
            defer self.mutex.unlock(self.io);
            if (base_rev) |expected| {
                if (expected < self.draft.rev) {
                    const cur_text = try self.allocator.dupe(u8, self.draft.text);
                    errdefer self.allocator.free(cur_text);
                    const cur_origin = try self.allocator.dupe(u8, self.draft.origin_client_id);
                    break :blk .{
                        .accepted = false,
                        .seq = self.seq,
                        .rev = self.draft.rev,
                        .cursor = self.draft.cursor,
                        .text = cur_text,
                        .origin_client_id = cur_origin,
                    };
                }
            }

            const cursor = @min(cursor_opt orelse text.len, text.len);
            const next_rev = self.draft.rev + 1;
            const next_seq = self.seq + 1;

            const new_text = try self.allocator.dupe(u8, text);
            errdefer self.allocator.free(new_text);
            const new_origin = try self.allocator.dupe(u8, client_id);
            errdefer self.allocator.free(new_origin);
            const res_text = try self.allocator.dupe(u8, text);
            errdefer self.allocator.free(res_text);
            const res_origin = try self.allocator.dupe(u8, client_id);
            errdefer self.allocator.free(res_origin);

            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "draft_update",
                .seq = next_seq,
                .text = text,
                .cursor = cursor,
                .rev = next_rev,
                .origin_client_id = client_id,
            });
            defer self.allocator.free(event_line);

            self.allocator.free(self.draft.text);
            self.allocator.free(self.draft.origin_client_id);
            self.draft.text = new_text;
            self.draft.cursor = cursor;
            self.draft.rev = next_rev;
            self.draft.origin_client_id = new_origin;
            self.seq = next_seq;
            self.broadcastLocked(event_line);
            should_wake = true;

            break :blk .{
                .accepted = true,
                .seq = next_seq,
                .rev = next_rev,
                .cursor = cursor,
                .text = res_text,
                .origin_client_id = res_origin,
            };
        };
        if (should_wake) self.wake.notify();
        return result;
    }

    pub fn submit(self: *SurfaceHub, text: []const u8, client_id: []const u8) Allocator.Error!SubmitResult {
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();

        self.mutex.lockUncancelable(self.io);
        var cb: Callbacks = .{};
        const result: SubmitResult = blk: {
            defer self.mutex.unlock(self.io);

            const empty_draft = try self.allocator.dupe(u8, "");
            errdefer self.allocator.free(empty_draft);
            const draft_origin = try self.allocator.dupe(u8, client_id);
            errdefer self.allocator.free(draft_origin);
            const entry_role = try self.allocator.dupe(u8, "user");
            errdefer self.allocator.free(entry_role);
            const entry_text = try self.allocator.dupe(u8, text);
            errdefer self.allocator.free(entry_text);

            const next_draft_rev = self.draft.rev + 1;
            const draft_seq = self.seq + 1;
            const entry_seq = self.seq + 2;
            const entry_id = self.next_entry_id;

            const draft_event = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "draft_update",
                .seq = draft_seq,
                .text = "",
                .cursor = @as(usize, 0),
                .rev = next_draft_rev,
                .origin_client_id = client_id,
            });
            defer self.allocator.free(draft_event);

            const entry_event = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "entry_append",
                .seq = entry_seq,
                .entry = .{
                    .id = entry_id,
                    .role = "user",
                    .text = text,
                    .ts_ms = now_ms,
                },
            });
            defer self.allocator.free(entry_event);

            try self.entries.ensureUnusedCapacity(self.allocator, 1);

            self.allocator.free(self.draft.text);
            self.allocator.free(self.draft.origin_client_id);
            self.draft.text = empty_draft;
            self.draft.cursor = 0;
            self.draft.rev = next_draft_rev;
            self.draft.origin_client_id = draft_origin;

            self.next_entry_id += 1;
            self.entries.appendAssumeCapacity(.{
                .id = entry_id,
                .role = entry_role,
                .text = entry_text,
                .ts_ms = now_ms,
            });
            self.trimEntriesLocked();

            self.seq = entry_seq;
            self.broadcastLocked(draft_event);
            self.broadcastLocked(entry_event);
            cb = self.callbacks;

            break :blk .{
                .accepted = true,
                .seq = entry_seq,
                .draft_rev = next_draft_rev,
                .entry_id = entry_id,
            };
        };

        self.wake.notify();
        if (cb.on_submit) |on_submit| {
            if (cb.ctx) |ctx| {
                _ = on_submit(ctx, text, client_id);
            }
        }
        return result;
    }

    pub fn appendEntry(self: *SurfaceHub, role: []const u8, text: []const u8) Allocator.Error!u64 {
        return self.appendEntryWithDelegation(role, text, null);
    }

    pub fn appendEntryWithDelegation(
        self: *SurfaceHub,
        role: []const u8,
        text: []const u8,
        delegation_id: ?[]const u8,
    ) Allocator.Error!u64 {
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();

        self.mutex.lockUncancelable(self.io);
        const entry_id = blk: {
            defer self.mutex.unlock(self.io);
            const role_copy = try self.allocator.dupe(u8, role);
            errdefer self.allocator.free(role_copy);
            const text_copy = try self.allocator.dupe(u8, text);
            errdefer self.allocator.free(text_copy);
            const delegation_copy: ?[]u8 = if (delegation_id) |did| try self.allocator.dupe(u8, did) else null;
            errdefer if (delegation_copy) |did| self.allocator.free(did);

            const id = self.next_entry_id;
            const next_seq = self.seq + 1;
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "entry_append",
                .seq = next_seq,
                .entry = .{
                    .id = id,
                    .role = role,
                    .text = text,
                    .ts_ms = now_ms,
                    .delegation_id = delegation_id,
                },
            });
            defer self.allocator.free(event_line);

            try self.entries.ensureUnusedCapacity(self.allocator, 1);
            self.next_entry_id += 1;
            self.entries.appendAssumeCapacity(.{
                .id = id,
                .role = role_copy,
                .text = text_copy,
                .ts_ms = now_ms,
                .delegation_id = delegation_copy,
            });
            self.trimEntriesLocked();
            self.seq = next_seq;
            self.broadcastLocked(event_line);
            break :blk id;
        };
        self.wake.notify();
        return entry_id;
    }

    pub fn appendToolCard(self: *SurfaceHub, card: ToolCardView) Allocator.Error!u64 {
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        const summary = if (card.command.len > 0) card.command else card.tool_name;

        self.mutex.lockUncancelable(self.io);
        const entry_id = blk: {
            defer self.mutex.unlock(self.io);
            const role_copy = try self.allocator.dupe(u8, "tool");
            errdefer self.allocator.free(role_copy);
            const text_copy = try self.allocator.dupe(u8, summary);
            errdefer self.allocator.free(text_copy);
            const card_copy = ToolCardSnapshot{
                .tool_name = try self.allocator.dupe(u8, card.tool_name),
                .reasoning = try self.allocator.dupe(u8, card.reasoning),
                .command = try self.allocator.dupe(u8, card.command),
                .output = try self.allocator.dupe(u8, card.output),
                .state = try self.allocator.dupe(u8, card.state),
                .exit_code = card.exit_code,
                .started_at_ms = card.started_at_ms,
                .elapsed_ms = card.elapsed_ms,
                .depth = card.depth,
            };
            errdefer card_copy.deinit(self.allocator);

            const id = self.next_entry_id;
            const next_seq = self.seq + 1;
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "entry_append",
                .seq = next_seq,
                .entry = .{
                    .id = id,
                    .role = "tool",
                    .text = summary,
                    .ts_ms = now_ms,
                    .tool_card = card,
                },
            });
            defer self.allocator.free(event_line);

            try self.entries.ensureUnusedCapacity(self.allocator, 1);
            self.next_entry_id += 1;
            self.entries.appendAssumeCapacity(.{
                .id = id,
                .role = role_copy,
                .text = text_copy,
                .ts_ms = now_ms,
                .tool_card = card_copy,
            });
            self.trimEntriesLocked();
            self.seq = next_seq;
            self.broadcastLocked(event_line);
            break :blk id;
        };
        self.wake.notify();
        return entry_id;
    }

    pub fn updateToolCard(self: *SurfaceHub, entry_id: u64, card: ToolCardView) Allocator.Error!void {
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        const summary = if (card.command.len > 0) card.command else card.tool_name;

        self.mutex.lockUncancelable(self.io);
        var updated = false;
        {
            defer self.mutex.unlock(self.io);
            for (self.entries.items) |*entry| {
                if (entry.id != entry_id) continue;
                const text_copy = try self.allocator.dupe(u8, summary);
                errdefer self.allocator.free(text_copy);
                const card_copy = ToolCardSnapshot{
                    .tool_name = try self.allocator.dupe(u8, card.tool_name),
                    .reasoning = try self.allocator.dupe(u8, card.reasoning),
                    .command = try self.allocator.dupe(u8, card.command),
                    .output = try self.allocator.dupe(u8, card.output),
                    .state = try self.allocator.dupe(u8, card.state),
                    .exit_code = card.exit_code,
                    .started_at_ms = card.started_at_ms,
                    .elapsed_ms = card.elapsed_ms,
                    .depth = card.depth,
                };
                errdefer card_copy.deinit(self.allocator);

                const next_seq = self.seq + 1;
                const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "entry_update",
                    .seq = next_seq,
                    .entry = .{
                        .id = entry_id,
                        .role = "tool",
                        .text = summary,
                        .ts_ms = now_ms,
                        .tool_card = card,
                    },
                });
                defer self.allocator.free(event_line);

                self.allocator.free(entry.text);
                entry.text = text_copy;
                if (entry.tool_card) |old_card| old_card.deinit(self.allocator);
                entry.tool_card = card_copy;
                entry.ts_ms = now_ms;
                self.seq = next_seq;
                self.broadcastLocked(event_line);
                updated = true;
                break;
            }
        }
        if (updated) self.wake.notify();
    }

    pub fn clearEntries(self: *SurfaceHub) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            const next_seq = self.seq + 1;
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "entries_clear",
                .seq = next_seq,
            });
            defer self.allocator.free(event_line);

            for (self.entries.items) |entry| entry.deinit(self.allocator);
            self.entries.clearRetainingCapacity();
            self.streaming_text.clearRetainingCapacity();
            self.streaming_reasoning.clearRetainingCapacity();
            self.seq = next_seq;
            self.broadcastLocked(event_line);
        }
        self.wake.notify();
    }

    pub fn publishStreamDelta(
        self: *SurfaceHub,
        channel: StreamChannel,
        delta: []const u8,
        reset: bool,
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            const next_seq = self.seq + 1;
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "stream_delta",
                .seq = next_seq,
                .channel = @tagName(channel),
                .delta = delta,
                .reset = reset,
            });
            defer self.allocator.free(event_line);

            const target = switch (channel) {
                .text => &self.streaming_text,
                .reasoning => &self.streaming_reasoning,
            };
            const cap = switch (channel) {
                .text => max_streaming_text_bytes,
                .reasoning => max_streaming_reasoning_bytes,
            };
            if (reset) target.clearRetainingCapacity();
            if (delta.len > 0 and target.items.len < cap) {
                const room = cap - target.items.len;
                const take = @min(room, delta.len);
                try target.appendSlice(self.allocator, delta[0..take]);
            }

            self.seq = next_seq;
            self.broadcastLocked(event_line);
        }
        self.wake.notify();
    }

    pub fn setTurnState(self: *SurfaceHub, busy: bool, phase: []const u8) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            const phase_copy = try self.allocator.dupe(u8, phase);
            errdefer self.allocator.free(phase_copy);

            const next_seq = self.seq + 1;
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "turn_state",
                .seq = next_seq,
                .busy = busy,
                .phase = phase,
                .model = self.model_label,
                .effort = self.effort_label,
            });
            defer self.allocator.free(event_line);

            self.allocator.free(self.turn_phase);
            self.turn_phase = phase_copy;
            self.turn_busy = busy;
            if (!busy) {
                self.streaming_text.clearRetainingCapacity();
                self.streaming_reasoning.clearRetainingCapacity();
            }
            self.seq = next_seq;
            self.broadcastLocked(event_line);
        }
        self.wake.notify();
    }

    pub fn cancelTurn(self: *SurfaceHub, client_id: []const u8) Allocator.Error!CancelTurnResult {
        self.mutex.lockUncancelable(self.io);
        const cb = self.callbacks;
        self.mutex.unlock(self.io);

        var cb_cancelled = false;
        if (cb.on_cancel_turn) |on_cancel| {
            if (cb.ctx) |ctx| {
                cb_cancelled = on_cancel(ctx, client_id);
            }
        }

        self.mutex.lockUncancelable(self.io);
        const result: CancelTurnResult = blk: {
            defer self.mutex.unlock(self.io);
            const was_busy = self.turn_busy;
            const phase_copy = try self.allocator.dupe(u8, "idle");
            errdefer self.allocator.free(phase_copy);

            const next_seq = self.seq + 1;
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "turn_state",
                .seq = next_seq,
                .busy = false,
                .phase = "idle",
                .model = self.model_label,
                .effort = self.effort_label,
            });
            defer self.allocator.free(event_line);

            self.allocator.free(self.turn_phase);
            self.turn_phase = phase_copy;
            self.turn_busy = false;
            self.streaming_text.clearRetainingCapacity();
            self.streaming_reasoning.clearRetainingCapacity();
            self.seq = next_seq;
            self.broadcastLocked(event_line);
            break :blk .{
                .cancelled = was_busy or cb_cancelled,
                .busy = false,
                .seq = next_seq,
            };
        };
        self.wake.notify();
        return result;
    }

    pub fn publishWorkUpdate(self: *SurfaceHub, counts_raw_json: []const u8, jobs_raw_json: []const u8) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        var sent = false;
        {
            defer self.mutex.unlock(self.io);
            if (self.subscribers.items.len == 0) return;
            const next_seq = self.seq + 1;
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "work_update",
                .seq = next_seq,
                .counts = stdio_rpc.RawJson{ .raw = counts_raw_json },
                .jobs = stdio_rpc.RawJson{ .raw = jobs_raw_json },
            });
            defer self.allocator.free(event_line);
            self.seq = next_seq;
            self.broadcastLocked(event_line);
            sent = true;
        }
        if (sent) self.wake.notify();
    }

    pub fn publishNotice(self: *SurfaceHub, text: []const u8) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            const next_seq = self.seq + 1;
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "notice",
                .seq = next_seq,
                .text = text,
            });
            defer self.allocator.free(event_line);
            self.seq = next_seq;
            self.broadcastLocked(event_line);
        }
        self.wake.notify();
    }

    pub fn requestShutdown(self: *SurfaceHub) void {
        self.mutex.lockUncancelable(self.io);
        const cb = self.callbacks;
        self.mutex.unlock(self.io);

        if (cb.on_shutdown) |on_shutdown| {
            if (cb.ctx) |ctx| {
                on_shutdown(ctx);
            }
        }
    }

    fn trimEntriesLocked(self: *SurfaceHub) void {
        if (self.entries.items.len <= max_transcript_entries) return;
        const overflow = self.entries.items.len - max_transcript_entries;
        for (self.entries.items[0..overflow]) |entry| entry.deinit(self.allocator);
        const remaining = self.entries.items.len - overflow;
        std.mem.copyForwards(TranscriptEntry, self.entries.items[0..remaining], self.entries.items[overflow..]);
        self.entries.items.len = remaining;
    }

    fn encodeSnapshotLocked(self: *const SurfaceHub, work_raw_json: []const u8, scheduler_owner: bool) Allocator.Error![]u8 {
        const EntryView = struct {
            id: u64,
            role: []const u8,
            text: []const u8,
            ts_ms: i64,
            delegation_id: ?[]const u8 = null,
            tool_card: ?ToolCardView = null,
        };
        const entries = try self.allocator.alloc(EntryView, self.entries.items.len);
        defer self.allocator.free(entries);
        for (self.entries.items, 0..) |e, idx| {
            entries[idx] = .{
                .id = e.id,
                .role = e.role,
                .text = e.text,
                .ts_ms = e.ts_ms,
                .delegation_id = e.delegation_id,
                .tool_card = if (e.tool_card) |card| ToolCardView.fromSnapshot(card) else null,
            };
        }

        return stdio_rpc.encodeJsonLine(self.allocator, .{
            .type = "snapshot",
            .seq = self.seq,
            .daemon = .{
                .pid = self.daemon_pid,
                .epoch = self.daemon_epoch,
                .scheduler_owner = scheduler_owner,
                .assistant_dir = self.assistant_dir_path,
            },
            .model = self.model_label,
            .effort = self.effort_label,
            .turn = .{
                .busy = self.turn_busy,
                .phase = self.turn_phase,
                .streaming_text = self.streaming_text.items,
                .streaming_reasoning = self.streaming_reasoning.items,
            },
            .entries = entries,
            .work = stdio_rpc.RawJson{ .raw = work_raw_json },
            .draft = .{
                .text = self.draft.text,
                .cursor = self.draft.cursor,
                .rev = self.draft.rev,
                .origin_client_id = self.draft.origin_client_id,
            },
        });
    }

    fn broadcastLocked(self: *SurfaceHub, line: []const u8) void {
        for (self.subscribers.items) |*sub| {
            if (!sub.evicted) {
                if (sub.hasPendingWrite()) sub.flushNonBlocking(self.allocator);
                if (sub.enqueue(self.allocator, line)) {
                    sub.flushNonBlocking(self.allocator);
                }
            }
        }
    }

    fn reapEvictedLocked(self: *SurfaceHub) void {
        var i: usize = 0;
        while (i < self.subscribers.items.len) {
            if (self.subscribers.items[i].evicted) {
                var removed = self.subscribers.swapRemove(i);
                removed.deinit(self.allocator);
            } else {
                i += 1;
            }
        }
    }

    fn findSubscriberLocked(self: *SurfaceHub, sub_id: u64) ?*Subscriber {
        for (self.subscribers.items) |*sub| {
            if (sub.id == sub_id) return sub;
        }
        return null;
    }

    fn pumpLoop(self: *SurfaceHub) void {
        var pfds: std.ArrayList(std.posix.pollfd) = .empty;
        defer pfds.deinit(self.allocator);
        var tracked: std.ArrayList(TrackedFd) = .empty;
        defer tracked.deinit(self.allocator);
        var inbound_cmds: std.ArrayList(InboundCommand) = .empty;
        defer {
            for (inbound_cmds.items) |cmd| cmd.deinit(self.allocator);
            inbound_cmds.deinit(self.allocator);
        }

        while (!self.stopping.load(.acquire)) {
            pfds.clearRetainingCapacity();
            tracked.clearRetainingCapacity();

            var has_wake = false;
            if (self.wake.readFd()) |wfd| {
                pfds.append(self.allocator, .{
                    .fd = wfd,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }) catch break;
                has_wake = true;
            }

            self.mutex.lockUncancelable(self.io);
            self.reapEvictedLocked();
            for (self.subscribers.items) |*sub| {
                if (sub.inbound.items.len > 0) {
                    sub.extractInboundLines(self.allocator, &inbound_cmds);
                }
                if (sub.hasPendingWrite()) {
                    sub.flushNonBlocking(self.allocator);
                }
            }
            self.reapEvictedLocked();

            for (self.subscribers.items) |sub| {
                const idx = pfds.items.len;
                var events: i16 = std.posix.POLL.IN;
                if (sub.hasPendingWrite()) events |= std.posix.POLL.OUT;
                pfds.append(self.allocator, .{
                    .fd = sub.fd,
                    .events = events,
                    .revents = 0,
                }) catch break;
                tracked.append(self.allocator, .{
                    .sub_id = sub.id,
                    .pfd_index = idx,
                }) catch break;
            }
            const handler_opt = self.inline_handler;
            self.mutex.unlock(self.io);

            if (inbound_cmds.items.len > 0) {
                for (inbound_cmds.items) |cmd| {
                    if (handler_opt) |handler| {
                        handler.on_line(handler.ctx, cmd.subscriber_id, cmd.client_id, cmd.line);
                    }
                    cmd.deinit(self.allocator);
                }
                inbound_cmds.clearRetainingCapacity();
            }

            if (self.stopping.load(.acquire)) break;
            if (pfds.items.len == 0) {
                self.io.sleep(.fromMilliseconds(20), .awake) catch {};
                continue;
            }

            const ready = std.posix.poll(pfds.items, 50) catch 0;
            if (ready == 0) continue;

            if (has_wake and (pfds.items[0].revents & std.posix.POLL.IN) != 0) {
                self.wake.drain();
                if (self.stopping.load(.acquire)) break;
            }

            self.mutex.lockUncancelable(self.io);
            for (tracked.items) |item| {
                const revents = pfds.items[item.pfd_index].revents;
                if (revents == 0) continue;
                const sub = self.findSubscriberLocked(item.sub_id) orelse continue;
                if ((revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                    sub.evicted = true;
                    continue;
                }
                if ((revents & std.posix.POLL.IN) != 0) {
                    sub.readNonBlocking(self.allocator, &inbound_cmds);
                }
                if ((revents & std.posix.POLL.HUP) != 0) {
                    sub.evicted = true;
                    continue;
                }
                if (!sub.evicted and (revents & std.posix.POLL.OUT) != 0) {
                    sub.flushNonBlocking(self.allocator);
                }
            }
            for (self.subscribers.items) |*sub| {
                if (sub.hasPendingWrite()) sub.flushNonBlocking(self.allocator);
            }
            self.reapEvictedLocked();
            const post_handler = self.inline_handler;
            self.mutex.unlock(self.io);

            if (inbound_cmds.items.len > 0) {
                for (inbound_cmds.items) |cmd| {
                    if (post_handler) |handler| {
                        handler.on_line(handler.ctx, cmd.subscriber_id, cmd.client_id, cmd.line);
                    }
                    cmd.deinit(self.allocator);
                }
                inbound_cmds.clearRetainingCapacity();
            }
        }
    }
};

test "surface hub evicts slow subscriber on queue overflow without blocking healthy subscribers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const hub = try SurfaceHub.start(allocator, io, "/tmp/test-assistant");
    defer hub.stop();

    var slow_fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &slow_fds));
    defer _ = std.c.close(slow_fds[1]);

    var fast_fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fast_fds));
    defer _ = std.c.close(fast_fds[1]);

    for ([_]std.posix.fd_t{ slow_fds[0], fast_fds[0], fast_fds[1] }) |fd| {
        const flags = std.c.fcntl(fd, std.posix.F.GETFL);
        const nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
        _ = std.c.fcntl(fd, std.posix.F.SETFL, flags | nonblock);
    }

    _ = try hub.addSubscriber(slow_fds[0], "slow-client", "{\"counts\":{},\"jobs\":[]}", true, "");
    _ = try hub.addSubscriber(fast_fds[0], "fast-client", "{\"counts\":{},\"jobs\":[]}", true, "");

    const payload = try allocator.alloc(u8, 8 * 1024);
    defer allocator.free(payload);
    @memset(payload, 'x');

    var i: usize = 0;
    while (i < max_subscriber_queue_messages + 32) : (i += 1) {
        try hub.publishNotice(payload);
        var drain: [16384]u8 = undefined;
        while (true) {
            const n = std.posix.read(fast_fds[1], &drain) catch break;
            if (n == 0) break;
        }
    }

    var waited_ms: usize = 0;
    while (hub.subscriberCount() > 1 and waited_ms < 2000) : (waited_ms += 10) {
        var drain: [16384]u8 = undefined;
        while (true) {
            const n = std.posix.read(fast_fds[1], &drain) catch break;
            if (n == 0) break;
        }
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    try std.testing.expectEqual(@as(usize, 1), hub.subscriberCount());

    const draft_res = try hub.updateDraft("still alive", null, null, "fast-client");
    defer draft_res.deinit(allocator);
    try std.testing.expect(draft_res.accepted);
    try std.testing.expectEqual(@as(u64, 1), draft_res.rev);

    const stale_res = try hub.updateDraft("stale edit", null, 0, "other-client");
    defer stale_res.deinit(allocator);
    try std.testing.expect(!stale_res.accepted);
    try std.testing.expectEqual(@as(u64, 1), stale_res.rev);
    try std.testing.expectEqualStrings("still alive", stale_res.text);
}
