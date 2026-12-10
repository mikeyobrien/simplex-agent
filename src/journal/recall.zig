const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const event_log = @import("event_log.zig");
const instructions = @import("../instructions.zig");

pub const QueryOptions = struct {
    query: []const u8 = "",
    limit: usize = 5,
    session_id: ?[]const u8 = null,
    exclude_session_id: ?[]const u8 = null,
    lineage_root_id: ?[]const u8 = null,
    kind: ?std.meta.Tag(event_log.Event) = null,
    git_branch: ?[]const u8 = null,
    after_ms: ?i64 = null,
    before_ms: ?i64 = null,
};

pub const Hit = struct {
    session_id: []u8,
    offset: event_log.Offset,
    seq: u64,
    turn_id: ?event_log.Offset,
    timestamp_ms: i64,
    kind: std.meta.Tag(event_log.Event),
    git_branch: ?[]u8 = null,
    score: f64,
    snippet: []u8,
    stdout_blob: ?[]u8 = null,
    stderr_blob: ?[]u8 = null,
    source: ?[]u8 = null,

    pub fn deinit(self: Hit, allocator: Allocator) void {
        allocator.free(self.session_id);
        if (self.git_branch) |b| allocator.free(b);
        allocator.free(self.snippet);
        if (self.stdout_blob) |p| allocator.free(p);
        if (self.stderr_blob) |p| allocator.free(p);
        if (self.source) |s| allocator.free(s);
    }
};

pub const SearchRoot = struct {
    dir: Dir,
    label: ?[]const u8 = null,
};

pub const LoadedEvent = struct {
    session_id: []u8,
    offset: event_log.Offset,
    parsed: std.json.Parsed(event_log.Record),

    pub fn deinit(self: LoadedEvent, allocator: Allocator) void {
        allocator.free(self.session_id);
        self.parsed.deinit();
    }
};

pub const FullBashOutput = struct {
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: FullBashOutput, allocator: Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

pub const Embedder = struct {
    ctx: *anyopaque,
    embedFn: *const fn (ctx: *anyopaque, allocator: Allocator, texts: []const []const u8) anyerror![][]f32,

    pub fn embed(self: Embedder, allocator: Allocator, texts: []const []const u8) anyerror![][]f32 {
        return self.embedFn(self.ctx, allocator, texts);
    }
};

const Candidate = struct {
    session_id: []const u8,
    offset: event_log.Offset,
    seq: u64,
    turn_id: ?event_log.Offset,
    timestamp_ms: i64,
    kind: std.meta.Tag(event_log.Event),
    git_branch: ?[]const u8 = null,
    source: ?[]const u8 = null,
    text: []const u8 = "",
    snippet: []const u8 = "",
    stdout_blob: ?[]const u8 = null,
    stderr_blob: ?[]const u8 = null,
    doc_len: usize = 0,
    tf: []usize = &.{},
    bm25_score: f64 = 0,
    dense_score: f64 = 0,
    combined_score: f64 = 0,
};

const min_dense_cosine: f64 = 0.35;
const rrf_k: f64 = 60.0;
const bm25_k1: f64 = 1.2;
const bm25_b: f64 = 0.75;
const max_snippet_bytes: usize = 400;

pub fn search(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    opts: QueryOptions,
) ![]Hit {
    return searchHybrid(allocator, io, workspace, opts, null);
}

pub fn searchRoots(
    allocator: Allocator,
    io: Io,
    roots: []const SearchRoot,
    opts: QueryOptions,
) ![]Hit {
    return searchHybridRoots(allocator, io, roots, opts, null);
}

pub fn searchHybrid(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    opts: QueryOptions,
    maybe_embedder: ?Embedder,
) ![]Hit {
    const roots = [_]SearchRoot{.{ .dir = workspace }};
    return searchHybridRoots(allocator, io, &roots, opts, maybe_embedder);
}

pub fn searchHybridRoots(
    allocator: Allocator,
    io: Io,
    roots: []const SearchRoot,
    opts: QueryOptions,
    maybe_embedder: ?Embedder,
) ![]Hit {
    if (opts.limit == 0 or roots.len == 0) return allocator.alloc(Hit, 0);

    var cand_arena = std.heap.ArenaAllocator.init(allocator);
    defer cand_arena.deinit();
    const ca = cand_arena.allocator();

    var line_arena = std.heap.ArenaAllocator.init(allocator);
    defer line_arena.deinit();

    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(allocator);

    const trimmed_query = std.mem.trim(u8, opts.query, " \t\r\n");
    const is_recent_only = trimmed_query.len == 0;
    const need_all_for_dense = !is_recent_only and maybe_embedder != null;

    var query_tokens: std.ArrayList([]u8) = .empty;
    if (!is_recent_only) {
        query_tokens = try tokenizeUnique(ca, trimmed_query);
    }

    const df = try ca.alloc(usize, query_tokens.items.len);
    @memset(df, 0);
    const sess_df = try ca.alloc(usize, query_tokens.items.len);
    const tf_scratch = try ca.alloc(usize, query_tokens.items.len);

    var candidates: std.ArrayList(Candidate) = .empty;
    var total_docs: usize = 0;
    var total_len: usize = 0;

    for (roots) |root| {
        const session_ids = try event_log.listSessionIds(allocator, io, root.dir);
        defer event_log.freeSessionIds(allocator, session_ids);
        if (session_ids.len == 0) continue;

        const sessions_dir = event_log.Log.openSessionsDirReadOnly(io, root.dir) catch continue;
        defer sessions_dir.close(io);

        const source_in_arena: ?[]const u8 = if (root.label) |lbl| try ca.dupe(u8, lbl) else null;

        const lineage: ?LineageScan = if (opts.lineage_root_id) |root_id|
            try LineageScan.collect(allocator, ca, io, root.dir, sessions_dir, session_ids, root_id, &read_buf, &line_arena)
        else
            null;

        for (session_ids) |sid| {
            if (opts.session_id) |only_sid| {
                if (!std.mem.eql(u8, sid, only_sid)) continue;
            }
            if (opts.exclude_session_id) |skip_sid| {
                if (std.mem.eql(u8, sid, skip_sid)) continue;
            }

            const sid_in_arena = try ca.dupe(u8, sid);
            @memset(sess_df, 0);
            const start_len = candidates.items.len;
            const cutoff: ?Candidate = if (is_recent_only and candidates.items.len >= opts.limit)
                candidates.items[opts.limit - 1]
            else
                null;

            var scan_ctx = SessionScanContext{
                .ca = ca,
                .opts = opts,
                .lineage = if (lineage != null) &lineage.? else null,
                .sid = sid_in_arena,
                .source = source_in_arena,
                .is_recent_only = is_recent_only,
                .need_all_for_dense = need_all_for_dense,
                .query_tokens = query_tokens.items,
                .tf_scratch = tf_scratch,
                .sess_df = sess_df,
                .candidates = &candidates,
                .global_cutoff = cutoff,
            };

            event_log.Log.scanSessionFile(
                allocator,
                io,
                sessions_dir,
                sid,
                &read_buf,
                &line_arena,
                &scan_ctx,
                SessionScanContext.onRecord,
            ) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    candidates.shrinkRetainingCapacity(start_len);
                    _ = line_arena.reset(.retain_capacity);
                    continue;
                },
            };

            total_docs += scan_ctx.sess_docs;
            total_len += scan_ctx.sess_total_len;
            for (sess_df, 0..) |c, qi| df[qi] += c;

            if (is_recent_only and candidates.items.len >= opts.limit) {
                std.mem.sort(Candidate, candidates.items, {}, compareNewerCandidate);
                candidates.shrinkRetainingCapacity(opts.limit);
            }
        }
    }

    if (candidates.items.len == 0) return allocator.alloc(Hit, 0);

    if (is_recent_only) {
        std.mem.sort(Candidate, candidates.items, {}, compareNewerCandidate);
        return materializeHits(allocator, candidates.items, opts.limit, false);
    }

    return rankAndMaterializeHits(
        allocator,
        ca,
        candidates.items,
        trimmed_query,
        total_docs,
        total_len,
        df,
        opts.limit,
        maybe_embedder,
    );
}

