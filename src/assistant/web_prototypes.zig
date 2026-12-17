const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const stdio_rpc = @import("../stdio_rpc.zig");

pub const max_meta_bytes: usize = 32 * 1024;
pub const max_asset_bytes: usize = 16 * 1024 * 1024;
pub const max_slug_bytes: usize = 64;
pub const max_walk_files: usize = 512;

pub const prototype_security_headers =
    "X-Content-Type-Options: nosniff\r\n" ++
    "Referrer-Policy: no-referrer\r\n" ++
    "X-Frame-Options: SAMEORIGIN\r\n" ++
    "Content-Security-Policy: default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; img-src 'self' data: blob:; connect-src 'self'; frame-ancestors 'self'\r\n";

pub const PrototypeMeta = struct {
    slug: []u8,
    title: []u8,
    description: []u8,
    tags: [][]u8,
    entry: []u8,
    sizeBytes: u64,

    pub fn deinit(self: *PrototypeMeta, allocator: Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.title);
        allocator.free(self.description);
        for (self.tags) |t| allocator.free(t);
        if (self.tags.len > 0) allocator.free(self.tags);
        allocator.free(self.entry);
    }
};

pub const PrototypeFile = struct {
    body: []u8,
    content_type: []const u8,
    etag: [18]u8,

    pub fn deinit(self: *PrototypeFile, allocator: Allocator) void {
        allocator.free(self.body);
    }
};

pub const AssetResult = union(enum) {
    file: PrototypeFile,
    redirect_location: []u8,
    forbidden: void,
    not_found: void,
    too_large: void,

    pub fn deinit(self: *AssetResult, allocator: Allocator) void {
        switch (self.*) {
            .file => |*f| f.deinit(allocator),
            .redirect_location => |loc| allocator.free(loc),
            .forbidden, .not_found, .too_large => {},
        }
    }
};

pub fn isPrototypeRoute(path: []const u8) bool {
    return std.mem.eql(u8, path, "/prototypes") or
        std.mem.startsWith(u8, path, "/prototypes/") or
        std.mem.eql(u8, path, "/moonshots") or
        std.mem.startsWith(u8, path, "/moonshots/") or
        std.mem.eql(u8, path, "/protos") or
        std.mem.startsWith(u8, path, "/protos/");
}

fn trimTrailingSlash(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    return std.mem.trimEnd(u8, path, "/");
}

fn isStrictlyWithinRoot(path: []const u8, root: []const u8) bool {
    const clean_root = trimTrailingSlash(root);
    const clean_path = trimTrailingSlash(path);
    if (clean_root.len == 0) return false;
    if (clean_path.len <= clean_root.len) return false;
    return std.mem.startsWith(u8, clean_path, clean_root) and clean_path[clean_root.len] == '/';
}

fn canonicalizeExistingDir(allocator: Allocator, io: Io, raw_path: []const u8) error{OutOfMemory}!?[]u8 {
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    if (trimmed.len == 0) return null;
    var dir = if (std.fs.path.isAbsolute(trimmed))
        (std.Io.Dir.openDirAbsolute(io, trimmed, .{}) catch return null)
    else
        (std.Io.Dir.cwd().openDir(io, trimmed, .{}) catch return null);
    defer dir.close(io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &buf) catch return null;
    return try allocator.dupe(u8, trimTrailingSlash(buf[0..len]));
}

pub fn resolvePrototypesDir(
    allocator: Allocator,
    io: Io,
    configured_dir: ?[]const u8,
    env_dir: ?[]const u8,
    workspace_roots: []const []const u8,
) error{OutOfMemory}!?[]u8 {
    if (configured_dir) |raw| {
        if (try canonicalizeExistingDir(allocator, io, raw)) |canon| return canon;
    }
    if (env_dir) |raw| {
        if (try canonicalizeExistingDir(allocator, io, raw)) |canon| return canon;
    }
    for (workspace_roots) |root| {
        const clean = std.mem.trim(u8, root, " \t\r\n");
        if (clean.len == 0) continue;
        const candidate = try std.fs.path.join(allocator, &.{ clean, "prototypes" });
        defer allocator.free(candidate);
        if (try canonicalizeExistingDir(allocator, io, candidate)) |canon| return canon;
    }
    if (try canonicalizeExistingDir(allocator, io, "prototypes")) |canon| return canon;
    return null;
}

