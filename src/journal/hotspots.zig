const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const instructions = @import("../instructions.zig");
const event_log = @import("event_log.zig");
const recall_mod = @import("recall.zig");

pub const HotspotCitation = struct {
    session_id: []u8,
    seq: u64,
    fix_seq: ?u64 = null,
    offset: event_log.Offset,
    git_head: ?[]u8 = null,

    pub fn deinit(self: HotspotCitation, allocator: Allocator) void {
        allocator.free(self.session_id);
        if (self.git_head) |h| allocator.free(h);
    }
};

pub const RecallQueryHotspot = struct {
    normalized_query: []u8,
    sample_query: []u8,
    session_count: usize,
    occurrence_count: usize,
    citations: []HotspotCitation,

    pub fn deinit(self: RecallQueryHotspot, allocator: Allocator) void {
        allocator.free(self.normalized_query);
        allocator.free(self.sample_query);
        for (self.citations) |c| c.deinit(allocator);
        allocator.free(self.citations);
    }
};

pub const RetrievedEventHotspot = struct {
    fingerprint: []u8,
    kind: std.meta.Tag(event_log.Event),
    snippet: []u8,
    session_count: usize,
    retrieval_count: usize,
    citations: []HotspotCitation,

    pub fn deinit(self: RetrievedEventHotspot, allocator: Allocator) void {
        allocator.free(self.fingerprint);
        allocator.free(self.snippet);
        for (self.citations) |c| c.deinit(allocator);
        allocator.free(self.citations);
    }
};

pub const BashFixHotspot = struct {
    failing_command: []u8,
    fix_command: []u8,
    exit_code: i32,
    session_count: usize,
    occurrence_count: usize,
    citations: []HotspotCitation,

    pub fn deinit(self: BashFixHotspot, allocator: Allocator) void {
        allocator.free(self.failing_command);
        allocator.free(self.fix_command);
        for (self.citations) |c| c.deinit(allocator);
        allocator.free(self.citations);
    }
};

pub const McpErrorHotspot = struct {
    server: []const u8,
    tool: []const u8,
    failure_kind: ?event_log.McpFailureKind,
    session_count: usize,
    occurrence_count: usize,
    citations: []HotspotCitation,

    pub fn deinit(self: McpErrorHotspot, allocator: Allocator) void {
        allocator.free(self.server);
        allocator.free(self.tool);
        for (self.citations) |c| c.deinit(allocator);
        allocator.free(self.citations);
    }
};

pub const HotspotReport = struct {
    sessions_scanned: usize,
    recall_queries: []RecallQueryHotspot,
    retrieved_events: []RetrievedEventHotspot,
    bash_fix_loops: []BashFixHotspot,
    mcp_errors: []McpErrorHotspot,

    pub fn deinit(self: HotspotReport, allocator: Allocator) void {
        for (self.recall_queries) |item| item.deinit(allocator);
        allocator.free(self.recall_queries);
        for (self.retrieved_events) |item| item.deinit(allocator);
        allocator.free(self.retrieved_events);
        for (self.bash_fix_loops) |item| item.deinit(allocator);
        allocator.free(self.bash_fix_loops);
        for (self.mcp_errors) |item| item.deinit(allocator);
        allocator.free(self.mcp_errors);
    }

    pub fn totalPatterns(self: HotspotReport) usize {
        return self.recall_queries.len + self.retrieved_events.len + self.bash_fix_loops.len + self.mcp_errors.len;
    }
};

fn normalizePattern(allocator: Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_space = true;
    for (raw) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            if (!in_space) {
                try out.append(allocator, ' ');
                in_space = true;
            }
        } else {
            try out.append(allocator, std.ascii.toLower(ch));
            in_space = false;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return out.toOwnedSlice(allocator);
}

fn countDistinctSessions(citations: []const HotspotCitation) usize {
    var count: usize = 0;
    for (citations, 0..) |c, i| {
        var seen = false;
        for (citations[0..i]) |prev| {
            if (std.mem.eql(u8, prev.session_id, c.session_id)) {
                seen = true;
                break;
            }
        }
        if (!seen) count += 1;
    }
    return count;
}

fn compareRecurrence(a: anytype, b: @TypeOf(a)) std.math.Order {
    const by_sessions = std.math.order(b.session_count, a.session_count);
    if (by_sessions != .eq) return by_sessions;
    return std.math.order(b.citations.len, a.citations.len);
}

const QueryBucket = struct {
    sample: []u8,
    citations: std.ArrayList(HotspotCitation) = .empty,

    fn deinit(self: *QueryBucket, allocator: Allocator) void {
        allocator.free(self.sample);
        for (self.citations.items) |c| c.deinit(allocator);
        self.citations.deinit(allocator);
    }
};

const RetrievedBucket = struct {
    kind: std.meta.Tag(event_log.Event),
    snippet: []u8,
    citations: std.ArrayList(HotspotCitation) = .empty,

    fn deinit(self: *RetrievedBucket, allocator: Allocator) void {
        allocator.free(self.snippet);
        for (self.citations.items) |c| c.deinit(allocator);
        self.citations.deinit(allocator);
    }
};

const BashFixBucket = struct {
    failing_command: []u8,
    fix_command: []u8,
    exit_code: i32,
    citations: std.ArrayList(HotspotCitation) = .empty,

    fn deinit(self: *BashFixBucket, allocator: Allocator) void {
        allocator.free(self.failing_command);
        allocator.free(self.fix_command);
        for (self.citations.items) |c| c.deinit(allocator);
        self.citations.deinit(allocator);
    }
};

