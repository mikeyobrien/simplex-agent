const std = @import("std");
const store_mod = @import("store.zig");
const isolation = @import("isolation.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;
const Store = store_mod.Store;

const git_stdout_limit: usize = 512 * 1024;
const git_stderr_limit: usize = 64 * 1024;
const default_git_timeout_secs: i64 = 20;
const fetch_git_timeout_secs: i64 = 20;
const max_measure_depth: usize = 64;

pub const CleanupStatus = enum {
    removed,
    skipped_active,
    skipped_dirty,
    skipped_unpushed,
    skipped_invalid_path,
    failed,
};

pub const CleanupResult = struct {
    status: CleanupStatus,
    reclaimed_bytes: u64 = 0,
    branch_deleted: bool = false,
};

pub const CleanupOptions = struct {
    dry_run: bool = false,
    include_local_merged: bool = false,
    allow_cancelled_base_commit: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
    prune_after_remove: bool = true,
    keep_branch: bool = false,
    guard: ?RemovalGuard = null,
};

pub const SweepOptions = struct {
    dry_run: bool = false,
    fetch: bool = true,
    include_local_merged: bool = false,
    environ_map: ?*const std.process.Environ.Map = null,
    extra_active_paths: []const []const u8 = &.{},
    guard: ?RemovalGuard = null,
};

pub const RemovalGuard = struct {
    context: *anyopaque,
    lock: *const fn (*anyopaque) void,
    unlock: *const fn (*anyopaque) void,
    is_active_locked: *const fn (*anyopaque, []const u8) bool,
};

pub const SweepSummary = struct {
    dry_run: bool = false,
    removed: usize = 0,
    reclaimed_bytes: u64 = 0,
    branches_deleted: usize = 0,
    skipped_active: usize = 0,
    skipped_dirty: usize = 0,
    skipped_unpushed: usize = 0,
    skipped_invalid_path: usize = 0,
    failed: usize = 0,
    repos_fetched: usize = 0,
    repos_fetch_failed: usize = 0,
    repos_pruned: usize = 0,
};

pub fn tryCleanupJobWorktree(
    allocator: Allocator,
    io: Io,
    assistant_dir: []const u8,
    repo_root: ?[]const u8,
    worktree_path: []const u8,
    branch_name: ?[]const u8,
    active_paths: []const []const u8,
) CleanupResult {
    return tryCleanupJobWorktreeWithOptions(
        allocator,
        io,
        assistant_dir,
        repo_root,
        worktree_path,
        branch_name,
        active_paths,
        .{},
    );
}

pub fn tryCleanupJobWorktreeWithOptions(
    allocator: Allocator,
    io: Io,
    assistant_dir: []const u8,
    repo_root: ?[]const u8,
    worktree_path: []const u8,
    branch_name: ?[]const u8,
    active_paths: []const []const u8,
    opts: CleanupOptions,
) CleanupResult {
    if (assistant_dir.len == 0 or worktree_path.len == 0) {
        return .{ .status = .skipped_invalid_path };
    }
    if (std.mem.indexOfScalar(u8, assistant_dir, 0) != null or std.mem.indexOfScalar(u8, worktree_path, 0) != null) {
        return .{ .status = .skipped_invalid_path };
    }
    if (!std.fs.path.isAbsolute(worktree_path) or hasTraversalComponent(worktree_path)) {
        return .{ .status = .skipped_invalid_path };
    }

    const worktrees_root_raw = std.fs.path.join(allocator, &.{ assistant_dir, "worktrees" }) catch {
        return .{ .status = .failed };
    };
    defer allocator.free(worktrees_root_raw);

    const root_info = Dir.cwd().statFile(io, worktrees_root_raw, .{ .follow_symlinks = false }) catch return .{ .status = .skipped_invalid_path };
    if (root_info.kind != .directory) return .{ .status = .skipped_invalid_path };
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const canonical_root = resolveCanonicalPath(io, worktrees_root_raw, &root_buf) orelse {
        return .{ .status = .skipped_invalid_path };
    };

    const trimmed_wt = trimTrailingSep(worktree_path);
    const recorded_parent = std.fs.path.dirname(trimmed_wt) orelse return .{ .status = .skipped_invalid_path };
    if (!std.mem.eql(u8, recorded_parent, canonical_root) and !std.mem.eql(u8, recorded_parent, worktrees_root_raw)) {
        return .{ .status = .skipped_invalid_path };
    }

    const wt_stat = Dir.cwd().statFile(io, trimmed_wt, .{ .follow_symlinks = false }) catch {
        return .{ .status = .skipped_invalid_path };
    };
    if (wt_stat.kind != .directory) {
        return .{ .status = .skipped_invalid_path };
    }

    var wt_buf: [std.fs.max_path_bytes]u8 = undefined;
    const canonical_wt = resolveCanonicalPath(io, trimmed_wt, &wt_buf) orelse {
        return .{ .status = .skipped_invalid_path };
    };
    if (!std.mem.eql(u8, std.fs.path.dirname(canonical_wt) orelse "", canonical_root) or
        !std.mem.eql(u8, std.fs.path.basename(trimmed_wt), std.fs.path.basename(canonical_wt)))
    {
        return .{ .status = .skipped_invalid_path };
    }

    if (repo_root) |root| {
        const trimmed_repo = trimTrailingSep(root);
        if (std.mem.eql(u8, trimmed_repo, canonical_wt) or std.mem.eql(u8, trimmed_repo, trimmed_wt)) {
            return .{ .status = .skipped_invalid_path };
        }
        var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (resolveCanonicalPath(io, trimmed_repo, &repo_buf)) |canonical_repo| {
            if (std.mem.eql(u8, canonical_repo, canonical_wt)) {
                return .{ .status = .skipped_invalid_path };
            }
        }
    }

    if (!hasLinkedWorktreeGitFile(allocator, io, canonical_wt)) {
        return .{ .status = .skipped_invalid_path };
    }

    if (isPathInList(io, trimmed_wt, canonical_wt, active_paths)) {
        return .{ .status = .skipped_active };
    }

    if (opts.guard) |guard| guard.lock(guard.context);
    defer if (opts.guard) |guard| guard.unlock(guard.context);
    if (opts.guard) |guard| if (guard.is_active_locked(guard.context, canonical_wt)) return .{ .status = .skipped_active };

    const git_dir = runGitStdoutTrimmed(
        allocator,
        io,
        opts.environ_map,
        &.{ "git", "-C", canonical_wt, "rev-parse", "--path-format=absolute", "--git-dir" },
        default_git_timeout_secs,
    ) orelse return .{ .status = .failed };
    defer allocator.free(git_dir);

    const git_common_dir = runGitStdoutTrimmed(
        allocator,
        io,
        opts.environ_map,
        &.{ "git", "-C", canonical_wt, "rev-parse", "--path-format=absolute", "--git-common-dir" },
        default_git_timeout_secs,
    ) orelse return .{ .status = .failed };
    defer allocator.free(git_common_dir);

    if (git_dir.len == 0 or git_common_dir.len == 0) {
        return .{ .status = .failed };
    }
    if (pathsMatch(io, git_dir, git_common_dir)) {
        return .{ .status = .skipped_invalid_path };
    }

    if (repo_root) |root| {
        const expected_common = runGitStdoutTrimmed(allocator, io, opts.environ_map, &.{ "git", "-C", root, "rev-parse", "--path-format=absolute", "--git-common-dir" }, default_git_timeout_secs) orelse return .{ .status = .skipped_invalid_path };
        defer allocator.free(expected_common);
        if (!pathsMatch(io, expected_common, git_common_dir)) return .{ .status = .skipped_invalid_path };
    }

    const status_out = runGitCapture(
        allocator,
        io,
        opts.environ_map,
        &.{ "git", "-C", canonical_wt, "status", "--porcelain", "--untracked-files=all", "--ignored=matching", "--ignore-submodules=none" },
        default_git_timeout_secs,
    ) orelse return .{ .status = .failed };
    defer allocator.free(status_out.stdout);
    if (!status_out.succeeded()) {
        return .{ .status = .failed };
    }
    if (status_out.stdout.len != 0) {
        return .{ .status = .skipped_dirty };
    }

    const index_out = runGitCapture(
        allocator,
        io,
        opts.environ_map,
        &.{ "git", "-C", canonical_wt, "ls-files", "-v", "-z" },
        default_git_timeout_secs,
    ) orelse return .{ .status = .failed };
    defer allocator.free(index_out.stdout);
    if (!index_out.succeeded()) return .{ .status = .failed };
    if (index_out.stdout.len != 0) {
        if (index_out.stdout[index_out.stdout.len - 1] != 0) return .{ .status = .failed };
        var entries = std.mem.splitScalar(u8, index_out.stdout[0 .. index_out.stdout.len - 1], 0);
        while (entries.next()) |entry| {
            if (!std.mem.startsWith(u8, entry, "H ")) return .{ .status = .skipped_dirty };
        }
    }

    const head_sha = runGitStdoutTrimmed(
        allocator,
        io,
        opts.environ_map,
        &.{ "git", "-C", canonical_wt, "rev-parse", "--verify", "HEAD" },
        default_git_timeout_secs,
    ) orelse return .{ .status = .failed };
    defer allocator.free(head_sha);
    if (head_sha.len < 7) {
        return .{ .status = .failed };
    }

    const head_is_pushed = isCommitOnAnyRemoteBranch(allocator, io, opts.environ_map, git_common_dir, head_sha) orelse {
        return .{ .status = .failed };
    };

    var commits_safe = head_is_pushed;
    if (!commits_safe and opts.include_local_merged) {
        commits_safe = isAncestorOfPrimaryLocalRef(allocator, io, opts.environ_map, git_common_dir, head_sha);
    }
    if (!commits_safe) {
        if (opts.allow_cancelled_base_commit) |base_commit| {
            if (base_commit.len >= 7 and std.mem.eql(u8, head_sha, base_commit)) {
                if (isAncestorOfPrimaryLocalRef(allocator, io, opts.environ_map, git_common_dir, head_sha)) {
                    commits_safe = true;
                }
            }
        }
    }
    if (!commits_safe) {
        return .{ .status = .skipped_unpushed };
    }

    const detected_branch = runGitStdoutTrimmed(
        allocator,
        io,
        opts.environ_map,
        &.{ "git", "-C", canonical_wt, "symbolic-ref", "--short", "-q", "HEAD" },
        default_git_timeout_secs,
    );
    defer if (detected_branch) |b| allocator.free(b);

    const target_branch: ?[]const u8 = if (detected_branch) |b|
        (if (b.len > 0) b else branch_name)
    else
        branch_name;

    if (branch_name) |expected| {
        if (detected_branch == null or !std.mem.eql(u8, detected_branch.?, expected)) return .{ .status = .skipped_invalid_path };
    }
    const can_delete_branch = if (opts.keep_branch) false else if (target_branch) |branch|
        canSafelyDeleteWorktreeBranch(allocator, io, opts.environ_map, git_common_dir, branch, head_sha)
    else
        false;

    const reclaimed_bytes = measureDirBytes(io, canonical_wt, 0);

    if (opts.dry_run) {
        return .{
            .status = .removed,
            .reclaimed_bytes = reclaimed_bytes,
            .branch_deleted = can_delete_branch,
        };
    }

    const remove_res = runGitCapture(
        allocator,
        io,
        opts.environ_map,
        &.{ "git", "-C", git_common_dir, "worktree", "remove", canonical_wt },
        default_git_timeout_secs,
    ) orelse return .{ .status = .failed };
    defer allocator.free(remove_res.stdout);
    if (!remove_res.succeeded()) {
        return .{ .status = .failed };
    }

    var branch_deleted = false;
    if (can_delete_branch) {
        if (target_branch) |branch| {
            const del_res = runGitCapture(
                allocator,
                io,
                opts.environ_map,
                &.{ "git", "-C", git_common_dir, "branch", "-D", branch },
                default_git_timeout_secs,
            );
            if (del_res) |res| {
                defer allocator.free(res.stdout);
                branch_deleted = res.succeeded();
            }
        }
    }

    if (opts.prune_after_remove) {
        if (runGitCapture(
            allocator,
            io,
            opts.environ_map,
            &.{ "git", "-C", git_common_dir, "worktree", "prune" },
            default_git_timeout_secs,
        )) |prune_res| {
            allocator.free(prune_res.stdout);
        }
    }

    return .{
        .status = .removed,
        .reclaimed_bytes = reclaimed_bytes,
        .branch_deleted = branch_deleted,
    };
}

const JobMeta = struct {
    worktree_path: []u8,
    repo_root: ?[]u8 = null,
    branch_name: ?[]u8 = null,
    cancelled_base_commit: ?[]u8 = null,

    fn deinit(self: JobMeta, allocator: Allocator) void {
        allocator.free(self.worktree_path);
        if (self.repo_root) |root| allocator.free(root);
        if (self.branch_name) |b| allocator.free(b);
        if (self.cancelled_base_commit) |c| allocator.free(c);
    }
};

const RepoGroup = struct {
    git_common_dir: []u8,
    candidates: std.ArrayList([]u8) = .empty,

    fn deinit(self: *RepoGroup, allocator: Allocator) void {
        allocator.free(self.git_common_dir);
        for (self.candidates.items) |path| allocator.free(path);
        self.candidates.deinit(allocator);
    }
};

pub fn collectActiveWorktreePaths(
    allocator: Allocator,
    store: *Store,
    extra_active_job_ids: []const []const u8,
) Allocator.Error![][]u8 {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }

    store.mutex.lockUncancelable(store.io);
    defer store.mutex.unlock(store.io);

    for (store.jobs.items) |*j| {
        const wt = j.boundary.worktreePath();
        if (wt.len == 0) continue;
        var active = j.state.isActive();
        if (!active) {
            for (extra_active_job_ids) |job_id| {
                if (std.mem.eql(u8, j.id, job_id)) {
                    active = true;
                    break;
                }
            }
        }
        if (active) {
            try paths.ensureUnusedCapacity(allocator, 1);
            paths.appendAssumeCapacity(try allocator.dupe(u8, wt));
        }
    }
    return paths.toOwnedSlice(allocator);
}

