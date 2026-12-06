const std = @import("std");
const event_log = @import("event_log.zig");
const instructions_mod = @import("../instructions.zig");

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
        if (std.ascii.eqlIgnoreCase(text, "project") or
            std.ascii.eqlIgnoreCase(text, "workspace") or
            std.ascii.eqlIgnoreCase(text, "local"))
        {
            return .project;
        }
        if (std.ascii.eqlIgnoreCase(text, "global") or
            std.ascii.eqlIgnoreCase(text, "user"))
        {
            return .global;
        }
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

pub const McpCounts = struct {
    succeeded: u64 = 0,
    failed: u64 = 0,
    unresolved: u64 = 0,

    pub fn total(self: McpCounts) u64 {
        return self.succeeded + self.failed + self.unresolved;
    }

    fn add(self: *McpCounts, other: McpCounts) void {
        self.succeeded += other.succeeded;
        self.failed += other.failed;
        self.unresolved += other.unresolved;
    }
};

pub const WindowCounts = struct {
    sessions: u64 = 0,
    turns: u64 = 0,
    bash_succeeded: u64 = 0,
    bash_failed: u64 = 0,
    bash_unknown: u64 = 0,
    mcp: McpCounts = .{},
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
        self.mcp.add(other.mcp);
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

pub const McpServerCounts = struct {
    lifetime: McpCounts = .{},
    last_30d: McpCounts = .{},
    last_7d: McpCounts = .{},
};

pub const McpServerEntry = struct {
    name: []u8,
    counts: McpServerCounts,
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
    mcp_servers: []McpServerEntry = &.{},

    pub fn deinit(self: Report, allocator: Allocator) void {
        for (self.providers) |e| e.deinit(allocator);
        if (self.providers.len > 0) allocator.free(self.providers);
        for (self.models) |e| e.deinit(allocator);
        if (self.models.len > 0) allocator.free(self.models);
        for (self.efforts) |e| e.deinit(allocator);
        if (self.efforts.len > 0) allocator.free(self.efforts);
        for (self.mcp_servers) |server| allocator.free(server.name);
        allocator.free(self.mcp_servers);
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
    mcp_servers: std.StringHashMapUnmanaged(McpServerCounts) = .empty,

    fn deinit(self: *BreakdownMaps, allocator: Allocator) void {
        freeMap(&self.providers, allocator);
        freeMap(&self.models, allocator);
        freeMap(&self.efforts, allocator);
        freeMap(&self.mcp_servers, allocator);
    }

    fn freeMap(map: anytype, allocator: Allocator) void {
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

    fn addMcp(
        self: *BreakdownMaps,
        allocator: Allocator,
        name: []const u8,
        counts: McpCounts,
        in_30d: bool,
        in_7d: bool,
    ) !void {
        const gop = try self.mcp_servers.getOrPut(allocator, name);
        if (!gop.found_existing) {
            errdefer _ = self.mcp_servers.remove(name);
            gop.key_ptr.* = try allocator.dupe(u8, name);
            gop.value_ptr.* = .{};
        }
        gop.value_ptr.lifetime.add(counts);
        if (in_30d) gop.value_ptr.last_30d.add(counts);
        if (in_7d) gop.value_ptr.last_7d.add(counts);
    }

    fn sortedMcpServers(self: *const BreakdownMaps, allocator: Allocator) ![]McpServerEntry {
        const list = try allocator.alloc(McpServerEntry, self.mcp_servers.count());
        var filled: usize = 0;
        errdefer {
            for (list[0..filled]) |item| allocator.free(item.name);
            allocator.free(list);
        }
        var it = self.mcp_servers.iterator();
        while (it.next()) |kv| : (filled += 1) {
            list[filled] = .{
                .name = try allocator.dupe(u8, kv.key_ptr.*),
                .counts = kv.value_ptr.*,
            };
        }
        std.mem.sort(McpServerEntry, list, {}, struct {
            fn lessThan(_: void, a: McpServerEntry, b: McpServerEntry) bool {
                const a_total = a.counts.lifetime.total();
                const b_total = b.counts.lifetime.total();
                if (a_total != b_total) return a_total > b_total;
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);
        return list;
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
    report.mcp_servers = try maps.sortedMcpServers(allocator);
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

fn replaceOptionalOwned(allocator: Allocator, slot: *?[]u8, raw: ?[]const u8) error{OutOfMemory}!void {
    const val = raw orelse return;
    if (val.len == 0) return;
    const copy = try allocator.dupe(u8, val);
    if (slot.*) |old| allocator.free(old);
    slot.* = copy;
}

fn modelReplyDelta(
    ttft_ms: ?u64,
    elapsed_ms: u64,
    usage: ?event_log.Usage,
) WindowCounts {
    var delta: WindowCounts = .{};
    if (ttft_ms) |ttft| {
        delta.ttft_samples = 1;
        delta.ttft_sum_ms = ttft;
        delta.ttft_min_ms = ttft;
        delta.ttft_peak_ms = ttft;
    }
    if (usage) |u| {
        const in_tok = u.prompt_tokens orelse 0;
        const out_tok = u.completion_tokens orelse 0;
        delta.tokens_in = in_tok;
        delta.tokens_out = out_tok;
        if (out_tok > 0) {
            const decode_ms: u64 = if (ttft_ms) |ttft|
                (if (elapsed_ms >= ttft + 50) elapsed_ms - ttft else elapsed_ms)
            else
                elapsed_ms;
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
    return delta;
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
    var log = event_log.Log.openReadOnly(allocator, io, workspace, sid) catch |err| switch (err) {
        error.FileNotFound, error.CorruptLog => return,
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
                try replaceOptionalOwned(allocator, &session_provider, meta.provider);
                try replaceOptionalOwned(allocator, &session_model, meta.model);
                try replaceOptionalOwned(allocator, &session_effort, meta.effort);
            },
            .user_request => delta.turns = 1,
            .model_reply => {
                const rec = log.read(allocator, entry.offset) catch continue;
                defer rec.deinit();
                const mr = rec.value.event.model_reply;
                delta = modelReplyDelta(mr.ttft_ms, mr.elapsed_ms, mr.usage);
                const eff_provider = mr.provider orelse (session_provider orelse "");
                const eff_model = if (mr.model.len > 0) mr.model else (session_model orelse "");
                const eff_effort = mr.reasoning_effort orelse (session_effort orelse "");
                try BreakdownMaps.add(&maps.providers, allocator, eff_provider, delta.tokens_in, delta.tokens_out);
                try BreakdownMaps.add(&maps.models, allocator, eff_model, delta.tokens_in, delta.tokens_out);
                try BreakdownMaps.add(&maps.efforts, allocator, eff_effort, delta.tokens_in, delta.tokens_out);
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
            .mcp_call, .mcp_result => {
                const call_offset = switch (entry.kind) {
                    .mcp_call => if (entry.result == null) entry.offset else continue,
                    .mcp_result => entry.parent orelse continue,
                    else => unreachable,
                };
                const call = log.read(allocator, call_offset) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                defer call.deinit();

                if (entry.kind == .mcp_result) {
                    const result = log.read(allocator, entry.offset) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => continue,
                    };
                    defer result.deinit();
                    const mcp_result = result.value.event.mcp_result;
                    if (mcp_result.ok and !mcp_result.is_error) {
                        delta.mcp.succeeded = 1;
                    } else {
                        delta.mcp.failed = 1;
                    }
                } else {
                    delta.mcp.unresolved = 1;
                }
                try maps.addMcp(allocator, call.value.event.mcp_call.server, delta.mcp, in_30d, in_7d);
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
}

test "modelReplyDelta subtracts ttft only when elapsed exceeds ttft by at least 50ms" {
    const at_boundary = modelReplyDelta(200, 250, .{ .prompt_tokens = 10, .completion_tokens = 25 });
    try std.testing.expectEqual(@as(u64, 50), at_boundary.decode_ms_total);
    try std.testing.expectApproxEqAbs(@as(f64, 500.0), at_boundary.tps_min.?, 0.01);

    const below_boundary = modelReplyDelta(200, 249, .{ .prompt_tokens = 10, .completion_tokens = 25 });
    try std.testing.expectEqual(@as(u64, 249), below_boundary.decode_ms_total);

    const no_usage = modelReplyDelta(150, 300, null);
    try std.testing.expectEqual(@as(u64, 1), no_usage.ttft_samples);
    try std.testing.expectEqual(@as(u64, 0), no_usage.tps_samples);
}

test "collect(.session) reads an actively locked SessionWriter journal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "agy",
        .model = "gemini-4-neon",
    });
    defer writer.close();

    const req = try writer.append(.{ .user_request = .{ .text = "hi" } });
    _ = try writer.append(.{ .model_reply = .{
        .model = "gemini-4-neon",
        .provider = "agy",
        .kind = .answer,
        .text = "hello",
        .request = req,
        .usage = .{ .prompt_tokens = 120, .completion_tokens = 30 },
        .elapsed_ms = 600,
        .ttft_ms = 100,
        .final = true,
    } });

    const rep = try collect(allocator, io, tmp.dir, .{
        .scope = .session,
        .active_session_id = writer.currentSessionId(),
    });
    defer rep.deinit(allocator);

    try std.testing.expectEqual(@as(u64, 1), rep.lifetime.sessions);
    try std.testing.expectEqual(@as(u64, 1), rep.lifetime.turns);
    try std.testing.expectEqual(@as(u64, 120), rep.lifetime.tokens_in);
    try std.testing.expectEqual(@as(u64, 30), rep.lifetime.tokens_out);
    try std.testing.expectEqual(@as(usize, 1), rep.providers.len);
    try std.testing.expectEqualStrings("agy", rep.providers[0].name);
}

const McpFixture = struct {
    server: []const u8,
    call_ms: i64,
    tool: []const u8 = "PRIVATE_MCP_TOOL",
    result: ?struct { timestamp_ms: i64, ok: bool, is_error: bool = false } = null,
};

fn seedMcpSession(workspace: Dir, sid: []const u8, calls: []const McpFixture) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var log = try event_log.Log.openSession(allocator, io, workspace, sid);
    defer log.close();

    const session = try log.append(.{
        .session = 0,
        .timestamp_ms = calls[0].call_ms,
        .event = .{ .session_start = .{ .session_id = sid } },
    });
    const reply = try log.append(.{
        .session = session,
        .timestamp_ms = calls[0].call_ms,
        .event = .{ .model_reply = .{ .model = "", .kind = .codemode, .text = "" } },
    });
    const execution = try log.append(.{
        .session = session,
        .timestamp_ms = calls[0].call_ms,
        .event = .{ .execution = .{ .reply = reply } },
    });
    const offsets = try allocator.alloc(event_log.Offset, calls.len);
    defer allocator.free(offsets);
    for (calls, offsets) |call, *offset| {
        offset.* = try log.append(.{
            .session = session,
            .timestamp_ms = call.call_ms,
            .event = .{ .mcp_call = .{
                .execution = execution,
                .server = call.server,
                .tool = call.tool,
                .call_id = "shared-codemode-id",
                .arguments_json = "{\"token\":\"PRIVATE_MCP_ARGS\"}",
            } },
        });
    }
    var i = calls.len;
    while (i > 0) {
        i -= 1;
        if (calls[i].result) |result| {
            _ = try log.append(.{
                .session = session,
                .timestamp_ms = result.timestamp_ms,
                .event = .{ .mcp_result = .{
                    .call = offsets[i],
                    .ok = result.ok,
                    .is_error = result.is_error,
                    .text = "PRIVATE_MCP_RESULT",
                    .text_blob = "PRIVATE_MCP_BLOB",
                } },
            });
        }
    }
}

test "stats counts linked MCP successes, failures, and unresolved calls per scope and window without rendering payloads" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const now_ms = 1_764_800_000_000;
    const cutoff_7d = now_ms - window_7d_ms;
    const cutoff_30d = now_ms - window_30d_ms;
    var ws_a = std.testing.tmpDir(.{});
    defer ws_a.cleanup();
    var ws_b = std.testing.tmpDir(.{});
    defer ws_b.cleanup();
    var unregistered = std.testing.tmpDir(.{});
    defer unregistered.cleanup();

    var path_a_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_a = path_a_buf[0..try ws_a.dir.realPath(io, &path_a_buf)];
    var path_b_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_b = path_b_buf[0..try ws_b.dir.realPath(io, &path_b_buf)];
    const registry = try std.fs.path.join(allocator, &.{ path_a, "workspaces.json" });
    defer allocator.free(registry);
    try registerWorkspace(allocator, io, registry, path_a);
    try registerWorkspace(allocator, io, registry, path_b);

    try seedMcpSession(ws_a.dir, "active", &.{
        .{ .server = "alpha", .call_ms = cutoff_30d - 1, .result = .{ .timestamp_ms = cutoff_7d, .ok = true } },
        .{ .server = "alpha", .call_ms = cutoff_7d },
        .{ .server = "beta", .call_ms = cutoff_7d - 1, .tool = "resources/list", .result = .{ .timestamp_ms = cutoff_7d - 1, .ok = false } },
        .{ .server = "gamma", .call_ms = now_ms - 1, .result = .{ .timestamp_ms = now_ms, .ok = true, .is_error = true } },
        .{ .server = "future", .call_ms = now_ms + 1, .result = .{ .timestamp_ms = now_ms + 1, .ok = true } },
    });
    try seedMcpSession(ws_a.dir, "older", &.{
        .{ .server = "alpha", .call_ms = cutoff_30d - 1, .result = .{ .timestamp_ms = cutoff_30d - 1, .ok = true } },
    });
    try seedMcpSession(ws_b.dir, "active", &.{
        .{ .server = "alpha", .call_ms = cutoff_30d, .result = .{ .timestamp_ms = cutoff_30d, .ok = false, .is_error = true } },
        .{ .server = "beta", .call_ms = now_ms, .tool = "resources/read", .result = .{ .timestamp_ms = now_ms, .ok = true } },
    });
    try seedMcpSession(unregistered.dir, "active", &.{.{ .server = "unregistered", .call_ms = now_ms }});

    const cases = [_]struct { scope: Scope, expected: McpServerCounts }{
        .{ .scope = .session, .expected = .{
            .lifetime = .{ .succeeded = 2, .failed = 2, .unresolved = 1 },
            .last_30d = .{ .succeeded = 1, .failed = 2, .unresolved = 1 },
            .last_7d = .{ .succeeded = 1, .failed = 1, .unresolved = 1 },
        } },
        .{ .scope = .project, .expected = .{
            .lifetime = .{ .succeeded = 3, .failed = 2, .unresolved = 1 },
            .last_30d = .{ .succeeded = 1, .failed = 2, .unresolved = 1 },
            .last_7d = .{ .succeeded = 1, .failed = 1, .unresolved = 1 },
        } },
        .{ .scope = .global, .expected = .{
            .lifetime = .{ .succeeded = 4, .failed = 3, .unresolved = 1 },
            .last_30d = .{ .succeeded = 2, .failed = 3, .unresolved = 1 },
            .last_7d = .{ .succeeded = 2, .failed = 1, .unresolved = 1 },
        } },
    };
    for (cases) |case| {
        const report = try collect(allocator, io, ws_a.dir, .{
            .scope = case.scope,
            .active_session_id = "active",
            .registry_path = registry,
            .now_ms = now_ms,
        });
        defer report.deinit(allocator);
        try std.testing.expectEqual(case.expected.lifetime, report.lifetime.mcp);
        try std.testing.expectEqual(case.expected.last_30d, report.last_30d.mcp);
        try std.testing.expectEqual(case.expected.last_7d, report.last_7d.mcp);
        try std.testing.expectEqual(@as(usize, 4), report.mcp_servers.len);
        try std.testing.expectEqualStrings("alpha", report.mcp_servers[0].name);
        try std.testing.expectEqual(McpCounts{ .succeeded = 1, .unresolved = 1 }, report.mcp_servers[0].counts.last_7d);

        if (case.scope == .global) {
            const servers = report.mcp_servers;
            try std.testing.expectEqualDeep(McpServerCounts{
                .lifetime = .{ .succeeded = 2, .failed = 1, .unresolved = 1 },
                .last_30d = .{ .succeeded = 1, .failed = 1, .unresolved = 1 },
                .last_7d = .{ .succeeded = 1, .unresolved = 1 },
            }, servers[0].counts);
            try std.testing.expectEqualStrings("beta", servers[1].name);
            try std.testing.expectEqual(McpCounts{ .succeeded = 1 }, servers[1].counts.last_7d);
            try std.testing.expectEqualStrings("future", servers[2].name);
            try std.testing.expectEqual(McpCounts{}, servers[2].counts.last_30d);
            try std.testing.expectEqualStrings("gamma", servers[3].name);
            try std.testing.expectEqual(McpCounts{ .failed = 1 }, servers[3].counts.last_7d);

            const card = try @import("stats_render.zig").formatStats(allocator, report, false);
            defer allocator.free(card);
            for ([_][]const u8{ "PRIVATE_MCP_", "unregistered", "shared-codemode-id", "resources/list", "resources/read" }) |hidden| {
                try std.testing.expect(std.mem.indexOf(u8, card, hidden) == null);
            }
            try std.testing.expect(std.mem.indexOf(u8, card, "alpha") != null);
            try std.testing.expect(std.mem.indexOf(u8, card, "4✓ 3✗ 1?") != null);
        }
    }
}