const McpErrorKey = struct {
    server: []const u8,
    tool: []const u8,
    failure_kind: ?event_log.McpFailureKind,
};

const McpErrorKeyContext = struct {
    pub fn hash(_: @This(), key: McpErrorKey) u64 {
        const server_hash = std.hash.Wyhash.hash(0, key.server);
        const kind_hash = std.hash.Wyhash.hash(server_hash, mcpFailureLabel(key.failure_kind));
        return std.hash.Wyhash.hash(kind_hash, key.tool);
    }

    pub fn eql(_: @This(), a: McpErrorKey, b: McpErrorKey) bool {
        return a.failure_kind == b.failure_kind and std.mem.eql(u8, a.server, b.server) and std.mem.eql(u8, a.tool, b.tool);
    }
};

const McpErrorMap = std.HashMapUnmanaged(McpErrorKey, std.ArrayList(HotspotCitation), McpErrorKeyContext, std.hash_map.default_max_load_percentage);

fn mcpFailureLabel(kind: ?event_log.McpFailureKind) []const u8 {
    return if (kind) |typed| @tagName(typed) else "unclassified";
}

const PendingBashFailure = struct {
    command: []u8,
    exit_code: i32,
    seq: u64,
    offset: event_log.Offset,
};

pub fn analyzeHotspots(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    min_sessions: usize,
) !HotspotReport {
    const threshold = @max(min_sessions, 2);
    const session_ids = try event_log.listSessionIds(allocator, io, workspace);
    defer event_log.freeSessionIds(allocator, session_ids);

    var acc: HotspotAccumulator = .{};
    defer acc.deinit(allocator);

    var sessions_scanned: usize = 0;
    for (session_ids) |sid| {
        var log = event_log.Log.openSharedReadOnly(allocator, io, workspace, sid) catch |err| switch (err) {
            error.FileNotFound, error.WouldBlock, error.CorruptLog => continue,
            else => return err,
        };
        defer log.close();
        sessions_scanned += 1;
        try acc.scanSession(allocator, &log, sid);
    }

    const recall_queries = try collectRecallQueryHotspots(allocator, &acc.query_map, threshold);
    errdefer {
        for (recall_queries) |item| item.deinit(allocator);
        allocator.free(recall_queries);
    }
    const retrieved_events = try collectRetrievedEventHotspots(allocator, &acc.hit_map, threshold);
    errdefer {
        for (retrieved_events) |item| item.deinit(allocator);
        allocator.free(retrieved_events);
    }
    const bash_fix_loops = try collectBashFixHotspots(allocator, &acc.fix_map, threshold);
    errdefer {
        for (bash_fix_loops) |item| item.deinit(allocator);
        allocator.free(bash_fix_loops);
    }
    const mcp_errors = try collectMcpErrorHotspots(allocator, &acc.mcp_error_map, threshold);

    return .{
        .sessions_scanned = sessions_scanned,
        .recall_queries = recall_queries,
        .retrieved_events = retrieved_events,
        .bash_fix_loops = bash_fix_loops,
        .mcp_errors = mcp_errors,
    };
}