pub fn freeOwnedStringSlice(allocator: Allocator, items: [][]u8) void {
    for (items) |item| allocator.free(item);
    if (items.len > 0) allocator.free(items);
}

pub fn sweepWorktrees(
    allocator: Allocator,
    io: Io,
    assistant_dir: []const u8,
    store: ?*Store,
    opts: SweepOptions,
) !SweepSummary {
    var summary: SweepSummary = .{ .dry_run = opts.dry_run };
    if (assistant_dir.len == 0 or std.mem.indexOfScalar(u8, assistant_dir, 0) != null) {
        return summary;
    }

    const worktrees_root_raw = try std.fs.path.join(allocator, &.{ assistant_dir, "worktrees" });
    defer allocator.free(worktrees_root_raw);

    var worktrees_dir = Dir.openDirAbsolute(io, worktrees_root_raw, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return summary,
        else => return err,
    };
    defer worktrees_dir.close(io);

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const canonical_root = root_buf[0..(worktrees_dir.realPath(io, &root_buf) catch return summary)];

    var active_owned: std.ArrayList([]u8) = .empty;
    defer {
        for (active_owned.items) |p| allocator.free(p);
        active_owned.deinit(allocator);
    }

    var job_metas: std.ArrayList(JobMeta) = .empty;
    defer {
        for (job_metas.items) |m| m.deinit(allocator);
        job_metas.deinit(allocator);
    }

    if (store) |s| {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);

        for (s.jobs.items) |*j| {
            const wt = j.boundary.worktreePath();
            if (wt.len == 0) continue;
            if (j.state.isActive() or j.state == .delivery_blocked) {
                try active_owned.ensureUnusedCapacity(allocator, 1);
                active_owned.appendAssumeCapacity(try allocator.dupe(u8, wt));
            }
            const branch = j.boundary.branchName();
            const is_cancelled = j.state == .failed and std.mem.eql(u8, j.outcome, "Cancelled.");
            const base_commit: ?[]const u8 = if (is_cancelled)
                (if (j.target) |t| t.baseCommit else null)
            else
                null;
            if (isolation.isManagedWorktreeBranch(j.id, branch) and j.target != null and std.mem.eql(u8, std.fs.path.basename(wt), j.id)) {
                const repo_copy = if (j.target) |target| try allocator.dupe(u8, target.repo) else null;
                errdefer if (repo_copy) |repo| allocator.free(repo);
                const wt_copy = try allocator.dupe(u8, wt);
                errdefer allocator.free(wt_copy);
                const branch_copy = if (branch.len > 0) try allocator.dupe(u8, branch) else null;
                errdefer if (branch_copy) |b| allocator.free(b);
                const base_copy = if (base_commit) |c| try allocator.dupe(u8, c) else null;
                errdefer if (base_copy) |c| allocator.free(c);
                try job_metas.append(allocator, .{
                    .worktree_path = wt_copy,
                    .repo_root = repo_copy,
                    .branch_name = branch_copy,
                    .cancelled_base_commit = base_copy,
                });
            }
        }
    }

    var active_refs: std.ArrayList([]const u8) = .empty;
    defer active_refs.deinit(allocator);
    try active_refs.ensureTotalCapacity(allocator, active_owned.items.len + opts.extra_active_paths.len);
    for (active_owned.items) |p| active_refs.appendAssumeCapacity(p);
    for (opts.extra_active_paths) |p| active_refs.appendAssumeCapacity(p);

    var groups: std.ArrayList(RepoGroup) = .empty;
    defer {
        for (groups.items) |*g| g.deinit(allocator);
        groups.deinit(allocator);
    }

    var iter = worktrees_dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.name.len == 0) continue;
        const entry_stat = worktrees_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch {
            summary.skipped_invalid_path += 1;
            continue;
        };
        if (entry_stat.kind != .directory) {
            summary.skipped_invalid_path += 1;
            continue;
        }

        const candidate = try std.fs.path.join(allocator, &.{ canonical_root, entry.name });
        defer allocator.free(candidate);

        var cand_buf: [std.fs.max_path_bytes]u8 = undefined;
        const canonical_cand = resolveCanonicalPath(io, candidate, &cand_buf) orelse {
            summary.skipped_invalid_path += 1;
            continue;
        };
        if (!std.mem.eql(u8, candidate, canonical_cand)) {
            summary.skipped_invalid_path += 1;
            continue;
        }

        if (isPathInList(io, candidate, canonical_cand, active_refs.items)) {
            summary.skipped_active += 1;
            continue;
        }

        if ((store != null and findJobMeta(job_metas.items, canonical_cand) == null) or
            !hasLinkedWorktreeGitFile(allocator, io, canonical_cand))
        {
            summary.skipped_invalid_path += 1;
            continue;
        }

        const git_dir = runGitStdoutTrimmed(
            allocator,
            io,
            opts.environ_map,
            &.{ "git", "-C", canonical_cand, "rev-parse", "--path-format=absolute", "--git-dir" },
            default_git_timeout_secs,
        ) orelse {
            summary.failed += 1;
            continue;
        };
        defer allocator.free(git_dir);

        const git_common_dir = runGitStdoutTrimmed(
            allocator,
            io,
            opts.environ_map,
            &.{ "git", "-C", canonical_cand, "rev-parse", "--path-format=absolute", "--git-common-dir" },
            default_git_timeout_secs,
        ) orelse {
            summary.failed += 1;
            continue;
        };
        defer allocator.free(git_common_dir);

        if (git_dir.len == 0 or git_common_dir.len == 0) {
            summary.failed += 1;
            continue;
        }
        if (pathsMatch(io, git_dir, git_common_dir)) {
            summary.skipped_invalid_path += 1;
            continue;
        }

        var group_idx: ?usize = null;
        for (groups.items, 0..) |*g, idx| {
            if (pathsMatch(io, g.git_common_dir, git_common_dir)) {
                group_idx = idx;
                break;
            }
        }
        if (group_idx == null) {
            try groups.ensureUnusedCapacity(allocator, 1);
            groups.appendAssumeCapacity(.{ .git_common_dir = try allocator.dupe(u8, git_common_dir) });
            group_idx = groups.items.len - 1;
        }
        try groups.items[group_idx.?].candidates.ensureUnusedCapacity(allocator, 1);
        groups.items[group_idx.?].candidates.appendAssumeCapacity(try allocator.dupe(u8, canonical_cand));
    }

    for (groups.items) |*group| {
        if (opts.fetch) {
            const remotes = runGitStdoutTrimmed(
                allocator,
                io,
                opts.environ_map,
                &.{ "git", "-C", group.git_common_dir, "remote" },
                default_git_timeout_secs,
            );
            if (remotes) |r| {
                defer allocator.free(r);
                if (r.len > 0) {
                    if (runGitFetchPrune(allocator, io, opts.environ_map, group.git_common_dir)) {
                        summary.repos_fetched += 1;
                    } else {
                        summary.repos_fetch_failed += 1;
                    }
                }
            }
        }

        var removed_in_repo: usize = 0;
        for (group.candidates.items) |wt_path| {
            const meta = findJobMeta(job_metas.items, wt_path);
            const result = tryCleanupJobWorktreeWithOptions(
                allocator,
                io,
                assistant_dir,
                if (meta) |m| m.repo_root else null,
                wt_path,
                if (meta) |m| m.branch_name else null,
                active_refs.items,
                .{
                    .dry_run = opts.dry_run,
                    .include_local_merged = opts.include_local_merged,
                    .allow_cancelled_base_commit = if (meta) |m| m.cancelled_base_commit else null,
                    .environ_map = opts.environ_map,
                    .prune_after_remove = false,
                    .keep_branch = meta != null,
                    .guard = opts.guard,
                },
            );
            switch (result.status) {
                .removed => {
                    summary.removed += 1;
                    summary.reclaimed_bytes +|= result.reclaimed_bytes;
                    if (result.branch_deleted) summary.branches_deleted += 1;
                    removed_in_repo += 1;
                },
                .skipped_active => summary.skipped_active += 1,
                .skipped_dirty => summary.skipped_dirty += 1,
                .skipped_unpushed => summary.skipped_unpushed += 1,
                .skipped_invalid_path => summary.skipped_invalid_path += 1,
                .failed => summary.failed += 1,
            }
        }

        if (!opts.dry_run and removed_in_repo > 0) {
            if (runGitCapture(
                allocator,
                io,
                opts.environ_map,
                &.{ "git", "-C", group.git_common_dir, "worktree", "prune" },
                default_git_timeout_secs,
            )) |prune_res| {
                defer allocator.free(prune_res.stdout);
                if (prune_res.succeeded()) summary.repos_pruned += 1;
            }
        }
    }

    return summary;
}

