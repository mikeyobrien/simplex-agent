const std = @import("std");
const builtin = @import("builtin");
const idempotency = @import("idempotency.zig");
const Store = @import("store.zig").Store;
const event_log = @import("../journal/event_log.zig");
const provider_mod = @import("../providers/provider.zig");
const stdio_rpc = @import("../stdio_rpc.zig");
const WakePipe = @import("../tui/wake_pipe.zig").WakePipe;

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_transcript_entries: usize = 256;
pub const default_snapshot_entries: usize = 50;
pub const max_transcript_page_limit: usize = 100;
pub const max_surface_label_bytes: usize = 64;
pub const journal_entry_id_base: u64 = 1_000_000_000_000;
const max_journal_chain_depth: usize = 1024;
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

pub const max_upload_id_bytes = 64;

pub fn isValidUploadId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_upload_id_bytes) return false;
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

pub const SurfaceKind = enum {
    tui,
    web_desktop,
    web_mobile,
    cli,
    unknown,

    pub fn parse(raw: []const u8) ?SurfaceKind {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "tui")) return .tui;
        if (std.ascii.eqlIgnoreCase(trimmed, "web_desktop") or
            std.ascii.eqlIgnoreCase(trimmed, "web-desktop") or
            std.ascii.eqlIgnoreCase(trimmed, "desktop") or
            std.ascii.eqlIgnoreCase(trimmed, "web"))
        {
            return .web_desktop;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "web_mobile") or
            std.ascii.eqlIgnoreCase(trimmed, "web-mobile") or
            std.ascii.eqlIgnoreCase(trimmed, "mobile"))
        {
            return .web_mobile;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "cli")) return .cli;
        if (std.ascii.eqlIgnoreCase(trimmed, "unknown") or std.ascii.eqlIgnoreCase(trimmed, "other")) return .unknown;
        return null;
    }

    pub fn inferFromClientId(client_id: []const u8) SurfaceKind {
        if (client_id.len == 0) return .unknown;
        if (std.mem.startsWith(u8, client_id, "tui")) return .tui;
        if (std.mem.startsWith(u8, client_id, "web-mobile") or
            std.mem.startsWith(u8, client_id, "web_mobile") or
            std.mem.startsWith(u8, client_id, "mobile") or
            std.mem.startsWith(u8, client_id, "phone"))
        {
            return .web_mobile;
        }
        if (std.mem.startsWith(u8, client_id, "web")) return .web_desktop;
        if (std.mem.startsWith(u8, client_id, "cli")) return .cli;
        return .unknown;
    }

    pub fn inferFromUserAgent(ua: ?[]const u8) SurfaceKind {
        const raw = ua orelse return .web_desktop;
        if (containsAsciiIgnoreCase(raw, "iphone") or
            containsAsciiIgnoreCase(raw, "ipad") or
            containsAsciiIgnoreCase(raw, "android") or
            containsAsciiIgnoreCase(raw, "mobile"))
        {
            return .web_mobile;
        }
        return .web_desktop;
    }

    pub fn defaultLabel(self: SurfaceKind) []const u8 {
        return switch (self) {
            .tui => if (builtin.os.tag == .macos) "Mac TUI" else "TUI",
            .web_desktop => "Web",
            .web_mobile => "Mobile Web",
            .cli => "CLI",
            .unknown => "Surface",
        };
    }
};

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub const SurfaceInfo = struct {
    client_id: []u8,
    kind: SurfaceKind,
    label: []u8,

    pub fn deinit(self: SurfaceInfo, allocator: Allocator) void {
        allocator.free(self.client_id);
        allocator.free(self.label);
    }
};

pub const SubscriberOptions = struct {
    client_id: ?[]const u8 = null,
    surface_kind: ?SurfaceKind = null,
    surface_label: ?[]const u8 = null,
    spaces_raw_json: []const u8 = "[]",
    snapshot_entry_limit: ?usize = null,
};

pub const ResolutionMetadata = struct {
    delegation_id: []const u8,
    numeric_id: u64,
    handle: []const u8,
    action: []const u8,
    client_id: []const u8,
    surface_kind: []const u8,
    surface_label: []const u8,
    resolved_at_ms: i64,
};

pub const ModelSelectionResult = struct {
    ok: bool,
    code: ?[]const u8 = null,
    message: ?[]u8 = null,
    model: []u8,
    effort: []u8,

    pub fn deinit(self: ModelSelectionResult, allocator: Allocator) void {
        if (self.message) |m| allocator.free(m);
        allocator.free(self.model);
        allocator.free(self.effort);
    }
};

pub const Callbacks = struct {
    ctx: ?*anyopaque = null,
    on_submit: ?*const fn (ctx: *anyopaque, prompt: []const u8, attachments: []const UploadedAttachmentView, client_id: []const u8, commit: SubmitCommit) SubmitError!bool = null,
    on_cancel_turn: ?*const fn (ctx: *anyopaque, client_id: []const u8) bool = null,
    on_deepen_start: ?*const fn (ctx: *anyopaque, draft: []const u8, draft_rev: u64, client_id: []const u8) bool = null,
    on_deepen_cancel: ?*const fn (ctx: *anyopaque, client_id: []const u8) bool = null,
    on_shutdown: ?*const fn (ctx: *anyopaque) void = null,
    on_list_models: ?*const fn (ctx: *anyopaque, allocator: Allocator) Allocator.Error!?[][]u8 = null,
    on_set_model: ?*const fn (ctx: *anyopaque, allocator: Allocator, model: ?[]const u8, effort: ?[]const u8, client_id: []const u8) Allocator.Error!ModelSelectionResult = null,
};

pub const InlineHandler = struct {
    ctx: *anyopaque,
    on_line: *const fn (ctx: *anyopaque, subscriber_id: u64, client_id: []const u8, line: []const u8) void,
};

