const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const control_socket = @import("control_socket.zig");
const places_mod = @import("places.zig");
const store_mod = @import("store.zig");
const stdio_rpc = @import("../stdio_rpc.zig");
const delegation_ui_mod = @import("../tui/delegation_ui.zig");

pub const max_file_bytes: usize = 512 * 1024;
pub const max_list_files_scanned: usize = 5000;
pub const max_list_files_returned: usize = 100;
pub const default_list_files_returned: usize = 60;
pub const max_diff_stdout_bytes: usize = 512 * 1024;
pub const max_untracked_preview_bytes: usize = 16 * 1024;
pub const max_exec_command_bytes: usize = 4096;
pub const max_exec_stdout_bytes: usize = 64 * 1024;
pub const max_exec_stderr_bytes: usize = 32 * 1024;
pub const default_exec_timeout_s: u32 = 15;
pub const max_exec_timeout_s: u32 = 30;

pub const DockResponse = struct {
    status: u16,
    reason: []const u8,
    body: []u8,

    pub fn deinit(self: DockResponse, allocator: Allocator) void {
        allocator.free(self.body);
    }
};

pub const WorkspaceContext = struct {
    roots: [][]u8,
    assistant_dir: ?[]u8,
    home_dir: ?[]u8,

    pub fn deinit(self: WorkspaceContext, allocator: Allocator) void {
        for (self.roots) |r| allocator.free(r);
        if (self.roots.len > 0) allocator.free(self.roots);
        if (self.assistant_dir) |d| allocator.free(d);
        if (self.home_dir) |h| allocator.free(h);
    }
};

pub const ResolvedFile = struct {
    canonical_path: []u8,
    rel_path: []u8,
    root: []u8,

    pub fn deinit(self: ResolvedFile, allocator: Allocator) void {
        allocator.free(self.canonical_path);
        allocator.free(self.rel_path);
        allocator.free(self.root);
    }
};

pub const PathError = error{
    InvalidPath,
    ForbiddenPath,
    FileNotFound,
    NotAFile,
    NoWorkspaceRoot,
    OutOfMemory,
};

fn trimTrailingSlash(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    return std.mem.trimEnd(u8, path, "/");
}

fn canonicalizeDir(allocator: Allocator, io: Io, raw_path: []const u8) error{OutOfMemory}!?[]u8 {
    if (raw_path.len == 0 or !std.fs.path.isAbsolute(raw_path)) return null;
    var dir = std.Io.Dir.openDirAbsolute(io, raw_path, .{}) catch return null;
    defer dir.close(io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &buf) catch return null;
    const trimmed = trimTrailingSlash(buf[0..len]);
    return try allocator.dupe(u8, trimmed);
}

fn isPathWithinRoot(path: []const u8, root: []const u8) bool {
    const clean_root = trimTrailingSlash(root);
    const clean_path = trimTrailingSlash(path);
    if (clean_root.len == 0) return false;
    if (std.mem.eql(u8, clean_path, clean_root)) return true;
    if (clean_path.len > clean_root.len and
        std.mem.startsWith(u8, clean_path, clean_root) and
        clean_path[clean_root.len] == '/')
    {
        return true;
    }
    return false;
}

fn hasTraversalSegment(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    var back_it = std.mem.splitScalar(u8, path, '\\');
    while (back_it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

fn hasControlChars(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

fn isForbiddenRoot(real_root: []const u8, assistant_dir: ?[]const u8, home_dir: ?[]const u8) bool {
    const norm = trimTrailingSlash(real_root);
    if (norm.len == 0 or std.mem.eql(u8, norm, "/")) return true;
    const forbidden_exact = [_][]const u8{
        "/etc",
        "/proc",
        "/sys",
        "/dev",
        "/root",
        "/boot",
        "/usr",
        "/var",
        "/bin",
        "/sbin",
        "/lib",
        "/lib64",
    };
    for (forbidden_exact) |f| {
        if (isPathWithinRoot(norm, f)) return true;
    }
    if (home_dir) |h| {
        const clean_h = trimTrailingSlash(h);
        if (std.mem.eql(u8, norm, clean_h)) return true;
    }
    if (assistant_dir) |a| {
        const clean_a = trimTrailingSlash(a);
        if (std.mem.eql(u8, norm, clean_a)) return true;
        if (isPathWithinRoot(norm, clean_a)) {
            const suffix = norm[clean_a.len..];
            if (!std.mem.startsWith(u8, suffix, "/worktrees/")) return true;
        }
    }
    return false;
}

pub fn isSensitivePath(path: []const u8, assistant_dir: ?[]const u8, home_dir: ?[]const u8) bool {
    const norm = trimTrailingSlash(path);
    if (norm.len == 0) return true;

    const forbidden_prefixes = [_][]const u8{
        "/etc",
        "/proc",
        "/sys",
        "/dev",
        "/boot",
        "/root",
    };
    for (forbidden_prefixes) |prefix| {
        if (isPathWithinRoot(norm, prefix)) return true;
    }

    const forbidden_segments = [_][]const u8{
        ".ssh",
        ".gnupg",
        ".aws",
        ".kube",
        ".docker",
    };
    var seg_it = std.mem.splitScalar(u8, norm, '/');
    while (seg_it.next()) |seg| {
        for (forbidden_segments) |bad| {
            if (std.mem.eql(u8, seg, bad)) return true;
        }
    }

    const base = std.fs.path.basename(norm);
    const forbidden_basenames = [_][]const u8{
        "web.token",
        "daemon.json",
        "control.sock",
        "assistant.db",
        "assistant.db-wal",
        "assistant.db-shm",
        "shadow",
        "gshadow",
        "master.passwd",
        "id_rsa",
        "id_ed25519",
        "id_ecdsa",
        "id_dsa",
        "authorized_keys",
        "known_hosts",
        ".netrc",
        ".npmrc",
        ".pypirc",
    };
    for (forbidden_basenames) |bad| {
        if (std.mem.eql(u8, base, bad)) return true;
    }

    if (assistant_dir) |a| {
        const clean_a = trimTrailingSlash(a);
        if (isPathWithinRoot(norm, clean_a)) {
            if (norm.len == clean_a.len) return true;
            const suffix = norm[clean_a.len..];
            if (!std.mem.startsWith(u8, suffix, "/worktrees/")) return true;
        }
    }

    if (home_dir) |h| {
        const clean_h = trimTrailingSlash(h);
        if (isPathWithinRoot(norm, clean_h) and norm.len > clean_h.len) {
            const rel = norm[clean_h.len + 1 ..];
            if (std.mem.startsWith(u8, rel, ".simplex/")) {
                if (!std.mem.startsWith(u8, rel, ".simplex/assistant/worktrees/")) return true;
            } else if (std.mem.eql(u8, rel, ".simplex")) {
                return true;
            }
        }
    }

    return false;
}

fn appendUniqueRoot(
    allocator: Allocator,
    io: Io,
    list: *std.ArrayList([]u8),
    raw_path: []const u8,
    assistant_dir: ?[]const u8,
    home_dir: ?[]const u8,
) error{OutOfMemory}!void {
    const canonical = (try canonicalizeDir(allocator, io, raw_path)) orelse return;
    errdefer allocator.free(canonical);
    if (isForbiddenRoot(canonical, assistant_dir, home_dir)) {
        allocator.free(canonical);
        return;
    }
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, canonical)) {
            allocator.free(canonical);
            return;
        }
    }
    try list.ensureUnusedCapacity(allocator, 1);
    list.appendAssumeCapacity(canonical);
}