pub fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    const kb: f64 = 1024.0;
    const mb: f64 = kb * 1024.0;
    const gb: f64 = mb * 1024.0;
    const val: f64 = @floatFromInt(bytes);
    if (val >= gb) {
        return std.fmt.bufPrint(buf, "{d:.2} GB", .{val / gb}) catch "0 B";
    } else if (val >= mb) {
        return std.fmt.bufPrint(buf, "{d:.2} MB", .{val / mb}) catch "0 B";
    } else if (val >= kb) {
        return std.fmt.bufPrint(buf, "{d:.1} KB", .{val / kb}) catch "0 B";
    } else {
        return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "0 B";
    }
}

pub fn formatSummaryHuman(allocator: Allocator, summary: SweepSummary) Allocator.Error![]u8 {
    var size_buf: [64]u8 = undefined;
    const size_str = formatBytes(&size_buf, summary.reclaimed_bytes);
    const verb: []const u8 = if (summary.dry_run) "would remove" else "removed";
    const reclaim_verb: []const u8 = if (summary.dry_run) "would reclaim" else "reclaimed";
    const prefix: []const u8 = if (summary.dry_run) "Worktree GC (dry-run)" else "Worktree GC";
    const wt_word: []const u8 = if (summary.removed == 1) "worktree" else "worktrees";

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(
        allocator,
        "{s}: {s} {d} {s}, {s} {s}",
        .{ prefix, verb, summary.removed, wt_word, reclaim_verb, size_str },
    );
    if (summary.branches_deleted > 0) {
        const br_word: []const u8 = if (summary.branches_deleted == 1) "branch" else "branches";
        const br_verb: []const u8 = if (summary.dry_run) "would delete" else "deleted";
        try out.print(allocator, ", {s} {d} merged {s}", .{ br_verb, summary.branches_deleted, br_word });
    }
    try out.print(
        allocator,
        " (skipped: {d} active, {d} dirty, {d} unpushed",
        .{ summary.skipped_active, summary.skipped_dirty, summary.skipped_unpushed },
    );
    if (summary.skipped_invalid_path > 0) {
        try out.print(allocator, ", {d} invalid", .{summary.skipped_invalid_path});
    }
    if (summary.failed > 0) {
        try out.print(allocator, ", {d} failed", .{summary.failed});
    }
    try out.appendSlice(allocator, ").\n");
    return out.toOwnedSlice(allocator);
}

