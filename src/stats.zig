const std = @import("std");
const codeshape = @import("codeshape.zig");
const event_log = @import("event_log.zig");
const instructions_mod = @import("instructions.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;
const pal = codeshape.palette;

pub const ms_per_day: i64 = 86_400_000;
pub const window_7d_ms: i64 = 7 * ms_per_day;
pub const window_30d_ms: i64 = 30 * ms_per_day;

pub const Scope = enum {
    session,
    project,
    global,

    pub fn parse(text: []const u8) ?Scope {
        if (std.ascii.eqlIgnoreCase(text, "session")) return .session;
        if (std.ascii.eqlIgnoreCase(text, "project")) return .project;
        if (std.ascii.eqlIgnoreCase(text, "global")) return .global;
        return null;
    }

    pub fn title(self: Scope) []const u8 {
        return switch (self) {
            .session => "Session",
            .project => "Project",
            .global => "Global",
        };
    }
};

pub const WindowCounts = struct {
    sessions: u64 = 0,
    turns: u64 = 0,
    bash_succeeded: u64 = 0,
    bash_failed: u64 = 0,
    bash_unknown: u64 = 0,
    exec_succeeded: u64 = 0,
    exec_failed: u64 = 0,
    recall_queries: u64 = 0,
    recall_hits: u64 = 0,
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
    decode_tokens_total: u64 = 0,
    decode_ms_total: u64 = 0,
    tps_samples: u64 = 0,
    tps_min: ?f64 = null,
    tps_peak: ?f64 = null,
    ttft_samples: u64 = 0,
    ttft_sum_ms: u64 = 0,
    ttft_min_ms: ?u64 = null,
    ttft_peak_ms: ?u64 = null,

    pub fn avgDecodeTps(self: WindowCounts) ?f64 {
        if (self.tps_samples == 0 or self.decode_ms_total == 0) return null;
        return @as(f64, @floatFromInt(self.decode_tokens_total)) * 1000.0 / @as(f64, @floatFromInt(self.decode_ms_total));
    }

    pub fn avgTtftMs(self: WindowCounts) ?u64 {
        if (self.ttft_samples == 0) return null;
        return self.ttft_sum_ms / self.ttft_samples;
    }

    pub fn add(self: *WindowCounts, other: WindowCounts) void {
        self.sessions += other.sessions;
        self.turns += other.turns;
        self.bash_succeeded += other.bash_succeeded;
        self.bash_failed += other.bash_failed;
        self.bash_unknown += other.bash_unknown;
        self.exec_succeeded += other.exec_succeeded;
        self.exec_failed += other.exec_failed;
        self.recall_queries += other.recall_queries;
        self.recall_hits += other.recall_hits;
        self.tokens_in += other.tokens_in;
        self.tokens_out += other.tokens_out;
        self.decode_tokens_total += other.decode_tokens_total;
        self.decode_ms_total += other.decode_ms_total;
        self.tps_samples += other.tps_samples;
        if (other.tps_min) |v| {
            self.tps_min = if (self.tps_min) |cur| @min(cur, v) else v;
        }
        if (other.tps_peak) |v| {
            self.tps_peak = if (self.tps_peak) |cur| @max(cur, v) else v;
        }
        self.ttft_samples += other.ttft_samples;
        self.ttft_sum_ms += other.ttft_sum_ms;
        if (other.ttft_min_ms) |v| {
            self.ttft_min_ms = if (self.ttft_min_ms) |cur| @min(cur, v) else v;
        }
        if (other.ttft_peak_ms) |v| {
            self.ttft_peak_ms = if (self.ttft_peak_ms) |cur| @max(cur, v) else v;
        }
    }
};

pub const BreakdownEntry = struct {
    name: []u8,
    replies: u64 = 0,
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,

    pub fn deinit(self: BreakdownEntry, allocator: Allocator) void {
        allocator.free(self.name);
    }
};

pub const Report = struct {
    scope: Scope,
    workspaces_counted: usize = 0,
    journal_bytes: u64 = 0,
    earliest_timestamp_ms: ?i64 = null,
    latest_timestamp_ms: ?i64 = null,
    lifetime: WindowCounts = .{},
    last_30d: WindowCounts = .{},
    last_7d: WindowCounts = .{},
    providers: []BreakdownEntry = &.{},
    models: []BreakdownEntry = &.{},
    efforts: []BreakdownEntry = &.{},

    pub fn deinit(self: Report, allocator: Allocator) void {
        for (self.providers) |e| e.deinit(allocator);
        if (self.providers.len > 0) allocator.free(self.providers);
        for (self.models) |e| e.deinit(allocator);
        if (self.models.len > 0) allocator.free(self.models);
        for (self.efforts) |e| e.deinit(allocator);
        if (self.efforts.len > 0) allocator.free(self.efforts);
    }
};

pub const CollectOptions = struct {
    scope: Scope = .project,
    active_session_id: ?[]const u8 = null,
    registry_path: ?[]const u8 = null,
    now_ms: ?i64 = null,
};

const RegistryFile = struct {
    workspaces: []const []const u8 = &.{},
};

pub fn resolveRegistryPath(
    allocator: Allocator,
    environ_map: *const std.process.Environ.Map,
) error{OutOfMemory}!?[]u8 {
    const dir = try instructions_mod.resolveGlobalDir(allocator, environ_map) orelse return null;
    defer allocator.free(dir);
    return try std.fs.path.join(allocator, &.{ dir, "workspaces.json" });
}

pub fn loadRegisteredWorkspaces(
    allocator: Allocator,
    io: Io,
    registry_path: []const u8,
) ![][]u8 {
    const file = std.Io.Dir.openFileAbsolute(io, registry_path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return allocator.alloc([]u8, 0),
        else => return err,
    };
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try reader.interface.streamRemaining(&out.writer);

    const parsed = std.json.parseFromSlice(RegistryFile, allocator, out.written(), .{
        .ignore_unknown_fields = true,
    }) catch return allocator.alloc([]u8, 0);
    defer parsed.deinit();

    var unique: std.ArrayList([]u8) = .empty;
    errdefer {
        for (unique.items) |p| allocator.free(p);
        unique.deinit(allocator);
    }

    for (parsed.value.workspaces) |raw_path| {
        const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
        if (trimmed.len == 0) continue;
        const canonical = canonicalizePath(allocator, io, trimmed) orelse continue;
        if (containsString(unique.items, canonical)) {
            allocator.free(canonical);
            continue;
        }
        try unique.append(allocator, canonical);
    }

    return unique.toOwnedSlice(allocator);
}

pub fn registerWorkspace(
    allocator: Allocator,
    io: Io,
    registry_path: []const u8,
    workspace_path: []const u8,
) !void {
    const canonical = canonicalizePath(allocator, io, workspace_path) orelse return error.FileNotFound;
    defer allocator.free(canonical);

    const existing = try loadRegisteredWorkspaces(allocator, io, registry_path);
    defer {
        for (existing) |p| allocator.free(p);
        allocator.free(existing);
    }

    if (containsString(existing, canonical)) return;

    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(allocator);
    for (existing) |p| try list.append(allocator, p);
    try list.append(allocator, canonical);
    try writeRegistry(allocator, io, registry_path, list.items);
}

pub fn unregisterWorkspace(
    allocator: Allocator,
    io: Io,
    registry_path: []const u8,
    workspace_path: []const u8,
) !bool {
    const canonical = canonicalizePath(allocator, io, workspace_path);
    defer if (canonical) |c| allocator.free(c);
    const target = canonical orelse workspace_path;

    const existing = try loadRegisteredWorkspaces(allocator, io, registry_path);
    defer {
        for (existing) |p| allocator.free(p);
        allocator.free(existing);
    }

    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(allocator);
    var removed = false;
    for (existing) |p| {
        if (std.mem.eql(u8, p, target)) {
            removed = true;
            continue;
        }
        try kept.append(allocator, p);
    }
    if (removed) {
        try writeRegistry(allocator, io, registry_path, kept.items);
    }
    return removed;
}

fn writeRegistry(
    allocator: Allocator,
    io: Io,
    registry_path: []const u8,
    paths: []const []const u8,
) !void {
    if (std.fs.path.dirname(registry_path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    const payload = try std.json.Stringify.valueAlloc(allocator, RegistryFile{ .workspaces = paths }, .{ .whitespace = .indent_2 });
    defer allocator.free(payload);

    var file = try std.Io.Dir.createFileAbsolute(io, registry_path, .{
        .truncate = true,
        .permissions = .fromMode(0o600),
    });
    defer file.close(io);
    try file.writePositionalAll(io, payload, 0);
    try file.writePositionalAll(io, "\n", payload.len);
}

fn canonicalizePath(allocator: Allocator, io: Io, path: []const u8) ?[]u8 {
    const dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return null;
    defer dir.close(io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &buf) catch return null;
    return allocator.dupe(u8, buf[0..len]) catch null;
}

fn containsString(haystack: []const []u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

const BreakdownBucket = struct {
    replies: u64 = 0,
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
};

const BreakdownMaps = struct {
    providers: std.StringHashMapUnmanaged(BreakdownBucket) = .empty,
    models: std.StringHashMapUnmanaged(BreakdownBucket) = .empty,
    efforts: std.StringHashMapUnmanaged(BreakdownBucket) = .empty,

    fn deinit(self: *BreakdownMaps, allocator: Allocator) void {
        freeMap(&self.providers, allocator);
        freeMap(&self.models, allocator);
        freeMap(&self.efforts, allocator);
    }

    fn freeMap(map: *std.StringHashMapUnmanaged(BreakdownBucket), allocator: Allocator) void {
        var it = map.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        map.deinit(allocator);
    }

    fn add(
        map: *std.StringHashMapUnmanaged(BreakdownBucket),
        allocator: Allocator,
        raw_name: []const u8,
        tokens_in: u64,
        tokens_out: u64,
    ) !void {
        const name = std.mem.trim(u8, raw_name, " \t\r\n");
        if (name.len == 0) return;
        const gop = try map.getOrPut(allocator, name);
        if (!gop.found_existing) {
            gop.key_ptr.* = try allocator.dupe(u8, name);
            gop.value_ptr.* = .{};
        }
        gop.value_ptr.replies += 1;
        gop.value_ptr.tokens_in += tokens_in;
        gop.value_ptr.tokens_out += tokens_out;
    }

    fn toSortedSlice(
        map: *const std.StringHashMapUnmanaged(BreakdownBucket),
        allocator: Allocator,
    ) ![]BreakdownEntry {
        if (map.count() == 0) return &.{};
        var list: std.ArrayList(BreakdownEntry) = .empty;
        errdefer {
            for (list.items) |item| item.deinit(allocator);
            list.deinit(allocator);
        }
        var it = map.iterator();
        while (it.next()) |kv| {
            try list.append(allocator, .{
                .name = try allocator.dupe(u8, kv.key_ptr.*),
                .replies = kv.value_ptr.replies,
                .tokens_in = kv.value_ptr.tokens_in,
                .tokens_out = kv.value_ptr.tokens_out,
            });
        }
        std.mem.sort(BreakdownEntry, list.items, {}, struct {
            fn lessThan(_: void, a: BreakdownEntry, b: BreakdownEntry) bool {
                if (a.replies != b.replies) return a.replies > b.replies;
                const a_tok = a.tokens_in + a.tokens_out;
                const b_tok = b.tokens_in + b.tokens_out;
                if (a_tok != b_tok) return a_tok > b_tok;
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);
        return list.toOwnedSlice(allocator);
    }
};

pub fn collect(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    opts: CollectOptions,
) !Report {
    const now_ms = opts.now_ms orelse std.Io.Clock.real.now(io).toMilliseconds();
    var report: Report = .{ .scope = opts.scope };
    errdefer report.deinit(allocator);
    var maps: BreakdownMaps = .{};
    defer maps.deinit(allocator);

    switch (opts.scope) {
        .session => {
            report.workspaces_counted = 1;
            if (opts.active_session_id) |sid| {
                try accumulateSession(allocator, io, workspace, sid, now_ms, &report, &maps);
            }
        },
        .project => {
            report.workspaces_counted = 1;
            try accumulateWorkspace(allocator, io, workspace, now_ms, &report, &maps);
        },
        .global => {
            if (opts.registry_path) |reg_path| {
                const workspaces = try loadRegisteredWorkspaces(allocator, io, reg_path);
                defer {
                    for (workspaces) |p| allocator.free(p);
                    allocator.free(workspaces);
                }
                for (workspaces) |ws_path| {
                    const ws_dir = std.Io.Dir.openDirAbsolute(io, ws_path, .{ .iterate = true }) catch continue;
                    defer ws_dir.close(io);
                    report.workspaces_counted += 1;
                    try accumulateWorkspace(allocator, io, ws_dir, now_ms, &report, &maps);
                }
            }
        },
    }

    report.providers = try BreakdownMaps.toSortedSlice(&maps.providers, allocator);
    report.models = try BreakdownMaps.toSortedSlice(&maps.models, allocator);
    report.efforts = try BreakdownMaps.toSortedSlice(&maps.efforts, allocator);
    return report;
}

fn accumulateWorkspace(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    now_ms: i64,
    report: *Report,
    maps: *BreakdownMaps,
) !void {
    const ids = try event_log.listSessionIds(allocator, io, workspace);
    defer {
        for (ids) |id| allocator.free(id);
        allocator.free(ids);
    }
    for (ids) |sid| {
        try accumulateSession(allocator, io, workspace, sid, now_ms, report, maps);
    }
}

fn accumulateSession(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    sid: []const u8,
    now_ms: i64,
    report: *Report,
    maps: *BreakdownMaps,
) !void {
    var log = event_log.Log.openSharedReadOnly(allocator, io, workspace, sid) catch |err| switch (err) {
        error.FileNotFound, error.WouldBlock, error.CorruptLog => return,
        else => return err,
    };
    defer log.close();

    if (log.entries.items.len == 0) return;

    report.journal_bytes += log.end;

    const cutoff_7d = now_ms - window_7d_ms;
    const cutoff_30d = now_ms - window_30d_ms;

    var saw_in_7d = false;
    var saw_in_30d = false;

    var session_provider: ?[]u8 = null;
    defer if (session_provider) |p| allocator.free(p);
    var session_model: ?[]u8 = null;
    defer if (session_model) |m| allocator.free(m);
    var session_effort: ?[]u8 = null;
    defer if (session_effort) |e| allocator.free(e);

    for (log.entries.items) |entry| {
        const ts = entry.timestamp_ms;
        if (ts > 0) {
            if (report.earliest_timestamp_ms == null or ts < report.earliest_timestamp_ms.?) {
                report.earliest_timestamp_ms = ts;
            }
            if (report.latest_timestamp_ms == null or ts > report.latest_timestamp_ms.?) {
                report.latest_timestamp_ms = ts;
            }
        }

        const in_30d = ts >= cutoff_30d and ts <= now_ms;
        const in_7d = ts >= cutoff_7d and ts <= now_ms;
        if (in_30d) saw_in_30d = true;
        if (in_7d) saw_in_7d = true;

        var delta: WindowCounts = .{};
        switch (entry.kind) {
            .session_start => {
                const rec = log.read(allocator, entry.offset) catch continue;
                defer rec.deinit();
                const meta = rec.value.event.session_start;
                if (meta.provider.len > 0) {
                    if (session_provider) |old| allocator.free(old);
                    session_provider = try allocator.dupe(u8, meta.provider);
                }
                if (meta.model.len > 0) {
                    if (session_model) |old| allocator.free(old);
                    session_model = try allocator.dupe(u8, meta.model);
                }
                if (meta.effort) |ef| {
                    if (ef.len > 0) {
                        if (session_effort) |old| allocator.free(old);
                        session_effort = try allocator.dupe(u8, ef);
                    }
                }
            },
            .user_request => delta.turns = 1,
            .model_reply => {
                const rec = log.read(allocator, entry.offset) catch continue;
                defer rec.deinit();
                const mr = rec.value.event.model_reply;
                if (mr.ttft_ms) |ttft| {
                    delta.ttft_samples = 1;
                    delta.ttft_sum_ms = ttft;
                    delta.ttft_min_ms = ttft;
                    delta.ttft_peak_ms = ttft;
                }
                var in_tok: u64 = 0;
                var out_tok: u64 = 0;
                if (mr.usage) |u| {
                    in_tok = u.prompt_tokens orelse 0;
                    out_tok = u.completion_tokens orelse 0;
                    delta.tokens_in = in_tok;
                    delta.tokens_out = out_tok;
                    if (out_tok > 0) {
                        const decode_ms: u64 = if (mr.ttft_ms) |ttft|
                            (if (mr.elapsed_ms >= ttft + 50) mr.elapsed_ms - ttft else mr.elapsed_ms)
                        else
                            mr.elapsed_ms;
                        if (decode_ms > 0) {
                            const tps = @as(f64, @floatFromInt(out_tok)) * 1000.0 / @as(f64, @floatFromInt(decode_ms));
                            delta.decode_tokens_total = out_tok;
                            delta.decode_ms_total = decode_ms;
                            delta.tps_samples = 1;
                            delta.tps_min = tps;
                            delta.tps_peak = tps;
                        }
                    }
                }
                const eff_provider = mr.provider orelse (session_provider orelse "");
                const eff_model = if (mr.model.len > 0) mr.model else (session_model orelse "");
                const eff_effort = mr.reasoning_effort orelse (session_effort orelse "");
                try BreakdownMaps.add(&maps.providers, allocator, eff_provider, in_tok, out_tok);
                try BreakdownMaps.add(&maps.models, allocator, eff_model, in_tok, out_tok);
                try BreakdownMaps.add(&maps.efforts, allocator, eff_effort, in_tok, out_tok);
            },
            .bash_call => {
                if (entry.result == null) delta.bash_unknown = 1;
            },
            .bash_result => {
                const rec = log.read(allocator, entry.offset) catch continue;
                defer rec.deinit();
                if (rec.value.event.bash_result.exit_code == 0) {
                    delta.bash_succeeded = 1;
                } else {
                    delta.bash_failed = 1;
                }
            },
            .execution_result => {
                const rec = log.read(allocator, entry.offset) catch continue;
                defer rec.deinit();
                if (rec.value.event.execution_result.failed) {
                    delta.exec_failed = 1;
                } else {
                    delta.exec_succeeded = 1;
                }
            },
            .recall_result => {
                const rec = log.read(allocator, entry.offset) catch continue;
                defer rec.deinit();
                delta.recall_queries = 1;
                if (rec.value.event.recall_result.hit_offsets.len > 0) {
                    delta.recall_hits = 1;
                }
            },
            else => {},
        }

        report.lifetime.add(delta);
        if (in_30d) report.last_30d.add(delta);
        if (in_7d) report.last_7d.add(delta);
    }

    report.lifetime.sessions += 1;
    if (saw_in_30d) report.last_30d.sessions += 1;
    if (saw_in_7d) report.last_7d.sessions += 1;
}

const card_inner_cols: usize = 46;

const CardBuilder = struct {
    allocator: Allocator,
    out: std.ArrayList(u8) = .empty,
    color: bool,

    fn deinit(self: *CardBuilder) void {
        self.out.deinit(self.allocator);
    }

    fn style(self: *CardBuilder, code: []const u8) !void {
        if (self.color) try self.out.appendSlice(self.allocator, code);
    }

    fn topBorder(self: *CardBuilder, scope_title: []const u8) !void {
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "╭─ ");
        try self.style(pal.inline_code);
        try self.out.appendSlice(self.allocator, "◈ ");
        try self.style(pal.default_fg);
        try self.style(pal.bold);
        try self.out.appendSlice(self.allocator, "Stats");
        try self.style(pal.normal_weight);
        try self.style(pal.muted);
        try self.out.appendSlice(self.allocator, " · ");
        try self.style(pal.keyword);
        try self.out.appendSlice(self.allocator, scope_title);
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, " ");
        const used_cols = 2 + 2 + 5 + 3 + codeshape.displayWidth(scope_title) + 1;
        const fill = if (card_inner_cols > used_cols) card_inner_cols - used_cols else 1;
        for (0..fill) |_| try self.out.appendSlice(self.allocator, "─");
        try self.out.appendSlice(self.allocator, "╮");
        try self.style(pal.default_fg);
        try self.out.append(self.allocator, '\n');
    }

    fn divider(self: *CardBuilder) !void {
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "├");
        for (0..card_inner_cols) |_| try self.out.appendSlice(self.allocator, "─");
        try self.out.appendSlice(self.allocator, "┤");
        try self.style(pal.default_fg);
        try self.out.append(self.allocator, '\n');
    }

    fn bottomBorder(self: *CardBuilder) !void {
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "╰");
        for (0..card_inner_cols) |_| try self.out.appendSlice(self.allocator, "─");
        try self.out.appendSlice(self.allocator, "╯");
        try self.style(pal.default_fg);
    }

    fn row(self: *CardBuilder, content: []const u8) !void {
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "│");
        try self.style(pal.default_fg);
        try self.out.appendSlice(self.allocator, content);
        const vis = codeshape.displayWidth(content);
        if (card_inner_cols > vis) {
            try self.out.appendNTimes(self.allocator, ' ', card_inner_cols - vis);
        }
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "│");
        try self.style(pal.default_fg);
        try self.out.append(self.allocator, '\n');
    }
};

