const std = @import("std");

pub const max_instruction_bytes: usize = 32 * 1024;
pub const max_user_profile_bytes: usize = 8 * 1024;

pub const UserProfileSig = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime_ns: i96,
    ctime_ns: i96,
};

pub fn statUserProfile(io: std.Io, user_path: []const u8) ?UserProfileSig {
    if (user_path.len == 0) return null;
    const st = std.Io.Dir.cwd().statFile(io, user_path, .{}) catch return null;
    if (st.kind != .file) return null;
    return .{
        .inode = st.inode,
        .size = st.size,
        .mtime_ns = st.mtime.nanoseconds,
        .ctime_ns = st.ctime.nanoseconds,
    };
}

pub fn formatUserProfile(
    allocator: std.mem.Allocator,
    io: std.Io,
    user_path: []const u8,
    max_bytes: usize,
) error{OutOfMemory}!?[]u8 {
    if (user_path.len == 0 or max_bytes == 0) return null;
    const raw = readFileCapped(allocator, io, user_path, max_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    } orelse return null;
    defer allocator.free(raw);

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    const slice = if (trimmed.len > max_bytes)
        truncateUtf8(trimmed, max_bytes)
    else
        trimmed;
    return try std.fmt.allocPrint(allocator, "\n\n# User profile from {s}\n\n{s}", .{ user_path, slice });
}

pub const LoadedInstructions = struct {
    system_prompt: []u8,
    paths: [][]u8,

    pub fn deinit(self: LoadedInstructions, allocator: std.mem.Allocator) void {
        allocator.free(self.system_prompt);
        for (self.paths) |path| allocator.free(path);
        allocator.free(self.paths);
    }
};

pub const LoadOptions = struct {
    cwd: ?[]const u8 = null,
    personal_dir: ?[]const u8 = null,
    excluded_paths: []const []const u8 = &.{},
    global_dir: ?[]const u8 = null,
    extra_file: ?[]const u8 = null,
    user_file: ?[]const u8 = null,
    max_bytes: usize = max_instruction_bytes,
    max_user_bytes: usize = max_user_profile_bytes,
};

pub fn resolveGlobalDir(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) error{OutOfMemory}!?[]u8 {
    if (environ_map.get("SIMPLEX_HOME")) |override| {
        if (override.len > 0) return try allocator.dupe(u8, override);
    }
    const home = environ_map.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return try std.fs.path.join(allocator, &.{ home, ".simplex" });
}

pub fn loadForWorkspace(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_prompt: []const u8,
    environ_map: *const std.process.Environ.Map,
) !LoadedInstructions {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    const global_dir = try resolveGlobalDir(allocator, environ_map);
    defer if (global_dir) |dir| allocator.free(dir);

    const extra_file = environ_map.get("SIMPLEX_AGENTS_FILE") orelse environ_map.get("SIMPLEX_INSTRUCTIONS_FILE");

    return load(allocator, io, base_prompt, .{
        .cwd = cwd,
        .global_dir = global_dir,
        .extra_file = extra_file,
    });
}

pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_prompt: []const u8,
    options: LoadOptions,
) !LoadedInstructions {
    var candidates: std.ArrayList([]u8) = .empty;
    defer {
        for (candidates.items) |path| allocator.free(path);
        candidates.deinit(allocator);
    }

    if (options.global_dir) |global_dir| {
        try collectDirCandidates(allocator, io, &candidates, global_dir);
    }

    if (options.personal_dir) |dir| {
        try collectDirCandidates(allocator, io, &candidates, dir);
    }
    if (options.cwd) |cwd| {
        const project_dirs = try collectProjectDirs(allocator, io, cwd);
        defer {
            for (project_dirs) |dir| allocator.free(dir);
            allocator.free(project_dirs);
        }
        for (project_dirs) |dir| {
            try collectDirCandidates(allocator, io, &candidates, dir);
        }
    }

    if (options.extra_file) |extra| {
        if (extra.len > 0) {
            try appendUniqueCandidate(allocator, io, &candidates, extra);
        }
    }

    var prompt: std.ArrayList(u8) = .empty;
    errdefer prompt.deinit(allocator);
    try prompt.appendSlice(allocator, base_prompt);

    var loaded_paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (loaded_paths.items) |path| allocator.free(path);
        loaded_paths.deinit(allocator);
    }

    var remaining = options.max_bytes;
    candidates: for (candidates.items) |path| {
        if (remaining == 0) break;
        for (options.excluded_paths) |excluded| {
            if (std.mem.eql(u8, path, excluded)) continue :candidates;
        }

        const raw = readFileCapped(allocator, io, path, remaining + 1) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        } orelse continue;
        defer allocator.free(raw);

        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) continue;

        const slice = if (trimmed.len > remaining)
            truncateUtf8(trimmed, remaining)
        else
            trimmed;

        try prompt.appendSlice(allocator, "\n\n# Instructions from ");
        try prompt.appendSlice(allocator, path);
        try prompt.appendSlice(allocator, "\n\n");
        try prompt.appendSlice(allocator, slice);

        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        try loaded_paths.append(allocator, owned_path);
        remaining -|= slice.len;
    }

    if (options.user_file) |user_path| {
        if (try formatUserProfile(allocator, io, user_path, options.max_user_bytes)) |section| {
            defer allocator.free(section);
            try prompt.appendSlice(allocator, section);
            try loaded_paths.ensureUnusedCapacity(allocator, 1);
            loaded_paths.appendAssumeCapacity(try allocator.dupe(u8, user_path));
        }
    }

    const system_prompt = try prompt.toOwnedSlice(allocator);
    errdefer allocator.free(system_prompt);
    return .{ .system_prompt = system_prompt, .paths = try loaded_paths.toOwnedSlice(allocator) };
}

