const std = @import("std");
const instructions_mod = @import("../instructions.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const default_idle_timeout_sec: u64 = 600;
pub const default_call_timeout_sec: u64 = 60;
const max_config_bytes: usize = 512 * 1024;

pub const Lifecycle = enum {
    lazy,
    keep_alive,
    eager,

    pub fn parse(raw: []const u8) ?Lifecycle {
        if (std.ascii.eqlIgnoreCase(raw, "lazy")) return .lazy;
        if (std.ascii.eqlIgnoreCase(raw, "keep-alive") or std.ascii.eqlIgnoreCase(raw, "keep_alive")) return .keep_alive;
        if (std.ascii.eqlIgnoreCase(raw, "eager")) return .eager;
        return null;
    }

    pub fn name(self: Lifecycle) []const u8 {
        return switch (self) {
            .lazy => "lazy",
            .keep_alive => "keep-alive",
            .eager => "eager",
        };
    }
};

pub const TransportKind = enum {
    stdio,
    http,

    pub fn name(self: TransportKind) []const u8 {
        return switch (self) {
            .stdio => "stdio",
            .http => "http",
        };
    }
};

pub const EnvEntry = struct {
    key: []u8,
    value: []u8,

    pub fn deinit(self: EnvEntry, allocator: Allocator) void {
        allocator.free(self.key);
        allocator.free(self.value);
    }

    pub fn clone(self: EnvEntry, allocator: Allocator) error{OutOfMemory}!EnvEntry {
        const k = try allocator.dupe(u8, self.key);
        errdefer allocator.free(k);
        const v = try allocator.dupe(u8, self.value);
        return .{ .key = k, .value = v };
    }
};

pub const ServerConfig = struct {
    name: []u8,
    command: ?[]u8 = null,
    args: [][]u8 = &.{},
    url: ?[]u8 = null,
    env: []EnvEntry = &.{},
    headers: []EnvEntry = &.{},
    lifecycle: Lifecycle = .lazy,
    idle_timeout_sec: u64 = default_idle_timeout_sec,
    call_timeout_sec: u64 = default_call_timeout_sec,
    allow_tools: [][]u8 = &.{},
    deny_tools: [][]u8 = &.{},
    fingerprint: [64]u8 = @splat('0'),

    pub fn deinit(self: ServerConfig, allocator: Allocator) void {
        allocator.free(self.name);
        if (self.command) |c| allocator.free(c);
        for (self.args) |a| allocator.free(a);
        if (self.args.len > 0) allocator.free(self.args);
        if (self.url) |u| allocator.free(u);
        for (self.env) |e| e.deinit(allocator);
        if (self.env.len > 0) allocator.free(self.env);
        for (self.headers) |h| h.deinit(allocator);
        if (self.headers.len > 0) allocator.free(self.headers);
        for (self.allow_tools) |t| allocator.free(t);
        if (self.allow_tools.len > 0) allocator.free(self.allow_tools);
        for (self.deny_tools) |t| allocator.free(t);
        if (self.deny_tools.len > 0) allocator.free(self.deny_tools);
    }

    pub fn transportKind(self: *const ServerConfig) TransportKind {
        if (self.command != null) return .stdio;
        return .http;
    }

    pub fn isToolAllowed(self: *const ServerConfig, tool_name: []const u8) bool {
        for (self.deny_tools) |denied| {
            if (std.mem.eql(u8, denied, tool_name)) return false;
        }
        if (self.allow_tools.len == 0) return true;
        for (self.allow_tools) |allowed| {
            if (std.mem.eql(u8, allowed, tool_name)) return true;
        }
        return false;
    }

    pub fn computeFingerprint(self: *ServerConfig) void {
        var hasher = Sha256.init(.{});
        hasher.update("name:");
        hasher.update(self.name);
        hasher.update("\ncmd:");
        if (self.command) |cmd| hasher.update(cmd);
        hasher.update("\nargs:");
        for (self.args) |arg| {
            hasher.update(arg);
            hasher.update("\x00");
        }
        hasher.update("\nurl:");
        if (self.url) |u| hasher.update(u);
        hasher.update("\nenv_keys:");
        for (self.env) |e| {
            hasher.update(e.key);
            hasher.update("\x00");
        }
        hasher.update("\nallow:");
        for (self.allow_tools) |a| {
            hasher.update(a);
            hasher.update("\x00");
        }
        hasher.update("\ndeny:");
        for (self.deny_tools) |d| {
            hasher.update(d);
            hasher.update("\x00");
        }
        var digest: [Sha256.digest_length]u8 = undefined;
        hasher.final(&digest);
        self.fingerprint = std.fmt.bytesToHex(digest, .lower);
    }
};

pub const LoadedConfig = struct {
    servers: []ServerConfig = &.{},
    paths: [][]u8 = &.{},

    pub fn deinit(self: LoadedConfig, allocator: Allocator) void {
        for (self.servers) |s| s.deinit(allocator);
        if (self.servers.len > 0) allocator.free(self.servers);
        for (self.paths) |p| allocator.free(p);
        if (self.paths.len > 0) allocator.free(self.paths);
    }

    pub fn findServer(self: *const LoadedConfig, name: []const u8) ?*const ServerConfig {
        for (self.servers) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }
};

pub fn resolveCachePath(
    allocator: Allocator,
    environ_map: *const std.process.Environ.Map,
) error{OutOfMemory}!?[]u8 {
    const global_dir = try instructions_mod.resolveGlobalDir(allocator, environ_map) orelse return null;
    defer allocator.free(global_dir);
    return try std.fs.path.join(allocator, &.{ global_dir, "mcp-cache.json" });
}

pub fn expandEnvTemplate(
    allocator: Allocator,
    raw: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < raw.len) {
        if (i + 2 < raw.len and raw[i] == '$' and raw[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, raw, i + 2, '}')) |close| {
                const var_name = raw[i + 2 .. close];
                if (var_name.len > 0) {
                    if (environ_map) |env| {
                        if (env.get(var_name)) |val| {
                            try out.appendSlice(allocator, val);
                        }
                    }
                    i = close + 1;
                    continue;
                }
            }
        }
        try out.append(allocator, raw[i]);
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

pub fn loadForWorkspace(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
) !LoadedConfig {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    const global_dir = try instructions_mod.resolveGlobalDir(allocator, environ_map);
    defer if (global_dir) |d| allocator.free(d);

    return load(allocator, io, global_dir, cwd);
}

pub fn load(
    allocator: Allocator,
    io: Io,
    global_dir: ?[]const u8,
    workspace_dir: []const u8,
) !LoadedConfig {
    var candidates: std.ArrayList([]u8) = .empty;
    defer {
        for (candidates.items) |p| allocator.free(p);
        candidates.deinit(allocator);
    }

    if (global_dir) |gdir| {
        if (gdir.len > 0) {
            try candidates.ensureUnusedCapacity(allocator, 1);
            candidates.appendAssumeCapacity(try std.fs.path.join(allocator, &.{ gdir, "mcp.json" }));
        }
    }
    if (workspace_dir.len > 0) {
        try candidates.ensureUnusedCapacity(allocator, 2);
        candidates.appendAssumeCapacity(try std.fs.path.join(allocator, &.{ workspace_dir, ".mcp.json" }));
        candidates.appendAssumeCapacity(try std.fs.path.join(allocator, &.{ workspace_dir, ".simplex", "mcp.json" }));
    }

    var servers: std.ArrayList(ServerConfig) = .empty;
    errdefer {
        for (servers.items) |s| s.deinit(allocator);
        servers.deinit(allocator);
    }
    var loaded_paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (loaded_paths.items) |p| allocator.free(p);
        loaded_paths.deinit(allocator);
    }

    for (candidates.items) |path| {
        const content = (try readFileOptional(allocator, io, path)) orelse continue;
        defer allocator.free(content);
        if (try mergeConfigJson(allocator, &servers, content)) {
            try loaded_paths.ensureUnusedCapacity(allocator, 1);
            loaded_paths.appendAssumeCapacity(try allocator.dupe(u8, path));
        }
    }

    std.mem.sort(ServerConfig, servers.items, {}, struct {
        fn lessThan(_: void, a: ServerConfig, b: ServerConfig) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    return .{
        .servers = try servers.toOwnedSlice(allocator),
        .paths = try loaded_paths.toOwnedSlice(allocator),
    };
}

fn readFileOptional(allocator: Allocator, io: Io, path: []const u8) !?[]u8 {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return null,
        else => return err,
    };
    defer file.close(io);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    while (out.items.len < max_config_bytes) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        const take = @min(chunk.len, max_config_bytes - out.items.len);
        try out.appendSlice(allocator, chunk[0..take]);
        reader.interface.toss(take);
    }
    return try out.toOwnedSlice(allocator);
}