pub const SideChatBridge = struct {
    ctx: *anyopaque,
    on_start: *const fn (ctx: *anyopaque, allocator: Allocator, mode: []const u8, model: ?[]const u8, initial_prompt: ?[]const u8) Allocator.Error![]u8,
    on_message: *const fn (ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8, text: []const u8) Allocator.Error![]u8,
    on_cancel: *const fn (ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8,
    on_escalate: *const fn (ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8, model: ?[]const u8) Allocator.Error![]u8,
    on_close: *const fn (ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8,
    on_undo_close: *const fn (ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8,
    on_erase: *const fn (ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8,
    on_promote: *const fn (ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8, summary: ?[]const u8, submit_to_main: bool, client_id: []const u8) Allocator.Error![]u8,
    on_list: *const fn (ctx: *anyopaque, allocator: Allocator) Allocator.Error![]u8,
    on_get: *const fn (ctx: *anyopaque, allocator: Allocator, side_chat_id: []const u8) Allocator.Error![]u8,
    on_snapshot_array: *const fn (ctx: *anyopaque, allocator: Allocator) Allocator.Error![]u8,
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
    journal_seq: ?u64 = null,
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

pub const SubmitResult = idempotency.SubmitReceipt;
pub const SubmitError = Allocator.Error || error{ IdempotencyConflict, ReceiptUnavailable };

pub const SubmitCommit = struct {
    store: *Store,
    identity: ?idempotency.Identity,
    receipt: SubmitResult,

    pub fn persist(self: SubmitCommit) SubmitError!void {
        if (self.identity) |identity| self.store.persistSubmitReceipt(identity, self.receipt) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ReceiptUnavailable,
        };
    }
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
    presence_update,
};

const OutboundChunk = struct {
    bytes: []u8,
    offset: usize = 0,
    coalesce: CoalesceKind = .none,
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
    surface_kind: SurfaceKind = .unknown,
    surface_label: []u8,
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
        allocator.free(self.surface_label);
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
    snapshot_entry_limit: usize = default_snapshot_entries,
    evicted_entry_count: u64 = 0,
    evicted_journalable_count: u64 = 0,
    next_journal_seq: u64 = 0,
    journal_anchor: ?JournalRecordAnchor = null,
    transcript_journal: ?*event_log.SessionWriter = null,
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
    transient_store: Store,
    submit_store: ?*Store = null,
    callbacks: Callbacks = .{},
    inline_handler: ?InlineHandler = null,
    side_chat_bridge: ?SideChatBridge = null,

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
            .transient_store = Store.initInMemory(allocator, io),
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
        if (self.journal_anchor) |anchor| anchor.deinit(allocator);
        self.transient_store.deinit();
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

    pub fn setSnapshotEntryLimit(self: *SurfaceHub, limit: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.snapshot_entry_limit = @max(@as(usize, 1), @min(limit, max_transcript_entries));
    }

    pub fn encodeSnapshotJson(
        self: *SurfaceHub,
        allocator: Allocator,
        work_raw_json: []const u8,
        scheduler_owner: bool,
    ) Allocator.Error![]u8 {
        return self.encodeSnapshotJsonWithSpaces(allocator, work_raw_json, "[]", scheduler_owner);
    }

    pub fn encodeSnapshotJsonWithSpaces(
        self: *SurfaceHub,
        allocator: Allocator,
        work_raw_json: []const u8,
        spaces_raw_json: []const u8,
        scheduler_owner: bool,
    ) Allocator.Error![]u8 {
        const journal_probe = try self.probeSnapshotJournalInfoUnlocked(allocator, null);
        defer journal_probe.deinit(allocator);
        const side_chats_json = try self.encodeSideChatsSnapshotUnlocked(allocator);
        defer allocator.free(side_chats_json);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const line = try self.encodeSnapshotLocked(work_raw_json, spaces_raw_json, side_chats_json, scheduler_owner, null, journal_probe);
        defer self.allocator.free(line);
        const trimmed = std.mem.trimEnd(u8, line, "\r\n");
        return allocator.dupe(u8, trimmed);
    }

    pub fn encodeTranscriptPageJson(
        self: *SurfaceHub,
        allocator: Allocator,
        before_raw: ?[]const u8,
        limit_raw: ?usize,
    ) (Allocator.Error || error{InvalidCursor})![]u8 {
        const limit: usize = if (limit_raw) |l|
            @max(@as(usize, 1), @min(l, max_transcript_page_limit))
        else
            default_snapshot_entries;

        const cursor = try parseTranscriptCursor(before_raw);

        var mem_copy = try self.copyEntriesForPagination(allocator);
        defer mem_copy.deinit(allocator);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const journal = try scanJournalChain(aa, self.io, mem_copy.assistant_dir);
        const seam = try computeJournalSeamForSlice(
            aa,
            journal,
            mem_copy.entries,
            mem_copy.evicted_journalable_count,
            mem_copy.journal_anchor,
        );
        self.maybeUpdateJournalAnchorFromSlice(journal, seam, mem_copy.entries);
        const journal_prefix = journal[0..seam];

        var out_views: std.ArrayList(PageEntryView) = .empty;
        var has_more = false;
        var oldest_cursor: ?[]const u8 = null;
        var oldest_entry_id: ?u64 = null;

        switch (cursor) {
            .latest => {
                try appendPageEndingAtMemIndex(
                    aa,
                    mem_copy.entries,
                    journal,
                    seam,
                    mem_copy.entries.len,
                    limit,
                    &out_views,
                    &has_more,
                    &oldest_cursor,
                    &oldest_entry_id,
                );
            },
            .memory_bound => |mb| {
                var matched_mem_pos: ?usize = null;
                for (mem_copy.entries, 0..) |e, idx| {
                    if (e.id != mb.entry_id) continue;
                    if (findJournalTargetForSliceIndex(journal, seam, mem_copy.entries, idx)) |target| {
                        if (target.record_offset == mb.record_offset and std.mem.eql(u8, target.session_id, mb.session_id)) {
                            matched_mem_pos = idx;
                        }
                    }
                    break;
                }
                if (matched_mem_pos) |mem_end| {
                    try appendPageEndingAtMemIndex(
                        aa,
                        mem_copy.entries,
                        journal,
                        seam,
                        mem_end,
                        limit,
                        &out_views,
                        &has_more,
                        &oldest_cursor,
                        &oldest_entry_id,
                    );
                } else if (findJournalIndexByIdentity(journal, mb.session_id, mb.record_offset)) |j_idx| {
                    if (j_idx <= seam) {
                        try appendJournalOnlyPage(
                            aa,
                            journal,
                            j_idx,
                            limit,
                            &out_views,
                            &has_more,
                            &oldest_cursor,
                            &oldest_entry_id,
                        );
                    } else if (findMemIndexForJournalOrdinal(mem_copy.entries, seam, j_idx)) |mem_end| {
                        try appendPageEndingAtMemIndex(
                            aa,
                            mem_copy.entries,
                            journal,
                            seam,
                            mem_end,
                            limit,
                            &out_views,
                            &has_more,
                            &oldest_cursor,
                            &oldest_entry_id,
                        );
                    } else {
                        try appendJournalOnlyPage(
                            aa,
                            journal,
                            j_idx,
                            limit,
                            &out_views,
                            &has_more,
                            &oldest_cursor,
                            &oldest_entry_id,
                        );
                    }
                }
            },
            .memory => |before_id| {
                if (mem_copy.entries.len > 0 and before_id < mem_copy.entries[0].id) {
                    const evicted_gap = mem_copy.entries[0].id - before_id;
                    const gap_usize: usize = @intCast(@min(evicted_gap, @as(u64, std.math.maxInt(usize))));
                    const j_end = journal_prefix.len -| gap_usize;
                    try appendJournalOnlyPage(
                        aa,
                        journal_prefix,
                        j_end,
                        limit,
                        &out_views,
                        &has_more,
                        &oldest_cursor,
                        &oldest_entry_id,
                    );
                } else {
                    var mem_end: usize = 0;
                    while (mem_end < mem_copy.entries.len and mem_copy.entries[mem_end].id < before_id) : (mem_end += 1) {}
                    try appendPageEndingAtMemIndex(
                        aa,
                        mem_copy.entries,
                        journal,
                        seam,
                        mem_end,
                        limit,
                        &out_views,
                        &has_more,
                        &oldest_cursor,
                        &oldest_entry_id,
                    );
                }
            },
            .journal_bound => |jb| {
                if (findJournalIndexByIdentity(journal, jb.session_id, jb.record_offset)) |j_idx| {
                    try appendJournalOnlyPage(
                        aa,
                        journal,
                        j_idx,
                        limit,
                        &out_views,
                        &has_more,
                        &oldest_cursor,
                        &oldest_entry_id,
                    );
                }
            },
            .journal => |before_ordinal| {
                const j_end: usize = @min(@as(usize, @intCast(@min(before_ordinal, @as(u64, std.math.maxInt(usize))))), journal_prefix.len);
                try appendJournalOnlyPage(
                    aa,
                    journal_prefix,
                    j_end,
                    limit,
                    &out_views,
                    &has_more,
                    &oldest_cursor,
                    &oldest_entry_id,
                );
            },
        }

        return stdio_rpc.encodeJson(allocator, .{
            .entries = out_views.items,
            .has_more = has_more,
            .has_earlier = has_more,
            .oldest_cursor = oldest_cursor,
            .oldest_entry_id = oldest_entry_id,
        });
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
        return self.setMetadataWithOrigin(model_label, effort_label, "");
    }

    pub fn setMetadataWithOrigin(
        self: *SurfaceHub,
        model_label: []const u8,
        effort_label: []const u8,
        origin_client_id: []const u8,
    ) Allocator.Error!void {
        const model_copy = try self.allocator.dupe(u8, model_label);
        errdefer self.allocator.free(model_copy);
        const effort_copy = try self.allocator.dupe(u8, effort_label);
        errdefer self.allocator.free(effort_copy);

        var should_wake = false;
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            const changed = !std.mem.eql(u8, self.model_label, model_copy) or
                !std.mem.eql(u8, self.effort_label, effort_copy);
            self.allocator.free(self.model_label);
            self.allocator.free(self.effort_label);
            self.model_label = model_copy;
            self.effort_label = effort_copy;
            if (changed and self.activeSubscriberCountLocked() > 0) {
                const next_seq = self.seq + 1;
                const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = "metadata_update",
                    .seq = next_seq,
                    .model = self.model_label,
                    .effort = self.effort_label,
                    .origin_client_id = origin_client_id,
                });
                defer self.allocator.free(event_line);
                self.seq = next_seq;
                self.broadcastLocked(event_line);
                should_wake = true;
            }
        }
        if (should_wake) self.wake.notify();
    }

    pub fn listModels(self: *SurfaceHub, allocator: Allocator) Allocator.Error![][]u8 {
        self.mutex.lockUncancelable(self.io);
        const cb = self.callbacks;
        self.mutex.unlock(self.io);

        if (cb.on_list_models) |list_fn| {
            if (cb.ctx) |ctx| {
                if (try list_fn(ctx, allocator)) |models| {
                    return models;
                }
            }
        }
        return allocator.alloc([]u8, 0);
    }

    pub fn setModelSelection(
        self: *SurfaceHub,
        allocator: Allocator,
        raw_model_opt: ?[]const u8,
        raw_effort_opt: ?[]const u8,
        client_id: []const u8,
    ) Allocator.Error!ModelSelectionResult {
        const model_opt: ?[]const u8 = if (raw_model_opt) |m| blk: {
            const t = std.mem.trim(u8, m, " \t\r\n");
            break :blk if (t.len > 0) t else null;
        } else null;
        const effort_raw_opt: ?[]const u8 = if (raw_effort_opt) |e| blk: {
            const t = std.mem.trim(u8, e, " \t\r\n");
            break :blk if (t.len > 0) t else null;
        } else null;

        if (model_opt == null and effort_raw_opt == null) {
            return self.makeModelSelectionError(allocator, "invalid_request", "At least one of 'model' or 'effort' must be provided.");
        }
        if (model_opt) |m| {
            if (m.len > 256 or std.mem.indexOfAny(u8, m, "\x00\r\n") != null) {
                return self.makeModelSelectionError(allocator, "invalid_request", "Invalid 'model' value.");
            }
        }
        const effort_canonical: ?[]const u8 = if (effort_raw_opt) |e| blk: {
            const parsed = provider_mod.ReasoningEffort.parse(e) orelse {
                return self.makeModelSelectionError(allocator, "invalid_effort", "Invalid reasoning effort. Supported: none, minimal, low, medium, high, max.");
            };
            break :blk parsed.name();
        } else null;

        self.mutex.lockUncancelable(self.io);
        const busy = self.turn_busy;
        const cb = self.callbacks;
        self.mutex.unlock(self.io);

        if (busy) {
            return self.makeModelSelectionError(allocator, "turn_busy", "Cannot switch model or effort while a foreground turn is running.");
        }
        const set_fn = cb.on_set_model orelse {
            return self.makeModelSelectionError(allocator, "unsupported", "Model switching is not supported by this daemon.");
        };
        const ctx = cb.ctx orelse {
            return self.makeModelSelectionError(allocator, "unsupported", "Model switching is not supported by this daemon.");
        };

        const res = try set_fn(ctx, allocator, model_opt, effort_canonical, client_id);
        if (res.ok) {
            self.setMetadataWithOrigin(res.model, res.effort, client_id) catch |err| {
                res.deinit(allocator);
                return err;
            };
        }
        return res;
    }

    fn makeModelSelectionError(
        self: *SurfaceHub,
        allocator: Allocator,
        code: []const u8,
        msg: []const u8,
    ) Allocator.Error!ModelSelectionResult {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const m_copy = try allocator.dupe(u8, self.model_label);
        errdefer allocator.free(m_copy);
        const e_copy = try allocator.dupe(u8, self.effort_label);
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

    pub fn surfaceInfoForSubscriber(self: *SurfaceHub, allocator: Allocator, subscriber_id: u64) Allocator.Error!?SurfaceInfo {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sub = self.findSubscriberLocked(subscriber_id) orelse return null;
        const cid = try allocator.dupe(u8, sub.client_id);
        errdefer allocator.free(cid);
        const label = try allocator.dupe(u8, sub.surface_label);
        return .{
            .client_id = cid,
            .kind = sub.surface_kind,
            .label = label,
        };
    }

    pub fn surfaceInfoForClientId(self: *SurfaceHub, allocator: Allocator, client_id: []const u8) Allocator.Error!?SurfaceInfo {
        if (client_id.len == 0) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.subscribers.items) |sub| {
            if (!sub.evicted and std.mem.eql(u8, sub.client_id, client_id)) {
                const cid = try allocator.dupe(u8, sub.client_id);
                errdefer allocator.free(cid);
                const label = try allocator.dupe(u8, sub.surface_label);
                return .{
                    .client_id = cid,
                    .kind = sub.surface_kind,
                    .label = label,
                };
            }
        }
        return null;
    }

    pub fn updateSubscriberSurface(
        self: *SurfaceHub,
        subscriber_id: u64,
        kind_opt: ?SurfaceKind,
        label_opt: ?[]const u8,
    ) Allocator.Error!bool {
        var changed = false;
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            const sub = self.findSubscriberLocked(subscriber_id) orelse return false;
            if (sub.evicted) return false;
            const next_kind = kind_opt orelse sub.surface_kind;
            const raw_label = if (label_opt) |l| std.mem.trim(u8, l, " \t\r\n") else "";
            const next_label: []const u8 = if (raw_label.len > 0)
                raw_label[0..@min(raw_label.len, max_surface_label_bytes)]
            else if (kind_opt != null)
                next_kind.defaultLabel()
            else
                sub.surface_label;

            if (next_kind != sub.surface_kind or !std.mem.eql(u8, sub.surface_label, next_label)) {
                const label_copy = try self.allocator.dupe(u8, next_label);
                self.allocator.free(sub.surface_label);
                sub.surface_kind = next_kind;
                sub.surface_label = label_copy;
                self.broadcastPresenceLocked(null);
                changed = true;
            }
        }
        if (changed) self.wake.notify();
        return changed;
    }

    pub fn addSubscriber(
        self: *SurfaceHub,
        fd: std.posix.fd_t,
        client_id: ?[]const u8,
        work_raw_json: []const u8,
        scheduler_owner: bool,
        initial_inbound: []const u8,
    ) (Allocator.Error || error{TooManySubscribers})!u64 {
        return self.addSubscriberWithOptions(fd, .{ .client_id = client_id }, work_raw_json, scheduler_owner, initial_inbound);
    }

    pub fn addSubscriberWithOptions(
        self: *SurfaceHub,
        fd: std.posix.fd_t,
        opts: SubscriberOptions,
        work_raw_json: []const u8,
        scheduler_owner: bool,
        initial_inbound: []const u8,
    ) (Allocator.Error || error{TooManySubscribers})!u64 {
        const journal_probe = try self.probeSnapshotJournalInfoUnlocked(self.allocator, opts.snapshot_entry_limit);
        defer journal_probe.deinit(self.allocator);
        const side_chats_json = try self.encodeSideChatsSnapshotUnlocked(self.allocator);
        defer self.allocator.free(side_chats_json);

        self.mutex.lockUncancelable(self.io);
        var unlocked = false;
        errdefer if (!unlocked) self.mutex.unlock(self.io);

        const active_before = self.activeSubscriberCountLocked();
        if (active_before >= max_subscribers) return error.TooManySubscribers;

        const sub_id = self.next_subscriber_id;
        self.next_subscriber_id += 1;

        const effective_client_id = if (opts.client_id) |cid|
            if (cid.len > 0) try self.allocator.dupe(u8, cid) else try std.fmt.allocPrint(self.allocator, "surface-{d}", .{sub_id})
        else
            try std.fmt.allocPrint(self.allocator, "surface-{d}", .{sub_id});
        errdefer self.allocator.free(effective_client_id);

        const effective_kind = opts.surface_kind orelse SurfaceKind.inferFromClientId(effective_client_id);
        const raw_label = if (opts.surface_label) |l| std.mem.trim(u8, l, " \t\r\n") else "";
        const label_slice: []const u8 = if (raw_label.len > 0)
            raw_label[0..@min(raw_label.len, max_surface_label_bytes)]
        else
            effective_kind.defaultLabel();
        const effective_label = try self.allocator.dupe(u8, label_slice);
        errdefer self.allocator.free(effective_label);

        var sub = Subscriber{
            .id = sub_id,
            .fd = fd,
            .client_id = effective_client_id,
            .surface_kind = effective_kind,
            .surface_label = effective_label,
        };
        if (initial_inbound.len > 0) {
            errdefer {
                sub.fd = -1;
                sub.deinit(self.allocator);
            }
            try sub.inbound.appendSlice(self.allocator, initial_inbound);
        }

        try self.subscribers.append(self.allocator, sub);
        const sub_idx = self.subscribers.items.len - 1;
        errdefer {
            var removed = self.subscribers.swapRemove(sub_idx);
            removed.fd = -1;
            removed.deinit(self.allocator);
        }

        const snapshot_line = try self.encodeSnapshotLocked(work_raw_json, opts.spaces_raw_json, side_chats_json, scheduler_owner, opts.snapshot_entry_limit, journal_probe);
        defer self.allocator.free(snapshot_line);

        if (!self.subscribers.items[sub_idx].enqueue(self.allocator, snapshot_line)) return error.OutOfMemory;
        if (active_before > 0) {
            self.broadcastPresenceLocked(sub_id);
        }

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

            const origin_label = self.resolveSurfaceLabelLocked(client_id);
            const event_line = try stdio_rpc.encodeJsonLine(self.allocator, .{
                .type = "draft_update",
                .seq = draft_seq,
                .text = text,
                .cursor = cursor,
                .rev = next_rev,
                .origin_client_id = client_id,
                .origin_label = origin_label,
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

    pub fn setSubmitStore(self: *SurfaceHub, store: *Store) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.submit_store = store;
        if (store.lastSubmitReceipt()) |receipt| {
            self.seq = @max(self.seq, receipt.seq);
            self.draft.rev = @max(self.draft.rev, receipt.draft_rev);
            self.next_entry_id = @max(self.next_entry_id, receipt.entry_id + 1);
        }
    }

    pub fn findSubmitReceipt(self: *SurfaceHub, identity: idempotency.Identity) error{IdempotencyConflict}!?SubmitResult {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const store = self.submit_store orelse &self.transient_store;
        return store.findSubmitReceipt(identity);
    }

    pub fn submit(self: *SurfaceHub, text: []const u8, client_id: []const u8) SubmitError!SubmitResult {
        return self.submitWithIdentity(text, client_id, null, &.{}, null);
    }

    pub fn submitWithId(
        self: *SurfaceHub,
        text: []const u8,
        client_id: []const u8,
        submission_id: ?[]const u8,
    ) SubmitError!SubmitResult {
        return self.submitWithAttachments(text, client_id, submission_id, &.{});
    }

    pub fn submitWithAttachments(
        self: *SurfaceHub,
        text: []const u8,
        client_id: []const u8,
        submission_id: ?[]const u8,
        attachments: []const UploadedAttachmentView,
    ) SubmitError!SubmitResult {
        const identity: ?idempotency.Identity = if (submission_id) |sid| (if (sid.len != 0) .{
            .key = try idempotency.fingerprint(self.allocator, .{ client_id, sid }),
            .request = try idempotency.fingerprint(self.allocator, .{ text, attachments }),
        } else null) else null;
        return self.submitWithIdentity(text, client_id, submission_id, attachments, identity);
    }

    pub fn submitWithIdentity(
        self: *SurfaceHub,
        text: []const u8,
        client_id: []const u8,
        submission_id: ?[]const u8,
        attachments: []const UploadedAttachmentView,
        identity: ?idempotency.Identity,
    ) SubmitError!SubmitResult {
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();

        self.mutex.lockUncancelable(self.io);
        var should_wake = false;
        const result: SubmitResult = blk: {
            defer self.mutex.unlock(self.io);

            const store = self.submit_store orelse &self.transient_store;
            if (identity) |key| if (try store.findSubmitReceipt(key)) |saved| break :blk saved;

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

            const out: SubmitResult = .{
                .accepted = true,
                .seq = final_seq,
                .draft_rev = next_draft_rev,
                .entry_id = entry_id,
            };
            const commit: SubmitCommit = .{ .store = store, .identity = identity, .receipt = out };
            if (self.callbacks.ctx != null and self.callbacks.on_submit != null) {
                if (!try self.callbacks.on_submit.?(self.callbacks.ctx.?, text, attachments, client_id, commit)) {
                    break :blk .{
                        .accepted = false,
                        .seq = self.seq,
                        .draft_rev = self.draft.rev,
                        .entry_id = 0,
                    };
                }
            } else try commit.persist();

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

            const entry_jseq = self.next_journal_seq;
            self.next_journal_seq += 1;
            self.next_entry_id += 1;
            self.entries.appendAssumeCapacity(.{
                .id = entry_id,
                .journal_seq = entry_jseq,
                .role = entry_role,
                .text = entry_text,
                .ts_ms = now_ms,
                .submission_id = entry_sid,
                .attachments = entry_attachments,
            });
            self.trimEntriesLocked();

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
        return self.appendEntryInternal(role, text, delegation_id, false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
    }

    pub fn setTranscriptJournal(self: *SurfaceHub, journal: ?*event_log.SessionWriter) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.transcript_journal = journal;
    }

    pub fn appendExternalTriggerGoal(self: *SurfaceHub, text: []const u8) !void {
        _ = try self.appendEntryInternal("user", text, null, true);
    }

    fn appendEntryInternal(
        self: *SurfaceHub,
        role: []const u8,
        text: []const u8,
        delegation_id: ?[]const u8,
        persist_trigger_goal: bool,
    ) (Allocator.Error || event_log.WriteError || error{NoTranscriptJournal})!u64 {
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
            if (persist_trigger_goal) {
                const journal = self.transcript_journal orelse return error.NoTranscriptJournal;
                _ = try journal.append(.{ .external_trigger_goal = .{ .text = text } });
            }
            const entry_jseq: ?u64 = if (isJournalableRole(role_copy, delegation_copy)) blk_jseq: {
                const jseq = self.next_journal_seq;
                self.next_journal_seq += 1;
                break :blk_jseq jseq;
            } else null;
            self.next_entry_id += 1;
            self.entries.appendAssumeCapacity(.{
                .id = id,
                .journal_seq = entry_jseq,
                .role = role_copy,
                .text = text_copy,
                .ts_ms = now_ms,
                .delegation_id = delegation_copy,
            });
            if (std.mem.eql(u8, role, "assistant")) {
                self.streaming_text.clearRetainingCapacity();
            } else if (std.mem.eql(u8, role, "reasoning")) {
                self.streaming_reasoning.clearRetainingCapacity();
            }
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
            self.evicted_entry_count = 0;
            self.evicted_journalable_count = 0;
            self.next_journal_seq = 0;
            if (self.journal_anchor) |anchor| {
                anchor.deinit(self.allocator);
                self.journal_anchor = null;
            }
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
        return self.publishWorkUpdateWithMeta(counts_raw_json, jobs_raw_json, "[]", null);
    }

    pub fn publishWorkUpdateWithMeta(
        self: *SurfaceHub,
        counts_raw_json: []const u8,
        jobs_raw_json: []const u8,
        spaces_raw_json: []const u8,
        resolution: ?ResolutionMetadata,
    ) Allocator.Error!void {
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
                .spaces = stdio_rpc.RawJson{ .raw = spaces_raw_json },
                .places = stdio_rpc.RawJson{ .raw = spaces_raw_json },
                .resolution = resolution,
            });
            defer self.allocator.free(event_line);
            self.seq = next_seq;
            const coalesce: CoalesceKind = if (resolution != null) .none else .work_update;
            self.broadcastCoalescedLocked(event_line, coalesce);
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

    pub fn setSideChatBridge(self: *SurfaceHub, bridge: ?SideChatBridge) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.side_chat_bridge = bridge;
    }

    pub fn getSideChatBridge(self: *SurfaceHub) ?SideChatBridge {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.side_chat_bridge;
    }

    fn encodeSideChatsSnapshotUnlocked(self: *SurfaceHub, allocator: Allocator) Allocator.Error![]u8 {
        const bridge = self.getSideChatBridge() orelse return allocator.dupe(u8, "[]");
        return bridge.on_snapshot_array(bridge.ctx, allocator);
    }

    pub fn publishSideChatEvent(self: *SurfaceHub, event_type: []const u8, payload_raw_json: []const u8) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            const next_seq = self.seq + 1;
            const trimmed = std.mem.trim(u8, payload_raw_json, " \t\r\n");
            const event_line = blk: {
                if (trimmed.len >= 2 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') {
                    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
                    if (inner.len > 0) {
                        break :blk try std.fmt.allocPrint(self.allocator, "{{\"type\":\"{s}\",\"seq\":{d},{s}}}\n", .{
                            event_type,
                            next_seq,
                            inner,
                        });
                    }
                }
                break :blk try stdio_rpc.encodeJsonLine(self.allocator, .{
                    .type = event_type,
                    .seq = next_seq,
                });
            };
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

    fn trimEntriesLocked(self: *SurfaceHub) void {
        if (self.entries.items.len <= max_transcript_entries) return;
        const overflow = self.entries.items.len - max_transcript_entries;
        self.evicted_entry_count += overflow;
        for (self.entries.items[0..overflow]) |entry| {
            if (entry.journal_seq != null) self.evicted_journalable_count += 1;
            entry.deinit(self.allocator);
        }
        const remaining = self.entries.items.len - overflow;
        std.mem.copyForwards(TranscriptEntry, self.entries.items[0..remaining], self.entries.items[overflow..]);
        self.entries.items.len = remaining;
    }

    fn activeSubscriberCountLocked(self: *const SurfaceHub) usize {
        var active: usize = 0;
        for (self.subscribers.items) |sub| {
            if (!sub.evicted) active += 1;
        }
        return active;
    }

    fn resolveSurfaceLabelLocked(self: *const SurfaceHub, client_id: []const u8) []const u8 {
        if (client_id.len == 0) return "";
        for (self.subscribers.items) |sub| {
            if (!sub.evicted and std.mem.eql(u8, sub.client_id, client_id)) {
                return sub.surface_label;
            }
        }
        return SurfaceKind.inferFromClientId(client_id).defaultLabel();
    }

    fn collectSurfaceViewsLocked(self: *const SurfaceHub, allocator: Allocator) Allocator.Error![]SurfaceView {
        const count = self.activeSubscriberCountLocked();
        const views = try allocator.alloc(SurfaceView, count);
        var idx: usize = 0;
        for (self.subscribers.items) |sub| {
            if (!sub.evicted) {
                views[idx] = .{
                    .client_id = sub.client_id,
                    .kind = @tagName(sub.surface_kind),
                    .label = sub.surface_label,
                };
                idx += 1;
            }
        }
        return views;
    }

    fn broadcastPresenceLocked(self: *SurfaceHub, skip_sub_id: ?u64) void {
        const views = self.collectSurfaceViewsLocked(self.allocator) catch return;
        defer self.allocator.free(views);
        const next_seq = self.seq + 1;
        const line = stdio_rpc.encodeJsonLine(self.allocator, .{
            .type = "presence_update",
            .seq = next_seq,
            .surface_count = views.len,
            .surfaces = views,
        }) catch return;
        defer self.allocator.free(line);
        self.seq = next_seq;
        for (self.subscribers.items) |*sub| {
            if (sub.evicted) continue;
            if (skip_sub_id) |skip| {
                if (sub.id == skip) continue;
            }
            if (sub.hasPendingWrite()) sub.flushNonBlocking(self.allocator);
            if (sub.enqueueWithKind(self.allocator, line, .presence_update)) {
                sub.flushNonBlocking(self.allocator);
            }
        }
    }

    fn encodeSnapshotLocked(
        self: *const SurfaceHub,
        work_raw_json: []const u8,
        spaces_raw_json: []const u8,
        side_chats_raw_json: []const u8,
        scheduler_owner: bool,
        snapshot_limit_override: ?usize,
        journal_probe: SnapshotJournalProbe,
    ) Allocator.Error![]u8 {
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
        const limit = if (snapshot_limit_override) |override|
            @max(@as(usize, 1), @min(override, max_transcript_entries))
        else
            @max(@as(usize, 1), self.snapshot_entry_limit);
        const slice_start = if (self.entries.items.len > limit) self.entries.items.len - limit else 0;
        const visible = self.entries.items[slice_start..];

        const entries = try self.allocator.alloc(EntryView, visible.len);
        defer self.allocator.free(entries);
        for (visible, 0..) |e, idx| {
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

        const has_more = slice_start > 0 or journal_probe.has_earlier;
        const oldest_entry_id: ?u64 = if (visible.len > 0) visible[0].id else null;
        var cursor_buf: [192]u8 = undefined;
        const oldest_cursor: ?[]const u8 = if (oldest_entry_id) |oid| blk_cur: {
            if (journal_probe.oldest_cursor_target) |target| {
                if (target.entry_id == oid) {
                    break :blk_cur std.fmt.bufPrint(&cursor_buf, "m:{d}:j:{s}:{d}", .{
                        oid,
                        target.session_id,
                        target.record_offset,
                    }) catch std.fmt.bufPrint(&cursor_buf, "{d}", .{oid}) catch null;
                }
            }
            break :blk_cur std.fmt.bufPrint(&cursor_buf, "{d}", .{oid}) catch null;
        } else null;

        const surfaces = try self.collectSurfaceViewsLocked(self.allocator);
        defer self.allocator.free(surfaces);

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
            .has_more = has_more,
            .has_earlier = has_more,
            .oldest_cursor = oldest_cursor,
            .oldest_entry_id = oldest_entry_id,
            .spaces = stdio_rpc.RawJson{ .raw = spaces_raw_json },
            .places = stdio_rpc.RawJson{ .raw = spaces_raw_json },
            .surfaces = surfaces,
            .surface_count = surfaces.len,
            .work = stdio_rpc.RawJson{ .raw = work_raw_json },
            .side_chats = stdio_rpc.RawJson{ .raw = side_chats_raw_json },
            .draft = .{
                .text = self.draft.text,
                .cursor = self.draft.cursor,
                .rev = self.draft.rev,
                .origin_client_id = self.draft.origin_client_id,
                .origin_label = self.resolveSurfaceLabelLocked(self.draft.origin_client_id),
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

    fn probeSnapshotJournalInfoUnlocked(
        self: *SurfaceHub,
        allocator: Allocator,
        snapshot_limit_override: ?usize,
    ) Allocator.Error!SnapshotJournalProbe {
        const ProbeMeta = struct {
            assistant_dir: []u8,
            anchors: []MemAnchorEntry,
            evicted_journalable_count: u64,
            journal_anchor: ?JournalRecordAnchor,
            slice_start: usize,
            oldest_visible_id: ?u64,

            fn deinit(meta: @This(), alloc: Allocator) void {
                alloc.free(meta.assistant_dir);
                for (meta.anchors) |a| a.deinit(alloc);
                alloc.free(meta.anchors);
                if (meta.journal_anchor) |a| a.deinit(alloc);
            }
        };

        const meta: ProbeMeta = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const effective_limit = if (snapshot_limit_override) |override|
                @max(@as(usize, 1), @min(override, max_transcript_entries))
            else
                @max(@as(usize, 1), self.snapshot_entry_limit);
            const slice_start = if (self.entries.items.len > effective_limit)
                self.entries.items.len - effective_limit
            else
                0;

            const assistant_dir_copy = try allocator.dupe(u8, self.assistant_dir_path);
            errdefer allocator.free(assistant_dir_copy);

            const anchor_copy: ?JournalRecordAnchor = if (self.journal_anchor) |a|
                try a.clone(allocator)
            else
                null;
            errdefer if (anchor_copy) |a| a.deinit(allocator);

            const anchors = try allocator.alloc(MemAnchorEntry, self.entries.items.len);
            var copied: usize = 0;
            errdefer {
                for (anchors[0..copied]) |a| a.deinit(allocator);
                allocator.free(anchors);
            }
            for (self.entries.items, 0..) |e, idx| {
                const role_copy = try allocator.dupe(u8, e.role);
                errdefer allocator.free(role_copy);
                const text_copy = try allocator.dupe(u8, e.text);
                errdefer allocator.free(text_copy);
                const del_copy = if (e.delegation_id) |d| try allocator.dupe(u8, d) else null;
                errdefer if (del_copy) |d| allocator.free(d);
                anchors[idx] = .{
                    .id = e.id,
                    .journal_seq = e.journal_seq,
                    .role = role_copy,
                    .text = text_copy,
                    .ts_ms = e.ts_ms,
                    .delegation_id = del_copy,
                };
                copied += 1;
            }
            break :blk .{
                .assistant_dir = assistant_dir_copy,
                .anchors = anchors,
                .evicted_journalable_count = self.evicted_journalable_count,
                .journal_anchor = anchor_copy,
                .slice_start = slice_start,
                .oldest_visible_id = if (slice_start < self.entries.items.len)
                    self.entries.items[slice_start].id
                else
                    null,
            };
        };
        defer meta.deinit(allocator);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const journal = try scanJournalChain(aa, self.io, meta.assistant_dir);
        if (journal.len == 0) return .{};

        const seam = try computeJournalSeamForSlice(
            aa,
            journal,
            meta.anchors,
            meta.evicted_journalable_count,
            meta.journal_anchor,
        );
        self.maybeUpdateJournalAnchorFromSlice(journal, seam, meta.anchors);

        var target_opt: ?JournalCursorTarget = null;
        if (meta.oldest_visible_id) |oid| {
            if (meta.slice_start < meta.anchors.len) {
                if (findJournalTargetForSliceIndex(journal, seam, meta.anchors, meta.slice_start)) |target| {
                    target_opt = .{
                        .entry_id = oid,
                        .session_id = try allocator.dupe(u8, target.session_id),
                        .record_offset = target.record_offset,
                    };
                }
            }
        }
        return .{
            .has_earlier = seam > 0,
            .oldest_cursor_target = target_opt,
        };
    }

    fn recordJournalAnchor(
        self: *SurfaceHub,
        entry_id: u64,
        journal_seq: u64,
        session_id: []const u8,
        record_offset: event_log.Offset,
    ) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.entries.items.len == 0 or self.next_journal_seq <= journal_seq) return;
        if (self.journal_anchor) |existing| {
            if (existing.entry_id >= entry_id) return;
        }
        const sid_copy = self.allocator.dupe(u8, session_id) catch return;
        if (self.journal_anchor) |old| old.deinit(self.allocator);
        self.journal_anchor = .{
            .session_id = sid_copy,
            .record_offset = record_offset,
            .entry_id = entry_id,
            .journal_seq = journal_seq,
        };
    }

    fn maybeUpdateJournalAnchorFromSlice(
        self: *SurfaceHub,
        journal: []const JournalTranscriptItem,
        seam: usize,
        items: anytype,
    ) void {
        if (seam >= journal.len) return;
        for (items) |e| {
            const jseq = e.journal_seq orelse continue;
            if (std.mem.eql(u8, journal[seam].role, e.role) and std.mem.eql(u8, journal[seam].text, e.text)) {
                self.recordJournalAnchor(e.id, jseq, journal[seam].session_id, journal[seam].record_offset);
            }
            return;
        }
    }

    fn copyEntriesForPagination(self: *SurfaceHub, allocator: Allocator) Allocator.Error!PaginationSnapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const dir_copy = try allocator.dupe(u8, self.assistant_dir_path);
        errdefer allocator.free(dir_copy);

        const anchor_copy: ?JournalRecordAnchor = if (self.journal_anchor) |a|
            try a.clone(allocator)
        else
            null;
        errdefer if (anchor_copy) |a| a.deinit(allocator);

        const entries = try allocator.alloc(TranscriptEntry, self.entries.items.len);
        var count: usize = 0;
        errdefer {
            for (entries[0..count]) |e| e.deinit(allocator);
            allocator.free(entries);
        }
        for (self.entries.items, 0..) |e, idx| {
            const role = try allocator.dupe(u8, e.role);
            errdefer allocator.free(role);
            const text = try allocator.dupe(u8, e.text);
            errdefer allocator.free(text);
            const did = if (e.delegation_id) |d| try allocator.dupe(u8, d) else null;
            errdefer if (did) |d| allocator.free(d);
            const sid = if (e.submission_id) |s| try allocator.dupe(u8, s) else null;
            errdefer if (sid) |s| allocator.free(s);
            const card = if (e.tool_card) |c| try c.clone(allocator) else null;
            errdefer if (card) |c| c.deinit(allocator);
            const atts = try cloneOwnedAttachments(allocator, e.attachments);
            entries[idx] = .{
                .id = e.id,
                .journal_seq = e.journal_seq,
                .role = role,
                .text = text,
                .ts_ms = e.ts_ms,
                .delegation_id = did,
                .submission_id = sid,
                .tool_card = card,
                .attachments = atts,
            };
            count += 1;
        }
        return .{
            .assistant_dir = dir_copy,
            .entries = entries,
            .evicted_journalable_count = self.evicted_journalable_count,
            .journal_anchor = anchor_copy,
        };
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
        var removed_any = false;
        var i: usize = 0;
        while (i < self.subscribers.items.len) {
            if (self.subscribers.items[i].evicted) {
                var removed = self.subscribers.swapRemove(i);
                removed.deinit(self.allocator);
                removed_any = true;
            } else {
                i += 1;
            }
        }
        if (removed_any and self.activeSubscriberCountLocked() > 0 and !self.stopping.load(.acquire)) {
            self.broadcastPresenceLocked(null);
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

const SurfaceView = struct {
    client_id: []const u8,
    kind: []const u8,
    label: []const u8,
};

const JournalRecordAnchor = struct {
    session_id: []u8,
    record_offset: event_log.Offset,
    entry_id: u64,
    journal_seq: u64,

    fn clone(self: JournalRecordAnchor, allocator: Allocator) Allocator.Error!JournalRecordAnchor {
        return .{
            .session_id = try allocator.dupe(u8, self.session_id),
            .record_offset = self.record_offset,
            .entry_id = self.entry_id,
            .journal_seq = self.journal_seq,
        };
    }

    fn deinit(self: JournalRecordAnchor, allocator: Allocator) void {
        allocator.free(self.session_id);
    }
};

const JournalCursorTarget = struct {
    entry_id: u64,
    session_id: []u8,
    record_offset: event_log.Offset,

    fn deinit(self: JournalCursorTarget, allocator: Allocator) void {
        allocator.free(self.session_id);
    }
};

const SnapshotJournalProbe = struct {
    has_earlier: bool = false,
    oldest_cursor_target: ?JournalCursorTarget = null,

    fn deinit(self: SnapshotJournalProbe, allocator: Allocator) void {
        if (self.oldest_cursor_target) |target| target.deinit(allocator);
    }
};

const PaginationSnapshot = struct {
    assistant_dir: []u8,
    entries: []TranscriptEntry,
    evicted_journalable_count: u64 = 0,
    journal_anchor: ?JournalRecordAnchor = null,

    fn deinit(self: PaginationSnapshot, allocator: Allocator) void {
        allocator.free(self.assistant_dir);
        for (self.entries) |e| e.deinit(allocator);
        allocator.free(self.entries);
        if (self.journal_anchor) |anchor| anchor.deinit(allocator);
    }
};

const MemAnchorEntry = struct {
    id: u64,
    journal_seq: ?u64 = null,
    role: []u8,
    text: []u8,
    ts_ms: i64,
    delegation_id: ?[]u8 = null,

    fn deinit(self: MemAnchorEntry, allocator: Allocator) void {
        allocator.free(self.role);
        allocator.free(self.text);
        if (self.delegation_id) |d| allocator.free(d);
    }
};

const TranscriptCursor = union(enum) {
    latest,
    memory: u64,
    memory_bound: struct {
        entry_id: u64,
        session_id: []const u8,
        record_offset: event_log.Offset,
    },
    journal: u64,
    journal_bound: struct {
        ordinal: u64,
        session_id: []const u8,
        record_offset: event_log.Offset,
    },
};

fn parseTranscriptCursor(raw_opt: ?[]const u8) error{InvalidCursor}!TranscriptCursor {
    const raw = raw_opt orelse return .latest;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .latest;
    if (std.mem.startsWith(u8, trimmed, "m:")) {
        const rest = trimmed["m:".len..];
        const j_sep = std.mem.indexOf(u8, rest, ":j:") orelse return error.InvalidCursor;
        const id = std.fmt.parseInt(u64, rest[0..j_sep], 10) catch return error.InvalidCursor;
        const j_part = rest[j_sep + ":j:".len ..];
        const off_sep = std.mem.indexOfScalar(u8, j_part, ':') orelse return error.InvalidCursor;
        const sid = j_part[0..off_sep];
        if (!event_log.isValidSessionId(sid)) return error.InvalidCursor;
        const off_raw = j_part[off_sep + 1 ..];
        if (std.mem.indexOfScalar(u8, off_raw, ':') != null) return error.InvalidCursor;
        const record_offset = std.fmt.parseInt(event_log.Offset, off_raw, 10) catch return error.InvalidCursor;
        return .{ .memory_bound = .{
            .entry_id = id,
            .session_id = sid,
            .record_offset = record_offset,
        } };
    }
    if (std.mem.startsWith(u8, trimmed, "j:")) {
        const rest = trimmed["j:".len..];
        if (std.mem.indexOfScalar(u8, rest, ':')) |first_colon| {
            const ord = std.fmt.parseInt(u64, rest[0..first_colon], 10) catch return error.InvalidCursor;
            const after_ord = rest[first_colon + 1 ..];
            const second_colon = std.mem.indexOfScalar(u8, after_ord, ':') orelse return error.InvalidCursor;
            const sid = after_ord[0..second_colon];
            if (!event_log.isValidSessionId(sid)) return error.InvalidCursor;
            const off_raw = after_ord[second_colon + 1 ..];
            if (std.mem.indexOfScalar(u8, off_raw, ':') != null) return error.InvalidCursor;
            const record_offset = std.fmt.parseInt(event_log.Offset, off_raw, 10) catch return error.InvalidCursor;
            return .{ .journal_bound = .{
                .ordinal = ord,
                .session_id = sid,
                .record_offset = record_offset,
            } };
        }
        const ordinal = std.fmt.parseInt(u64, rest, 10) catch return error.InvalidCursor;
        return .{ .journal = ordinal };
    }
    if (std.mem.startsWith(u8, trimmed, "mem:")) {
        const id = std.fmt.parseInt(u64, trimmed["mem:".len..], 10) catch return error.InvalidCursor;
        return .{ .memory = id };
    }
    const id = std.fmt.parseInt(u64, trimmed, 10) catch return error.InvalidCursor;
    if (id >= journal_entry_id_base + 1) {
        return .{ .journal = id - journal_entry_id_base - 1 };
    }
    return .{ .memory = id };
}

const JournalTranscriptItem = struct {
    session_id: []const u8,
    record_offset: event_log.Offset,
    ordinal: usize = 0,
    role: []const u8,
    text: []const u8,
    ts_ms: i64,
    delegation_id: ?[]const u8 = null,
    tool_card: ?ToolCardView = null,
};

const PageEntryView = struct {
    id: u64,
    role: []const u8,
    text: []const u8,
    ts_ms: i64,
    delegation_id: ?[]const u8 = null,
    submission_id: ?[]const u8 = null,
    tool_card: ?ToolCardView = null,
    attachments: ?[]const UploadedAttachment = null,
};

fn makeEntryView(e: TranscriptEntry) PageEntryView {
    return .{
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

fn makeJournalEntryView(item: JournalTranscriptItem, ordinal: usize) PageEntryView {
    return .{
        .id = journal_entry_id_base + @as(u64, @intCast(ordinal)) + 1,
        .role = item.role,
        .text = item.text,
        .ts_ms = item.ts_ms,
        .delegation_id = item.delegation_id,
        .submission_id = null,
        .tool_card = item.tool_card,
        .attachments = null,
    };
}

const JournalScan = struct {
    allocator: Allocator,
    session_id: []const u8,
    forked_from: ?[]const u8 = null,
    advisory_turns: std.AutoHashMapUnmanaged(event_log.Offset, void) = .empty,
    items: std.ArrayList(JournalTranscriptItem) = .empty,

    handback_keys: std.ArrayList(event_log.HandbackKey) = .empty,

    fn appendAssistant(self: *JournalScan, offset: event_log.Offset, timestamp_ms: i64, text: []const u8, keys: []const event_log.HandbackKey) !void {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
        var new_receipt = keys.len == 0;
        for (keys) |key| {
            for (self.handback_keys.items) |prior| {
                if (prior.rev == key.rev and std.mem.eql(u8, prior.id, key.id)) break;
            } else {
                try self.handback_keys.ensureUnusedCapacity(self.allocator, 1);
                self.handback_keys.appendAssumeCapacity(.{ .id = try self.allocator.dupe(u8, key.id), .rev = key.rev });
                new_receipt = true;
            }
        }
        if (!new_receipt) return;
        try self.items.ensureUnusedCapacity(self.allocator, 1);
        self.items.appendAssumeCapacity(.{
            .session_id = self.session_id,
            .record_offset = offset,
            .role = "assistant",
            .text = try self.allocator.dupe(u8, text),
            .ts_ms = timestamp_ms,
        });
    }

    fn appendUser(self: *JournalScan, offset: event_log.Offset, timestamp_ms: i64, text: []const u8) !void {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
        try self.items.ensureUnusedCapacity(self.allocator, 1);
        self.items.appendAssumeCapacity(.{
            .session_id = self.session_id,
            .record_offset = offset,
            .role = "user",
            .text = try self.allocator.dupe(u8, text),
            .ts_ms = timestamp_ms,
        });
    }

    fn onRecord(self: *JournalScan, offset: event_log.Offset, rec: event_log.Record) anyerror!void {
        switch (rec.event) {
            .session_start => |meta| {
                if (self.forked_from == null) {
                    if (meta.forked_from) |parent| {
                        if (event_log.isValidSessionId(parent)) {
                            self.forked_from = try self.allocator.dupe(u8, parent);
                        }
                    }
                }
            },
            .user_request => |req| {
                if (req.source == .scheduled_wake) {
                    try self.advisory_turns.put(self.allocator, offset, {});
                    return;
                }
                if (std.mem.trim(u8, req.text, " \t\r\n").len > 0) {
                    try self.appendUser(offset, rec.timestamp_ms, req.text);
                } else if (req.images.len > 0) {
                    try self.items.ensureUnusedCapacity(self.allocator, 1);
                    self.items.appendAssumeCapacity(.{
                        .session_id = self.session_id,
                        .record_offset = offset,
                        .role = "user",
                        .text = try self.allocator.dupe(u8, ""),
                        .ts_ms = rec.timestamp_ms,
                    });
                }
            },
            .external_trigger_goal => |goal| try self.appendUser(offset, rec.timestamp_ms, goal.text),
            .model_reply => |reply| {
                if (rec.turn_id orelse reply.request) |turn| {
                    if (self.advisory_turns.contains(turn)) return;
                }
                if (reply.kind == .answer or reply.handback_keys.len != 0) {
                    try self.appendAssistant(offset, rec.timestamp_ms, reply.fork_text orelse reply.text, reply.handback_keys);
                }
            },
            .handback_report => |report| try self.appendAssistant(offset, rec.timestamp_ms, report.text, report.keys),
            .delegation_queued => |ev| {
                try self.items.ensureUnusedCapacity(self.allocator, 1);
                const text = try ev.queued.formatLabel(self.allocator);
                errdefer self.allocator.free(text);
                const delegation_id = try self.allocator.dupe(u8, ev.queued.id);
                self.items.appendAssumeCapacity(.{
                    .session_id = self.session_id,
                    .record_offset = offset,
                    .role = "delegation_queued",
                    .text = text,
                    .ts_ms = rec.timestamp_ms,
                    .delegation_id = delegation_id,
                });
            },
            else => {},
        }
    }
};

fn scanJournalChain(allocator: Allocator, io: Io, assistant_dir_path: []const u8) Allocator.Error![]JournalTranscriptItem {
    if (assistant_dir_path.len == 0) return &.{};
    var dir = std.Io.Dir.openDirAbsolute(io, assistant_dir_path, .{}) catch return &.{};
    defer dir.close(io);

    const ids = event_log.listSessionIds(allocator, io, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    if (ids.len == 0) return &.{};

    var sessions_dir = event_log.Log.openSessionsDirReadOnly(io, dir) catch return &.{};
    defer sessions_dir.close(io);

    var read_buf: std.ArrayList(u8) = .empty;
    var line_arena = std.heap.ArenaAllocator.init(allocator);
    defer line_arena.deinit();

    var latest_id: ?[]const u8 = null;
    var latest_scan: JournalScan = .{ .allocator = allocator, .session_id = "" };

    var idx = ids.len;
    while (idx > 0) {
        idx -= 1;
        var scan: JournalScan = .{ .allocator = allocator, .session_id = ids[idx] };
        event_log.Log.scanSessionFile(
            allocator,
            io,
            sessions_dir,
            ids[idx],
            &read_buf,
            &line_arena,
            &scan,
            JournalScan.onRecord,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (scan.items.items.len > 0) {
            latest_id = ids[idx];
            latest_scan = scan;
            break;
        }
    }
    const start_id = latest_id orelse return &.{};

    var segments: std.ArrayList([]const JournalTranscriptItem) = .empty;
    var visited: std.ArrayList([]const u8) = .empty;
    try visited.append(allocator, start_id);
    try segments.append(allocator, latest_scan.items.items);

    var next_parent = latest_scan.forked_from;
    var depth: usize = 1;
    while (next_parent) |parent_id| : (depth += 1) {
        if (depth >= max_journal_chain_depth) break;
        var seen = false;
        for (visited.items) |v| {
            if (std.mem.eql(u8, v, parent_id)) {
                seen = true;
                break;
            }
        }
        if (seen) break;
        try visited.append(allocator, parent_id);

        var ancestor: JournalScan = .{ .allocator = allocator, .session_id = parent_id };
        event_log.Log.scanSessionFile(
            allocator,
            io,
            sessions_dir,
            parent_id,
            &read_buf,
            &line_arena,
            &ancestor,
            JournalScan.onRecord,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break,
        };
        try segments.append(allocator, ancestor.items.items);
        next_parent = ancestor.forked_from;
    }

    var combined: std.ArrayList(JournalTranscriptItem) = .empty;
    var seg_i = segments.items.len;
    while (seg_i > 0) {
        seg_i -= 1;
        try combined.appendSlice(allocator, segments.items[seg_i]);
    }
    for (combined.items, 0..) |*item, ord| {
        item.ordinal = ord;
    }
    return combined.items;
}

fn isJournalableRole(role: []const u8, delegation_id: ?[]const u8) bool {
    return std.mem.eql(u8, role, "user") or
        std.mem.eql(u8, role, "assistant") or
        std.mem.eql(u8, role, "delegation_queued") or
        (std.mem.eql(u8, role, "notice") and delegation_id != null);
}

const SeamMemItem = struct {
    journal_seq: ?u64,
    role: []const u8,
    text: []const u8,
    ts_ms: i64,
};

fn journalMatchesMemSlice(
    journal: []const JournalTranscriptItem,
    pos: usize,
    mem_items: []const SeamMemItem,
    len: usize,
) bool {
    if (len == 0 or pos + len > journal.len or len > mem_items.len) return false;
    for (0..len) |i| {
        if (!std.mem.eql(u8, journal[pos + i].role, mem_items[i].role) or
            !std.mem.eql(u8, journal[pos + i].text, mem_items[i].text))
        {
            return false;
        }
    }
    return true;
}

fn findJournalIndexByIdentity(
    journal: []const JournalTranscriptItem,
    session_id: []const u8,
    record_offset: event_log.Offset,
) ?usize {
    for (journal, 0..) |item, idx| {
        if (item.record_offset == record_offset and std.mem.eql(u8, item.session_id, session_id)) {
            return idx;
        }
    }
    return null;
}

fn computeJournalSeam(
    journal: []const JournalTranscriptItem,
    mem_journalable: []const SeamMemItem,
    evicted_journalable_count: u64,
    journal_anchor: ?JournalRecordAnchor,
    first_mem_ts: i64,
    has_mem_entries: bool,
) usize {
    if (journal.len == 0) return 0;
    if (!has_mem_entries) return journal.len;

    if (mem_journalable.len > 0) {
        if (journal_anchor) |anchor| {
            if (mem_journalable[0].journal_seq) |first_jseq| {
                if (first_jseq >= anchor.journal_seq) {
                    if (findJournalIndexByIdentity(journal, anchor.session_id, anchor.record_offset)) |anchor_idx| {
                        const delta_u64 = first_jseq - anchor.journal_seq;
                        const delta: usize = @intCast(@min(delta_u64, @as(u64, std.math.maxInt(usize))));
                        const candidate = anchor_idx +| delta;
                        if (candidate <= journal.len) {
                            const overlap = @min(mem_journalable.len, journal.len - candidate);
                            if (overlap == 0 or
                                journalMatchesMemSlice(journal, candidate, mem_journalable, overlap) or
                                journalMatchesMemSlice(journal, candidate, mem_journalable, 1))
                            {
                                return candidate;
                            }
                        }
                    }
                }
            }
        }

        if (journal.len >= mem_journalable.len) {
            const tail_pos = journal.len - mem_journalable.len;
            if (journalMatchesMemSlice(journal, tail_pos, mem_journalable, mem_journalable.len)) {
                return tail_pos;
            }
        }

        if (evicted_journalable_count > 0 and evicted_journalable_count <= journal.len) {
            const evicted_pos: usize = @intCast(evicted_journalable_count);
            const overlap = @min(mem_journalable.len, journal.len - evicted_pos);
            if (overlap > 0 and
                (journalMatchesMemSlice(journal, evicted_pos, mem_journalable, overlap) or
                    (overlap >= 2 and journalMatchesMemSlice(journal, evicted_pos, mem_journalable, 2))))
            {
                return evicted_pos;
            }
        }

        if (journal.len >= mem_journalable.len) {
            var pos = journal.len - mem_journalable.len;
            while (pos > 0) {
                pos -= 1;
                if (journalMatchesMemSlice(journal, pos, mem_journalable, mem_journalable.len)) {
                    return pos;
                }
            }
        }

        const max_overlap = @min(journal.len, mem_journalable.len);
        var overlap = max_overlap;
        while (overlap > 0) : (overlap -= 1) {
            const pos = journal.len - overlap;
            if (journalMatchesMemSlice(journal, pos, mem_journalable, overlap)) {
                return pos;
            }
        }

        if (mem_journalable.len >= 2) {
            var best_pos: usize = 0;
            var best_len: usize = 0;
            var pos = journal.len;
            while (pos > 0) {
                pos -= 1;
                if (!journalMatchesMemSlice(journal, pos, mem_journalable, 1)) continue;
                const limit = @min(journal.len - pos, mem_journalable.len);
                var matched: usize = 1;
                while (matched < limit and journalMatchesMemSlice(journal, pos + matched, mem_journalable[matched..], 1)) {
                    matched += 1;
                }
                if (matched > best_len) {
                    best_len = matched;
                    best_pos = pos;
                }
            }
            if (best_len >= 2) {
                return best_pos;
            }
        }
    }

    if (first_mem_ts > 0) {
        var prefix: usize = 0;
        while (prefix < journal.len) : (prefix += 1) {
            if (journal[prefix].ts_ms > 0 and journal[prefix].ts_ms < first_mem_ts) continue;
            break;
        }
        return prefix;
    }

    return 0;
}

fn computeJournalSeamForSlice(
    allocator: Allocator,
    journal: []const JournalTranscriptItem,
    items: anytype,
    evicted_journalable_count: u64,
    journal_anchor: ?JournalRecordAnchor,
) Allocator.Error!usize {
    if (journal.len == 0) return 0;
    if (items.len == 0) return journal.len;

    var mem_j: std.ArrayList(SeamMemItem) = .empty;
    for (items) |e| {
        if (e.journal_seq == null) continue;
        try mem_j.append(allocator, .{
            .journal_seq = e.journal_seq,
            .role = e.role,
            .text = e.text,
            .ts_ms = e.ts_ms,
        });
    }
    return computeJournalSeam(
        journal,
        mem_j.items,
        evicted_journalable_count,
        journal_anchor,
        items[0].ts_ms,
        true,
    );
}

fn findJournalTargetForSliceIndex(
    journal: []const JournalTranscriptItem,
    seam: usize,
    items: anytype,
    idx: usize,
) ?JournalTranscriptItem {
    if (idx >= items.len or journal.len == 0) return null;
    var j_before: usize = 0;
    for (items[0..idx]) |e| {
        if (e.journal_seq != null) j_before += 1;
    }
    const target_j = seam + j_before;
    if (target_j >= journal.len) return null;

    var k = idx;
    while (k < items.len) : (k += 1) {
        if (items[k].journal_seq == null) continue;
        if (std.mem.eql(u8, journal[target_j].role, items[k].role) and
            std.mem.eql(u8, journal[target_j].text, items[k].text))
        {
            return journal[target_j];
        }
        return null;
    }
    return null;
}

fn findMemIndexForJournalOrdinal(
    entries: []const TranscriptEntry,
    seam: usize,
    j_idx: usize,
) ?usize {
    if (j_idx < seam) return null;
    const wanted = j_idx - seam;
    var seen: usize = 0;
    for (entries, 0..) |e, idx| {
        if (e.journal_seq == null) continue;
        if (seen == wanted) return idx;
        seen += 1;
    }
    return null;
}

fn formatMemCursor(
    aa: Allocator,
    journal: []const JournalTranscriptItem,
    seam: usize,
    entries: []const TranscriptEntry,
    mem_idx: usize,
) Allocator.Error![]const u8 {
    if (findJournalTargetForSliceIndex(journal, seam, entries, mem_idx)) |target| {
        return std.fmt.allocPrint(aa, "m:{d}:j:{s}:{d}", .{
            entries[mem_idx].id,
            target.session_id,
            target.record_offset,
        });
    }
    return std.fmt.allocPrint(aa, "{d}", .{entries[mem_idx].id});
}

fn formatJournalCursor(
    aa: Allocator,
    item: JournalTranscriptItem,
    ordinal: usize,
) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(aa, "j:{d}:{s}:{d}", .{
        ordinal,
        item.session_id,
        item.record_offset,
    });
}

fn appendJournalOnlyPage(
    aa: Allocator,
    journal: []const JournalTranscriptItem,
    j_end_raw: usize,
    limit: usize,
    out_views: *std.ArrayList(PageEntryView),
    has_more: *bool,
    oldest_cursor: *?[]const u8,
    oldest_entry_id: *?u64,
) Allocator.Error!void {
    const j_end = @min(j_end_raw, journal.len);
    const j_start = j_end -| limit;
    const j_slice = journal[j_start..j_end];
    for (j_slice, j_start..) |je, j_idx| {
        try out_views.append(aa, makeJournalEntryView(je, j_idx));
    }
    if (j_slice.len > 0) {
        has_more.* = j_start > 0;
        oldest_entry_id.* = journal_entry_id_base + @as(u64, @intCast(j_start)) + 1;
        oldest_cursor.* = try formatJournalCursor(aa, j_slice[0], j_start);
    }
}

fn appendPageEndingAtMemIndex(
    aa: Allocator,
    entries: []const TranscriptEntry,
    journal: []const JournalTranscriptItem,
    seam: usize,
    mem_end: usize,
    limit: usize,
    out_views: *std.ArrayList(PageEntryView),
    has_more: *bool,
    oldest_cursor: *?[]const u8,
    oldest_entry_id: *?u64,
) Allocator.Error!void {
    const mem_start = mem_end -| limit;
    const mem_slice = entries[mem_start..mem_end];
    if (mem_start > 0) {
        for (mem_slice) |e| {
            try out_views.append(aa, makeEntryView(e));
        }
        has_more.* = true;
        oldest_entry_id.* = mem_slice[0].id;
        oldest_cursor.* = try formatMemCursor(aa, journal, seam, entries, mem_start);
        return;
    }

    const journal_prefix = journal[0..seam];
    const need = limit - mem_slice.len;
    const j_start = journal_prefix.len -| need;
    const j_slice = journal_prefix[j_start..];
    for (j_slice, j_start..) |je, j_idx| {
        try out_views.append(aa, makeJournalEntryView(je, j_idx));
    }
    for (mem_slice) |e| {
        try out_views.append(aa, makeEntryView(e));
    }
    if (j_slice.len > 0) {
        has_more.* = j_start > 0;
        oldest_entry_id.* = journal_entry_id_base + @as(u64, @intCast(j_start)) + 1;
        oldest_cursor.* = try formatJournalCursor(aa, j_slice[0], j_start);
    } else if (mem_slice.len > 0) {
        has_more.* = journal_prefix.len > 0;
        oldest_entry_id.* = mem_slice[0].id;
        oldest_cursor.* = try formatMemCursor(aa, journal, seam, entries, 0);
    }
}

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
        fn onSubmit(ctx: *anyopaque, _: []const u8, _: []const UploadedAttachmentView, _: []const u8, _: SubmitCommit) SubmitError!bool {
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

        fn onSubmitAtt(ctx: *anyopaque, prompt: []const u8, atts: []const UploadedAttachmentView, _: []const u8, commit: SubmitCommit) SubmitError!bool {
            try commit.persist();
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
        .on_submit = AttSpy.onSubmitAtt,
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

fn readNextJsonLineForTest(
    allocator: Allocator,
    io: Io,
    fd: std.posix.fd_t,
    buf: *std.ArrayList(u8),
    timeout_ms: usize,
) ![]u8 {
    var chunk: [4096]u8 = undefined;
    var waited: usize = 0;
    while (waited < timeout_ms) : (waited += 5) {
        if (std.mem.indexOfScalar(u8, buf.items, '\n')) |nl| {
            const line = try allocator.dupe(u8, buf.items[0..nl]);
            const rem = buf.items.len - (nl + 1);
            if (rem > 0) std.mem.copyForwards(u8, buf.items[0..rem], buf.items[nl + 1 ..]);
            buf.items.len = rem;
            return line;
        }
        while (true) {
            const n = std.posix.read(fd, &chunk) catch |err| switch (err) {
                error.WouldBlock => break,
                else => return error.Closed,
            };
            if (n == 0) return error.Closed;
            try buf.appendSlice(allocator, chunk[0..n]);
            if (std.mem.indexOfScalar(u8, buf.items, '\n') != null) break;
        }
        if (std.mem.indexOfScalar(u8, buf.items, '\n') != null) continue;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    return error.TimedOut;
}

test "surface hub tracks surface presence on connect, label update, and disconnect" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const hub = try SurfaceHub.start(allocator, io, "/tmp/test-assistant-presence");
    defer hub.stop();

    var fds_a: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds_a));
    defer _ = std.c.close(fds_a[1]);
    setSocketNonBlockingForTest(fds_a[0]);
    setSocketNonBlockingForTest(fds_a[1]);

    var fds_b: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds_b));
    var b_open = true;
    defer if (b_open) {
        _ = std.c.close(fds_b[1]);
    };
    setSocketNonBlockingForTest(fds_b[0]);
    setSocketNonBlockingForTest(fds_b[1]);

    _ = try hub.addSubscriberWithOptions(fds_a[0], .{
        .client_id = "tui-100",
        .surface_kind = .tui,
        .surface_label = "Mac TUI",
    }, "{\"counts\":{},\"jobs\":[]}", true, "");

    var buf_a: std.ArrayList(u8) = .empty;
    defer buf_a.deinit(allocator);
    {
        const line = try readNextJsonLineForTest(allocator, io, fds_a[1], &buf_a, 2000);
        defer allocator.free(line);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("snapshot", obj.get("type").?.string);
        try std.testing.expectEqual(@as(i64, 1), obj.get("surface_count").?.integer);
        const surfs = obj.get("surfaces").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), surfs.len);
        try std.testing.expectEqualStrings("tui", surfs[0].object.get("kind").?.string);
        try std.testing.expectEqualStrings("Mac TUI", surfs[0].object.get("label").?.string);
    }

    const sub_b_id = try hub.addSubscriberWithOptions(fds_b[0], .{
        .client_id = "web-mobile-1",
        .surface_kind = .web_mobile,
        .surface_label = "iPhone Safari",
    }, "{\"counts\":{},\"jobs\":[]}", true, "");

    var buf_b: std.ArrayList(u8) = .empty;
    defer buf_b.deinit(allocator);
    {
        const line_b = try readNextJsonLineForTest(allocator, io, fds_b[1], &buf_b, 2000);
        defer allocator.free(line_b);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line_b, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("snapshot", parsed.value.object.get("type").?.string);
        try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("surface_count").?.integer);
    }
    {
        const pres_a = try readNextJsonLineForTest(allocator, io, fds_a[1], &buf_a, 2000);
        defer allocator.free(pres_a);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, pres_a, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("presence_update", obj.get("type").?.string);
        try std.testing.expectEqual(@as(i64, 2), obj.get("surface_count").?.integer);
    }

    const updated = try hub.updateSubscriberSurface(sub_b_id, .web_mobile, "iPhone PWA");
    try std.testing.expect(updated);
    {
        const pres_a = try readNextJsonLineForTest(allocator, io, fds_a[1], &buf_a, 2000);
        defer allocator.free(pres_a);
        try std.testing.expect(std.mem.indexOf(u8, pres_a, "iPhone PWA") != null);
    }

    _ = std.c.close(fds_b[1]);
    b_open = false;

    var waited: usize = 0;
    while (hub.subscriberCount() > 1 and waited < 2000) : (waited += 10) {
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), hub.subscriberCount());

    {
        const pres_drop = try readNextJsonLineForTest(allocator, io, fds_a[1], &buf_a, 2000);
        defer allocator.free(pres_drop);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, pres_drop, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("presence_update", obj.get("type").?.string);
        try std.testing.expectEqual(@as(i64, 1), obj.get("surface_count").?.integer);
        const surfs = obj.get("surfaces").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), surfs.len);
        try std.testing.expectEqualStrings("tui-100", surfs[0].object.get("client_id").?.string);
    }
}

