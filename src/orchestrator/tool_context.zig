const std = @import("std");
const codemode = @import("../agent/codemode.zig");
const instructions = @import("../instructions.zig");
const journal = @import("../journal/event_log.zig");
const mcp_config = @import("../mcp/config.zig");
const mcp_manager = @import("../mcp/manager.zig");
const isolation = @import("isolation.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Boundary = isolation.Boundary;
const Target = isolation.Target;
const Evidence = isolation.Evidence;
const ToolContext = @This();
const evidence_limit = 16 * 1024 * 1024;

pub const GenerationKey = struct { id: []const u8, generation: u64 };
pub const CleanupStatus = enum { released, retained };
pub const Liveness = enum { attachable, missing, unknown };

pub const Backend = struct {
    allocator: Allocator,
    io: Io,
    state_dir: ?Dir,
    workspace: ?Dir,
    environ_map: ?*const std.process.Environ.Map,
    mcp: ?*mcp_manager.Manager,

    pub fn checkAvailable(spec: Boundary.Spec) !void {
        if (!spec.valid()) return error.InvalidBoundarySpec;
        switch (spec.kind) {
            .shared, .readonly, .worktree => {},
            .container, .remote => return error.BoundaryUnavailable,
        }
    }

    pub fn prepare(self: Backend, target: ?Target, spec: Boundary.Spec, key: ?GenerationKey) !Boundary {
        try checkAvailable(spec);
        var prepared = try Boundary.init(spec, self.allocator);
        errdefer prepared.deinit(self.allocator);
        if (spec.kind == .worktree) {
            const generation_key = key orelse return error.MissingPrepareIntent;
            prepared.runtime = try self.prepareWorktree(target, generation_key);
            prepared.generation = generation_key.generation;
        }
        prepared.status = .prepared;
        return prepared;
    }

    fn prepareWorktree(self: Backend, target: ?Target, key: GenerationKey) !Boundary.Runtime {
        const state = self.state_dir orelse return error.AssistantDirectoryRequiredForWorktree;
        const repo = if (target) |t| try Dir.cwd().openDir(self.io, t.repo, .{}) else self.workspace orelse return error.WorkspaceRequiredForWorktree;
        defer if (target != null) repo.close(self.io);
        const base = if (target) |t| t.baseCommit orelse return error.WorktreeBaseUnavailable else "HEAD";
        const worktrees = try state.createDirPathOpen(self.io, "worktrees", .{ .permissions = .fromMode(0o700) });
        defer worktrees.close(self.io);
        var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
        const parent_len = try worktrees.realPath(self.io, &parent_buf);
        const path = try std.fs.path.join(self.allocator, &.{ parent_buf[0..parent_len], key.id });
        errdefer self.allocator.free(path);

        if (worktrees.access(self.io, key.id, .{ .follow_symlinks = false })) {
            return error.UnrecordedWorktree;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        const branch = try self.chooseWorktreeBranch(repo, key.id);
        errdefer self.allocator.free(branch);
        const output = try self.git(repo, self.environ_map, if (std.mem.eql(u8, branch["simplex/".len..], key.id))
            &.{ "git", "worktree", "add", "-b", branch, path, base }
        else
            &.{ "git", "worktree", "add", "--force", "-b", branch, path, base });
        self.allocator.free(output);
        return .{
            .handle = .{ .worktree = .{ .path = path, .branch = branch } },
            .capabilities = .{ .exec = true, .read_files = true, .write_files = true, .reattach = true },
            .enforcement = .checkout_only,
        };
    }

    fn chooseWorktreeBranch(self: Backend, repo: Dir, id: []const u8) ![]u8 {
        var suffix: usize = 1;
        while (true) : (suffix += 1) {
            const branch = if (suffix == 1)
                try std.fmt.allocPrint(self.allocator, "simplex/{s}", .{id})
            else
                try std.fmt.allocPrint(self.allocator, "simplex/{s}-{d}", .{ id, suffix });
            errdefer self.allocator.free(branch);
            const ref = try std.fmt.allocPrint(self.allocator, "refs/heads/{s}", .{branch});
            defer self.allocator.free(ref);
            const result = try self.runGit(repo, self.environ_map, &.{ "git", "show-ref", "--verify", "--quiet", ref });
            defer self.allocator.free(result.stdout);
            if (result.term != .exited) return error.WorktreeCreateFailed;
            switch (result.term.exited) {
                0 => self.allocator.free(branch),
                1 => return branch,
                else => return error.WorktreeCreateFailed,
            }
        }
    }

    pub fn attach(self: Backend, target: ?Target, prepared: Boundary) !ToolContext {
        try checkAvailable(prepared.spec());
        if (prepared.status != .prepared) return error.BoundaryNotPrepared;
        var ctx: ToolContext = .{ .backend = self, .boundary = prepared, .base_commit = if (target) |t| t.baseCommit else null };
        errdefer _ = ctx.teardown();
        switch (prepared.kind) {
            .worktree => {
                ctx.checkout = try openWorktree(self.io, prepared);
                ctx.recall_root = if (target) |t| try Dir.cwd().openDir(self.io, t.repo, .{}) else null;
            },
            .shared, .readonly => {
                if (target) |t| ctx.checkout = try Dir.cwd().openDir(self.io, t.repo, .{});
            },
            .container, .remote => return error.BoundaryUnavailable,
        }
        if (target) |t| {
            if (t.subdir.len != 0) ctx.subdir = ctx.checkout.?.openDir(self.io, t.subdir, .{}) catch return error.TargetSubdirectoryUnavailable;
        }
        return ctx;
    }

    pub fn probe(self: Backend, prepared: Boundary) Liveness {
        switch (prepared.kind) {
            .shared, .readonly => return .attachable,
            .container, .remote => return .unknown,
            .worktree => {
                const dir = openWorktree(self.io, prepared) catch |err| return switch (err) {
                    error.FileNotFound => .missing,
                    else => .unknown,
                };
                dir.close(self.io);
                return .attachable;
            },
        }
    }

    fn runGit(self: Backend, dir: Dir, env: ?*const std.process.Environ.Map, argv: []const []const u8) !std.process.RunResult {
        const result = try std.process.run(self.allocator, self.io, .{
            .argv = argv,
            .cwd = childCwd(dir),
            .environ_map = env,
            .stdout_limit = .limited(evidence_limit),
            .stderr_limit = .limited(64 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        });
        self.allocator.free(result.stderr);
        return .{ .term = result.term, .stdout = result.stdout, .stderr = &.{} };
    }

    fn git(self: Backend, dir: Dir, env: ?*const std.process.Environ.Map, argv: []const []const u8) ![]u8 {
        const result = try self.runGit(dir, env, argv);
        errdefer self.allocator.free(result.stdout);
        if (result.term != .exited or result.term.exited != 0) return error.GitCommandFailed;
        return result.stdout;
    }
};

backend: Backend,
boundary: Boundary,
base_commit: ?[]const u8,
checkout: ?Dir = null,
subdir: ?Dir = null,
recall_root: ?Dir = null,
job_mcp: ?mcp_manager.Manager = null,

fn openWorktree(io: Io, prepared: Boundary) !Dir {
    if (prepared.status != .prepared or prepared.worktreePath().len == 0) return error.BoundaryNotPrepared;
    const checkout = try Dir.cwd().openDir(io, prepared.worktreePath(), .{ .follow_symlinks = false });
    errdefer checkout.close(io);
    const gitfile = try checkout.openFile(io, ".git", .{ .follow_symlinks = false, .allow_directory = false });
    gitfile.close(io);
    return checkout;
}

fn childCwd(dir: Dir) std.process.Child.Cwd {
    return if (dir.handle == Dir.cwd().handle) .inherit else .{ .dir = dir };
}

fn workspace(self: *const ToolContext) ?Dir {
    return self.subdir orelse self.checkout orelse self.backend.workspace;
}

pub fn loadInstructions(self: *ToolContext, base_prompt: []const u8) !instructions.LoadedInstructions {
    const backend = self.backend;
    const global_dir = if (backend.environ_map) |env| try instructions.resolveGlobalDir(backend.allocator, env) else null;
    defer if (global_dir) |path| backend.allocator.free(path);
    var workspace_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = if (self.workspace()) |dir| workspace_buf[0..try dir.realPath(backend.io, &workspace_buf)] else null;
    const loaded = try instructions.loadForWorker(backend.allocator, backend.io, base_prompt, cwd, global_dir, backend.state_dir, backend.environ_map);
    errdefer loaded.deinit(backend.allocator);

    if (self.checkout) |dir| {
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try dir.realPath(backend.io, &root_buf)];
        self.job_mcp = try mcp_manager.Manager.init(
            backend.allocator,
            backend.io,
            try mcp_config.load(backend.allocator, backend.io, global_dir, root),
            null,
            backend.environ_map,
            self.workspace(),
        );
        self.job_mcp.?.blob_workspace = backend.state_dir;
    }
    return loaded;
}

fn manager(self: *ToolContext) ?*mcp_manager.Manager {
    return if (self.job_mcp) |*mcp| mcp else self.backend.mcp;
}

pub fn formatPromptInventory(self: *ToolContext) !?[]u8 {
    return if (self.manager()) |mcp| try mcp.formatPromptInventory(self.backend.allocator) else null;
}

pub const Execution = struct {
    call_id: []const u8,
    cancelled: *const std.atomic.Value(bool),
    observer: codemode.HostObserver,
    delegation: codemode.DelegationBridge,
};

pub fn execute(self: *ToolContext, code: []const u8, call: Execution) codemode.Error!codemode.ExecutionResult {
    return codemode.execute(self.backend.allocator, self.backend.io, code, .{
        .workspace = self.workspace(),
        .recall_workspace = self.recall_root orelse self.checkout orelse self.workspace(),
        .blob_workspace = self.backend.state_dir,
        .environ_map = self.backend.environ_map,
        .call_id = call.call_id,
        .cancelled = call.cancelled,
        .observer = call.observer,
        .mcp = self.manager(),
        .delegation = call.delegation,
    });
}

pub fn inspectChanges(self: *const ToolContext, arena: Allocator, artifacts: []const []const u8) ![]const Evidence {
    var evidence: std.ArrayList(Evidence) = .empty;
    if (self.boundary.kind == .worktree) {
        if (self.base_commit) |base| try self.inspectWorktree(arena, &evidence, base);
    }
    for (artifacts) |path| {
        if (!journal.isValidBlobPath(path)) return error.InvalidArtifactReference;
        const state = self.backend.state_dir orelse return error.ArtifactStoreUnavailable;
        const digest = path[journal.blob_path_prefix.len..];
        const bytes = try journal.readBlob(self.backend.allocator, self.backend.io, state, path, evidence_limit + 1);
        defer self.backend.allocator.free(bytes);
        if (bytes.len > evidence_limit) return error.ArtifactTooLarge;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
        const hex = std.fmt.bytesToHex(hash, .lower);
        if (!std.mem.eql(u8, digest, &hex)) return error.ArtifactDigestMismatch;
        try evidence.append(arena, .{ .artifact = try arena.dupe(u8, digest) });
    }
    return evidence.items;
}

fn inspectWorktree(self: *const ToolContext, arena: Allocator, evidence: *std.ArrayList(Evidence), base: []const u8) !void {
    const backend = self.backend;
    const allocator = backend.allocator;
    const dir = self.checkout.?;
    const head_raw = try backend.git(dir, backend.environ_map, &.{ "git", "rev-parse", "--verify", "HEAD^{commit}" });
    defer allocator.free(head_raw);
    const head = std.mem.trimEnd(u8, head_raw, "\r\n");
    if (!std.mem.eql(u8, head, base)) try evidence.append(arena, .{ .git_commit = try arena.dupe(u8, head) });

    const status = try backend.git(dir, backend.environ_map, &.{ "git", "--no-optional-locks", "status", "--porcelain", "--untracked-files=normal" });
    defer allocator.free(status);
    if (status.len == 0) return;

    const state = backend.state_dir orelse return error.ArtifactStoreUnavailable;
    var random: [16]u8 = undefined;
    backend.io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    var name_buf: ["evidence-".len + hex.len]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "evidence-{s}", .{&hex});
    try state.createDir(backend.io, name, .fromMode(0o700));
    defer state.deleteTree(backend.io, name) catch {};
    var state_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state_path = state_buf[0..try state.realPath(backend.io, &state_buf)];
    const index_path = try std.fs.path.join(allocator, &.{ state_path, name, "index" });
    defer allocator.free(index_path);
    var env = if (backend.environ_map) |map| try map.clone(allocator) else std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("GIT_INDEX_FILE", index_path);
    allocator.free(try backend.git(dir, &env, &.{ "git", "read-tree", "HEAD" }));
    allocator.free(try backend.git(dir, &env, &.{ "git", "add", "-A" }));
    const patch = try backend.git(dir, &env, &.{ "git", "diff", "--cached", "--binary", "--no-ext-diff", "--no-textconv", "--no-renames", base, "--" });
    defer allocator.free(patch);
    if (patch.len == 0) return;
    const path = try journal.writeBlob(allocator, backend.io, state, patch);
    defer allocator.free(path);
    try evidence.append(arena, .{ .patch = .{
        .baseCommit = try arena.dupe(u8, base),
        .digest = try arena.dupe(u8, path[journal.blob_path_prefix.len..]),
    } });
}

pub fn teardown(self: *ToolContext) CleanupStatus {
    if (self.job_mcp) |*mgr| mgr.deinit();
    if (self.subdir) |dir| dir.close(self.backend.io);
    if (self.checkout) |dir| dir.close(self.backend.io);
    if (self.recall_root) |dir| dir.close(self.backend.io);
    return if (self.boundary.kind == .worktree) .retained else .released;
}

test "ToolContext rejects a worktree without prepare intent and an unsupported saved runtime" {
    const allocator = std.testing.allocator;
    const backend: Backend = .{ .allocator = allocator, .io = std.testing.io, .state_dir = null, .workspace = null, .environ_map = null, .mcp = null };
    const worktree: Boundary.Spec = .{ .kind = .worktree };
    try std.testing.expectError(error.MissingPrepareIntent, backend.prepare(null, worktree, null));
    const remote: Boundary = .{
        .kind = .remote,
        .profile = "team-dev",
        .generation = 1,
        .status = .prepared,
        .runtime = .{ .handle = .{ .remote = "worker-id" }, .capabilities = .{ .exec = true }, .enforcement = .enforced },
    };
    try std.testing.expectError(error.BoundaryUnavailable, backend.prepare(null, remote.spec(), .{ .id = "dlg_1", .generation = 1 }));
    try std.testing.expectError(error.BoundaryUnavailable, backend.attach(null, remote));
    try std.testing.expectEqual(.unknown, backend.probe(remote));
}