pub fn isValidSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > max_slug_bytes) return false;
    if (!std.ascii.isAlphanumeric(slug[0])) return false;
    for (slug) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

fn hasControlCharsOrNul(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

fn hasTraversalOrBackslash(s: []const u8) bool {
    if (std.mem.indexOfScalar(u8, s, '\\') != null) return true;
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

fn hexDigitVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn decodeUrlPathStrict(allocator: Allocator, raw: []const u8) error{ InvalidEncoding, OutOfMemory }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureUnusedCapacity(allocator, raw.len);

    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%') {
            if (i + 2 >= raw.len) return error.InvalidEncoding;
            const hi = hexDigitVal(raw[i + 1]) orelse return error.InvalidEncoding;
            const lo = hexDigitVal(raw[i + 2]) orelse return error.InvalidEncoding;
            const byte: u8 = (hi << 4) | lo;
            if (byte == 0) return error.InvalidEncoding;
            out.appendAssumeCapacity(byte);
            i += 3;
        } else {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn contentTypeForPath(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) return "text/html; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".js") or std.ascii.eqlIgnoreCase(ext, ".mjs")) return "application/javascript; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".css")) return "text/css; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".wasm")) return "application/wasm";
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, ".ico")) return "image/x-icon";
    if (std.ascii.eqlIgnoreCase(ext, ".woff2")) return "font/woff2";
    if (std.ascii.eqlIgnoreCase(ext, ".zig") or
        std.ascii.eqlIgnoreCase(ext, ".txt") or
        std.ascii.eqlIgnoreCase(ext, ".md") or
        std.ascii.eqlIgnoreCase(ext, ".sh"))
    {
        return "text/plain; charset=utf-8";
    }
    return "application/octet-stream";
}

fn computeStrongEtag(body: []const u8, out: *[18]u8) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    const hex_chars = "0123456789abcdef";
    out[0] = '"';
    for (digest[0..8], 0..) |b, i| {
        out[1 + i * 2] = hex_chars[b >> 4];
        out[2 + i * 2] = hex_chars[b & 0x0f];
    }
    out[17] = '"';
}