pub fn formatSummaryJson(allocator: Allocator, summary: SweepSummary) Allocator.Error![]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(allocator);
    const encoded = try std.json.Stringify.valueAlloc(allocator, .{
        .ok = true,
        .op = "gc",
        .dry_run = summary.dry_run,
        .removed = summary.removed,
        .reclaimed_bytes = summary.reclaimed_bytes,
        .branches_deleted = summary.branches_deleted,
        .skipped_active = summary.skipped_active,
        .skipped_dirty = summary.skipped_dirty,
        .skipped_unpushed = summary.skipped_unpushed,
        .skipped_invalid_path = summary.skipped_invalid_path,
        .failed = summary.failed,
        .repos_fetched = summary.repos_fetched,
        .repos_fetch_failed = summary.repos_fetch_failed,
        .repos_pruned = summary.repos_pruned,
    }, .{});
    defer allocator.free(encoded);
    try line.appendSlice(allocator, encoded);
    try line.append(allocator, '\n');
    return line.toOwnedSlice(allocator);
}

fn findJobMeta(metas: []const JobMeta, canonical_wt: []const u8) ?JobMeta {
    for (metas) |m| {
        if (std.mem.eql(u8, m.worktree_path, canonical_wt)) return m;
    }
    return null;
}

fn hasTraversalComponent(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, std.fs.path.sep);
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return true;
    }
    return false;
}

fn trimTrailingSep(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == std.fs.path.sep) {
        end -= 1;
    }
    return path[0..end];
}

fn resolveCanonicalPath(io: Io, path: []const u8, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    const n = Dir.cwd().realPathFile(io, path, buf) catch return null;
    return trimTrailingSep(buf[0..n]);
}

pub fn pathsMatch(io: Io, a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const ta = trimTrailingSep(a);
    const tb = trimTrailingSep(b);
    if (std.mem.eql(u8, ta, tb)) return true;
    var buf_a: [std.fs.max_path_bytes]u8 = undefined;
    var buf_b: [std.fs.max_path_bytes]u8 = undefined;
    const ra = resolveCanonicalPath(io, ta, &buf_a) orelse ta;
    const rb = resolveCanonicalPath(io, tb, &buf_b) orelse tb;
    return std.mem.eql(u8, ra, rb);
}

fn isPathInList(io: Io, raw_wt: []const u8, canonical_wt: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        const trimmed = trimTrailingSep(item);
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, raw_wt) or std.mem.eql(u8, trimmed, canonical_wt)) return true;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (resolveCanonicalPath(io, trimmed, &buf)) |canonical_item| {
            if (std.mem.eql(u8, canonical_item, canonical_wt)) return true;
        }
    }
    return false;
}

fn hasLinkedWorktreeGitFile(allocator: Allocator, io: Io, wt_path: []const u8) bool {
    const dot_git = std.fs.path.join(allocator, &.{ wt_path, ".git" }) catch return false;
    defer allocator.free(dot_git);
    const stat = Dir.cwd().statFile(io, dot_git, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .file;
}

fn measureDirBytes(io: Io, path: []const u8, depth: usize) u64 {
    if (depth >= max_measure_depth) return 0;
    var dir = Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return 0;
    defer dir.close(io);
    return measureOpenDirBytes(io, dir, depth);
}

fn measureOpenDirBytes(io: Io, dir: Dir, depth: usize) u64 {
    if (depth >= max_measure_depth) return 0;
    var total: u64 = 0;
    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        switch (stat.kind) {
            .file => total +|= stat.size,
            .directory => {
                var child = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
                defer child.close(io);
                total +|= measureOpenDirBytes(io, child, depth + 1);
            },
            else => {},
        }
    }
    return total;
}

const GitCapture = struct {
    term: std.process.Child.Term,
    stdout: []u8,

    fn succeeded(self: GitCapture) bool {
        return self.term == .exited and self.term.exited == 0;
    }
};

fn runGitCapture(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    argv: []const []const u8,
    timeout_secs: i64,
) ?GitCapture {
    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .environ_map = environ_map,
        .stdout_limit = .limited(git_stdout_limit),
        .stderr_limit = .limited(git_stderr_limit),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_secs), .clock = .awake } },
    }) catch return null;
    allocator.free(result.stderr);
    return .{ .term = result.term, .stdout = result.stdout };
}

fn runGitStdoutTrimmed(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    argv: []const []const u8,
    timeout_secs: i64,
) ?[]u8 {
    const capture = runGitCapture(allocator, io, environ_map, argv, timeout_secs) orelse return null;
    defer allocator.free(capture.stdout);
    if (!capture.succeeded()) return null;
    const trimmed = std.mem.trim(u8, capture.stdout, " \t\r\n");
    return allocator.dupe(u8, trimmed) catch null;
}

fn runGitFetchPrune(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    git_common_dir: []const u8,
) bool {
    var owned_env: ?std.process.Environ.Map = null;
    defer if (owned_env) |*m| m.deinit();

    const effective_env: ?*const std.process.Environ.Map = if (environ_map) |map| blk: {
        var cloned = map.clone(allocator) catch break :blk map;
        cloned.put("GIT_TERMINAL_PROMPT", "0") catch {};
        owned_env = cloned;
        break :blk &owned_env.?;
    } else null;

    const capture = runGitCapture(
        allocator,
        io,
        effective_env,
        &.{ "git", "-c", "credential.interactive=never", "-C", git_common_dir, "fetch", "--prune", "--quiet" },
        fetch_git_timeout_secs,
    ) orelse return false;
    defer allocator.free(capture.stdout);
    return capture.succeeded();
}