fn appendColoredRight(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    width: usize,
    text: []const u8,
    color_code: ?[]const u8,
    bold: bool,
    color: bool,
) !void {
    const vis = codeshape.displayWidth(text);
    if (width > vis) try buf.appendNTimes(allocator, ' ', width - vis);
    if (color and bold) try buf.appendSlice(allocator, pal.bold);
    if (color) {
        if (color_code) |c| try buf.appendSlice(allocator, c);
    }
    try buf.appendSlice(allocator, text);
    if (color and color_code != null) try buf.appendSlice(allocator, pal.default_fg);
    if (color and bold) try buf.appendSlice(allocator, pal.normal_weight);
}

fn appendOutcomeCell(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    width: usize,
    ok: u64,
    err: u64,
    unk: u64,
    color: bool,
) !void {
    var plain_buf: [32]u8 = undefined;
    const plain = if (unk > 0)
        std.fmt.bufPrint(&plain_buf, "{d}✓ {d}✗ {d}?", .{ ok, err, unk }) catch "-"
    else if (err > 0)
        std.fmt.bufPrint(&plain_buf, "{d}✓ {d}✗", .{ ok, err }) catch "-"
    else
        std.fmt.bufPrint(&plain_buf, "{d}✓", .{ok}) catch "-";
    const vis = codeshape.displayWidth(plain);
    if (width > vis) try buf.appendNTimes(allocator, ' ', width - vis);

    if (color) try buf.appendSlice(allocator, if (ok > 0) pal.string else pal.muted);
    try buf.print(allocator, "{d}✓", .{ok});
    if (color) try buf.appendSlice(allocator, pal.default_fg);
    if (err > 0 or unk > 0) {
        try buf.append(allocator, ' ');
        if (color) try buf.appendSlice(allocator, if (err > 0) pal.negation else pal.muted);
        try buf.print(allocator, "{d}✗", .{err});
        if (color) try buf.appendSlice(allocator, pal.default_fg);
    }
    if (unk > 0) {
        try buf.append(allocator, ' ');
        if (color) try buf.appendSlice(allocator, pal.number);
        try buf.print(allocator, "{d}?", .{unk});
        if (color) try buf.appendSlice(allocator, pal.default_fg);
    }
}