const LineageScan = struct {
    allocator: Allocator,
    root_id: []const u8,
    sid: []const u8 = "",
    sessions: std.StringHashMapUnmanaged(void) = .empty,
    turns: std.ArrayList(Turn) = .empty,

    const Turn = struct { sid: []const u8, offset: event_log.Offset };

    fn collect(
        allocator: Allocator,
        ca: Allocator,
        io: Io,
        workspace: Dir,
        sessions_dir: Dir,
        session_ids: []const []u8,
        root_id: []const u8,
        read_buf: *std.ArrayList(u8),
        line_arena: *std.heap.ArenaAllocator,
    ) !LineageScan {
        var scan: LineageScan = .{ .allocator = ca, .root_id = root_id };
        for (session_ids) |sid| {
            scan.sid = sid;
            event_log.Log.scanSessionFile(allocator, io, sessions_dir, sid, read_buf, line_arena, &scan, onRecord) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => _ = line_arena.reset(.retain_capacity),
            };
        }
        for (scan.turns.items) |*link| {
            if (scan.sessions.contains(link.sid)) continue;
            const origin = readEvent(allocator, io, workspace, link.sid, link.offset) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer origin.deinit(allocator);
            link.offset = origin.parsed.value.turn_id orelse link.offset;
        }
        return scan;
    }

    fn onRecord(self: *LineageScan, offset: event_log.Offset, rec: event_log.Record) !void {
        switch (rec.event) {
            .session_start => |meta| {
                const lineage = meta.lineage orelse return;
                if (!self.matchesRoot(lineage)) return;
                try self.sessions.put(self.allocator, self.sid, {});
                try self.recordOrigin(lineage);
            },
            .user_request => |req| {
                const lineage = req.lineage orelse return;
                if (!self.matchesRoot(lineage)) return;
                try self.addTurn(self.sid, offset);
                try self.recordOrigin(lineage);
            },
            .delegation_queued => |event| {
                const turn_offset = rec.turn_id orelse offset;
                if (event.lineage) |lineage| {
                    if (!self.matchesRoot(lineage)) return;
                    try self.addTurn(self.sid, turn_offset);
                    try self.recordOrigin(lineage);
                } else if (std.mem.eql(u8, event.queued.id, self.root_id)) {
                    try self.addTurn(self.sid, turn_offset);
                }
            },
            .wake_fired => |wake| {
                if (!self.matchesRoot(wake.lineage)) return;
                try self.addTurn(self.sid, wake.request orelse rec.turn_id orelse offset);
                try self.recordOrigin(wake.lineage);
            },
            else => {},
        }
    }

    fn matchesRoot(self: *const LineageScan, lineage: event_log.Lineage) bool {
        return std.mem.eql(u8, lineage.lineage_root_id, self.root_id);
    }

    fn recordOrigin(self: *LineageScan, lineage: event_log.Lineage) !void {
        const origin_sid = lineage.origin_session_id orelse return;
        const origin = lineage.origin_event_offset orelse return;
        try self.addTurn(try self.allocator.dupe(u8, origin_sid), origin);
    }

    fn addTurn(self: *LineageScan, sid: []const u8, offset: event_log.Offset) !void {
        try self.turns.append(self.allocator, .{ .sid = sid, .offset = offset });
    }

    fn contains(self: *const LineageScan, sid: []const u8, offset: event_log.Offset, turn_id: ?event_log.Offset) bool {
        if (self.sessions.contains(sid)) return true;
        for (self.turns.items) |link| {
            if ((link.offset == offset or link.offset == turn_id) and std.mem.eql(u8, link.sid, sid)) return true;
        }
        return false;
    }
};

const SessionScanContext = struct {
    ca: Allocator,
    opts: QueryOptions,
    lineage: ?*const LineageScan,
    sid: []const u8,
    source: ?[]const u8 = null,
    is_recent_only: bool,
    need_all_for_dense: bool,
    query_tokens: []const []u8,
    tf_scratch: []usize,
    sess_df: []usize,
    sess_docs: usize = 0,
    sess_total_len: usize = 0,
    session_branch: ?[]const u8 = null,
    candidates: *std.ArrayList(Candidate),
    global_cutoff: ?Candidate = null,

    fn onRecord(self: *SessionScanContext, offset: event_log.Offset, rec: event_log.Record) !void {
        const kind = std.meta.activeTag(rec.event);
        if (kind == .session_start) {
            if (rec.event.session_start.git_branch) |b| {
                self.session_branch = try self.ca.dupe(u8, b);
            }
            return;
        }
        if (self.lineage) |lineage| if (!lineage.contains(self.sid, offset, rec.turn_id)) return;
        if (!self.matchesFilters(kind, rec)) return;

        if (self.is_recent_only) {
            if (self.global_cutoff) |cut| {
                if (!isNewerKey(rec.timestamp_ms, self.sid, rec.seq, cut.timestamp_ms, cut.session_id, cut.seq)) {
                    return;
                }
            }
            try self.appendCandidate(offset, rec, kind, "", 0, &.{});
            return;
        }

        @memset(self.tf_scratch, 0);
        const doc_len = scanEventTokens(rec.event, self.query_tokens, self.tf_scratch);
        self.sess_docs += 1;
        self.sess_total_len += doc_len;

        var any_match = false;
        for (self.tf_scratch, 0..) |count, qi| {
            if (count > 0) {
                self.sess_df[qi] += 1;
                any_match = true;
            }
        }
        if (!any_match and !self.need_all_for_dense) return;

        const text: []const u8 = if (self.need_all_for_dense)
            try extractEventText(self.ca, rec.event)
        else
            "";
        const tf_copy: []usize = if (any_match) blk: {
            const buf = try self.ca.alloc(usize, self.tf_scratch.len);
            @memcpy(buf, self.tf_scratch);
            break :blk buf;
        } else &.{};

        try self.appendCandidate(offset, rec, kind, text, doc_len, tf_copy);
    }

    fn matchesFilters(self: *const SessionScanContext, kind: std.meta.Tag(event_log.Event), rec: event_log.Record) bool {
        if (!isIndexableKind(kind)) return false;
        if (self.opts.kind) |want_kind| {
            if (kind != want_kind) return false;
        }
        if (self.opts.after_ms) |after| {
            if (rec.timestamp_ms < after) return false;
        }
        if (self.opts.before_ms) |before| {
            if (rec.timestamp_ms > before) return false;
        }
        if (self.opts.git_branch) |want_branch| {
            const cur_branch = self.session_branch orelse return false;
            if (!std.mem.eql(u8, cur_branch, want_branch)) return false;
        }
        return hasIndexableText(rec.event);
    }

    fn appendCandidate(
        self: *SessionScanContext,
        offset: event_log.Offset,
        rec: event_log.Record,
        kind: std.meta.Tag(event_log.Event),
        text: []const u8,
        doc_len: usize,
        tf: []usize,
    ) !void {
        const turn_id = rec.turn_id orelse (if (kind == .user_request) offset else null);
        const snippet = try makeEventSnippet(self.ca, rec.event, max_snippet_bytes);
        var stdout_blob: ?[]const u8 = null;
        var stderr_blob: ?[]const u8 = null;
        if (rec.event == .bash_result) {
            if (rec.event.bash_result.stdout_blob) |p| stdout_blob = try self.ca.dupe(u8, p);
            if (rec.event.bash_result.stderr_blob) |p| stderr_blob = try self.ca.dupe(u8, p);
        }
        try self.candidates.append(self.ca, .{
            .session_id = self.sid,
            .offset = offset,
            .seq = rec.seq,
            .turn_id = turn_id,
            .timestamp_ms = rec.timestamp_ms,
            .kind = kind,
            .git_branch = self.session_branch,
            .source = self.source,
            .text = text,
            .snippet = snippet,
            .stdout_blob = stdout_blob,
            .stderr_blob = stderr_blob,
            .doc_len = doc_len,
            .tf = tf,
        });
    }
};

