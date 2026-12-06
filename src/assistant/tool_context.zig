const std = @import("std");
const bash = @import("../agent/bash.zig");
const Container = @import("container_boundary.zig");
const container_tools = @import("container_tools.zig");
const config = @import("../config.zig");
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
pub const Liveness = enum { attachable, stopped, missing, unknown };

pub const Backend = struct {
    allocator: Allocator,
    io: Io,
    state_dir: ?Dir,
    workspace: ?Dir,
    environ_map: ?*const std.process.Environ.Map,
    mcp: ?*mcp_manager.Manager,

    fn containerHost(self: Backend) Container.Host {
        return .{ .allocator = self.allocator, .io = self.io, .state_dir = self.state_dir, .environ_map = self.environ_map };
    }

    pub fn checkAvailable(self: Backend, spec: Boundary.Spec) !void {
        if (!spec.valid()) return error.InvalidBoundarySpec;
        switch (spec.kind) {
            .shared, .readonly, .worktree => {},
            .container => {
                const loaded = try self.containerHost().profile(spec.profile.?);
                loaded.deinit(self.allocator);
            },
            .remote => return error.BoundaryUnavailable,
        }
    }

    pub fn prepare(self: Backend, target: ?Target, spec: Boundary.Spec, key: ?GenerationKey) !Boundary {
        if (!spec.valid()) return error.InvalidBoundarySpec;
        var prepared = try Boundary.init(spec, self.allocator);
        errdefer prepared.deinit(self.allocator);
        if (spec.kind == .container) {
            const generation_key = key orelse return error.MissingPrepareIntent;
            const host = self.containerHost();
            const loaded = try host.profile(spec.profile.?);
            defer loaded.deinit(self.allocator);
            prepared.runtime = try Container.prepare(host, try Container.findProfile(loaded, spec.profile.?), target orelse return error.ContainerBaseUnavailable, generation_key.id, generation_key.generation);
            prepared.generation = generation_key.generation;
        } else if (spec.kind == .worktree) {
            const generation_key = key orelse return error.MissingPrepareIntent;
            prepared.runtime = try self.prepareWorktree(target, generation_key);
            prepared.generation = generation_key.generation;
        }
        if (spec.kind == .remote) return error.BoundaryUnavailable;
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
        if (!prepared.spec().valid()) return error.InvalidBoundarySpec;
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
            .container => {
                const host = self.containerHost();
                const id = containerId(prepared) orelse return error.InvalidContainerHandle;
                const profile_name = prepared.profile.?;
                ctx.container_config = try host.profile(profile_name);
                ctx.container = try Container.init(host, try Container.findProfile(ctx.container_config.?, profile_name), id, target orelse return error.ContainerBaseUnavailable);
                if (ctx.container) |*container| try container.attach();
                return ctx;
            },
            .remote => return error.BoundaryUnavailable,
        }
        if (target) |t| {
            if (t.subdir.len != 0) ctx.subdir = ctx.checkout.?.openDir(self.io, t.subdir, .{}) catch return error.TargetSubdirectoryUnavailable;
        }
        return ctx;
    }

    pub fn probe(self: Backend, prepared: Boundary) Liveness {
        switch (prepared.kind) {
            .shared, .readonly => return .attachable,
            .container => {
                const id = containerId(prepared) orelse return .unknown;
                const name = prepared.profile orelse return .unknown;
                const host = self.containerHost();
                const loaded = host.profile(name) catch return .unknown;
                defer loaded.deinit(self.allocator);
                const profile = Container.findProfile(loaded, name) catch return .unknown;
                return switch (Container.probe(host, profile, id, 1500)) {
                    .attachable => .attachable,
                    .stopped => .stopped,
                    .missing => .missing,
                    .unknown => .unknown,
                };
            },
            .remote => return .unknown,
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
container_config: ?config.LoadedConfig = null,
container: ?Container = null,
readonly_hat: bool = false,

fn containerId(prepared: Boundary) ?[]const u8 {
    const runtime = prepared.runtime orelse return null;
    return if (runtime.handle == .container) runtime.handle.container else null;
}

pub fn disconnect(self: *const ToolContext) bool {
    return if (self.container) |container| container.stop() else true;
}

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
    if (self.boundary.kind == .container) {
        const container = self.container orelse return error.BoundaryNotPrepared;
        return container.loadInstructions(base_prompt);
    }
    const backend = self.backend;
    const global_dir = if (backend.environ_map) |env| try instructions.resolveGlobalDir(backend.allocator, env) else null;
    defer if (global_dir) |path| backend.allocator.free(path);
    var workspace_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = if (self.workspace()) |dir| workspace_buf[0..try dir.realPath(backend.io, &workspace_buf)] else null;
    const loaded = try instructions.loadForWorker(backend.allocator, backend.io, base_prompt, cwd, global_dir, backend.state_dir, backend.environ_map);
    errdefer loaded.deinit(backend.allocator);

    if (self.checkout != null and !self.readonly_hat) {
        const dir = self.checkout.?;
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
    if (self.boundary.kind == .container or self.readonly_hat) return null;
    return if (self.job_mcp) |*mcp| mcp else self.backend.mcp;
}

pub fn formatPromptInventory(self: *ToolContext) !?[]u8 {
    return if (self.manager()) |mcp| try mcp.formatPromptInventory(self.backend.allocator) else null;
}

pub const CommandResult = bash.BashResult;

pub fn runCommand(self: *const ToolContext, command: []const u8, cancelled: *const std.atomic.Value(bool), timeout_ms: u64) !CommandResult {
    if (self.readonly_hat) return error.ReadonlyHat;
    if (command.len == 0 or std.mem.indexOfScalar(u8, command, 0) != null or timeout_ms == 0) return error.InvalidCommand;
    if (self.boundary.status != .prepared) return error.BoundaryNotPrepared;
    switch (self.boundary.kind) {
        .container => return container_tools.runCommand(self.container orelse return error.BoundaryNotPrepared, command, cancelled, timeout_ms),
        .remote => return error.BoundaryUnavailable,
        .worktree => if (self.checkout == null) return error.BoundaryNotPrepared,
        .shared, .readonly => {},
    }
    const cwd = self.workspace() orelse Dir.cwd();
    return bash.runBashWithOptions(self.backend.allocator, self.backend.io, command, cancelled, .{
        .workspace = cwd,
        .blob_workspace = self.backend.state_dir orelse cwd,
        .environ_map = self.backend.environ_map,
        .timeout_ms = timeout_ms,
        .idle_timeout_ms = 0,
    });
}

fn commandLogWorkspace(self: *const ToolContext) !Dir {
    if (self.backend.state_dir) |dir| return dir;
    if (self.boundary.kind == .container) return error.ArtifactStoreUnavailable;
    return self.workspace() orelse Dir.cwd();
}

pub fn saveCommandLog(self: *const ToolContext, allocator: Allocator, output: []const u8) ![]u8 {
    return journal.writeBlob(allocator, self.backend.io, try self.commandLogWorkspace(), output);
}

pub fn readCommandLogTail(self: *const ToolContext, path: []const u8, buffer: []u8) ![]const u8 {
    if (!journal.isValidBlobPath(path)) return error.InvalidBlobPath;
    const workspace_dir = try self.commandLogWorkspace();
    const io = self.backend.io;
    const simplex = try workspace_dir.openDir(io, journal.simplex_dir_name, .{ .follow_symlinks = false });
    defer simplex.close(io);
    const blobs = try simplex.openDir(io, journal.blobs_dir_name, .{ .follow_symlinks = false });
    defer blobs.close(io);
    const file = try blobs.openFile(io, path[journal.blob_path_prefix.len..], .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    const offset = (try file.length(io)) -| buffer.len;
    return buffer[0..try file.readPositionalAll(io, buffer, offset)];
}

pub const Execution = container_tools.Execution;

pub fn execute(self: *ToolContext, code: []const u8, execution: Execution) codemode.Error!codemode.ExecutionResult {
    var call = execution;
    call.readonly = self.readonly_hat;
    if (self.boundary.kind == .container) return container_tools.execute(self.container orelse return error.BashOutcomeUnknown, code, call);
    return codemode.execute(self.backend.allocator, self.backend.io, code, .{
        .readonly = self.readonly_hat,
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
    return self.inspectEvidence(arena, artifacts, true);
}

pub fn inspectEvidence(self: *const ToolContext, arena: Allocator, artifacts: []const []const u8, collect_changes: bool) ![]const Evidence {
    var evidence: std.ArrayList(Evidence) = .empty;
    if (collect_changes and self.boundary.kind == .worktree) {
        if (self.base_commit) |base| try self.inspectWorktree(arena, &evidence, base);
    }
    if (collect_changes and self.boundary.kind == .container) {
        const container = self.container orelse return error.BoundaryNotPrepared;
        try container.inspectChanges(arena, &evidence);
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
    if (self.container) |container| container.deinit();
    if (self.container_config) |loaded| loaded.deinit(self.backend.allocator);
    if (self.job_mcp) |*mgr| mgr.deinit();
    if (self.subdir) |dir| dir.close(self.backend.io);
    if (self.checkout) |dir| dir.close(self.backend.io);
    if (self.recall_root) |dir| dir.close(self.backend.io);
    return if (self.boundary.kind == .worktree or self.boundary.kind == .container) .retained else .released;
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

test "attached container commands use its runtime cwd and never retry on the host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1";
    try tmp.dir.writeFile(io, .{
        .sub_path = "runtime",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/bash
        \\[[ $# == 7 && $1 == exec && $2 == --workdir && $3 == /workspace/subdir && $4 == a1* && $5 == /bin/bash && $6 == -c ]] || exit 125
        \\case "$7" in
        \\  'printf host') head -c 33000 /dev/zero; printf container; exit 7 ;;
        \\  *) exit 125 ;;
        \\esac
        ,
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const runtime = try std.fs.path.join(allocator, &.{ path, "runtime" });
    defer allocator.free(runtime);
    const backend: Backend = .{ .allocator = allocator, .io = io, .state_dir = tmp.dir, .workspace = tmp.dir, .environ_map = null, .mcp = null };
    var tools: ToolContext = .{ .backend = backend, .boundary = .{ .kind = .container, .profile = "fake", .status = .prepared }, .base_commit = null };
    defer _ = tools.teardown();
    const cancelled = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.BoundaryNotPrepared, tools.runCommand("touch host-marker", &cancelled, 5000));
    tools.container = try Container.init(backend.containerHost(), .{ .name = "fake", .runtime = runtime, .image = "fake:local" }, id, .{
        .repo = path,
        .subdir = "subdir",
        .baseCommit = "a123456789012345678901234567890123456789",
    });
    const result = try tools.runCommand("printf host", &cancelled, 5000);
    defer result.deinit(allocator);
    try std.testing.expectEqual(7, result.exit_code);
    try std.testing.expect(result.stdout_truncated);
    const blob = try journal.readBlob(allocator, io, tmp.dir, result.stdout_blob.?, null);
    defer allocator.free(blob);
    try std.testing.expectEqual(33009, blob.len);
    try std.testing.expectEqualStrings("container", blob[33000..]);
    try std.testing.expectError(error.BashOutcomeUnknown, tools.runCommand("touch host-marker", &cancelled, 5000));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "host-marker", .{}));
}
