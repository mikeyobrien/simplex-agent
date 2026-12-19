const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;

const runner_mod = @import("runner.zig");
const store_mod = @import("store.zig");
const stdio_rpc = @import("../stdio_rpc.zig");

pub const max_context_items: usize = 60;
pub const max_walk_entries: usize = 1200;
pub const max_walk_depth: usize = 5;
pub const max_preview_bytes: usize = 64 * 1024;
pub const max_diff_bytes: usize = 512 * 1024;
pub const max_patch_bytes: usize = 128 * 1024;
const git_timeout_secs: i64 = 10;

pub const ActionResponse = struct {
    status: u16,
    status_text: []const u8,
    body: []u8,
};

pub const SafePathError = error{
    InvalidPath,
    SensitivePath,
    PathEscapesWorkspace,
    NotFound,
} || Allocator.Error;

const GitRunResult = struct {
    succeeded: bool,
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: GitRunResult, allocator: Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

pub fn resolveWorkspaceRoot(
    allocator: Allocator,
    io: Io,
    runner: *runner_mod.AssistantRunner,
) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (runner.opts.default_cwd) |cwd| {
        if (cwd.len > 0) {
            if (Dir.openDirAbsolute(io, cwd, .{})) |dir_val| {
                var dir = dir_val;
                defer dir.close(io);
                const len = try dir.realPath(io, &buf);
                return allocator.dupe(u8, buf[0..len]);
            } else |_| {}
        }
    }
    if (runner.opts.workspace) |ws_dir| {
        const len = try ws_dir.realPath(io, &buf);
        return allocator.dupe(u8, buf[0..len]);
    }
    const len = try Dir.cwd().realPath(io, &buf);
    return allocator.dupe(u8, buf[0..len]);
}

pub fn isIgnoredDirName(name: []const u8) bool {
    const ignored = [_][]const u8{
        ".git",
        ".simplex",
        ".zig-cache",
        "zig-out",
        "node_modules",
        "target",
        "dist",
        "__pycache__",
        ".venv",
        ".cache",
        ".ssh",
        ".gnupg",
        ".aws",
    };
    for (ignored) |item| {
        if (std.mem.eql(u8, name, item)) return true;
    }
    return false;
}

pub fn isSensitiveName(name: []const u8) bool {
    if (name.len == 0) return true;
    if (std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, ".env") or
        std.mem.startsWith(u8, name, ".env.") or
        std.mem.eql(u8, name, "web.token") or
        std.mem.eql(u8, name, ".npmrc") or
        std.mem.eql(u8, name, ".netrc") or
        std.mem.eql(u8, name, ".htpasswd") or
        std.mem.eql(u8, name, ".ssh") or
        std.mem.eql(u8, name, ".gnupg") or
        std.mem.eql(u8, name, ".aws") or
        std.mem.startsWith(u8, name, "id_rsa") or
        std.mem.startsWith(u8, name, "id_ed25519") or
        std.mem.startsWith(u8, name, "id_ecdsa") or
        std.mem.startsWith(u8, name, "id_dsa"))
    {
        return true;
    }
    if (std.ascii.endsWithIgnoreCase(name, ".pem") or
        std.ascii.endsWithIgnoreCase(name, ".key") or
        std.ascii.endsWithIgnoreCase(name, ".p12") or
        std.ascii.endsWithIgnoreCase(name, ".pfx") or
        std.ascii.endsWithIgnoreCase(name, ".jks") or
        std.ascii.eqlIgnoreCase(name, "credentials") or
        std.ascii.eqlIgnoreCase(name, "credentials.json") or
        std.ascii.eqlIgnoreCase(name, "secrets.json"))
    {
        return true;
    }
    return false;
}

pub fn isSensitiveRelPath(rel_path: []const u8) bool {
    var it = std.mem.splitAny(u8, rel_path, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (isSensitiveName(seg)) return true;
    }
    return false;
}

pub fn validateQueryText(query: []const u8) bool {
    if (query.len > 256) return false;
    for (query) |c| {
        if (c == 0 or c == '\r' or c == '\n') return false;
    }
    if (std.mem.indexOf(u8, query, "..") != null) return false;
    if (query.len > 0 and (query[0] == '/' or query[0] == '\\')) return false;
    return true;
}

pub fn validateRelPath(rel_path: []const u8) SafePathError!void {
    if (rel_path.len == 0 or rel_path.len > 1024) return error.InvalidPath;
    if (rel_path[0] == '/' or rel_path[0] == '\\') return error.PathEscapesWorkspace;
    for (rel_path) |c| {
        if (c == 0 or c == '\r' or c == '\n' or c == ':') return error.InvalidPath;
    }
    var seg_count: usize = 0;
    var it = std.mem.splitAny(u8, rel_path, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0) return error.InvalidPath;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.PathEscapesWorkspace;
        }
        if (isSensitiveName(seg)) return error.SensitivePath;
        seg_count += 1;
    }
    if (seg_count == 0) return error.InvalidPath;
}

pub fn isPathWithinRoot(root: []const u8, candidate: []const u8) bool {
    if (std.mem.eql(u8, candidate, root)) return true;
    if (candidate.len <= root.len) return false;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    if (root.len == 1 and root[0] == '/') return true;
    return candidate[root.len] == '/';
}

