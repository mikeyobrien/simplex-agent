const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const image = @import("../image.zig");
const DelegationQueued = @import("../assistant/queued.zig").Queued;
const event_log = @import("event_log.zig");

pub const ForkedEntry = union(enum) {
    user: []u8,
    external_trigger_goal: []u8,
    user_with_images: struct {
        text: []u8,
        refs: []event_log.ImageRef,
        attachments: []const image.Attachment = &.{},
    },
    assistant: []u8,
    handback_report: struct { text: []u8, session_id: []u8, offset: event_log.Offset },
    delegation_queued: DelegationQueued,

    pub fn deinit(self: ForkedEntry, allocator: Allocator) void {
        switch (self) {
            .user, .assistant, .external_trigger_goal => |text| allocator.free(text),
            .handback_report => |report| {
                allocator.free(report.text);
                allocator.free(report.session_id);
            },
            .user_with_images => |user| {
                allocator.free(user.text);
                for (user.refs) |ref| allocator.free(ref.blob);
                allocator.free(user.refs);
                image.free(allocator, user.attachments);
            },
            .delegation_queued => |queued| queued.deinit(allocator),
        }
    }
};

pub const ForkSnapshot = struct {
    parent_session_id: []u8,
    entries: []ForkedEntry,
    chain_session_ids: [][]u8 = &.{},

    pub fn containsSession(self: ForkSnapshot, session_id: []const u8) bool {
        if (std.mem.eql(u8, self.parent_session_id, session_id)) return true;
        for (self.chain_session_ids) |id| {
            if (std.mem.eql(u8, id, session_id)) return true;
        }
        return false;
    }

    pub fn deinit(self: ForkSnapshot, allocator: Allocator) void {
        allocator.free(self.parent_session_id);
        for (self.entries) |entry| entry.deinit(allocator);
        allocator.free(self.entries);
        if (self.chain_session_ids.len > 0) {
            for (self.chain_session_ids) |id| allocator.free(id);
            allocator.free(self.chain_session_ids);
        }
    }
};

const max_fork_chain_depth: usize = 1024;
const max_fork_messages: usize = 40;

const SessionTranscriptScan = struct {
    allocator: Allocator,
    forked_from: ?[]u8 = null,
    session_id: []const u8,
    saw_conversation_input: bool = false,
    handback_keys: std.ArrayList(event_log.HandbackKey) = .empty,
    advisory_turns: std.AutoHashMapUnmanaged(event_log.Offset, void) = .empty,
    entries: std.ArrayList(ForkedEntry) = .empty,

    fn deinit(self: *SessionTranscriptScan) void {
        if (self.forked_from) |f| self.allocator.free(f);
        self.advisory_turns.deinit(self.allocator);
        for (self.handback_keys.items) |key| self.allocator.free(key.id);
        self.handback_keys.deinit(self.allocator);
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }

    fn copyUserRequest(self: *SessionTranscriptScan, request: event_log.UserRequest) !ForkedEntry {
        const text = try self.allocator.dupe(u8, request.text);
        errdefer self.allocator.free(text);
        if (request.images.len == 0) return .{ .user = text };
        const refs = try self.allocator.alloc(event_log.ImageRef, @min(request.images.len, image.max_attachments));
        var count: usize = 0;
        errdefer {
            for (refs[0..count]) |ref| self.allocator.free(ref.blob);
            self.allocator.free(refs);
        }
        for (request.images[0..refs.len], refs) |source, *ref| {
            ref.* = source;
            ref.mime_type = canonicalImageMimeType(source.mime_type);
            ref.blob = try self.allocator.dupe(u8, source.blob);
            count += 1;
        }
        return .{ .user_with_images = .{ .text = text, .refs = refs } };
    }

    fn appendAssistant(self: *SessionTranscriptScan, offset: event_log.Offset, text: []const u8, keys: []const event_log.HandbackKey) !void {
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
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        self.entries.appendAssumeCapacity(if (keys.len == 0) .{ .assistant = copy } else .{ .handback_report = .{
            .text = copy,
            .session_id = try self.allocator.dupe(u8, self.session_id),
            .offset = offset,
        } });
    }

    fn onRecord(self: *SessionTranscriptScan, offset: event_log.Offset, rec: event_log.Record) anyerror!void {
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
                const trimmed = std.mem.trim(u8, req.text, " \t\r\n");
                if (trimmed.len > 0 or req.images.len != 0) {
                    self.saw_conversation_input = true;
                    try self.entries.ensureUnusedCapacity(self.allocator, 1);
                    self.entries.appendAssumeCapacity(try self.copyUserRequest(req));
                }
            },
            .external_trigger_goal => |goal| {
                self.saw_conversation_input = true;
                try self.entries.ensureUnusedCapacity(self.allocator, 1);
                self.entries.appendAssumeCapacity(.{ .external_trigger_goal = try self.allocator.dupe(u8, goal.text) });
            },
            .model_reply => |reply| {
                if (rec.turn_id orelse reply.request) |turn| if (self.advisory_turns.contains(turn)) return;
                if (reply.kind == .answer or reply.handback_keys.len != 0) {
                    try self.appendAssistant(offset, reply.fork_text orelse reply.text, reply.handback_keys);
                }
            },
            .handback_report => |report| try self.appendAssistant(offset, report.text, report.keys),
            .delegation_queued => |event| {
                try self.entries.ensureUnusedCapacity(self.allocator, 1);
                self.entries.appendAssumeCapacity(.{ .delegation_queued = try event.queued.clone(self.allocator) });
            },
            else => {},
        }
    }
};