fn rankAndMaterializeHits(
    allocator: Allocator,
    ca: Allocator,
    candidates: []Candidate,
    trimmed_query: []const u8,
    total_docs: usize,
    total_len: usize,
    df: []const usize,
    limit: usize,
    maybe_embedder: ?Embedder,
) ![]Hit {
    scoreBm25(candidates, total_docs, total_len, df);

    var has_dense = false;
    if (maybe_embedder) |embedder| {
        if (scoreDense(allocator, candidates, trimmed_query, embedder)) {
            has_dense = true;
        } else |_| {}
    }

    if (has_dense) {
        try fuseRrf(ca, candidates);
    } else {
        for (candidates) |*c| c.combined_score = c.bm25_score;
    }

    std.mem.sort(Candidate, candidates, {}, struct {
        fn better(_: void, a: Candidate, b: Candidate) bool {
            if (a.combined_score != b.combined_score) return a.combined_score > b.combined_score;
            if (a.timestamp_ms != b.timestamp_ms) return a.timestamp_ms > b.timestamp_ms;
            return a.seq > b.seq;
        }
    }.better);

    return materializeHits(allocator, candidates, limit, true);
}

fn isNewerKey(
    a_ts: i64,
    a_sid: []const u8,
    a_seq: u64,
    b_ts: i64,
    b_sid: []const u8,
    b_seq: u64,
) bool {
    if (a_ts != b_ts) return a_ts > b_ts;
    const ord = std.mem.order(u8, a_sid, b_sid);
    if (ord != .eq) return ord == .gt;
    return a_seq > b_seq;
}

fn compareNewerCandidate(_: void, a: Candidate, b: Candidate) bool {
    return isNewerKey(a.timestamp_ms, a.session_id, a.seq, b.timestamp_ms, b.session_id, b.seq);
}

pub fn readEvent(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    session_id: []const u8,
    offset: event_log.Offset,
) !LoadedEvent {
    var log = try event_log.Log.openReadOnly(allocator, io, workspace, session_id);
    defer log.close();

    return loadEvent(allocator, &log, session_id, offset);
}

fn loadEvent(allocator: Allocator, log: *const event_log.Log, session_id: []const u8, offset: event_log.Offset) !LoadedEvent {
    const parsed = try log.read(allocator, offset);
    errdefer parsed.deinit();
    const sid_copy = try allocator.dupe(u8, session_id);
    return .{
        .session_id = sid_copy,
        .offset = offset,
        .parsed = parsed,
    };
}

pub fn readWindow(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    session_id: []const u8,
    center_seq: u64,
    before: usize,
    after: usize,
) ![]LoadedEvent {
    var log = try event_log.Log.openReadOnly(allocator, io, workspace, session_id);
    defer log.close();

    const start_seq = if (center_seq > before) center_seq - before else 0;
    const end_seq = center_seq + after;

    var out: std.ArrayList(LoadedEvent) = .empty;
    errdefer {
        for (out.items) |item| item.deinit(allocator);
        out.deinit(allocator);
    }

    for (log.entries.items) |entry| {
        if (entry.seq < start_seq or entry.seq > end_seq) continue;
        const loaded = try loadEvent(allocator, &log, session_id, entry.offset);
        errdefer loaded.deinit(allocator);
        try out.append(allocator, loaded);
    }

    return out.toOwnedSlice(allocator);
}

pub fn readTurn(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    session_id: []const u8,
    turn_id: event_log.Offset,
) ![]LoadedEvent {
    var log = try event_log.Log.openReadOnly(allocator, io, workspace, session_id);
    defer log.close();

    var out: std.ArrayList(LoadedEvent) = .empty;
    errdefer {
        for (out.items) |item| item.deinit(allocator);
        out.deinit(allocator);
    }

    for (log.entries.items) |entry| {
        if (entry.turn_id != turn_id and entry.offset != turn_id) continue;
        const loaded = try loadEvent(allocator, &log, session_id, entry.offset);
        errdefer loaded.deinit(allocator);
        try out.append(allocator, loaded);
    }

    return out.toOwnedSlice(allocator);
}

pub fn readBashOutput(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    record: event_log.Record,
) !FullBashOutput {
    if (record.event != .bash_result) return error.NotBashResult;
    const res = record.event.bash_result;
    const stdout = if (res.stdout_blob) |blob|
        try event_log.readBlob(allocator, io, workspace, blob, null)
    else
        try allocator.dupe(u8, res.stdout);
    errdefer allocator.free(stdout);

    const stderr = if (res.stderr_blob) |blob|
        try event_log.readBlob(allocator, io, workspace, blob, null)
    else
        try allocator.dupe(u8, res.stderr);
    return .{
        .stdout = stdout,
        .stderr = stderr,
    };
}

fn hasIndexableText(event: event_log.Event) bool {
    return switch (event) {
        .user_request => |r| std.mem.trim(u8, r.text, " \t\r\n").len > 0,
        .model_reply => |r| std.mem.trim(u8, r.text, " \t\r\n").len > 0 or
            (if (r.reasoning) |rs| std.mem.trim(u8, rs, " \t\r\n").len > 0 else false),
        .bash_call, .bash_result, .mcp_call => true,
        .execution_result => |e| std.mem.trim(u8, e.value, " \t\r\n").len > 0,
        .mcp_result => |r| std.mem.trim(u8, r.text, " \t\r\n").len > 0,
        .park_event => |p| if (p.message) |m| m.len > 0 else false,
        .session_start, .handback_report, .external_trigger_goal, .execution, .recall_call, .recall_result, .turn_end, .delegation_queued, .wake_fired, .hook_event => false,
    };
}

fn makeEventSnippet(allocator: Allocator, event: event_log.Event, max_bytes: usize) error{OutOfMemory}![]u8 {
    const display = try extractDisplayText(allocator, event);
    defer allocator.free(display);
    return makeSnippet(allocator, display, max_bytes);
}

fn scanEventTokens(
    event: event_log.Event,
    query_tokens: []const []u8,
    tf_out: []usize,
) usize {
    return switch (event) {
        .user_request => |r| scanTextTokens(r.text, query_tokens, tf_out),
        .model_reply => |r| blk: {
            var total = scanTextTokens(r.text, query_tokens, tf_out);
            if (r.reasoning) |rs| total += scanTextTokens(rs, query_tokens, tf_out);
            break :blk total;
        },
        .bash_call => |c| blk: {
            var total = scanTextTokens(c.command, query_tokens, tf_out);
            if (c.reasoning) |rs| total += scanTextTokens(rs, query_tokens, tf_out);
            break :blk total;
        },
        .bash_result => |r| blk: {
            var code_buf: [24]u8 = undefined;
            const code_str = std.fmt.bufPrint(&code_buf, "exit {d}", .{r.exit_code}) catch "exit 0";
            var total = scanTextTokens(code_str, query_tokens, tf_out);
            if (r.stdout.len > 0) total += scanTextTokens(r.stdout, query_tokens, tf_out);
            if (r.stderr.len > 0) total += scanTextTokens(r.stderr, query_tokens, tf_out);
            break :blk total;
        },
        .execution_result => |e| scanTextTokens(e.value, query_tokens, tf_out),
        .mcp_call => |c| blk: {
            var total = scanTextTokens(c.server, query_tokens, tf_out);
            total += scanTextTokens(c.tool, query_tokens, tf_out);
            total += scanTextTokens(c.arguments_json, query_tokens, tf_out);
            break :blk total;
        },
        .mcp_result => |r| scanTextTokens(r.text, query_tokens, tf_out),
        .park_event => |p| if (p.message) |m| scanTextTokens(m, query_tokens, tf_out) else 0,
        .session_start, .handback_report, .external_trigger_goal, .execution, .recall_call, .recall_result, .turn_end, .delegation_queued, .wake_fired, .hook_event => 0,
    };
}