pub fn collectWorkspaceContext(
    allocator: Allocator,
    io: Io,
    control: *control_socket.Server,
    extra_roots: []const []const u8,
) error{OutOfMemory}!WorkspaceContext {
    const runner = control.runner;
    const raw_home = if (runner.opts.environ_map) |env| env.get("HOME") else null;
    const home_dir = if (raw_home) |h| try canonicalizeDir(allocator, io, h) else null;
    errdefer if (home_dir) |h| allocator.free(h);

    const assistant_dir = if (std.fs.path.dirname(control.abs_path)) |dir_raw|
        (try canonicalizeDir(allocator, io, dir_raw)) orelse try allocator.dupe(u8, trimTrailingSlash(dir_raw))
    else
        null;
    errdefer if (assistant_dir) |a| allocator.free(a);

    var roots: std.ArrayList([]u8) = .empty;
    errdefer {
        for (roots.items) |r| allocator.free(r);
        roots.deinit(allocator);
    }

    for (extra_roots) |root| {
        try appendUniqueRoot(allocator, io, &roots, root, assistant_dir, home_dir);
    }

    if (runner.opts.default_cwd) |cwd| {
        try appendUniqueRoot(allocator, io, &roots, cwd, assistant_dir, home_dir);
    }

    if (runner.store.workProjection()) |proj_val| {
        var proj = proj_val;
        defer proj.deinit();

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const active_roots = delegation_ui_mod.buildProjectRoots(aa, proj) catch &.{};
        var catalog = try places_mod.discover(aa, io, .{
            .assistant_dir = assistant_dir,
            .extra_project_roots = active_roots,
            .launch_cwd = runner.opts.default_cwd,
            .home_dir = home_dir,
        });
        defer catalog.deinit(aa);

        for (catalog.places) |place| {
            try appendUniqueRoot(allocator, io, &roots, place.path, assistant_dir, home_dir);
        }
        for (proj.entries) |entry| {
            if (entry.target_root.len > 0) {
                try appendUniqueRoot(allocator, io, &roots, entry.target_root, assistant_dir, home_dir);
            }
        }
    } else |_| {}

    if (roots.items.len == 0) {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().realPath(io, &cwd_buf)) |len| {
            try appendUniqueRoot(allocator, io, &roots, cwd_buf[0..len], assistant_dir, home_dir);
        } else |_| {}
    }

    return .{
        .roots = try roots.toOwnedSlice(allocator),
        .assistant_dir = assistant_dir,
        .home_dir = home_dir,
    };
}

fn selectBaseRoot(ctx: *const WorkspaceContext, root_hint: ?[]const u8) PathError![]const u8 {
    if (ctx.roots.len == 0) return error.NoWorkspaceRoot;
    if (root_hint) |raw_hint| {
        const trimmed = trimTrailingSlash(std.mem.trim(u8, raw_hint, " \t\r\n"));
        if (trimmed.len > 0) {
            if (hasControlChars(trimmed) or hasTraversalSegment(trimmed)) return error.ForbiddenPath;
            for (ctx.roots) |r| {
                if (std.mem.eql(u8, r, trimmed)) return r;
            }
            return error.ForbiddenPath;
        }
    }
    return ctx.roots[0];
}

fn findContainingRoot(canonical: []const u8, roots: []const []u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (roots) |root| {
        if (isPathWithinRoot(canonical, root)) {
            if (best == null or root.len > best.?.len) {
                best = root;
            }
        }
    }
    return best;
}

pub fn resolveAuthorizedFilePath(
    allocator: Allocator,
    io: Io,
    ctx: *const WorkspaceContext,
    raw_input: []const u8,
    root_hint: ?[]const u8,
) PathError!ResolvedFile {
    var raw = std.mem.trim(u8, raw_input, " \t\r\n");
    if (raw.len == 0) return error.InvalidPath;
    if (hasControlChars(raw)) return error.InvalidPath;
    if (std.mem.startsWith(u8, raw, "file://localhost/")) {
        raw = raw["file://localhost".len..];
    } else if (std.mem.startsWith(u8, raw, "file://")) {
        raw = raw["file://".len..];
    }
    if (std.mem.indexOfScalar(u8, raw, '#')) |hash_idx| {
        raw = raw[0..hash_idx];
    }
    if (raw.len == 0) return error.InvalidPath;
    if (hasTraversalSegment(raw)) return error.ForbiddenPath;
    if (isSensitivePath(raw, ctx.assistant_dir, ctx.home_dir)) return error.ForbiddenPath;
    if (ctx.roots.len == 0) return error.NoWorkspaceRoot;

    const candidate = if (std.fs.path.isAbsolute(raw)) blk: {
        if (findContainingRoot(raw, ctx.roots) == null) return error.ForbiddenPath;
        break :blk try allocator.dupe(u8, raw);
    } else blk: {
        const base = try selectBaseRoot(ctx, root_hint);
        break :blk try std.fs.path.join(allocator, &.{ base, raw });
    };
    defer allocator.free(candidate);

    if (isSensitivePath(candidate, ctx.assistant_dir, ctx.home_dir)) return error.ForbiddenPath;

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = std.Io.Dir.cwd().realPathFile(io, candidate, &real_buf) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.AccessDenied => return error.ForbiddenPath,
        else => return error.InvalidPath,
    };
    const canonical = real_buf[0..real_len];

    const matched_root = findContainingRoot(canonical, ctx.roots) orelse return error.ForbiddenPath;
    if (isSensitivePath(canonical, ctx.assistant_dir, ctx.home_dir)) return error.ForbiddenPath;

    const rel_slice = if (canonical.len > matched_root.len and canonical[matched_root.len] == '/')
        canonical[matched_root.len + 1 ..]
    else
        std.fs.path.basename(canonical);

    const owned_canonical = try allocator.dupe(u8, canonical);
    errdefer allocator.free(owned_canonical);
    const owned_rel = try allocator.dupe(u8, rel_slice);
    errdefer allocator.free(owned_rel);
    const owned_root = try allocator.dupe(u8, matched_root);
    errdefer allocator.free(owned_root);

    return .{
        .canonical_path = owned_canonical,
        .rel_path = owned_rel,
        .root = owned_root,
    };
}