fn computeDirectorySizeBytes(allocator: Allocator, io: Io, real_sub_dir: []const u8) error{OutOfMemory}!u64 {
    var dir = std.Io.Dir.openDirAbsolute(io, real_sub_dir, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    var walker = dir.walk(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer walker.deinit();

    var total: u64 = 0;
    var scanned: usize = 0;
    while (walker.next(io) catch null) |entry| {
        scanned += 1;
        if (scanned > max_walk_files) break;
        if (entry.kind != .file) continue;
        const full = try std.fs.path.join(allocator, &.{ real_sub_dir, entry.path });
        defer allocator.free(full);
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real_len = std.Io.Dir.cwd().realPathFile(io, full, &real_buf) catch continue;
        if (!isStrictlyWithinRoot(real_buf[0..real_len], real_sub_dir)) continue;
        const f = std.Io.Dir.openFileAbsolute(io, real_buf[0..real_len], .{}) catch continue;
        defer f.close(io);
        const st = f.stat(io) catch continue;
        if (st.kind == .file) total +|= st.size;
    }
    return total;
}

fn isValidRelativeEntry(entry: []const u8) bool {
    const trimmed = std.mem.trim(u8, entry, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 256) return false;
    if (trimmed[0] == '/' or hasControlCharsOrNul(trimmed) or hasTraversalOrBackslash(trimmed)) return false;
    return true;
}

fn readPrototypeMeta(
    allocator: Allocator,
    io: Io,
    slug: []const u8,
    real_sub_dir: []const u8,
) error{OutOfMemory}!?PrototypeMeta {
    var title: ?[]u8 = null;
    errdefer if (title) |t| allocator.free(t);
    var description: ?[]u8 = null;
    errdefer if (description) |d| allocator.free(d);
    var entry_path: ?[]u8 = null;
    errdefer if (entry_path) |e| allocator.free(e);
    var tags_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (tags_list.items) |t| allocator.free(t);
        tags_list.deinit(allocator);
    }

    const meta_candidate = try std.fs.path.join(allocator, &.{ real_sub_dir, "meta.json" });
    defer allocator.free(meta_candidate);

    var real_meta_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().realPathFile(io, meta_candidate, &real_meta_buf)) |meta_len| {
        const real_meta = real_meta_buf[0..meta_len];
        if (isStrictlyWithinRoot(real_meta, real_sub_dir)) {
            if (std.Io.Dir.openFileAbsolute(io, real_meta, .{})) |file| {
                defer file.close(io);
                var read_buf: [4096]u8 = undefined;
                var reader = file.reader(io, &read_buf);
                if (reader.interface.allocRemaining(allocator, .limited(max_meta_bytes))) |raw_json| {
                    defer allocator.free(raw_json);
                    if (std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{})) |parsed| {
                        defer parsed.deinit();
                        if (parsed.value == .object) {
                            const obj = parsed.value.object;
                            if (obj.get("title")) |v| {
                                if (v == .string and v.string.len > 0) {
                                    title = try allocator.dupe(u8, std.mem.trim(u8, v.string, " \t\r\n"));
                                }
                            }
                            if (obj.get("description")) |v| {
                                if (v == .string) {
                                    description = try allocator.dupe(u8, std.mem.trim(u8, v.string, " \t\r\n"));
                                }
                            }
                            if (obj.get("entry")) |v| {
                                if (v == .string and isValidRelativeEntry(v.string)) {
                                    entry_path = try allocator.dupe(u8, std.mem.trim(u8, v.string, " \t\r\n"));
                                }
                            }
                            if (obj.get("tags")) |v| {
                                if (v == .array) {
                                    for (v.array.items) |item| {
                                        if (item == .string) {
                                            const t = std.mem.trim(u8, item.string, " \t\r\n");
                                            if (t.len > 0 and tags_list.items.len < 12) {
                                                const owned_tag = try allocator.dupe(u8, t);
                                                errdefer allocator.free(owned_tag);
                                                try tags_list.append(allocator, owned_tag);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else |_| {}
                } else |_| {}
            } else |_| {}
        }
    } else |_| {}

    const resolved_entry = entry_path orelse try allocator.dupe(u8, "index.html");
    entry_path = resolved_entry;

    const entry_candidate = try std.fs.path.join(allocator, &.{ real_sub_dir, resolved_entry });
    defer allocator.free(entry_candidate);
    var real_entry_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_entry_len = std.Io.Dir.cwd().realPathFile(io, entry_candidate, &real_entry_buf) catch return null;
    if (!isStrictlyWithinRoot(real_entry_buf[0..real_entry_len], real_sub_dir)) return null;

    const size_bytes = try computeDirectorySizeBytes(allocator, io, real_sub_dir);
    const owned_slug = try allocator.dupe(u8, slug);
    errdefer allocator.free(owned_slug);
    const owned_title = title orelse try allocator.dupe(u8, slug);
    title = null;
    errdefer allocator.free(owned_title);
    const owned_desc = description orelse try allocator.dupe(u8, "");
    description = null;
    errdefer allocator.free(owned_desc);
    const owned_entry = entry_path.?;
    entry_path = null;
    errdefer allocator.free(owned_entry);
    const owned_tags = try tags_list.toOwnedSlice(allocator);

    return .{
        .slug = owned_slug,
        .title = owned_title,
        .description = owned_desc,
        .tags = owned_tags,
        .entry = owned_entry,
        .sizeBytes = size_bytes,
    };
}

fn prototypeLessThan(_: void, a: PrototypeMeta, b: PrototypeMeta) bool {
    return std.mem.order(u8, a.slug, b.slug) == .lt;
}

pub fn listPrototypesJson(
    allocator: Allocator,
    io: Io,
    base_dir_opt: ?[]const u8,
) error{OutOfMemory}![]u8 {
    const base_dir_raw = base_dir_opt orelse {
        return try allocator.dupe(u8, "{\"ok\":true,\"prototypes\":[]}");
    };
    const real_base = (try canonicalizeExistingDir(allocator, io, base_dir_raw)) orelse {
        return try allocator.dupe(u8, "{\"ok\":true,\"prototypes\":[]}");
    };
    defer allocator.free(real_base);

    var dir = std.Io.Dir.openDirAbsolute(io, real_base, .{ .iterate = true }) catch {
        return try allocator.dupe(u8, "{\"ok\":true,\"prototypes\":[]}");
    };
    defer dir.close(io);

    var items: std.ArrayList(PrototypeMeta) = .empty;
    defer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!isValidSlug(entry.name)) continue;
        if (entry.kind != .directory and entry.kind != .sym_link) continue;

        const sub_candidate = try std.fs.path.join(allocator, &.{ real_base, entry.name });
        defer allocator.free(sub_candidate);
        const real_sub = (try canonicalizeExistingDir(allocator, io, sub_candidate)) orelse continue;
        defer allocator.free(real_sub);

        if (!isStrictlyWithinRoot(real_sub, real_base)) continue;

        if (try readPrototypeMeta(allocator, io, entry.name, real_sub)) |meta| {
            try items.append(allocator, meta);
        }
    }

    std.mem.sort(PrototypeMeta, items.items, {}, prototypeLessThan);

    const WireProto = struct {
        slug: []const u8,
        title: []const u8,
        description: []const u8,
        tags: []const []const u8,
        entry: []const u8,
        sizeBytes: u64,
    };

    var wire_items = try allocator.alloc(WireProto, items.items.len);
    defer allocator.free(wire_items);
    for (items.items, 0..) |item, idx| {
        wire_items[idx] = .{
            .slug = item.slug,
            .title = item.title,
            .description = item.description,
            .tags = item.tags,
            .entry = item.entry,
            .sizeBytes = item.sizeBytes,
        };
    }

    return try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .prototypes = wire_items,
    });
}

const ParsedRoute = struct {
    prefix: []const u8,
    slug: []u8,
    subpath: []u8,
    needs_trailing_slash: bool,

    fn deinit(self: *ParsedRoute, allocator: Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.subpath);
    }
};

fn parseRoute(allocator: Allocator, req_path: []const u8) error{ Forbidden, NotFound, OutOfMemory }!ParsedRoute {
    const prefixes = [_][]const u8{ "/prototypes/", "/moonshots/", "/protos/" };
    var matched_prefix: ?[]const u8 = null;
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, req_path, p)) {
            matched_prefix = p;
            break;
        }
    }
    const prefix = matched_prefix orelse return error.NotFound;

    const raw_rest = req_path[prefix.len..];
    if (raw_rest.len == 0) return error.NotFound;
    if (hasControlCharsOrNul(raw_rest) or hasTraversalOrBackslash(raw_rest)) return error.Forbidden;

    const decoded_rest = decodeUrlPathStrict(allocator, raw_rest) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEncoding => return error.Forbidden,
    };
    defer allocator.free(decoded_rest);

    if (hasControlCharsOrNul(decoded_rest) or hasTraversalOrBackslash(decoded_rest)) return error.Forbidden;

    if (std.mem.indexOfScalar(u8, decoded_rest, '/')) |slash| {
        const slug_slice = decoded_rest[0..slash];
        if (!isValidSlug(slug_slice)) return error.Forbidden;
        const tail = decoded_rest[slash + 1 ..];
        if (tail.len > 0 and tail[0] == '/') return error.Forbidden;
        const owned_slug = try allocator.dupe(u8, slug_slice);
        errdefer allocator.free(owned_slug);
        const owned_sub = try allocator.dupe(u8, tail);
        return .{
            .prefix = prefix,
            .slug = owned_slug,
            .subpath = owned_sub,
            .needs_trailing_slash = false,
        };
    }

    if (!isValidSlug(decoded_rest)) return error.Forbidden;
    const owned_slug = try allocator.dupe(u8, decoded_rest);
    errdefer allocator.free(owned_slug);
    const owned_sub = try allocator.dupe(u8, "");
    return .{
        .prefix = prefix,
        .slug = owned_slug,
        .subpath = owned_sub,
        .needs_trailing_slash = true,
    };
}