const LatestUserSession = struct {
    session_id: []const u8,
    scan: SessionTranscriptScan,
};

fn canonicalImageMimeType(mime_type: []const u8) []const u8 {
    for (std.enums.values(image.Format)) |format| {
        if (std.mem.eql(u8, mime_type, format.mimeType())) return format.mimeType();
    }
    return "";
}

fn scanSessionTranscript(
    allocator: Allocator,
    io: Io,
    sessions_dir: Dir,
    session_id: []const u8,
    read_buf: *std.ArrayList(u8),
    line_arena: *std.heap.ArenaAllocator,
) !SessionTranscriptScan {
    var scan = SessionTranscriptScan{ .allocator = allocator, .session_id = session_id };
    errdefer scan.deinit();
    try event_log.Log.scanSessionFile(
        allocator,
        io,
        sessions_dir,
        session_id,
        read_buf,
        line_arena,
        &scan,
        SessionTranscriptScan.onRecord,
    );
    return scan;
}

fn findLatestConversationSession(
    allocator: Allocator,
    io: Io,
    sessions_dir: Dir,
    ids: []const []u8,
    read_buf: *std.ArrayList(u8),
    line_arena: *std.heap.ArenaAllocator,
) !?LatestUserSession {
    var idx = ids.len;
    while (idx > 0) {
        idx -= 1;
        var scan = scanSessionTranscript(allocator, io, sessions_dir, ids[idx], read_buf, line_arena) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (scan.saw_conversation_input or scan.handback_keys.items.len != 0) {
            return .{ .session_id = ids[idx], .scan = scan };
        }
        scan.deinit();
    }
    return null;
}

fn containsSessionId(visited: []const []u8, session_id: []const u8) bool {
    for (visited) |item| {
        if (std.mem.eql(u8, item, session_id)) return true;
    }
    return false;
}

fn deinitSegments(allocator: Allocator, segments: *std.ArrayList(std.ArrayList(ForkedEntry))) void {
    for (segments.items) |*seg| {
        for (seg.items) |entry| entry.deinit(allocator);
        seg.deinit(allocator);
    }
    segments.deinit(allocator);
}

const ForkChainCollection = struct {
    segments: std.ArrayList(std.ArrayList(ForkedEntry)),
    visited: std.ArrayList([]u8),

    fn deinit(self: *ForkChainCollection, allocator: Allocator) void {
        deinitSegments(allocator, &self.segments);
        for (self.visited.items) |v| allocator.free(v);
        self.visited.deinit(allocator);
    }
};