pub fn resolveAuthorizedDirPath(
    allocator: Allocator,
    io: Io,
    ctx: *const WorkspaceContext,
    raw_dir: ?[]const u8,
) PathError![]u8 {
    if (ctx.roots.len == 0) return error.NoWorkspaceRoot;
    const raw_opt = if (raw_dir) |d| std.mem.trim(u8, d, " \t\r\n") else "";
    if (raw_opt.len == 0) return try allocator.dupe(u8, ctx.roots[0]);

    if (hasControlChars(raw_opt)) return error.InvalidPath;
    if (hasTraversalSegment(raw_opt)) return error.ForbiddenPath;
    if (isSensitivePath(raw_opt, ctx.assistant_dir, ctx.home_dir)) return error.ForbiddenPath;

    const candidate = if (std.fs.path.isAbsolute(raw_opt)) blk: {
        if (findContainingRoot(raw_opt, ctx.roots) == null) return error.ForbiddenPath;
        break :blk try allocator.dupe(u8, raw_opt);
    } else blk: {
        break :blk try std.fs.path.join(allocator, &.{ ctx.roots[0], raw_opt });
    };
    defer allocator.free(candidate);

    const canonical = (try canonicalizeDir(allocator, io, candidate)) orelse return error.FileNotFound;
    errdefer allocator.free(canonical);

    if (findContainingRoot(canonical, ctx.roots) == null) return error.ForbiddenPath;
    if (isSensitivePath(canonical, ctx.assistant_dir, ctx.home_dir)) return error.ForbiddenPath;
    return canonical;
}

pub fn inferLanguage(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".zig")) return "zig";
    if (std.ascii.eqlIgnoreCase(ext, ".js") or std.ascii.eqlIgnoreCase(ext, ".mjs") or std.ascii.eqlIgnoreCase(ext, ".cjs")) return "javascript";
    if (std.ascii.eqlIgnoreCase(ext, ".ts") or std.ascii.eqlIgnoreCase(ext, ".tsx")) return "typescript";
    if (std.ascii.eqlIgnoreCase(ext, ".json") or std.ascii.eqlIgnoreCase(ext, ".zon")) return "json";
    if (std.ascii.eqlIgnoreCase(ext, ".css")) return "css";
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) return "html";
    if (std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown")) return "markdown";
    if (std.ascii.eqlIgnoreCase(ext, ".py")) return "python";
    if (std.ascii.eqlIgnoreCase(ext, ".rs")) return "rust";
    if (std.ascii.eqlIgnoreCase(ext, ".go")) return "go";
    if (std.ascii.eqlIgnoreCase(ext, ".sh") or std.ascii.eqlIgnoreCase(ext, ".bash") or std.ascii.eqlIgnoreCase(ext, ".zsh")) return "shell";
    if (std.ascii.eqlIgnoreCase(ext, ".c") or std.ascii.eqlIgnoreCase(ext, ".h")) return "c";
    if (std.ascii.eqlIgnoreCase(ext, ".cpp") or std.ascii.eqlIgnoreCase(ext, ".cc") or std.ascii.eqlIgnoreCase(ext, ".hpp")) return "cpp";
    if (std.ascii.eqlIgnoreCase(ext, ".yaml") or std.ascii.eqlIgnoreCase(ext, ".yml")) return "yaml";
    if (std.ascii.eqlIgnoreCase(ext, ".toml")) return "toml";
    if (std.ascii.eqlIgnoreCase(ext, ".sql")) return "sql";
    return "text";
}

fn isBinaryContent(bytes: []const u8) bool {
    const probe_len = @min(bytes.len, 8192);
    return std.mem.indexOfScalar(u8, bytes[0..probe_len], 0) != null;
}

fn countLines(content: []const u8) usize {
    if (content.len == 0) return 0;
    var lines: usize = 1;
    for (content, 0..) |c, i| {
        if (c == '\n' and i + 1 < content.len) lines += 1;
    }
    return lines;
}

fn jsonErrorResponse(allocator: Allocator, status: u16, reason: []const u8, code: []const u8, message: []const u8) error{OutOfMemory}!DockResponse {
    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = false,
        .@"error" = code,
        .message = message,
    });
    return .{
        .status = status,
        .reason = reason,
        .body = body,
    };
}