pub fn readPrototypeAsset(
    allocator: Allocator,
    io: Io,
    base_dir_opt: ?[]const u8,
    req_path: []const u8,
) error{OutOfMemory}!AssetResult {
    var route = parseRoute(allocator, req_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Forbidden => return .forbidden,
        error.NotFound => return .not_found,
    };
    defer route.deinit(allocator);

    const base_dir_raw = base_dir_opt orelse return .not_found;
    const real_base = (try canonicalizeExistingDir(allocator, io, base_dir_raw)) orelse return .not_found;
    defer allocator.free(real_base);

    const sub_candidate = try std.fs.path.join(allocator, &.{ real_base, route.slug });
    defer allocator.free(sub_candidate);
    const real_sub = (try canonicalizeExistingDir(allocator, io, sub_candidate)) orelse return .not_found;
    defer allocator.free(real_sub);

    if (!isStrictlyWithinRoot(real_sub, real_base)) return .forbidden;

    if (route.needs_trailing_slash) {
        const loc = try std.fmt.allocPrint(allocator, "{s}{s}/", .{ route.prefix, route.slug });
        return .{ .redirect_location = loc };
    }

    const rel_target = if (route.subpath.len == 0)
        try allocator.dupe(u8, "index.html")
    else if (route.subpath[route.subpath.len - 1] == '/')
        try std.fmt.allocPrint(allocator, "{s}index.html", .{route.subpath})
    else
        try allocator.dupe(u8, route.subpath);
    defer allocator.free(rel_target);

    if (rel_target.len == 0 or rel_target[0] == '/' or hasTraversalOrBackslash(rel_target) or hasControlCharsOrNul(rel_target)) {
        return .forbidden;
    }

    const target_candidate = try std.fs.path.join(allocator, &.{ real_sub, rel_target });
    defer allocator.free(target_candidate);

    var real_file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_file_len = std.Io.Dir.cwd().realPathFile(io, target_candidate, &real_file_buf) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        error.AccessDenied => return .forbidden,
        else => return .not_found,
    };
    const real_file = real_file_buf[0..real_file_len];
    if (!isStrictlyWithinRoot(real_file, real_sub)) return .forbidden;

    const file = std.Io.Dir.openFileAbsolute(io, real_file, .{}) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        error.AccessDenied => return .forbidden,
        error.IsDir => return .not_found,
        else => return .not_found,
    };
    defer file.close(io);

    const st = file.stat(io) catch return .not_found;
    if (st.kind != .file) return .not_found;
    if (st.size > max_asset_bytes) return .too_large;

    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    const body = reader.interface.allocRemaining(allocator, .limited(max_asset_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .too_large,
        else => return .not_found,
    };

    var etag: [18]u8 = undefined;
    computeStrongEtag(body, &etag);

    return .{
        .file = .{
            .body = body,
            .content_type = contentTypeForPath(real_file),
            .etag = etag,
        },
    };
}

