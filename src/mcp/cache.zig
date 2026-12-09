const std = @import("std");
const config_mod = @import("config.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ServerConfig = config_mod.ServerConfig;

const max_cache_bytes: usize = 4 * 1024 * 1024;

pub const CachedTool = struct {
    name: []u8,
    description: []u8,
    input_schema_json: []u8,

    pub fn deinit(self: CachedTool, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        allocator.free(self.input_schema_json);
    }

    pub fn clone(self: CachedTool, allocator: Allocator) error{OutOfMemory}!CachedTool {
        const name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name);
        const desc = try allocator.dupe(u8, self.description);
        errdefer allocator.free(desc);
        const schema = try allocator.dupe(u8, self.input_schema_json);
        return .{
            .name = name,
            .description = desc,
            .input_schema_json = schema,
        };
    }
};

pub const CachedServer = struct {
    name: []u8,
    fingerprint: []u8,
    cached_at_ms: i64 = 0,
    tools: []CachedTool = &.{},

    pub fn deinit(self: CachedServer, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.fingerprint);
        for (self.tools) |t| t.deinit(allocator);
        if (self.tools.len > 0) allocator.free(self.tools);
    }
};

pub const SearchHit = struct {
    server: []u8,
    tool: []u8,
    description: []u8,
    score: f64,

    pub fn deinit(self: SearchHit, allocator: Allocator) void {
        allocator.free(self.server);
        allocator.free(self.tool);
        allocator.free(self.description);
    }
};