fn mergeConfigJson(
    allocator: Allocator,
    servers: *std.ArrayList(ServerConfig),
    raw_json: []const u8,
) error{OutOfMemory}!bool {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return false;
    const servers_val = parsed.value.object.get("mcpServers") orelse return false;
    if (servers_val != .object) return false;

    var it = servers_val.object.iterator();
    while (it.next()) |kv| {
        const name = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
        if (name.len == 0) continue;
        if (kv.value_ptr.* != .object) continue;

        const cfg = (try parseServerObject(allocator, name, kv.value_ptr.object)) orelse continue;
        var replaced = false;
        for (servers.items) |*existing| {
            if (std.mem.eql(u8, existing.name, name)) {
                existing.deinit(allocator);
                existing.* = cfg;
                replaced = true;
                break;
            }
        }
        if (!replaced) {
            try servers.append(allocator, cfg);
        }
    }
    return true;
}

fn parseServerObject(
    allocator: Allocator,
    name: []const u8,
    obj: std.json.ObjectMap,
) error{OutOfMemory}!?ServerConfig {
    var cfg = ServerConfig{
        .name = try allocator.dupe(u8, name),
    };
    errdefer cfg.deinit(allocator);

    if (obj.get("command")) |v| {
        if (v == .string and v.string.len > 0) {
            cfg.command = try allocator.dupe(u8, v.string);
        }
    }
    if (obj.get("url")) |v| {
        if (v == .string and v.string.len > 0) {
            cfg.url = try allocator.dupe(u8, v.string);
        }
    }
    if (cfg.command == null and cfg.url == null) {
        cfg.deinit(allocator);
        return null;
    }

    if (obj.get("args")) |v| {
        cfg.args = try parseStringArray(allocator, v);
    }
    if (obj.get("env")) |v| {
        cfg.env = try parseEnvMap(allocator, v);
    }
    if (obj.get("headers")) |v| {
        cfg.headers = try parseEnvMap(allocator, v);
    }
    if (obj.get("lifecycle")) |v| {
        if (v == .string) {
            if (Lifecycle.parse(v.string)) |lc| cfg.lifecycle = lc;
        }
    }
    if (obj.get("idleTimeoutSec")) |v| {
        if (v == .integer and v.integer >= 0) cfg.idle_timeout_sec = @intCast(v.integer);
    } else if (obj.get("idleTimeout")) |v| {
        if (v == .integer and v.integer >= 0) cfg.idle_timeout_sec = @intCast(v.integer * 60);
    }
    if (obj.get("callTimeoutSec")) |v| {
        if (v == .integer and v.integer > 0) cfg.call_timeout_sec = @intCast(v.integer);
    }
    if (obj.get("allowTools")) |v| {
        cfg.allow_tools = try parseStringArray(allocator, v);
    }
    if (obj.get("denyTools")) |v| {
        cfg.deny_tools = try parseStringArray(allocator, v);
    }

    cfg.computeFingerprint();
    return cfg;
}