test "web_prototypes discovers meta.json prototypes and blocks symlink escape" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "prototypes/alpha");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "top-secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/index.html", .data = "<h1>escaped</h1>" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "prototypes/alpha/meta.json",
        .data = "{\"title\":\"Alpha Proto\",\"description\":\"Test wasm demo\",\"tags\":[\"wasm\",\"demo\"],\"entry\":\"index.html\"}",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "prototypes/alpha/index.html", .data = "<!doctype html><h1>Alpha</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "prototypes/alpha/core.wasm", .data = "\x00asm\x01\x00\x00\x00" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const protos_dir = try std.fs.path.join(allocator, &.{ tmp_root, "prototypes" });
    defer allocator.free(protos_dir);
    const outside_dir = try std.fs.path.join(allocator, &.{ tmp_root, "outside" });
    defer allocator.free(outside_dir);
    const outside_secret = try std.fs.path.join(allocator, &.{ outside_dir, "secret.txt" });
    defer allocator.free(outside_secret);

    const sym_proto = try std.fs.path.join(allocator, &.{ protos_dir, "escape_dir" });
    defer allocator.free(sym_proto);
    try std.Io.Dir.symLinkAbsolute(io, outside_dir, sym_proto, .{});

    const sym_file = try std.fs.path.join(allocator, &.{ protos_dir, "alpha", "leak.txt" });
    defer allocator.free(sym_file);
    try std.Io.Dir.symLinkAbsolute(io, outside_secret, sym_file, .{});

    const json = try listPrototypesJson(allocator, io, protos_dir);
    defer allocator.free(json);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("ok").?.bool);
    const protos = parsed.value.object.get("prototypes").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), protos.len);
    const alpha = protos[0].object;
    try std.testing.expectEqualStrings("alpha", alpha.get("slug").?.string);
    try std.testing.expectEqualStrings("Alpha Proto", alpha.get("title").?.string);
    try std.testing.expectEqualStrings("Test wasm demo", alpha.get("description").?.string);
    try std.testing.expectEqualStrings("index.html", alpha.get("entry").?.string);
    try std.testing.expect(alpha.get("sizeBytes").?.integer > 0);

    var leak_res = try readPrototypeAsset(allocator, io, protos_dir, "/prototypes/alpha/leak.txt");
    defer leak_res.deinit(allocator);
    try std.testing.expect(leak_res == .forbidden);

    var dir_esc = try readPrototypeAsset(allocator, io, protos_dir, "/prototypes/escape_dir/index.html");
    defer dir_esc.deinit(allocator);
    try std.testing.expect(dir_esc == .forbidden);
}