pub fn resolveSafeWorkspacePath(
    allocator: Allocator,
    io: Io,
    workspace_root: []const u8,
    rel_path: []const u8,
    require_exists: bool,
) SafePathError![]u8 {
    try validateRelPath(rel_path);
    const joined = try std.fs.path.join(allocator, &.{ workspace_root, rel_path });
    errdefer allocator.free(joined);

    var root_dir = Dir.openDirAbsolute(io, workspace_root, .{}) catch return error.NotFound;
    defer root_dir.close(io);

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (root_dir.realPathFile(io, rel_path, &real_buf)) |real_len| {
        const canonical = real_buf[0..real_len];
        if (!isPathWithinRoot(workspace_root, canonical)) {
            return error.PathEscapesWorkspace;
        }
        allocator.free(joined);
        return allocator.dupe(u8, canonical);
    } else |_| {
        if (require_exists) return error.NotFound;
        const parent_rel = std.fs.path.dirname(rel_path) orelse "";
        if (parent_rel.len > 0) {
            if (root_dir.realPathFile(io, parent_rel, &real_buf)) |p_len| {
                if (!isPathWithinRoot(workspace_root, real_buf[0..p_len])) {
                    return error.PathEscapesWorkspace;
                }
            } else |_| {}
        }
        return joined;
    }
}

pub fn isValidGitRef(ref: []const u8) bool {
    if (ref.len == 0 or ref.len > 128) return false;
    if (ref[0] == '-' or ref[0] == '.' or ref[0] == '/') return false;
    if (std.mem.indexOf(u8, ref, "..") != null) return false;
    if (std.mem.indexOf(u8, ref, "@{") != null) return false;
    if (std.mem.endsWith(u8, ref, "/") or std.mem.endsWith(u8, ref, ".lock")) return false;
    for (ref) |c| {
        const ok = std.ascii.isAlphanumeric(c) or
            c == '.' or c == '_' or c == '/' or c == '-' or c == '~' or c == '^';
        if (!ok) return false;
    }
    return true;
}

pub fn isValidHunkAction(action: []const u8) bool {
    return std.mem.eql(u8, action, "revert") or
        std.mem.eql(u8, action, "stage") or
        std.mem.eql(u8, action, "unstage") or
        std.mem.eql(u8, action, "apply");
}

fn stripGitDiffPrefix(raw: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, raw, " \t\r");
    if (std.mem.indexOfScalar(u8, trimmed, '\t')) |tab_idx| {
        trimmed = trimmed[0..tab_idx];
    }
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        trimmed = trimmed[1 .. trimmed.len - 1];
    }
    if (std.mem.startsWith(u8, trimmed, "a/") or std.mem.startsWith(u8, trimmed, "b/")) {
        return trimmed[2..];
    }
    return trimmed;
}

pub fn validatePatchTargetsPath(patch: []const u8, expected_rel_path: []const u8) bool {
    if (patch.len == 0 or patch.len > max_patch_bytes) return false;
    if (std.mem.indexOfScalar(u8, patch, 0) != null) return false;

    var saw_header = false;
    var saw_hunk = false;
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "--- ")) {
            const p = stripGitDiffPrefix(line[4..]);
            if (!std.mem.eql(u8, p, "/dev/null")) {
                if (!std.mem.eql(u8, p, expected_rel_path)) return false;
                saw_header = true;
            }
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            const p = stripGitDiffPrefix(line[4..]);
            if (!std.mem.eql(u8, p, "/dev/null")) {
                if (!std.mem.eql(u8, p, expected_rel_path)) return false;
                saw_header = true;
            }
        } else if (std.mem.startsWith(u8, line, "diff --git ")) {
            const rest = line["diff --git ".len..];
            var parts = std.mem.tokenizeScalar(u8, rest, ' ');
            const a_raw = parts.next() orelse return false;
            const b_raw = parts.next() orelse return false;
            if (!std.mem.eql(u8, stripGitDiffPrefix(a_raw), expected_rel_path)) return false;
            if (!std.mem.eql(u8, stripGitDiffPrefix(b_raw), expected_rel_path)) return false;
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            saw_hunk = true;
        }
    }
    return saw_header and saw_hunk;
}

fn runGit(
    allocator: Allocator,
    io: Io,
    workspace_root: []const u8,
    argv: []const []const u8,
    stdout_limit: usize,
) ?GitRunResult {
    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = workspace_root },
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(32 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(git_timeout_secs), .clock = .awake } },
    }) catch return null;
    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => 1,
    };
    return .{
        .succeeded = code == 0,
        .exit_code = code,
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}

fn runGitWithStdin(
    allocator: Allocator,
    io: Io,
    workspace_root: []const u8,
    argv: []const []const u8,
    stdin_data: []const u8,
) !GitRunResult {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = workspace_root },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(io, stdin_data) catch {
            stdin_file.close(io);
            child.stdin = null;
            if (child.stdout) |f| {
                f.close(io);
                child.stdout = null;
            }
            if (child.stderr) |f| {
                f.close(io);
                child.stderr = null;
            }
            _ = child.wait(io) catch {};
            return error.WriteFailed;
        };
        stdin_file.close(io);
        child.stdin = null;
    }

    var stdout_list: std.ArrayList(u8) = .empty;
    errdefer stdout_list.deinit(allocator);
    var stderr_list: std.ArrayList(u8) = .empty;
    errdefer stderr_list.deinit(allocator);

    if (child.stdout) |out_file| {
        defer {
            out_file.close(io);
            child.stdout = null;
        }
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = out_file.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            if (stdout_list.items.len + n <= 64 * 1024) {
                try stdout_list.appendSlice(allocator, buf[0..n]);
            }
        }
    }
    if (child.stderr) |err_file| {
        defer {
            err_file.close(io);
            child.stderr = null;
        }
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = err_file.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            if (stderr_list.items.len + n <= 32 * 1024) {
                try stderr_list.appendSlice(allocator, buf[0..n]);
            }
        }
    }

    const term = try child.wait(io);
    const code: u8 = switch (term) {
        .exited => |c| c,
        else => 1,
    };
    return .{
        .succeeded = code == 0,
        .exit_code = code,
        .stdout = try stdout_list.toOwnedSlice(allocator),
        .stderr = try stderr_list.toOwnedSlice(allocator),
    };
}