fn recordTokenSlice(tok: []const u8, query_tokens: []const []u8, tf_out: []usize) usize {
    if (tok.len == 0) return 0;
    for (query_tokens, 0..) |qtok, qi| {
        if (tok.len == qtok.len and std.ascii.eqlIgnoreCase(tok, qtok)) {
            tf_out[qi] += 1;
        }
    }
    return 1;
}

fn scanTextTokens(text: []const u8, query_tokens: []const []u8, tf_out: []usize) usize {
    const Visitor = struct {
        query_tokens: []const []u8,
        tf_out: []usize,
        count: usize = 0,

        fn onToken(self: *@This(), tok: []const u8) error{}!void {
            self.count += recordTokenSlice(tok, self.query_tokens, self.tf_out);
        }
    };
    var visitor: Visitor = .{ .query_tokens = query_tokens, .tf_out = tf_out };
    visitTextTokens(text, &visitor) catch unreachable;
    return visitor.count;
}

pub fn isIndexableKind(kind: std.meta.Tag(event_log.Event)) bool {
    return switch (kind) {
        .user_request, .model_reply, .bash_call, .bash_result, .mcp_call, .mcp_result, .execution_result, .park_event => true,
        .session_start, .handback_report, .external_trigger_goal, .execution, .recall_call, .recall_result, .turn_end, .delegation_queued, .wake_fired, .hook_event => false,
    };
}

pub fn extractDisplayText(allocator: Allocator, event: event_log.Event) error{OutOfMemory}![]u8 {
    return switch (event) {
        .bash_call => |c| std.fmt.allocPrint(allocator, "$ {s}", .{std.mem.trim(u8, c.command, " \t\r\n")}),
        .mcp_call => |c| if (std.ascii.eqlIgnoreCase(c.server, "simplex"))
            std.fmt.allocPrint(allocator, "◇ {s}", .{c.tool})
        else
            std.fmt.allocPrint(allocator, "◇ {s}.{s}", .{ c.server, c.tool }),
        .mcp_result => |r| blk: {
            const trimmed = std.mem.trim(u8, r.text, " \t\r\n");
            const prefix = if (r.ok) "ok" else "error";
            if (trimmed.len > 0) break :blk std.fmt.allocPrint(allocator, "{s} · {s}", .{ prefix, trimmed });
            break :blk allocator.dupe(u8, prefix);
        },
        .bash_result => |r| blk: {
            const out_trim = std.mem.trim(u8, r.stdout, " \t\r\n");
            const err_trim = std.mem.trim(u8, r.stderr, " \t\r\n");
            if (out_trim.len > 0) break :blk std.fmt.allocPrint(allocator, "exit {d} · {s}", .{ r.exit_code, out_trim });
            if (err_trim.len > 0) break :blk std.fmt.allocPrint(allocator, "exit {d} · {s}", .{ r.exit_code, err_trim });
            break :blk std.fmt.allocPrint(allocator, "exit {d}", .{r.exit_code});
        },
        .model_reply => |r| blk: {
            const text = std.mem.trim(u8, r.text, " \t\r\n");
            if (text.len > 0) break :blk allocator.dupe(u8, text);
            if (r.reasoning) |rs| break :blk allocator.dupe(u8, std.mem.trim(u8, rs, " \t\r\n"));
            break :blk allocator.dupe(u8, "");
        },
        else => extractEventText(allocator, event),
    };
}

pub fn extractEventText(allocator: Allocator, event: event_log.Event) error{OutOfMemory}![]u8 {
    return switch (event) {
        .user_request => |r| allocator.dupe(u8, std.mem.trim(u8, r.text, " \t\r\n")),
        .model_reply => |r| blk: {
            const text = std.mem.trim(u8, r.text, " \t\r\n");
            const reasoning = if (r.reasoning) |rs| std.mem.trim(u8, rs, " \t\r\n") else "";
            if (text.len > 0 and reasoning.len > 0) {
                break :blk std.fmt.allocPrint(allocator, "{s}\n{s}", .{ text, reasoning });
            }
            if (text.len > 0) break :blk allocator.dupe(u8, text);
            if (reasoning.len > 0) break :blk allocator.dupe(u8, reasoning);
            break :blk allocator.dupe(u8, "");
        },
        .bash_call => |c| blk: {
            if (c.reasoning) |rs| {
                const trimmed = std.mem.trim(u8, rs, " \t\r\n");
                if (trimmed.len > 0) break :blk std.fmt.allocPrint(allocator, "$ {s}\n{s}", .{ c.command, trimmed });
            }
            break :blk std.fmt.allocPrint(allocator, "$ {s}", .{c.command});
        },
        .bash_result => |r| blk: {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            const hdr = try std.fmt.allocPrint(allocator, "exit {d}", .{r.exit_code});
            defer allocator.free(hdr);
            try out.appendSlice(allocator, hdr);
            if (r.stdout.len > 0) {
                try out.append(allocator, '\n');
                try out.appendSlice(allocator, r.stdout);
            }
            if (r.stderr.len > 0) {
                try out.append(allocator, '\n');
                try out.appendSlice(allocator, r.stderr);
            }
            break :blk out.toOwnedSlice(allocator);
        },
        .execution_result => |e| allocator.dupe(u8, std.mem.trim(u8, e.value, " \t\r\n")),
        .mcp_call => |c| std.fmt.allocPrint(allocator, "◇ {s}.{s} {s}", .{ c.server, c.tool, c.arguments_json }),
        .mcp_result => |r| allocator.dupe(u8, std.mem.trim(u8, r.text, " \t\r\n")),
        .park_event => |p| if (p.message) |m| allocator.dupe(u8, m) else allocator.dupe(u8, ""),
        .handback_report => |report| allocator.dupe(u8, report.text),
        .delegation_queued => |e| e.queued.formatLabel(allocator),
        .wake_fired => |e| std.fmt.allocPrint(allocator, "Scheduled wake · {s}", .{e.lineage.delegation_id}),
        .hook_event => |h| std.fmt.allocPrint(allocator, "Hook · {s} ({s})", .{ @tagName(h.trigger), @tagName(h.outcome) }),
        .session_start, .external_trigger_goal, .execution, .recall_call, .recall_result, .turn_end => allocator.dupe(u8, ""),
    };
}

fn scoreBm25(
    candidates: []Candidate,
    total_docs: usize,
    total_len: usize,
    df: []const usize,
) void {
    if (candidates.len == 0 or total_docs == 0 or df.len == 0) return;

    const avg_dl: f64 = if (total_len > 0)
        @as(f64, @floatFromInt(total_len)) / @as(f64, @floatFromInt(total_docs))
    else
        1.0;
    const n_docs: f64 = @floatFromInt(total_docs);

    for (candidates) |*c| {
        if (c.doc_len == 0 or c.tf.len == 0) continue;
        const dl: f64 = @floatFromInt(c.doc_len);
        var score: f64 = 0;
        for (c.tf, 0..) |tf, qi| {
            if (tf == 0 or df[qi] == 0) continue;
            const df_f: f64 = @floatFromInt(df[qi]);
            const tf_f: f64 = @floatFromInt(tf);
            const idf = @log(1.0 + (n_docs - df_f + 0.5) / (df_f + 0.5));
            const denom = tf_f + bm25_k1 * (1.0 - bm25_b + bm25_b * (dl / avg_dl));
            score += idf * ((tf_f * (bm25_k1 + 1.0)) / denom);
        }
        c.bm25_score = score;
    }
}