fn appendStatBarRow(
    allocator: Allocator,
    card: *CardBuilder,
    label: []const u8,
    num: u64,
    den: u64,
    detail: []const u8,
) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);

    try line.appendSlice(allocator, "  ");
    if (card.color) try line.appendSlice(allocator, pal.muted);
    try line.print(allocator, "{s:<9}", .{label});
    if (card.color) try line.appendSlice(allocator, pal.default_fg);

    const bar_cells: usize = 10;
    if (den == 0) {
        if (card.color) try line.appendSlice(allocator, pal.guide);
        for (0..bar_cells) |_| try line.appendSlice(allocator, "░");
        if (card.color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "    -");
        if (card.color) try line.appendSlice(allocator, pal.default_fg);
    } else {
        const pct: u64 = (num * 100) / den;
        const filled: usize = @intCast(@min(bar_cells, (num * bar_cells + den / 2) / den));
        const bar_color = if (pct >= 90) pal.string else if (pct >= 70) pal.number else pal.negation;
        if (card.color) try line.appendSlice(allocator, bar_color);
        for (0..filled) |_| try line.appendSlice(allocator, "█");
        if (card.color) try line.appendSlice(allocator, pal.guide);
        for (filled..bar_cells) |_| try line.appendSlice(allocator, "░");
        if (card.color) try line.appendSlice(allocator, bar_color);
        try line.print(allocator, " {d:>3}%", .{pct});
        if (card.color) try line.appendSlice(allocator, pal.muted);
        try line.print(allocator, "  {s}", .{detail});
        if (card.color) try line.appendSlice(allocator, pal.default_fg);
    }
    try card.row(line.items);
}