fn isGitRepo(allocator: Allocator, io: Io, workspace_root: []const u8) bool {
    const res = runGit(allocator, io, workspace_root, &.{ "git", "rev-parse", "--is-inside-work-tree" }, 64) orelse return false;
    defer res.deinit(allocator);
    return res.succeeded and std.mem.eql(u8, std.mem.trim(u8, res.stdout, " \t\r\n"), "true");
}

fn gitBranchAlloc(allocator: Allocator, io: Io, workspace_root: []const u8) ?[]u8 {
    const res = runGit(allocator, io, workspace_root, &.{ "git", "rev-parse", "--abbrev-ref", "HEAD" }, 256) orelse return null;
    defer res.deinit(allocator);
    if (!res.succeeded) return null;
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

fn gitHeadShaAlloc(allocator: Allocator, io: Io, workspace_root: []const u8) ?[]u8 {
    const res = runGit(allocator, io, workspace_root, &.{ "git", "rev-parse", "--short=10", "HEAD" }, 128) orelse return null;
    defer res.deinit(allocator);
    if (!res.succeeded) return null;
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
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

fn matchScore(query: []const u8, path: []const u8, label: []const u8, modified: bool) ?i32 {
    if (query.len == 0) {
        return if (modified) 50 else 10;
    }
    if (std.ascii.eqlIgnoreCase(path, query) or std.ascii.eqlIgnoreCase(label, query)) {
        return 1000;
    }
    if (std.ascii.startsWithIgnoreCase(path, query)) {
        return if (modified) 550 else 500;
    }
    const base = std.fs.path.basename(path);
    if (std.ascii.startsWithIgnoreCase(base, query)) {
        return if (modified) 450 else 400;
    }
    if (containsIgnoreCase(path, query)) {
        return if (modified) 250 else 200;
    }
    if (containsIgnoreCase(label, query)) {
        return 150;
    }
    return null;
}

fn estimateTokensFromBytes(bytes: u64) u64 {
    if (bytes == 0) return 0;
    return @max(@as(u64, 1), (bytes + 3) / 4);
}

const ContextItem = struct {
    kind: []const u8,
    path: []const u8,
    label: []const u8,
    id: ?[]const u8 = null,
    status: ?[]const u8 = null,
    state: ?[]const u8 = null,
    bytes: u64 = 0,
    est_tokens: u64 = 0,
    modified: bool = false,
};

const ScoredContextItem = struct {
    score: i32,
    item: ContextItem,
};

const WalkState = struct {
    aa: Allocator,
    io: Io,
    workspace_root: []const u8,
    query: []const u8,
    modified_set: *const std.StringHashMap(void),
    scanned: usize = 0,
    items: std.ArrayList(ScoredContextItem) = .empty,
};

fn walkWorkspace(state: *WalkState, dir: Dir, rel_prefix: []const u8, depth: usize) void {
    if (depth > max_walk_depth or state.scanned >= max_walk_entries) return;
    var iter = dir.iterate();
    while (iter.next(state.io) catch null) |entry| {
        if (state.scanned >= max_walk_entries) break;
        if (isIgnoredDirName(entry.name) or isSensitiveName(entry.name)) continue;

        const rel_path = if (rel_prefix.len == 0)
            state.aa.dupe(u8, entry.name) catch continue
        else
            std.fmt.allocPrint(state.aa, "{s}/{s}", .{ rel_prefix, entry.name }) catch continue;

        const stat = dir.statFile(state.io, entry.name, .{ .follow_symlinks = false }) catch continue;
        state.scanned += 1;

        switch (stat.kind) {
            .file => {
                const is_mod = state.modified_set.contains(rel_path);
                if (matchScore(state.query, rel_path, rel_path, is_mod)) |score| {
                    state.items.append(state.aa, .{
                        .score = score,
                        .item = .{
                            .kind = "file",
                            .path = rel_path,
                            .label = rel_path,
                            .bytes = stat.size,
                            .est_tokens = estimateTokensFromBytes(stat.size),
                            .modified = is_mod,
                        },
                    }) catch {};
                }
            },
            .directory => {
                const dir_label = std.fmt.allocPrint(state.aa, "{s}/", .{rel_path}) catch rel_path;
                if (matchScore(state.query, rel_path, dir_label, false)) |score| {
                    state.items.append(state.aa, .{
                        .score = score - 5,
                        .item = .{
                            .kind = "dir",
                            .path = rel_path,
                            .label = dir_label,
                            .bytes = 0,
                            .est_tokens = 0,
                            .modified = false,
                        },
                    }) catch {};
                }
                if (depth < max_walk_depth) {
                    var child = dir.openDir(state.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
                    defer child.close(state.io);
                    var child_real: [std.fs.max_path_bytes]u8 = undefined;
                    if (child.realPath(state.io, &child_real)) |rlen| {
                        if (isPathWithinRoot(state.workspace_root, child_real[0..rlen])) {
                            walkWorkspace(state, child, rel_path, depth + 1);
                        }
                    } else |_| {}
                }
            },
            else => {},
        }
    }
}

fn compareScoredItems(_: void, a: ScoredContextItem, b: ScoredContextItem) bool {
    if (a.score != b.score) return a.score > b.score;
    return std.mem.lessThan(u8, a.item.path, b.item.path);
}

pub fn encodeContextJson(
    allocator: Allocator,
    io: Io,
    runner: *runner_mod.AssistantRunner,
    query: []const u8,
    limit_opt: ?usize,
) ![]u8 {
    if (!validateQueryText(query)) return error.InvalidQuery;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const workspace_root = try resolveWorkspaceRoot(aa, io, runner);
    const in_git = isGitRepo(aa, io, workspace_root);
    const branch = if (in_git) gitBranchAlloc(aa, io, workspace_root) else null;
    const head_sha = if (in_git) gitHeadShaAlloc(aa, io, workspace_root) else null;

    var modified_set = std.StringHashMap(void).init(aa);
    var scored: std.ArrayList(ScoredContextItem) = .empty;

    if (in_git) {
        if (runGit(aa, io, workspace_root, &.{ "git", "status", "--porcelain=v1", "-uall" }, 128 * 1024)) |st_res| {
            defer st_res.deinit(aa);
            if (st_res.succeeded) {
                var lines = std.mem.splitScalar(u8, st_res.stdout, '\n');
                while (lines.next()) |line| {
                    if (line.len < 4) continue;
                    const status_code = std.mem.trim(u8, line[0..2], " ");
                    var path_part = std.mem.trim(u8, line[3..], " \r");
                    if (std.mem.indexOf(u8, path_part, " -> ")) |arrow| {
                        path_part = path_part[arrow + 4 ..];
                    }
                    if (path_part.len >= 2 and path_part[0] == '"' and path_part[path_part.len - 1] == '"') {
                        path_part = path_part[1 .. path_part.len - 1];
                    }
                    if (path_part.len == 0 or isSensitiveRelPath(path_part)) continue;
                    const path_duped = try aa.dupe(u8, path_part);
                    try modified_set.put(path_duped, {});

                    const diff_label = try std.fmt.allocPrint(aa, "git diff · {s}", .{path_duped});
                    if (matchScore(query, path_duped, diff_label, true)) |score| {
                        const status_val: []const u8 = if (status_code.len > 0) try aa.dupe(u8, status_code) else "M";
                        try scored.append(aa, .{
                            .score = score + 80,
                            .item = .{
                                .kind = "git_diff",
                                .path = path_duped,
                                .label = diff_label,
                                .status = status_val,
                                .bytes = 0,
                                .est_tokens = 180,
                                .modified = true,
                            },
                        });
                    }
                }
            }
        }
    }

    if (runner.store.workProjection()) |proj_val| {
        var proj = proj_val;
        defer proj.deinit();
        for (proj.entries) |entry| {
            const clean_title = store_mod.sanitizePublicText(aa, entry.title) catch entry.title;
            const dlg_label = try std.fmt.allocPrint(aa, "{s} · {s}", .{ entry.id, clean_title });
            const state_str = @tagName(entry.guard.state);
            if (matchScore(query, entry.id, dlg_label, false)) |score| {
                const is_active = entry.guard.state == .running or entry.guard.state == .queued or entry.guard.state == .waiting or entry.guard.state == .needs_you;
                const id_dup = try aa.dupe(u8, entry.id);
                const state_dup = try aa.dupe(u8, state_str);
                try scored.append(aa, .{
                    .score = score + (if (is_active) @as(i32, 60) else @as(i32, 20)),
                    .item = .{
                        .kind = "delegation",
                        .id = id_dup,
                        .path = id_dup,
                        .label = dlg_label,
                        .state = state_dup,
                        .bytes = 0,
                        .est_tokens = 250,
                        .modified = false,
                    },
                });
            }
        }
    } else |_| {}

    var walk_state = WalkState{
        .aa = aa,
        .io = io,
        .workspace_root = workspace_root,
        .query = query,
        .modified_set = &modified_set,
        .items = scored,
    };

    if (Dir.openDirAbsolute(io, workspace_root, .{ .iterate = true, .follow_symlinks = false })) |root_dir_val| {
        var root_dir = root_dir_val;
        defer root_dir.close(io);
        walkWorkspace(&walk_state, root_dir, "", 0);
    } else |_| {}

    std.mem.sort(ScoredContextItem, walk_state.items.items, {}, compareScoredItems);

    const eff_limit = @min(limit_opt orelse max_context_items, max_context_items);
    const out_count = @min(walk_state.items.items.len, eff_limit);
    const out_items = try aa.alloc(ContextItem, out_count);
    for (walk_state.items.items[0..out_count], 0..) |s, i| {
        out_items[i] = s.item;
    }

    return stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .workspace_root = workspace_root,
        .is_git_repo = in_git,
        .branch = branch,
        .head_sha = head_sha,
        .items = out_items,
    });
}

pub fn encodeFilePreviewJson(
    allocator: Allocator,
    io: Io,
    runner: *runner_mod.AssistantRunner,
    rel_path: []const u8,
) !ActionResponse {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const workspace_root = try resolveWorkspaceRoot(aa, io, runner);
    const abs_path = resolveSafeWorkspacePath(aa, io, workspace_root, rel_path, true) catch |err| switch (err) {
        error.SensitivePath, error.PathEscapesWorkspace => return .{
            .status = 403,
            .status_text = "Forbidden",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"forbidden_path\",\"message\":\"Path is outside workspace or protected.\"}"),
        },
        error.InvalidPath => return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"invalid_path\",\"message\":\"Invalid workspace path.\"}"),
        },
        error.NotFound => return .{
            .status = 404,
            .status_text = "Not Found",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"not_found\",\"message\":\"File not found.\"}"),
        },
        error.OutOfMemory => return error.OutOfMemory,
    };

    var file = std.Io.Dir.openFileAbsolute(io, abs_path, .{ .mode = .read_only }) catch {
        return .{
            .status = 404,
            .status_text = "Not Found",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"not_found\",\"message\":\"File not found.\"}"),
        };
    };
    defer file.close(io);

    const stat = file.stat(io) catch {
        return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"unreadable\",\"message\":\"Cannot stat file.\"}"),
        };
    };
    if (stat.kind != .file) {
        return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"not_a_file\",\"message\":\"Path is not a regular file.\"}"),
        };
    }

    var buf: [max_preview_bytes]u8 = undefined;
    const read_len = file.readPositionalAll(io, &buf, 0) catch 0;
    const truncated = stat.size > read_len;
    const slice = buf[0..read_len];
    const is_binary = std.mem.indexOfScalar(u8, slice, 0) != null;

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .path = rel_path,
        .bytes = stat.size,
        .est_tokens = estimateTokensFromBytes(stat.size),
        .truncated = truncated,
        .binary = is_binary,
        .preview = if (is_binary) "" else slice,
    });
    return .{
        .status = 200,
        .status_text = "OK",
        .body = body,
    };
}