test "surface hub paginates transcript across 256-entry ring buffer and JSONL session journal to start of history" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "test",
        .model = "test-model",
    });
    defer writer.close();

    const hub = try SurfaceHub.start(allocator, io, dir_path);
    defer hub.stop();

    const total_msgs: usize = 275;
    var i: usize = 0;
    while (i < total_msgs) : (i += 1) {
        var text_buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "msg-{d}", .{i});
        if (i % 2 == 0) {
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

    var seen_texts: std.ArrayList([]u8) = .empty;
    defer {
        for (seen_texts.items) |t| allocator.free(t);
        seen_texts.deinit(allocator);
    }

    const snap_json = try hub.encodeSnapshotJson(allocator, "{\"counts\":{},\"jobs\":[]}", true);
    defer allocator.free(snap_json);
    const snap_parsed = try std.json.parseFromSlice(std.json.Value, allocator, snap_json, .{});
    defer snap_parsed.deinit();
    const snap_obj = snap_parsed.value.object;
    const snap_entries = snap_obj.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, default_snapshot_entries), snap_entries.len);
    try std.testing.expect(snap_obj.get("has_more").?.bool);
    try std.testing.expectEqualStrings("msg-225", snap_entries[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("msg-274", snap_entries[snap_entries.len - 1].object.get("text").?.string);

    var pages: std.ArrayList([][]u8) = .empty;
    defer {
        for (pages.items) |page| {
            for (page) |t| allocator.free(t);
            allocator.free(page);
        }
        pages.deinit(allocator);
    }
    {
        const first_page = try allocator.alloc([]u8, snap_entries.len);
        for (snap_entries, 0..) |e, idx| {
            first_page[idx] = try allocator.dupe(u8, e.object.get("text").?.string);
        }
        try pages.append(allocator, first_page);
    }

    var cursor = try allocator.dupe(u8, snap_obj.get("oldest_cursor").?.string);
    defer allocator.free(cursor);

    var guard: usize = 0;
    var reached_start = false;
    while (guard < 20) : (guard += 1) {
        const page_json = try hub.encodeTranscriptPageJson(allocator, cursor, 60);
        defer allocator.free(page_json);
        const page_parsed = try std.json.parseFromSlice(std.json.Value, allocator, page_json, .{});
        defer page_parsed.deinit();
        const page_obj = page_parsed.value.object;
        const page_entries = page_obj.get("entries").?.array.items;
        try std.testing.expect(page_entries.len > 0);
        const copied = try allocator.alloc([]u8, page_entries.len);
        for (page_entries, 0..) |e, idx| {
            try std.testing.expect(e.object.get("id").? == .integer);
            try std.testing.expect(e.object.get("role").? == .string);
            try std.testing.expect(e.object.get("ts_ms").? == .integer);
            copied[idx] = try allocator.dupe(u8, e.object.get("text").?.string);
        }
        try pages.append(allocator, copied);

        const next_cursor = page_obj.get("oldest_cursor").?.string;
        allocator.free(cursor);
        cursor = try allocator.dupe(u8, next_cursor);

        if (!page_obj.get("has_more").?.bool) {
            reached_start = true;
            break;
        }
    }
    try std.testing.expect(reached_start);

    var p_idx = pages.items.len;
    while (p_idx > 0) {
        p_idx -= 1;
        for (pages.items[p_idx]) |t| {
            try seen_texts.ensureUnusedCapacity(allocator, 1);
            seen_texts.appendAssumeCapacity(try allocator.dupe(u8, t));
        }
    }
    try std.testing.expectEqual(total_msgs, seen_texts.items.len);
    for (seen_texts.items, 0..) |t, idx| {
        var exp_buf: [64]u8 = undefined;
        const exp = try std.fmt.bufPrint(&exp_buf, "msg-{d}", .{idx});
        try std.testing.expectEqualStrings(exp, t);
    }

    const empty_json = try hub.encodeTranscriptPageJson(allocator, cursor, 50);
    defer allocator.free(empty_json);
    const empty_parsed = try std.json.parseFromSlice(std.json.Value, allocator, empty_json, .{});
    defer empty_parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty_parsed.value.object.get("entries").?.array.items.len);
    try std.testing.expect(!empty_parsed.value.object.get("has_more").?.bool);
    try std.testing.expect(empty_parsed.value.object.get("oldest_cursor") == null or empty_parsed.value.object.get("oldest_cursor").? == .null);

    try std.testing.expectError(error.InvalidCursor, hub.encodeTranscriptPageJson(allocator, "not-a-cursor", 50));
}

