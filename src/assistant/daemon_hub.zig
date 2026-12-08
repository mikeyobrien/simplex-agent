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
pub const max_submission_id_bytes: usize = 128;
pub const max_subscribers: usize = 64;
pub const max_subscriber_queue_messages: usize = 2048;
pub const max_subscriber_queue_bytes: usize = 2 * 1024 * 1024;
pub const max_inbound_line_bytes: usize = 256 * 1024;
pub const uploads_dir_name = "uploads";
pub const max_upload_bytes: usize = 20 * 1024 * 1024;
pub const max_submit_attachments: usize = 16;
pub const max_upload_filename_bytes: usize = 96;

pub const StreamChannel = enum {
    text,
    reasoning,
};

pub const DaemonInfo = struct {
    pid: i64,
    epoch: u64,
};

pub const HubStatusSnapshot = struct {
    pid: i64,
    epoch: u64,
    assistant_dir: []u8,
    model: []u8,
    effort: []u8,
    seq: u64,
    turn_busy: bool,
    turn_phase: []u8,
    subscribers: usize,

    pub fn deinit(self: HubStatusSnapshot, allocator: Allocator) void {
        allocator.free(self.assistant_dir);
        allocator.free(self.model);
        allocator.free(self.effort);
        allocator.free(self.turn_phase);
    }
};

pub const UploadedAttachment = struct {
    id: []u8,
    name: []u8,
    mime: []u8,
    size: u64,
    path: []u8,
    url: []u8,
    is_image: bool,

    pub fn clone(self: UploadedAttachment, allocator: Allocator) Allocator.Error!UploadedAttachment {
        return UploadedAttachmentView.fromOwned(self).toOwned(allocator);
    }

    pub fn deinit(self: UploadedAttachment, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.mime);
        allocator.free(self.path);
        allocator.free(self.url);
    }
};

pub const UploadedAttachmentView = struct {
    id: []const u8,
    name: []const u8,
    mime: []const u8,
    size: u64,
    path: []const u8,
    url: []const u8,
    is_image: bool,

    pub fn fromOwned(a: UploadedAttachment) UploadedAttachmentView {
        return .{
            .id = a.id,
            .name = a.name,
            .mime = a.mime,
            .size = a.size,
            .path = a.path,
            .url = a.url,
            .is_image = a.is_image,
        };
    }

    pub fn toOwned(self: UploadedAttachmentView, allocator: Allocator) Allocator.Error!UploadedAttachment {
        const id = try allocator.dupe(u8, self.id);
        errdefer allocator.free(id);
        const name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name);
        const mime = try allocator.dupe(u8, self.mime);
        errdefer allocator.free(mime);
        const path = try allocator.dupe(u8, self.path);
        errdefer allocator.free(path);
        const url = try allocator.dupe(u8, self.url);
        return .{
            .id = id,
            .name = name,
            .mime = mime,
            .size = self.size,
            .path = path,
            .url = url,
            .is_image = self.is_image,
        };
    }
};

pub fn cloneAttachments(allocator: Allocator, items: []const UploadedAttachmentView) Allocator.Error![]UploadedAttachment {
    if (items.len == 0) return &.{};
    const out = try allocator.alloc(UploadedAttachment, items.len);
    var count: usize = 0;
    errdefer {
        for (out[0..count]) |a| a.deinit(allocator);
        allocator.free(out);
    }
    for (items, out) |src, *dst| {
        dst.* = try src.toOwned(allocator);
        count += 1;
    }
    return out;
}

pub fn cloneOwnedAttachments(allocator: Allocator, items: []const UploadedAttachment) Allocator.Error![]UploadedAttachment {
    if (items.len == 0) return &.{};
    const out = try allocator.alloc(UploadedAttachment, items.len);
    var count: usize = 0;
    errdefer {
        for (out[0..count]) |a| a.deinit(allocator);
        allocator.free(out);
    }
    for (items, out) |src, *dst| {
        dst.* = try src.clone(allocator);
        count += 1;
    }
    return out;
}

pub fn freeAttachments(allocator: Allocator, items: []const UploadedAttachment) void {
    if (items.len == 0) return;
    for (items) |a| a.deinit(allocator);
    allocator.free(items);
}

pub fn isValidUploadId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

pub fn containsUnsafeFilenameSequence(raw: []const u8) bool {
    if (std.mem.eql(u8, raw, ".") or std.mem.eql(u8, raw, "..")) return true;
    if (std.mem.indexOf(u8, raw, "..") != null) return true;
    for (raw) |c| {
        if (c == 0 or c == '/' or c == '\\' or c == '\r' or c == '\n') return true;
    }
    return false;
}

pub fn sanitizeUploadFilename(allocator: Allocator, raw_name: []const u8, fallback_ext: []const u8) Allocator.Error![]u8 {
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(allocator);

    const trimmed = std.mem.trim(u8, raw_name, " \t");
    for (trimmed) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-') {
            try clean.append(allocator, c);
        } else {
            if (clean.items.len == 0 or clean.items[clean.items.len - 1] != '_') {
                try clean.append(allocator, '_');
            }
        }
    }

    var start: usize = 0;
    while (start < clean.items.len and (clean.items[start] == '.' or clean.items[start] == '_')) : (start += 1) {}
    var end: usize = clean.items.len;
    while (end > start and (clean.items[end - 1] == '.' or clean.items[end - 1] == '_')) : (end -= 1) {}
    const slice = clean.items[start..end];

    if (slice.len == 0 or std.mem.indexOf(u8, slice, "..") != null) {
        return std.fmt.allocPrint(allocator, "upload{s}", .{fallback_ext});
    }

    if (slice.len <= max_upload_filename_bytes) {
        return allocator.dupe(u8, slice);
    }

    if (std.mem.lastIndexOfScalar(u8, slice, '.')) |dot| {
        const ext = slice[dot..];
        if (ext.len > 1 and ext.len <= 12 and max_upload_filename_bytes > ext.len + 1) {
            const stem_len = max_upload_filename_bytes - ext.len;
            return std.fmt.allocPrint(allocator, "{s}{s}", .{ slice[0..stem_len], ext });
        }
    }
    return allocator.dupe(u8, slice[0..max_upload_filename_bytes]);
}

pub const ResolvedUpload = struct {
    path: []u8,
    name: []u8,
    size: u64,

    pub fn deinit(self: ResolvedUpload, allocator: Allocator) void {
        allocator.free(self.path);
        allocator.free(self.name);
    }
};

pub fn resolveUploadById(
    allocator: Allocator,
    io: Io,
    assistant_dir_path: []const u8,
    id: []const u8,
) Allocator.Error!?ResolvedUpload {
    if (!isValidUploadId(id) or assistant_dir_path.len == 0) return null;
    const uploads_dir_path = try std.fs.path.join(allocator, &.{ assistant_dir_path, uploads_dir_name });
    defer allocator.free(uploads_dir_path);

    const dir = std.Io.Dir.openDirAbsolute(io, uploads_dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var prefix_buf: [72]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "{s}-", .{id}) catch return null;

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        const suffix = entry.name[prefix.len..];
        if (suffix.len == 0 or containsUnsafeFilenameSequence(suffix)) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file) continue;

        const full_path = try std.fs.path.join(allocator, &.{ uploads_dir_path, entry.name });
        errdefer allocator.free(full_path);
        const name_copy = try allocator.dupe(u8, suffix);
        return .{
            .path = full_path,
            .name = name_copy,
            .size = stat.size,
        };
    }
    return null;
}

pub const UpgradeRequest = struct {
    binary_path: []const u8,
    wait_idle_ms: u64 = 30_000,
    force: bool = false,
};

pub const UpgradeStatus = enum {
    upgrading,
    draining,
    already_upgrading,
    unsupported,
    failed,
};

pub const UpgradeDecision = struct {
    status: UpgradeStatus,
    idle: bool = false,
    foreground_busy: bool = false,
    active_jobs: usize = 0,
};

