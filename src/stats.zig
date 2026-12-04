const std = @import("std");
const event_log = @import("event_log.zig");
const instructions_mod = @import("instructions.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;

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

pub const Report = struct {
    scope: Scope,
    workspaces_counted: usize = 0,
    journal_bytes: u64 = 0,
    earliest_timestamp_ms: ?i64 = null,
    latest_timestamp_ms: ?i64 = null,
    lifetime: WindowCounts = .{},
    last_30d: WindowCounts = .{},
    last_7d: WindowCounts = .{},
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

pub fn collect(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    opts: CollectOptions,
) !Report {
    const now_ms = opts.now_ms orelse std.Io.Clock.real.now(io).toMilliseconds();
    var report: Report = .{ .scope = opts.scope };

    switch (opts.scope) {
        .session => {
            report.workspaces_counted = 1;
            const sid = opts.active_session_id orelse return report;
            try accumulateSession(allocator, io, workspace, sid, now_ms, &report);
            return report;
        },
        .project => {
            report.workspaces_counted = 1;
            try accumulateWorkspace(allocator, io, workspace, now_ms, &report);
            return report;
        },
        .global => {
            const reg_path = opts.registry_path orelse return report;
            const workspaces = try loadRegisteredWorkspaces(allocator, io, reg_path);
            defer {
                for (workspaces) |p| allocator.free(p);
                allocator.free(workspaces);
            }
            for (workspaces) |ws_path| {
                const ws_dir = std.Io.Dir.openDirAbsolute(io, ws_path, .{ .iterate = true }) catch continue;
                defer ws_dir.close(io);
                report.workspaces_counted += 1;
                try accumulateWorkspace(allocator, io, ws_dir, now_ms, &report);
            }
            return report;
        },
    }
}

fn accumulateWorkspace(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    now_ms: i64,
    report: *Report,
) !void {
    const ids = try event_log.listSessionIds(allocator, io, workspace);
    defer {
        for (ids) |id| allocator.free(id);
        allocator.free(ids);
    }
    for (ids) |sid| {
        try accumulateSession(allocator, io, workspace, sid, now_ms, report);
    }
}

fn accumulateSession(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    sid: []const u8,
    now_ms: i64,
    report: *Report,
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
                if (mr.usage) |u| {
                    const in_tok = u.prompt_tokens orelse 0;
                    const out_tok = u.completion_tokens orelse 0;
                    delta.tokens_in = in_tok;
                    delta.tokens_out = out_tok;
                    if (out_tok > 0) {
                        const decode_ms: u64 = if (mr.ttft_ms) |ttft|
                            (if (mr.elapsed_ms > ttft) mr.elapsed_ms - ttft else mr.elapsed_ms)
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

pub fn formatCharacterSheet(allocator: Allocator, report: Report) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.print(allocator, "── Character Sheet · {s} ─────────────────\n", .{report.scope.title()});

    var cov_buf: [64]u8 = undefined;
    const coverage = formatCoverage(&cov_buf, report.earliest_timestamp_ms, report.latest_timestamp_ms);
    var size_buf: [32]u8 = undefined;
    const size_str = formatBytes(&size_buf, report.journal_bytes);
    const ws_noun = if (report.workspaces_counted == 1) "workspace" else "workspaces";

    try out.print(allocator, "Chronicle  {s}\n", .{coverage});
    try out.print(allocator, "Journal    {s} · {d} {s}\n\n", .{ size_str, report.workspaces_counted, ws_noun });

    try out.appendSlice(allocator, "Attribute       Lifetime   30d        7d\n");
    try out.appendSlice(allocator, "──────────────────────────────────────────────\n");
    try out.print(
        allocator,
        "Sessions        {d:<10} {d:<10} {d}\n",
        .{ report.lifetime.sessions, report.last_30d.sessions, report.last_7d.sessions },
    );
    try out.print(
        allocator,
        "Turns           {d:<10} {d:<10} {d}\n",
        .{ report.lifetime.turns, report.last_30d.turns, report.last_7d.turns },
    );

    var b_life: [32]u8 = undefined;
    var b_30: [32]u8 = undefined;
    var b_7: [32]u8 = undefined;
    try out.print(
        allocator,
        "Bash Outcomes   {s:<10} {s:<10} {s}\n",
        .{
            formatBashOutcomes(&b_life, report.lifetime),
            formatBashOutcomes(&b_30, report.last_30d),
            formatBashOutcomes(&b_7, report.last_7d),
        },
    );

    var e_life: [32]u8 = undefined;
    var e_30: [32]u8 = undefined;
    var e_7: [32]u8 = undefined;
    try out.print(
        allocator,
        "Codemode Runs   {s:<10} {s:<10} {s}\n",
        .{
            formatExecOutcomes(&e_life, report.lifetime),
            formatExecOutcomes(&e_30, report.last_30d),
            formatExecOutcomes(&e_7, report.last_7d),
        },
    );

    var r_life: [32]u8 = undefined;
    var r_30: [32]u8 = undefined;
    var r_7: [32]u8 = undefined;
    try out.print(
        allocator,
        "Recall Hits     {s:<10} {s:<10} {s}\n",
        .{
            formatRecallRate(&r_life, report.lifetime),
            formatRecallRate(&r_30, report.last_30d),
            formatRecallRate(&r_7, report.last_7d),
        },
    );

    var ti_life: [24]u8 = undefined;
    var ti_30: [24]u8 = undefined;
    var ti_7: [24]u8 = undefined;
    try out.print(
        allocator,
        "Tokens In       {s:<10} {s:<10} {s}\n",
        .{
            formatTokenCount(&ti_life, report.lifetime.tokens_in),
            formatTokenCount(&ti_30, report.last_30d.tokens_in),
            formatTokenCount(&ti_7, report.last_7d.tokens_in),
        },
    );

    var to_life: [24]u8 = undefined;
    var to_30: [24]u8 = undefined;
    var to_7: [24]u8 = undefined;
    try out.print(
        allocator,
        "Tokens Out      {s:<10} {s:<10} {s}\n\n",
        .{
            formatTokenCount(&to_life, report.lifetime.tokens_out),
            formatTokenCount(&to_30, report.last_30d.tokens_out),
            formatTokenCount(&to_7, report.last_7d.tokens_out),
        },
    );

    try out.appendSlice(allocator, "Throughput (min / avg / peak)\n");
    try out.appendSlice(allocator, "──────────────────────────────────────────────\n");

    var tps_life: [48]u8 = undefined;
    var tps_30: [48]u8 = undefined;
    var tps_7: [48]u8 = undefined;
    try out.print(allocator, "Decode TPS  Life  {s}\n", .{formatTpsTriplet(&tps_life, report.lifetime)});
    try out.print(allocator, "            30d   {s}\n", .{formatTpsTriplet(&tps_30, report.last_30d)});
    try out.print(allocator, "            7d    {s}\n", .{formatTpsTriplet(&tps_7, report.last_7d)});

    var ttft_life: [48]u8 = undefined;
    var ttft_30: [48]u8 = undefined;
    var ttft_7: [48]u8 = undefined;
    try out.print(allocator, "TTFT        Life  {s}\n", .{formatTtftTriplet(&ttft_life, report.lifetime)});
    try out.print(allocator, "            30d   {s}\n", .{formatTtftTriplet(&ttft_30, report.last_30d)});
    try out.print(allocator, "            7d    {s}", .{formatTtftTriplet(&ttft_7, report.last_7d)});

    return out.toOwnedSlice(allocator);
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

fn formatTpsTriplet(buf: []u8, w: WindowCounts) []const u8 {
    const min_v = w.tps_min orelse return "-";
    const avg_v = w.avgDecodeTps() orelse return "-";
    const peak_v = w.tps_peak orelse return "-";
    return std.fmt.bufPrint(buf, "{d:.1} / {d:.1} / {d:.1} tok/s", .{ min_v, avg_v, peak_v }) catch "-";
}

fn formatTtftTriplet(buf: []u8, w: WindowCounts) []const u8 {
    const min_v = w.ttft_min_ms orelse return "-";
    const avg_v = w.avgTtftMs() orelse return "-";
    const peak_v = w.ttft_peak_ms orelse return "-";
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s} / {s} / {s}", .{
        formatDurationMs(&b1, min_v),
        formatDurationMs(&b2, avg_v),
        formatDurationMs(&b3, peak_v),
    }) catch "-";
}

fn formatBashOutcomes(buf: []u8, w: WindowCounts) []const u8 {
    if (w.bash_unknown > 0) {
        return std.fmt.bufPrint(buf, "{d}ok/{d}err/{d}?", .{ w.bash_succeeded, w.bash_failed, w.bash_unknown }) catch "-";
    }
    return std.fmt.bufPrint(buf, "{d}ok/{d}err", .{ w.bash_succeeded, w.bash_failed }) catch "-";
}

fn formatExecOutcomes(buf: []u8, w: WindowCounts) []const u8 {
    return std.fmt.bufPrint(buf, "{d}ok/{d}err", .{ w.exec_succeeded, w.exec_failed }) catch "-";
}

fn formatRecallRate(buf: []u8, w: WindowCounts) []const u8 {
    if (w.recall_queries == 0) return "-";
    const pct = (w.recall_hits * 100) / w.recall_queries;
    return std.fmt.bufPrint(buf, "{d}% ({d}/{d})", .{ pct, w.recall_hits, w.recall_queries }) catch "-";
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
        return std.fmt.bufPrint(buf, "{s} (1d span)", .{s_str}) catch "-";
    }
    const span_days: u64 = if (end_ms > start_ms) @intCast(@divTrunc(end_ms - start_ms, ms_per_day) + 1) else 1;
    return std.fmt.bufPrint(buf, "{s} .. {s} ({d}d span)", .{ s_str, e_str, span_days }) catch "-";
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
        .event = .{ .session_start = .{ .session_id = sid, .provider = "scripted", .model = "m" } },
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
            .model = "m",
            .kind = .codemode,
            .text = "",
            .request = req_off,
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

    try seedTimedSession(allocator, io, ws_a.dir, "a-old", now_ms - 45 * ms_per_day, true, false, true, 1000, 100, 3000, 1000);
    try seedTimedSession(allocator, io, ws_a.dir, "a-mid", now_ms - window_7d_ms - 1, false, true, false, 2000, 200, 2500, 500);
    try seedTimedSession(allocator, io, ws_a.dir, "a-now", now_ms - window_7d_ms, true, false, true, 500, 40, 1200, 200);

    try seedTimedSession(allocator, io, ws_b.dir, "b-30d", now_ms - window_30d_ms, true, false, false, 300, 50, 1500, 500);
    try seedTimedSession(allocator, io, ws_b.dir, "b-recent", now_ms - ms_per_day, false, false, true, 700, 120, 1300, 300);

    try seedTimedSession(allocator, io, ws_unreg.dir, "u-secret", now_ms - ms_per_day, true, false, true, 99999, 99999, 1000, 10);

    try registerWorkspace(allocator, io, reg_path, path_a);
    try registerWorkspace(allocator, io, reg_path, path_a);
    try registerWorkspace(allocator, io, reg_path, path_b);

    const sess_rep = try collect(allocator, io, ws_a.dir, .{
        .scope = .session,
        .active_session_id = "a-now",
        .registry_path = reg_path,
        .now_ms = now_ms,
    });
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
    try std.testing.expectEqual(glob_rep.lifetime.sessions, glob_rep_reopened.lifetime.sessions);
    try std.testing.expectEqual(glob_rep.journal_bytes, glob_rep_reopened.journal_bytes);

    const empty_proj = try collect(allocator, io, ws_empty.dir, .{
        .scope = .project,
        .now_ms = now_ms,
    });
    try std.testing.expectEqual(@as(u64, 0), empty_proj.lifetime.sessions);
    try std.testing.expectEqual(@as(u64, 0), empty_proj.journal_bytes);

    const empty_glob = try collect(allocator, io, ws_empty.dir, .{
        .scope = .global,
        .registry_path = null,
        .now_ms = now_ms,
    });
    try std.testing.expectEqual(@as(usize, 0), empty_glob.workspaces_counted);
    try std.testing.expectEqual(@as(u64, 0), empty_glob.lifetime.sessions);

    const sheet = try formatCharacterSheet(allocator, glob_rep);
    defer allocator.free(sheet);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Character Sheet · Global") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "60% (3/5)") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Tokens In") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "4.5k") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Tokens Out") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Decode TPS") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "40.0 / 72.9 / 120.0 tok/s") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "200ms / 500ms / 1.00s") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "XP") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "Level") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "SECRET_PROMPT_ALPHA") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "SECRET_QUERY_BETA") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "SECRET_CMD_GAMMA") == null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "SECRET_OUT_DELTA") == null);
}