fn isCommitOnAnyRemoteBranch(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    git_common_dir: []const u8,
    commit_or_ref: []const u8,
) ?bool {
    const capture = runGitCapture(
        allocator,
        io,
        environ_map,
        &.{ "git", "-C", git_common_dir, "branch", "-r", "--contains", commit_or_ref },
        default_git_timeout_secs,
    ) orelse return null;
    defer allocator.free(capture.stdout);
    if (!capture.succeeded()) return null;
    return std.mem.trim(u8, capture.stdout, " \t\r\n").len > 0;
}

fn isAncestorOfRef(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    git_common_dir: []const u8,
    ancestor: []const u8,
    descendant_ref: []const u8,
) bool {
    const verify = runGitCapture(
        allocator,
        io,
        environ_map,
        &.{ "git", "-C", git_common_dir, "rev-parse", "--verify", "--quiet", descendant_ref },
        default_git_timeout_secs,
    ) orelse return false;
    allocator.free(verify.stdout);
    if (!verify.succeeded()) return false;

    const check = runGitCapture(
        allocator,
        io,
        environ_map,
        &.{ "git", "-C", git_common_dir, "merge-base", "--is-ancestor", ancestor, descendant_ref },
        default_git_timeout_secs,
    ) orelse return false;
    allocator.free(check.stdout);
    return check.succeeded();
}

fn isAncestorOfPrimaryLocalRef(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    git_common_dir: []const u8,
    commit_sha: []const u8,
) bool {
    for ([_][]const u8{ "HEAD", "refs/heads/main", "refs/heads/master" }) |ref| {
        if (isAncestorOfRef(allocator, io, environ_map, git_common_dir, commit_sha, ref)) {
            return true;
        }
    }
    return false;
}

fn isAncestorOfUpstreamDefaultRef(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    git_common_dir: []const u8,
    branch_or_commit: []const u8,
) bool {
    for ([_][]const u8{ "refs/remotes/origin/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master" }) |ref| {
        if (isAncestorOfRef(allocator, io, environ_map, git_common_dir, branch_or_commit, ref)) {
            return true;
        }
    }

    const remote_heads = runGitCapture(
        allocator,
        io,
        environ_map,
        &.{ "git", "-C", git_common_dir, "for-each-ref", "--format=%(refname)", "refs/remotes/*/HEAD" },
        default_git_timeout_secs,
    ) orelse return false;
    defer allocator.free(remote_heads.stdout);
    if (!remote_heads.succeeded()) return false;

    var lines = std.mem.splitScalar(u8, remote_heads.stdout, '\n');
    while (lines.next()) |raw_line| {
        const ref = std.mem.trim(u8, raw_line, " \t\r\n");
        if (ref.len == 0) continue;
        if (isAncestorOfRef(allocator, io, environ_map, git_common_dir, branch_or_commit, ref)) {
            return true;
        }
    }
    return false;
}

fn canSafelyDeleteWorktreeBranch(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    git_common_dir: []const u8,
    branch: []const u8,
    expected_head_sha: []const u8,
) bool {
    if (!std.mem.startsWith(u8, branch, "simplex/dlg_")) return false;

    const full_ref = std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch}) catch return false;
    defer allocator.free(full_ref);

    const branch_sha = runGitStdoutTrimmed(
        allocator,
        io,
        environ_map,
        &.{ "git", "-C", git_common_dir, "rev-parse", "--verify", "--quiet", full_ref },
        default_git_timeout_secs,
    ) orelse return false;
    defer allocator.free(branch_sha);

    if (!std.mem.eql(u8, branch_sha, expected_head_sha)) return false;

    const on_remote = isCommitOnAnyRemoteBranch(allocator, io, environ_map, git_common_dir, branch) orelse false;
    if (!on_remote) return false;

    return isAncestorOfUpstreamDefaultRef(allocator, io, environ_map, git_common_dir, branch);
}

fn testRunGit(allocator: Allocator, io: Io, argv: []const []const u8) ![]u8 {
    const res = try std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(git_stdout_limit),
        .stderr_limit = .limited(git_stderr_limit),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
    });
    defer allocator.free(res.stderr);
    errdefer allocator.free(res.stdout);
    if (res.term != .exited or res.term.exited != 0) {
        return error.TestGitCommandFailed;
    }
    return res.stdout;
}

fn testGit(allocator: Allocator, io: Io, argv: []const []const u8) !void {
    const out = try testRunGit(allocator, io, argv);
    allocator.free(out);
}

fn testBranchExists(allocator: Allocator, io: Io, repo_path: []const u8, branch: []const u8) !bool {
    const ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch});
    defer allocator.free(ref);
    const res = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "-C", repo_path, "show-ref", "--verify", "--quiet", ref },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    });
    allocator.free(res.stdout);
    allocator.free(res.stderr);
    return res.term == .exited and res.term.exited == 0;
}