const HotspotAccumulator = struct {
    query_map: std.StringHashMapUnmanaged(QueryBucket) = .empty,
    hit_map: std.StringHashMapUnmanaged(RetrievedBucket) = .empty,
    fix_map: std.StringHashMapUnmanaged(BashFixBucket) = .empty,
    mcp_error_map: McpErrorMap = .empty,

    fn deinit(self: *HotspotAccumulator, allocator: Allocator) void {
        deinitBucketMap(allocator, &self.query_map);
        deinitBucketMap(allocator, &self.hit_map);
        deinitBucketMap(allocator, &self.fix_map);
        var mcp_errors = self.mcp_error_map.iterator();
        while (mcp_errors.next()) |bucket| {
            allocator.free(bucket.key_ptr.server);
            allocator.free(bucket.key_ptr.tool);
            for (bucket.value_ptr.items) |citation| citation.deinit(allocator);
            bucket.value_ptr.deinit(allocator);
        }
        self.mcp_error_map.deinit(allocator);
    }

    fn scanSession(
        self: *HotspotAccumulator,
        allocator: Allocator,
        log: *event_log.Log,
        sid: []const u8,
    ) !void {
        var session_git_head: ?[]u8 = null;
        defer if (session_git_head) |h| allocator.free(h);

        var bash_commands: std.AutoHashMapUnmanaged(event_log.Offset, []u8) = .empty;
        defer {
            var it = bash_commands.valueIterator();
            while (it.next()) |cmd| allocator.free(cmd.*);
            bash_commands.deinit(allocator);
        }

        var pending_failures: std.AutoHashMapUnmanaged(event_log.Offset, PendingBashFailure) = .empty;
        defer {
            var it = pending_failures.valueIterator();
            while (it.next()) |pf| allocator.free(pf.command);
            pending_failures.deinit(allocator);
        }

        var mcp_events: std.AutoHashMapUnmanaged(event_log.Offset, void) = .empty;
        defer mcp_events.deinit(allocator);
        try indexMcpRelatedEvents(allocator, log, &mcp_events);

        for (log.entries.items) |entry| {
            switch (entry.kind) {
                .session_start, .recall_call, .recall_result, .bash_call, .bash_result, .mcp_result => {},
                else => continue,
            }
            const parsed = log.read(allocator, entry.offset) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer parsed.deinit();

            switch (parsed.value.event) {
                .session_start => |meta| {
                    if (meta.git_head) |h| {
                        const head_copy = try allocator.dupe(u8, h);
                        if (session_git_head) |old| allocator.free(old);
                        session_git_head = head_copy;
                    }
                },
                .recall_call => |rc| {
                    try self.recordRecallCall(allocator, sid, session_git_head, entry, rc.query);
                },
                .recall_result => |rr| {
                    try self.recordRecallResult(allocator, log, sid, session_git_head, rr.hit_offsets, &mcp_events);
                },
                .bash_call => |bc| {
                    const cmd_copy = try allocator.dupe(u8, std.mem.trim(u8, bc.command, " \t\r\n"));
                    errdefer allocator.free(cmd_copy);
                    const prev = try bash_commands.fetchPut(allocator, entry.offset, cmd_copy);
                    if (prev) |old| allocator.free(old.value);
                },
                .bash_result => |br| {
                    const cmd_slice = bash_commands.get(br.call) orelse continue;
                    try self.recordBashResult(allocator, &pending_failures, sid, session_git_head, entry, cmd_slice, br.exit_code);
                },
                .mcp_result => |result| {
                    if (result.succeeded()) continue;
                    const call_record = log.read(allocator, result.call) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => continue,
                    };
                    defer call_record.deinit();
                    const call = switch (call_record.value.event) {
                        .mcp_call => |call| call,
                        else => continue,
                    };
                    try self.recordMcpError(allocator, sid, session_git_head, entry, .{
                        .server = call.server,
                        .tool = call.tool,
                        .failure_kind = result.failure_kind,
                    });
                },
                else => {},
            }
        }
    }

    fn recordMcpError(
        self: *HotspotAccumulator,
        allocator: Allocator,
        sid: []const u8,
        git_head: ?[]const u8,
        entry: event_log.Entry,
        key: McpErrorKey,
    ) !void {
        const citations = self.mcp_error_map.getPtr(key) orelse blk: {
            const server = try allocator.dupe(u8, key.server);
            errdefer allocator.free(server);
            const tool = try allocator.dupe(u8, key.tool);
            errdefer allocator.free(tool);
            const slot = try self.mcp_error_map.getOrPut(allocator, .{
                .server = server,
                .tool = tool,
                .failure_kind = key.failure_kind,
            });
            slot.value_ptr.* = .empty;
            break :blk slot.value_ptr;
        };
        try appendCitation(allocator, citations, sid, entry.seq, null, entry.offset, git_head);
    }

    fn recordRecallCall(
        self: *HotspotAccumulator,
        allocator: Allocator,
        sid: []const u8,
        git_head: ?[]const u8,
        entry: event_log.Entry,
        query: []const u8,
    ) !void {
        const norm = try normalizePattern(allocator, query);
        if (norm.len == 0) {
            allocator.free(norm);
            return;
        }
        const gop = try self.query_map.getOrPut(allocator, norm);
        if (gop.found_existing) {
            allocator.free(norm);
        } else {
            gop.value_ptr.* = .{
                .sample = try allocator.dupe(u8, std.mem.trim(u8, query, " \t\r\n")),
            };
        }
        try appendCitation(allocator, &gop.value_ptr.citations, sid, entry.seq, null, entry.offset, git_head);
    }

    fn recordRecallResult(
        self: *HotspotAccumulator,
        allocator: Allocator,
        log: *event_log.Log,
        sid: []const u8,
        git_head: ?[]const u8,
        hit_offsets: []const event_log.Offset,
        mcp_events: *const std.AutoHashMapUnmanaged(event_log.Offset, void),
    ) !void {
        for (hit_offsets) |hit_off| {
            const target_rec = log.read(allocator, hit_off) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer target_rec.deinit();
            switch (target_rec.value.event) {
                .mcp_call, .mcp_result => continue,
                .model_reply => if (mcp_events.contains(hit_off)) continue,
                .execution_result => |result| if (mcp_events.contains(result.execution)) continue,
                else => {},
            }
            const disp = try recall_mod.extractDisplayText(allocator, target_rec.value.event);
            defer allocator.free(disp);
            const norm_disp = try normalizePattern(allocator, disp);
            defer allocator.free(norm_disp);
            if (norm_disp.len == 0) continue;

            const target_kind = std.meta.activeTag(target_rec.value.event);
            const fp = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ @tagName(target_kind), norm_disp });
            const gop = try self.hit_map.getOrPut(allocator, fp);
            if (gop.found_existing) {
                allocator.free(fp);
            } else {
                gop.value_ptr.* = .{
                    .kind = target_kind,
                    .snippet = try allocator.dupe(u8, disp),
                };
            }
            try appendCitation(allocator, &gop.value_ptr.citations, sid, target_rec.value.seq, null, hit_off, git_head);
        }
    }

    fn recordBashResult(
        self: *HotspotAccumulator,
        allocator: Allocator,
        pending_failures: *std.AutoHashMapUnmanaged(event_log.Offset, PendingBashFailure),
        sid: []const u8,
        git_head: ?[]const u8,
        entry: event_log.Entry,
        cmd_slice: []const u8,
        exit_code: i32,
    ) !void {
        const turn_key = entry.turn_id orelse 0;
        if (exit_code != 0) {
            const cmd_dup = try allocator.dupe(u8, cmd_slice);
            errdefer allocator.free(cmd_dup);
            const prev = try pending_failures.fetchPut(allocator, turn_key, .{
                .command = cmd_dup,
                .exit_code = exit_code,
                .seq = entry.seq,
                .offset = entry.offset,
            });
            if (prev) |old| allocator.free(old.value.command);
            return;
        }
        const removed = pending_failures.fetchRemove(turn_key) orelse return;
        defer allocator.free(removed.value.command);

        const norm_fail = try normalizePattern(allocator, removed.value.command);
        defer allocator.free(norm_fail);
        const norm_fix = try normalizePattern(allocator, cmd_slice);
        defer allocator.free(norm_fix);
        if (norm_fail.len == 0 or norm_fix.len == 0) return;

        const key = try std.fmt.allocPrint(allocator, "{s} => {s}", .{ norm_fail, norm_fix });
        const gop = try self.fix_map.getOrPut(allocator, key);
        if (gop.found_existing) {
            allocator.free(key);
        } else {
            const fail_copy = try allocator.dupe(u8, removed.value.command);
            errdefer allocator.free(fail_copy);
            const fix_copy = try allocator.dupe(u8, cmd_slice);
            gop.value_ptr.* = .{
                .failing_command = fail_copy,
                .fix_command = fix_copy,
                .exit_code = removed.value.exit_code,
            };
        }
        try appendCitation(
            allocator,
            &gop.value_ptr.citations,
            sid,
            removed.value.seq,
            entry.seq,
            removed.value.offset,
            git_head,
        );
    }
};

