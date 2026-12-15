const std = @import("std");
const bash = @import("../agent/bash.zig");
const config = @import("../config.zig");
const instructions = @import("../instructions.zig");
const journal = @import("../journal/event_log.zig");
const isolation = @import("isolation.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Container = @This();
const Profile = config.ContainerProfile;
const Boundary = isolation.Boundary;
const Target = isolation.Target;
const idle = std.atomic.Value(bool).init(false);
const workspace = "/workspace";
const control_timeout_ms = 15_000;
const stop_timeout_ms = 500;
pub const max_bytes = bash.max_memory_capture_bytes;
pub const Liveness = enum { attachable, stopped, missing, unknown };

pub const Host = struct {
    allocator: Allocator,
    io: Io,
    state_dir: ?Dir,
    environ_map: ?*const std.process.Environ.Map,

    pub fn profile(self: Host, name: []const u8) !config.LoadedConfig {
        const env = self.environ_map orelse return error.BoundaryUnavailable;
        const global = try @import("../instructions.zig").resolveGlobalDir(self.allocator, env) orelse return error.BoundaryUnavailable;
        defer self.allocator.free(global);
        const loaded = try config.load(self.allocator, self.io, .{ .global_dir = global });
        errdefer loaded.deinit(self.allocator);
        _ = try findProfile(loaded, name);
        return loaded;
    }

    fn runtime(self: Host, profile_config: Profile, argv: []const []const u8, cancelled: *const std.atomic.Value(bool), stdin: ?[]const u8, timeout_ms: u64, idle_timeout_ms: u64) !bash.BashResult {
        return self.runRuntime(profile_config, argv, cancelled, .{ .stdin_data = stdin, .timeout_ms = timeout_ms, .idle_timeout_ms = idle_timeout_ms });
    }

    fn runRuntime(self: Host, profile_config: Profile, argv: []const []const u8, cancelled: *const std.atomic.Value(bool), options: bash.BashOptions) !bash.BashResult {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(self.allocator);
        try args.append(self.allocator, profile_config.runtime);
        try args.appendSlice(self.allocator, argv);
        var opts = options;
        opts.environ_map = self.environ_map;
        return bash.runArgv(self.allocator, self.io, args.items, cancelled, opts);
    }

    fn git(self: Host, dir: []const u8, argv: []const []const u8, stdin: ?[]const u8) ![]u8 {
        var env = std.process.Environ.Map.init(self.allocator);
        defer env.deinit();
        try env.put("GIT_CONFIG_NOSYSTEM", "1");
        try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(self.allocator);
        try args.appendSlice(self.allocator, &.{ "git", "--no-replace-objects", "-C", dir });
        try args.appendSlice(self.allocator, argv);
        const result = try bash.runArgv(self.allocator, self.io, args.items, &idle, .{
            .environ_map = &env,
            .stdin_data = stdin,
            .timeout_ms = control_timeout_ms,
            .idle_timeout_ms = 0,
        });
        return checkedOutput(self.allocator, result, error.GitCommandFailed);
    }

    fn basePack(self: Host, target: Target) ![]u8 {
        const base = target.baseCommit orelse return error.ContainerBaseUnavailable;
        var input: [65]u8 = undefined;
        const revision = try std.fmt.bufPrint(&input, "{s}\n", .{base});
        return self.git(target.repo, &.{ "pack-objects", "--stdout", "--revs" }, revision);
    }
};

pub fn findProfile(loaded: config.LoadedConfig, name: []const u8) !Profile {
    var found: ?Profile = null;
    for (loaded.container_profiles) |candidate| {
        if (!std.mem.eql(u8, name, candidate.name)) continue;
        if (found != null or !candidate.valid()) return error.InvalidContainerProfile;
        found = candidate;
    }
    return found orelse error.BoundaryUnavailable;
}

host: Host,
profile: Profile,
id: []const u8,
target: Target,
cwd: []const u8,
lease: ?Io.File = null,

pub fn init(host: Host, profile_config: Profile, id: []const u8, target: Target) !Container {
    if (!isContainerId(id)) return error.InvalidContainerHandle;
    if (!target.valid() or target.baseCommit == null) return error.ContainerBaseUnavailable;
    return .{
        .host = host,
        .profile = profile_config,
        .id = id,
        .target = target,
        .cwd = try std.fs.path.join(host.allocator, &.{ workspace, target.subdir }),
    };
}

pub fn deinit(self: Container) void {
    if (self.lease) |lease| lease.close(self.host.io);
    self.host.allocator.free(self.cwd);
}

fn isContainerId(id: []const u8) bool {
    if (id.len != 64) return false;
    for (id) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

pub fn prepare(host: Host, profile_config: Profile, target: Target, job_id: []const u8, generation: u64) !Boundary.Runtime {
    if (!target.valid() or target.baseCommit == null) return error.ContainerBaseUnavailable;
    const state = host.state_dir orelse return error.AssistantDirectoryRequiredForContainer;
    var state_path: [std.fs.max_path_bytes]u8 = undefined;
    const state_len = try state.realPath(host.io, &state_path);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(state_path[0..state_len], &hash, .{});
    const namespace = std.fmt.bytesToHex(hash[0..8], .lower);
    const name = try std.fmt.allocPrint(host.allocator, "simplex-{s}-{s}-{d}", .{ &namespace, job_id, generation });
    defer host.allocator.free(name);
    const pack = try host.basePack(target);
    defer host.allocator.free(pack);
    const created = try host.runtime(profile_config, &.{
        "create",     "--name",             name,             "--network",           @tagName(profile_config.network),
        "--cap-drop", "ALL",                "--security-opt", "no-new-privileges",   "--workdir",
        "/",          "--entrypoint",       "/bin/bash",      "--pull",              "never",
        "--",         profile_config.image, "-c",             "exec sleep infinity",
    }, &idle, null, control_timeout_ms, 0);
    const output = try checkedOutput(host.allocator, created, error.ContainerCreateFailed);
    defer host.allocator.free(output);
    const id = try host.allocator.dupe(u8, std.mem.trim(u8, output, "\r\n"));
    errdefer host.allocator.free(id);
    if (!isContainerId(id)) return error.InvalidContainerHandle;
    errdefer {
        if (host.runtime(profile_config, &.{ "rm", "--force", id }, &idle, null, stop_timeout_ms, 0)) |result| {
            result.deinit(host.allocator);
        } else |_| {}
    }
    const container = try init(host, profile_config, id, target);
    defer container.deinit();
    try container.start();
    host.allocator.free(try container.checked("/", &.{ "mkdir", "--", workspace }, null));
    const base = target.baseCommit.?;
    host.allocator.free(try container.checked(workspace, &.{ "git", "init", "-q", "--template=", objectFormat(base) }, null));
    host.allocator.free(try container.checked(workspace, &.{ "git", "unpack-objects", "-q" }, pack));
    host.allocator.free(try container.checked(workspace, &.{ "git", "checkout", "--quiet", "--detach", base }, null));
    host.allocator.free(try container.checked(container.cwd, &.{ "/bin/bash", "-c", "test -r . && test -w . && command -v cat head mkdir >/dev/null" }, null));
    if (!container.stop()) return error.ContainerContactUnknown;
    return .{
        .handle = .{ .container = id },
        .capabilities = .{ .exec = true, .read_files = true, .write_files = true, .reattach = true },
        .enforcement = .enforced,
    };
}

fn objectFormat(base: []const u8) []const u8 {
    return if (base.len == 64) "--object-format=sha256" else "--object-format=sha1";
}

fn control(self: Container, argv: []const []const u8, timeout_ms: u64) ![]u8 {
    const result = try self.host.runtime(self.profile, argv, &idle, null, timeout_ms, 0);
    return checkedOutput(self.host.allocator, result, error.ContainerControlFailed);
}

fn start(self: Container) !void {
    self.host.allocator.free(try self.control(&.{ "start", self.id }, control_timeout_ms));
}

pub fn attach(self: *Container) !void {
    const state = self.host.state_dir orelse return error.AssistantDirectoryRequiredForContainer;
    const leases = try state.createDirPathOpen(self.host.io, "container-leases", .{ .permissions = .fromMode(0o700) });
    defer leases.close(self.host.io);
    const lease = try leases.createFile(self.host.io, self.id, .{ .truncate = false, .permissions = .fromMode(0o600) });
    errdefer lease.close(self.host.io);
    const deadline = Io.Clock.awake.now(self.host.io).toMilliseconds() + 1500;
    while (!try lease.tryLock(self.host.io, .exclusive)) {
        if (Io.Clock.awake.now(self.host.io).toMilliseconds() >= deadline) return error.ContainerInUse;
        try self.host.io.sleep(.fromMilliseconds(10), .awake);
    }
    try self.restart();
    self.lease = lease;
}

pub fn restart(self: Container) !void {
    switch (probe(self.host, self.profile, self.id, control_timeout_ms)) {
        .attachable => if (!self.stop()) return error.ContainerContactUnknown,
        .stopped => {},
        .missing => return error.ContainerMissing,
        .unknown => return error.ContainerContactUnknown,
    }
    try self.start();
    errdefer _ = self.stop();
    self.host.allocator.free(try self.checked(self.cwd, &.{ "/bin/bash", "-c", "test -r . && test -w ." }, null));
}

pub fn stop(self: Container) bool {
    const output = self.control(&.{ "stop", "--time", "0", self.id }, stop_timeout_ms) catch {
        return switch (probe(self.host, self.profile, self.id, stop_timeout_ms)) {
            .stopped, .missing => true,
            .attachable, .unknown => false,
        };
    };
    self.host.allocator.free(output);
    return true;
}

pub fn probe(host: Host, profile_config: Profile, id: []const u8, timeout_ms: u64) Liveness {
    if (!isContainerId(id)) return .unknown;
    const result = host.runtime(profile_config, &.{ "inspect", "--format", "{{.State.Status}}", id }, &idle, null, timeout_ms, 0) catch return .unknown;
    defer result.deinit(host.allocator);
    if (result.timed_out or result.stdout_truncated) return .unknown;
    if (result.exit_code == 0) {
        const status = std.mem.trim(u8, result.stdout, "\r\n");
        if (std.mem.eql(u8, status, "running")) return .attachable;
        for ([_][]const u8{ "created", "configured", "exited", "stopped" }) |stopped| {
            if (std.mem.eql(u8, status, stopped)) return .stopped;
        }
        return .unknown;
    }
    var filter_buf: [67]u8 = undefined;
    const filter = std.fmt.bufPrint(&filter_buf, "id={s}", .{id}) catch unreachable;
    const listing = host.runtime(profile_config, &.{ "ps", "-a", "--no-trunc", "--filter", filter, "--format", "{{.ID}}" }, &idle, null, timeout_ms, 0) catch return .unknown;
    defer listing.deinit(host.allocator);
    if (listing.exit_code == 0 and std.mem.trim(u8, listing.stdout, "\r\n").len == 0) return .missing;
    return .unknown;
}

pub fn exec(self: Container, cwd: []const u8, argv: []const []const u8, cancelled: *const std.atomic.Value(bool), stdin: ?[]const u8, timeout_ms: u64, idle_timeout_ms: u64) !bash.BashResult {
    return self.execWithCapture(cwd, argv, cancelled, stdin, timeout_ms, idle_timeout_ms, null);
}

pub fn execWithCapture(self: Container, cwd: []const u8, argv: []const []const u8, cancelled: *const std.atomic.Value(bool), stdin: ?[]const u8, timeout_ms: u64, idle_timeout_ms: u64, blob_workspace: ?Dir) !bash.BashResult {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(self.host.allocator);
    try args.appendSlice(self.host.allocator, &.{ "exec", "--workdir", cwd });
    if (stdin != null) try args.append(self.host.allocator, "--interactive");
    try args.append(self.host.allocator, self.id);
    try args.appendSlice(self.host.allocator, argv);
    return self.host.runRuntime(self.profile, args.items, cancelled, .{
        .stdin_data = stdin,
        .timeout_ms = timeout_ms,
        .idle_timeout_ms = idle_timeout_ms,
        .blob_workspace = blob_workspace,
    });
}

pub fn checked(self: Container, cwd: []const u8, argv: []const []const u8, stdin: ?[]const u8) ![]u8 {
    const result = try self.exec(cwd, argv, &idle, stdin, control_timeout_ms, 0);
    return checkedOutput(self.host.allocator, result, error.ContainerCommandFailed);
}

fn checkedOutput(allocator: Allocator, result: bash.BashResult, command_error: anyerror) ![]u8 {
    errdefer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.timed_out) return error.ContainerCommandTimedOut;
    if (result.exit_code != 0) return command_error;
    if (result.stdout_truncated) return error.ContainerOutputTooLarge;
    return result.stdout;
}

pub fn loadInstructions(self: Container, base_prompt: []const u8) !instructions.LoadedInstructions {
    const allocator = self.host.allocator;
    var prompt: std.ArrayList(u8) = .empty;
    defer prompt.deinit(allocator);
    var paths: std.ArrayList([]u8) = .empty;
    errdefer for (paths.items) |path| allocator.free(path);
    defer paths.deinit(allocator);
    try prompt.appendSlice(allocator, base_prompt);
    var remaining = instructions.max_instruction_bytes;
    var dir_len = workspace.len;
    while (true) {
        const dir = self.cwd[0..dir_len];
        if (!try self.appendInstruction(&prompt, &paths, &remaining, dir, "AGENTS.override.md")) {
            _ = try self.appendInstruction(&prompt, &paths, &remaining, dir, "AGENTS.md");
        }
        _ = try self.appendInstruction(&prompt, &paths, &remaining, dir, "AGENTS.local.md");
        if (dir_len == self.cwd.len or remaining == 0) break;
        const rest = self.cwd[dir_len + 1 ..];
        dir_len += 1 + (std.mem.indexOfScalar(u8, rest, '/') orelse rest.len);
    }
    if (self.host.environ_map) |env| {
        if (env.get("SIMPLEX_WORKER_AGENTS_FILE")) |path| {
            if (path.len != 0) _ = try self.appendInstruction(&prompt, &paths, &remaining, self.cwd, path);
        }
    }
    const system_prompt = try prompt.toOwnedSlice(allocator);
    errdefer allocator.free(system_prompt);
    return .{ .system_prompt = system_prompt, .paths = try paths.toOwnedSlice(allocator) };
}

fn appendInstruction(self: Container, prompt: *std.ArrayList(u8), paths: *std.ArrayList([]u8), remaining: *usize, dir: []const u8, path: []const u8) !bool {
    if (remaining.* == 0) return false;
    const allocator = self.host.allocator;
    const full_path = if (std.fs.path.isAbsolute(path)) try allocator.dupe(u8, path) else try std.fs.path.join(allocator, &.{ dir, path });
    var owned = false;
    defer if (!owned) allocator.free(full_path);
    for (paths.items) |seen| if (std.mem.eql(u8, seen, full_path)) return true;
    var limit: [20]u8 = undefined;
    const count = try std.fmt.bufPrint(&limit, "{d}", .{remaining.* + 1});
    const bytes = try self.checked(dir, &.{ "/bin/bash", "-c", "if [ -f \"$1\" ] && [ -s \"$1\" ]; then head -c \"$2\" -- \"$1\"; fi", "instructions", path, count }, null);
    defer allocator.free(bytes);
    if (bytes.len == 0) return false;
    const safe = try journal.sanitizeUtf8Alloc(allocator, bytes);
    defer allocator.free(safe);
    const text = std.mem.trim(u8, safe, " \t\r\n");
    if (text.len != 0) {
        const clipped = instructions.truncateUtf8(text, remaining.*);
        try prompt.print(allocator, "\n\n# Instructions from {s}\n\n{s}", .{ full_path, clipped });
        try paths.append(allocator, full_path);
        owned = true;
        remaining.* -= clipped.len;
    }
    return true;
}

pub fn inspectChanges(self: Container, arena: Allocator, evidence: *std.ArrayList(isolation.Evidence)) !void {
    const allocator = self.host.allocator;
    const base = self.target.baseCommit.?;
    const head_raw = try self.checked(workspace, &.{ "git", "--no-replace-objects", "rev-parse", "--verify", "HEAD^{commit}" }, null);
    defer allocator.free(head_raw);
    const head = std.mem.trimEnd(u8, head_raw, "\r\n");
    if (!(isolation.Evidence{ .git_commit = head }).valid()) return error.InvalidContainerCommit;

    const patch = try self.checked(workspace, &.{ "/bin/bash", "-ec", patch_script, "evidence", head, base }, null);
    defer allocator.free(patch);
    if (patch.len == 0 and std.mem.eql(u8, head, base)) return;
    const state = self.host.state_dir orelse return error.ArtifactStoreUnavailable;

    var random: [16]u8 = undefined;
    try self.host.io.randomSecure(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    var name_buf: ["container-evidence-".len + hex.len]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "container-evidence-{s}", .{&hex});
    try state.createDir(self.host.io, name, .fromMode(0o700));
    defer state.deleteTree(self.host.io, name) catch {};
    var state_path: [std.fs.max_path_bytes]u8 = undefined;
    const state_len = try state.realPath(self.host.io, &state_path);
    const path = try std.fs.path.join(allocator, &.{ state_path[0..state_len], name });
    defer allocator.free(path);
    allocator.free(try self.host.git(path, &.{ "init", "--bare", "-q", "--template=", objectFormat(base) }, null));
    const base_revision = try std.fmt.allocPrint(allocator, "{s}\n", .{base});
    defer allocator.free(base_revision);
    const base_pack = try self.checked(workspace, &.{ "git", "--no-replace-objects", "pack-objects", "--stdout", "--revs" }, base_revision);
    defer allocator.free(base_pack);
    allocator.free(try self.host.git(path, &.{ "index-pack", "--strict", "--stdin" }, base_pack));
    const base_kind = try self.host.git(path, &.{ "cat-file", "-t", base }, null);
    defer allocator.free(base_kind);
    if (!std.mem.eql(u8, base_kind, "commit\n")) return error.InvalidContainerCommit;

    if (!std.mem.eql(u8, head, base)) {
        const revisions = try std.fmt.allocPrint(allocator, "{s}\n^{s}\n", .{ head, base });
        defer allocator.free(revisions);
        const pack = try self.checked(workspace, &.{ "git", "--no-replace-objects", "pack-objects", "--stdout", "--revs" }, revisions);
        defer allocator.free(pack);
        allocator.free(try self.host.git(path, &.{ "index-pack", "--strict", "--stdin" }, pack));
        const kind = try self.host.git(path, &.{ "cat-file", "-t", head }, null);
        defer allocator.free(kind);
        if (!std.mem.eql(u8, kind, "commit\n")) return error.InvalidContainerCommit;
        const digest = try self.exportBlob(arena, state, pack);
        try evidence.ensureUnusedCapacity(arena, 2);
        evidence.appendAssumeCapacity(.{ .git_commit = try arena.dupe(u8, head) });
        evidence.appendAssumeCapacity(.{ .artifact = digest });
    }
    if (patch.len != 0) {
        allocator.free(try self.host.git(path, &.{ "read-tree", base }, null));
        allocator.free(try self.host.git(path, &.{ "apply", "--check", "--cached", "--binary", "-" }, patch));
        try evidence.ensureUnusedCapacity(arena, 1);
        evidence.appendAssumeCapacity(.{ .patch = .{ .baseCommit = try arena.dupe(u8, base), .digest = try self.exportBlob(arena, state, patch) } });
    }
}

fn exportBlob(self: Container, arena: Allocator, state: Dir, bytes: []const u8) ![]u8 {
    const allocator = self.host.allocator;
    const path = try journal.writeBlob(allocator, self.host.io, state, bytes);
    defer allocator.free(path);
    const stored = try journal.readBlob(allocator, self.host.io, state, path, max_bytes + 1);
    defer allocator.free(stored);
    if (!std.mem.eql(u8, bytes, stored)) return error.ArtifactDigestMismatch;
    return arena.dupe(u8, path[journal.blob_path_prefix.len..]);
}

const patch_script =
    \\d=$(mktemp -d)
    \\trap 'rm -rf -- "$d"' EXIT
    \\export GIT_INDEX_FILE="$d/index"
    \\git --no-replace-objects read-tree "$1"
    \\git --no-replace-objects add -A
    \\git --no-replace-objects diff --cached --binary --no-ext-diff --no-textconv --no-renames "$2" --
;