pub fn handleGetFile(
    allocator: Allocator,
    io: Io,
    ctx: *const WorkspaceContext,
    raw_path_opt: ?[]const u8,
    root_hint: ?[]const u8,
) error{OutOfMemory}!DockResponse {
    const raw_path = raw_path_opt orelse {
        return jsonErrorResponse(allocator, 400, "Bad Request", "missing_path", "Query parameter 'path' is required.");
    };

    const resolved = resolveAuthorizedFilePath(allocator, io, ctx, raw_path, root_hint) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return jsonErrorResponse(allocator, 400, "Bad Request", "invalid_path", "Invalid file path."),
        error.ForbiddenPath => return jsonErrorResponse(allocator, 403, "Forbidden", "forbidden_path", "Path is outside authorized workspace roots or blocked."),
        error.NoWorkspaceRoot => return jsonErrorResponse(allocator, 403, "Forbidden", "no_workspace_root", "No authorized workspace root is available."),
        error.FileNotFound => return jsonErrorResponse(allocator, 404, "Not Found", "not_found", "File not found."),
        error.NotAFile => return jsonErrorResponse(allocator, 400, "Bad Request", "not_a_file", "Path is not a regular file."),
    };
    defer resolved.deinit(allocator);

    const file = std.Io.Dir.openFileAbsolute(io, resolved.canonical_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return jsonErrorResponse(allocator, 404, "Not Found", "not_found", "File not found."),
        error.IsDir => return jsonErrorResponse(allocator, 400, "Bad Request", "not_a_file", "Path is a directory."),
        error.AccessDenied => return jsonErrorResponse(allocator, 403, "Forbidden", "forbidden_path", "Access denied."),
        else => return jsonErrorResponse(allocator, 500, "Internal Server Error", "read_failed", "Unable to open file."),
    };
    defer file.close(io);

    const stat = file.stat(io) catch {
        return jsonErrorResponse(allocator, 500, "Internal Server Error", "stat_failed", "Unable to inspect file.");
    };
    if (stat.kind != .file) {
        return jsonErrorResponse(allocator, 400, "Bad Request", "not_a_file", "Path is not a regular file.");
    }

    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var truncated = false;
    const raw_bytes = reader.interface.allocRemaining(allocator, .limited(max_file_bytes + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => blk: {
            truncated = true;
            var limited_file = std.Io.Dir.openFileAbsolute(io, resolved.canonical_path, .{}) catch {
                return jsonErrorResponse(allocator, 500, "Internal Server Error", "read_failed", "Unable to read file.");
            };
            defer limited_file.close(io);
            const buf = try allocator.alloc(u8, max_file_bytes);
            errdefer allocator.free(buf);
            var total_read: usize = 0;
            while (total_read < buf.len) {
                const n = limited_file.readStreaming(io, &.{buf[total_read..]}) catch break;
                if (n == 0) break;
                total_read += n;
            }
            const shrunk = try allocator.realloc(buf, total_read);
            break :blk shrunk;
        },
        else => return jsonErrorResponse(allocator, 500, "Internal Server Error", "read_failed", "Unable to read file."),
    };
    defer allocator.free(raw_bytes);

    var slice = raw_bytes;
    if (slice.len > max_file_bytes) {
        slice = slice[0..max_file_bytes];
        truncated = true;
    }

    const binary = isBinaryContent(slice);
    const content = if (binary) "" else slice;
    const total_lines = if (binary) 0 else countLines(content);

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .path = resolved.canonical_path,
        .rel_path = resolved.rel_path,
        .root = resolved.root,
        .language = inferLanguage(resolved.rel_path),
        .binary = binary,
        .size_bytes = stat.size,
        .truncated = truncated,
        .total_lines = total_lines,
        .content = content,
    });
    return .{ .status = 200, .reason = "OK", .body = body };
}

fn shouldSkipWalkDir(name: []const u8) bool {
    const skipped = [_][]const u8{
        ".git",
        ".zig-cache",
        "zig-out",
        "node_modules",
        "target",
        "dist",
        "build",
        ".next",
        ".nuxt",
        ".venv",
        "__pycache__",
        ".ssh",
        ".gnupg",
        ".aws",
        ".kube",
        ".docker",
    };
    for (skipped) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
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

fn fuzzyScorePath(rel_path: []const u8, query: []const u8) ?i32 {
    if (query.len == 0) return 0;
    const base = std.fs.path.basename(rel_path);
    if (std.ascii.eqlIgnoreCase(base, query)) return 10000;
    if (std.ascii.startsWithIgnoreCase(base, query)) return 8000 - @as(i32, @intCast(@min(rel_path.len, 2000)));
    if (containsIgnoreCase(base, query)) return 6000 - @as(i32, @intCast(@min(rel_path.len, 2000)));
    if (containsIgnoreCase(rel_path, query)) return 4000 - @as(i32, @intCast(@min(rel_path.len, 2000)));

    var qi: usize = 0;
    var score: i32 = 1000;
    var consecutive: i32 = 0;
    for (rel_path, 0..) |ch, idx| {
        if (qi < query.len and std.ascii.toLower(ch) == std.ascii.toLower(query[qi])) {
            qi += 1;
            consecutive += 1;
            score += 20 + consecutive * 15;
            if (idx == 0 or rel_path[idx - 1] == '/' or rel_path[idx - 1] == '_' or rel_path[idx - 1] == '-' or rel_path[idx - 1] == '.') {
                score += 30;
            }
        } else {
            consecutive = 0;
        }
    }
    if (qi < query.len) return null;
    return score - @as(i32, @intCast(@min(rel_path.len, 800)));
}

const ScoredFile = struct {
    path: []u8,
    rel_path: []u8,
    language: []const u8,
    score: i32,

    fn deinit(self: ScoredFile, allocator: Allocator) void {
        allocator.free(self.path);
        allocator.free(self.rel_path);
    }
};

const FileListItem = struct {
    path: []const u8,
    rel_path: []const u8,
    language: []const u8,
};

pub fn handleListFiles(
    allocator: Allocator,
    io: Io,
    ctx: *const WorkspaceContext,
    query_opt: ?[]const u8,
    root_hint: ?[]const u8,
    limit_opt: ?usize,
) error{OutOfMemory}!DockResponse {
    const root = resolveAuthorizedDirPath(allocator, io, ctx, root_hint) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoWorkspaceRoot => return jsonErrorResponse(allocator, 403, "Forbidden", "no_workspace_root", "No authorized workspace root is available."),
        error.ForbiddenPath => return jsonErrorResponse(allocator, 403, "Forbidden", "forbidden_path", "Workspace root is not authorized."),
        error.FileNotFound => return jsonErrorResponse(allocator, 404, "Not Found", "not_found", "Workspace root not found."),
        else => return jsonErrorResponse(allocator, 400, "Bad Request", "invalid_path", "Invalid workspace root."),
    };
    defer allocator.free(root);

    const query = if (query_opt) |q| std.mem.trim(u8, q, " \t\r\n") else "";
    const limit = @min(limit_opt orelse default_list_files_returned, max_list_files_returned);

    var dir = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch {
        return jsonErrorResponse(allocator, 500, "Internal Server Error", "list_failed", "Unable to open workspace directory.");
    };
    defer dir.close(io);

    var walker = dir.walk(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer walker.deinit();

    var matches: std.ArrayList(ScoredFile) = .empty;
    defer {
        for (matches.items) |m| m.deinit(allocator);
        matches.deinit(allocator);
    }

    var scanned: usize = 0;
    while (walker.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            if (shouldSkipWalkDir(entry.basename)) {
                walker.leave(io);
            }
            continue;
        }
        if (entry.kind != .file) continue;
        scanned += 1;
        if (scanned > max_list_files_scanned) break;

        const score = fuzzyScorePath(entry.path, query) orelse continue;
        const abs_path = try std.fs.path.join(allocator, &.{ root, entry.path });
        errdefer allocator.free(abs_path);
        if (isSensitivePath(abs_path, ctx.assistant_dir, ctx.home_dir)) {
            allocator.free(abs_path);
            continue;
        }
        const rel_dup = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(rel_dup);

        try matches.ensureUnusedCapacity(allocator, 1);
        matches.appendAssumeCapacity(.{
            .path = abs_path,
            .rel_path = rel_dup,
            .language = inferLanguage(entry.path),
            .score = score,
        });
    }

    std.mem.sort(ScoredFile, matches.items, {}, struct {
        fn lessThan(_: void, a: ScoredFile, b: ScoredFile) bool {
            if (a.score != b.score) return a.score > b.score;
            return std.mem.order(u8, a.rel_path, b.rel_path) == .lt;
        }
    }.lessThan);

    const out_count = @min(matches.items.len, limit);
    const out_items = try allocator.alloc(FileListItem, out_count);
    defer allocator.free(out_items);
    for (matches.items[0..out_count], 0..) |m, idx| {
        out_items[idx] = .{
            .path = m.path,
            .rel_path = m.rel_path,
            .language = m.language,
        };
    }

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .root = root,
        .roots = ctx.roots,
        .query = query,
        .files = out_items,
    });
    return .{ .status = 200, .reason = "OK", .body = body };
}