fn indexMcpRelatedEvents(
    allocator: Allocator,
    log: *const event_log.Log,
    mcp_events: *std.AutoHashMapUnmanaged(event_log.Offset, void),
) !void {
    for (log.entries.items) |entry| {
        if (entry.kind != .mcp_call) continue;
        const execution = entry.parent orelse continue;
        const added = try mcp_events.getOrPut(allocator, execution);
        if (added.found_existing) continue;
        const record = log.read(allocator, execution) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer record.deinit();
        if (record.value.event == .execution) try mcp_events.put(allocator, record.value.event.execution.reply, {});
    }
}

fn deinitBucketMap(allocator: Allocator, map: anytype) void {
    var it = map.iterator();
    while (it.next()) |kv| {
        allocator.free(kv.key_ptr.*);
        kv.value_ptr.deinit(allocator);
    }
    map.deinit(allocator);
}

fn appendCitation(
    allocator: Allocator,
    citations: *std.ArrayList(HotspotCitation),
    sid: []const u8,
    seq: u64,
    fix_seq: ?u64,
    offset: event_log.Offset,
    git_head: ?[]const u8,
) !void {
    const sid_copy = try allocator.dupe(u8, sid);
    errdefer allocator.free(sid_copy);
    const head_copy: ?[]u8 = if (git_head) |h| try allocator.dupe(u8, h) else null;
    errdefer if (head_copy) |h| allocator.free(h);
    try citations.append(allocator, .{
        .session_id = sid_copy,
        .seq = seq,
        .fix_seq = fix_seq,
        .offset = offset,
        .git_head = head_copy,
    });
}

fn collectRecallQueryHotspots(
    allocator: Allocator,
    query_map: *std.StringHashMapUnmanaged(QueryBucket),
    threshold: usize,
) ![]RecallQueryHotspot {
    var out: std.ArrayList(RecallQueryHotspot) = .empty;
    errdefer {
        for (out.items) |item| item.deinit(allocator);
        out.deinit(allocator);
    }
    var it = query_map.iterator();
    while (it.next()) |kv| {
        const sc = countDistinctSessions(kv.value_ptr.citations.items);
        if (sc < threshold) continue;
        const norm_copy = try allocator.dupe(u8, kv.key_ptr.*);
        errdefer allocator.free(norm_copy);
        const sample_copy = try allocator.dupe(u8, kv.value_ptr.sample);
        errdefer allocator.free(sample_copy);
        const cits = try kv.value_ptr.citations.toOwnedSlice(allocator);
        try out.append(allocator, .{
            .normalized_query = norm_copy,
            .sample_query = sample_copy,
            .session_count = sc,
            .occurrence_count = cits.len,
            .citations = cits,
        });
    }
    std.mem.sort(RecallQueryHotspot, out.items, {}, struct {
        fn lessThan(_: void, a: RecallQueryHotspot, b: RecallQueryHotspot) bool {
            const recurrence_order = compareRecurrence(a, b);
            if (recurrence_order != .eq) return recurrence_order == .lt;
            return std.mem.order(u8, a.normalized_query, b.normalized_query) == .lt;
        }
    }.lessThan);
    return out.toOwnedSlice(allocator);
}

fn collectRetrievedEventHotspots(
    allocator: Allocator,
    hit_map: *std.StringHashMapUnmanaged(RetrievedBucket),
    threshold: usize,
) ![]RetrievedEventHotspot {
    var out: std.ArrayList(RetrievedEventHotspot) = .empty;
    errdefer {
        for (out.items) |item| item.deinit(allocator);
        out.deinit(allocator);
    }
    var it = hit_map.iterator();
    while (it.next()) |kv| {
        const sc = countDistinctSessions(kv.value_ptr.citations.items);
        if (sc < threshold) continue;
        const fp_copy = try allocator.dupe(u8, kv.key_ptr.*);
        errdefer allocator.free(fp_copy);
        const snip_copy = try allocator.dupe(u8, kv.value_ptr.snippet);
        errdefer allocator.free(snip_copy);
        const cits = try kv.value_ptr.citations.toOwnedSlice(allocator);
        try out.append(allocator, .{
            .fingerprint = fp_copy,
            .kind = kv.value_ptr.kind,
            .snippet = snip_copy,
            .session_count = sc,
            .retrieval_count = cits.len,
            .citations = cits,
        });
    }
    std.mem.sort(RetrievedEventHotspot, out.items, {}, struct {
        fn lessThan(_: void, a: RetrievedEventHotspot, b: RetrievedEventHotspot) bool {
            const recurrence_order = compareRecurrence(a, b);
            if (recurrence_order != .eq) return recurrence_order == .lt;
            return std.mem.order(u8, a.fingerprint, b.fingerprint) == .lt;
        }
    }.lessThan);
    return out.toOwnedSlice(allocator);
}