fn scoreDense(
    allocator: Allocator,
    candidates: []Candidate,
    query: []const u8,
    embedder: Embedder,
) !void {
    const count = candidates.len + 1;
    var texts = try allocator.alloc([]u8, count);
    defer {
        for (texts) |t| allocator.free(t);
        allocator.free(texts);
    }
    var slices = try allocator.alloc([]const u8, count);
    defer allocator.free(slices);

    texts[0] = try event_log.sanitizeUtf8Alloc(allocator, query);
    slices[0] = texts[0];
    for (candidates, 0..) |c, idx| {
        const capped = c.text[0..@min(c.text.len, 2048)];
        texts[idx + 1] = try event_log.sanitizeUtf8Alloc(allocator, capped);
        slices[idx + 1] = texts[idx + 1];
    }

    const vectors = try embedder.embed(allocator, slices);
    defer {
        for (vectors) |v| allocator.free(v);
        allocator.free(vectors);
    }
    if (vectors.len != count) return error.InvalidEmbeddings;

    const q_vec = vectors[0];
    for (candidates, 0..) |*c, idx| {
        const sim = cosineSimilarity(q_vec, vectors[idx + 1]);
        c.dense_score = if (sim >= min_dense_cosine) sim else 0;
    }
}

fn fuseRrf(allocator: Allocator, candidates: []Candidate) error{OutOfMemory}!void {
    const n = candidates.len;
    const lex_order = try allocator.alloc(usize, n);
    defer allocator.free(lex_order);
    const dense_order = try allocator.alloc(usize, n);
    defer allocator.free(dense_order);
    for (0..n) |i| {
        lex_order[i] = i;
        dense_order[i] = i;
    }

    std.mem.sort(usize, lex_order, candidates, struct {
        fn cmp(docs: []Candidate, a: usize, b: usize) bool {
            return docs[a].bm25_score > docs[b].bm25_score;
        }
    }.cmp);
    std.mem.sort(usize, dense_order, candidates, struct {
        fn cmp(docs: []Candidate, a: usize, b: usize) bool {
            return docs[a].dense_score > docs[b].dense_score;
        }
    }.cmp);

    for (candidates) |*c| c.combined_score = 0;

    var lex_rank: usize = 0;
    for (lex_order) |idx| {
        if (candidates[idx].bm25_score > 0) {
            lex_rank += 1;
            candidates[idx].combined_score += 1.0 / (rrf_k + @as(f64, @floatFromInt(lex_rank)));
        }
    }
    var dense_rank: usize = 0;
    for (dense_order) |idx| {
        if (candidates[idx].dense_score >= min_dense_cosine) {
            dense_rank += 1;
            candidates[idx].combined_score += 1.0 / (rrf_k + @as(f64, @floatFromInt(dense_rank)));
        }
    }
}

fn cosineSimilarity(a: []const f32, b: []const f32) f64 {
    if (a.len == 0 or a.len != b.len) return 0;
    var dot: f64 = 0;
    var norm_a: f64 = 0;
    var norm_b: f64 = 0;
    for (a, b) |av, bv| {
        const af: f64 = av;
        const bf: f64 = bv;
        dot += af * bf;
        norm_a += af * af;
        norm_b += bf * bf;
    }
    if (norm_a <= 0 or norm_b <= 0) return 0;
    return dot / (@sqrt(norm_a) * @sqrt(norm_b));
}

fn materializeHits(
    allocator: Allocator,
    candidates: []const Candidate,
    limit: usize,
    require_positive_score: bool,
) error{OutOfMemory}![]Hit {
    var out: std.ArrayList(Hit) = .empty;
    errdefer {
        for (out.items) |h| h.deinit(allocator);
        out.deinit(allocator);
    }

    for (candidates) |c| {
        if (out.items.len >= limit) break;
        if (require_positive_score and c.combined_score <= 0) break;

        const sid = try allocator.dupe(u8, c.session_id);
        errdefer allocator.free(sid);
        const branch: ?[]u8 = if (c.git_branch) |b| try allocator.dupe(u8, b) else null;
        errdefer if (branch) |b| allocator.free(b);
        const snippet = try allocator.dupe(u8, c.snippet);
        errdefer allocator.free(snippet);
        const stdout_blob: ?[]u8 = if (c.stdout_blob) |p| try allocator.dupe(u8, p) else null;
        errdefer if (stdout_blob) |p| allocator.free(p);
        const stderr_blob: ?[]u8 = if (c.stderr_blob) |p| try allocator.dupe(u8, p) else null;
        errdefer if (stderr_blob) |p| allocator.free(p);
        const source: ?[]u8 = if (c.source) |s| try allocator.dupe(u8, s) else null;
        errdefer if (source) |s| allocator.free(s);

        try out.append(allocator, .{
            .session_id = sid,
            .offset = c.offset,
            .seq = c.seq,
            .turn_id = c.turn_id,
            .timestamp_ms = c.timestamp_ms,
            .kind = c.kind,
            .git_branch = branch,
            .score = c.combined_score,
            .snippet = snippet,
            .stdout_blob = stdout_blob,
            .stderr_blob = stderr_blob,
            .source = source,
        });
    }

    return out.toOwnedSlice(allocator);
}

fn makeSnippet(allocator: Allocator, text: []const u8, max_bytes: usize) error{OutOfMemory}![]u8 {
    if (text.len <= max_bytes) return allocator.dupe(u8, text);
    return std.fmt.allocPrint(allocator, "{s}…", .{instructions.truncateUtf8(text, max_bytes)});
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn matchDottedVersionEnd(text: []const u8, start: usize) ?usize {
    var pos = start;
    if (pos >= text.len) return null;
    if (text[pos] == 'v' or text[pos] == 'V') {
        pos += 1;
    }
    const first_digit_start = pos;
    while (pos < text.len and std.ascii.isDigit(text[pos])) pos += 1;
    if (pos == first_digit_start) return null;

    var dot_count: usize = 0;
    while (pos + 1 < text.len and text[pos] == '.' and std.ascii.isDigit(text[pos + 1])) {
        pos += 1;
        while (pos < text.len and std.ascii.isDigit(text[pos])) pos += 1;
        dot_count += 1;
    }
    if (dot_count == 0) return null;
    return pos;
}

fn visitTextTokens(text: []const u8, visitor: anytype) @TypeOf(visitor.onToken("")) {
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !isIdentChar(text[i])) i += 1;
        const start = i;
        if (start >= text.len) break;
        if (matchDottedVersionEnd(text, start)) |end| {
            const raw = text[start..end];
            try visitor.onToken(raw);
            if (raw[0] == 'v' or raw[0] == 'V') {
                try visitor.onToken(raw[1..]);
            }
            i = end;
            continue;
        }
        while (i < text.len and isIdentChar(text[i])) i += 1;
        if (i == start) break;
        const raw = text[start..i];
        try visitor.onToken(raw);

        var seg_start: usize = 0;
        var has_subparts = false;
        var pos: usize = 0;
        while (pos < raw.len) : (pos += 1) {
            if (raw[pos] == '_') {
                if (pos > seg_start) {
                    try visitor.onToken(raw[seg_start..pos]);
                    has_subparts = true;
                }
                seg_start = pos + 1;
                continue;
            }
            if (pos > seg_start and std.ascii.isUpper(raw[pos]) and std.ascii.isLower(raw[pos - 1])) {
                try visitor.onToken(raw[seg_start..pos]);
                has_subparts = true;
                seg_start = pos;
            }
        }
        if (has_subparts and seg_start < raw.len) {
            try visitor.onToken(raw[seg_start..]);
        }
    }
}