pub const MetadataCache = struct {
    entries: std.ArrayList(CachedServer) = .empty,

    pub fn deinit(self: *MetadataCache, allocator: Allocator) void {
        for (self.entries.items) |entry| entry.deinit(allocator);
        self.entries.deinit(allocator);
    }

    pub fn load(allocator: Allocator, io: Io, path: []const u8) !MetadataCache {
        var cache = MetadataCache{};
        errdefer cache.deinit(allocator);

        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => return cache,
            else => return err,
        };
        defer file.close(io);

        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(allocator);
        var buf: [4096]u8 = undefined;
        var reader = file.reader(io, &buf);
        while (raw.items.len < max_cache_bytes) {
            const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return cache,
            };
            const take = @min(chunk.len, max_cache_bytes - raw.items.len);
            try raw.appendSlice(allocator, chunk[0..take]);
            reader.interface.toss(take);
        }

        const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw.items, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cache,
        };
        defer parsed.deinit();

        if (parsed.value != .object) return cache;
        const servers_val = parsed.value.object.get("servers") orelse return cache;
        if (servers_val != .array) return cache;

        for (servers_val.array.items) |item| {
            if (item != .object) continue;
            const obj = item.object;
            const name_val = obj.get("name") orelse continue;
            const fp_val = obj.get("fingerprint") orelse continue;
            if (name_val != .string or fp_val != .string) continue;

            const cached_at_ms: i64 = if (obj.get("cached_at_ms")) |v|
                (if (v == .integer) v.integer else 0)
            else
                0;

            var tools: std.ArrayList(CachedTool) = .empty;
            errdefer {
                for (tools.items) |t| t.deinit(allocator);
                tools.deinit(allocator);
            }
            if (obj.get("tools")) |t_val| {
                if (t_val == .array) {
                    for (t_val.array.items) |tool_item| {
                        if (tool_item != .object) continue;
                        const t_obj = tool_item.object;
                        const t_name = t_obj.get("name") orelse continue;
                        if (t_name != .string or t_name.string.len == 0) continue;
                        const t_desc = if (t_obj.get("description")) |d| (if (d == .string) d.string else "") else "";
                        const t_schema = if (t_obj.get("input_schema_json")) |s| (if (s == .string) s.string else "{}") else "{}";

                        const owned_name = try allocator.dupe(u8, t_name.string);
                        errdefer allocator.free(owned_name);
                        const owned_desc = try allocator.dupe(u8, t_desc);
                        errdefer allocator.free(owned_desc);
                        const owned_schema = try allocator.dupe(u8, t_schema);
                        try tools.append(allocator, .{
                            .name = owned_name,
                            .description = owned_desc,
                            .input_schema_json = owned_schema,
                        });
                    }
                }
            }

            const owned_srv = try allocator.dupe(u8, name_val.string);
            errdefer allocator.free(owned_srv);
            const owned_fp = try allocator.dupe(u8, fp_val.string);
            errdefer allocator.free(owned_fp);
            const tools_slice = try tools.toOwnedSlice(allocator);
            try cache.entries.append(allocator, .{
                .name = owned_srv,
                .fingerprint = owned_fp,
                .cached_at_ms = cached_at_ms,
                .tools = tools_slice,
            });
        }

        return cache;
    }

    pub fn save(self: *const MetadataCache, allocator: Allocator, io: Io, path: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| {
            if (parent.len > 0) {
                try std.Io.Dir.cwd().createDirPath(io, parent);
            }
        }

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw = std.json.Stringify{
            .writer = &out.writer,
            .options = .{ .whitespace = .indent_2 },
        };
        try jw.beginObject();
        try jw.objectField("servers");
        try jw.beginArray();
        for (self.entries.items) |entry| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(entry.name);
            try jw.objectField("fingerprint");
            try jw.write(entry.fingerprint);
            try jw.objectField("cached_at_ms");
            try jw.write(entry.cached_at_ms);
            try jw.objectField("tools");
            try jw.beginArray();
            for (entry.tools) |tool| {
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(tool.name);
                try jw.objectField("description");
                try jw.write(tool.description);
                try jw.objectField("input_schema_json");
                try jw.write(tool.input_schema_json);
                try jw.endObject();
            }
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        try out.writer.writeAll("\n");

        const file = try std.Io.Dir.createFileAbsolute(io, path, .{
            .truncate = true,
            .permissions = .fromMode(0o600),
        });
        defer file.close(io);
        var write_buf: [4096]u8 = undefined;
        var writer = file.writer(io, &write_buf);
        try writer.interface.writeAll(out.written());
        try writer.interface.flush();
    }

    pub fn getTools(self: *const MetadataCache, server_name: []const u8, fingerprint: []const u8) ?[]const CachedTool {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, server_name) and std.mem.eql(u8, entry.fingerprint, fingerprint)) {
                return entry.tools;
            }
        }
        return null;
    }

    pub fn putTools(
        self: *MetadataCache,
        allocator: Allocator,
        server_name: []const u8,
        fingerprint: []const u8,
        cached_at_ms: i64,
        tools: []const CachedTool,
    ) error{OutOfMemory}!void {
        var cloned: std.ArrayList(CachedTool) = .empty;
        errdefer {
            for (cloned.items) |t| t.deinit(allocator);
            cloned.deinit(allocator);
        }
        try cloned.ensureUnusedCapacity(allocator, tools.len);
        for (tools) |tool| {
            cloned.appendAssumeCapacity(try tool.clone(allocator));
        }

        const owned_name = try allocator.dupe(u8, server_name);
        errdefer allocator.free(owned_name);
        const owned_fp = try allocator.dupe(u8, fingerprint);
        errdefer allocator.free(owned_fp);
        const owned_tools = try cloned.toOwnedSlice(allocator);

        const next = CachedServer{
            .name = owned_name,
            .fingerprint = owned_fp,
            .cached_at_ms = cached_at_ms,
            .tools = owned_tools,
        };

        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.name, server_name)) {
                entry.deinit(allocator);
                entry.* = next;
                return;
            }
        }
        try self.entries.append(allocator, next);
    }

    pub fn search(
        self: *const MetadataCache,
        allocator: Allocator,
        servers: []const ServerConfig,
        query: []const u8,
        server_filter: ?[]const u8,
        limit: usize,
    ) error{OutOfMemory}![]SearchHit {
        if (limit == 0) return &.{};

        var tokens: std.ArrayList([]const u8) = .empty;
        defer tokens.deinit(allocator);
        var tok_it = std.mem.tokenizeAny(u8, query, " \t\r\n.,:/_-()");
        while (tok_it.next()) |tok| {
            if (tok.len > 0) try tokens.append(allocator, tok);
        }

        var hits: std.ArrayList(SearchHit) = .empty;
        errdefer {
            for (hits.items) |h| h.deinit(allocator);
            hits.deinit(allocator);
        }

        for (servers) |*srv| {
            if (server_filter) |sf| {
                if (sf.len > 0 and !std.mem.eql(u8, srv.name, sf)) continue;
            }
            const cached_tools = self.getTools(srv.name, &srv.fingerprint) orelse continue;
            for (cached_tools) |tool| {
                if (!srv.isToolAllowed(tool.name)) continue;
                const score = scoreTool(srv.name, tool.name, tool.description, tokens.items);
                if (tokens.items.len > 0 and score <= 0) continue;

                const s_copy = try allocator.dupe(u8, srv.name);
                errdefer allocator.free(s_copy);
                const t_copy = try allocator.dupe(u8, tool.name);
                errdefer allocator.free(t_copy);
                const d_copy = try allocator.dupe(u8, tool.description);
                try hits.append(allocator, .{
                    .server = s_copy,
                    .tool = t_copy,
                    .description = d_copy,
                    .score = score,
                });
            }
        }

        std.mem.sort(SearchHit, hits.items, {}, struct {
            fn lessThan(_: void, a: SearchHit, b: SearchHit) bool {
                if (a.score != b.score) return a.score > b.score;
                const srv_ord = std.mem.order(u8, a.server, b.server);
                if (srv_ord != .eq) return srv_ord == .lt;
                return std.mem.order(u8, a.tool, b.tool) == .lt;
            }
        }.lessThan);

        if (hits.items.len > limit) {
            for (hits.items[limit..]) |h| h.deinit(allocator);
            hits.shrinkRetainingCapacity(limit);
        }

        return hits.toOwnedSlice(allocator);
    }
};