fn collectBashFixHotspots(
    allocator: Allocator,
    fix_map: *std.StringHashMapUnmanaged(BashFixBucket),
    threshold: usize,
) ![]BashFixHotspot {
    var out: std.ArrayList(BashFixHotspot) = .empty;
    errdefer {
        for (out.items) |item| item.deinit(allocator);
        out.deinit(allocator);
    }
    var it = fix_map.iterator();
    while (it.next()) |kv| {
        const sc = countDistinctSessions(kv.value_ptr.citations.items);
        if (sc < threshold) continue;
        const fail_copy = try allocator.dupe(u8, kv.value_ptr.failing_command);
        errdefer allocator.free(fail_copy);
        const fix_copy = try allocator.dupe(u8, kv.value_ptr.fix_command);
        errdefer allocator.free(fix_copy);
        const cits = try kv.value_ptr.citations.toOwnedSlice(allocator);
        try out.append(allocator, .{
            .failing_command = fail_copy,
            .fix_command = fix_copy,
            .exit_code = kv.value_ptr.exit_code,
            .session_count = sc,
            .occurrence_count = cits.len,
            .citations = cits,
        });
    }
    std.mem.sort(BashFixHotspot, out.items, {}, struct {
        fn lessThan(_: void, a: BashFixHotspot, b: BashFixHotspot) bool {
            const recurrence_order = compareRecurrence(a, b);
            if (recurrence_order != .eq) return recurrence_order == .lt;
            return std.mem.order(u8, a.failing_command, b.failing_command) == .lt;
        }
    }.lessThan);
    return out.toOwnedSlice(allocator);
}

fn collectMcpErrorHotspots(allocator: Allocator, mcp_error_map: *McpErrorMap, threshold: usize) ![]McpErrorHotspot {
    var out: std.ArrayList(McpErrorHotspot) = .empty;
    errdefer {
        for (out.items) |item| item.deinit(allocator);
        out.deinit(allocator);
    }
    var buckets = mcp_error_map.iterator();
    while (buckets.next()) |bucket| {
        const session_count = countDistinctSessions(bucket.value_ptr.items);
        if (session_count < threshold) continue;
        try out.ensureUnusedCapacity(allocator, 1);
        const server = try allocator.dupe(u8, bucket.key_ptr.server);
        errdefer allocator.free(server);
        const tool = try allocator.dupe(u8, bucket.key_ptr.tool);
        errdefer allocator.free(tool);
        const citations = try bucket.value_ptr.toOwnedSlice(allocator);
        out.appendAssumeCapacity(.{
            .server = server,
            .tool = tool,
            .failure_kind = bucket.key_ptr.failure_kind,
            .session_count = session_count,
            .occurrence_count = citations.len,
            .citations = citations,
        });
    }
    std.mem.sort(McpErrorHotspot, out.items, {}, struct {
        fn lessThan(_: void, a: McpErrorHotspot, b: McpErrorHotspot) bool {
            const recurrence_order = compareRecurrence(a, b);
            if (recurrence_order != .eq) return recurrence_order == .lt;
            const server_order = std.mem.order(u8, a.server, b.server);
            if (server_order != .eq) return server_order == .lt;
            const tool_order = std.mem.order(u8, a.tool, b.tool);
            if (tool_order != .eq) return tool_order == .lt;
            return std.mem.order(u8, mcpFailureLabel(a.failure_kind), mcpFailureLabel(b.failure_kind)) == .lt;
        }
    }.lessThan);
    return out.toOwnedSlice(allocator);
}

pub fn isValidSkillName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or
            ch == '-' or ch == '_';
        if (!ok) return false;
    }
    return true;
}

const evidence_patterns_per_kind = 5;
const evidence_text_bytes = 320;
const evidence_sources_per_pattern = 3;

pub fn formatAuthoringEvidence(allocator: Allocator, report: HotspotReport) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.print(allocator, "Analyzed {d} sessions; found {d} recurring patterns. Showing up to {d} per category.\n", .{
        report.sessions_scanned, report.totalPatterns(), evidence_patterns_per_kind,
    });
    for (report.bash_fix_loops[0..@min(report.bash_fix_loops.len, evidence_patterns_per_kind)]) |item| {
        try out.appendSlice(allocator, "- Bash failure followed by success: ");
        try appendEvidenceText(allocator, &out, item.failing_command);
        try out.print(allocator, " (exit {d}) -> ", .{item.exit_code});
        try appendEvidenceText(allocator, &out, item.fix_command);
        try out.print(allocator, " ({d} sessions, {d} occurrences)\n", .{ item.session_count, item.occurrence_count });
        try appendEvidenceSources(allocator, &out, item.citations);
    }
    for (report.recall_queries[0..@min(report.recall_queries.len, evidence_patterns_per_kind)]) |item| {
        try out.appendSlice(allocator, "- Repeated recall query: ");
        try appendEvidenceText(allocator, &out, item.sample_query);
        try out.print(allocator, " ({d} sessions, {d} calls)\n", .{ item.session_count, item.occurrence_count });
        try appendEvidenceSources(allocator, &out, item.citations);
    }
    for (report.retrieved_events[0..@min(report.retrieved_events.len, evidence_patterns_per_kind)]) |item| {
        try out.print(allocator, "- Repeatedly retrieved event [{s}]: ", .{@tagName(item.kind)});
        try appendEvidenceText(allocator, &out, item.snippet);
        try out.print(allocator, " ({d} sessions, {d} retrievals)\n", .{ item.session_count, item.retrieval_count });
        try appendEvidenceSources(allocator, &out, item.citations);
    }
    for (report.mcp_errors[0..@min(report.mcp_errors.len, evidence_patterns_per_kind)]) |item| {
        try out.appendSlice(allocator, "- ");
        try appendMcpErrorEvidence(allocator, &out, item);
    }
    return out.toOwnedSlice(allocator);
}