fn appendTripletRow(
    allocator: Allocator,
    card: *CardBuilder,
    prefix: []const u8,
    win_label: []const u8,
    min_s: ?[]const u8,
    avg_s: ?[]const u8,
    peak_s: ?[]const u8,
    unit: []const u8,
) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);

    try line.appendSlice(allocator, "  ");
    if (card.color) try line.appendSlice(allocator, pal.muted);
    try line.print(allocator, "{s:<7} {s:<4}", .{ prefix, win_label });
    if (card.color) try line.appendSlice(allocator, pal.default_fg);

    if (min_s == null or avg_s == null or peak_s == null) {
        if (card.color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "  -");
        if (card.color) try line.appendSlice(allocator, pal.default_fg);
        try card.row(line.items);
        return;
    }

    try line.appendSlice(allocator, "  ");
    if (card.color) try line.appendSlice(allocator, pal.muted);
    try line.appendSlice(allocator, min_s.?);
    try line.appendSlice(allocator, " / ");
    if (card.color) try line.appendSlice(allocator, pal.default_fg ++ pal.bold);
    try line.appendSlice(allocator, avg_s.?);
    if (card.color) try line.appendSlice(allocator, pal.normal_weight ++ pal.muted);
    try line.appendSlice(allocator, " / ");
    if (card.color) try line.appendSlice(allocator, pal.number);
    try line.appendSlice(allocator, peak_s.?);
    if (unit.len > 0) {
        if (card.color) try line.appendSlice(allocator, pal.muted);
        try line.append(allocator, ' ');
        try line.appendSlice(allocator, unit);
    }
    if (card.color) try line.appendSlice(allocator, pal.default_fg);
    try card.row(line.items);
}

pub fn formatCharacterSheet(allocator: Allocator, report: Report) error{OutOfMemory}![]u8 {
    return formatStats(allocator, report, false);
}