test "surface hub setModelSelection validates inputs, guards busy turns, and broadcasts metadata_update" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const ModelSpy = struct {
        current_model: []const u8 = "openai/gpt-4o",
        current_effort: []const u8 = "medium",

        fn onSetModel(
            ctx: *anyopaque,
            alloc: Allocator,
            model_opt: ?[]const u8,
            effort_opt: ?[]const u8,
            _: []const u8,
        ) Allocator.Error!ModelSelectionResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (model_opt) |m| self.current_model = m;
            if (effort_opt) |e| self.current_effort = e;
            return .{
                .ok = true,
                .model = try alloc.dupe(u8, self.current_model),
                .effort = try alloc.dupe(u8, self.current_effort),
            };
        }
    };
    var spy: ModelSpy = .{};

    const hub = try SurfaceHub.start(allocator, io, "/tmp/test-assistant-model");
    defer hub.stop();
    hub.setCallbacks(.{
        .ctx = &spy,
        .on_set_model = ModelSpy.onSetModel,
    });

    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[1]);
    setSocketNonBlockingForTest(fds[0]);
    setSocketNonBlockingForTest(fds[1]);
    _ = try hub.addSubscriber(fds[0], "web-1", "{\"counts\":{},\"jobs\":[]}", true, "");

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    const snap_line = try readNextJsonLineForTest(allocator, io, fds[1], &buf, 2000);
    allocator.free(snap_line);

    {
        const res = try hub.setModelSelection(allocator, null, null, "web-1");
        defer res.deinit(allocator);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("invalid_request", res.code.?);
    }
    {
        const res = try hub.setModelSelection(allocator, null, "turbo", "web-1");
        defer res.deinit(allocator);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("invalid_effort", res.code.?);
    }

    try hub.setTurnState(true, "streaming");
    const busy_line = try readNextJsonLineForTest(allocator, io, fds[1], &buf, 2000);
    allocator.free(busy_line);
    {
        const res = try hub.setModelSelection(allocator, "openai/gpt-5", "high", "web-1");
        defer res.deinit(allocator);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("turn_busy", res.code.?);
    }

    try hub.setTurnState(false, "idle");
    const idle_line = try readNextJsonLineForTest(allocator, io, fds[1], &buf, 2000);
    allocator.free(idle_line);

    {
        const res = try hub.setModelSelection(allocator, "openai/gpt-5", "high", "web-1");
        defer res.deinit(allocator);
        try std.testing.expect(res.ok);
        try std.testing.expectEqualStrings("openai/gpt-5", res.model);
        try std.testing.expectEqualStrings("high", res.effort);
    }

    const meta_line = try readNextJsonLineForTest(allocator, io, fds[1], &buf, 2000);
    defer allocator.free(meta_line);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, meta_line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("metadata_update", obj.get("type").?.string);
    try std.testing.expectEqualStrings("openai/gpt-5", obj.get("model").?.string);
    try std.testing.expectEqualStrings("high", obj.get("effort").?.string);
    try std.testing.expectEqualStrings("web-1", obj.get("origin_client_id").?.string);
}