pub fn appendMcpErrorEvidence(allocator: Allocator, out: *std.ArrayList(u8), item: McpErrorHotspot) error{OutOfMemory}!void {
    try out.appendSlice(allocator, "MCP error: ");
    try appendEvidenceText(allocator, out, item.server);
    try out.appendSlice(allocator, " / ");
    try appendEvidenceText(allocator, out, item.tool);
    try out.print(allocator, " [{s}] ({d} sessions, {d} occurrences)\n", .{
        mcpFailureLabel(item.failure_kind), item.session_count, item.occurrence_count,
    });
    try appendEvidenceSources(allocator, out, item.citations);
}

fn appendEvidenceText(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    const preview = instructions.truncateUtf8(text, evidence_text_bytes);
    const quoted = try std.json.Stringify.valueAlloc(allocator, preview, .{});
    defer allocator.free(quoted);
    try out.appendSlice(allocator, quoted);
    if (preview.len < text.len) try out.appendSlice(allocator, " (truncated)");
}

fn appendEvidenceSources(allocator: Allocator, out: *std.ArrayList(u8), citations: []const HotspotCitation) error{OutOfMemory}!void {
    var seen: [evidence_sources_per_pattern][]const u8 = undefined;
    var seen_count: usize = 0;
    sources: for (citations) |citation| {
        for (seen[0..seen_count]) |session_id| {
            if (std.mem.eql(u8, session_id, citation.session_id)) continue :sources;
        }
        seen[seen_count] = citation.session_id;
        seen_count += 1;

        try out.print(allocator, "  Source: {s}#{d}", .{ citation.session_id, citation.seq });
        if (citation.fix_seq) |seq| try out.print(allocator, "->{d}", .{seq});
        if (citation.git_head) |head| {
            try out.appendSlice(allocator, " (git head ");
            try appendEvidenceText(allocator, out, head);
            try out.append(allocator, ')');
        }
        try out.print(allocator, " (offset {d})\n", .{citation.offset});
        if (seen_count == seen.len) break;
    }
}

pub fn isSkillStale(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    skill_markdown: []const u8,
) !bool {
    const meta = try event_log.detectWorkspaceMeta(allocator, io, workspace);
    defer meta.deinit(allocator);
    const current_head = meta.git_head orelse return false;

    var in_heads = false;
    var saw_any_head = false;
    var lines = std.mem.splitScalar(u8, skill_markdown, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.eql(u8, line, "---") and in_heads) break;
        if (std.mem.eql(u8, line, "provenance_git_heads:")) {
            in_heads = true;
            continue;
        }
        if (in_heads) {
            const prefix = "  - ";
            if (std.mem.startsWith(u8, line, prefix)) {
                saw_any_head = true;
                const recorded = std.mem.trim(u8, line[prefix.len..], " \t");
                if (std.mem.eql(u8, recorded, current_head)) return false;
            } else {
                in_heads = false;
            }
        }
    }
    return saw_any_head;
}