pub fn formatStats(allocator: Allocator, report: Report, color: bool) error{OutOfMemory}![]u8 {
    var card = CardBuilder{ .allocator = allocator, .color = color };
    errdefer card.deinit();

    try card.topBorder(report.scope.title());

    {
        var cov_buf: [64]u8 = undefined;
        const coverage = formatCoverage(&cov_buf, report.earliest_timestamp_ms, report.latest_timestamp_ms);
        var size_buf: [32]u8 = undefined;
        const size_str = formatBytes(&size_buf, report.journal_bytes);
        var right_buf: [64]u8 = undefined;
        const right_str = if (report.scope == .global) blk: {
            const proj_noun = if (report.workspaces_counted == 1) "project" else "projects";
            break :blk std.fmt.bufPrint(&right_buf, "{s} · {d} {s}", .{ size_str, report.workspaces_counted, proj_noun }) catch size_str;
        } else size_str;

        const combined_cols = 2 + codeshape.displayWidth(coverage) + 3 + codeshape.displayWidth(right_str) + 2;
        if (combined_cols <= card_inner_cols) {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(allocator);
            try line.appendSlice(allocator, "  ");
            if (color) try line.appendSlice(allocator, pal.muted);
            try line.appendSlice(allocator, coverage);
            try line.appendSlice(allocator, " · ");
            if (color) try line.appendSlice(allocator, pal.number);
            try line.appendSlice(allocator, size_str);
            if (report.scope == .global) {
                const proj_noun = if (report.workspaces_counted == 1) "project" else "projects";
                if (color) try line.appendSlice(allocator, pal.muted);
                try line.print(allocator, " · {d} {s}", .{ report.workspaces_counted, proj_noun });
            }
            if (color) try line.appendSlice(allocator, pal.default_fg);
            try card.row(line.items);
        } else {
            var l1: std.ArrayList(u8) = .empty;
            defer l1.deinit(allocator);
            try l1.appendSlice(allocator, "  ");
            if (color) try l1.appendSlice(allocator, pal.muted);
            try l1.appendSlice(allocator, coverage);
            if (color) try l1.appendSlice(allocator, pal.default_fg);
            try card.row(l1.items);

            var l2: std.ArrayList(u8) = .empty;
            defer l2.deinit(allocator);
            try l2.appendSlice(allocator, "  ");
            if (color) try l2.appendSlice(allocator, pal.number);
            try l2.appendSlice(allocator, size_str);
            if (report.scope == .global) {
                const proj_noun = if (report.workspaces_counted == 1) "project" else "projects";
                if (color) try l2.appendSlice(allocator, pal.muted);
                try l2.print(allocator, " · {d} {s}", .{ report.workspaces_counted, proj_noun });
            }
            if (color) try l2.appendSlice(allocator, pal.default_fg);
            try card.row(l2.items);
        }
    }

    try card.divider();

    {
        var hdr: std.ArrayList(u8) = .empty;
        defer hdr.deinit(allocator);
        try hdr.appendSlice(allocator, "  ");
        if (color) try hdr.appendSlice(allocator, pal.muted);
        try hdr.appendSlice(allocator, "Metric            Total      30d       7d");
        if (color) try hdr.appendSlice(allocator, pal.default_fg);
        try card.row(hdr.items);
    }

    const col_w_total: usize = 10;
    const col_w_30: usize = 9;
    const col_w_7: usize = 9;

    {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        var b3: [24]u8 = undefined;
        try line.appendSlice(allocator, "  ");
        if (color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "Sessions     ");
        if (color) try line.appendSlice(allocator, pal.default_fg);
        try appendColoredRight(allocator, &line, col_w_total, std.fmt.bufPrint(&b1, "{d}", .{report.lifetime.sessions}) catch "0", null, true, color);
        try appendColoredRight(allocator, &line, col_w_30, std.fmt.bufPrint(&b2, "{d}", .{report.last_30d.sessions}) catch "0", null, false, color);
        try appendColoredRight(allocator, &line, col_w_7, std.fmt.bufPrint(&b3, "{d}", .{report.last_7d.sessions}) catch "0", null, false, color);
        try card.row(line.items);
    }

    {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        var b3: [24]u8 = undefined;
        try line.appendSlice(allocator, "  ");
        if (color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "Turns        ");
        if (color) try line.appendSlice(allocator, pal.default_fg);
        try appendColoredRight(allocator, &line, col_w_total, std.fmt.bufPrint(&b1, "{d}", .{report.lifetime.turns}) catch "0", null, true, color);
        try appendColoredRight(allocator, &line, col_w_30, std.fmt.bufPrint(&b2, "{d}", .{report.last_30d.turns}) catch "0", null, false, color);
        try appendColoredRight(allocator, &line, col_w_7, std.fmt.bufPrint(&b3, "{d}", .{report.last_7d.turns}) catch "0", null, false, color);
        try card.row(line.items);
    }

    {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        try line.appendSlice(allocator, "  ");
        if (color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "Bash         ");
        if (color) try line.appendSlice(allocator, pal.default_fg);
        try appendOutcomeCell(allocator, &line, col_w_total, report.lifetime.bash_succeeded, report.lifetime.bash_failed, report.lifetime.bash_unknown, color);
        try appendOutcomeCell(allocator, &line, col_w_30, report.last_30d.bash_succeeded, report.last_30d.bash_failed, report.last_30d.bash_unknown, color);
        try appendOutcomeCell(allocator, &line, col_w_7, report.last_7d.bash_succeeded, report.last_7d.bash_failed, report.last_7d.bash_unknown, color);
        try card.row(line.items);
    }

    {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        try line.appendSlice(allocator, "  ");
        if (color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "Codemode     ");
        if (color) try line.appendSlice(allocator, pal.default_fg);
        try appendOutcomeCell(allocator, &line, col_w_total, report.lifetime.exec_succeeded, report.lifetime.exec_failed, 0, color);
        try appendOutcomeCell(allocator, &line, col_w_30, report.last_30d.exec_succeeded, report.last_30d.exec_failed, 0, color);
        try appendOutcomeCell(allocator, &line, col_w_7, report.last_7d.exec_succeeded, report.last_7d.exec_failed, 0, color);
        try card.row(line.items);
    }

    {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        var b3: [16]u8 = undefined;
        try line.appendSlice(allocator, "  ");
        if (color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "Recall       ");
        if (color) try line.appendSlice(allocator, pal.default_fg);
        try appendColoredRight(allocator, &line, col_w_total, formatRecallPct(&b1, report.lifetime), recallColor(report.lifetime), true, color);
        try appendColoredRight(allocator, &line, col_w_30, formatRecallPct(&b2, report.last_30d), recallColor(report.last_30d), false, color);
        try appendColoredRight(allocator, &line, col_w_7, formatRecallPct(&b3, report.last_7d), recallColor(report.last_7d), false, color);
        try card.row(line.items);
    }

    {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        var b3: [24]u8 = undefined;
        try line.appendSlice(allocator, "  ");
        if (color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "Tokens In    ");
        if (color) try line.appendSlice(allocator, pal.default_fg);
        try appendColoredRight(allocator, &line, col_w_total, formatTokenCount(&b1, report.lifetime.tokens_in), pal.entity, true, color);
        try appendColoredRight(allocator, &line, col_w_30, formatTokenCount(&b2, report.last_30d.tokens_in), pal.entity, false, color);
        try appendColoredRight(allocator, &line, col_w_7, formatTokenCount(&b3, report.last_7d.tokens_in), pal.entity, false, color);
        try card.row(line.items);
    }

    {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        var b3: [24]u8 = undefined;
        try line.appendSlice(allocator, "  ");
        if (color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "Tokens Out   ");
        if (color) try line.appendSlice(allocator, pal.default_fg);
        try appendColoredRight(allocator, &line, col_w_total, formatTokenCount(&b1, report.lifetime.tokens_out), pal.keyword, true, color);
        try appendColoredRight(allocator, &line, col_w_30, formatTokenCount(&b2, report.last_30d.tokens_out), pal.keyword, false, color);
        try appendColoredRight(allocator, &line, col_w_7, formatTokenCount(&b3, report.last_7d.tokens_out), pal.keyword, false, color);
        try card.row(line.items);
    }

    try card.divider();

    {
        var det1: [32]u8 = undefined;
        var det2: [32]u8 = undefined;
        var det3: [32]u8 = undefined;
        const bash_total = report.lifetime.bash_succeeded + report.lifetime.bash_failed + report.lifetime.bash_unknown;
        const exec_total = report.lifetime.exec_succeeded + report.lifetime.exec_failed;
        const bash_det = if (report.lifetime.bash_unknown > 0)
            std.fmt.bufPrint(&det1, "({d}✓ · {d}✗ · {d}?)", .{ report.lifetime.bash_succeeded, report.lifetime.bash_failed, report.lifetime.bash_unknown }) catch ""
        else
            std.fmt.bufPrint(&det1, "({d}✓ · {d}✗)", .{ report.lifetime.bash_succeeded, report.lifetime.bash_failed }) catch "";
        const exec_det = std.fmt.bufPrint(&det2, "({d}✓ · {d}✗)", .{ report.lifetime.exec_succeeded, report.lifetime.exec_failed }) catch "";
        const rec_det = std.fmt.bufPrint(&det3, "({d}/{d} hits)", .{ report.lifetime.recall_hits, report.lifetime.recall_queries }) catch "";

        try appendStatBarRow(allocator, &card, "Bash", report.lifetime.bash_succeeded, bash_total, bash_det);
        try appendStatBarRow(allocator, &card, "Codemode", report.lifetime.exec_succeeded, exec_total, exec_det);
        try appendStatBarRow(allocator, &card, "Recall", report.lifetime.recall_hits, report.lifetime.recall_queries, rec_det);
    }

    try card.divider();

    {
        var th: std.ArrayList(u8) = .empty;
        defer th.deinit(allocator);
        try th.appendSlice(allocator, "  ");
        if (color) try th.appendSlice(allocator, pal.inline_code);
        try th.appendSlice(allocator, "Throughput");
        if (color) try th.appendSlice(allocator, pal.muted);
        try th.appendSlice(allocator, "      min / avg / peak");
        if (color) try th.appendSlice(allocator, pal.default_fg);
        try card.row(th.items);
    }

    inline for (.{
        .{ "Decode", "Life", report.lifetime },
        .{ "", "30d", report.last_30d },
        .{ "", "7d", report.last_7d },
    }) |entry| {
        const w = entry[2];
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        var b3: [16]u8 = undefined;
        const min_s = if (w.tps_min) |v| std.fmt.bufPrint(&b1, "{d:.1}", .{v}) catch null else null;
        const avg_s = if (w.avgDecodeTps()) |v| std.fmt.bufPrint(&b2, "{d:.1}", .{v}) catch null else null;
        const peak_s = if (w.tps_peak) |v| std.fmt.bufPrint(&b3, "{d:.1}", .{v}) catch null else null;
        try appendTripletRow(allocator, &card, entry[0], entry[1], min_s, avg_s, peak_s, "tok/s");
    }

    inline for (.{
        .{ "TTFT", "Life", report.lifetime },
        .{ "", "30d", report.last_30d },
        .{ "", "7d", report.last_7d },
    }) |entry| {
        const w = entry[2];
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        var b3: [16]u8 = undefined;
        const min_s = if (w.ttft_min_ms) |v| formatDurationMs(&b1, v) else null;
        const avg_s = if (w.avgTtftMs()) |v| formatDurationMs(&b2, v) else null;
        const peak_s = if (w.ttft_peak_ms) |v| formatDurationMs(&b3, v) else null;
        try appendTripletRow(allocator, &card, entry[0], entry[1], min_s, avg_s, peak_s, "");
    }

    if (report.models.len > 0 or report.providers.len > 0 or report.efforts.len > 0) {
        try card.divider();
        try appendBreakdownSection(allocator, &card, "Models", report.models, pal.inline_code, true);
        try appendBreakdownSection(allocator, &card, "Providers", report.providers, pal.entity, report.models.len == 0);
        try appendBreakdownSection(allocator, &card, "Efforts", report.efforts, pal.keyword, report.models.len == 0 and report.providers.len == 0);
    }

    try card.bottomBorder();
    return card.out.toOwnedSlice(allocator);
}