const DiffFileSummary = struct {
    path: []const u8,
    status: []const u8,
    additions: usize,
    deletions: usize,
    binary: bool,
};

pub fn encodeDiffJson(
    allocator: Allocator,
    io: Io,
    runner: *runner_mod.AssistantRunner,
    path_opt: ?[]const u8,
    base_opt: ?[]const u8,
) !ActionResponse {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const workspace_root = try resolveWorkspaceRoot(aa, io, runner);

    if (path_opt) |p| {
        if (p.len > 0) {
            _ = resolveSafeWorkspacePath(aa, io, workspace_root, p, false) catch |err| switch (err) {
                error.SensitivePath, error.PathEscapesWorkspace => return .{
                    .status = 403,
                    .status_text = "Forbidden",
                    .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"forbidden_path\",\"message\":\"Path is outside workspace or protected.\"}"),
                },
                else => return .{
                    .status = 400,
                    .status_text = "Bad Request",
                    .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"invalid_path\",\"message\":\"Invalid path parameter.\"}"),
                },
            };
        }
    }
    if (base_opt) |b| {
        if (b.len > 0 and !isValidGitRef(b)) {
            return .{
                .status = 400,
                .status_text = "Bad Request",
                .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"invalid_ref\",\"message\":\"Invalid git base ref.\"}"),
            };
        }
    }

    if (!isGitRepo(aa, io, workspace_root)) {
        const body = try stdio_rpc.encodeJson(allocator, .{
            .ok = true,
            .is_git_repo = false,
            .branch = @as(?[]const u8, null),
            .head_sha = @as(?[]const u8, null),
            .dirty = false,
            .truncated = false,
            .files = &[_]DiffFileSummary{},
            .diff = "",
        });
        return .{ .status = 200, .status_text = "OK", .body = body };
    }

    const branch = gitBranchAlloc(aa, io, workspace_root);
    const head_sha = gitHeadShaAlloc(aa, io, workspace_root);
    const effective_base: ?[]const u8 = if (base_opt) |b| (if (b.len > 0) b else null) else if (head_sha != null) "HEAD" else null;

    var status_map = std.StringHashMap([]const u8).init(aa);
    var dirty = false;
    if (runGit(aa, io, workspace_root, &.{ "git", "status", "--porcelain=v1" }, 64 * 1024)) |st| {
        defer st.deinit(aa);
        if (st.succeeded) {
            var lines = std.mem.splitScalar(u8, st.stdout, '\n');
            while (lines.next()) |line| {
                if (line.len < 4) continue;
                dirty = true;
                const code = std.mem.trim(u8, line[0..2], " ");
                var p = std.mem.trim(u8, line[3..], " \r");
                if (std.mem.indexOf(u8, p, " -> ")) |arrow| p = p[arrow + 4 ..];
                if (p.len >= 2 and p[0] == '"' and p[p.len - 1] == '"') p = p[1 .. p.len - 1];
                if (p.len == 0 or isSensitiveRelPath(p)) continue;
                const p_key = try aa.dupe(u8, p);
                const c_val = try aa.dupe(u8, if (code.len > 0) code else "M");
                try status_map.put(p_key, c_val);
            }
        }
    }

    var numstat_argv: std.ArrayList([]const u8) = .empty;
    try numstat_argv.appendSlice(aa, &.{ "git", "diff", "--numstat" });
    if (effective_base) |b| try numstat_argv.append(aa, b);
    if (path_opt) |p| {
        if (p.len > 0) {
            try numstat_argv.append(aa, "--");
            try numstat_argv.append(aa, p);
        }
    }

    var files: std.ArrayList(DiffFileSummary) = .empty;
    var seen_files = std.StringHashMap(void).init(aa);

    if (runGit(aa, io, workspace_root, numstat_argv.items, 128 * 1024)) |ns| {
        defer ns.deinit(aa);
        if (ns.succeeded) {
            var lines = std.mem.splitScalar(u8, ns.stdout, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                var cols = std.mem.splitScalar(u8, line, '\t');
                const add_s = cols.next() orelse continue;
                const del_s = cols.next() orelse continue;
                const p_raw = cols.next() orelse continue;
                const p = std.mem.trimEnd(u8, p_raw, "\r");
                if (p.len == 0 or isSensitiveRelPath(p)) continue;
                const is_bin = std.mem.eql(u8, add_s, "-") or std.mem.eql(u8, del_s, "-");
                const adds = if (is_bin) 0 else (std.fmt.parseInt(usize, add_s, 10) catch 0);
                const dels = if (is_bin) 0 else (std.fmt.parseInt(usize, del_s, 10) catch 0);
                const p_dup = try aa.dupe(u8, p);
                try seen_files.put(p_dup, {});
                try files.append(aa, .{
                    .path = p_dup,
                    .status = status_map.get(p_dup) orelse "M",
                    .additions = adds,
                    .deletions = dels,
                    .binary = is_bin,
                });
            }
        }
    }

    var diff_argv: std.ArrayList([]const u8) = .empty;
    try diff_argv.appendSlice(aa, &.{ "git", "diff", "--unified=3", "--no-color", "--src-prefix=a/", "--dst-prefix=b/" });
    if (effective_base) |b| try diff_argv.append(aa, b);
    if (path_opt) |p| {
        if (p.len > 0) {
            try diff_argv.append(aa, "--");
            try diff_argv.append(aa, p);
        }
    }

    var diff_text: []const u8 = "";
    var truncated = false;
    if (runGit(aa, io, workspace_root, diff_argv.items, max_diff_bytes + 1024)) |dr| {
        defer dr.deinit(aa);
        if (dr.succeeded) {
            if (dr.stdout.len > max_diff_bytes) {
                diff_text = try aa.dupe(u8, dr.stdout[0..max_diff_bytes]);
                truncated = true;
            } else {
                diff_text = try aa.dupe(u8, dr.stdout);
            }
        }
    }

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .is_git_repo = true,
        .branch = branch,
        .head_sha = head_sha,
        .dirty = dirty,
        .truncated = truncated,
        .files = files.items,
        .diff = diff_text,
    });
    return .{ .status = 200, .status_text = "OK", .body = body };
}