fn parseStringArray(allocator: Allocator, val: std.json.Value) error{OutOfMemory}![][]u8 {
    if (val != .array) return &.{};
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |s| allocator.free(s);
        list.deinit(allocator);
    }
    for (val.array.items) |item| {
        if (item == .string) {
            try list.ensureUnusedCapacity(allocator, 1);
            list.appendAssumeCapacity(try allocator.dupe(u8, item.string));
        }
    }
    return list.toOwnedSlice(allocator);
}

fn parseEnvMap(allocator: Allocator, val: std.json.Value) error{OutOfMemory}![]EnvEntry {
    if (val != .object) return &.{};
    var list: std.ArrayList(EnvEntry) = .empty;
    errdefer {
        for (list.items) |e| e.deinit(allocator);
        list.deinit(allocator);
    }
    var it = val.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .string) continue;
        const k = try allocator.dupe(u8, kv.key_ptr.*);
        errdefer allocator.free(k);
        const v = try allocator.dupe(u8, kv.value_ptr.string);
        try list.append(allocator, .{ .key = k, .value = v });
    }
    std.mem.sort(EnvEntry, list.items, {}, struct {
        fn lessThan(_: void, a: EnvEntry, b: EnvEntry) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lessThan);
    return list.toOwnedSlice(allocator);
}