fn appendBreakdownSection(
    allocator: Allocator,
    card: *CardBuilder,
    title: []const u8,
    items: []const BreakdownEntry,
    accent: []const u8,
    show_col_headers: bool,
) !void {
    if (items.len == 0) return;

    var total_replies: u64 = 0;
    for (items) |it| total_replies += it.replies;

    {
        var hdr: std.ArrayList(u8) = .empty;
        defer hdr.deinit(allocator);
        try hdr.appendSlice(allocator, "  ");
        if (card.color) try hdr.appendSlice(allocator, accent);
        try hdr.print(allocator, "{s:<18}", .{title});
        if (show_col_headers) {
            if (card.color) try hdr.appendSlice(allocator, pal.muted);
            try hdr.appendSlice(allocator, "Share  Calls   Tokens");
        }
        if (card.color) try hdr.appendSlice(allocator, pal.default_fg);
        try card.row(hdr.items);
    }

    const max_rows = @min(items.len, 4);
    for (items[0..max_rows]) |item| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);

        var name_buf: [20]u8 = undefined;
        const shown_name = truncateName(&name_buf, item.name, 17);
        const pct: u64 = if (total_replies > 0) (item.replies * 100) / total_replies else 0;
        var pct_buf: [8]u8 = undefined;
        const pct_s = std.fmt.bufPrint(&pct_buf, "{d}%", .{pct}) catch "0%";
        var calls_buf: [16]u8 = undefined;
        const calls_s = std.fmt.bufPrint(&calls_buf, "{d}", .{item.replies}) catch "0";
        var tok_buf: [16]u8 = undefined;
        const tok_s = formatTokenCount(&tok_buf, item.tokens_in + item.tokens_out);

        try line.appendSlice(allocator, "  ");
        try line.appendSlice(allocator, shown_name);
        const name_vis = codeshape.displayWidth(shown_name);
        if (18 > name_vis) try line.appendNTimes(allocator, ' ', 18 - name_vis);
        try appendColoredRight(allocator, &line, 5, pct_s, pal.muted, false, card.color);
        try appendColoredRight(allocator, &line, 7, calls_s, null, false, card.color);
        try appendColoredRight(allocator, &line, 9, tok_s, accent, false, card.color);
        try card.row(line.items);
    }
}

fn truncateName(buf: []u8, raw: []const u8, max_cols: usize) []const u8 {
    if (codeshape.displayWidth(raw) <= max_cols) return raw;
    if (max_cols <= 1) return "…";
    const end = codeshape.nextColumnEnd(raw, max_cols - 1);
    const ell = "…";
    if (end + ell.len > buf.len) return raw[0..@min(raw.len, buf.len)];
    @memcpy(buf[0..end], raw[0..end]);
    @memcpy(buf[end .. end + ell.len], ell);
    return buf[0 .. end + ell.len];
}

fn formatRecallPct(buf: []u8, w: WindowCounts) []const u8 {
    if (w.recall_queries == 0) return "-";
    const pct = (w.recall_hits * 100) / w.recall_queries;
    return std.fmt.bufPrint(buf, "{d}%", .{pct}) catch "-";
}

fn recallColor(w: WindowCounts) ?[]const u8 {
    if (w.recall_queries == 0) return pal.muted;
    const pct = (w.recall_hits * 100) / w.recall_queries;
    if (pct >= 80) return pal.string;
    if (pct >= 50) return pal.number;
    return pal.negation;
}

fn formatTokenCount(buf: []u8, count: u64) []const u8 {
    if (count < 1000) return std.fmt.bufPrint(buf, "{d}", .{count}) catch "0";
    if (count < 1_000_000) {
        const k = @as(f64, @floatFromInt(count)) / 1000.0;
        return std.fmt.bufPrint(buf, "{d:.1}k", .{k}) catch "0";
    }
    const m = @as(f64, @floatFromInt(count)) / 1_000_000.0;
    return std.fmt.bufPrint(buf, "{d:.2}M", .{m}) catch "0";
}

fn formatDurationMs(buf: []u8, ms: u64) []const u8 {
    if (ms < 1000) return std.fmt.bufPrint(buf, "{d}ms", .{ms}) catch "-";
    const secs = @as(f64, @floatFromInt(ms)) / 1000.0;
    return std.fmt.bufPrint(buf, "{d:.2}s", .{secs}) catch "-";
}

fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "0 B";
    if (bytes < 1024 * 1024) {
        const kib = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return std.fmt.bufPrint(buf, "{d:.1} KiB", .{kib}) catch "0 KiB";
    }
    const mib = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
    return std.fmt.bufPrint(buf, "{d:.1} MiB", .{mib}) catch "0 MiB";
}