pub fn applyDiffHunkJson(
    allocator: Allocator,
    io: Io,
    runner: *runner_mod.AssistantRunner,
    action: []const u8,
    rel_path: []const u8,
    patch: []const u8,
) !ActionResponse {
    if (!isValidHunkAction(action)) {
        return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"invalid_action\",\"message\":\"Action must be revert, stage, unstage, or apply.\"}"),
        };
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const workspace_root = try resolveWorkspaceRoot(aa, io, runner);
    _ = resolveSafeWorkspacePath(aa, io, workspace_root, rel_path, false) catch |err| switch (err) {
        error.SensitivePath, error.PathEscapesWorkspace => return .{
            .status = 403,
            .status_text = "Forbidden",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"forbidden_path\",\"message\":\"Path is outside workspace or protected.\"}"),
        },
        else => return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"invalid_path\",\"message\":\"Invalid workspace file path.\"}"),
        },
    };

    if (!validatePatchTargetsPath(patch, rel_path)) {
        return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"invalid_patch\",\"message\":\"Patch headers must target only the specified workspace file.\"}"),
        };
    }

    if (!isGitRepo(aa, io, workspace_root)) {
        return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"not_a_git_repo\",\"message\":\"Workspace is not a git repository.\"}"),
        };
    }

    const argv: []const []const u8 = if (std.mem.eql(u8, action, "revert"))
        &.{ "git", "apply", "--reverse", "--whitespace=nowarn", "-" }
    else if (std.mem.eql(u8, action, "stage"))
        &.{ "git", "apply", "--cached", "--whitespace=nowarn", "-" }
    else if (std.mem.eql(u8, action, "unstage"))
        &.{ "git", "apply", "--cached", "--reverse", "--whitespace=nowarn", "-" }
    else
        &.{ "git", "apply", "--whitespace=nowarn", "-" };

    const res = runGitWithStdin(aa, io, workspace_root, argv, patch) catch {
        return .{
            .status = 500,
            .status_text = "Internal Server Error",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"git_exec_failed\",\"message\":\"Failed to invoke git apply.\"}"),
        };
    };
    defer res.deinit(aa);

    if (!res.succeeded) {
        const err_msg = std.mem.trim(u8, res.stderr, " \t\r\n");
        const body = try stdio_rpc.encodeJson(allocator, .{
            .ok = false,
            .error_code = "git_apply_failed",
            .@"error" = "git_apply_failed",
            .message = if (err_msg.len > 0) err_msg else "git apply rejected the patch hunk.",
        });
        return .{ .status = 409, .status_text = "Conflict", .body = body };
    }

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .action = action,
        .path = rel_path,
        .message = "Patch hunk applied cleanly.",
    });
    return .{ .status = 200, .status_text = "OK", .body = body };
}