test "loads layered mcp.json files with workspace override, allow/deny rules, env expansion, and fingerprint invalidation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var global_tmp = std.testing.tmpDir(.{});
    defer global_tmp.cleanup();
    var ws_tmp = std.testing.tmpDir(.{});
    defer ws_tmp.cleanup();

    try global_tmp.dir.writeFile(io, .{
        .sub_path = "mcp.json",
        .data =
        \\{
        \\  "mcpServers": {
        \\    "pg": {
        \\      "command": "npx",
        \\      "args": ["-y", "pg-mcp-old"],
        \\      "env": { "DATABASE_URL": "${DB_URL}" },
        \\      "lifecycle": "lazy"
        \\    },
        \\    "docs": {
        \\      "url": "https://docs.example.com/mcp",
        \\      "lifecycle": "keep-alive"
        \\    }
        \\  }
        \\}
        ,
    });
    try ws_tmp.dir.createDirPath(io, ".simplex");
    try ws_tmp.dir.writeFile(io, .{
        .sub_path = ".simplex/mcp.json",
        .data =
        \\{
        \\  "mcpServers": {
        \\    "pg": {
        \\      "command": "npx",
        \\      "args": ["-y", "pg-mcp-new"],
        \\      "env": { "DATABASE_URL": "${DB_URL}" },
        \\      "allowTools": ["query", "describe"],
        \\      "denyTools": ["describe"]
        \\    }
        \\  }
        \\}
        ,
    });

    var g_buf: [std.fs.max_path_bytes]u8 = undefined;
    const g_path = g_buf[0..try global_tmp.dir.realPath(io, &g_buf)];
    var w_buf: [std.fs.max_path_bytes]u8 = undefined;
    const w_path = w_buf[0..try ws_tmp.dir.realPath(io, &w_buf)];

    const loaded = try load(allocator, io, g_path, w_path);
    defer loaded.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), loaded.servers.len);
    try std.testing.expectEqual(@as(usize, 2), loaded.paths.len);

    const pg = loaded.findServer("pg").?;
    try std.testing.expectEqual(TransportKind.stdio, pg.transportKind());
    try std.testing.expectEqualStrings("pg-mcp-new", pg.args[1]);
    try std.testing.expect(pg.isToolAllowed("query"));
    try std.testing.expect(!pg.isToolAllowed("describe"));
    try std.testing.expect(!pg.isToolAllowed("drop_table"));

    const docs = loaded.findServer("docs").?;
    try std.testing.expectEqual(TransportKind.http, docs.transportKind());
    try std.testing.expectEqual(Lifecycle.keep_alive, docs.lifecycle);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("DB_URL", "postgres://secret");
    const expanded = try expandEnvTemplate(allocator, pg.env[0].value, &env);
    defer allocator.free(expanded);
    try std.testing.expectEqualStrings("postgres://secret", expanded);

    const loaded_global_only = try load(allocator, io, g_path, "");
    defer loaded_global_only.deinit(allocator);
    const pg_old = loaded_global_only.findServer("pg").?;
    try std.testing.expect(!std.mem.eql(u8, &pg.fingerprint, &pg_old.fingerprint));
}