const DiffFileEntry = struct {
    rel_path: []u8,
    path: []u8,
    status: []u8,
    additions: usize,
    deletions: usize,
    binary: bool,
    patch: []u8,

    fn deinit(self: DiffFileEntry, allocator: Allocator) void {
        allocator.free(self.rel_path);
        allocator.free(self.path);
        allocator.free(self.status);
        allocator.free(self.patch);
    }
};

const DiffFileJson = struct {
    rel_path: []const u8,
    path: []const u8,
    status: []const u8,
    additions: usize,
    deletions: usize,
    binary: bool,
    patch: []const u8,
};

fn gitOptions(
    cwd_path: []const u8,
    argv: []const []const u8,
    stdout_limit: usize,
) std.process.RunOptions {
    return .{
        .argv = argv,
        .cwd = .{ .path = cwd_path },
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    };
}

fn runGitBounded(
    allocator: Allocator,
    io: Io,
    cwd_path: []const u8,
    argv: []const []const u8,
    stdout_limit: usize,
) error{OutOfMemory}!?std.process.RunResult {
    return std.process.run(allocator, io, gitOptions(cwd_path, argv, stdout_limit)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn countPatchStats(patch: []const u8) struct { additions: usize, deletions: usize, binary: bool } {
    var adds: usize = 0;
    var dels: usize = 0;
    var binary = false;
    var it = std.mem.splitScalar(u8, patch, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "Binary files ") or std.mem.eql(u8, line, "GIT binary patch")) {
            binary = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "+++") or std.mem.startsWith(u8, line, "---")) continue;
        if (line.len > 0 and line[0] == '+') adds += 1 else if (line.len > 0 and line[0] == '-') dels += 1;
    }
    return .{ .additions = adds, .deletions = dels, .binary = binary };
}

fn parseDiffHeaderRelPath(diff_header: []const u8) ?[]const u8 {
    const marker = " b/";
    const idx = std.mem.lastIndexOf(u8, diff_header, marker) orelse return null;
    const raw = std.mem.trimEnd(u8, diff_header[idx + marker.len ..], "\r\n");
    if (raw.len == 0) return null;
    if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') {
        return raw[1 .. raw.len - 1];
    }
    return raw;
}

fn findDiffEntryIndex(list: []const DiffFileEntry, rel_path: []const u8) ?usize {
    for (list, 0..) |item, idx| {
        if (std.mem.eql(u8, item.rel_path, rel_path)) return idx;
    }
    return null;
}

fn parseStatusPorcelain(
    allocator: Allocator,
    root: []const u8,
    porcelain: []const u8,
    ctx: *const WorkspaceContext,
    entries: *std.ArrayList(DiffFileEntry),
) error{OutOfMemory}!bool {
    var complete = true;
    var lines = std.mem.splitScalar(u8, porcelain, '\n');
    while (lines.next()) |raw_line| {
        if (raw_line.len == 0 and lines.peek() == null) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len < 4 or line[2] != ' ' or lines.peek() == null) {
            complete = false;
            continue;
        }
        const x = line[0];
        const y = line[1];
        var rel = std.mem.trim(u8, line[3..], " ");
        if (std.mem.indexOf(u8, rel, " -> ")) |arrow| {
            rel = rel[arrow + 4 ..];
        }
        if (rel.len >= 2 and rel[0] == '"' and rel[rel.len - 1] == '"') {
            rel = rel[1 .. rel.len - 1];
        }
        if (rel.len == 0 or hasTraversalSegment(rel)) {
            complete = false;
            continue;
        }

        const abs_path = try std.fs.path.join(allocator, &.{ root, rel });
        errdefer allocator.free(abs_path);
        if (isSensitivePath(abs_path, ctx.assistant_dir, ctx.home_dir)) {
            allocator.free(abs_path);
            complete = false;
            continue;
        }

        const status_code: []const u8 = if (x == '?' and y == '?')
            "?"
        else if (x == 'A' or y == 'A')
            "A"
        else if (x == 'D' or y == 'D')
            "D"
        else if (x == 'R' or y == 'R')
            "R"
        else
            "M";

        if (findDiffEntryIndex(entries.items, rel) != null) {
            allocator.free(abs_path);
            continue;
        }

        const rel_dup = try allocator.dupe(u8, rel);
        errdefer allocator.free(rel_dup);
        const status_dup = try allocator.dupe(u8, status_code);
        errdefer allocator.free(status_dup);
        const empty_patch = try allocator.dupe(u8, "");
        errdefer allocator.free(empty_patch);

        try entries.ensureUnusedCapacity(allocator, 1);
        entries.appendAssumeCapacity(.{
            .rel_path = rel_dup,
            .path = abs_path,
            .status = status_dup,
            .additions = 0,
            .deletions = 0,
            .binary = false,
            .patch = empty_patch,
        });
    }
    return complete;
}