const CheckpointView = struct {
    id: []const u8,
    ref: []const u8,
    sha: []const u8,
    short_sha: []const u8,
    label: []const u8,
    created_at_s: i64,
    kind: []const u8,
};

fn listDirtyFiles(aa: Allocator, io: Io, workspace_root: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (runGit(aa, io, workspace_root, &.{ "git", "status", "--porcelain=v1" }, 64 * 1024)) |st| {
        defer st.deinit(aa);
        if (st.succeeded) {
            var lines = std.mem.splitScalar(u8, st.stdout, '\n');
            while (lines.next()) |line| {
                if (line.len < 4) continue;
                const p = std.mem.trim(u8, line[3..], " \r");
                if (p.len == 0 or isSensitiveRelPath(p)) continue;
                const p_dup = try aa.dupe(u8, p);
                try list.append(aa, p_dup);
            }
        }
    }
    return list.items;
}

pub fn encodeCheckpointsJson(
    allocator: Allocator,
    io: Io,
    runner: *runner_mod.AssistantRunner,
) !ActionResponse {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const workspace_root = try resolveWorkspaceRoot(aa, io, runner);
    if (!isGitRepo(aa, io, workspace_root)) {
        const body = try stdio_rpc.encodeJson(allocator, .{
            .ok = true,
            .is_git_repo = false,
            .dirty = false,
            .dirty_files = &[_][]const u8{},
            .checkpoints = &[_]CheckpointView{},
        });
        return .{ .status = 200, .status_text = "OK", .body = body };
    }

    const dirty_files = try listDirtyFiles(aa, io, workspace_root);
    var checkpoints: std.ArrayList(CheckpointView) = .empty;

    if (runGit(aa, io, workspace_root, &.{
        "git",
        "for-each-ref",
        "--sort=-committerdate",
        "--count=24",
        "--format=%(refname)\t%(objectname)\t%(objectname:short=8)\t%(committerdate:unix)\t%(subject)",
        "refs/simplex/checkpoints",
    }, 64 * 1024)) |refs_res| {
        defer refs_res.deinit(aa);
        if (refs_res.succeeded) {
            var lines = std.mem.splitScalar(u8, refs_res.stdout, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                var cols = std.mem.splitScalar(u8, line, '\t');
                const refname = cols.next() orelse continue;
                const sha = cols.next() orelse continue;
                const short_sha = cols.next() orelse continue;
                const ts_s = cols.next() orelse "0";
                const subj = std.mem.trimEnd(u8, cols.next() orelse "", "\r");
                const prefix = "refs/simplex/checkpoints/";
                const id = if (std.mem.startsWith(u8, refname, prefix)) refname[prefix.len..] else refname;
                const cp_id = try aa.dupe(u8, id);
                const cp_ref = try aa.dupe(u8, refname);
                const cp_sha = try aa.dupe(u8, sha);
                const cp_short = try aa.dupe(u8, short_sha);
                const cp_label = try aa.dupe(u8, if (subj.len > 0) subj else id);
                try checkpoints.append(aa, .{
                    .id = cp_id,
                    .ref = cp_ref,
                    .sha = cp_sha,
                    .short_sha = cp_short,
                    .label = cp_label,
                    .created_at_s = std.fmt.parseInt(i64, ts_s, 10) catch 0,
                    .kind = "snapshot",
                });
            }
        }
    }

    if (runGit(aa, io, workspace_root, &.{
        "git",
        "log",
        "-n",
        "8",
        "--format=%H\t%h\t%ct\t%s",
    }, 32 * 1024)) |log_res| {
        defer log_res.deinit(aa);
        if (log_res.succeeded) {
            var lines = std.mem.splitScalar(u8, log_res.stdout, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                var cols = std.mem.splitScalar(u8, line, '\t');
                const sha = cols.next() orelse continue;
                const short_sha = cols.next() orelse continue;
                const ts_s = cols.next() orelse "0";
                const subj = std.mem.trimEnd(u8, cols.next() orelse "", "\r");
                const commit_short = try aa.dupe(u8, short_sha);
                const c_sha = try aa.dupe(u8, sha);
                const c_label = try aa.dupe(u8, subj);
                try checkpoints.append(aa, .{
                    .id = commit_short,
                    .ref = c_sha,
                    .sha = c_sha,
                    .short_sha = commit_short,
                    .label = c_label,
                    .created_at_s = std.fmt.parseInt(i64, ts_s, 10) catch 0,
                    .kind = "commit",
                });
            }
        }
    }

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .is_git_repo = true,
        .dirty = dirty_files.len > 0,
        .dirty_files = dirty_files,
        .checkpoints = checkpoints.items,
    });
    return .{ .status = 200, .status_text = "OK", .body = body };
}