fn tokenizeAll(allocator: Allocator, text: []const u8) error{OutOfMemory}!std.ArrayList([]u8) {
    const Visitor = struct {
        allocator: Allocator,
        tokens: std.ArrayList([]u8) = .empty,

        fn onToken(self: *@This(), tok: []const u8) error{OutOfMemory}!void {
            try appendLowerToken(self.allocator, &self.tokens, tok);
        }
    };
    var visitor: Visitor = .{ .allocator = allocator };
    errdefer {
        for (visitor.tokens.items) |tok| allocator.free(tok);
        visitor.tokens.deinit(allocator);
    }
    try visitTextTokens(text, &visitor);
    return visitor.tokens;
}

fn tokenizeUnique(allocator: Allocator, text: []const u8) error{OutOfMemory}!std.ArrayList([]u8) {
    var all = try tokenizeAll(allocator, text);
    defer {
        for (all.items) |tok| allocator.free(tok);
        all.deinit(allocator);
    }

    var unique: std.ArrayList([]u8) = .empty;
    errdefer {
        for (unique.items) |tok| allocator.free(tok);
        unique.deinit(allocator);
    }

    for (all.items) |tok| {
        var seen = false;
        for (unique.items) |u| {
            if (std.mem.eql(u8, u, tok)) {
                seen = true;
                break;
            }
        }
        if (!seen) {
            try unique.ensureUnusedCapacity(allocator, 1);
            unique.appendAssumeCapacity(try allocator.dupe(u8, tok));
        }
    }

    return unique;
}

fn appendLowerToken(allocator: Allocator, out: *std.ArrayList([]u8), raw: []const u8) error{OutOfMemory}!void {
    if (raw.len == 0) return;
    const lowered = try allocator.alloc(u8, raw.len);
    for (raw, 0..) |ch, idx| lowered[idx] = std.ascii.toLower(ch);
    try out.append(allocator, lowered);
}

test "lexical recall searches across concurrent sessions, splits code identifiers, abstains on misses, and excludes recall records" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer_a = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .model = "model-a",
        .git_branch = "feat-auth",
    });
    defer writer_a.close();
    const sid_a = try allocator.dupe(u8, writer_a.currentSessionId());
    defer allocator.free(sid_a);

    const req_a = try writer_a.append(.{ .user_request = .{ .text = "Fix SessionWriter lock timeout" } });
    const reply_a = try writer_a.append(.{ .model_reply = .{
        .model = "model-a",
        .kind = .tool_calls,
        .text = "Checking error log.",
        .request = req_a,
    } });
    const exec_a = try writer_a.append(.{ .execution = .{ .reply = reply_a } });
    const call_a = try writer_a.append(.{ .bash_call = .{
        .execution = exec_a,
        .command = "rg ECONNRESET src/",
    } });
    const res_a = try writer_a.append(.{ .bash_result = .{
        .call = call_a,
        .exit_code = 1,
        .stdout = "",
        .stderr = "connection failed with ECONNRESET on port 8010",
    } });
    const recall_call_off = try writer_a.append(.{ .recall_call = .{
        .execution = exec_a,
        .query = "XYZZY_ONLY_IN_RECALL_QUERY",
        .limit = 5,
    } });
    _ = try writer_a.append(.{ .recall_result = .{
        .call = recall_call_off,
        .mode = .lexical,
        .hit_offsets = &.{res_a},
    } });

    var writer_b = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .model = "model-b",
        .git_branch = "main",
    });
    defer writer_b.close();

    _ = try writer_b.append(.{ .user_request = .{ .text = "Render separator right aligned model effort" } });

    const hits = try search(allocator, io, tmp.dir, .{ .query = "ECONNRESET 8010", .limit = 5 });
    defer {
        for (hits) |h| h.deinit(allocator);
        allocator.free(hits);
    }
    try std.testing.expect(hits.len >= 1);
    try std.testing.expectEqualStrings(sid_a, hits[0].session_id);
    try std.testing.expectEqual(res_a, hits[0].offset);
    try std.testing.expectEqual(.bash_result, hits[0].kind);
    try std.testing.expectEqualStrings("feat-auth", hits[0].git_branch.?);

    const camel_hits = try search(allocator, io, tmp.dir, .{ .query = "session writer", .limit = 5 });
    defer {
        for (camel_hits) |h| h.deinit(allocator);
        allocator.free(camel_hits);
    }
    try std.testing.expectEqual(@as(usize, 1), camel_hits.len);
    try std.testing.expectEqual(req_a, camel_hits[0].offset);

    const branch_hits = try search(allocator, io, tmp.dir, .{ .query = "", .git_branch = "main", .limit = 10 });
    defer {
        for (branch_hits) |h| h.deinit(allocator);
        allocator.free(branch_hits);
    }
    try std.testing.expectEqual(@as(usize, 1), branch_hits.len);
    try std.testing.expect(std.mem.indexOf(u8, branch_hits[0].snippet, "separator") != null);

    const recall_poison = try search(allocator, io, tmp.dir, .{ .query = "XYZZY_ONLY_IN_RECALL_QUERY", .limit = 5 });
    defer {
        for (recall_poison) |h| h.deinit(allocator);
        allocator.free(recall_poison);
    }
    try std.testing.expectEqual(@as(usize, 0), recall_poison.len);

    const misses = try search(allocator, io, tmp.dir, .{ .query = "nonexistent_quantum_banana_token", .limit = 5 });
    defer {
        for (misses) |h| h.deinit(allocator);
        allocator.free(misses);
    }
    try std.testing.expectEqual(@as(usize, 0), misses.len);
}

test "readWindow, readTurn, and readBashOutput zoom into surrounding events and resolve lossless blobs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer writer.close();
    const sid = try allocator.dupe(u8, writer.currentSessionId());
    defer allocator.free(sid);

    const req = try writer.append(.{ .user_request = .{ .text = "inspect huge log" } });
    const reply = try writer.append(.{ .model_reply = .{ .model = "m", .kind = .tool_calls, .text = "", .request = req } });
    const exec = try writer.append(.{ .execution = .{ .reply = reply } });
    const call = try writer.append(.{ .bash_call = .{ .execution = exec, .command = "cat big.log" } });

    const full_payload = "HEAD_PART\nxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\nTAIL_SECRET_LINE\n";
    const blob = try writer.writeBlob(allocator, full_payload);
    defer allocator.free(blob);

    const res_off = try writer.append(.{ .bash_result = .{
        .call = call,
        .exit_code = 0,
        .stdout = "HEAD_PART\n",
        .stderr = "",
        .stdout_bytes = full_payload.len,
        .stderr_bytes = 0,
        .stdout_blob = blob,
        .stdout_truncated = true,
    } });
    _ = try writer.append(.{ .model_reply = .{ .model = "m", .kind = .answer, .text = "Done inspecting.", .request = req, .final = true } });

    const turn_events = try readTurn(allocator, io, tmp.dir, sid, req);
    defer {
        for (turn_events) |ev| ev.deinit(allocator);
        allocator.free(turn_events);
    }
    try std.testing.expectEqual(@as(usize, 6), turn_events.len);

    const window = try readWindow(allocator, io, tmp.dir, sid, 5, 1, 1);
    defer {
        for (window) |ev| ev.deinit(allocator);
        allocator.free(window);
    }
    try std.testing.expectEqual(@as(usize, 3), window.len);
    try std.testing.expectEqual(res_off, window[1].offset);

    const full_out = try readBashOutput(allocator, io, tmp.dir, window[1].parsed.value);
    defer full_out.deinit(allocator);
    try std.testing.expectEqualStrings(full_payload, full_out.stdout);
}