pub fn loadForAssistant(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_prompt: []const u8,
    global_dir: ?[]const u8,
    assistant_dir: ?[]const u8,
    foreground_path: []const u8,
    configured_workspace: bool,
    environ_map: *const std.process.Environ.Map,
) !LoadedInstructions {
    const raw_extra = environ_map.get("SIMPLEX_AGENTS_FILE") orelse environ_map.get("SIMPLEX_INSTRUCTIONS_FILE");
    const extra = try resolveExtra(allocator, foreground_path, raw_extra);
    defer if (extra) |path| allocator.free(path);
    const user_file = if (assistant_dir) |dir|
        try std.fs.path.join(allocator, &.{ dir, "USER.md" })
    else
        null;
    defer if (user_file) |path| allocator.free(path);
    return load(allocator, io, base_prompt, .{
        .global_dir = global_dir,
        .personal_dir = if (configured_workspace) null else foreground_path,
        .cwd = if (configured_workspace) foreground_path else null,
        .extra_file = extra,
        .user_file = user_file,
    });
}

pub fn loadForWorker(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_prompt: []const u8,
    cwd: ?[]const u8,
    global_dir: ?[]const u8,
    state_dir: ?std.Io.Dir,
    environ_map: ?*const std.process.Environ.Map,
) !LoadedInstructions {
    const extra = if (environ_map) |env| try resolveExtra(allocator, cwd, env.get("SIMPLEX_WORKER_AGENTS_FILE")) else null;
    defer if (extra) |path| allocator.free(path);

    var excluded: std.ArrayList([]u8) = .empty;
    defer {
        for (excluded.items) |path| allocator.free(path);
        excluded.deinit(allocator);
    }
    if (global_dir) |global| {
        const personal = try std.fs.path.join(allocator, &.{ global, "assistant" });
        defer allocator.free(personal);
        try collectPersonalPaths(allocator, io, &excluded, personal);
    }
    if (state_dir) |dir| {
        var state_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (dir.realPath(io, &state_buf)) |len| {
            try collectPersonalPaths(allocator, io, &excluded, state_buf[0..len]);
        } else |_| {}
    }
    return load(allocator, io, base_prompt, .{
        .cwd = cwd,
        .global_dir = global_dir,
        .extra_file = extra,
        .excluded_paths = excluded.items,
    });
}

fn resolveExtra(allocator: std.mem.Allocator, cwd: ?[]const u8, raw: ?[]const u8) !?[]u8 {
    const path = raw orelse return null;
    if (path.len == 0) return null;
    if (std.fs.path.isAbsolute(path)) return try allocator.dupe(u8, path);
    return try std.fs.path.join(allocator, &.{ cwd orelse return null, path });
}

fn collectPersonalPaths(allocator: std.mem.Allocator, io: std.Io, paths: *std.ArrayList([]u8), dir: []const u8) !void {
    for ([_][]const u8{ "AGENTS.md", "AGENTS.local.md", "AGENTS.override.md" }) |name| {
        const path = try std.fs.path.join(allocator, &.{ dir, name });
        defer allocator.free(path);
        if (fileExistsNonEmpty(io, path)) try appendUniqueCandidate(allocator, io, paths, path);
    }
}

pub fn collectProjectDirs(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
) error{OutOfMemory}![][]u8 {
    var reversed: std.ArrayList([]u8) = .empty;
    errdefer {
        for (reversed.items) |dir| allocator.free(dir);
        reversed.deinit(allocator);
    }

    var found_git = false;
    var current: []const u8 = cwd;
    while (true) {
        try reversed.ensureUnusedCapacity(allocator, 1);
        reversed.appendAssumeCapacity(try allocator.dupe(u8, current));
        if (hasGitMarker(allocator, io, current)) {
            found_git = true;
            break;
        }
        const parent = std.fs.path.dirname(current) orelse break;
        if (std.mem.eql(u8, parent, current)) break;
        current = parent;
    }

    if (!found_git and reversed.items.len > 1) {
        for (reversed.items[1..]) |dir| allocator.free(dir);
        reversed.shrinkRetainingCapacity(1);
    }

    std.mem.reverse([]u8, reversed.items);
    return reversed.toOwnedSlice(allocator);
}