pub const Callbacks = struct {
    ctx: ?*anyopaque = null,
    on_submit: ?*const fn (ctx: *anyopaque, prompt: []const u8, client_id: []const u8) bool = null,
    on_submit_with_attachments: ?*const fn (ctx: *anyopaque, prompt: []const u8, attachments: []const UploadedAttachmentView, client_id: []const u8) bool = null,
    on_cancel_turn: ?*const fn (ctx: *anyopaque, client_id: []const u8) bool = null,
    on_deepen_start: ?*const fn (ctx: *anyopaque, draft: []const u8, draft_rev: u64, client_id: []const u8) bool = null,
    on_deepen_cancel: ?*const fn (ctx: *anyopaque, client_id: []const u8) bool = null,
    on_shutdown: ?*const fn (ctx: *anyopaque) void = null,
    on_upgrade: ?*const fn (ctx: *anyopaque, req: UpgradeRequest) UpgradeDecision = null,
    is_upgrading: ?*const fn (ctx: *anyopaque) bool = null,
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
    submission_id: ?[]u8 = null,
    tool_card: ?ToolCardSnapshot = null,
    attachments: []UploadedAttachment = &.{},

    pub fn deinit(self: TranscriptEntry, allocator: Allocator) void {
        allocator.free(self.role);
        allocator.free(self.text);
        if (self.delegation_id) |id| allocator.free(id);
        if (self.submission_id) |sid| allocator.free(sid);
        if (self.tool_card) |card| card.deinit(allocator);
        freeAttachments(allocator, self.attachments);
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

pub const DeepenStartResult = struct {
    accepted: bool,
    running: bool,
    seq: u64,
    draft_rev: u64,
    reason: ?[]const u8 = null,
};

pub const DeepenCancelResult = struct {
    cancelled: bool,
    running: bool,
    seq: u64,
    draft_rev: u64,
};

pub const DeepenUndoResult = struct {
    accepted: bool,
    seq: u64,
    draft_rev: u64,
};

const DeepenUndoState = struct {
    original_draft: []u8,
    expected_rev: u64,

    fn deinit(self: DeepenUndoState, allocator: Allocator) void {
        allocator.free(self.original_draft);
    }
};

const CoalesceKind = enum {
    none,
    work_update,
    draft_update,
};

const OutboundChunk = struct {
    bytes: []u8,
    offset: usize = 0,
    coalesce: CoalesceKind = .none,
};

const RecentSubmission = struct {
    client_id: []u8,
    submission_id: []u8,
    result: SubmitResult,

    fn deinit(self: RecentSubmission, allocator: Allocator) void {
        allocator.free(self.client_id);
        allocator.free(self.submission_id);
    }
};

const max_recent_submissions: usize = 64;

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
        return self.enqueueWithKind(allocator, line, .none);
    }

    fn enqueueWithKind(self: *Subscriber, allocator: Allocator, line: []const u8, coalesce: CoalesceKind) bool {
        if (self.evicted) return false;
        if (coalesce != .none) {
            var idx = self.queue.items.len;
            while (idx > self.queue_head) {
                idx -= 1;
                const existing = self.queue.items[idx];
                if (existing.coalesce == coalesce and existing.offset == 0) {
                    const next_bytes = self.queued_bytes - existing.bytes.len + line.len;
                    if (next_bytes > max_subscriber_queue_bytes) {
                        self.evicted = true;
                        return false;
                    }
                    const copy = allocator.dupe(u8, line) catch {
                        self.evicted = true;
                        return false;
                    };
                    allocator.free(existing.bytes);
                    self.queued_bytes = next_bytes;
                    if (idx + 1 < self.queue.items.len) {
                        std.mem.copyForwards(
                            OutboundChunk,
                            self.queue.items[idx .. self.queue.items.len - 1],
                            self.queue.items[idx + 1 ..],
                        );
                    }
                    self.queue.items[self.queue.items.len - 1] = .{
                        .bytes = copy,
                        .offset = 0,
                        .coalesce = coalesce,
                    };
                    return true;
                }
            }
        }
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
        self.queue.append(allocator, .{ .bytes = copy, .offset = 0, .coalesce = coalesce }) catch {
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

var last_hub_epoch: std.atomic.Value(u64) = .init(0);

fn nextMonotonicEpoch(now_ms: i64) u64 {
    const candidate: u64 = if (now_ms > 0) @intCast(now_ms) else 1;
    var prev = last_hub_epoch.load(.acquire);
    while (true) {
        const next: u64 = if (candidate > prev) candidate else prev + 1;
        if (last_hub_epoch.cmpxchgWeak(prev, next, .acq_rel, .acquire)) |actual| {
            prev = actual;
            continue;
        }
        return next;
    }
}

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
    layout_mode: []u8,
    tool_reasoning_mode: []u8,
    tool_reasoning_lines: ?usize = null,
    seq: u64 = 0,
    next_entry_id: u64 = 1,
    next_subscriber_id: u64 = 1,
    entries: std.ArrayList(TranscriptEntry) = .empty,
    turn_busy: bool = false,
    turn_phase: []u8,
    streaming_text: std.ArrayList(u8) = .empty,
    streaming_reasoning: std.ArrayList(u8) = .empty,
    draft: DraftState,
    deepen_running: bool = false,
    deepen_origin_rev: u64 = 0,
    deepen_origin_client_id: []u8,
    deepen_activity: ?[]u8 = null,
    deepen_tool_count: usize = 0,
    deepen_undo: ?DeepenUndoState = null,
    subscribers: std.ArrayList(Subscriber) = .empty,
    recent_submissions: std.ArrayList(RecentSubmission) = .empty,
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
        const layout_copy = try allocator.dupe(u8, "codeshape");
        errdefer allocator.free(layout_copy);
        const tool_reasoning_copy = try allocator.dupe(u8, "compact");
        errdefer allocator.free(tool_reasoning_copy);
        const phase_copy = try allocator.dupe(u8, "idle");
        errdefer allocator.free(phase_copy);
        const draft_text = try allocator.dupe(u8, "");
        errdefer allocator.free(draft_text);
        const draft_origin = try allocator.dupe(u8, "");
        errdefer allocator.free(draft_origin);
        const deepen_origin = try allocator.dupe(u8, "");
        errdefer allocator.free(deepen_origin);

        const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
        const epoch = nextMonotonicEpoch(now_ms);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .wake = WakePipe.init(),
            .daemon_pid = @intCast(std.c.getpid()),
            .daemon_epoch = epoch,
            .assistant_dir_path = dir_copy,
            .model_label = model_copy,
            .effort_label = effort_copy,
            .layout_mode = layout_copy,
            .tool_reasoning_mode = tool_reasoning_copy,
            .tool_reasoning_lines = null,
            .turn_phase = phase_copy,
            .draft = .{
                .text = draft_text,
                .cursor = 0,
                .rev = 0,
                .origin_client_id = draft_origin,
            },
            .deepen_origin_client_id = deepen_origin,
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
        for (self.recent_submissions.items) |rec| rec.deinit(allocator);
        self.recent_submissions.deinit(allocator);
        self.streaming_text.deinit(allocator);
        self.streaming_reasoning.deinit(allocator);
        self.draft.deinit(allocator);
        allocator.free(self.deepen_origin_client_id);
        if (self.deepen_activity) |act| allocator.free(act);
        if (self.deepen_undo) |undo| undo.deinit(allocator);
        allocator.free(self.assistant_dir_path);
        allocator.free(self.model_label);
        allocator.free(self.effort_label);
        allocator.free(self.layout_mode);
        allocator.free(self.tool_reasoning_mode);
        allocator.free(self.turn_phase);
        allocator.destroy(self);
    }

    pub fn daemonInfo(self: *const SurfaceHub) DaemonInfo {
        return .{
            .pid = self.daemon_pid,
            .epoch = self.daemon_epoch,
        };
    }

    pub fn assistantDirPath(self: *const SurfaceHub) []const u8 {
        return self.assistant_dir_path;
    }

    pub fn statusSnapshot(self: *SurfaceHub, allocator: Allocator) Allocator.Error!HubStatusSnapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var active_subs: usize = 0;
        for (self.subscribers.items) |sub| {
            if (!sub.evicted) active_subs += 1;
        }
        const dir_copy = try allocator.dupe(u8, self.assistant_dir_path);
        errdefer allocator.free(dir_copy);
        const model_copy = try allocator.dupe(u8, self.model_label);
        errdefer allocator.free(model_copy);
        const effort_copy = try allocator.dupe(u8, self.effort_label);
        errdefer allocator.free(effort_copy);
        const phase_copy = try allocator.dupe(u8, self.turn_phase);
        errdefer allocator.free(phase_copy);
        return .{
            .pid = self.daemon_pid,
            .epoch = self.daemon_epoch,
            .assistant_dir = dir_copy,
            .model = model_copy,
            .effort = effort_copy,
            .seq = self.seq,
            .turn_busy = self.turn_busy,
            .turn_phase = phase_copy,
            .subscribers = active_subs,
        };
    }

    pub fn encodeSnapshotJson(
        self: *SurfaceHub,
        allocator: Allocator,
        work_raw_json: []const u8,
        scheduler_owner: bool,
    ) Allocator.Error![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const line = try self.encodeSnapshotLocked(work_raw_json, scheduler_owner);
        defer self.allocator.free(line);
        const trimmed = std.mem.trimEnd(u8, line, "\r\n");
        return allocator.dupe(u8, trimmed);
    }

    pub fn setCallbacks(self: *SurfaceHub, callbacks: Callbacks) void {
        var should_wake = false;
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            const prev_avail = self.callbacks.on_deepen_start != null;
            self.callbacks = callbacks;
            const next_avail = self.callbacks.on_deepen_start != null;
            if (prev_avail != next_avail and self.subscribers.items.len > 0) {
                const next_seq = self.seq + 1;
                if (self.encodeDeepenStateLocked(next_seq)) |line| {
                    defer self.allocator.free(line);
                    self.seq = next_seq;
                    self.broadcastLocked(line);
                    should_wake = true;
                } else |_| {}
            }
        }
        if (should_wake) self.wake.notify();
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

    pub fn setDisplayConfig(
        self: *SurfaceHub,
        layout_mode: []const u8,
        tool_reasoning_mode: []const u8,
        tool_reasoning_lines: ?usize,
    ) Allocator.Error!void {
        const layout_copy = try self.allocator.dupe(u8, layout_mode);
        errdefer self.allocator.free(layout_copy);
        const tool_reasoning_copy = try self.allocator.dupe(u8, tool_reasoning_mode);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.allocator.free(self.layout_mode);
        self.allocator.free(self.tool_reasoning_mode);
        self.layout_mode = layout_copy;
        self.tool_reasoning_mode = tool_reasoning_copy;
        self.tool_reasoning_lines = tool_reasoning_lines;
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

            const prev_rev = self.draft.rev;
            const text_changed = !std.mem.eql(u8, text, self.draft.text);
            const clears_undo = text_changed and self.deepen_undo != null;
            const cursor = @min(cursor_opt orelse text.len, text.len);
            const next_rev = prev_rev + 1;
            const draft_seq = self.seq + 1;
            const final_seq = if (clears_undo) draft_seq + 1 else draft_seq;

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
                .seq = draft_seq,
                .text = text,
                .cursor = cursor,
                .rev = next_rev,
                .origin_client_id = client_id,
            });
            defer self.allocator.free(event_line);

            const deepen_event: ?[]u8 = if (clears_undo)
                try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "deepen_state",
                    .seq = final_seq,
                    .available = self.callbacks.on_deepen_start != null,
                    .running = self.deepen_running,
                    .activity = self.deepen_activity,
                    .tool_count = self.deepen_tool_count,
                    .can_undo = false,
                    .draft_rev = next_rev,
                    .origin_client_id = self.deepen_origin_client_id,
                })
            else
                null;
            defer if (deepen_event) |line| self.allocator.free(line);

            self.allocator.free(self.draft.text);
            self.allocator.free(self.draft.origin_client_id);
            self.draft.text = new_text;
            self.draft.cursor = cursor;
            self.draft.rev = next_rev;
            self.draft.origin_client_id = new_origin;
            if (!text_changed) {
                if (self.deepen_running and self.deepen_origin_rev == prev_rev) {
                    self.deepen_origin_rev = next_rev;
                }
                if (self.deepen_undo) |*undo| {
                    if (undo.expected_rev == prev_rev) undo.expected_rev = next_rev;
                }
            } else if (self.deepen_undo) |undo| {
                undo.deinit(self.allocator);
                self.deepen_undo = null;
            }
            self.seq = final_seq;
            self.broadcastCoalescedLocked(event_line, .draft_update);
            if (deepen_event) |line| self.broadcastLocked(line);
            should_wake = true;

            break :blk .{
                .accepted = true,
                .seq = final_seq,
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
        return self.submitWithAttachments(text, client_id, null, &.{});
    }

    pub fn submitWithId(
        self: *SurfaceHub,
        text: []const u8,
        client_id: []const u8,
        submission_id: ?[]const u8,
    ) Allocator.Error!SubmitResult {
        return self.submitWithAttachments(text, client_id, submission_id, &.{});
    }

    pub fn submitWithAttachments(
        self: *SurfaceHub,
        text: []const u8,
        client_id: []const u8,
        submission_id: ?[]const u8,
        attachments: []const UploadedAttachmentView,
    ) Allocator.Error!SubmitResult {
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();

        self.mutex.lockUncancelable(self.io);
        var should_wake = false;
        const result: SubmitResult = blk: {
            defer self.mutex.unlock(self.io);

            if (submission_id) |sid| {
                if (sid.len > 0) {
                    for (self.recent_submissions.items) |rec| {
                        if (std.mem.eql(u8, rec.client_id, client_id) and std.mem.eql(u8, rec.submission_id, sid)) {
                            break :blk rec.result;
                        }
                    }
                }
            }

            var committed = false;
            const empty_draft = try self.allocator.dupe(u8, "");
            defer if (!committed) self.allocator.free(empty_draft);
            const draft_origin = try self.allocator.dupe(u8, client_id);
            defer if (!committed) self.allocator.free(draft_origin);
            const entry_role = try self.allocator.dupe(u8, "user");
            defer if (!committed) self.allocator.free(entry_role);
            const entry_text = try self.allocator.dupe(u8, text);
            defer if (!committed) self.allocator.free(entry_text);
            const entry_sid: ?[]u8 = if (submission_id) |sid| (if (sid.len > 0) try self.allocator.dupe(u8, sid) else null) else null;
            defer if (!committed) {
                if (entry_sid) |sid| self.allocator.free(sid);
            };
            const entry_attachments = try cloneAttachments(self.allocator, attachments);
            defer if (!committed) freeAttachments(self.allocator, entry_attachments);

            const rec_client: ?[]u8 = if (entry_sid != null) try self.allocator.dupe(u8, client_id) else null;
            defer if (!committed) {
                if (rec_client) |c| self.allocator.free(c);
            };
            const rec_sid: ?[]u8 = if (entry_sid) |sid| try self.allocator.dupe(u8, sid) else null;
            defer if (!committed) {
                if (rec_sid) |s| self.allocator.free(s);
            };

            const clears_undo = self.deepen_undo != null;
            const next_draft_rev = self.draft.rev + 1;
            const draft_seq = self.seq + 1;
            const entry_seq = self.seq + 2;
            const final_seq = if (clears_undo) entry_seq + 1 else entry_seq;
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

            const event_attachments: ?[]const UploadedAttachmentView = if (attachments.len > 0) attachments else null;
            const entry_event = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "entry_append",
                .seq = entry_seq,
                .entry = .{
                    .id = entry_id,
                    .role = "user",
                    .text = text,
                    .ts_ms = now_ms,
                    .submission_id = submission_id,
                    .attachments = event_attachments,
                },
            });
            defer self.allocator.free(entry_event);

            const deepen_event: ?[]u8 = if (clears_undo)
                try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "deepen_state",
                    .seq = final_seq,
                    .available = self.callbacks.on_deepen_start != null,
                    .running = self.deepen_running,
                    .activity = self.deepen_activity,
                    .tool_count = self.deepen_tool_count,
                    .can_undo = false,
                    .draft_rev = next_draft_rev,
                    .origin_client_id = self.deepen_origin_client_id,
                })
            else
                null;
            defer if (deepen_event) |line| self.allocator.free(line);

            try self.entries.ensureUnusedCapacity(self.allocator, 1);
            if (rec_sid != null) {
                try self.recent_submissions.ensureUnusedCapacity(self.allocator, 1);
            }

            if (self.callbacks.ctx) |ctx| {
                if (self.callbacks.on_submit_with_attachments) |on_submit_att| {
                    if (!on_submit_att(ctx, text, attachments, client_id)) {
                        break :blk .{
                            .accepted = false,
                            .seq = self.seq,
                            .draft_rev = self.draft.rev,
                            .entry_id = 0,
                        };
                    }
                } else if (self.callbacks.on_submit) |on_submit| {
                    if (!on_submit(ctx, text, client_id)) {
                        break :blk .{
                            .accepted = false,
                            .seq = self.seq,
                            .draft_rev = self.draft.rev,
                            .entry_id = 0,
                        };
                    }
                }
            }

            committed = true;
            self.allocator.free(self.draft.text);
            self.allocator.free(self.draft.origin_client_id);
            self.draft.text = empty_draft;
            self.draft.cursor = 0;
            self.draft.rev = next_draft_rev;
            self.draft.origin_client_id = draft_origin;
            if (self.deepen_undo) |undo| {
                undo.deinit(self.allocator);
                self.deepen_undo = null;
            }

            self.next_entry_id += 1;
            self.entries.appendAssumeCapacity(.{
                .id = entry_id,
                .role = entry_role,
                .text = entry_text,
                .ts_ms = now_ms,
                .submission_id = entry_sid,
                .attachments = entry_attachments,
            });
            self.trimEntriesLocked();

            const out: SubmitResult = .{
                .accepted = true,
                .seq = final_seq,
                .draft_rev = next_draft_rev,
                .entry_id = entry_id,
            };

            if (rec_client) |rc| {
                if (rec_sid) |rs| {
                    if (self.recent_submissions.items.len >= max_recent_submissions) {
                        self.recent_submissions.items[0].deinit(self.allocator);
                        std.mem.copyForwards(
                            RecentSubmission,
                            self.recent_submissions.items[0 .. self.recent_submissions.items.len - 1],
                            self.recent_submissions.items[1..],
                        );
                        self.recent_submissions.items.len -= 1;
                    }
                    self.recent_submissions.appendAssumeCapacity(.{
                        .client_id = rc,
                        .submission_id = rs,
                        .result = out,
                    });
                }
            }

            self.seq = final_seq;
            self.broadcastCoalescedLocked(draft_event, .draft_update);
            self.broadcastLocked(entry_event);
            if (deepen_event) |line| self.broadcastLocked(line);
            should_wake = true;

            break :blk out;
        };

        if (should_wake) {
            self.wake.notify();
        }
        return result;
    }

    pub fn sendSubmitAck(
        self: *SurfaceHub,
        subscriber_id: u64,
        submission_id: ?[]const u8,
        result: SubmitResult,
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        var sent = false;
        {
            defer self.mutex.unlock(self.io);
            const sub = self.findSubscriberLocked(subscriber_id) orelse return;
            if (sub.evicted) return;

            const ack_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "submit_ack",
                .seq = result.seq,
                .submission_id = submission_id,
                .accepted = result.accepted,
                .entry_id = result.entry_id,
                .draft_rev = result.draft_rev,
            });
            defer self.allocator.free(ack_line);

            if (sub.hasPendingWrite()) sub.flushNonBlocking(self.allocator);
            if (!sub.evicted and sub.enqueue(self.allocator, ack_line)) {
                sent = true;
            }
            if (!sub.evicted and sub.hasPendingWrite()) {
                sub.flushNonBlocking(self.allocator);
            }
        }
        if (sent) self.wake.notify();
    }

    pub fn sendSubmitNack(
        self: *SurfaceHub,
        subscriber_id: u64,
        submission_id: ?[]const u8,
        code: []const u8,
        message: []const u8,
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        var sent = false;
        {
            defer self.mutex.unlock(self.io);
            const sub = self.findSubscriberLocked(subscriber_id) orelse return;
            if (sub.evicted) return;

            const nack_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "submit_nack",
                .seq = self.seq,
                .submission_id = submission_id,
                .code = code,
                .message = message,
            });
            defer self.allocator.free(nack_line);

            if (sub.hasPendingWrite()) sub.flushNonBlocking(self.allocator);
            if (!sub.evicted and sub.enqueue(self.allocator, nack_line)) {
                sent = true;
            }
            if (!sub.evicted and sub.hasPendingWrite()) {
                sub.flushNonBlocking(self.allocator);
            }
        }
        if (sent) self.wake.notify();
    }

    pub fn sendLineToSubscriber(
        self: *SurfaceHub,
        subscriber_id: u64,
        line: []const u8,
    ) void {
        self.mutex.lockUncancelable(self.io);
        var sent = false;
        {
            defer self.mutex.unlock(self.io);
            const sub = self.findSubscriberLocked(subscriber_id) orelse return;
            if (sub.evicted) return;

            if (sub.hasPendingWrite()) sub.flushNonBlocking(self.allocator);
            if (!sub.evicted and sub.enqueue(self.allocator, line)) {
                sent = true;
            }
            if (!sub.evicted and sub.hasPendingWrite()) {
                sub.flushNonBlocking(self.allocator);
            }
        }
        if (sent) self.wake.notify();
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

    fn toolCardSummary(card: ToolCardView) []const u8 {
        if (std.mem.trim(u8, card.reasoning, " \t\r\n").len > 0) return card.reasoning;
        if (card.command.len > 0) return card.command;
        return card.tool_name;
    }

    pub fn appendToolCard(self: *SurfaceHub, card: ToolCardView) Allocator.Error!u64 {
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        const summary = toolCardSummary(card);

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
        const summary = toolCardSummary(card);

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
                .layout_mode = self.layout_mode,
                .tool_reasoning_mode = self.tool_reasoning_mode,
                .tool_reasoning_lines = self.tool_reasoning_lines,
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
                .layout_mode = self.layout_mode,
                .tool_reasoning_mode = self.tool_reasoning_mode,
                .tool_reasoning_lines = self.tool_reasoning_lines,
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

    pub fn startDeepen(
        self: *SurfaceHub,
        text: []const u8,
        base_rev: ?u64,
        client_id: []const u8,
    ) Allocator.Error!DeepenStartResult {
        self.mutex.lockUncancelable(self.io);
        var cb: Callbacks = .{};
        var should_wake = false;
        var started_origin_rev: u64 = 0;
        var accepted = false;
        const result: DeepenStartResult = blk: {
            defer self.mutex.unlock(self.io);
            cb = self.callbacks;
            if (cb.on_deepen_start == null or cb.ctx == null) {
                const next_seq = self.seq + 1;
                const state_line = try self.encodeDeepenStateLocked(next_seq);
                defer self.allocator.free(state_line);
                const notice_seq = next_seq + 1;
                const notice_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "notice",
                    .seq = notice_seq,
                    .text = "Prompt deepening is unavailable on this daemon.",
                });
                defer self.allocator.free(notice_line);
                self.seq = notice_seq;
                self.broadcastLocked(state_line);
                self.broadcastLocked(notice_line);
                should_wake = true;
                break :blk .{
                    .accepted = false,
                    .running = self.deepen_running,
                    .seq = notice_seq,
                    .draft_rev = self.draft.rev,
                    .reason = "unavailable",
                };
            }
            if (self.deepen_running) {
                break :blk .{
                    .accepted = false,
                    .running = true,
                    .seq = self.seq,
                    .draft_rev = self.draft.rev,
                    .reason = "already_deepening",
                };
            }
            if (self.turn_busy) {
                const state_seq = self.seq + 1;
                const state_line = try self.encodeDeepenStateLocked(state_seq);
                defer self.allocator.free(state_line);
                const notice_seq = state_seq + 1;
                const notice_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "notice",
                    .seq = notice_seq,
                    .text = "Wait for the current turn to finish (or press Ctrl+C) before deepening a prompt.",
                });
                defer self.allocator.free(notice_line);
                self.seq = notice_seq;
                self.broadcastLocked(state_line);
                self.broadcastLocked(notice_line);
                should_wake = true;
                break :blk .{
                    .accepted = false,
                    .running = false,
                    .seq = notice_seq,
                    .draft_rev = self.draft.rev,
                    .reason = "turn_busy",
                };
            }
            if (base_rev) |expected| {
                if (expected < self.draft.rev) {
                    const same_client = client_id.len > 0 and std.mem.eql(u8, self.draft.origin_client_id, client_id);
                    const same_text = std.mem.eql(u8, self.draft.text, text);
                    if (!same_client and !same_text) {
                        const draft_seq = self.seq + 1;
                        const draft_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                            .type = "draft_update",
                            .seq = draft_seq,
                            .text = self.draft.text,
                            .cursor = self.draft.cursor,
                            .rev = self.draft.rev,
                            .origin_client_id = "",
                        });
                        defer self.allocator.free(draft_line);
                        const state_seq = draft_seq + 1;
                        const state_line = try self.encodeDeepenStateLocked(state_seq);
                        defer self.allocator.free(state_line);
                        self.seq = state_seq;
                        self.broadcastCoalescedLocked(draft_line, .draft_update);
                        self.broadcastLocked(state_line);
                        should_wake = true;
                        break :blk .{
                            .accepted = false,
                            .running = false,
                            .seq = state_seq,
                            .draft_rev = self.draft.rev,
                            .reason = "stale_draft",
                        };
                    }
                }
            }

            const needs_draft_sync = !std.mem.eql(u8, self.draft.text, text);
            const origin_rev = if (needs_draft_sync) self.draft.rev + 1 else self.draft.rev;
            const draft_seq = self.seq + 1;
            const state_seq = if (needs_draft_sync) draft_seq + 1 else draft_seq;

            const new_draft_text: ?[]u8 = if (needs_draft_sync) try self.allocator.dupe(u8, text) else null;
            errdefer if (new_draft_text) |buf| self.allocator.free(buf);
            const new_draft_origin: ?[]u8 = if (needs_draft_sync) try self.allocator.dupe(u8, "") else null;
            errdefer if (new_draft_origin) |buf| self.allocator.free(buf);
            const new_deepen_origin = try self.allocator.dupe(u8, client_id);
            errdefer self.allocator.free(new_deepen_origin);

            const draft_event: ?[]u8 = if (needs_draft_sync)
                try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "draft_update",
                    .seq = draft_seq,
                    .text = text,
                    .cursor = text.len,
                    .rev = origin_rev,
                    .origin_client_id = "",
                })
            else
                null;
            defer if (draft_event) |line| self.allocator.free(line);

            const state_event = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "deepen_state",
                .seq = state_seq,
                .available = true,
                .running = true,
                .activity = @as(?[]const u8, null),
                .tool_count = @as(usize, 0),
                .can_undo = false,
                .draft_rev = origin_rev,
                .origin_client_id = client_id,
            });
            defer self.allocator.free(state_event);

            if (needs_draft_sync) {
                self.allocator.free(self.draft.text);
                self.allocator.free(self.draft.origin_client_id);
                self.draft.text = new_draft_text.?;
                self.draft.cursor = text.len;
                self.draft.rev = origin_rev;
                self.draft.origin_client_id = new_draft_origin.?;
            }
            if (self.deepen_undo) |undo| {
                undo.deinit(self.allocator);
                self.deepen_undo = null;
            }
            if (self.deepen_activity) |act| {
                self.allocator.free(act);
                self.deepen_activity = null;
            }
            self.allocator.free(self.deepen_origin_client_id);
            self.deepen_origin_client_id = new_deepen_origin;
            self.deepen_running = true;
            self.deepen_origin_rev = origin_rev;
            self.deepen_tool_count = 0;
            self.seq = state_seq;
            if (draft_event) |line| self.broadcastCoalescedLocked(line, .draft_update);
            self.broadcastLocked(state_event);
            should_wake = true;
            started_origin_rev = origin_rev;
            accepted = true;

            break :blk .{
                .accepted = true,
                .running = true,
                .seq = state_seq,
                .draft_rev = origin_rev,
                .reason = null,
            };
        };

        if (should_wake) self.wake.notify();
        if (accepted) {
            const started = cb.on_deepen_start.?(cb.ctx.?, text, started_origin_rev, client_id);
            if (!started) {
                try self.finishDeepenFailed(started_origin_rev, "Deepen failed to start.");
                return .{
                    .accepted = false,
                    .running = false,
                    .seq = self.seq,
                    .draft_rev = started_origin_rev,
                    .reason = "unavailable",
                };
            }
        }
        return result;
    }

    pub fn updateDeepenProgress(
        self: *SurfaceHub,
        origin_rev: u64,
        activity: ?[]const u8,
        tool_count: usize,
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        var should_wake = false;
        {
            defer self.mutex.unlock(self.io);
            if (!self.deepen_running or self.deepen_origin_rev != origin_rev) return;
            const act_copy: ?[]u8 = if (activity) |label| try self.allocator.dupe(u8, label) else null;
            errdefer if (act_copy) |label| self.allocator.free(label);
            const next_seq = self.seq + 1;
            const state_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "deepen_state",
                .seq = next_seq,
                .available = self.callbacks.on_deepen_start != null,
                .running = true,
                .activity = activity,
                .tool_count = tool_count,
                .can_undo = false,
                .draft_rev = self.draft.rev,
                .origin_client_id = self.deepen_origin_client_id,
            });
            defer self.allocator.free(state_line);

            if (self.deepen_activity) |old| self.allocator.free(old);
            self.deepen_activity = act_copy;
            self.deepen_tool_count = tool_count;
            self.seq = next_seq;
            self.broadcastLocked(state_line);
            should_wake = true;
        }
        if (should_wake) self.wake.notify();
    }

    pub fn finishDeepenImproved(
        self: *SurfaceHub,
        origin_rev: u64,
        rewritten: []const u8,
        original_draft: []const u8,
    ) Allocator.Error!bool {
        self.mutex.lockUncancelable(self.io);
        var should_wake = false;
        const applied = blk: {
            defer self.mutex.unlock(self.io);
            if (!self.deepen_running or self.deepen_origin_rev != origin_rev) break :blk false;

            const empty_origin = try self.allocator.dupe(u8, "");
            errdefer self.allocator.free(empty_origin);

            if (self.draft.rev != origin_rev) {
                const state_seq = self.seq + 1;
                const state_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "deepen_state",
                    .seq = state_seq,
                    .available = self.callbacks.on_deepen_start != null,
                    .running = false,
                    .activity = @as(?[]const u8, null),
                    .tool_count = @as(usize, 0),
                    .can_undo = false,
                    .draft_rev = self.draft.rev,
                    .origin_client_id = "",
                });
                defer self.allocator.free(state_line);
                const notice_seq = state_seq + 1;
                const notice_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "notice",
                    .seq = notice_seq,
                    .text = "Skipped deepened prompt because the draft changed while deepening.",
                });
                defer self.allocator.free(notice_line);

                self.deepen_running = false;
                self.deepen_tool_count = 0;
                if (self.deepen_activity) |old| {
                    self.allocator.free(old);
                    self.deepen_activity = null;
                }
                if (self.deepen_undo) |undo| {
                    undo.deinit(self.allocator);
                    self.deepen_undo = null;
                }
                self.allocator.free(self.deepen_origin_client_id);
                self.deepen_origin_client_id = empty_origin;
                self.seq = notice_seq;
                self.broadcastLocked(state_line);
                self.broadcastLocked(notice_line);
                should_wake = true;
                break :blk false;
            }

            const new_text = try self.allocator.dupe(u8, rewritten);
            errdefer self.allocator.free(new_text);
            const new_draft_origin = try self.allocator.dupe(u8, "");
            errdefer self.allocator.free(new_draft_origin);
            const undo_copy = try self.allocator.dupe(u8, original_draft);
            errdefer self.allocator.free(undo_copy);

            const next_rev = self.draft.rev + 1;
            const draft_seq = self.seq + 1;
            const state_seq = draft_seq + 1;

            const draft_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "draft_update",
                .seq = draft_seq,
                .text = rewritten,
                .cursor = rewritten.len,
                .rev = next_rev,
                .origin_client_id = "",
            });
            defer self.allocator.free(draft_line);

            const state_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "deepen_state",
                .seq = state_seq,
                .available = self.callbacks.on_deepen_start != null,
                .running = false,
                .activity = @as(?[]const u8, null),
                .tool_count = @as(usize, 0),
                .can_undo = true,
                .draft_rev = next_rev,
                .origin_client_id = "",
            });
            defer self.allocator.free(state_line);

            self.allocator.free(self.draft.text);
            self.allocator.free(self.draft.origin_client_id);
            self.draft.text = new_text;
            self.draft.cursor = rewritten.len;
            self.draft.rev = next_rev;
            self.draft.origin_client_id = new_draft_origin;

            if (self.deepen_undo) |old_undo| old_undo.deinit(self.allocator);
            self.deepen_undo = .{
                .original_draft = undo_copy,
                .expected_rev = next_rev,
            };
            if (self.deepen_activity) |old| {
                self.allocator.free(old);
                self.deepen_activity = null;
            }
            self.allocator.free(self.deepen_origin_client_id);
            self.deepen_origin_client_id = empty_origin;
            self.deepen_running = false;
            self.deepen_tool_count = 0;
            self.seq = state_seq;
            self.broadcastLocked(draft_line);
            self.broadcastLocked(state_line);
            should_wake = true;
            break :blk true;
        };
        if (should_wake) self.wake.notify();
        return applied;
    }

    pub fn finishDeepenFailed(
        self: *SurfaceHub,
        origin_rev: u64,
        message: []const u8,
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        var should_wake = false;
        {
            defer self.mutex.unlock(self.io);
            if (!self.deepen_running or self.deepen_origin_rev != origin_rev) return;
            const empty_origin = try self.allocator.dupe(u8, "");
            errdefer self.allocator.free(empty_origin);

            const state_seq = self.seq + 1;
            const state_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "deepen_state",
                .seq = state_seq,
                .available = self.callbacks.on_deepen_start != null,
                .running = false,
                .activity = @as(?[]const u8, null),
                .tool_count = @as(usize, 0),
                .can_undo = self.deepen_undo != null and self.deepen_undo.?.expected_rev == self.draft.rev,
                .draft_rev = self.draft.rev,
                .origin_client_id = "",
            });
            defer self.allocator.free(state_line);

            const notice_seq = state_seq + 1;
            const notice_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "notice",
                .seq = notice_seq,
                .text = message,
            });
            defer self.allocator.free(notice_line);

            self.deepen_running = false;
            self.deepen_tool_count = 0;
            if (self.deepen_activity) |old| {
                self.allocator.free(old);
                self.deepen_activity = null;
            }
            self.allocator.free(self.deepen_origin_client_id);
            self.deepen_origin_client_id = empty_origin;
            self.seq = notice_seq;
            self.broadcastLocked(state_line);
            self.broadcastLocked(notice_line);
            should_wake = true;
        }
        if (should_wake) self.wake.notify();
    }

    pub fn finishDeepenCancelled(self: *SurfaceHub, origin_rev: u64) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        var should_wake = false;
        {
            defer self.mutex.unlock(self.io);
            if (!self.deepen_running or self.deepen_origin_rev != origin_rev) return;
            const empty_origin = try self.allocator.dupe(u8, "");
            errdefer self.allocator.free(empty_origin);

            const state_seq = self.seq + 1;
            const state_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "deepen_state",
                .seq = state_seq,
                .available = self.callbacks.on_deepen_start != null,
                .running = false,
                .activity = @as(?[]const u8, null),
                .tool_count = @as(usize, 0),
                .can_undo = self.deepen_undo != null and self.deepen_undo.?.expected_rev == self.draft.rev,
                .draft_rev = self.draft.rev,
                .origin_client_id = "",
            });
            defer self.allocator.free(state_line);

            self.deepen_running = false;
            self.deepen_tool_count = 0;
            if (self.deepen_activity) |old| {
                self.allocator.free(old);
                self.deepen_activity = null;
            }
            self.allocator.free(self.deepen_origin_client_id);
            self.deepen_origin_client_id = empty_origin;
            self.seq = state_seq;
            self.broadcastLocked(state_line);
            should_wake = true;
        }
        if (should_wake) self.wake.notify();
    }

    pub fn cancelDeepen(self: *SurfaceHub, client_id: []const u8) Allocator.Error!DeepenCancelResult {
        self.mutex.lockUncancelable(self.io);
        const cb = self.callbacks;
        var was_running = false;
        var result_seq: u64 = 0;
        var result_rev: u64 = 0;
        {
            defer self.mutex.unlock(self.io);
            was_running = self.deepen_running;
            if (was_running) {
                const empty_origin = try self.allocator.dupe(u8, "");
                errdefer self.allocator.free(empty_origin);
                const state_seq = self.seq + 1;
                const state_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "deepen_state",
                    .seq = state_seq,
                    .available = self.callbacks.on_deepen_start != null,
                    .running = false,
                    .activity = @as(?[]const u8, null),
                    .tool_count = @as(usize, 0),
                    .can_undo = self.deepen_undo != null and self.deepen_undo.?.expected_rev == self.draft.rev,
                    .draft_rev = self.draft.rev,
                    .origin_client_id = "",
                });
                defer self.allocator.free(state_line);

                self.deepen_running = false;
                self.deepen_tool_count = 0;
                if (self.deepen_activity) |old| {
                    self.allocator.free(old);
                    self.deepen_activity = null;
                }
                self.allocator.free(self.deepen_origin_client_id);
                self.deepen_origin_client_id = empty_origin;
                self.seq = state_seq;
                self.broadcastLocked(state_line);
            }
            result_seq = self.seq;
            result_rev = self.draft.rev;
        }
        if (was_running) self.wake.notify();

        var cb_cancelled = false;
        if (cb.on_deepen_cancel) |on_cancel| {
            if (cb.ctx) |ctx| {
                cb_cancelled = on_cancel(ctx, client_id);
            }
        }
        return .{
            .cancelled = was_running or cb_cancelled,
            .running = false,
            .seq = result_seq,
            .draft_rev = result_rev,
        };
    }

    pub fn undoDeepen(
        self: *SurfaceHub,
        base_rev: ?u64,
        client_id: []const u8,
    ) Allocator.Error!DeepenUndoResult {
        _ = client_id;
        self.mutex.lockUncancelable(self.io);
        var should_wake = false;
        const result: DeepenUndoResult = blk: {
            defer self.mutex.unlock(self.io);
            if (self.deepen_running) {
                break :blk .{ .accepted = false, .seq = self.seq, .draft_rev = self.draft.rev };
            }
            const undo = self.deepen_undo orelse {
                const state_seq = self.seq + 1;
                const state_line = try self.encodeDeepenStateLocked(state_seq);
                defer self.allocator.free(state_line);
                self.seq = state_seq;
                self.broadcastLocked(state_line);
                should_wake = true;
                break :blk .{ .accepted = false, .seq = state_seq, .draft_rev = self.draft.rev };
            };
            if (self.draft.rev != undo.expected_rev) {
                undo.deinit(self.allocator);
                self.deepen_undo = null;
                const state_seq = self.seq + 1;
                const state_line = try self.encodeDeepenStateLocked(state_seq);
                defer self.allocator.free(state_line);
                self.seq = state_seq;
                self.broadcastLocked(state_line);
                should_wake = true;
                break :blk .{ .accepted = false, .seq = state_seq, .draft_rev = self.draft.rev };
            }
            if (base_rev) |expected| {
                if (expected != self.draft.rev) {
                    break :blk .{ .accepted = false, .seq = self.seq, .draft_rev = self.draft.rev };
                }
            }

            const new_origin = try self.allocator.dupe(u8, "");
            errdefer self.allocator.free(new_origin);

            const next_rev = self.draft.rev + 1;
            const draft_seq = self.seq + 1;
            const state_seq = draft_seq + 1;

            const draft_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "draft_update",
                .seq = draft_seq,
                .text = undo.original_draft,
                .cursor = undo.original_draft.len,
                .rev = next_rev,
                .origin_client_id = "",
            });
            defer self.allocator.free(draft_line);

            const state_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "deepen_state",
                .seq = state_seq,
                .available = self.callbacks.on_deepen_start != null,
                .running = false,
                .activity = @as(?[]const u8, null),
                .tool_count = @as(usize, 0),
                .can_undo = false,
                .draft_rev = next_rev,
                .origin_client_id = "",
            });
            defer self.allocator.free(state_line);

            self.allocator.free(self.draft.text);
            self.allocator.free(self.draft.origin_client_id);
            self.draft.text = undo.original_draft;
            self.draft.cursor = self.draft.text.len;
            self.draft.rev = next_rev;
            self.draft.origin_client_id = new_origin;
            self.deepen_undo = null;
            self.seq = state_seq;
            self.broadcastCoalescedLocked(draft_line, .draft_update);
            self.broadcastLocked(state_line);
            should_wake = true;
            break :blk .{
                .accepted = true,
                .seq = state_seq,
                .draft_rev = next_rev,
            };
        };
        if (should_wake) self.wake.notify();
        return result;
    }

    pub fn sendDeepenRejection(
        self: *SurfaceHub,
        subscriber_id: u64,
        message: ?[]const u8,
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        var sent = false;
        {
            defer self.mutex.unlock(self.io);
            const sub = self.findSubscriberLocked(subscriber_id) orelse return;
            if (sub.evicted) return;

            const state_line = try self.encodeDeepenStateLocked(self.seq);
            defer self.allocator.free(state_line);
            const notice_line: ?[]u8 = if (message) |msg|
                try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "notice",
                    .seq = self.seq,
                    .text = msg,
                })
            else
                null;
            defer if (notice_line) |line| self.allocator.free(line);

            if (sub.hasPendingWrite()) sub.flushNonBlocking(self.allocator);
            if (!sub.evicted and sub.enqueue(self.allocator, state_line)) {
                sent = true;
            }
            if (notice_line) |line| {
                if (!sub.evicted and sub.enqueue(self.allocator, line)) {
                    sent = true;
                }
            }
            if (!sub.evicted and sub.hasPendingWrite()) {
                sub.flushNonBlocking(self.allocator);
            }
        }
        if (sent) self.wake.notify();
    }

    fn hasDeepenUndoLocked(self: *const SurfaceHub) bool {
        const undo = self.deepen_undo orelse return false;
        return !self.deepen_running and undo.expected_rev == self.draft.rev;
    }

    fn encodeDeepenStateLocked(self: *const SurfaceHub, next_seq: u64) Allocator.Error![]u8 {
        return stdio_rpc.encodeJsonLine(self.allocator, .{
            .type = "deepen_state",
            .seq = next_seq,
            .available = self.callbacks.on_deepen_start != null,
            .running = self.deepen_running,
            .activity = self.deepen_activity,
            .tool_count = self.deepen_tool_count,
            .can_undo = self.hasDeepenUndoLocked(),
            .draft_rev = self.draft.rev,
            .origin_client_id = self.deepen_origin_client_id,
        });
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
            self.broadcastCoalescedLocked(event_line, .work_update);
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

    pub fn publishDaemonRestarting(self: *SurfaceHub, reason: []const u8) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            const next_seq = self.seq + 1;
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "daemon_restarting",
                .seq = next_seq,
                .reason = reason,
                .old_pid = self.daemon_pid,
                .old_epoch = self.daemon_epoch,
            });
            defer self.allocator.free(event_line);
            self.seq = next_seq;
            self.broadcastLocked(event_line);
        }
        self.wake.notify();
    }

    pub fn flushSubscribers(self: *SurfaceHub, timeout_ms: i64) void {
        self.wake.notify();
        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + @max(timeout_ms, 0);
        while (true) {
            var pending = false;
            self.mutex.lockUncancelable(self.io);
            for (self.subscribers.items) |*sub| {
                if (!sub.evicted and sub.hasPendingWrite()) {
                    pending = true;
                    break;
                }
            }
            self.mutex.unlock(self.io);
            if (!pending) return;
            if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= deadline) return;
            self.wake.notify();
            self.io.sleep(.fromMilliseconds(5), .awake) catch return;
        }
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

    pub fn requestUpgrade(self: *SurfaceHub, req: UpgradeRequest) UpgradeDecision {
        self.mutex.lockUncancelable(self.io);
        const cb = self.callbacks;
        self.mutex.unlock(self.io);

        if (cb.on_upgrade) |on_upgrade| {
            if (cb.ctx) |ctx| {
                return on_upgrade(ctx, req);
            }
        }
        return .{ .status = .unsupported };
    }

    pub fn isUpgrading(self: *SurfaceHub) bool {
        self.mutex.lockUncancelable(self.io);
        const cb = self.callbacks;
        self.mutex.unlock(self.io);

        if (cb.is_upgrading) |is_upgrading_fn| {
            if (cb.ctx) |ctx| {
                return is_upgrading_fn(ctx);
            }
        }
        return false;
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
            submission_id: ?[]const u8 = null,
            tool_card: ?ToolCardView = null,
            attachments: ?[]const UploadedAttachment = null,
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
                .submission_id = e.submission_id,
                .tool_card = if (e.tool_card) |card| ToolCardView.fromSnapshot(card) else null,
                .attachments = if (e.attachments.len > 0) e.attachments else null,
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
            .layout_mode = self.layout_mode,
            .tool_reasoning_mode = self.tool_reasoning_mode,
            .tool_reasoning_lines = self.tool_reasoning_lines,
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
            .deepen = .{
                .available = self.callbacks.on_deepen_start != null,
                .running = self.deepen_running,
                .activity = self.deepen_activity,
                .tool_count = self.deepen_tool_count,
                .can_undo = self.hasDeepenUndoLocked(),
                .draft_rev = self.draft.rev,
                .origin_client_id = self.deepen_origin_client_id,
            },
        });
    }

    fn broadcastLocked(self: *SurfaceHub, line: []const u8) void {
        self.broadcastCoalescedLocked(line, .none);
    }

    fn broadcastCoalescedLocked(self: *SurfaceHub, line: []const u8, coalesce: CoalesceKind) void {
        for (self.subscribers.items) |*sub| {
            if (!sub.evicted) {
                if (sub.hasPendingWrite()) sub.flushNonBlocking(self.allocator);
                if (sub.enqueueWithKind(self.allocator, line, coalesce)) {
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

fn setSocketNonBlockingForTest(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFL);
    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
    _ = std.c.fcntl(fd, std.posix.F.SETFL, flags | nonblock);
}

fn readUntilSubstringOrTimeout(
    allocator: Allocator,
    io: Io,
    fd: std.posix.fd_t,
    needle: []const u8,
    timeout_ms: usize,
) !bool {
    var collected: std.ArrayList(u8) = .empty;
    defer collected.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    var waited: usize = 0;
    while (waited < timeout_ms) : (waited += 5) {
        while (true) {
            const n = std.posix.read(fd, &chunk) catch |err| switch (err) {
                error.WouldBlock => break,
                else => return false,
            };
            if (n == 0) return std.mem.indexOf(u8, collected.items, needle) != null;
            try collected.appendSlice(allocator, chunk[0..n]);
            if (std.mem.indexOf(u8, collected.items, needle) != null) return true;
        }
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    return std.mem.indexOf(u8, collected.items, needle) != null;
}

fn drainUntilEofOrTimeout(io: Io, fd: std.posix.fd_t, timeout_ms: usize) bool {
    var chunk: [16384]u8 = undefined;
    var waited: usize = 0;
    while (waited < timeout_ms) : (waited += 5) {
        while (true) {
            const n = std.posix.read(fd, &chunk) catch |err| switch (err) {
                error.WouldBlock => break,
                else => return true,
            };
            if (n == 0) return true;
        }
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    return false;
}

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

    for ([_]std.posix.fd_t{ slow_fds[0], slow_fds[1], fast_fds[0], fast_fds[1] }) |fd| {
        setSocketNonBlockingForTest(fd);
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
        if (hub.subscriberCount() == 1) break;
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

    var pre_drain: [16384]u8 = undefined;
    while (true) {
        const n = std.posix.read(fast_fds[1], &pre_drain) catch break;
        if (n == 0) break;
    }

    const marker = "post-overflow-marker-183";
    _ = try hub.appendEntry("assistant", marker);

    const draft_res = try hub.updateDraft("still alive", null, null, "fast-client");
    defer draft_res.deinit(allocator);
    try std.testing.expect(draft_res.accepted);
    try std.testing.expectEqual(@as(u64, 1), draft_res.rev);

    const stale_res = try hub.updateDraft("stale edit", null, 0, "other-client");
    defer stale_res.deinit(allocator);
    try std.testing.expect(!stale_res.accepted);
    try std.testing.expectEqual(@as(u64, 1), stale_res.rev);
    try std.testing.expectEqualStrings("still alive", stale_res.text);

    try std.testing.expect(try readUntilSubstringOrTimeout(allocator, io, fast_fds[1], marker, 2000));

    try std.testing.expect(drainUntilEofOrTimeout(io, slow_fds[1], 2000));

    var reattach_fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &reattach_fds));
    defer _ = std.c.close(reattach_fds[1]);
    setSocketNonBlockingForTest(reattach_fds[0]);
    setSocketNonBlockingForTest(reattach_fds[1]);

    _ = try hub.addSubscriber(reattach_fds[0], "slow-client", "{\"counts\":{},\"jobs\":[]}", true, "");
    try std.testing.expectEqual(@as(usize, 2), hub.subscriberCount());

    var snap_buf: std.ArrayList(u8) = .empty;
    defer snap_buf.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    waited_ms = 0;
    while (waited_ms < 2000) : (waited_ms += 5) {
        while (true) {
            const n = std.posix.read(reattach_fds[1], &chunk) catch break;
            if (n == 0) break;
            try snap_buf.appendSlice(allocator, chunk[0..n]);
        }
        if (std.mem.indexOfScalar(u8, snap_buf.items, '\n') != null) break;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    const nl = std.mem.indexOfScalar(u8, snap_buf.items, '\n') orelse return error.TimedOut;
    const snap_parsed = try std.json.parseFromSlice(std.json.Value, allocator, snap_buf.items[0..nl], .{});
    defer snap_parsed.deinit();
    const snap_obj = snap_parsed.value.object;
    try std.testing.expectEqualStrings("snapshot", snap_obj.get("type").?.string);
    try std.testing.expectEqualStrings("still alive", snap_obj.get("draft").?.object.get("text").?.string);

    var found_marker = false;
    for (snap_obj.get("entries").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("text").?.string, marker)) {
            found_marker = true;
            break;
        }
    }
    try std.testing.expect(found_marker);
}

test "surface hub rejecting on_submit preserves draft, broadcasts no user entry, and reports rejection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const RejectSpy = struct {
        calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        fn onSubmit(ctx: *anyopaque, _: []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            return false;
        }
    };
    var spy: RejectSpy = .{};

    const hub = try SurfaceHub.start(allocator, io, "/tmp/test-assistant-reject");
    defer hub.stop();
    hub.setCallbacks(.{
        .ctx = &spy,
        .on_submit = RejectSpy.onSubmit,
    });

    var peer_a: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &peer_a));
    defer _ = std.c.close(peer_a[1]);
    var peer_b: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &peer_b));
    defer _ = std.c.close(peer_b[1]);
    for ([_]std.posix.fd_t{ peer_a[0], peer_a[1], peer_b[0], peer_b[1] }) |fd| {
        setSocketNonBlockingForTest(fd);
    }

    _ = try hub.addSubscriber(peer_a[0], "pane-a", "{\"counts\":{},\"jobs\":[]}", true, "");
    _ = try hub.addSubscriber(peer_b[0], "pane-b", "{\"counts\":{},\"jobs\":[]}", true, "");

    const draft_res = try hub.updateDraft("keep my draft", 13, null, "pane-a");
    defer draft_res.deinit(allocator);
    try std.testing.expect(draft_res.accepted);

    try std.testing.expect(try readUntilSubstringOrTimeout(allocator, io, peer_b[1], "keep my draft", 2000));
    var drain: [4096]u8 = undefined;
    while ((std.posix.read(peer_a[1], &drain) catch 0) > 0) {}
    while ((std.posix.read(peer_b[1], &drain) catch 0) > 0) {}

    const submit_res = try hub.submitWithId("keep my draft", "pane-a", "sub-reject-1");
    try std.testing.expectEqual(@as(usize, 1), spy.calls.load(.acquire));
    try std.testing.expect(!submit_res.accepted);
    try std.testing.expectEqual(@as(u64, 0), submit_res.entry_id);
    try std.testing.expectEqual(@as(u64, 1), submit_res.draft_rev);

    io.sleep(.fromMilliseconds(30), .awake) catch {};
    try std.testing.expectError(error.WouldBlock, std.posix.read(peer_a[1], &drain));
    try std.testing.expectError(error.WouldBlock, std.posix.read(peer_b[1], &drain));

    var peer_c: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &peer_c));
    defer _ = std.c.close(peer_c[1]);
    setSocketNonBlockingForTest(peer_c[0]);
    setSocketNonBlockingForTest(peer_c[1]);
    _ = try hub.addSubscriber(peer_c[0], "pane-c", "{\"counts\":{},\"jobs\":[]}", true, "");

    var snap_buf: std.ArrayList(u8) = .empty;
    defer snap_buf.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    var waited: usize = 0;
    while (waited < 2000) : (waited += 5) {
        while (true) {
            const n = std.posix.read(peer_c[1], &chunk) catch break;
            if (n == 0) break;
            try snap_buf.appendSlice(allocator, chunk[0..n]);
        }
        if (std.mem.indexOfScalar(u8, snap_buf.items, '\n') != null) break;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    const nl = std.mem.indexOfScalar(u8, snap_buf.items, '\n') orelse return error.TimedOut;
    const snap_parsed = try std.json.parseFromSlice(std.json.Value, allocator, snap_buf.items[0..nl], .{});
    defer snap_parsed.deinit();
    const snap_obj = snap_parsed.value.object;
    try std.testing.expectEqual(@as(usize, 0), snap_obj.get("entries").?.array.items.len);
    try std.testing.expectEqualStrings("keep my draft", snap_obj.get("draft").?.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 1), snap_obj.get("draft").?.object.get("rev").?.integer);
}