test "hybrid recall combines optional dense embeddings with strict cosine floor for abstention" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer writer.close();
    const auth_req = try writer.append(.{ .user_request = .{ .text = "OAuth token refresh failing on expired session" } });
    _ = try writer.append(.{ .user_request = .{ .text = "Terminal padding width adjustment" } });

    const FakeEmbedder = struct {
        fn embed(_: *anyopaque, alloc: Allocator, texts: []const []const u8) anyerror![][]f32 {
            var vecs = try alloc.alloc([]f32, texts.len);
            errdefer alloc.free(vecs);
            for (texts, 0..) |txt, i| {
                const v = try alloc.alloc(f32, 3);
                if (std.mem.indexOf(u8, txt, "login") != null or std.mem.indexOf(u8, txt, "OAuth") != null) {
                    v[0] = 1.0;
                    v[1] = 0.0;
                    v[2] = 0.0;
                } else if (std.mem.indexOf(u8, txt, "Terminal") != null) {
                    v[0] = 0.0;
                    v[1] = 1.0;
                    v[2] = 0.0;
                } else {
                    v[0] = 0.0;
                    v[1] = 0.0;
                    v[2] = 1.0;
                }
                vecs[i] = v;
            }
            return vecs;
        }
    };
    var dummy: u8 = 0;
    const embedder: Embedder = .{ .ctx = &dummy, .embedFn = FakeEmbedder.embed };

    const sem_hits = try searchHybrid(allocator, io, tmp.dir, .{ .query = "login problem", .limit = 5 }, embedder);
    defer {
        for (sem_hits) |h| h.deinit(allocator);
        allocator.free(sem_hits);
    }
    try std.testing.expectEqual(@as(usize, 1), sem_hits.len);
    try std.testing.expectEqual(auth_req, sem_hits[0].offset);

    const abstain_hits = try searchHybrid(allocator, io, tmp.dir, .{ .query = "cooking pasta", .limit = 5 }, embedder);
    defer {
        for (abstain_hits) |h| h.deinit(allocator);
        allocator.free(abstain_hits);
    }
    try std.testing.expectEqual(@as(usize, 0), abstain_hits.len);
}

test "streaming tokenizer matches tokenizeAll and empty-query recency handles exact-limit sessions and corrupt logs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const sample = "Fix SessionWriter lock_timeout and httpClient_retryCount!";
    var all_tokens = try tokenizeAll(allocator, sample);
    defer {
        for (all_tokens.items) |t| allocator.free(t);
        all_tokens.deinit(allocator);
    }

    var qtoks = try tokenizeUnique(allocator, "session writer timeout retry");
    defer {
        for (qtoks.items) |t| allocator.free(t);
        qtoks.deinit(allocator);
    }
    const tf = try allocator.alloc(usize, qtoks.items.len);
    defer allocator.free(tf);
    @memset(tf, 0);

    const streamed_count = scanTextTokens(sample, qtoks.items, tf);
    try std.testing.expectEqual(all_tokens.items.len, streamed_count);
    for (qtoks.items, 0..) |qt, qi| {
        var expected_tf: usize = 0;
        for (all_tokens.items) |dt| {
            if (std.mem.eql(u8, dt, qt)) expected_tf += 1;
        }
        try std.testing.expectEqual(expected_tf, tf[qi]);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer_a = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "m1" });
    defer writer_a.close();
    _ = try writer_a.append(.{ .user_request = .{ .text = "first older msg" } });
    _ = try writer_a.append(.{ .user_request = .{ .text = "second older msg" } });

    try tmp.dir.writeFile(io, .{
        .sub_path = ".simplex/sessions/corrupt-session.jsonl",
        .data = "not valid crc or json\n",
    });

    io.sleep(.fromMilliseconds(5), .awake) catch {};
    var writer_b = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "m2" });
    defer writer_b.close();
    const newest_off = try writer_b.append(.{ .user_request = .{ .text = "newest healthy msg" } });

    const recent = try search(allocator, io, tmp.dir, .{ .query = "", .limit = 2 });
    defer {
        for (recent) |h| h.deinit(allocator);
        allocator.free(recent);
    }
    try std.testing.expectEqual(@as(usize, 2), recent.len);
    try std.testing.expectEqual(newest_off, recent[0].offset);
    try std.testing.expectEqualStrings("newest healthy msg", recent[0].snippet);
}

test "hand-labelled recall corpus ranks camelCase and snake_case identifier target first and abstains on unrelated query" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const target_sid = "00000000-0000-4000-8000-000000000101";
    const distractor_sid = "00000000-0000-4000-8000-000000000102";
    const unrelated_sid = "00000000-0000-4000-8000-000000000103";

    const target_text = "Fix retryBudget_backoffLimit overflow in SessionWriter";
    const distractor_text = "Review retry budget metrics for batch jobs";
    const unrelated_text = "Adjust terminal border contrast and font metrics";

    var target_offset: event_log.Offset = undefined;
    {
        var log = try event_log.Log.create(allocator, io, tmp.dir, target_sid);
        defer log.close();
        const session = try log.startSession();
        target_offset = try log.append(.{
            .session = session,
            .timestamp_ms = 1000,
            .event = .{ .user_request = .{ .text = target_text } },
        });
    }

    var distractor_offset: event_log.Offset = undefined;
    {
        var log = try event_log.Log.create(allocator, io, tmp.dir, distractor_sid);
        defer log.close();
        const session = try log.startSession();
        distractor_offset = try log.append(.{
            .session = session,
            .timestamp_ms = 2000,
            .event = .{ .user_request = .{ .text = distractor_text } },
        });
    }

    {
        var log = try event_log.Log.create(allocator, io, tmp.dir, unrelated_sid);
        defer log.close();
        const session = try log.startSession();
        _ = try log.append(.{
            .session = session,
            .timestamp_ms = 3000,
            .event = .{ .user_request = .{ .text = unrelated_text } },
        });
    }

    const ranked = try search(allocator, io, tmp.dir, .{ .query = "retry budget backoff", .limit = 5 });
    defer {
        for (ranked) |h| h.deinit(allocator);
        allocator.free(ranked);
    }
    try std.testing.expectEqual(@as(usize, 2), ranked.len);
    try std.testing.expectEqualStrings(target_sid, ranked[0].session_id);
    try std.testing.expectEqual(target_offset, ranked[0].offset);
    try std.testing.expectEqualStrings(target_text, ranked[0].snippet);
    try std.testing.expectEqualStrings(distractor_sid, ranked[1].session_id);
    try std.testing.expectEqual(distractor_offset, ranked[1].offset);
    try std.testing.expect(ranked[0].score > ranked[1].score);

    const split_only = try search(allocator, io, tmp.dir, .{ .query = "backoff limit", .limit = 5 });
    defer {
        for (split_only) |h| h.deinit(allocator);
        allocator.free(split_only);
    }
    try std.testing.expectEqual(@as(usize, 1), split_only.len);
    try std.testing.expectEqualStrings(target_sid, split_only[0].session_id);
    try std.testing.expectEqual(target_offset, split_only[0].offset);

    const unrelated = try search(allocator, io, tmp.dir, .{ .query = "kubernetes helm ingress", .limit = 5 });
    defer {
        for (unrelated) |h| h.deinit(allocator);
        allocator.free(unrelated);
    }
    try std.testing.expectEqual(@as(usize, 0), unrelated.len);
}