fn testPathExists(io: Io, path: []const u8) bool {
    _ = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

const TestGitEnv = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    assistant_dir: []u8,
    worktrees_dir: []u8,
    origin_dir: []u8,
    repo_dir: []u8,
    base_commit: []u8,

    fn init(allocator: Allocator, io: Io) !TestGitEnv {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = try allocator.dupe(u8, root_buf[0..try tmp.dir.realPath(io, &root_buf)]);
        errdefer allocator.free(root);

        try tmp.dir.createDirPath(io, "assistant/worktrees");
        const assistant_dir = try std.fs.path.join(allocator, &.{ root, "assistant" });
        errdefer allocator.free(assistant_dir);
        const worktrees_dir = try std.fs.path.join(allocator, &.{ root, "assistant", "worktrees" });
        errdefer allocator.free(worktrees_dir);
        const origin_dir = try std.fs.path.join(allocator, &.{ root, "origin.git" });
        errdefer allocator.free(origin_dir);
        const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
        errdefer allocator.free(repo_dir);

        try testGit(allocator, io, &.{ "git", "init", "-q", "--bare", origin_dir });
        try testGit(allocator, io, &.{ "git", "init", "-q", repo_dir });
        try testGit(allocator, io, &.{ "git", "-C", repo_dir, "config", "user.email", "test@simplex.local" });
        try testGit(allocator, io, &.{ "git", "-C", repo_dir, "config", "user.name", "Simplex Test" });
        try testGit(allocator, io, &.{ "git", "-C", repo_dir, "remote", "add", "origin", origin_dir });

        const gitignore_path = try std.fs.path.join(allocator, &.{ repo_dir, ".gitignore" });
        defer allocator.free(gitignore_path);
        try Dir.cwd().writeFile(io, .{ .sub_path = gitignore_path, .data = ".zig-cache/\nzig-out/\n" });

        const readme_path = try std.fs.path.join(allocator, &.{ repo_dir, "README.md" });
        defer allocator.free(readme_path);
        try Dir.cwd().writeFile(io, .{ .sub_path = readme_path, .data = "hello\n" });

        try testGit(allocator, io, &.{ "git", "-C", repo_dir, "add", ".gitignore", "README.md" });
        try testGit(allocator, io, &.{ "git", "-C", repo_dir, "commit", "-q", "-m", "initial commit" });
        try testGit(allocator, io, &.{ "git", "-C", repo_dir, "branch", "-M", "main" });
        try testGit(allocator, io, &.{ "git", "-C", repo_dir, "push", "-q", "-u", "origin", "main" });

        const head_raw = try testRunGit(allocator, io, &.{ "git", "-C", repo_dir, "rev-parse", "HEAD" });
        defer allocator.free(head_raw);
        const base_commit = try allocator.dupe(u8, std.mem.trim(u8, head_raw, " \t\r\n"));
        errdefer allocator.free(base_commit);

        return .{
            .tmp = tmp,
            .root = root,
            .assistant_dir = assistant_dir,
            .worktrees_dir = worktrees_dir,
            .origin_dir = origin_dir,
            .repo_dir = repo_dir,
            .base_commit = base_commit,
        };
    }

    fn addWorktree(self: *const TestGitEnv, allocator: Allocator, io: Io, name: []const u8, branch: []const u8) ![]u8 {
        const wt_path = try std.fs.path.join(allocator, &.{ self.worktrees_dir, name });
        errdefer allocator.free(wt_path);
        try testGit(allocator, io, &.{ "git", "-C", self.repo_dir, "worktree", "add", "-q", "-b", branch, wt_path });
        return wt_path;
    }

    fn deinit(self: *TestGitEnv, allocator: Allocator) void {
        allocator.free(self.base_commit);
        allocator.free(self.repo_dir);
        allocator.free(self.origin_dir);
        allocator.free(self.worktrees_dir);
        allocator.free(self.assistant_dir);
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "tryCleanupJobWorktree retains ignored local-only files, then removes the clean pushed worktree" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    const wt = try env.addWorktree(allocator, io, "dlg_1", "simplex/dlg_1");
    defer allocator.free(wt);

    const f_path = try std.fs.path.join(allocator, &.{ wt, "feature.txt" });
    defer allocator.free(f_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = f_path, .data = "pushed work\n" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "add", "feature.txt" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "commit", "-q", "-m", "add feature" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "push", "-q", "origin", "simplex/dlg_1:main" });
    try testGit(allocator, io, &.{ "git", "-C", env.repo_dir, "fetch", "-q", "--prune" });

    const exclude_file = try std.fs.path.join(allocator, &.{ env.repo_dir, ".git", "info", "exclude" });
    defer allocator.free(exclude_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = exclude_file, .data = "private/\n" });
    var checkout = try Dir.openDirAbsolute(io, wt, .{});
    defer checkout.close(io);
    try checkout.createDirPath(io, "private");
    try checkout.writeFile(io, .{ .sub_path = "private/notes.txt", .data = "local-only notes\n" });

    const retained = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, wt, "simplex/dlg_1", &.{});
    try std.testing.expectEqual(CleanupStatus.skipped_dirty, retained.status);
    try std.testing.expect(try testBranchExists(allocator, io, env.repo_dir, "simplex/dlg_1"));
    const notes = try checkout.readFileAlloc(io, "private/notes.txt", allocator, .limited(64));
    defer allocator.free(notes);
    try std.testing.expectEqualStrings("local-only notes\n", notes);
    try checkout.deleteTree(io, "private");

    const result = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, wt, "simplex/dlg_1", &.{});
    try std.testing.expectEqual(CleanupStatus.removed, result.status);
    try std.testing.expect(result.branch_deleted);
    try std.testing.expect(!testPathExists(io, wt));
    try std.testing.expect(!try testBranchExists(allocator, io, env.repo_dir, "simplex/dlg_1"));

    const wt_list = try testRunGit(allocator, io, &.{ "git", "-C", env.repo_dir, "worktree", "list", "--porcelain" });
    defer allocator.free(wt_list);
    try std.testing.expect(std.mem.indexOf(u8, wt_list, wt) == null);
    try std.testing.expect(std.mem.indexOf(u8, wt_list, "refs/heads/simplex/dlg_1") == null);
}

test "tryCleanupJobWorktree retains worktree with uncommitted or untracked changes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    const wt = try env.addWorktree(allocator, io, "dlg_dirty", "simplex/dlg_dirty");
    defer allocator.free(wt);

    const untracked = try std.fs.path.join(allocator, &.{ wt, "untracked.txt" });
    defer allocator.free(untracked);
    try Dir.cwd().writeFile(io, .{ .sub_path = untracked, .data = "dirty\n" });

    const res1 = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, wt, "simplex/dlg_dirty", &.{});
    try std.testing.expectEqual(CleanupStatus.skipped_dirty, res1.status);
    try std.testing.expect(testPathExists(io, wt));

    try Dir.cwd().deleteFile(io, untracked);
    const readme = try std.fs.path.join(allocator, &.{ wt, "README.md" });
    defer allocator.free(readme);
    try Dir.cwd().writeFile(io, .{ .sub_path = readme, .data = "modified\n" });

    const res2 = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, wt, "simplex/dlg_dirty", &.{});
    try std.testing.expectEqual(CleanupStatus.skipped_dirty, res2.status);
    try std.testing.expect(testPathExists(io, wt));
}

test "tryCleanupJobWorktree retains clean worktree with unpushed local commit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    const wt = try env.addWorktree(allocator, io, "dlg_unpushed", "simplex/dlg_unpushed");
    defer allocator.free(wt);

    const local_file = try std.fs.path.join(allocator, &.{ wt, "local.txt" });
    defer allocator.free(local_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = local_file, .data = "unpushed\n" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "add", "local.txt" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "commit", "-q", "-m", "local only commit" });

    const res = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, wt, "simplex/dlg_unpushed", &.{});
    try std.testing.expectEqual(CleanupStatus.skipped_unpushed, res.status);
    try std.testing.expect(testPathExists(io, wt));
    try std.testing.expect(try testBranchExists(allocator, io, env.repo_dir, "simplex/dlg_unpushed"));
}

test "tryCleanupJobWorktree retains worktree listed in active_paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    const wt = try env.addWorktree(allocator, io, "dlg_active", "simplex/dlg_active");
    defer allocator.free(wt);

    const active = [_][]const u8{wt};
    const res = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, wt, "simplex/dlg_active", &active);
    try std.testing.expectEqual(CleanupStatus.skipped_active, res.status);
    try std.testing.expect(testPathExists(io, wt));
}

test "tryCleanupJobWorktree rejects paths outside assistant worktrees, symlinks, traversal, and primary repo" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    const outside_wt = try std.fs.path.join(allocator, &.{ env.root, "outside_wt" });
    defer allocator.free(outside_wt);
    try testGit(allocator, io, &.{ "git", "-C", env.repo_dir, "worktree", "add", "-q", "-b", "simplex/dlg_out", outside_wt });

    const r_outside = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, outside_wt, "simplex/dlg_out", &.{});
    try std.testing.expectEqual(CleanupStatus.skipped_invalid_path, r_outside.status);
    try std.testing.expect(testPathExists(io, outside_wt));

    const r_primary = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, env.repo_dir, "main", &.{});
    try std.testing.expectEqual(CleanupStatus.skipped_invalid_path, r_primary.status);
    try std.testing.expect(testPathExists(io, env.repo_dir));

    const traversal = try std.fs.path.join(allocator, &.{ env.worktrees_dir, "..", "..", "outside_wt" });
    defer allocator.free(traversal);
    const r_traversal = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, traversal, "simplex/dlg_out", &.{});
    try std.testing.expectEqual(CleanupStatus.skipped_invalid_path, r_traversal.status);
    try std.testing.expect(testPathExists(io, outside_wt));

    const symlink_path = try std.fs.path.join(allocator, &.{ env.worktrees_dir, "dlg_symlink" });
    defer allocator.free(symlink_path);
    try Dir.cwd().symLink(io, outside_wt, symlink_path, .{ .is_directory = true });
    const r_symlink = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, symlink_path, "simplex/dlg_out", &.{});
    try std.testing.expectEqual(CleanupStatus.skipped_invalid_path, r_symlink.status);
    try std.testing.expect(testPathExists(io, outside_wt));
}