fn hasGitMarker(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) bool {
    const marker = std.fs.path.join(allocator, &.{ dir, ".git" }) catch return false;
    defer allocator.free(marker);
    std.Io.Dir.cwd().access(io, marker, .{}) catch return false;
    return true;
}

fn collectDirCandidates(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.ArrayList([]u8),
    dir: []const u8,
) error{OutOfMemory}!void {
    const override_path = try std.fs.path.join(allocator, &.{ dir, "AGENTS.override.md" });
    defer allocator.free(override_path);

    if (fileExistsNonEmpty(io, override_path)) {
        try appendUniqueCandidate(allocator, io, out, override_path);
    } else {
        const primary_path = try std.fs.path.join(allocator, &.{ dir, "AGENTS.md" });
        defer allocator.free(primary_path);
        if (fileExistsNonEmpty(io, primary_path)) {
            try appendUniqueCandidate(allocator, io, out, primary_path);
        }
    }

    const local_path = try std.fs.path.join(allocator, &.{ dir, "AGENTS.local.md" });
    defer allocator.free(local_path);
    if (fileExistsNonEmpty(io, local_path)) {
        try appendUniqueCandidate(allocator, io, out, local_path);
    }
}

fn appendUniqueCandidate(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.ArrayList([]u8),
    raw_path: []const u8,
) error{OutOfMemory}!void {
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const canonical = if (std.Io.Dir.cwd().realPathFile(io, raw_path, &real_buf)) |len|
        real_buf[0..len]
    else |_|
        raw_path;

    for (out.items) |existing| {
        if (std.mem.eql(u8, existing, canonical)) return;
    }
    const owned_path = try allocator.dupe(u8, canonical);
    errdefer allocator.free(owned_path);
    try out.append(allocator, owned_path);
}

fn fileExistsNonEmpty(io: std.Io, path: []const u8) bool {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return false;
    defer file.close(io);
    const stat = file.stat(io) catch return false;
    return stat.kind == .file and stat.size > 0;
}

pub fn readFileCapped(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    limit: usize,
) !?[]u8 {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir, error.AccessDenied => return null,
        else => return err,
    };
    defer file.close(io);

    const stat = file.stat(io) catch return null;
    if (stat.kind != .file) return null;

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var remaining = limit;
    while (remaining > 0) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        const take = @min(chunk.len, remaining);
        try out.writer.writeAll(chunk[0..take]);
        reader.interface.toss(take);
        remaining -= take;
    }

    return try out.toOwnedSlice();
}

pub fn truncateUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) : (end -= 1) {}
    return text[0..end];
}

test "loads global, repo-root, nested override, local, and extra AGENTS.md layers in precedence order" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.simplex");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/packages/app");
    try tmp.dir.createDirPath(io, "outside");

    try tmp.dir.writeFile(io, .{ .sub_path = "home/.simplex/AGENTS.md", .data = "global rule" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/AGENTS.md", .data = "repo root rule" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/AGENTS.local.md", .data = "repo local rule" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/packages/app/AGENTS.md", .data = "ignored by override" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/packages/app/AGENTS.override.md", .data = "nested override rule" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/extra.md", .data = "explicit extra rule" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    const global_dir = try std.fs.path.join(allocator, &.{ root, "home", ".simplex" });
    defer allocator.free(global_dir);
    const nested_cwd = try std.fs.path.join(allocator, &.{ root, "repo", "packages", "app" });
    defer allocator.free(nested_cwd);
    const extra_file = try std.fs.path.join(allocator, &.{ root, "outside", "extra.md" });
    defer allocator.free(extra_file);

    const loaded = try load(allocator, io, "BASE", .{
        .cwd = nested_cwd,
        .global_dir = global_dir,
        .extra_file = extra_file,
    });
    defer loaded.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 5), loaded.paths.len);
    try std.testing.expect(std.mem.endsWith(u8, loaded.paths[0], "home/.simplex/AGENTS.md"));
    try std.testing.expect(std.mem.endsWith(u8, loaded.paths[1], "repo/AGENTS.md"));
    try std.testing.expect(std.mem.endsWith(u8, loaded.paths[2], "repo/AGENTS.local.md"));
    try std.testing.expect(std.mem.endsWith(u8, loaded.paths[3], "repo/packages/app/AGENTS.override.md"));
    try std.testing.expect(std.mem.endsWith(u8, loaded.paths[4], "outside/extra.md"));

    const pos_global = std.mem.indexOf(u8, loaded.system_prompt, "global rule").?;
    const pos_repo = std.mem.indexOf(u8, loaded.system_prompt, "repo root rule").?;
    const pos_local = std.mem.indexOf(u8, loaded.system_prompt, "repo local rule").?;
    const pos_override = std.mem.indexOf(u8, loaded.system_prompt, "nested override rule").?;
    const pos_extra = std.mem.indexOf(u8, loaded.system_prompt, "explicit extra rule").?;

    try std.testing.expect(pos_global < pos_repo);
    try std.testing.expect(pos_repo < pos_local);
    try std.testing.expect(pos_local < pos_override);
    try std.testing.expect(pos_override < pos_extra);
    try std.testing.expect(std.mem.indexOf(u8, loaded.system_prompt, "ignored by override") == null);
}