test "surface hub releases mutex and leaks no memory when encodeSnapshotJson hits OOM" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const hub = try SurfaceHub.start(allocator, io, "/tmp/test-assistant-oom-snapshot");
    defer hub.stop();

    _ = try hub.appendEntry("user", "first prompt");
    _ = try hub.appendEntryWithDelegation("notice", "Delegation #1 queued: check", "dlg_1");

    var fail_index: usize = 0;
    while (fail_index < 12) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const result = hub.encodeSnapshotJson(failing.allocator(), "{\"counts\":{},\"jobs\":[]}", true);
        if (result) |buf| {
            failing.allocator().free(buf);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(hub.mutex.tryLock());
            hub.mutex.unlock(io);
        }
    }
    try std.testing.expect(fail_index > 0);
}

test "surface hub durable cursor for evicted entry returns only older history and never newer entries" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "test",
        .model = "test-model",
    });
    defer writer.close();

    const hub = try SurfaceHub.start(allocator, io, dir_path);
    defer hub.stop();

    var i: usize = 1;
    while (i <= 256) : (i += 1) {
        var text_buf: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "m{d}", .{i});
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

    const cursor_m2 = blk: {
        const page_json = try hub.encodeTranscriptPageJson(allocator, "3", 1);
        defer allocator.free(page_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, page_json, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const entries = obj.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqualStrings("m2", entries[0].object.get("text").?.string);
        break :blk try allocator.dupe(u8, obj.get("oldest_cursor").?.string);
    };
    defer allocator.free(cursor_m2);

    {
        const page_json = try hub.encodeTranscriptPageJson(allocator, cursor_m2, 2);
        defer allocator.free(page_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, page_json, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const entries = obj.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqualStrings("m1", entries[0].object.get("text").?.string);
        try std.testing.expect(!obj.get("has_more").?.bool);
    }

    i = 257;
    while (i <= 261) : (i += 1) {
        var text_buf: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "m{d}", .{i});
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

    const cursor_m1 = blk: {
        const page_json = try hub.encodeTranscriptPageJson(allocator, cursor_m2, 2);
        defer allocator.free(page_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, page_json, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const entries = obj.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqualStrings("m1", entries[0].object.get("text").?.string);
        try std.testing.expect(!obj.get("has_more").?.bool);
        break :blk try allocator.dupe(u8, obj.get("oldest_cursor").?.string);
    };
    defer allocator.free(cursor_m1);

    {
        const empty_json = try hub.encodeTranscriptPageJson(allocator, cursor_m1, 2);
        defer allocator.free(empty_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, empty_json, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqual(@as(usize, 0), obj.get("entries").?.array.items.len);
        try std.testing.expect(!obj.get("has_more").?.bool);
        try std.testing.expect(obj.get("oldest_cursor") == null or obj.get("oldest_cursor").? == .null);
    }
}

test "durable trigger rows share the conversation journal seam" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .provider = "test", .model = "test-model" });
    defer writer.close();
    const hub = try SurfaceHub.start(allocator, io, dir_path);
    defer hub.stop();

    _ = try writer.appendUserRequest(allocator, "Earlier prompt", .prompt, &.{});
    _ = try writer.appendUserRequest(allocator, "Current prompt", .prompt, &.{});
    _ = try hub.appendEntry("user", "Current prompt");
    hub.setTranscriptJournal(&writer);
    try hub.appendExternalTriggerGoal("bot: Inspect logs");
    _ = try writer.appendUserRequest(allocator, "Later prompt", .prompt, &.{});
    _ = try hub.appendEntry("user", "Later prompt");

    const json = try hub.encodeTranscriptPageJson(allocator, null, 4);
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const entries = obj.get("entries").?.array.items;
    const expected = [_][]const u8{ "Earlier prompt", "Current prompt", "bot: Inspect logs", "Later prompt" };
    try std.testing.expectEqual(expected.len, entries.len);
    for (expected, entries) |text, entry| try std.testing.expectEqualStrings(text, entry.object.get("text").?.string);
    try std.testing.expect(!obj.get("has_more").?.bool);
}