test "tryCleanupJobWorktree preserves local branch when pushed to feature branch not merged into origin main" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    const wt = try env.addWorktree(allocator, io, "dlg_pr", "simplex/dlg_pr");
    defer allocator.free(wt);

    const f_path = try std.fs.path.join(allocator, &.{ wt, "pr.txt" });
    defer allocator.free(f_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = f_path, .data = "pr work\n" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "add", "pr.txt" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "commit", "-q", "-m", "pr commit" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "push", "-q", "-u", "origin", "simplex/dlg_pr" });

    const res = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, wt, "simplex/dlg_pr", &.{});
    try std.testing.expectEqual(CleanupStatus.removed, res.status);
    try std.testing.expect(!res.branch_deleted);
    try std.testing.expect(!testPathExists(io, wt));
    try std.testing.expect(try testBranchExists(allocator, io, env.repo_dir, "simplex/dlg_pr"));
}

test "tryCleanupJobWorktree dry-run reports removable worktree without deleting anything" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    const wt = try env.addWorktree(allocator, io, "dlg_dry", "simplex/dlg_dry");
    defer allocator.free(wt);

    const res = tryCleanupJobWorktreeWithOptions(
        allocator,
        io,
        env.assistant_dir,
        env.repo_dir,
        wt,
        "simplex/dlg_dry",
        &.{},
        .{ .dry_run = true },
    );
    try std.testing.expectEqual(CleanupStatus.removed, res.status);
    try std.testing.expect(res.branch_deleted);
    try std.testing.expect(testPathExists(io, wt));
    try std.testing.expect(try testBranchExists(allocator, io, env.repo_dir, "simplex/dlg_dry"));
}

test "cancelled zero-commit worktree at exact base commit is cleaned up even without remote, while new local commit is kept" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    try testGit(allocator, io, &.{ "git", "-C", env.repo_dir, "remote", "remove", "origin" });

    const wt_zero = try env.addWorktree(allocator, io, "dlg_cancel_zero", "simplex/dlg_cancel_zero");
    defer allocator.free(wt_zero);
    const r_default = tryCleanupJobWorktree(allocator, io, env.assistant_dir, env.repo_dir, wt_zero, "simplex/dlg_cancel_zero", &.{});
    try std.testing.expectEqual(CleanupStatus.skipped_unpushed, r_default.status);

    const r_cancel = tryCleanupJobWorktreeWithOptions(
        allocator,
        io,
        env.assistant_dir,
        env.repo_dir,
        wt_zero,
        "simplex/dlg_cancel_zero",
        &.{},
        .{ .allow_cancelled_base_commit = env.base_commit },
    );
    try std.testing.expectEqual(CleanupStatus.removed, r_cancel.status);
    try std.testing.expect(!r_cancel.branch_deleted);
    try std.testing.expect(!testPathExists(io, wt_zero));

    const wt_commit = try env.addWorktree(allocator, io, "dlg_cancel_commit", "simplex/dlg_cancel_commit");
    defer allocator.free(wt_commit);
    const f_path = try std.fs.path.join(allocator, &.{ wt_commit, "work.txt" });
    defer allocator.free(f_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = f_path, .data = "important\n" });
    try testGit(allocator, io, &.{ "git", "-C", wt_commit, "add", "work.txt" });
    try testGit(allocator, io, &.{ "git", "-C", wt_commit, "commit", "-q", "-m", "do not lose" });

    const r_keep = tryCleanupJobWorktreeWithOptions(
        allocator,
        io,
        env.assistant_dir,
        env.repo_dir,
        wt_commit,
        "simplex/dlg_cancel_commit",
        &.{},
        .{ .allow_cancelled_base_commit = env.base_commit },
    );
    try std.testing.expectEqual(CleanupStatus.skipped_unpushed, r_keep.status);
    try std.testing.expect(testPathExists(io, wt_commit));
}

test "sweepWorktrees handles dry-run, fetch, active store jobs, dirty, unpushed, and pushed worktrees" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    const wt_pushed = try env.addWorktree(allocator, io, "dlg_1", "simplex/dlg_1");
    defer allocator.free(wt_pushed);
    const wt_dirty = try env.addWorktree(allocator, io, "dlg_2", "simplex/dlg_2");
    defer allocator.free(wt_dirty);
    const wt_unpushed = try env.addWorktree(allocator, io, "dlg_3", "simplex/dlg_3");
    defer allocator.free(wt_unpushed);
    const wt_active = try env.addWorktree(allocator, io, "dlg_4", "simplex/dlg_4");
    defer allocator.free(wt_active);

    const dirty_file = try std.fs.path.join(allocator, &.{ wt_dirty, "wip.txt" });
    defer allocator.free(dirty_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = dirty_file, .data = "wip\n" });

    const unpushed_file = try std.fs.path.join(allocator, &.{ wt_unpushed, "local.txt" });
    defer allocator.free(unpushed_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = unpushed_file, .data = "local\n" });
    try testGit(allocator, io, &.{ "git", "-C", wt_unpushed, "add", "local.txt" });
    try testGit(allocator, io, &.{ "git", "-C", wt_unpushed, "commit", "-q", "-m", "local" });

    var store = Store.initInMemory(allocator, io);
    defer store.deinit();
    for ([_][]const u8{ wt_pushed, wt_dirty, wt_unpushed, wt_active }, [_][]const u8{ "simplex/dlg_1", "simplex/dlg_2", "simplex/dlg_3", "simplex/dlg_4" }, 0..) |path, branch, index| {
        const job = try store.createJob(.{ .goal = "Worktree GC candidate", .isolation = .worktree, .target = .{ .repo = env.repo_dir, .baseCommit = env.base_commit } });
        defer job.deinit(allocator);
        const claimed = (try store.claimNextQueued()).?;
        defer claimed.deinit(allocator);
        const generation = try store.beginBoundaryPrepare(job.id, claimed.rev);
        try store.setJobWorktree(job.id, generation, path, branch);
        if (index < 3) try std.testing.expectEqual(.applied, try store.applyStepOutcome(job.id, claimed.rev, .{ .finish = "Done" }));
    }

    const dry = try sweepWorktrees(allocator, io, env.assistant_dir, &store, .{
        .dry_run = true,
        .fetch = true,
    });
    try std.testing.expect(dry.dry_run);
    try std.testing.expectEqual(@as(usize, 1), dry.removed);
    try std.testing.expectEqual(@as(usize, 1), dry.skipped_active);
    try std.testing.expectEqual(@as(usize, 1), dry.skipped_dirty);
    try std.testing.expectEqual(@as(usize, 1), dry.skipped_unpushed);
    try std.testing.expectEqual(@as(usize, 1), dry.repos_fetched);
    try std.testing.expectEqual(@as(usize, 0), dry.repos_pruned);
    try std.testing.expect(testPathExists(io, wt_pushed));

    const live = try sweepWorktrees(allocator, io, env.assistant_dir, &store, .{
        .dry_run = false,
        .fetch = true,
    });
    try std.testing.expect(!live.dry_run);
    try std.testing.expectEqual(@as(usize, 1), live.removed);
    try std.testing.expectEqual(@as(usize, 0), live.branches_deleted);
    try std.testing.expectEqual(@as(usize, 1), live.skipped_active);
    try std.testing.expectEqual(@as(usize, 1), live.skipped_dirty);
    try std.testing.expectEqual(@as(usize, 1), live.skipped_unpushed);
    try std.testing.expectEqual(@as(usize, 1), live.repos_pruned);
    try std.testing.expect(!testPathExists(io, wt_pushed));
    try std.testing.expect(try testBranchExists(allocator, io, env.repo_dir, "simplex/dlg_1"));
    try std.testing.expect(testPathExists(io, wt_dirty));
    try std.testing.expect(testPathExists(io, wt_unpushed));
    try std.testing.expect(testPathExists(io, wt_active));

    const human = try formatSummaryHuman(allocator, live);
    defer allocator.free(human);
    try std.testing.expect(std.mem.indexOf(u8, human, "removed 1 worktree") != null);
    try std.testing.expect(std.mem.indexOf(u8, human, "1 active, 1 dirty, 1 unpushed") != null);

    const json = try formatSummaryJson(allocator, live);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"removed\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"skipped_unpushed\":1") != null);
}