fn scoreTool(server_name: []const u8, tool_name: []const u8, description: []const u8, tokens: []const []const u8) f64 {
    if (tokens.len == 0) return 1.0;
    var score: f64 = 0;
    for (tokens) |tok| {
        if (containsIgnoreCase(tool_name, tok)) {
            score += 3.0;
        } else if (containsIgnoreCase(server_name, tok)) {
            score += 2.0;
        } else if (containsIgnoreCase(description, tok)) {
            score += 1.0;
        }
    }
    return score;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "MetadataCache saves, reloads, invalidates on fingerprint mismatch, and ranks offline lexical searches" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const cache_path = try std.fs.path.join(allocator, &.{ dir_path, "mcp-cache.json" });
    defer allocator.free(cache_path);

    var srv = ServerConfig{
        .name = try allocator.dupe(u8, "postgres"),
        .command = try allocator.dupe(u8, "pg-mcp"),
    };
    defer srv.deinit(allocator);
    srv.computeFingerprint();

    var cache = MetadataCache{};
    defer cache.deinit(allocator);
    const tools = [_]CachedTool{
        .{
            .name = @constCast("run_query"),
            .description = @constCast("Execute a read-only SQL query against Postgres"),
            .input_schema_json = @constCast("{\"type\":\"object\"}"),
        },
        .{
            .name = @constCast("list_tables"),
            .description = @constCast("List database tables"),
            .input_schema_json = @constCast("{\"type\":\"object\"}"),
        },
    };
    try cache.putTools(allocator, "postgres", &srv.fingerprint, 12345, &tools);
    try cache.save(allocator, io, cache_path);

    var reloaded = try MetadataCache.load(allocator, io, cache_path);
    defer reloaded.deinit(allocator);

    const servers = [_]ServerConfig{srv};
    const hits = try reloaded.search(allocator, &servers, "sql query", null, 5);
    defer {
        for (hits) |h| h.deinit(allocator);
        allocator.free(hits);
    }
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("run_query", hits[0].tool);

    var stale_srv = ServerConfig{
        .name = try allocator.dupe(u8, "postgres"),
        .command = try allocator.dupe(u8, "pg-mcp-v2"),
    };
    defer stale_srv.deinit(allocator);
    stale_srv.computeFingerprint();
    try std.testing.expect(reloaded.getTools("postgres", &stale_srv.fingerprint) == null);
}
