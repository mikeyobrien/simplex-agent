const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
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

pub const HotspotReport = struct {
    sessions_scanned: usize,
    recall_queries: []RecallQueryHotspot,
    retrieved_events: []RetrievedEventHotspot,
    bash_fix_loops: []BashFixHotspot,

    pub fn deinit(self: HotspotReport, allocator: Allocator) void {
        for (self.recall_queries) |item| item.deinit(allocator);
        allocator.free(self.recall_queries);
        for (self.retrieved_events) |item| item.deinit(allocator);
        allocator.free(self.retrieved_events);
        for (self.bash_fix_loops) |item| item.deinit(allocator);
        allocator.free(self.bash_fix_loops);
    }

    pub fn totalPatterns(self: HotspotReport) usize {
        return self.recall_queries.len + self.retrieved_events.len + self.bash_fix_loops.len;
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
    defer {
        for (session_ids) |id| allocator.free(id);
        allocator.free(session_ids);
    }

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

    return .{
        .sessions_scanned = sessions_scanned,
        .recall_queries = recall_queries,
        .retrieved_events = retrieved_events,
        .bash_fix_loops = bash_fix_loops,
    };
}

const HotspotAccumulator = struct {
    query_map: std.StringHashMapUnmanaged(QueryBucket) = .empty,
    hit_map: std.StringHashMapUnmanaged(RetrievedBucket) = .empty,
    fix_map: std.StringHashMapUnmanaged(BashFixBucket) = .empty,

    fn deinit(self: *HotspotAccumulator, allocator: Allocator) void {
        deinitBucketMap(allocator, &self.query_map);
        deinitBucketMap(allocator, &self.hit_map);
        deinitBucketMap(allocator, &self.fix_map);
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

        for (log.entries.items) |entry| {
            const parsed = log.read(allocator, entry.offset) catch continue;
            defer parsed.deinit();

            switch (parsed.value.event) {
                .session_start => |meta| {
                    if (meta.git_head) |h| {
                        if (session_git_head) |old| allocator.free(old);
                        session_git_head = try allocator.dupe(u8, h);
                    }
                },
                .recall_call => |rc| {
                    try self.recordRecallCall(allocator, sid, session_git_head, entry, rc.query);
                },
                .recall_result => |rr| {
                    try self.recordRecallResult(allocator, log, sid, session_git_head, rr.hit_offsets);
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
                else => {},
            }
        }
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
    ) !void {
        for (hit_offsets) |hit_off| {
            const target_rec = log.read(allocator, hit_off) catch continue;
            defer target_rec.deinit();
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
            if (a.session_count != b.session_count) return a.session_count > b.session_count;
            if (a.occurrence_count != b.occurrence_count) return a.occurrence_count > b.occurrence_count;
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
            if (a.session_count != b.session_count) return a.session_count > b.session_count;
            if (a.retrieval_count != b.retrieval_count) return a.retrieval_count > b.retrieval_count;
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
            if (a.session_count != b.session_count) return a.session_count > b.session_count;
            if (a.occurrence_count != b.occurrence_count) return a.occurrence_count > b.occurrence_count;
            return std.mem.order(u8, a.failing_command, b.failing_command) == .lt;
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

fn appendUniqueString(allocator: Allocator, list: *std.ArrayList([]const u8), item: []const u8) error{OutOfMemory}!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, item)) return;
    }
    try list.append(allocator, item);
}

pub fn formatSkillDraft(
    allocator: Allocator,
    report: HotspotReport,
    skill_name: []const u8,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var heads: std.ArrayList([]const u8) = .empty;
    defer heads.deinit(allocator);
    var sessions: std.ArrayList([]const u8) = .empty;
    defer sessions.deinit(allocator);

    for (report.bash_fix_loops) |item| {
        for (item.citations) |c| {
            try appendUniqueString(allocator, &sessions, c.session_id);
            if (c.git_head) |h| try appendUniqueString(allocator, &heads, h);
        }
    }
    for (report.recall_queries) |item| {
        for (item.citations) |c| {
            try appendUniqueString(allocator, &sessions, c.session_id);
            if (c.git_head) |h| try appendUniqueString(allocator, &heads, h);
        }
    }
    for (report.retrieved_events) |item| {
        for (item.citations) |c| {
            try appendUniqueString(allocator, &sessions, c.session_id);
            if (c.git_head) |h| try appendUniqueString(allocator, &heads, h);
        }
    }

    try out.print(allocator, "---\nname: {s}\ndescription: Curated workspace workflow promoted from recurring cross-session hotspots.\nprovenance_sessions:\n", .{skill_name});
    for (sessions.items) |sid| {
        try out.print(allocator, "  - {s}\n", .{sid});
    }
    try out.appendSlice(allocator, "provenance_git_heads:\n");
    for (heads.items) |h| {
        try out.print(allocator, "  - {s}\n", .{h});
    }
    try out.print(allocator, "---\n\n# {s}\n\n", .{skill_name});

    if (report.bash_fix_loops.len > 0) {
        try out.appendSlice(allocator, "## Verified Bash Error-to-Fix Patterns\n\n");
        for (report.bash_fix_loops, 0..) |item, idx| {
            try out.print(
                allocator,
                "{d}. When `{s}` fails (exit {d}), run `{s}` ({d} sessions, {d} occurrences).\n   Sources:",
                .{ idx + 1, item.failing_command, item.exit_code, item.fix_command, item.session_count, item.occurrence_count },
            );
            for (item.citations) |c| {
                if (c.fix_seq) |fseq| {
                    try out.print(allocator, " `{s}#{d}->{d}`", .{ c.session_id, c.seq, fseq });
                } else {
                    try out.print(allocator, " `{s}#{d}`", .{ c.session_id, c.seq });
                }
            }
            try out.appendSlice(allocator, "\n\n");
        }
    }

    if (report.recall_queries.len > 0) {
        try out.appendSlice(allocator, "## Frequently Recalled Queries\n\n");
        for (report.recall_queries, 0..) |item, idx| {
            try out.print(
                allocator,
                "{d}. `{s}` ({d} sessions, {d} calls).\n   Sources:",
                .{ idx + 1, item.sample_query, item.session_count, item.occurrence_count },
            );
            for (item.citations) |c| {
                try out.print(allocator, " `{s}#{d}`", .{ c.session_id, c.seq });
            }
            try out.appendSlice(allocator, "\n\n");
        }
    }

    if (report.retrieved_events.len > 0) {
        try out.appendSlice(allocator, "## Frequently Retrieved Events\n\n");
        for (report.retrieved_events, 0..) |item, idx| {
            try out.print(
                allocator,
                "{d}. [{s}] `{s}` ({d} sessions, {d} retrievals).\n   Sources:",
                .{ idx + 1, @tagName(item.kind), item.snippet, item.session_count, item.retrieval_count },
            );
            for (item.citations) |c| {
                try out.print(allocator, " `{s}#{d}`", .{ c.session_id, c.seq });
            }
            try out.appendSlice(allocator, "\n\n");
        }
    }

    return out.toOwnedSlice(allocator);
}

pub fn promoteHotspotsToSkill(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    skill_name: []const u8,
    min_sessions: usize,
) ![]u8 {
    return promoteHotspotsToSkillAt(allocator, io, workspace, workspace, skill_name, min_sessions);
}

pub fn promoteHotspotsToSkillAt(
    allocator: Allocator,
    io: Io,
    storage: Dir,
    workspace: Dir,
    skill_name: []const u8,
    min_sessions: usize,
) ![]u8 {
    if (!isValidSkillName(skill_name)) return error.InvalidSkillName;

    const report = try analyzeHotspots(allocator, io, storage, min_sessions);
    defer report.deinit(allocator);
    if (report.totalPatterns() == 0) return error.NoHotspotsFound;

    const draft = try formatSkillDraft(allocator, report, skill_name);
    defer allocator.free(draft);

    const rel_dir = try std.fmt.allocPrint(allocator, ".simplex/skills/{s}", .{skill_name});
    defer allocator.free(rel_dir);
    try workspace.createDirPath(io, rel_dir);

    const rel_path = try std.fmt.allocPrint(allocator, ".simplex/skills/{s}/SKILL.md", .{skill_name});
    errdefer allocator.free(rel_path);
    try workspace.writeFile(io, .{ .sub_path = rel_path, .data = draft });
    return rel_path;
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

test "analyzeHotspots ranks repeated recall queries, retrieved hits, and bash error-to-fix loops across sessions while ignoring one-offs and promotes provenance-stamped skills" {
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

    const skill_path = try promoteHotspotsToSkill(allocator, io, tmp.dir, "zig-build-workflow", 2);
    defer allocator.free(skill_path);
    try std.testing.expectEqualStrings(".simplex/skills/zig-build-workflow/SKILL.md", skill_path);

    const skill_md = try tmp.dir.readFileAlloc(io, skill_path, allocator, .limited(64 * 1024));
    defer allocator.free(skill_md);
    try std.testing.expect(std.mem.indexOf(u8, skill_md, "provenance_git_heads:") != null);
    try std.testing.expect(std.mem.indexOf(u8, skill_md, "abcdef123456") != null);
    try std.testing.expect(std.mem.indexOf(u8, skill_md, sids[0]) != null);
    try std.testing.expect(std.mem.indexOf(u8, skill_md, "zig build test") != null);
    try std.testing.expect(!try isSkillStale(allocator, io, tmp.dir, skill_md));

    try tmp.dir.writeFile(io, .{ .sub_path = ".git/refs/heads/main", .data = "9999999999999999999999999999999999999999\n" });
    try std.testing.expect(try isSkillStale(allocator, io, tmp.dir, skill_md));

    const after_log_bytes = try tmp.dir.readFileAlloc(io, session0_path, allocator, .limited(64 * 1024));
    defer allocator.free(after_log_bytes);
    try std.testing.expectEqualStrings(before_log_bytes, after_log_bytes);
}