fn formatCoverage(buf: []u8, earliest: ?i64, latest: ?i64) []const u8 {
    const start_ms = earliest orelse return "no recorded history";
    const end_ms = latest orelse start_ms;
    var s_date: [10]u8 = undefined;
    var e_date: [10]u8 = undefined;
    const s_str = formatIsoDate(&s_date, start_ms);
    const e_str = formatIsoDate(&e_date, end_ms);
    if (std.mem.eql(u8, s_str, e_str)) {
        return std.fmt.bufPrint(buf, "{s} (1d)", .{s_str}) catch "-";
    }
    const span_days: u64 = if (end_ms > start_ms) @intCast(@divTrunc(end_ms - start_ms, ms_per_day) + 1) else 1;
    return std.fmt.bufPrint(buf, "{s} .. {s} ({d}d)", .{ s_str, e_str, span_days }) catch "-";
}

fn formatIsoDate(buf: *[10]u8, timestamp_ms: i64) []const u8 {
    if (timestamp_ms < 0) return "1970-01-01";
    const secs: u64 = @intCast(@divTrunc(timestamp_ms, 1000));
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = secs };
    const epoch_day = epoch_secs.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    }) catch "1970-01-01";
}

fn seedTimedSession(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    sid: []const u8,
    ts_ms: i64,
    provider_name: []const u8,
    model_name: []const u8,
    effort_name: []const u8,
    bash_ok: bool,
    leave_unknown_bash: bool,
    recall_hit: bool,
    tokens_in: u64,
    tokens_out: u64,
    elapsed_ms: u64,
    ttft_ms: u64,
) !void {
    var log = try event_log.Log.openSession(allocator, io, workspace, sid);
    defer log.close();

    const sess_off = try log.append(.{
        .session = 0,
        .session_id = sid,
        .timestamp_ms = ts_ms,
        .event = .{ .session_start = .{
            .session_id = sid,
            .provider = provider_name,
            .model = model_name,
            .effort = effort_name,
        } },
    });
    const req_off = try log.append(.{
        .session = sess_off,
        .timestamp_ms = ts_ms,
        .event = .{ .user_request = .{ .text = "SECRET_PROMPT_ALPHA" } },
    });
    const rep_off = try log.append(.{
        .session = sess_off,
        .timestamp_ms = ts_ms,
        .event = .{ .model_reply = .{
            .model = model_name,
            .provider = provider_name,
            .kind = .codemode,
            .text = "",
            .request = req_off,
            .reasoning_effort = effort_name,
            .usage = .{ .prompt_tokens = tokens_in, .completion_tokens = tokens_out },
            .elapsed_ms = elapsed_ms,
            .ttft_ms = ttft_ms,
        } },
    });
    const exec_off = try log.append(.{
        .session = sess_off,
        .timestamp_ms = ts_ms,
        .event = .{ .execution = .{ .reply = rep_off } },
    });
    const call_off = try log.append(.{
        .session = sess_off,
        .timestamp_ms = ts_ms,
        .event = .{ .bash_call = .{ .execution = exec_off, .command = "SECRET_CMD_GAMMA" } },
    });
    const res_off = try log.append(.{
        .session = sess_off,
        .timestamp_ms = ts_ms,
        .event = .{ .bash_result = .{
            .call = call_off,
            .exit_code = if (bash_ok) 0 else 1,
            .stdout = "SECRET_OUT_DELTA",
            .stderr = "",
        } },
    });
    if (leave_unknown_bash) {
        _ = try log.append(.{
            .session = sess_off,
            .timestamp_ms = ts_ms,
            .event = .{ .bash_call = .{ .execution = exec_off, .command = "SECRET_UNRESOLVED_CMD" } },
        });
    }
    const rc_off = try log.append(.{
        .session = sess_off,
        .timestamp_ms = ts_ms,
        .event = .{ .recall_call = .{ .execution = exec_off, .query = "SECRET_QUERY_BETA", .limit = 5 } },
    });
    const hits: []const event_log.Offset = if (recall_hit) &.{res_off} else &.{};
    _ = try log.append(.{
        .session = sess_off,
        .timestamp_ms = ts_ms,
        .event = .{ .recall_result = .{ .call = rc_off, .mode = .lexical, .hit_offsets = hits, .elapsed_ms = 1 } },
    });
    _ = try log.append(.{
        .session = sess_off,
        .timestamp_ms = ts_ms,
        .event = .{ .execution_result = .{ .execution = exec_off, .value = "ok", .failed = !bash_ok } },
    });
}