fn sanitizeCheckpointSlug(aa: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        if (out.items.len >= 32) break;
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
            try out.append(aa, std.ascii.toLower(c));
        } else if (c == ' ' or c == '.') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != '-') {
                try out.append(aa, '-');
            }
        }
    }
    const trimmed = std.mem.trimEnd(u8, out.items, "-");
    if (trimmed.len == 0) return aa.dupe(u8, "turn");
    return aa.dupe(u8, trimmed);
}

fn createGitSnapshotRef(
    aa: Allocator,
    io: Io,
    workspace_root: []const u8,
    slug_raw: []const u8,
) !?CheckpointView {
    var snapshot_sha: ?[]u8 = null;
    if (runGit(aa, io, workspace_root, &.{ "git", "stash", "create" }, 256)) |stash_res| {
        defer stash_res.deinit(aa);
        if (stash_res.succeeded) {
            const trimmed = std.mem.trim(u8, stash_res.stdout, " \t\r\n");
            if (trimmed.len >= 7) {
                snapshot_sha = try aa.dupe(u8, trimmed);
            }
        }
    }
    if (snapshot_sha == null) {
        if (runGit(aa, io, workspace_root, &.{ "git", "rev-parse", "HEAD" }, 256)) |head_res| {
            defer head_res.deinit(aa);
            if (head_res.succeeded) {
                const trimmed = std.mem.trim(u8, head_res.stdout, " \t\r\n");
                if (trimmed.len >= 7) {
                    snapshot_sha = try aa.dupe(u8, trimmed);
                }
            }
        }
    }
    const sha = snapshot_sha orelse return null;
    const now_s: i64 = @intCast(std.Io.Timestamp.now(io, .real).toSeconds());
    const slug = try sanitizeCheckpointSlug(aa, slug_raw);
    const id = try std.fmt.allocPrint(aa, "cp-{d}-{s}", .{ now_s, slug });
    const refname = try std.fmt.allocPrint(aa, "refs/simplex/checkpoints/{s}", .{id});

    const upd = runGit(aa, io, workspace_root, &.{ "git", "update-ref", refname, sha }, 256) orelse return null;
    defer upd.deinit(aa);
    if (!upd.succeeded) return null;

    const short_len = @min(sha.len, 8);
    return .{
        .id = id,
        .ref = refname,
        .sha = sha,
        .short_sha = sha[0..short_len],
        .label = if (slug_raw.len > 0) try aa.dupe(u8, slug_raw) else id,
        .created_at_s = now_s,
        .kind = "snapshot",
    };
}

pub fn createCheckpointJson(
    allocator: Allocator,
    io: Io,
    runner: *runner_mod.AssistantRunner,
    label_opt: ?[]const u8,
) !ActionResponse {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const workspace_root = try resolveWorkspaceRoot(aa, io, runner);
    if (!isGitRepo(aa, io, workspace_root)) {
        return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"not_a_git_repo\",\"message\":\"Workspace is not a git repository.\"}"),
        };
    }

    const label = label_opt orelse "Turn checkpoint";
    const cp = (try createGitSnapshotRef(aa, io, workspace_root, label)) orelse {
        return .{
            .status = 409,
            .status_text = "Conflict",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"checkpoint_failed\",\"message\":\"Repository has no commits to snapshot yet.\"}"),
        };
    };

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .checkpoint = cp,
    });
    return .{ .status = 200, .status_text = "OK", .body = body };
}