test "automatic sweep does not follow a recorded symlink to an unrecorded worktree" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const branch = "simplex/dlg_1";
    const recorded = try env.addWorktree(allocator, io, "dlg_1", branch);
    defer allocator.free(recorded);
    const moved = try std.fs.path.join(allocator, &.{ env.worktrees_dir, "dlg_999" });
    defer allocator.free(moved);
    const job = try store.createJob(.{ .goal = "Finished job with a moved worktree", .isolation = .worktree, .target = .{ .repo = env.repo_dir, .baseCommit = env.base_commit } });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    const generation = try store.beginBoundaryPrepare(job.id, claimed.rev);
    try store.setJobWorktree(job.id, generation, recorded, branch);
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(job.id, claimed.rev, .{ .finish = "Done" }));

    try testGit(allocator, io, &.{ "git", "-C", env.repo_dir, "worktree", "move", recorded, moved });
    try env.tmp.dir.symLink(io, moved, "assistant/worktrees/dlg_1", .{ .is_directory = true });

    const sweep = try sweepWorktrees(allocator, io, env.assistant_dir, &store, .{});
    try std.testing.expect(testPathExists(io, moved));
    try std.testing.expectEqual(@as(usize, 0), sweep.removed);
    try std.testing.expectEqual(@as(usize, 2), sweep.skipped_invalid_path);
    const recorded_stat = try Dir.cwd().statFile(io, recorded, .{ .follow_symlinks = false });
    try std.testing.expectEqual(.sym_link, recorded_stat.kind);
    var checkout = try Dir.openDirAbsolute(io, moved, .{});
    defer checkout.close(io);
    const content = try checkout.readFileAlloc(io, "README.md", allocator, .limited(128));
    defer allocator.free(content);
    try std.testing.expectEqualStrings("hello\n", content);
    try std.testing.expect(try testBranchExists(allocator, io, env.repo_dir, branch));
}

test "automatic sweep preserves tracked edits hidden by skip-worktree or assume-unchanged" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const cases = [_]struct { id: []const u8, branch: []const u8, flag: []const u8, edit: []const u8 }{
        .{ .id = "dlg_1", .branch = "simplex/dlg_1", .flag = "--skip-worktree", .edit = "skip-worktree edit\n" },
        .{ .id = "dlg_2", .branch = "simplex/dlg_2", .flag = "--assume-unchanged", .edit = "assume-unchanged edit\n" },
    };
    for (cases) |case| {
        const path = try env.addWorktree(allocator, io, case.id, case.branch);
        defer allocator.free(path);
        try testGit(allocator, io, &.{ "git", "-C", path, "update-index", case.flag, "--", "README.md" });
        var checkout = try Dir.openDirAbsolute(io, path, .{});
        defer checkout.close(io);
        try checkout.writeFile(io, .{ .sub_path = "README.md", .data = case.edit });

        const job = try store.createJob(.{ .goal = "Finished job with local edit", .isolation = .worktree, .target = .{ .repo = env.repo_dir, .baseCommit = env.base_commit } });
        defer job.deinit(allocator);
        try std.testing.expectEqualStrings(case.id, job.id);
        const claimed = (try store.claimNextQueued()).?;
        defer claimed.deinit(allocator);
        const generation = try store.beginBoundaryPrepare(job.id, claimed.rev);
        try store.setJobWorktree(job.id, generation, path, case.branch);
        try std.testing.expectEqual(.applied, try store.applyStepOutcome(job.id, claimed.rev, .{ .finish = "Done" }));
    }

    const sweep = try sweepWorktrees(allocator, io, env.assistant_dir, &store, .{});
    for (cases) |case| {
        const path = try std.fs.path.join(allocator, &.{ env.worktrees_dir, case.id });
        defer allocator.free(path);
        var checkout = try Dir.openDirAbsolute(io, path, .{});
        defer checkout.close(io);
        const contents = try checkout.readFileAlloc(io, "README.md", allocator, .limited(128));
        defer allocator.free(contents);
        try std.testing.expectEqualStrings(case.edit, contents);
    }
    try std.testing.expectEqual(@as(usize, 0), sweep.removed);
    try std.testing.expectEqual(cases.len, sweep.skipped_dirty);
}

test "sweepWorktrees handles offline/broken remote gracefully without deleting unverified worktrees" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);

    const wt_unpushed = try env.addWorktree(allocator, io, "dlg_offline", "simplex/dlg_offline");
    defer allocator.free(wt_unpushed);
    const local_file = try std.fs.path.join(allocator, &.{ wt_unpushed, "offline.txt" });
    defer allocator.free(local_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = local_file, .data = "offline commit\n" });
    try testGit(allocator, io, &.{ "git", "-C", wt_unpushed, "add", "offline.txt" });
    try testGit(allocator, io, &.{ "git", "-C", wt_unpushed, "commit", "-q", "-m", "offline commit" });

    try testGit(allocator, io, &.{ "git", "-C", env.repo_dir, "remote", "set-url", "origin", "/nonexistent/simplex/remote.git" });

    const summary = try sweepWorktrees(allocator, io, env.assistant_dir, null, .{
        .dry_run = false,
        .fetch = true,
    });
    try std.testing.expectEqual(@as(usize, 0), summary.removed);
    try std.testing.expectEqual(@as(usize, 1), summary.skipped_unpushed);
    try std.testing.expectEqual(@as(usize, 1), summary.repos_fetch_failed);
    try std.testing.expect(testPathExists(io, wt_unpushed));
}

test "include_local_merged removes clean locally-merged worktree when explicitly opted in" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try TestGitEnv.init(allocator, io);
    defer env.deinit(allocator);
    try testGit(allocator, io, &.{ "git", "-C", env.repo_dir, "remote", "remove", "origin" });

    const wt = try env.addWorktree(allocator, io, "dlg_local_merged", "simplex/dlg_local_merged");
    defer allocator.free(wt);
    const f_path = try std.fs.path.join(allocator, &.{ wt, "merged.txt" });
    defer allocator.free(f_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = f_path, .data = "merged locally\n" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "add", "merged.txt" });
    try testGit(allocator, io, &.{ "git", "-C", wt, "commit", "-q", "-m", "local feature" });
    try testGit(allocator, io, &.{ "git", "-C", env.repo_dir, "merge", "-q", "--ff-only", "simplex/dlg_local_merged" });

    const default_summary = try sweepWorktrees(allocator, io, env.assistant_dir, null, .{
        .fetch = false,
    });
    try std.testing.expectEqual(@as(usize, 0), default_summary.removed);
    try std.testing.expectEqual(@as(usize, 1), default_summary.skipped_unpushed);

    const opt_in_summary = try sweepWorktrees(allocator, io, env.assistant_dir, null, .{
        .fetch = false,
        .include_local_merged = true,
    });
    try std.testing.expectEqual(@as(usize, 1), opt_in_summary.removed);
    try std.testing.expectEqual(@as(usize, 0), opt_in_summary.branches_deleted);
    try std.testing.expect(!testPathExists(io, wt));
    try std.testing.expect(try testBranchExists(allocator, io, env.repo_dir, "simplex/dlg_local_merged"));
}