test "stats isolates session, project, and global scopes without double-counting, respects period boundaries, ignores unregistered workspaces, and hides raw event content" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var ws_a = std.testing.tmpDir(.{});
    defer ws_a.cleanup();
    var ws_b = std.testing.tmpDir(.{});
    defer ws_b.cleanup();
    var ws_unreg = std.testing.tmpDir(.{});
    defer ws_unreg.cleanup();
    var ws_empty = std.testing.tmpDir(.{});
    defer ws_empty.cleanup();
    var reg_tmp = std.testing.tmpDir(.{});
    defer reg_tmp.cleanup();

    var path_a_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_a = path_a_buf[0..try ws_a.dir.realPath(io, &path_a_buf)];
    var path_b_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_b = path_b_buf[0..try ws_b.dir.realPath(io, &path_b_buf)];
    var reg_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const reg_dir = reg_dir_buf[0..try reg_tmp.dir.realPath(io, &reg_dir_buf)];
    const reg_path = try std.fs.path.join(allocator, &.{ reg_dir, "workspaces.json" });
    defer allocator.free(reg_path);

    const now_ms: i64 = 1_764_800_000_000;

    try seedTimedSession(allocator, io, ws_a.dir, "a-old", now_ms - 45 * ms_per_day, "chatgpt", "gpt-6.2-sol", "medium", true, false, true, 1000, 100, 3000, 1000);
    try seedTimedSession(allocator, io, ws_a.dir, "a-mid", now_ms - window_7d_ms - 1, "chatgpt", "gpt-6.2-sol", "high", false, true, false, 2000, 200, 2500, 500);
    try seedTimedSession(allocator, io, ws_a.dir, "a-now", now_ms - window_7d_ms, "chatgpt", "gpt-5.3-codex", "medium", true, false, true, 500, 40, 1200, 200);

    try seedTimedSession(allocator, io, ws_b.dir, "b-30d", now_ms - window_30d_ms, "openai", "gpt-6.2-sol", "medium", true, false, false, 300, 50, 1500, 500);
    try seedTimedSession(allocator, io, ws_b.dir, "b-recent", now_ms - ms_per_day, "openai", "gpt-5.3-codex", "high", false, false, true, 700, 120, 1300, 300);

    try seedTimedSession(allocator, io, ws_unreg.dir, "u-secret", now_ms - ms_per_day, "secret-prov", "secret-model", "xhigh", true, false, true, 99999, 99999, 1000, 10);

    try registerWorkspace(allocator, io, reg_path, path_a);
    try registerWorkspace(allocator, io, reg_path, path_a);
    try registerWorkspace(allocator, io, reg_path, path_b);

    const sess_rep = try collect(allocator, io, ws_a.dir, .{
        .scope = .session,
        .active_session_id = "a-now",
        .registry_path = reg_path,
        .now_ms = now_ms,
    });
    defer sess_rep.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), sess_rep.lifetime.sessions);
    try std.testing.expectEqual(@as(u64, 1), sess_rep.lifetime.turns);
    try std.testing.expectEqual(@as(u64, 1), sess_rep.last_7d.sessions);
    try std.testing.expectEqual(@as(u64, 1), sess_rep.lifetime.bash_succeeded);
    try std.testing.expectEqual(@as(u64, 0), sess_rep.lifetime.bash_failed);
    try std.testing.expectEqual(@as(u64, 1), sess_rep.lifetime.recall_hits);
    try std.testing.expect(sess_rep.journal_bytes > 0);

    const proj_rep = try collect(allocator, io, ws_a.dir, .{
        .scope = .project,
        .active_session_id = "a-now",
        .registry_path = reg_path,
        .now_ms = now_ms,
    });
    defer proj_rep.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 3), proj_rep.lifetime.sessions);
    try std.testing.expectEqual(@as(u64, 3), proj_rep.lifetime.turns);
    try std.testing.expectEqual(@as(u64, 2), proj_rep.last_30d.sessions);
    try std.testing.expectEqual(@as(u64, 1), proj_rep.last_7d.sessions);
    try std.testing.expectEqual(@as(u64, 2), proj_rep.lifetime.bash_succeeded);
    try std.testing.expectEqual(@as(u64, 1), proj_rep.lifetime.bash_failed);
    try std.testing.expectEqual(@as(u64, 1), proj_rep.lifetime.bash_unknown);
    try std.testing.expectEqual(@as(u64, 3), proj_rep.lifetime.recall_queries);
    try std.testing.expectEqual(@as(u64, 2), proj_rep.lifetime.recall_hits);

    const glob_rep = try collect(allocator, io, ws_a.dir, .{
        .scope = .global,
        .active_session_id = "a-now",
        .registry_path = reg_path,
        .now_ms = now_ms,
    });
    defer glob_rep.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), glob_rep.workspaces_counted);
    try std.testing.expectEqual(@as(u64, 5), glob_rep.lifetime.sessions);
    try std.testing.expectEqual(@as(u64, 5), glob_rep.lifetime.turns);
    try std.testing.expectEqual(@as(u64, 4), glob_rep.last_30d.sessions);
    try std.testing.expectEqual(@as(u64, 2), glob_rep.last_7d.sessions);
    try std.testing.expectEqual(@as(u64, 3), glob_rep.lifetime.bash_succeeded);
    try std.testing.expectEqual(@as(u64, 2), glob_rep.lifetime.bash_failed);
    try std.testing.expectEqual(@as(u64, 1), glob_rep.lifetime.bash_unknown);
    try std.testing.expectEqual(@as(u64, 5), glob_rep.lifetime.recall_queries);
    try std.testing.expectEqual(@as(u64, 3), glob_rep.lifetime.recall_hits);
    try std.testing.expectEqual(@as(usize, 2), glob_rep.providers.len);
    try std.testing.expectEqualStrings("chatgpt", glob_rep.providers[0].name);
    try std.testing.expectEqual(@as(u64, 3), glob_rep.providers[0].replies);
    try std.testing.expectEqualStrings("openai", glob_rep.providers[1].name);
    try std.testing.expectEqual(@as(u64, 2), glob_rep.providers[1].replies);
    try std.testing.expectEqual(@as(usize, 2), glob_rep.models.len);
    try std.testing.expectEqualStrings("gpt-6.2-sol", glob_rep.models[0].name);
    try std.testing.expectEqual(@as(u64, 3), glob_rep.models[0].replies);
    try std.testing.expectEqual(@as(usize, 2), glob_rep.efforts.len);
    try std.testing.expectEqualStrings("medium", glob_rep.efforts[0].name);
    try std.testing.expectEqual(@as(u64, 3), glob_rep.efforts[0].replies);
    try std.testing.expectEqualStrings("high", glob_rep.efforts[1].name);
    try std.testing.expectEqual(@as(u64, 2), glob_rep.efforts[1].replies);
    try std.testing.expectEqual(@as(u64, 4500), glob_rep.lifetime.tokens_in);
    try std.testing.expectEqual(@as(u64, 510), glob_rep.lifetime.tokens_out);
    try std.testing.expectEqual(@as(?u64, 200), glob_rep.lifetime.ttft_min_ms);
    try std.testing.expectEqual(@as(?u64, 500), glob_rep.lifetime.avgTtftMs());
    try std.testing.expectEqual(@as(?u64, 1000), glob_rep.lifetime.ttft_peak_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 40.0), glob_rep.lifetime.tps_min.?, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 72.857), glob_rep.lifetime.avgDecodeTps().?, 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 120.0), glob_rep.lifetime.tps_peak.?, 0.01);
    try std.testing.expectEqual(@as(u64, 1200), glob_rep.last_7d.tokens_in);
    try std.testing.expectEqual(@as(u64, 160), glob_rep.last_7d.tokens_out);
    try std.testing.expectEqual(@as(?u64, 200), glob_rep.last_7d.ttft_min_ms);
    try std.testing.expectEqual(@as(?u64, 250), glob_rep.last_7d.avgTtftMs());
    try std.testing.expectEqual(@as(?u64, 300), glob_rep.last_7d.ttft_peak_ms);

    const glob_rep_reopened = try collect(allocator, io, ws_b.dir, .{
        .scope = .global,
        .registry_path = reg_path,
        .now_ms = now_ms,
    });
    defer glob_rep_reopened.deinit(allocator);
    try std.testing.expectEqual(glob_rep.lifetime.sessions, glob_rep_reopened.lifetime.sessions);
    try std.testing.expectEqual(glob_rep.journal_bytes, glob_rep_reopened.journal_bytes);

    const empty_proj = try collect(allocator, io, ws_empty.dir, .{
        .scope = .project,
        .now_ms = now_ms,
    });
    defer empty_proj.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 0), empty_proj.lifetime.sessions);
    try std.testing.expectEqual(@as(u64, 0), empty_proj.journal_bytes);

    const empty_glob = try collect(allocator, io, ws_empty.dir, .{
        .scope = .global,
        .registry_path = null,
        .now_ms = now_ms,
    });
    defer empty_glob.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_glob.workspaces_counted);
    try std.testing.expectEqual(@as(u64, 0), empty_glob.lifetime.sessions);

    const sheet = try formatCharacterSheet(allocator, glob_rep);
    defer allocator.free(sheet);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Stats · Global") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "· 2 projects") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "workspace") == null);

    var lines = std.mem.splitScalar(u8, sheet, '\n');
    while (lines.next()) |line| {
        try std.testing.expectEqual(@as(usize, card_inner_cols + 2), codeshape.displayWidth(line));
    }

    const color_sheet = try formatStats(allocator, glob_rep, true);
    defer allocator.free(color_sheet);
    var color_lines = std.mem.splitScalar(u8, color_sheet, '\n');
    while (color_lines.next()) |line| {
        try std.testing.expectEqual(@as(usize, card_inner_cols + 2), codeshape.displayWidth(line));
    }

    const proj_sheet = try formatCharacterSheet(allocator, proj_rep);
    defer allocator.free(proj_sheet);
    try std.testing.expect(std.mem.indexOf(u8, proj_sheet, "workspace") == null);
    try std.testing.expect(std.mem.indexOf(u8, proj_sheet, "1 project") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "60%") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "(3/5 hits)") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Tokens In") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "4.5k") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Tokens Out") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Decode") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "40.0 / 72.9 / 120.0 tok/s") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "200ms / 500ms / 1.00s") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Models") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "gpt-6.2-sol") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Providers") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "chatgpt") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Efforts") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "medium") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "secret-prov") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "XP") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Level") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "SECRET_PROMPT_ALPHA") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "SECRET_QUERY_BETA") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "SECRET_CMD_GAMMA") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "SECRET_OUT_DELTA") == null);
}