fn attachUnifiedDiff(
    allocator: Allocator,
    root: []const u8,
    raw_diff: []const u8,
    ctx: *const WorkspaceContext,
    entries: *std.ArrayList(DiffFileEntry),
) error{OutOfMemory}!void {
    if (raw_diff.len == 0) return;
    var start: usize = 0;
    while (start < raw_diff.len) {
        const next_idx = blk: {
            if (std.mem.indexOfPos(u8, raw_diff, start + 1, "\ndiff --git ")) |pos| {
                break :blk pos + 1;
            }
            break :blk raw_diff.len;
        };
        const chunk = raw_diff[start..next_idx];
        start = next_idx;
        if (!std.mem.startsWith(u8, chunk, "diff --git ")) continue;

        const first_nl = std.mem.indexOfScalar(u8, chunk, '\n') orelse chunk.len;
        const rel = parseDiffHeaderRelPath(chunk[0..first_nl]) orelse continue;
        if (hasTraversalSegment(rel)) continue;

        const abs_path = try std.fs.path.join(allocator, &.{ root, rel });
        defer allocator.free(abs_path);
        if (isSensitivePath(abs_path, ctx.assistant_dir, ctx.home_dir)) continue;

        const stats = countPatchStats(chunk);
        if (findDiffEntryIndex(entries.items, rel)) |existing_idx| {
            const patch_dup = try allocator.dupe(u8, chunk);
            allocator.free(entries.items[existing_idx].patch);
            entries.items[existing_idx].patch = patch_dup;
            entries.items[existing_idx].additions = stats.additions;
            entries.items[existing_idx].deletions = stats.deletions;
            entries.items[existing_idx].binary = stats.binary;
        } else {
            const rel_dup = try allocator.dupe(u8, rel);
            errdefer allocator.free(rel_dup);
            const abs_dup = try allocator.dupe(u8, abs_path);
            errdefer allocator.free(abs_dup);
            const status_dup = try allocator.dupe(u8, "M");
            errdefer allocator.free(status_dup);
            const patch_dup = try allocator.dupe(u8, chunk);
            errdefer allocator.free(patch_dup);

            try entries.ensureUnusedCapacity(allocator, 1);
            entries.appendAssumeCapacity(.{
                .rel_path = rel_dup,
                .path = abs_dup,
                .status = status_dup,
                .additions = stats.additions,
                .deletions = stats.deletions,
                .binary = stats.binary,
                .patch = patch_dup,
            });
        }
    }
}

fn synthesizeUntrackedPatch(allocator: Allocator, io: Io, entry: *DiffFileEntry) error{OutOfMemory}!void {
    if (!std.mem.eql(u8, entry.status, "?") or entry.patch.len > 0) return;
    const file = std.Io.Dir.openFileAbsolute(io, entry.path, .{}) catch return;
    defer file.close(io);
    const st = file.stat(io) catch return;
    if (st.kind != .file) return;

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    const bytes = reader.interface.allocRemaining(allocator, .limited(max_untracked_preview_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer allocator.free(bytes);

    if (isBinaryContent(bytes)) {
        entry.binary = true;
        return;
    }

    const line_count = countLines(bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "--- /dev/null\n+++ b/{s}\n@@ -0,0 +1,{d} @@\n", .{ entry.rel_path, line_count });

    var adds: usize = 0;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        if (adds == line_count and line.len == 0) break;
        try out.append(allocator, '+');
        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
        adds += 1;
    }

    const patch = try out.toOwnedSlice(allocator);
    allocator.free(entry.patch);
    entry.patch = patch;
    entry.additions = adds;
}

pub fn handleGetDiff(
    allocator: Allocator,
    io: Io,
    ctx: *const WorkspaceContext,
    root_hint: ?[]const u8,
) error{OutOfMemory}!DockResponse {
    const root = resolveAuthorizedDirPath(allocator, io, ctx, root_hint) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoWorkspaceRoot => return jsonErrorResponse(allocator, 403, "Forbidden", "no_workspace_root", "No authorized workspace root is available."),
        error.ForbiddenPath => return jsonErrorResponse(allocator, 403, "Forbidden", "forbidden_path", "Workspace root is not authorized."),
        error.FileNotFound => return jsonErrorResponse(allocator, 404, "Not Found", "not_found", "Workspace root not found."),
        else => return jsonErrorResponse(allocator, 400, "Bad Request", "invalid_path", "Invalid workspace root."),
    };
    defer allocator.free(root);

    const check_res = try runGitBounded(allocator, io, root, &.{ "git", "rev-parse", "--is-inside-work-tree" }, 1024);
    const is_git = blk: {
        const res = check_res orelse return jsonErrorResponse(allocator, 503, "Service Unavailable", "git_unavailable", "Unable to check the Git repository.");
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        if (res.term != .exited or res.term.exited != 0) break :blk false;
        break :blk std.mem.eql(u8, std.mem.trim(u8, res.stdout, " \t\r\n"), "true");
    };

    if (!is_git) {
        const empty_files: []const DiffFileJson = &.{};
        const body = try stdio_rpc.encodeJson(allocator, .{
            .ok = true,
            .root = root,
            .roots = ctx.roots,
            .is_git_repo = false,
            .branch = "",
            .status_complete = false,
            .clean = false,
            .total_additions = @as(usize, 0),
            .total_deletions = @as(usize, 0),
            .files = empty_files,
        });
        return .{ .status = 200, .reason = "OK", .body = body };
    }

    var branch_owned: []u8 = try allocator.dupe(u8, "");
    defer allocator.free(branch_owned);
    if (try runGitBounded(allocator, io, root, &.{ "git", "rev-parse", "--abbrev-ref", "HEAD" }, 1024)) |br_res| {
        defer allocator.free(br_res.stdout);
        defer allocator.free(br_res.stderr);
        if (br_res.term == .exited and br_res.term.exited == 0) {
            const trimmed = std.mem.trim(u8, br_res.stdout, " \t\r\n");
            const next_branch = try allocator.dupe(u8, trimmed);
            allocator.free(branch_owned);
            branch_owned = next_branch;
        }
    }

    const options = gitOptions(root, &.{ "git", "status", "--porcelain=v1", "-uall" }, 128 * 1024);
    return repoDiff(allocator, io, ctx, root, branch_owned, std.process.run(allocator, io, options));
}