pub fn restoreCheckpointJson(
    allocator: Allocator,
    io: Io,
    runner: *runner_mod.AssistantRunner,
    ref: []const u8,
    confirm_dirty: bool,
) !ActionResponse {
    if (!isValidGitRef(ref)) {
        return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"invalid_ref\",\"message\":\"Invalid checkpoint reference.\"}"),
        };
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const workspace_root = try resolveWorkspaceRoot(aa, io, runner);
    if (!isGitRepo(aa, io, workspace_root)) {
        return .{
            .status = 400,
            .status_text = "Bad Request",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"not_a_git_repo\",\"message\":\"Workspace is not a git repository.\"}"),
        };
    }

    const verify_arg = try std.fmt.allocPrint(aa, "{s}^{{commit}}", .{ref});
    const verify_res = runGit(aa, io, workspace_root, &.{ "git", "rev-parse", "--verify", verify_arg }, 256) orelse {
        return .{
            .status = 404,
            .status_text = "Not Found",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"ref_not_found\",\"message\":\"Checkpoint reference not found.\"}"),
        };
    };
    defer verify_res.deinit(aa);
    if (!verify_res.succeeded) {
        return .{
            .status = 404,
            .status_text = "Not Found",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"ref_not_found\",\"message\":\"Checkpoint reference not found.\"}"),
        };
    }
    const target_sha = std.mem.trim(u8, verify_res.stdout, " \t\r\n");

    const dirty_files = try listDirtyFiles(aa, io, workspace_root);
    if (dirty_files.len > 0 and !confirm_dirty) {
        const body = try stdio_rpc.encodeJson(allocator, .{
            .ok = false,
            .@"error" = "dirty_worktree",
            .dirty_files = dirty_files,
            .message = "Uncommitted changes would be overwritten. Confirm restore to create a safety backup and proceed.",
        });
        return .{ .status = 409, .status_text = "Conflict", .body = body };
    }

    const backup_cp = try createGitSnapshotRef(aa, io, workspace_root, "pre-restore-backup");

    const restore_res = runGit(aa, io, workspace_root, &.{ "git", "checkout", target_sha, "--", "." }, 64 * 1024) orelse {
        return .{
            .status = 500,
            .status_text = "Internal Server Error",
            .body = try allocator.dupe(u8, "{\"ok\":false,\"error\":\"restore_failed\",\"message\":\"Failed to invoke git checkout.\"}"),
        };
    };
    defer restore_res.deinit(aa);
    if (!restore_res.succeeded) {
        const err_msg = std.mem.trim(u8, restore_res.stderr, " \t\r\n");
        const body = try stdio_rpc.encodeJson(allocator, .{
            .ok = false,
            .@"error" = "restore_failed",
            .message = if (err_msg.len > 0) err_msg else "git checkout failed to restore checkpoint.",
        });
        return .{ .status = 500, .status_text = "Internal Server Error", .body = body };
    }

    const body = try stdio_rpc.encodeJson(allocator, .{
        .ok = true,
        .restored_ref = ref,
        .restored_sha = target_sha,
        .backup_checkpoint = backup_cp,
        .message = "Checkpoint restored cleanly.",
    });
    return .{ .status = 200, .status_text = "OK", .body = body };
}

test "web_workspace: path validation blocks traversal, absolute paths, and sensitive files" {
    try validateRelPath("src/main.zig");
    try validateRelPath("docs/assistant-mode.md");
    try std.testing.expectError(error.PathEscapesWorkspace, validateRelPath("../etc/passwd"));
    try std.testing.expectError(error.PathEscapesWorkspace, validateRelPath("src/../../secret"));
    try std.testing.expectError(error.PathEscapesWorkspace, validateRelPath("/etc/passwd"));
    try std.testing.expectError(error.SensitivePath, validateRelPath(".git/config"));
    try std.testing.expectError(error.SensitivePath, validateRelPath(".env"));
    try std.testing.expectError(error.SensitivePath, validateRelPath("config/.env.local"));
    try std.testing.expectError(error.SensitivePath, validateRelPath("certs/server.key"));
    try std.testing.expectError(error.SensitivePath, validateRelPath("web.token"));
    try std.testing.expectError(error.InvalidPath, validateRelPath(""));
    try std.testing.expectError(error.InvalidPath, validateRelPath("src\x00bad"));
}

test "web_workspace: git ref and patch target validation block injection and cross-file patches" {
    try std.testing.expect(isValidGitRef("HEAD"));
    try std.testing.expect(isValidGitRef("refs/simplex/checkpoints/cp-123"));
    try std.testing.expect(!isValidGitRef("--exec=evil"));
    try std.testing.expect(!isValidGitRef("main..other"));
    try std.testing.expect(!isValidGitRef("HEAD@{1}"));

    const good_patch =
        "--- a/src/foo.zig\n" ++
        "+++ b/src/foo.zig\n" ++
        "@@ -1,2 +1,2 @@\n" ++
        "-const x = 1;\n" ++
        "+const x = 2;\n";
    try std.testing.expect(validatePatchTargetsPath(good_patch, "src/foo.zig"));
    try std.testing.expect(!validatePatchTargetsPath(good_patch, "src/other.zig"));

    const evil_patch =
        "--- a/src/foo.zig\n" ++
        "+++ b/../../etc/cron\n" ++
        "@@ -1,1 +1,1 @@\n" ++
        "+evil\n";
    try std.testing.expect(!validatePatchTargetsPath(evil_patch, "src/foo.zig"));
}