fn collectForkChainSegments(
    allocator: Allocator,
    io: Io,
    sessions_dir: Dir,
    latest: *LatestUserSession,
    read_buf: *std.ArrayList(u8),
    line_arena: *std.heap.ArenaAllocator,
) !ForkChainCollection {
    var segments: std.ArrayList(std.ArrayList(ForkedEntry)) = .empty;
    errdefer deinitSegments(allocator, &segments);

    var visited: std.ArrayList([]u8) = .empty;
    errdefer {
        for (visited.items) |v| allocator.free(v);
        visited.deinit(allocator);
    }

    try visited.ensureUnusedCapacity(allocator, 1);
    visited.appendAssumeCapacity(try allocator.dupe(u8, latest.session_id));
    var next_parent: ?[]u8 = latest.scan.forked_from;
    latest.scan.forked_from = null;
    defer if (next_parent) |p| allocator.free(p);

    try segments.append(allocator, latest.scan.entries);
    latest.scan.entries = .empty;

    var depth: usize = 1;
    while (next_parent) |ancestor_id| : (depth += 1) {
        if (depth >= max_fork_chain_depth) break;
        if (containsSessionId(visited.items, ancestor_id)) break;
        try visited.ensureUnusedCapacity(allocator, 1);
        visited.appendAssumeCapacity(try allocator.dupe(u8, ancestor_id));

        var ancestor_scan = scanSessionTranscript(allocator, io, sessions_dir, ancestor_id, read_buf, line_arena) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => break,
        };
        errdefer ancestor_scan.deinit();

        try segments.append(allocator, ancestor_scan.entries);
        ancestor_scan.entries = .empty;
        const older_parent = ancestor_scan.forked_from;
        ancestor_scan.forked_from = null;
        ancestor_scan.deinit();

        allocator.free(ancestor_id);
        next_parent = older_parent;
    }

    return .{
        .segments = segments,
        .visited = visited,
    };
}

fn flattenSegmentsChronologically(
    allocator: Allocator,
    segments: *std.ArrayList(std.ArrayList(ForkedEntry)),
) !std.ArrayList(ForkedEntry) {
    var combined: std.ArrayList(ForkedEntry) = .empty;
    errdefer {
        for (combined.items) |entry| entry.deinit(allocator);
        combined.deinit(allocator);
    }

    var seg_idx = segments.items.len;
    while (seg_idx > 0) {
        seg_idx -= 1;
        const seg = &segments.items[seg_idx];
        try combined.appendSlice(allocator, seg.items);
        seg.clearRetainingCapacity();
    }
    return combined;
}

fn forkRetentionStartIndex(entries: []const ForkedEntry, max_messages: usize) usize {
    var messages: usize = 0;
    var cursor = entries.len;
    while (cursor > 0) {
        cursor -= 1;
        if (entries[cursor] == .delegation_queued) continue;
        messages += 1;
        if (messages == max_messages) {
            while (cursor > 0 and entries[cursor - 1] == .delegation_queued) cursor -= 1;
            return cursor;
        }
    }
    return 0;
}

fn trimForkEntries(allocator: Allocator, combined: *std.ArrayList(ForkedEntry), max_messages: usize) void {
    const start = forkRetentionStartIndex(combined.items, max_messages);
    if (start == 0) return;
    for (combined.items[0..start]) |entry| entry.deinit(allocator);
    const kept = combined.items[start..];
    std.mem.copyForwards(ForkedEntry, combined.items[0..kept.len], kept);
    combined.shrinkRetainingCapacity(kept.len);
}

fn validateRestoredImage(bytes: []const u8, ref: event_log.ImageRef) ?image.Format {
    if (bytes.len != ref.size) return null;
    const format = image.Format.sniff(bytes) orelse return null;
    if (!std.mem.eql(u8, format.mimeType(), ref.mime_type)) return null;
    return format;
}

fn restoreEntryAttachments(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    refs: []const event_log.ImageRef,
) ![]const image.Attachment {
    var attachments: std.ArrayList(image.Attachment) = .empty;
    errdefer {
        for (attachments.items) |attachment| allocator.free(attachment.bytes);
        attachments.deinit(allocator);
    }
    var remaining: usize = image.max_bytes;
    for (refs) |ref| {
        if (ref.size == 0 or ref.size > remaining or ref.mime_type.len == 0) continue;
        try attachments.ensureUnusedCapacity(allocator, 1);
        const bytes = event_log.readBlob(allocator, io, workspace, ref.blob, ref.size + 1) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const format = validateRestoredImage(bytes, ref) orelse {
            allocator.free(bytes);
            continue;
        };
        attachments.appendAssumeCapacity(.{ .format = format, .bytes = bytes });
        remaining -= bytes.len;
    }
    return attachments.toOwnedSlice(allocator);
}