test "web_prototypes serves application/wasm, redirects bare slug, and blocks traversal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "prototypes/zig-wasm");
    try tmp.dir.writeFile(io, .{ .sub_path = "prototypes/zig-wasm/index.html", .data = "<!doctype html><title>WASM</title>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "prototypes/zig-wasm/core.wasm", .data = "\x00asm\x01\x00\x00\x00" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const protos_dir = try std.fs.path.join(allocator, &.{ tmp_root, "prototypes" });
    defer allocator.free(protos_dir);

    var redir = try readPrototypeAsset(allocator, io, protos_dir, "/prototypes/zig-wasm");
    defer redir.deinit(allocator);
    try std.testing.expect(redir == .redirect_location);
    try std.testing.expectEqualStrings("/prototypes/zig-wasm/", redir.redirect_location);

    for ([_][]const u8{
        "/prototypes/zig-wasm/core.wasm",
        "/moonshots/zig-wasm/core.wasm",
        "/protos/zig-wasm/core.wasm",
    }) |p| {
        var res = try readPrototypeAsset(allocator, io, protos_dir, p);
        defer res.deinit(allocator);
        try std.testing.expect(res == .file);
        try std.testing.expectEqualStrings("application/wasm", res.file.content_type);
        try std.testing.expectEqualStrings("\x00asm\x01\x00\x00\x00", res.file.body);
    }

    for ([_][]const u8{
        "/prototypes/../etc/passwd",
        "/prototypes/zig-wasm/../../etc/passwd",
        "/prototypes/zig-wasm/%2e%2e/secret",
        "/prototypes/zig-wasm/%2E%2E%2Fsecret",
        "/prototypes/zig-wasm/foo\\bar",
        "/prototypes/zig-wasm/%00index.html",
    }) |bad| {
        var res = try readPrototypeAsset(allocator, io, protos_dir, bad);
        defer res.deinit(allocator);
        try std.testing.expect(res == .forbidden);
    }
}

test "web_prototypes security headers allow SAMEORIGIN and wasm-unsafe-eval without weakening root" {
    try std.testing.expect(std.mem.indexOf(u8, prototype_security_headers, "X-Frame-Options: SAMEORIGIN") != null);
    try std.testing.expect(std.mem.indexOf(u8, prototype_security_headers, "'wasm-unsafe-eval'") != null);
    try std.testing.expect(std.mem.indexOf(u8, prototype_security_headers, "frame-ancestors 'self'") != null);
    try std.testing.expect(std.mem.indexOf(u8, prototype_security_headers, "unsafe-inline") == null);
}