test "lineage recall finds prior handoff turns without importing unrelated foreground context" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_sid = "00000000-0000-4000-8000-000000000001";
    const fresh_sid = "00000000-0000-4000-8000-000000000002";
    const main_sid = "00000000-0000-4000-8000-000000000003";
    var origin_reply: event_log.Offset = undefined;
    var root_prompt: event_log.Offset = undefined;
    {
        var root = try event_log.Log.create(allocator, io, tmp.dir, root_sid);
        defer root.close();
        const session = try root.startSession();
        _ = try root.append(.{ .session = session, .timestamp_ms = 4, .event = .{ .user_request = .{ .text = "Cache unrelated prelude" } } });
        root_prompt = try root.append(.{ .session = session, .timestamp_ms = 10, .event = .{ .user_request = .{ .text = "Cache audit starts here" } } });
        origin_reply = try root.append(.{ .session = session, .timestamp_ms = 11, .event = .{ .model_reply = .{
            .kind = .answer,
            .model = "test",
            .text = "Cache hit rate was 91 percent",
            .request = root_prompt,
        } } });
    }
    {
        var root_id = "dlg_1".*;
        var fresh = try event_log.SessionWriter.openLazyWithMeta(allocator, io, tmp.dir, .{
            .session_id = fresh_sid,
            .lineage = .{
                .delegation_id = "dlg_9",
                .parent_id = "dlg_1",
                .lineage_root_id = &root_id,
                .state_file = "cache.json",
                .origin_session_id = root_sid,
                .origin_event_offset = origin_reply,
            },
        });
        defer fresh.close();
        @memset(&root_id, 'x');
        _ = try fresh.appendUserRequest(allocator, "Advisory cache follow-up", .scheduled_wake, &.{});
        try std.testing.expect(fresh.forkParentSessionId() == null);
    }
    var main_request: event_log.Offset = undefined;
    var fired: event_log.Offset = undefined;
    {
        var main = try event_log.Log.create(allocator, io, tmp.dir, main_sid);
        defer main.close();
        const session = try main.startSession();
        main_request = try main.append(.{ .session = session, .timestamp_ms = 20, .event = .{ .user_request = .{ .text = "Cache morning briefing", .source = .scheduled_wake } } });
        fired = try main.append(.{ .session = session, .timestamp_ms = 21, .event = .{ .wake_fired = .{
            .request = main_request,
            .lineage = .{ .delegation_id = "dlg_10", .parent_id = "dlg_9", .lineage_root_id = "dlg_1", .state_file = "cache.json" },
        } } });
        _ = try main.append(.{ .session = session, .timestamp_ms = 22, .event = .{ .user_request = .{ .text = "Cache unrelated conversation" } } });
    }
    const marker = try readEvent(allocator, io, tmp.dir, main_sid, fired);
    defer marker.deinit(allocator);
    try std.testing.expectEqual(main_request, marker.parsed.value.turn_id.?);
    try std.testing.expectEqualStrings("dlg_9", marker.parsed.value.event.wake_fired.lineage.parent_id.?);
    const request = try readEvent(allocator, io, tmp.dir, main_sid, main_request);
    defer request.deinit(allocator);
    try std.testing.expectEqual(.scheduled_wake, request.parsed.value.event.user_request.source);

    const hits = try search(allocator, io, tmp.dir, .{ .query = "cache", .lineage_root_id = "dlg_1", .limit = 10 });
    defer {
        for (hits) |hit| hit.deinit(allocator);
        allocator.free(hits);
    }
    try std.testing.expectEqual(4, hits.len);
    var saw_root_prompt = false;
    var saw_root_reply = false;
    var saw_fresh = false;
    var saw_main = false;
    for (hits) |hit| {
        if (std.mem.eql(u8, hit.session_id, root_sid)) {
            try std.testing.expectEqual(root_prompt, hit.turn_id.?);
            saw_root_prompt = saw_root_prompt or hit.offset == root_prompt;
            saw_root_reply = saw_root_reply or hit.offset == origin_reply;
        } else if (std.mem.eql(u8, hit.session_id, fresh_sid)) {
            saw_fresh = true;
            try std.testing.expectEqualStrings("Advisory cache follow-up", hit.snippet);
        } else {
            saw_main = true;
            try std.testing.expectEqualStrings(main_sid, hit.session_id);
            try std.testing.expectEqual(main_request, hit.offset);
        }
    }
    try std.testing.expect(saw_root_prompt and saw_root_reply and saw_fresh and saw_main);
}

test "dotted version tokenization preserves 0.4.0 and v0.4.0 without single-digit noise while keeping identifier search accurate" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const sample = "Release v0.4.0. Verify 0.4.0 in src/cli.zig and std.mem.eql (v1.2-rc.1)!";
    var tokens = try tokenizeAll(allocator, sample);
    defer {
        for (tokens.items) |t| allocator.free(t);
        tokens.deinit(allocator);
    }

    const expected = [_][]const u8{
        "release", "v0.4.0", "0.4.0", "verify", "0.4.0", "in",
        "src",     "cli",    "zig",   "and",    "std",   "mem",
        "eql",     "v1.2",   "1.2",   "rc",     "1",
    };
    try std.testing.expectEqual(expected.len, tokens.items.len);
    for (expected, tokens.items) |exp, actual| {
        try std.testing.expectEqualStrings(exp, actual);
    }

    var qtoks = try tokenizeUnique(allocator, "v0.4.0 cli");
    defer {
        for (qtoks.items) |t| allocator.free(t);
        qtoks.deinit(allocator);
    }
    const tf = try allocator.alloc(usize, qtoks.items.len);
    defer allocator.free(tf);
    @memset(tf, 0);
    const streamed_count = scanTextTokens(sample, qtoks.items, tf);
    try std.testing.expectEqual(tokens.items.len, streamed_count);
    try std.testing.expectEqual(@as(usize, 1), tf[0]);
    try std.testing.expectEqual(@as(usize, 2), tf[1]);
    try std.testing.expectEqual(@as(usize, 1), tf[2]);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "m" });
    defer writer.close();

    const v_tag_off = try writer.append(.{ .user_request = .{ .text = "Shipped v0.4.0 release checklist" } });
    const bare_ver_off = try writer.append(.{ .user_request = .{ .text = "Bumped manifest to 0.4.0" } });
    _ = try writer.append(.{ .user_request = .{ .text = "exit 0 after 4 retries and 0 warnings" } });
    _ = try writer.append(.{ .user_request = .{ .text = "Preparing v0.5.0 roadmap" } });
    const ident_off = try writer.append(.{ .user_request = .{ .text = "Inspect src/cli.zig std.mem.eql usage" } });

    const bare_hits = try search(allocator, io, tmp.dir, .{ .query = "0.4.0", .limit = 10 });
    defer {
        for (bare_hits) |h| h.deinit(allocator);
        allocator.free(bare_hits);
    }
    try std.testing.expectEqual(@as(usize, 2), bare_hits.len);
    for (bare_hits) |h| {
        try std.testing.expect(h.offset == v_tag_off or h.offset == bare_ver_off);
    }

    const v_hits = try search(allocator, io, tmp.dir, .{ .query = "v0.4.0", .limit = 10 });
    defer {
        for (v_hits) |h| h.deinit(allocator);
        allocator.free(v_hits);
    }
    try std.testing.expectEqual(@as(usize, 2), v_hits.len);
    try std.testing.expectEqual(v_tag_off, v_hits[0].offset);
    try std.testing.expectEqual(bare_ver_off, v_hits[1].offset);

    const ident_hits = try search(allocator, io, tmp.dir, .{ .query = "cli.zig eql", .limit = 5 });
    defer {
        for (ident_hits) |h| h.deinit(allocator);
        allocator.free(ident_hits);
    }
    try std.testing.expectEqual(@as(usize, 1), ident_hits.len);
    try std.testing.expectEqual(ident_off, ident_hits[0].offset);
}