fn restoreForkImages(allocator: Allocator, io: Io, workspace: Dir, entries: []ForkedEntry) !void {
    for (entries) |*entry| {
        if (entry.* != .user_with_images) continue;
        entry.user_with_images.attachments = try restoreEntryAttachments(allocator, io, workspace, entry.user_with_images.refs);
    }
}

pub fn loadLatestSessionFork(allocator: Allocator, io: Io, workspace: Dir) !?ForkSnapshot {
    const ids = try event_log.listSessionIds(allocator, io, workspace);
    defer event_log.freeSessionIds(allocator, ids);
    if (ids.len == 0) return null;

    const sessions_dir = event_log.Log.openSessionsDirReadOnly(io, workspace) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer sessions_dir.close(io);

    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(allocator);
    var line_arena = std.heap.ArenaAllocator.init(allocator);
    defer line_arena.deinit();

    var latest = (try findLatestConversationSession(allocator, io, sessions_dir, ids, &read_buf, &line_arena)) orelse return null;
    defer latest.scan.deinit();

    var collected = try collectForkChainSegments(allocator, io, sessions_dir, &latest, &read_buf, &line_arena);
    defer collected.deinit(allocator);

    var combined = try flattenSegmentsChronologically(allocator, &collected.segments);
    errdefer {
        for (combined.items) |entry| entry.deinit(allocator);
        combined.deinit(allocator);
    }

    trimForkEntries(allocator, &combined, max_fork_messages);
    try restoreForkImages(allocator, io, workspace, combined.items);

    const owned_parent = try allocator.dupe(u8, latest.session_id);
    errdefer allocator.free(owned_parent);
    const owned_entries = try combined.toOwnedSlice(allocator);
    errdefer {
        for (owned_entries) |entry| entry.deinit(allocator);
        allocator.free(owned_entries);
    }
    const owned_chain = try collected.visited.toOwnedSlice(allocator);
    return .{
        .parent_session_id = owned_parent,
        .entries = owned_entries,
        .chain_session_ids = owned_chain,
    };
}

pub fn checkStableRollback(allocator: Allocator, io: Io, workspace: Dir) !?ForkSnapshot {
    const ids = try event_log.listSessionIds(allocator, io, workspace);
    defer event_log.freeSessionIds(allocator, ids);
    if (ids.len == 0) return null;
    const sessions = try event_log.Log.openSessionsDirReadOnly(io, workspace);
    defer sessions.close(io);
    const Check = struct {
        ids: []const []u8,
        started: bool = false,

        fn onRecord(self: *@This(), offset: event_log.Offset, record: event_log.Record) !void {
            if (!self.started and record.event != .session_start) return error.ForegroundHistoryUnverified;
            switch (record.event) {
                .session_start => |start| {
                    if (offset != 0 or (start.forked_from != null and !containsSessionId(self.ids, start.forked_from.?)))
                        return error.ForegroundHistoryUnverified;
                    self.started = true;
                },
                .hook_event => |event| {
                    if (event.trigger == .before_turn or event.trigger == .before_turn_end or event.outcome == .capped)
                        return error.IncompatibleForegroundHistory;
                },
                .handback_report, .external_trigger_goal => return error.IncompatibleForegroundHistory,
                .model_reply => |reply| {
                    if (reply.handback_keys.len != 0 or reply.fork_text != null) return error.IncompatibleForegroundHistory;
                },
                else => {},
            }
        }
    };
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for (ids) |id| {
        var check = Check{ .ids = ids };
        try event_log.Log.scanSessionFile(allocator, io, sessions, id, &buffer, &arena, &check, Check.onRecord);
        if (!check.started or buffer.items.len != 0) return error.ForegroundHistoryUnverified;
    }
    const maybe_fork = try loadLatestSessionFork(allocator, io, workspace);
    errdefer if (maybe_fork) |fork| fork.deinit(allocator);
    if (maybe_fork) |fork| for (fork.entries) |entry| {
        if (entry == .user_with_images and entry.user_with_images.refs.len != entry.user_with_images.attachments.len)
            return error.ForegroundHistoryUnverified;
    };
    return maybe_fork;
}