test "does not walk above non-git cwd, deduplicates overlapping dirs, and enforces byte budget" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "parent/child");
    try tmp.dir.writeFile(io, .{ .sub_path = "parent/AGENTS.md", .data = "parent should not load without git" });
    try tmp.dir.writeFile(io, .{ .sub_path = "parent/child/AGENTS.md", .data = "0123456789abcdefghij" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    const child_cwd = try std.fs.path.join(allocator, &.{ root, "parent", "child" });
    defer allocator.free(child_cwd);

    const loaded = try load(allocator, io, "BASE", .{
        .cwd = child_cwd,
        .global_dir = child_cwd,
        .max_bytes = 10,
    });
    defer loaded.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), loaded.paths.len);
    try std.testing.expect(std.mem.indexOf(u8, loaded.system_prompt, "parent should not load") == null);
    try std.testing.expect(std.mem.indexOf(u8, loaded.system_prompt, "0123456789") != null);
    try std.testing.expect(std.mem.indexOf(u8, loaded.system_prompt, "abcdefghij") == null);
}

test "worker extras resolve against the target and cannot select personal instructions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = try tmp.dir.createDirPathOpen(io, "custom-state", .{});
    defer state.close(io);
    const repo = try tmp.dir.createDirPathOpen(io, "target", .{});
    defer repo.close(io);
    try state.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "Assistant personal content" });
    try repo.createDir(io, ".git", .default_dir);
    try repo.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "Worker target content" });
    try repo.writeFile(io, .{ .sub_path = "extra.md", .data = "Worker extra content" });
    var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = repo_buf[0..try repo.realPath(io, &repo_buf)];

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_WORKER_AGENTS_FILE", "extra.md");
    const with_extra = try loadForWorker(allocator, io, "BASE", target, null, state, &env);
    defer with_extra.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), with_extra.paths.len);
    try std.testing.expect(std.mem.endsWith(u8, with_extra.system_prompt, "Worker extra content"));

    try env.put("SIMPLEX_WORKER_AGENTS_FILE", "../custom-state/AGENTS.md");
    const without_personal = try loadForWorker(allocator, io, "BASE", target, null, state, &env);
    defer without_personal.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), without_personal.paths.len);
    try std.testing.expect(std.mem.endsWith(u8, without_personal.system_prompt, "Worker target content"));
}

test "loadForAssistant auto-injects assistant USER.md into foreground only and excludes it from workers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "assistant");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.writeFile(io, .{ .sub_path = "assistant/USER.md", .data = "Prefer concise answers and Zig 0.17.\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/AGENTS.md", .data = "Repo rule: run zig build test.\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const assistant_path = try std.fs.path.join(allocator, &.{ root_path, "assistant" });
    defer allocator.free(assistant_path);
    const workspace_path = try std.fs.path.join(allocator, &.{ root_path, "workspace" });
    defer allocator.free(workspace_path);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();

    const fg = try loadForAssistant(allocator, io, "BASE", null, assistant_path, workspace_path, true, &env);
    defer fg.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, fg.system_prompt, "Repo rule: run zig build test.") != null);
    try std.testing.expect(std.mem.indexOf(u8, fg.system_prompt, "# User profile from ") != null);
    try std.testing.expect(std.mem.indexOf(u8, fg.system_prompt, "Prefer concise answers and Zig 0.17.") != null);

    var assistant_dir = try tmp.dir.openDir(io, "assistant", .{});
    defer assistant_dir.close(io);
    const worker = try loadForWorker(allocator, io, "WORKER", workspace_path, null, assistant_dir, &env);
    defer worker.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, worker.system_prompt, "Repo rule: run zig build test.") != null);
    try std.testing.expect(std.mem.indexOf(u8, worker.system_prompt, "Prefer concise answers") == null);
}