fn repoDiff(
    allocator: Allocator,
    io: Io,
    ctx: *const WorkspaceContext,
    root: []const u8,
    branch: []const u8,
    status: std.process.RunError!std.process.RunResult,
) error{OutOfMemory}!DockResponse {
    var entries: std.ArrayList(DiffFileEntry) = .empty;
    defer {
        for (entries.items) |item| item.deinit(allocator);
        entries.deinit(allocator);
    }

    const status_error: ?[]const u8 = if (status) |st_res| blk: {
        defer allocator.free(st_res.stdout);
        defer allocator.free(st_res.stderr);
        const complete = try parseStatusPorcelain(allocator, root, st_res.stdout, ctx, &entries);
        if (st_res.term != .exited or st_res.term.exited != 0) break :blk "failed";
        if (!complete or st_res.stderr.len != 0) break :blk "incomplete";
        break :blk null;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => "output_limit",
        error.Timeout => "timeout",
        else => "failed",
    };

    const diff_argv = [_][]const u8{ "git", "diff", "--no-color", "--unified=3", "--src-prefix=a/", "--dst-prefix=b/" };
    var got_head_diff = false;
    if (try runGitBounded(allocator, io, root, &(diff_argv ++ .{"HEAD"}), max_diff_stdout_bytes)) |diff_res| {
        defer allocator.free(diff_res.stdout);
        defer allocator.free(diff_res.stderr);
        if (diff_res.term == .exited and diff_res.term.exited == 0) {
            got_head_diff = true;
            try attachUnifiedDiff(allocator, root, diff_res.stdout, ctx, &entries);
        }
    }
    if (!got_head_diff) {
        if (try runGitBounded(allocator, io, root, &(diff_argv ++ .{"--cached"}), max_diff_stdout_bytes)) |cached_res| {
            defer allocator.free(cached_res.stdout);
            defer allocator.free(cached_res.stderr);
            if (cached_res.term == .exited and cached_res.term.exited == 0) {
                try attachUnifiedDiff(allocator, root, cached_res.stdout, ctx, &entries);
            }
        }
        if (try runGitBounded(allocator, io, root, &diff_argv, max_diff_stdout_bytes)) |wd_res| {
            defer allocator.free(wd_res.stdout);
            defer allocator.free(wd_res.stderr);
            if (wd_res.term == .exited and wd_res.term.exited == 0) {
                try attachUnifiedDiff(allocator, root, wd_res.stdout, ctx, &entries);
            }
        }
    }

    var total_additions: usize = 0;
    var total_deletions: usize = 0;
    for (entries.items) |*entry| {
        try synthesizeUntrackedPatch(allocator, io, entry);
        total_additions += entry.additions;
        total_deletions += entry.deletions;
    }

    const out_files = try allocator.alloc(DiffFileJson, entries.items.len);
    defer allocator.free(out_files);
    for (entries.items, 0..) |item, idx| {
        out_files[idx] = .{
            .rel_path = item.rel_path,
            .path = item.path,
            .status = item.status,
            .additions = item.additions,
            .deletions = item.deletions,
            .binary = item.binary,
            .patch = item.patch,
        };
    }

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .root = root,
        .roots = ctx.roots,
        .is_git_repo = true,
        .branch = branch,
        .status_complete = status_error == null,
        .status_error = status_error,
        .clean = status_error == null and entries.items.len == 0,
        .total_additions = if (status_error == null) total_additions else null,
        .total_deletions = if (status_error == null) total_deletions else null,
        .files = out_files,
    });
    return .{ .status = 200, .reason = "OK", .body = body };
}

test "dock diff distinguishes unavailable status, recovered changes, clean and non-worktree" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var roots = [_][]u8{root};
    const ctx = WorkspaceContext{ .roots = &roots, .assistant_dir = null, .home_dir = null };
    const init = try std.process.run(allocator, io, .{ .argv = &.{ "git", "init", "-b", "main" }, .cwd = .{ .path = root } });
    defer allocator.free(init.stdout);
    defer allocator.free(init.stderr);
    try std.testing.expect(init.term == .exited and init.term.exited == 0);

    const check = struct {
        fn response(resp: DockResponse, is_repo: bool, status_error: ?[]const u8, files: usize) !void {
            const a = std.testing.allocator;
            defer resp.deinit(a);
            try std.testing.expectEqual(200, resp.status);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, resp.body, .{});
            defer parsed.deinit();
            const data = parsed.value.object;
            try std.testing.expectEqual(is_repo, data.get("is_git_repo").?.bool);
            try std.testing.expectEqual(is_repo and status_error == null and files == 0, data.get("clean").?.bool);
            try std.testing.expectEqual(is_repo and status_error == null, data.get("status_complete").?.bool);
            try std.testing.expectEqual(files, data.get("files").?.array.items.len);
            if (status_error) |reason| {
                try std.testing.expectEqualStrings(reason, data.get("status_error").?.string);
                try std.testing.expect(!data.contains("total_additions"));
                try std.testing.expect(!data.contains("total_deletions"));
            }
        }
    }.response;

    try check(try handleGetDiff(allocator, io, &ctx, ".git"), false, null, 0);
    try tmp.dir.createDirPath(io, "incoming");
    const suffix: [220]u8 = @splat('x');
    for (0..600) |i| {
        var path_buf: [256]u8 = undefined;
        const name = try std.fmt.bufPrint(&path_buf, "incoming/{d}-{s}", .{ i, &suffix });
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    try check(try handleGetDiff(allocator, io, &ctx, null), true, "output_limit", 0);
    try tmp.dir.deleteTree(io, "incoming");
    try check(try handleGetDiff(allocator, io, &ctx, null), true, null, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "web.token", .data = "" });
    try check(try handleGetDiff(allocator, io, &ctx, null), true, "incomplete", 0);
    try tmp.dir.deleteFile(io, "web.token");

    try tmp.dir.writeFile(io, .{ .sub_path = "notes.md", .data = "Hello\n" });
    const add = try std.process.run(allocator, io, .{ .argv = &.{ "git", "add", "notes.md" }, .cwd = .{ .path = root } });
    defer allocator.free(add.stdout);
    defer allocator.free(add.stderr);
    try std.testing.expect(add.term == .exited and add.term.exited == 0);
    try check(try repoDiff(allocator, io, &ctx, root, "", error.Timeout), true, "timeout", 1);
    try check(try repoDiff(allocator, io, &ctx, root, "", .{
        .term = .{ .exited = 128 },
        .stdout = try allocator.dupe(u8, "?? other.md\n?? cut-off"),
        .stderr = &.{},
    }), true, "failed", 2);
    try check(try handleGetDiff(allocator, io, &ctx, null), true, null, 1);
}