test "analyzeHotspots ranks repeated recall queries, retrieved hits, and bash error-to-fix loops across sessions while ignoring one-offs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/refs/heads/main", .data = "abcdef1234567890abcdef1234567890abcdef12\n" });

    var sids: [3][]u8 = undefined;
    var recall_seqs: [3]u64 = undefined;
    var fail_seqs: [3]u64 = undefined;
    var fix_seqs: [3]u64 = undefined;
    var hit_target_seqs: [3]u64 = undefined;
    defer for (sids) |sid| allocator.free(sid);

    for (0..3) |i| {
        var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .provider = "scripted",
            .model = "m",
        });
        defer writer.close();
        sids[i] = try allocator.dupe(u8, writer.currentSessionId());

        const req = try writer.append(.{ .user_request = .{ .text = "run tests and check recall" } });
        const reply = try writer.append(.{ .model_reply = .{ .model = "m", .kind = .tool_calls, .text = "", .request = req } });
        const exec = try writer.append(.{ .execution = .{ .reply = reply } });

        const fail_call = try writer.append(.{ .bash_call = .{ .execution = exec, .command = "zig test src/main.zig" } });
        const fail_res = try writer.append(.{ .bash_result = .{ .call = fail_call, .exit_code = 1, .stdout = "", .stderr = "missing quickjs" } });
        {
            const p = try writer.log.?.read(allocator, fail_res);
            defer p.deinit();
            fail_seqs[i] = p.value.seq;
        }

        const fix_call = try writer.append(.{ .bash_call = .{ .execution = exec, .command = "zig build test" } });
        const fix_res = try writer.append(.{ .bash_result = .{ .call = fix_call, .exit_code = 0, .stdout = "all tests passed", .stderr = "" } });
        {
            const p = try writer.log.?.read(allocator, fix_res);
            defer p.deinit();
            fix_seqs[i] = p.value.seq;
            hit_target_seqs[i] = fix_seqs[i];
        }

        const rc_off = try writer.append(.{ .recall_call = .{ .execution = exec, .query = "QuickJS build flags", .limit = 5 } });
        {
            const p = try writer.log.?.read(allocator, rc_off);
            defer p.deinit();
            recall_seqs[i] = p.value.seq;
        }
        _ = try writer.append(.{ .recall_result = .{ .call = rc_off, .mode = .lexical, .hit_offsets = &.{fix_res}, .elapsed_ms = 1 } });

        if (i == 0) {
            _ = try writer.append(.{ .recall_call = .{ .execution = exec, .query = "one-off unique query", .limit = 5 } });
            const oneoff_req = try writer.append(.{ .user_request = .{ .text = "one-off turn" } });
            const oneoff_rep = try writer.append(.{ .model_reply = .{ .model = "m", .kind = .tool_calls, .text = "", .request = oneoff_req } });
            const oneoff_exec = try writer.append(.{ .execution = .{ .reply = oneoff_rep } });
            const oneoff_fail = try writer.append(.{ .bash_call = .{ .execution = oneoff_exec, .command = "false --once" } });
            _ = try writer.append(.{ .bash_result = .{ .call = oneoff_fail, .exit_code = 1, .stdout = "", .stderr = "" } });
            const oneoff_fix = try writer.append(.{ .bash_call = .{ .execution = oneoff_exec, .command = "true --once" } });
            _ = try writer.append(.{ .bash_result = .{ .call = oneoff_fix, .exit_code = 0, .stdout = "", .stderr = "" } });
        }
    }

    const session0_path = try std.fmt.allocPrint(allocator, ".simplex/sessions/{s}.jsonl", .{sids[0]});
    defer allocator.free(session0_path);
    const before_log_bytes = try tmp.dir.readFileAlloc(io, session0_path, allocator, .limited(64 * 1024));
    defer allocator.free(before_log_bytes);

    const report = try analyzeHotspots(allocator, io, tmp.dir, 2);
    defer report.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 3), report.sessions_scanned);
    try std.testing.expectEqual(@as(usize, 1), report.recall_queries.len);
    try std.testing.expectEqualStrings("quickjs build flags", report.recall_queries[0].normalized_query);
    try std.testing.expectEqual(@as(usize, 3), report.recall_queries[0].session_count);
    try std.testing.expectEqual(@as(usize, 3), report.recall_queries[0].citations.len);
    for (0..3) |i| {
        try std.testing.expectEqualStrings(sids[i], report.recall_queries[0].citations[i].session_id);
        try std.testing.expectEqual(recall_seqs[i], report.recall_queries[0].citations[i].seq);
    }

    try std.testing.expectEqual(@as(usize, 1), report.retrieved_events.len);
    try std.testing.expectEqual(@as(usize, 3), report.retrieved_events[0].session_count);
    for (0..3) |i| {
        try std.testing.expectEqualStrings(sids[i], report.retrieved_events[0].citations[i].session_id);
        try std.testing.expectEqual(hit_target_seqs[i], report.retrieved_events[0].citations[i].seq);
    }

    try std.testing.expectEqual(@as(usize, 1), report.bash_fix_loops.len);
    try std.testing.expectEqualStrings("zig test src/main.zig", report.bash_fix_loops[0].failing_command);
    try std.testing.expectEqualStrings("zig build test", report.bash_fix_loops[0].fix_command);
    try std.testing.expectEqual(@as(usize, 3), report.bash_fix_loops[0].session_count);
    for (0..3) |i| {
        try std.testing.expectEqualStrings(sids[i], report.bash_fix_loops[0].citations[i].session_id);
        try std.testing.expectEqual(fail_seqs[i], report.bash_fix_loops[0].citations[i].seq);
        try std.testing.expectEqual(fix_seqs[i], report.bash_fix_loops[0].citations[i].fix_seq.?);
    }

    const evidence = try formatAuthoringEvidence(allocator, report);
    defer allocator.free(evidence);
    try std.testing.expect(std.mem.indexOf(u8, evidence, "Bash failure followed by success: \"zig test src/main.zig\" (exit 1) -> \"zig build test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, evidence, "Repeated recall query: \"QuickJS build flags\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, evidence, "Repeatedly retrieved event [bash_result]") != null);
    const source = try std.fmt.allocPrint(allocator, "Source: {s}#{d}->{d} (git head \"abcdef123456\")", .{ sids[0], fail_seqs[0], fix_seqs[0] });
    defer allocator.free(source);
    try std.testing.expect(std.mem.indexOf(u8, evidence, source) != null);
    try std.testing.expect(std.mem.indexOf(u8, evidence, "one-off unique query") == null);

    const after_log_bytes = try tmp.dir.readFileAlloc(io, session0_path, allocator, .limited(64 * 1024));
    defer allocator.free(after_log_bytes);
    try std.testing.expectEqualStrings(before_log_bytes, after_log_bytes);
}

test "MCP hotspots separate server, tool and failure class, count recurrence, and cite result offsets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const failures = [_]struct { server: []const u8, tool: []const u8, kind: event_log.McpFailureKind }{
        .{ .server = "docs", .tool = "search", .kind = .timeout },
        .{ .server = "docs", .tool = "search", .kind = .timeout },
        .{ .server = "docs", .tool = "search", .kind = .rpc_error },
        .{ .server = "docs", .tool = "resources/read", .kind = .timeout },
        .{ .server = "mirror", .tool = "search", .kind = .timeout },
    };
    var timeout_offsets: [2][2]event_log.Offset = undefined;
    var legacy_offsets: [2]event_log.Offset = undefined;
    for (0..2) |i| {
        var writer = try event_log.SessionWriter.open(allocator, io, tmp.dir);
        defer writer.close();
        const req = try writer.append(.{ .user_request = .{ .text = "Search and read documentation" } });
        const reply = try writer.append(.{ .model_reply = .{ .model = "m", .kind = .tool_calls, .text = "", .request = req } });
        const exec = try writer.append(.{ .execution = .{ .reply = reply } });
        for (failures, 0..) |failure, j| {
            const args = if (i == 0) "{\"uri\":\"private://first\"}" else "{\"uri\":\"private://second\"}";
            const call = try writer.append(.{ .mcp_call = .{ .execution = exec, .server = failure.server, .tool = failure.tool, .arguments_json = args } });
            const offset = try writer.append(.{ .mcp_result = .{
                .call = call,
                .ok = false,
                .failure_kind = failure.kind,
                .text = if (i == 0) "first response payload" else "second response payload",
            } });
            if (j < 2) timeout_offsets[i][j] = offset;
        }
        const success = try writer.append(.{ .mcp_call = .{ .execution = exec, .server = "docs", .tool = "success-only" } });
        _ = try writer.append(.{ .mcp_result = .{ .call = success, .ok = true, .text = "successful payload" } });
        if (i == 0) {
            for (0..2) |_| {
                const one_off = try writer.append(.{ .mcp_call = .{ .execution = exec, .server = "docs", .tool = "search" } });
                _ = try writer.append(.{ .mcp_result = .{ .call = one_off, .ok = false, .failure_kind = .denied, .text = "denied payload" } });
            }
        }
        const legacy_call = try writer.append(.{ .mcp_call = .{ .execution = exec, .server = "docs", .tool = "search" } });
        const log = &writer.log.?;
        legacy_offsets[i] = log.end;
        const old_body = try std.json.Stringify.valueAlloc(allocator, .{
            .schema_version = event_log.schema_version,
            .session = writer.session,
            .session_id = writer.currentSessionId(),
            .seq = log.entries.items.len,
            .event = .{ .mcp_result = .{ .call = legacy_call, .ok = false, .text = "timeout (private legacy payload)" } },
        }, .{});
        defer allocator.free(old_body);
        const old_line = try std.fmt.allocPrint(allocator, "{{\"crc32\":\"{x:0>8}\",{s}\n", .{ std.hash.Crc32.hash(old_body), old_body[1..] });
        defer allocator.free(old_line);
        try log.file.writePositionalAll(io, old_line, legacy_offsets[i]);
    }

    const report = try analyzeHotspots(allocator, io, tmp.dir, 2);
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 5), report.totalPatterns());
    const expected = [_]struct { server: []const u8, tool: []const u8, kind: ?event_log.McpFailureKind, count: usize }{
        .{ .server = "docs", .tool = "search", .kind = .timeout, .count = 4 },
        .{ .server = "docs", .tool = "resources/read", .kind = .timeout, .count = 2 },
        .{ .server = "docs", .tool = "search", .kind = .rpc_error, .count = 2 },
        .{ .server = "docs", .tool = "search", .kind = null, .count = 2 },
        .{ .server = "mirror", .tool = "search", .kind = .timeout, .count = 2 },
    };
    for (report.mcp_errors, expected) |item, want| {
        try std.testing.expectEqualStrings(want.server, item.server);
        try std.testing.expectEqualStrings(want.tool, item.tool);
        try std.testing.expectEqual(want.kind, item.failure_kind);
        try std.testing.expectEqual(want.count, item.occurrence_count);
        try std.testing.expectEqual(@as(usize, 2), item.session_count);
        try std.testing.expectEqual(want.count, item.citations.len);
        for (item.citations, 0..) |citation, j| {
            var log = try event_log.Log.openReadOnly(allocator, io, tmp.dir, citation.session_id);
            defer log.close();
            const rec = try log.read(allocator, citation.offset);
            defer rec.deinit();
            try std.testing.expectEqual(citation.seq, rec.value.seq);
            try std.testing.expect(rec.value.event == .mcp_result);
            try std.testing.expectEqual(want.kind, rec.value.event.mcp_result.failure_kind);
            const parent = try log.read(allocator, rec.value.event.mcp_result.call);
            defer parent.deinit();
            try std.testing.expectEqualStrings(want.server, parent.value.event.mcp_call.server);
            try std.testing.expectEqualStrings(want.tool, parent.value.event.mcp_call.tool);
            if (want.count == 4) try std.testing.expectEqual(timeout_offsets[j / 2][j % 2], citation.offset);
            if (want.kind == null) try std.testing.expectEqual(legacy_offsets[j], citation.offset);
        }
    }
    const evidence = try formatAuthoringEvidence(allocator, report);
    defer allocator.free(evidence);
    try std.testing.expect(std.mem.indexOf(u8, evidence, "[unclassified] (2 sessions, 2 occurrences)") != null);
    for ([_][]const u8{ "private legacy payload", "first response payload", "second response payload", "private://", "success-only" }) |private_text| {
        try std.testing.expect(std.mem.indexOf(u8, evidence, private_text) == null);
    }
}

test "hotspot skill provenance detects a changed git head" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "abcdef1234567890abcdef1234567890abcdef12\n" });

    const skill_md =
        \\---
        \\name: zig-build-workflow
        \\description: Use when verifying Zig changes.
        \\provenance_git_heads:
        \\  - abcdef123456
        \\---
        \\Run zig build test.
    ;
    try std.testing.expect(!try isSkillStale(allocator, io, tmp.dir, skill_md));
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "9999999999999999999999999999999999999999\n" });
    try std.testing.expect(try isSkillStale(allocator, io, tmp.dir, skill_md));
}
