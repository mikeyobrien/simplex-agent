const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const event_log = @import("event_log.zig");

pub const QueryOptions = struct {
    query: []const u8 = "",
    limit: usize = 5,
    session_id: ?[]const u8 = null,
    exclude_session_id: ?[]const u8 = null,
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

    pub fn deinit(self: Hit, allocator: Allocator) void {
        allocator.free(self.session_id);
        if (self.git_branch) |b| allocator.free(b);
        allocator.free(self.snippet);
        if (self.stdout_blob) |p| allocator.free(p);
        if (self.stderr_blob) |p| allocator.free(p);
    }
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
    session_id: []u8,
    offset: event_log.Offset,
    seq: u64,
    turn_id: ?event_log.Offset,
    timestamp_ms: i64,
    kind: std.meta.Tag(event_log.Event),
    git_branch: ?[]u8 = null,
    text: []u8,
    display_text: []u8,
    stdout_blob: ?[]u8 = null,
    stderr_blob: ?[]u8 = null,
    tokens: std.ArrayList([]u8) = .empty,
    bm25_score: f64 = 0,
    dense_score: f64 = 0,
    combined_score: f64 = 0,

    fn deinit(self: *Candidate, allocator: Allocator) void {
        allocator.free(self.session_id);
        if (self.git_branch) |b| allocator.free(b);
        allocator.free(self.text);
        allocator.free(self.display_text);
        if (self.stdout_blob) |p| allocator.free(p);
        if (self.stderr_blob) |p| allocator.free(p);
        for (self.tokens.items) |tok| allocator.free(tok);
        self.tokens.deinit(allocator);
    }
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

pub fn searchHybrid(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    opts: QueryOptions,
    maybe_embedder: ?Embedder,
) ![]Hit {
    if (opts.limit == 0) return allocator.alloc(Hit, 0);

    var candidates = try loadCandidates(allocator, io, workspace, opts);
    defer {
        for (candidates.items) |*c| c.deinit(allocator);
        candidates.deinit(allocator);
    }
    if (candidates.items.len == 0) return allocator.alloc(Hit, 0);

    const trimmed_query = std.mem.trim(u8, opts.query, " \t\r\n");
    if (trimmed_query.len == 0) {
        std.mem.sort(Candidate, candidates.items, {}, struct {
            fn newer(_: void, a: Candidate, b: Candidate) bool {
                if (a.timestamp_ms != b.timestamp_ms) return a.timestamp_ms > b.timestamp_ms;
                const ord = std.mem.order(u8, a.session_id, b.session_id);
                if (ord != .eq) return ord == .gt;
                return a.seq > b.seq;
            }
        }.newer);
        return materializeHits(allocator, candidates.items, opts.limit, false);
    }

    var query_tokens = try tokenizeUnique(allocator, trimmed_query);
    defer {
        for (query_tokens.items) |tok| allocator.free(tok);
        query_tokens.deinit(allocator);
    }

    scoreBm25(allocator, candidates.items, query_tokens.items) catch |err| switch (err) {
        error.OutOfMemory => return err,
    };

    var has_dense = false;
    if (maybe_embedder) |embedder| {
        if (scoreDense(allocator, candidates.items, trimmed_query, embedder)) {
            has_dense = true;
        } else |_| {}
    }

    if (has_dense) {
        try fuseRrf(allocator, candidates.items);
    } else {
        for (candidates.items) |*c| c.combined_score = c.bm25_score;
    }

    std.mem.sort(Candidate, candidates.items, {}, struct {
        fn better(_: void, a: Candidate, b: Candidate) bool {
            if (a.combined_score != b.combined_score) return a.combined_score > b.combined_score;
            if (a.timestamp_ms != b.timestamp_ms) return a.timestamp_ms > b.timestamp_ms;
            return a.seq > b.seq;
        }
    }.better);

    return materializeHits(allocator, candidates.items, opts.limit, true);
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
        const parsed = try log.read(allocator, entry.offset);
        errdefer parsed.deinit();
        const sid_copy = try allocator.dupe(u8, session_id);
        errdefer allocator.free(sid_copy);
        try out.append(allocator, .{
            .session_id = sid_copy,
            .offset = entry.offset,
            .parsed = parsed,
        });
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
        const parsed = try log.read(allocator, entry.offset);
        errdefer parsed.deinit();
        const sid_copy = try allocator.dupe(u8, session_id);
        errdefer allocator.free(sid_copy);
        try out.append(allocator, .{
            .session_id = sid_copy,
            .offset = entry.offset,
            .parsed = parsed,
        });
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

fn loadCandidates(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    opts: QueryOptions,
) !std.ArrayList(Candidate) {
    var out: std.ArrayList(Candidate) = .empty;
    errdefer {
        for (out.items) |*c| c.deinit(allocator);
        out.deinit(allocator);
    }

    const session_ids = try event_log.listSessionIds(allocator, io, workspace);
    defer {
        for (session_ids) |id| allocator.free(id);
        allocator.free(session_ids);
    }

    for (session_ids) |sid| {
        if (opts.session_id) |only_sid| {
            if (!std.mem.eql(u8, sid, only_sid)) continue;
        }
        if (opts.exclude_session_id) |skip_sid| {
            if (std.mem.eql(u8, sid, skip_sid)) continue;
        }

        var log = event_log.Log.openReadOnly(allocator, io, workspace, sid) catch continue;
        defer log.close();

        var session_branch: ?[]u8 = null;
        defer if (session_branch) |b| allocator.free(b);

        for (log.entries.items) |entry| {
            if (entry.kind == .session_start) {
                const start_rec = log.read(allocator, entry.offset) catch continue;
                defer start_rec.deinit();
                if (start_rec.value.event.session_start.git_branch) |b| {
                    if (session_branch) |old| allocator.free(old);
                    session_branch = try allocator.dupe(u8, b);
                }
                continue;
            }
            if (!isIndexableKind(entry.kind)) continue;
            if (opts.kind) |want_kind| {
                if (entry.kind != want_kind) continue;
            }
            if (opts.after_ms) |after| {
                if (entry.timestamp_ms < after) continue;
            }
            if (opts.before_ms) |before| {
                if (entry.timestamp_ms > before) continue;
            }
            if (opts.git_branch) |want_branch| {
                const cur_branch = session_branch orelse continue;
                if (!std.mem.eql(u8, cur_branch, want_branch)) continue;
            }

            const parsed = log.read(allocator, entry.offset) catch continue;
            defer parsed.deinit();

            const text = try extractEventText(allocator, parsed.value.event);
            if (text.len == 0) {
                allocator.free(text);
                continue;
            }
            errdefer allocator.free(text);
            const display_text = try extractDisplayText(allocator, parsed.value.event);
            errdefer allocator.free(display_text);

            const sid_copy = try allocator.dupe(u8, sid);
            errdefer allocator.free(sid_copy);
            const branch_copy: ?[]u8 = if (session_branch) |b| try allocator.dupe(u8, b) else null;
            errdefer if (branch_copy) |b| allocator.free(b);

            var stdout_blob: ?[]u8 = null;
            errdefer if (stdout_blob) |p| allocator.free(p);
            var stderr_blob: ?[]u8 = null;
            errdefer if (stderr_blob) |p| allocator.free(p);
            if (parsed.value.event == .bash_result) {
                if (parsed.value.event.bash_result.stdout_blob) |p| stdout_blob = try allocator.dupe(u8, p);
                if (parsed.value.event.bash_result.stderr_blob) |p| stderr_blob = try allocator.dupe(u8, p);
            }

            var tokens = try tokenizeAll(allocator, text);
            errdefer {
                for (tokens.items) |tok| allocator.free(tok);
                tokens.deinit(allocator);
            }

            try out.append(allocator, .{
                .session_id = sid_copy,
                .offset = entry.offset,
                .seq = entry.seq,
                .turn_id = entry.turn_id,
                .timestamp_ms = entry.timestamp_ms,
                .kind = entry.kind,
                .git_branch = branch_copy,
                .text = text,
                .display_text = display_text,
                .stdout_blob = stdout_blob,
                .stderr_blob = stderr_blob,
                .tokens = tokens,
            });
        }
    }

    return out;
}

fn isIndexableKind(kind: std.meta.Tag(event_log.Event)) bool {
    return switch (kind) {
        .user_request, .model_reply, .bash_call, .bash_result, .mcp_call, .mcp_result, .execution_result, .park_event => true,
        .session_start, .execution, .recall_call, .recall_result, .turn_end => false,
    };
}

pub fn extractDisplayText(allocator: Allocator, event: event_log.Event) error{OutOfMemory}![]u8 {
    return switch (event) {
        .bash_call => |c| std.fmt.allocPrint(allocator, "$ {s}", .{std.mem.trim(u8, c.command, " \t\r\n")}),
        .mcp_call => |c| std.fmt.allocPrint(allocator, "◇ {s}.{s}", .{ c.server, c.tool }),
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

fn extractEventText(allocator: Allocator, event: event_log.Event) error{OutOfMemory}![]u8 {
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
        .session_start, .execution, .recall_call, .recall_result, .turn_end => allocator.dupe(u8, ""),
    };
}

fn scoreBm25(allocator: Allocator, candidates: []Candidate, query_tokens: []const []u8) error{OutOfMemory}!void {
    if (candidates.len == 0 or query_tokens.len == 0) return;

    var total_len: usize = 0;
    for (candidates) |c| total_len += c.tokens.items.len;
    const avg_dl: f64 = if (total_len > 0) @as(f64, @floatFromInt(total_len)) / @as(f64, @floatFromInt(candidates.len)) else 1.0;
    const n_docs: f64 = @floatFromInt(candidates.len);

    var df = try allocator.alloc(usize, query_tokens.len);
    defer allocator.free(df);
    @memset(df, 0);

    for (candidates) |c| {
        for (query_tokens, 0..) |qtok, qi| {
            for (c.tokens.items) |dtok| {
                if (std.mem.eql(u8, dtok, qtok)) {
                    df[qi] += 1;
                    break;
                }
            }
        }
    }

    for (candidates) |*c| {
        const dl: f64 = @floatFromInt(c.tokens.items.len);
        if (dl == 0) continue;
        var score: f64 = 0;
        for (query_tokens, 0..) |qtok, qi| {
            if (df[qi] == 0) continue;
            var tf: usize = 0;
            for (c.tokens.items) |dtok| {
                if (std.mem.eql(u8, dtok, qtok)) tf += 1;
            }
            if (tf == 0) continue;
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
        const snippet = try makeSnippet(allocator, c.display_text, max_snippet_bytes);
        errdefer allocator.free(snippet);
        const stdout_blob: ?[]u8 = if (c.stdout_blob) |p| try allocator.dupe(u8, p) else null;
        errdefer if (stdout_blob) |p| allocator.free(p);
        const stderr_blob: ?[]u8 = if (c.stderr_blob) |p| try allocator.dupe(u8, p) else null;
        errdefer if (stderr_blob) |p| allocator.free(p);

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
        });
    }

    return out.toOwnedSlice(allocator);
}

fn makeSnippet(allocator: Allocator, text: []const u8, max_bytes: usize) error{OutOfMemory}![]u8 {
    if (text.len <= max_bytes) return allocator.dupe(u8, text);
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return std.fmt.allocPrint(allocator, "{s}…", .{text[0..end]});
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn tokenizeAll(allocator: Allocator, text: []const u8) error{OutOfMemory}!std.ArrayList([]u8) {
    var tokens: std.ArrayList([]u8) = .empty;
    errdefer {
        for (tokens.items) |tok| allocator.free(tok);
        tokens.deinit(allocator);
    }

    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !isIdentChar(text[i])) i += 1;
        const start = i;
        while (i < text.len and isIdentChar(text[i])) i += 1;
        if (i == start) break;
        const raw = text[start..i];
        try appendLowerToken(allocator, &tokens, raw);

        var seg_start: usize = 0;
        var has_subparts = false;
        var pos: usize = 0;
        while (pos < raw.len) : (pos += 1) {
            if (raw[pos] == '_') {
                if (pos > seg_start) {
                    try appendLowerToken(allocator, &tokens, raw[seg_start..pos]);
                    has_subparts = true;
                }
                seg_start = pos + 1;
                continue;
            }
            if (pos > seg_start and std.ascii.isUpper(raw[pos]) and std.ascii.isLower(raw[pos - 1])) {
                try appendLowerToken(allocator, &tokens, raw[seg_start..pos]);
                has_subparts = true;
                seg_start = pos;
            }
        }
        if (has_subparts and seg_start < raw.len) {
            try appendLowerToken(allocator, &tokens, raw[seg_start..]);
        }
    }

    return tokens;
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
        if (!seen) try unique.append(allocator, try allocator.dupe(u8, tok));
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