const ProcessItemJson = struct {
    id: []const u8,
    title: []const u8,
    state: []const u8,
    target_root: []const u8,
    recent: bool,
    canceled: bool,
    context: []const u8,
};

pub fn handleGetProcesses(
    allocator: Allocator,
    control: *control_socket.Server,
    ctx: *const WorkspaceContext,
) error{OutOfMemory}!DockResponse {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var list: std.ArrayList(ProcessItemJson) = .empty;
    if (control.runner.store.workProjection()) |proj_val| {
        var proj = proj_val;
        defer proj.deinit();
        for (proj.entries) |entry| {
            const state_str: []const u8 = if (entry.canceled)
                "canceled"
            else if (entry.obligation != null)
                "needs_you"
            else if (entry.recent)
                "recent"
            else
                "running";
            const clean_title = try store_mod.sanitizePublicText(aa, entry.title);
            const clean_ctx = try store_mod.sanitizePublicText(aa, entry.context);
            const clean_root = try store_mod.sanitizePublicText(aa, entry.target_root);
            const clean_id = try aa.dupe(u8, entry.id);
            try list.ensureUnusedCapacity(aa, 1);
            list.appendAssumeCapacity(.{
                .id = clean_id,
                .title = clean_title,
                .state = state_str,
                .target_root = clean_root,
                .recent = entry.recent,
                .canceled = entry.canceled,
                .context = clean_ctx,
            });
        }
    } else |_| {}

    const primary_root: []const u8 = if (ctx.roots.len > 0) ctx.roots[0] else "";
    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .pid = @as(i64, @intCast(std.c.getpid())),
        .root = primary_root,
        .roots = ctx.roots,
        .processes = list.items,
    });
    return .{ .status = 200, .reason = "OK", .body = body };
}

pub fn handlePostExec(
    allocator: Allocator,
    io: Io,
    ctx: *const WorkspaceContext,
    req_body: []const u8,
) error{OutOfMemory}!DockResponse {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, req_body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return jsonErrorResponse(allocator, 400, "Bad Request", "invalid_json", "Request body must be valid JSON."),
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return jsonErrorResponse(allocator, 400, "Bad Request", "invalid_request", "Expected JSON object.");
    }
    const cmd_val = parsed.value.object.get("command") orelse {
        return jsonErrorResponse(allocator, 400, "Bad Request", "missing_command", "Field 'command' is required.");
    };
    if (cmd_val != .string) {
        return jsonErrorResponse(allocator, 400, "Bad Request", "invalid_command", "Field 'command' must be a string.");
    }
    const command = std.mem.trim(u8, cmd_val.string, " \t\r\n");
    if (command.len == 0 or command.len > max_exec_command_bytes or std.mem.indexOfScalar(u8, command, 0) != null) {
        return jsonErrorResponse(allocator, 400, "Bad Request", "invalid_command", "Command must be non-empty and bounded.");
    }

    const cwd_opt: ?[]const u8 = blk: {
        const val = parsed.value.object.get("cwd") orelse break :blk null;
        if (val == .null) break :blk null;
        if (val != .string) return jsonErrorResponse(allocator, 400, "Bad Request", "invalid_cwd", "Field 'cwd' must be a string.");
        break :blk val.string;
    };

    const timeout_s: u32 = blk: {
        const val = parsed.value.object.get("timeout_s") orelse break :blk default_exec_timeout_s;
        if (val == .integer and val.integer > 0) {
            const clamped: u32 = @intCast(@min(val.integer, max_exec_timeout_s));
            break :blk clamped;
        }
        break :blk default_exec_timeout_s;
    };

    const resolved_cwd = resolveAuthorizedDirPath(allocator, io, ctx, cwd_opt) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ForbiddenPath => return jsonErrorResponse(allocator, 403, "Forbidden", "forbidden_path", "Working directory is outside authorized workspace roots."),
        error.NoWorkspaceRoot => return jsonErrorResponse(allocator, 403, "Forbidden", "no_workspace_root", "No authorized workspace root is available."),
        error.FileNotFound => return jsonErrorResponse(allocator, 404, "Not Found", "not_found", "Working directory not found."),
        else => return jsonErrorResponse(allocator, 400, "Bad Request", "invalid_cwd", "Invalid working directory."),
    };
    defer allocator.free(resolved_cwd);

    const start_ms = Io.Clock.awake.now(io).toMilliseconds();
    const run_res = std.process.run(allocator, io, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .cwd = .{ .path = resolved_cwd },
        .stdout_limit = .limited(max_exec_stdout_bytes),
        .stderr_limit = .limited(max_exec_stderr_bytes),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const elapsed_ms = @max(@as(i64, 0), Io.Clock.awake.now(io).toMilliseconds() - start_ms);
            const body = try stdio_rpc.encodeJson(allocator, .{
                .ok = false,
                .command = command,
                .cwd = resolved_cwd,
                .exit_code = @as(i32, -1),
                .timed_out = err == error.Timeout,
                .duration_ms = elapsed_ms,
                .stdout = "",
                .stderr = @errorName(err),
            });
            return .{ .status = 200, .reason = "OK", .body = body };
        },
    };
    defer allocator.free(run_res.stdout);
    defer allocator.free(run_res.stderr);

    const elapsed_ms = @max(@as(i64, 0), Io.Clock.awake.now(io).toMilliseconds() - start_ms);
    const exit_code: i32 = switch (run_res.term) {
        .exited => |code| @as(i32, code),
        .signal => |sig| -@as(i32, @intCast(@backingInt(sig))),
        else => -1,
    };

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = exit_code == 0,
        .command = command,
        .cwd = resolved_cwd,
        .exit_code = exit_code,
        .timed_out = false,
        .duration_ms = elapsed_ms,
        .stdout = run_res.stdout,
        .stderr = run_res.stderr,
    });
    return .{ .status = 200, .reason = "OK", .body = body };
}
