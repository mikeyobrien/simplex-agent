const std = @import("std");
const bash = @import("../agent/bash.zig");
const Container = @import("container_boundary.zig");
const container_tools = @import("container_tools.zig");
const Remote = @import("remote_boundary.zig");
const config = @import("../config.zig");
const codemode = @import("../agent/codemode.zig");
const instructions = @import("../instructions.zig");
const hooks_mod = @import("../hooks.zig");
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
    hooks: ?*hooks_mod.Runner = null,
    remote_driver: ?Remote.Driver = null,

    fn containerHost(self: Backend) Container.Host {
        return .{ .allocator = self.allocator, .io = self.io, .state_dir = self.state_dir, .environ_map = self.environ_map };
    }

    pub fn remoteHost(self: Backend) Remote.Host {
        return .{
            .allocator = self.allocator,
            .io = self.io,
            .state_dir = self.state_dir,
            .environ_map = self.environ_map,
            .driver = self.remote_driver,
        };
    }

    pub fn checkAvailable(self: Backend, spec: Boundary.Spec) !void {
        if (!spec.valid()) return error.InvalidBoundarySpec;
        switch (spec.kind) {
            .shared, .readonly, .worktree => {},
            .container => {
                const loaded = try self.containerHost().profile(spec.profile.?);
                loaded.deinit(self.allocator);
            },
            .remote => {
                const loaded = try self.remoteHost().profile(spec.profile.?);
                loaded.deinit(self.allocator);
            },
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
        } else if (spec.kind == .remote) {
            const generation_key = key orelse return error.MissingPrepareIntent;
            const host = self.remoteHost();
            const loaded = try host.profile(spec.profile.?);
            defer loaded.deinit(self.allocator);
            const profile = try Remote.findProfile(loaded, spec.profile.?);
            const cwd = try Remote.resolveCwd(self.allocator, profile, target);
            defer self.allocator.free(cwd);
            prepared.runtime = try Remote.prepare(host, profile, cwd, generation_key.id, generation_key.generation);
            prepared.generation = generation_key.generation;
        } else if (spec.kind == .worktree) {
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
        state.createDir(self.io, "worktrees", .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const worktrees = try state.openDir(self.io, "worktrees", .{ .follow_symlinks = false });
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

    fn openWorktreeParent(self: Backend, id: []const u8, boundary: Boundary) !Dir {
        const state = self.state_dir orelse return error.WorktreeReworkUnsafe;
        if (!isolation.isManagedWorktreeBranch(id, boundary.branchName())) return error.WorktreeReworkUnsafe;
        const parent = try state.openDir(self.io, "worktrees", .{ .follow_symlinks = false });
        errdefer parent.close(self.io);
        var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
        const parent_path = parent_buf[0..try parent.realPath(self.io, &parent_buf)];
        const path = boundary.worktreePath();
        if (!std.mem.eql(u8, std.fs.path.basename(path), id) or
            !std.mem.eql(u8, std.fs.path.dirname(path) orelse "", parent_path)) return error.WorktreeReworkUnsafe;
        return parent;
    }

    pub fn ensurePreparedWorktree(self: Backend, id: []const u8, target: ?Target, boundary: Boundary, result: ?isolation.Result, rework: bool) !void {
        const path = boundary.worktreePath();
        const branch = boundary.branchName();
        const parent = try self.openWorktreeParent(id, boundary);
        defer parent.close(self.io);

        const pinned = target orelse return error.WorktreeReworkUnsafe;
        if (!pinned.valid()) return error.WorktreeReworkUnsafe;
        const repo = try Dir.cwd().openDir(self.io, pinned.repo, .{});
        defer repo.close(self.io);
        const ref = try std.fmt.allocPrint(self.allocator, "refs/heads/{s}", .{branch});
        defer self.allocator.free(ref);
        var saved_commit: ?[]const u8 = null;
        var has_patch = false;
        if (rework) {
            if (result) |saved| {
                if (saved.generation != boundary.generation) return error.WorktreeReworkUnsafe;
                for (saved.evidence) |item| switch (item) {
                    .git_commit => |sha| {
                        if (saved_commit != null or !item.valid()) return error.WorktreeReworkUnsafe;
                        saved_commit = sha;
                    },
                    .patch => has_patch = true,
                    .artifact => {},
                };
            }
            saved_commit = saved_commit orelse pinned.baseCommit orelse return error.WorktreeReworkUnsafe;
        }

        if (parent.statFile(self.io, id, .{ .follow_symlinks = false })) |entry| {
            if (entry.kind != .directory) return error.WorktreeReworkUnsafe;
        } else |err| {
            if (err != error.FileNotFound) return err;
            const sha = saved_commit orelse return error.WorktreeReworkUnsafe;
            if (result == null or has_patch) return error.WorktreeReworkUnsafe;
            const tip = try self.git(repo, self.environ_map, &.{ "git", "rev-parse", "--verify", ref });
            defer self.allocator.free(tip);
            if (!std.mem.eql(u8, std.mem.trimEnd(u8, tip, "\r\n"), sha)) return error.WorktreeReworkUnsafe;
            if (pinned.subdir.len != 0) {
                const subtree = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ sha, pinned.subdir });
                defer self.allocator.free(subtree);
                const subtree_type = try self.git(repo, self.environ_map, &.{ "git", "cat-file", "-t", subtree });
                defer self.allocator.free(subtree_type);
                if (!std.mem.eql(u8, std.mem.trimEnd(u8, subtree_type, "\r\n"), "tree")) return error.WorktreeReworkUnsafe;
            }
            self.allocator.free(try self.git(repo, self.environ_map, &.{ "git", "-c", "core.hooksPath=/dev/null", "worktree", "add", "--no-guess-remote", "--", path, branch }));
        }

        const checkout = try openWorktreeAt(self.io, parent, id);
        defer checkout.close(self.io);
        const actual_ref = try self.git(checkout, self.environ_map, &.{ "git", "symbolic-ref", "HEAD" });
        defer self.allocator.free(actual_ref);
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, actual_ref, "\r\n"), ref)) return error.WorktreeReworkUnsafe;
        if (saved_commit) |sha| {
            const head = try self.git(checkout, self.environ_map, &.{ "git", "rev-parse", "--verify", "HEAD^{commit}" });
            defer self.allocator.free(head);
            if (!std.mem.eql(u8, std.mem.trimEnd(u8, head, "\r\n"), sha)) return error.WorktreeReworkUnsafe;
        }
        const repo_common = try self.git(repo, self.environ_map, &.{ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" });
        defer self.allocator.free(repo_common);
        const checkout_common = try self.git(checkout, self.environ_map, &.{ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" });
        defer self.allocator.free(checkout_common);
        if (!std.mem.eql(u8, repo_common, checkout_common)) return error.WorktreeReworkUnsafe;
        if (pinned.subdir.len != 0) {
            const subdir = try openWorktreeSubdir(self.io, checkout, pinned);
            subdir.close(self.io);
        }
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
        var ctx: ToolContext = .{
            .backend = self,
            .boundary = prepared,
            .base_commit = if (target) |t| t.baseCommit else null,
            .readonly_hat = prepared.kind == .readonly,
        };
        errdefer _ = ctx.teardown();
        switch (prepared.kind) {
            .worktree => {
                const id = std.fs.path.basename(prepared.worktreePath());
                const parent = try self.openWorktreeParent(id, prepared);
                defer parent.close(self.io);
                ctx.checkout = try openWorktreeAt(self.io, parent, id);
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
            .remote => {
                const host = self.remoteHost();
                const id = remoteId(prepared) orelse return error.InvalidRemoteHandle;
                const profile_name = prepared.profile.?;
                ctx.remote_config = try host.profile(profile_name);
                const profile = try Remote.findProfile(ctx.remote_config.?, profile_name);
                const cwd = try Remote.resolveCwd(self.allocator, profile, target);
                defer self.allocator.free(cwd);
                ctx.remote = try Remote.init(host, profile, id, cwd);
                try ctx.remote.?.attach();
                return ctx;
            },
        }
        if (target) |t| {
            if (t.subdir.len != 0) {
                ctx.subdir = if (prepared.kind == .worktree)
                    try openWorktreeSubdir(self.io, ctx.checkout.?, t)
                else
                    ctx.checkout.?.openDir(self.io, t.subdir, .{}) catch return error.TargetSubdirectoryUnavailable;
            }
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
            .remote => {
                _ = remoteId(prepared) orelse return .unknown;
                const name = prepared.profile orelse return .unknown;
                const host = self.remoteHost();
                const loaded = host.profile(name) catch return .unknown;
                defer loaded.deinit(self.allocator);
                const profile = Remote.findProfile(loaded, name) catch return .unknown;
                return switch (Remote.probe(host, profile, profile.cwd, 1500)) {
                    .attachable => .attachable,
                    .stopped => .stopped,
                    .missing => .missing,
                    .unknown => .unknown,
                };
            },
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
remote_config: ?config.LoadedConfig = null,
remote: ?Remote = null,
readonly_hat: bool = false,
disable_recall: bool = false,

fn containerId(prepared: Boundary) ?[]const u8 {
    const runtime = prepared.runtime orelse return null;
    return if (runtime.handle == .container) runtime.handle.container else null;
}

fn remoteId(prepared: Boundary) ?[]const u8 {
    const runtime = prepared.runtime orelse return null;
    return if (runtime.handle == .remote) runtime.handle.remote else null;
}

pub fn disconnect(self: *const ToolContext) bool {
    return if (self.container) |container| container.stop() else true;
}

fn openWorktree(io: Io, prepared: Boundary) !Dir {
    if (prepared.status != .prepared or prepared.worktreePath().len == 0) return error.BoundaryNotPrepared;
    return openWorktreeAt(io, Dir.cwd(), prepared.worktreePath());
}

fn openWorktreeAt(io: Io, parent: Dir, path: []const u8) !Dir {
    const checkout = try parent.openDir(io, path, .{ .follow_symlinks = false });
    errdefer checkout.close(io);
    const gitfile = try checkout.openFile(io, ".git", .{ .follow_symlinks = false, .allow_directory = false });
    gitfile.close(io);
    return checkout;
}

fn openWorktreeSubdir(io: Io, checkout: Dir, target: Target) !Dir {
    if (!target.valid() or target.subdir.len == 0) return error.TargetSubdirectoryUnavailable;
    var components = std.mem.splitScalar(u8, target.subdir, std.fs.path.sep);
    var opened: ?Dir = null;
    errdefer if (opened) |dir| dir.close(io);
    while (components.next()) |component| {
        const next = (opened orelse checkout).openDir(io, component, .{ .follow_symlinks = false }) catch return error.TargetSubdirectoryUnavailable;
        if (opened) |dir| dir.close(io);
        opened = next;
    }
    return opened.?;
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
    if (self.boundary.kind == .remote) {
        const remote = self.remote orelse return error.BoundaryNotPrepared;
        return remote.loadInstructions(base_prompt);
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
    if (self.boundary.kind == .container or self.boundary.kind == .remote or self.readonly_hat) return null;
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
        .remote => return Remote.runCommand(self.remote orelse return error.BoundaryNotPrepared, command, cancelled, timeout_ms),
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
    if (self.boundary.kind == .container or self.boundary.kind == .remote) return error.ArtifactStoreUnavailable;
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
    if (self.boundary.kind == .remote) return Remote.execute(self.remote orelse return error.BashOutcomeUnknown, code, call);
    return codemode.execute(self.backend.allocator, self.backend.io, code, .{
        .readonly = self.readonly_hat,
        .disable_recall = self.disable_recall,
        .protect_assistant_files = true,
        .assistant_state_dir = self.backend.state_dir,
        .workspace = self.workspace(),
        .recall_workspace = if (self.disable_recall) null else self.recall_root orelse self.checkout orelse self.workspace(),
        .blob_workspace = self.backend.state_dir,
        .environ_map = self.backend.environ_map,
        .call_id = call.call_id,
        .cancelled = call.cancelled,
        .observer = call.observer,
        .mcp = self.manager(),
        .delegation = call.delegation,
        .hooks = self.backend.hooks,
    });
}

pub fn inspectChanges(self: *const ToolContext, arena: Allocator, artifacts: []const []const u8) ![]const Evidence {
    return self.inspectEvidence(arena, artifacts, true);
}

pub fn verifyDelivery(self: *const ToolContext, arena: Allocator, expect: isolation.DeliveryRequirement, cancelled: *const std.atomic.Value(bool)) !isolation.DeliveryStatus {
    if (self.boundary.kind != .worktree or self.checkout == null) return .push_unverified;
    const branch = self.boundary.branchName();
    if (branch.len == 0) return .push_unverified;
    const ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch});
    const local = try self.deliveryProbe(arena, cancelled, &.{ "git", "rev-parse", "--verify", "HEAD^{commit}" }) orelse return .push_unverified;
    const head = std.mem.trimEnd(u8, local, "\r\n");
    if (!isolation.isCommit(head)) return .push_unverified;
    const remote = try self.deliveryProbe(arena, cancelled, &.{ "git", "ls-remote", "--exit-code", "--refs", "origin", ref }) orelse return .push_unverified;
    const expected = try std.fmt.allocPrint(arena, "{s}\t{s}", .{ head, ref });
    if (!std.mem.eql(u8, expected, std.mem.trimEnd(u8, remote, "\r\n"))) return .push_unverified;
    if (expect == .push) return .verified;

    const origin = try self.deliveryProbe(arena, cancelled, &.{ "git", "remote", "get-url", "origin" }) orelse return .pr_unverified;
    const repo = std.mem.trimEnd(u8, origin, "\r\n");
    if (repo.len == 0) return .pr_unverified;
    const response = try self.deliveryProbe(arena, cancelled, &.{
        "gh", "pr", "list", "--repo", repo, "--head", branch, "--state", "open", "--json", "headRefName,headRefOid,isCrossRepository",
    }) orelse return .pr_unverified;
    const Entry = struct { headRefName: []const u8, headRefOid: []const u8, isCrossRepository: bool };
    const prs = std.json.parseFromSliceLeaky([]const Entry, arena, response, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .pr_unverified,
    };
    for (prs) |pr| {
        if (!pr.isCrossRepository and std.mem.eql(u8, pr.headRefName, branch) and std.mem.eql(u8, pr.headRefOid, head)) return .verified;
    }
    return .pr_unverified;
}

fn deliveryProbe(self: *const ToolContext, arena: Allocator, cancelled: *const std.atomic.Value(bool), argv: []const []const u8) !?[]const u8 {
    const backend = self.backend;
    const prefix = [_][]const u8{ "/bin/sh", "-c", "export GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1; exec \"$@\"", "delivery-probe" };
    const command = try arena.alloc([]const u8, prefix.len + argv.len);
    @memcpy(command[0..prefix.len], &prefix);
    @memcpy(command[prefix.len..], argv);
    const result = bash.runArgv(backend.allocator, backend.io, command, cancelled, .{
        .workspace = self.checkout,
        .environ_map = backend.environ_map,
        .timeout_ms = 10_000,
        .idle_timeout_ms = 0,
        .max_capture_bytes = 64 * 1024,
    }) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled => return err,
        else => return null,
    };
    defer result.deinit(backend.allocator);
    if (result.exit_code != 0 or result.timed_out or result.stdout_truncated) return null;
    return try arena.dupe(u8, result.stdout);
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
        try evidence.ensureUnusedCapacity(arena, 1);
        evidence.appendAssumeCapacity(.{ .artifact = try arena.dupe(u8, digest) });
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
    if (!std.mem.eql(u8, head, base)) {
        try evidence.ensureUnusedCapacity(arena, 1);
        evidence.appendAssumeCapacity(.{ .git_commit = try arena.dupe(u8, head) });
    }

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
    try evidence.ensureUnusedCapacity(arena, 1);
    evidence.appendAssumeCapacity(.{ .patch = .{
        .baseCommit = try arena.dupe(u8, base),
        .digest = try arena.dupe(u8, path[journal.blob_path_prefix.len..]),
    } });
}

pub fn teardown(self: *ToolContext) CleanupStatus {
    if (self.container) |container| container.deinit();
    if (self.container_config) |loaded| loaded.deinit(self.backend.allocator);
    if (self.remote) |remote| remote.deinit();
    if (self.remote_config) |loaded| loaded.deinit(self.backend.allocator);
    if (self.job_mcp) |*mgr| mgr.deinit();
    if (self.subdir) |dir| dir.close(self.backend.io);
    if (self.checkout) |dir| dir.close(self.backend.io);
    if (self.recall_root) |dir| dir.close(self.backend.io);
    return if (self.boundary.kind == .worktree or self.boundary.kind == .container or self.boundary.kind == .remote) .retained else .released;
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

test {
    std.testing.refAllDecls(Remote);
}

test "attached remote ToolContext executes codemode, watch probes, and completion gates strictly via remote driver with zero host fallback" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const gates = @import("gates.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.createDirPath(io, "local");
    try tmp.dir.createDirPath(io, "remote");
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.writeFile(io, .{ .sub_path = "local/AGENTS.md", .data = "LOCAL_SECRET_INSTRUCTIONS" });
    try tmp.dir.writeFile(io, .{ .sub_path = "remote/AGENTS.md", .data = "REMOTE_INSTRUCTIONS_ONLY" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const global_dir = try std.fs.path.join(allocator, &.{ root, "global" });
    defer allocator.free(global_dir);
    const remote_cwd = try std.fs.path.join(allocator, &.{ root, "remote" });
    defer allocator.free(remote_cwd);

    var local_dir = try tmp.dir.openDir(io, "local", .{});
    defer local_dir.close(io);
    var state_dir = try tmp.dir.openDir(io, "state", .{});
    defer state_dir.close(io);

    const cfg_json = try std.json.Stringify.valueAlloc(allocator, .{
        .remotes = .{
            .reef = .{
                .kind = "ssh",
                .host = "dev@reef",
                .cwd = remote_cwd,
                .connect_timeout_secs = 5,
            },
        },
    }, .{});
    defer allocator.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "global/config.json", .data = cfg_json });

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_HOME", global_dir);

    var loopback = Remote.TestLoopbackDriver{ .expected_host = "dev@reef" };
    const backend: Backend = .{
        .allocator = allocator,
        .io = io,
        .state_dir = state_dir,
        .workspace = local_dir,
        .environ_map = &env,
        .mcp = null,
        .remote_driver = loopback.driver(),
    };

    const spec: Boundary.Spec = .{ .kind = .remote, .profile = "reef" };
    try backend.checkAvailable(spec);
    const prepared = try backend.prepare(null, spec, .{ .id = "dlg_7", .generation = 1 });
    defer prepared.deinit(allocator);
    try std.testing.expectEqual(.attachable, backend.probe(prepared));

    var tools = try backend.attach(null, prepared);
    defer _ = tools.teardown();

    const loaded_instructions = try tools.loadInstructions("BASE");
    defer loaded_instructions.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, loaded_instructions.system_prompt, "REMOTE_INSTRUCTIONS_ONLY") != null);
    try std.testing.expect(std.mem.indexOf(u8, loaded_instructions.system_prompt, "LOCAL_SECRET_INSTRUCTIONS") == null);

    const noop_observer: codemode.HostObserver = .{
        .ctx = @ptrCast(&tools),
        .onToolStarted = struct {
            fn f(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
                allocator.free(card.tool_name);
                allocator.free(card.command);
                allocator.free(card.output);
            }
        }.f,
        .onToolFinished = struct {
            fn f(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
                allocator.free(card.tool_name);
                allocator.free(card.command);
                allocator.free(card.output);
            }
        }.f,
    };
    const noop_bridge: codemode.DelegationBridge = .{
        .ctx = @ptrCast(&tools),
        .onCall = struct {
            fn f(_: *anyopaque, alloc: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
                return .{ .json = try alloc.dupe(u8, "null") };
            }
        }.f,
    };
    const cancelled = std.atomic.Value(bool).init(false);

    const exec_res = try tools.execute(
        \\writeFile("sub dir/it's a file.txt", "line1\nline2");
        \\const content = readFile("sub dir/it's a file.txt");
        \\const out = await bash("pwd && cat 'sub dir/it'\\''s a file.txt'");
        \\return JSON.stringify({ content, exitCode: out.exitCode, stdout: out.stdout });
    , .{
        .call_id = "tc_1",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer exec_res.deinit(allocator);
    try std.testing.expect(!exec_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, exec_res.value, remote_cwd) != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_res.value, "line1\\nline2") != null);
    try std.testing.expectError(error.FileNotFound, local_dir.access(io, "sub dir/it's a file.txt", .{}));

    const blocked = try tools.execute("recall('test')", .{
        .call_id = "tc_2",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer blocked.deinit(allocator);
    try std.testing.expect(blocked.failed);
    try std.testing.expect(std.mem.indexOf(u8, blocked.value, "host fallback is disabled") != null);

    var gate_arena = std.heap.ArenaAllocator.init(allocator);
    defer gate_arena.deinit();
    const pass_gate = try gates.evaluate(gate_arena.allocator(), &tools, .{
        .name = "remote-file-check",
        .cmd = "test -f \"sub dir/it's a file.txt\" && printf remote-gate-ok",
    }, &cancelled, 5_000);
    try std.testing.expect(pass_gate.passed());
    try std.testing.expectEqualStrings("remote-gate-ok", pass_gate.stdout);

    loopback.fail_after_calls = loopback.calls;
    loopback.disconnect_exit_255 = true;

    const fail_gate = try gates.evaluate(gate_arena.allocator(), &tools, .{
        .name = "disconnect-check",
        .cmd = "touch host-fallback-marker",
    }, &cancelled, 5_000);
    try std.testing.expect(!fail_gate.passed());
    try std.testing.expectEqualStrings("RemoteDisconnected", fail_gate.execution_error.?);
    try std.testing.expectError(error.FileNotFound, local_dir.access(io, "host-fallback-marker", .{}));
    try std.testing.expectError(error.BashOutcomeUnknown, tools.execute("await bash('touch host-fallback-marker')", .{
        .call_id = "tc_3",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    }));
    try std.testing.expectError(error.FileNotFound, local_dir.access(io, "host-fallback-marker", .{}));
}

test "attached container and remote ToolContexts execute bash argv arrays verbatim without shell expansion or host fallback" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.createDirPath(io, "local");
    try tmp.dir.createDirPath(io, "remote");
    try tmp.dir.createDirPath(io, "state");

    const container_id = "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2";
    try tmp.dir.writeFile(io, .{
        .sub_path = "fake-runtime",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\[ "$1" = "exec" ] && [ "$2" = "--workdir" ] && [ "$3" = "/workspace/subdir" ] && [ "$4" = "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2" ] || exit 125
        \\shift 4
        \\[ "$1" = "/bin/sh" ] && [ "$2" = "-c" ] && [ "$#" -eq 6 ] || exit 125
        \\exec "$@"
        \\
        ,
    });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const runtime_path = try std.fs.path.join(allocator, &.{ root, "fake-runtime" });
    defer allocator.free(runtime_path);
    const global_dir = try std.fs.path.join(allocator, &.{ root, "global" });
    defer allocator.free(global_dir);
    const remote_cwd = try std.fs.path.join(allocator, &.{ root, "remote" });
    defer allocator.free(remote_cwd);

    var local_dir = try tmp.dir.openDir(io, "local", .{});
    defer local_dir.close(io);
    var state_dir = try tmp.dir.openDir(io, "state", .{});
    defer state_dir.close(io);

    const noop_observer: codemode.HostObserver = .{
        .ctx = @ptrCast(&tmp),
        .onToolStarted = struct {
            fn f(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
                allocator.free(card.tool_name);
                allocator.free(card.command);
                allocator.free(card.output);
            }
        }.f,
        .onToolFinished = struct {
            fn f(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
                allocator.free(card.tool_name);
                allocator.free(card.command);
                allocator.free(card.output);
            }
        }.f,
    };
    const noop_bridge: codemode.DelegationBridge = .{
        .ctx = @ptrCast(&tmp),
        .onCall = struct {
            fn f(_: *anyopaque, alloc: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
                return .{ .json = try alloc.dupe(u8, "null") };
            }
        }.f,
    };
    const cancelled = std.atomic.Value(bool).init(false);
    const expected_payload = "line1\n\nline2 $(echo nope) `id` 'single' \"double\"";
    const verify_script =
        \\const payload = "line1\n\nline2 $(echo nope) `id` 'single' \"double\"";
        \\const out = await bash(["/bin/sh", "-c", "printf '%s|%s' \"$1\" \"$2\"", "_", payload, "-leading-dash"]);
        \\const bad = [];
        \\for (const input of [[], [123], [""]]) {
        \\  try {
        \\    await bash(input);
        \\    bad.push(false);
        \\  } catch (e) {
        \\    bad.push(e instanceof TypeError);
        \\  }
        \\}
        \\return { exitCode: out.exitCode, stdout: out.stdout, bad };
    ;

    const container_backend: Backend = .{ .allocator = allocator, .io = io, .state_dir = state_dir, .workspace = local_dir, .environ_map = null, .mcp = null };
    var container_tools_ctx: ToolContext = .{
        .backend = container_backend,
        .boundary = .{ .kind = .container, .profile = "fake", .status = .prepared },
        .base_commit = null,
    };
    defer _ = container_tools_ctx.teardown();
    container_tools_ctx.container = try Container.init(container_backend.containerHost(), .{
        .name = "fake",
        .runtime = runtime_path,
        .image = "fake:local",
    }, container_id, .{
        .repo = root,
        .subdir = "subdir",
        .baseCommit = "a123456789012345678901234567890123456789",
    });

    const container_res = try container_tools_ctx.execute(verify_script, .{
        .call_id = "tc_container_argv",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer container_res.deinit(allocator);
    try std.testing.expect(!container_res.failed);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, container_res.value, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("exitCode").?.integer);
        try std.testing.expectEqualStrings(expected_payload ++ "|-leading-dash", parsed.value.object.get("stdout").?.string);
        for (parsed.value.object.get("bad").?.array.items) |item| try std.testing.expect(item.bool);
    }

    const quoted_cmd = try Remote.buildCdArgvCommand(allocator, remote_cwd, &.{
        "/bin/sh",
        "-c",
        "printf '%s' \"$1\"",
        "_",
        expected_payload,
    });
    defer allocator.free(quoted_cmd);
    try std.testing.expect(std.mem.indexOf(u8, quoted_cmd, "exec '/bin/sh' '-c'") != null);
    try std.testing.expect(std.mem.indexOf(u8, quoted_cmd, "'\\''single'\\''") != null);

    const cfg_json = try std.json.Stringify.valueAlloc(allocator, .{
        .remotes = .{
            .reef = .{
                .kind = "ssh",
                .host = "dev@reef",
                .cwd = remote_cwd,
                .connect_timeout_secs = 5,
            },
        },
    }, .{});
    defer allocator.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "global/config.json", .data = cfg_json });

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_HOME", global_dir);

    var loopback = Remote.TestLoopbackDriver{ .expected_host = "dev@reef" };
    const remote_backend: Backend = .{
        .allocator = allocator,
        .io = io,
        .state_dir = state_dir,
        .workspace = local_dir,
        .environ_map = &env,
        .mcp = null,
        .remote_driver = loopback.driver(),
    };
    const prepared = try remote_backend.prepare(null, .{ .kind = .remote, .profile = "reef" }, .{ .id = "dlg_68", .generation = 1 });
    defer prepared.deinit(allocator);
    var remote_tools_ctx = try remote_backend.attach(null, prepared);
    defer _ = remote_tools_ctx.teardown();

    const remote_res = try remote_tools_ctx.execute(verify_script, .{
        .call_id = "tc_remote_argv",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer remote_res.deinit(allocator);
    try std.testing.expect(!remote_res.failed);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, remote_res.value, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("exitCode").?.integer);
        try std.testing.expectEqualStrings(expected_payload ++ "|-leading-dash", parsed.value.object.get("stdout").?.string);
        for (parsed.value.object.get("bad").?.array.items) |item| try std.testing.expect(item.bool);
    }

    const remote_pwd = try remote_tools_ctx.execute("const r = await bash(['touch', 'remote-argv-only.txt']); return r.exitCode;", .{
        .call_id = "tc_remote_argv_cwd",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer remote_pwd.deinit(allocator);
    try std.testing.expect(!remote_pwd.failed);
    try tmp.dir.access(io, "remote/remote-argv-only.txt", .{});
    try std.testing.expectError(error.FileNotFound, local_dir.access(io, "remote-argv-only.txt", .{}));
}

test "ToolContext with disable_recall blocks codemode recall() even when workspace logs exist" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try journal.SessionWriter.open(allocator, io, tmp.dir);
    defer writer.close();
    _ = try writer.append(.{ .user_request = .{ .text = "EVIDENCE_ONLY_RECALL_SECRET_42" } });

    const backend: Backend = .{
        .allocator = allocator,
        .io = io,
        .state_dir = tmp.dir,
        .workspace = tmp.dir,
        .environ_map = null,
        .mcp = null,
    };
    var prepared = try backend.prepare(null, .{ .kind = .shared }, null);
    defer prepared.deinit(allocator);
    var ctx = try backend.attach(null, prepared);
    defer _ = ctx.teardown();

    const cancelled = std.atomic.Value(bool).init(false);
    const noop_observer: codemode.HostObserver = .{
        .ctx = @constCast(&cancelled),
        .onToolStarted = struct {
            fn cb(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
                card.deinit(std.testing.allocator);
            }
        }.cb,
        .onToolFinished = struct {
            fn cb(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
                card.deinit(std.testing.allocator);
            }
        }.cb,
    };
    const noop_bridge: codemode.DelegationBridge = .{
        .ctx = @constCast(&cancelled),
        .onCall = struct {
            fn cb(_: *anyopaque, alloc: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
                return .{ .json = try alloc.dupe(u8, "{}") };
            }
        }.cb,
    };

    const allowed = try ctx.execute("const hits = await recall('EVIDENCE_ONLY_RECALL_SECRET_42', 5); return hits.length;", .{
        .call_id = "tc_recall_allowed",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer allowed.deinit(allocator);
    try std.testing.expect(!allowed.failed);
    try std.testing.expect(allowed.invoked_recall);
    try std.testing.expectEqualStrings("1", allowed.value);

    ctx.disable_recall = true;
    const blocked = try ctx.execute("return await recall('EVIDENCE_ONLY_RECALL_SECRET_42', 5);", .{
        .call_id = "tc_recall_blocked",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer blocked.deinit(allocator);
    try std.testing.expect(blocked.failed);
    try std.testing.expect(!blocked.invoked_recall);
    try std.testing.expect(std.mem.indexOf(u8, blocked.value, "disabled") != null);
}

test "ToolContext.attach wires readonly_hat for .readonly boundaries and blocks mutating host calls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "existing.txt", .data = "read-only-fixture\n" });

    const backend: Backend = .{
        .allocator = allocator,
        .io = io,
        .state_dir = tmp.dir,
        .workspace = tmp.dir,
        .environ_map = null,
        .mcp = null,
    };
    const prepared = try backend.prepare(null, .{ .kind = .readonly }, null);
    defer prepared.deinit(allocator);
    var ctx = try backend.attach(null, prepared);
    defer _ = ctx.teardown();

    try std.testing.expect(ctx.readonly_hat);
    var cancelled = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.ReadonlyHat, ctx.runCommand("printf nope", &cancelled, 5000));
    const noop_observer: codemode.HostObserver = .{
        .ctx = @constCast(&cancelled),
        .onToolStarted = struct {
            fn cb(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
                card.deinit(std.testing.allocator);
            }
        }.cb,
        .onToolFinished = struct {
            fn cb(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
                card.deinit(std.testing.allocator);
            }
        }.cb,
    };
    const noop_bridge: codemode.DelegationBridge = .{
        .ctx = @constCast(&cancelled),
        .onCall = struct {
            fn cb(_: *anyopaque, alloc: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
                return .{ .json = try alloc.dupe(u8, "{}") };
            }
        }.cb,
    };

    const read_res = try ctx.execute("return await readFile('existing.txt');", .{
        .call_id = "ro_read",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer read_res.deinit(allocator);
    try std.testing.expect(!read_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, read_res.value, "read-only-fixture") != null);

    const write_res = try ctx.execute("await writeFile('pwn.txt', 'bad'); return 'ok';", .{
        .call_id = "ro_write",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer write_res.deinit(allocator);
    try std.testing.expect(write_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, write_res.value, "Readonly hats cannot run shell commands or mutate the workspace") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "pwn.txt", .{}));

    const bash_res = try ctx.execute("return await bash('touch pwn2.txt');", .{
        .call_id = "ro_bash",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer bash_res.deinit(allocator);
    try std.testing.expect(bash_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, bash_res.value, "Readonly hats cannot run shell commands or mutate the workspace") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "pwn2.txt", .{}));

    const jobs_res = try ctx.execute("return await jobs.list();", .{
        .call_id = "ro_jobs",
        .cancelled = &cancelled,
        .observer = noop_observer,
        .delegation = noop_bridge,
    });
    defer jobs_res.deinit(allocator);
    try std.testing.expect(jobs_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, jobs_res.value, "Readonly hats cannot run shell commands or mutate the workspace") != null);
}