test "surface hub journal seam resolves exact ordinals for alternating repeated-text messages on stationary ring" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "test",
        .model = "test-model",
    });
    defer writer.close();

    const hub = try SurfaceHub.start(allocator, io, dir_path);
    defer hub.stop();

    var i: usize = 0;
    while (i < 261) : (i += 1) {
        if (i % 2 == 0) {
            _ = try writer.appendUserRequest(allocator, "m1", .prompt, &.{});
            _ = try hub.appendEntry("user", "m1");
        } else {
            _ = try writer.append(.{
                .model_reply = .{
                    .model = "test-model",
                    .kind = .answer,
                    .text = "m0",
                    .final = true,
                },
            });
            _ = try hub.appendEntry("assistant", "m0");
        }
    }

    const cursor_ord3 = blk: {
        const page_json = try hub.encodeTranscriptPageJson(allocator, "6", 2);
        defer allocator.free(page_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, page_json, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const entries = obj.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqual(@as(i64, @intCast(journal_entry_id_base + 4)), entries[0].object.get("id").?.integer);
        try std.testing.expectEqual(@as(i64, @intCast(journal_entry_id_base + 5)), entries[1].object.get("id").?.integer);
        try std.testing.expectEqualStrings("m0", entries[0].object.get("text").?.string);
        try std.testing.expectEqualStrings("m1", entries[1].object.get("text").?.string);
        try std.testing.expect(obj.get("has_more").?.bool);
        const cur = obj.get("oldest_cursor").?.string;
        try std.testing.expect(std.mem.startsWith(u8, cur, "j:3:"));
        break :blk try allocator.dupe(u8, cur);
    };
    defer allocator.free(cursor_ord3);

    const cursor_ord1 = blk: {
        const page_json = try hub.encodeTranscriptPageJson(allocator, cursor_ord3, 2);
        defer allocator.free(page_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, page_json, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const entries = obj.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqual(@as(i64, @intCast(journal_entry_id_base + 2)), entries[0].object.get("id").?.integer);
        try std.testing.expectEqual(@as(i64, @intCast(journal_entry_id_base + 3)), entries[1].object.get("id").?.integer);
        try std.testing.expect(obj.get("has_more").?.bool);
        break :blk try allocator.dupe(u8, obj.get("oldest_cursor").?.string);
    };
    defer allocator.free(cursor_ord1);

    {
        const page_json = try hub.encodeTranscriptPageJson(allocator, cursor_ord1, 2);
        defer allocator.free(page_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, page_json, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const entries = obj.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqual(@as(i64, @intCast(journal_entry_id_base + 1)), entries[0].object.get("id").?.integer);
        try std.testing.expect(!obj.get("has_more").?.bool);
    }
}

test "surface hub journal seam matches hydrated multi-session history with delegation_queued and divergent live turns without duplicating entries" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    var expected_all: std.ArrayList([]u8) = .empty;
    defer {
        for (expected_all.items) |item| allocator.free(item);
        expected_all.deinit(allocator);
    }

    var prev_sid: ?[]u8 = null;
    defer if (prev_sid) |s| allocator.free(s);

    var sess_idx: usize = 1;
    while (sess_idx <= 20) : (sess_idx += 1) {
        var sid_buf: [36]u8 = undefined;
        const sid = try std.fmt.bufPrint(&sid_buf, "01900000-0000-7000-8000-{d:0>12}", .{sess_idx});
        var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = sid,
            .forked_from = prev_sid,
            .provider = "test",
            .model = "test-model",
        });
        defer writer.close();

        var u_buf: [64]u8 = undefined;
        const u_text = try std.fmt.bufPrint(&u_buf, "user turn {d}", .{sess_idx});
        const req_off = try writer.appendUserRequest(allocator, u_text, .prompt, &.{});
        try expected_all.ensureUnusedCapacity(allocator, 1);
        expected_all.appendAssumeCapacity(try allocator.dupe(u8, u_text));

        if (sess_idx == 18) {
            const rep_call = try writer.append(.{
                .model_reply = .{
                    .model = "test-model",
                    .kind = .codemode,
                    .text = "delegate()",
                    .request = req_off,
                },
            });
            const exec_off = try writer.append(.{
                .execution = .{ .reply = rep_call },
            });
            const queued = @import("queued.zig").Queued{
                .id = "dlg_18",
                .numeric_id = 18,
                .title = "Deep seam audit",
            };
            _ = try writer.append(.{
                .delegation_queued = .{
                    .execution = exec_off,
                    .queued = queued,
                },
            });
            try expected_all.ensureUnusedCapacity(allocator, 1);
            expected_all.appendAssumeCapacity(try queued.formatLabel(allocator));
        }

        var a_buf: [64]u8 = undefined;
        const a_text = try std.fmt.bufPrint(&a_buf, "assistant turn {d}", .{sess_idx});
        _ = try writer.append(.{
            .model_reply = .{
                .model = "test-model",
                .kind = .answer,
                .text = a_text,
                .request = req_off,
                .final = true,
            },
        });
        try expected_all.ensureUnusedCapacity(allocator, 1);
        expected_all.appendAssumeCapacity(try allocator.dupe(u8, a_text));

        if (prev_sid) |old| allocator.free(old);
        prev_sid = try allocator.dupe(u8, sid);
    }

    var live_writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .session_id = "01900000-0000-7000-8000-000000000021",
        .forked_from = prev_sid,
        .provider = "test",
        .model = "test-model",
    });
    defer live_writer.close();

    const hub = try SurfaceHub.start(allocator, io, dir_path);
    defer hub.stop();

    _ = try hub.appendEntry("notice", "Startup config notice");

    const hydrate_start = expected_all.items.len - 20;
    for (expected_all.items[hydrate_start..]) |text| {
        if (std.mem.startsWith(u8, text, "user turn ")) {
            _ = try hub.appendEntry("user", text);
        } else if (std.mem.startsWith(u8, text, "Queued #")) {
            _ = try hub.appendEntryWithDelegation("delegation_queued", text, "dlg_18");
        } else {
            _ = try hub.appendEntry("assistant", text);
        }
    }

    _ = try live_writer.appendUserRequest(allocator, "check screenshot\n\n[Attached image: shot.png (image/png)]", .prompt, &.{});
    _ = try hub.appendEntry("user", "check screenshot");
    _ = try hub.appendEntry("assistant", "intermediate tool call prose not in journal scan");
    _ = try live_writer.append(.{
        .model_reply = .{
            .model = "test-model",
            .kind = .answer,
            .text = "final live answer",
            .final = true,
        },
    });
    _ = try hub.appendEntry("assistant", "final live answer");

    var seen_texts: std.ArrayList([]u8) = .empty;
    defer {
        for (seen_texts.items) |t| allocator.free(t);
        seen_texts.deinit(allocator);
    }

    var cursor: ?[]u8 = null;
    defer if (cursor) |c| allocator.free(c);

    var pages: usize = 0;
    while (pages < 20) : (pages += 1) {
        const page_json = try hub.encodeTranscriptPageJson(allocator, cursor, 10);
        defer allocator.free(page_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, page_json, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const entries = obj.get("entries").?.array.items;

        var rev = entries.len;
        while (rev > 0) {
            rev -= 1;
            const role = entries[rev].object.get("role").?.string;
            const text = entries[rev].object.get("text").?.string;
            if (std.mem.eql(u8, role, "notice")) continue;
            try seen_texts.ensureUnusedCapacity(allocator, 1);
            seen_texts.appendAssumeCapacity(try allocator.dupe(u8, text));
        }

        if (!obj.get("has_more").?.bool) break;
        const next_cur = obj.get("oldest_cursor").?.string;
        if (cursor) |old| allocator.free(old);
        cursor = try allocator.dupe(u8, next_cur);
    }

    std.mem.reverse([]u8, seen_texts.items);

    try std.testing.expectEqual(expected_all.items.len + 3, seen_texts.items.len);
    for (expected_all.items, 0..) |want, idx| {
        try std.testing.expectEqualStrings(want, seen_texts.items[idx]);
    }
    try std.testing.expectEqualStrings("check screenshot", seen_texts.items[expected_all.items.len]);
    try std.testing.expectEqualStrings("intermediate tool call prose not in journal scan", seen_texts.items[expected_all.items.len + 1]);
    try std.testing.expectEqualStrings("final live answer", seen_texts.items[expected_all.items.len + 2]);
}