test "surface hub submitWithAttachments preserves attachments in entry_append, snapshot, and callback" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const AttSpy = struct {
        called: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn onSubmitAtt(ctx: *anyopaque, prompt: []const u8, atts: []const UploadedAttachmentView, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (prompt.len == 0 and atts.len == 1 and atts[0].is_image) {
                self.count.store(atts.len, .release);
                self.called.store(true, .release);
            }
            return true;
        }
    };
    var spy: AttSpy = .{};

    const hub = try SurfaceHub.start(allocator, io, "/tmp/test-assistant-atts");
    defer hub.stop();
    hub.setCallbacks(.{
        .ctx = &spy,
        .on_submit_with_attachments = AttSpy.onSubmitAtt,
    });

    const atts = [_]UploadedAttachmentView{.{
        .id = "deadbeef01234567",
        .name = "diagram.png",
        .mime = "image/png",
        .size = 64,
        .path = "/tmp/test-assistant-atts/uploads/deadbeef01234567-diagram.png",
        .url = "/api/uploads/deadbeef01234567",
        .is_image = true,
    }};

    const res = try hub.submitWithAttachments("", "web-1", "sub-att-1", &atts);
    try std.testing.expect(res.accepted);
    try std.testing.expect(spy.called.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), spy.count.load(.acquire));

    const snap = try hub.encodeSnapshotJson(allocator, "{\"counts\":{},\"jobs\":[]}", true);
    defer allocator.free(snap);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, snap, .{});
    defer parsed.deinit();
    const entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const entry_atts = entries[0].object.get("attachments").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), entry_atts.len);
    try std.testing.expectEqualStrings("deadbeef01234567", entry_atts[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("/api/uploads/deadbeef01234567", entry_atts[0].object.get("url").?.string);
    try std.testing.expect(entry_atts[0].object.get("is_image").?.bool);
}
