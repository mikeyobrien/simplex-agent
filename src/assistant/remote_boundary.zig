const std = @import("std");
const bash = @import("../agent/bash.zig");
const codemode = @import("../agent/codemode.zig");
const config = @import("../config.zig");
const instructions = @import("../instructions.zig");
const journal = @import("../journal/event_log.zig");
const tools = @import("../agent/tools.zig");
const container_tools = @import("container_tools.zig");
const isolation = @import("isolation.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Cancel = std.atomic.Value(bool);
const Remote = @This();
const Profile = config.RemoteProfile;
const Boundary = isolation.Boundary;
const Target = isolation.Target;

pub const max_bytes = bash.max_memory_capture_bytes;
const control_timeout_margin_ms: u64 = 5_000;
const file_timeout_ms: u64 = 30_000;
const idle_cancel = Cancel.init(false);

pub const Liveness = enum { attachable, stopped, missing, unknown };
pub const Execution = container_tools.Execution;

pub const ExecRequest = struct {
    argv: []const []const u8,
    stdin: ?[]const u8 = null,
    timeout_ms: u64 = bash.default_timeout_ms,
    idle_timeout_ms: u64 = 0,
    blob_workspace: ?Dir = null,
    environ_map: ?*const std.process.Environ.Map = null,
};

pub const Driver = struct {
    ctx: *anyopaque,
    runFn: *const fn (
        ctx: *anyopaque,
        allocator: Allocator,
        io: Io,
        request: ExecRequest,
        cancelled: *const Cancel,
    ) anyerror!bash.BashResult,

    pub fn run(
        self: Driver,
        allocator: Allocator,
        io: Io,
        request: ExecRequest,
        cancelled: *const Cancel,
    ) anyerror!bash.BashResult {
        return self.runFn(self.ctx, allocator, io, request, cancelled);
    }
};

pub const Host = struct {
    allocator: Allocator,
    io: Io,
    state_dir: ?Dir,
    environ_map: ?*const std.process.Environ.Map,
    driver: ?Driver = null,

    pub fn profile(self: Host, name: []const u8) !config.LoadedConfig {
        const env = self.environ_map orelse return error.BoundaryUnavailable;
        const global = try instructions.resolveGlobalDir(self.allocator, env) orelse return error.BoundaryUnavailable;
        defer self.allocator.free(global);
        const loaded = try config.load(self.allocator, self.io, .{ .global_dir = global });
        errdefer loaded.deinit(self.allocator);
        _ = try findProfile(loaded, name);
        return loaded;
    }

    pub fn runExec(self: Host, request: ExecRequest, cancelled: *const Cancel) !bash.BashResult {
        if (self.driver) |driver| {
            return driver.run(self.allocator, self.io, request, cancelled);
        }
        return bash.runArgv(self.allocator, self.io, request.argv, cancelled, .{
            .stdin_data = request.stdin,
            .timeout_ms = request.timeout_ms,
            .idle_timeout_ms = request.idle_timeout_ms,
            .blob_workspace = request.blob_workspace,
            .environ_map = request.environ_map,
        });
    }
};

pub fn findProfile(loaded: config.LoadedConfig, name: []const u8) !Profile {
    var found: ?Profile = null;
    for (loaded.remotes) |candidate| {
        if (!std.mem.eql(u8, name, candidate.name)) continue;
        if (found != null or !candidate.valid()) return error.InvalidRemoteProfile;
        found = candidate;
    }
    return found orelse error.BoundaryUnavailable;
}

pub fn resolveCwd(allocator: Allocator, profile_config: Profile, target: ?Target) ![]u8 {
    const cwd = if (target) |t|
        try t.workingDir(allocator)
    else if (profile_config.cwd) |default_cwd|
        try allocator.dupe(u8, default_cwd)
    else
        return error.RemoteCwdRequired;
    errdefer allocator.free(cwd);
    if (!config.isValidRemoteCwd(cwd)) return error.InvalidRemoteCwd;
    return cwd;
}

pub fn appendShellSingleQuoted(out: *std.ArrayList(u8), allocator: Allocator, text: []const u8) Allocator.Error!void {
    try out.append(allocator, '\'');
    for (text) |byte| {
        if (byte == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, byte);
        }
    }
    try out.append(allocator, '\'');
}

pub fn buildCdBashCommand(allocator: Allocator, cwd: []const u8, command: []const u8) ![]u8 {
    if (!config.isValidRemoteCwd(cwd)) return error.InvalidRemoteCwd;
    if (command.len == 0 or hasNul(command)) return error.InvalidCommand;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "cd -- ");
    try appendShellSingleQuoted(&out, allocator, cwd);
    try out.appendSlice(allocator, " || exit 126; if command -v bash >/dev/null 2>&1; then exec bash -c ");
    try appendShellSingleQuoted(&out, allocator, command);
    try out.appendSlice(allocator, "; else exec /bin/sh -c ");
    try appendShellSingleQuoted(&out, allocator, command);
    try out.appendSlice(allocator, "; fi");
    return out.toOwnedSlice(allocator);
}

pub fn buildCdArgvCommand(allocator: Allocator, cwd: []const u8, argv: []const []const u8) ![]u8 {
    if (!config.isValidRemoteCwd(cwd)) return error.InvalidRemoteCwd;
    if (argv.len == 0 or argv[0].len == 0) return error.InvalidCommand;
    for (argv) |arg| {
        if (hasNul(arg)) return error.InvalidCommand;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "cd -- ");
    try appendShellSingleQuoted(&out, allocator, cwd);
    if (argv[0][0] == '-') {
        try out.appendSlice(allocator, " || exit 126;");
    } else {
        try out.appendSlice(allocator, " || exit 126; exec");
    }
    for (argv) |arg| {
        try out.append(allocator, ' ');
        try appendShellSingleQuoted(&out, allocator, arg);
    }
    return out.toOwnedSlice(allocator);
}

pub fn buildReadFileCommand(allocator: Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (!config.isValidRemoteCwd(cwd)) return error.InvalidRemoteCwd;
    if (path.len == 0 or hasNul(path)) return error.InvalidArguments;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "cd -- ");
    try appendShellSingleQuoted(&out, allocator, cwd);
    try out.appendSlice(allocator, " && test -f ");
    try appendShellSingleQuoted(&out, allocator, path);
    try out.appendSlice(allocator, " && head -c 16777216 -- ");
    try appendShellSingleQuoted(&out, allocator, path);
    return out.toOwnedSlice(allocator);
}

pub fn buildWriteFileCommand(allocator: Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (!config.isValidRemoteCwd(cwd)) return error.InvalidRemoteCwd;
    if (path.len == 0 or hasNul(path)) return error.InvalidArguments;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "cd -- ");
    try appendShellSingleQuoted(&out, allocator, cwd);
    if (std.fs.path.dirnamePosix(path)) |parent| {
        if (parent.len != 0 and !std.mem.eql(u8, parent, ".") and !std.mem.eql(u8, parent, "/")) {
            try out.appendSlice(allocator, " && mkdir -p -- ");
            try appendShellSingleQuoted(&out, allocator, parent);
        }
    }
    try out.appendSlice(allocator, " && cat > ");
    try appendShellSingleQuoted(&out, allocator, path);
    return out.toOwnedSlice(allocator);
}

fn buildCheckCwdCommand(allocator: Allocator, cwd: []const u8) ![]u8 {
    if (!config.isValidRemoteCwd(cwd)) return error.InvalidRemoteCwd;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "cd -- ");
    try appendShellSingleQuoted(&out, allocator, cwd);
    try out.appendSlice(allocator, " && test -d . && test -r .");
    return out.toOwnedSlice(allocator);
}

const BuiltSshArgv = struct {
    argv: [][]const u8,
    connect_timeout_arg: []u8,
    port_arg: ?[]u8,

    fn deinit(self: BuiltSshArgv, allocator: Allocator) void {
        allocator.free(self.argv);
        allocator.free(self.connect_timeout_arg);
        if (self.port_arg) |p| allocator.free(p);
    }
};

fn buildSshArgv(allocator: Allocator, profile_config: Profile, remote_command: []const u8) !BuiltSshArgv {
    if (!profile_config.valid()) return error.InvalidRemoteProfile;
    const connect_timeout_arg = try std.fmt.allocPrint(allocator, "ConnectTimeout={d}", .{profile_config.connect_timeout_secs});
    errdefer allocator.free(connect_timeout_arg);
    const port_arg = if (profile_config.port) |port| try std.fmt.allocPrint(allocator, "{d}", .{port}) else null;
    errdefer if (port_arg) |p| allocator.free(p);

    var args: std.ArrayList([]const u8) = .empty;
    errdefer args.deinit(allocator);
    try args.appendSlice(allocator, &.{
        "ssh",
        "-T",
        "-o",
        "BatchMode=yes",
        "-o",
        connect_timeout_arg,
    });
    if (port_arg) |port_text| {
        try args.appendSlice(allocator, &.{ "-p", port_text });
    }
    if (profile_config.identity_file) |identity_file| {
        try args.appendSlice(allocator, &.{ "-i", identity_file });
    }
    try args.appendSlice(allocator, profile_config.ssh_args);
    try args.appendSlice(allocator, &.{ "--", profile_config.host, remote_command });

    return .{
        .argv = try args.toOwnedSlice(allocator),
        .connect_timeout_arg = connect_timeout_arg,
        .port_arg = port_arg,
    };
}

fn controlTimeoutMs(profile_config: Profile) u64 {
    return @as(u64, profile_config.connect_timeout_secs) * 1000 + control_timeout_margin_ms;
}

fn isRemoteHandle(id: []const u8) bool {
    if (id.len == 0) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
    }
    return true;
}

host: Host,
profile: Profile,
id: []const u8,
cwd: []const u8,

pub fn init(host: Host, profile_config: Profile, id: []const u8, cwd: []const u8) !Remote {
    if (!profile_config.valid()) return error.InvalidRemoteProfile;
    if (!isRemoteHandle(id)) return error.InvalidRemoteHandle;
    if (!config.isValidRemoteCwd(cwd)) return error.InvalidRemoteCwd;
    return .{
        .host = host,
        .profile = profile_config,
        .id = id,
        .cwd = try host.allocator.dupe(u8, cwd),
    };
}

pub fn deinit(self: Remote) void {
    self.host.allocator.free(self.cwd);
}

pub fn prepare(host: Host, profile_config: Profile, cwd: []const u8, job_id: []const u8, generation: u64) !Boundary.Runtime {
    if (!profile_config.valid()) return error.InvalidRemoteProfile;
    if (!config.isValidRemoteCwd(cwd)) return error.InvalidRemoteCwd;
    const check_cmd = try buildCheckCwdCommand(host.allocator, cwd);
    defer host.allocator.free(check_cmd);

    const result = runSsh(host, profile_config, check_cmd, &idle_cancel, null, controlTimeoutMs(profile_config), 0, null) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled, error.InvalidRemoteProfile, error.RemoteDisconnected => return err,
        else => return error.RemotePrepareFailed,
    };
    defer result.deinit(host.allocator);
    if (result.timed_out) return error.RemoteTimedOut;
    if (result.exit_code != 0) return error.RemotePrepareFailed;

    const handle = try std.fmt.allocPrint(host.allocator, "ssh-{s}-{s}-{d}", .{ profile_config.name, job_id, generation });
    errdefer host.allocator.free(handle);
    if (!isRemoteHandle(handle)) return error.InvalidRemoteHandle;
    return .{
        .handle = .{ .remote = handle },
        .capabilities = .{ .exec = true, .read_files = true, .write_files = true, .reattach = true },
        .enforcement = .enforced,
    };
}

pub fn attach(self: Remote) !void {
    const check_cmd = try buildCheckCwdCommand(self.host.allocator, self.cwd);
    defer self.host.allocator.free(check_cmd);
    const result = try runSsh(self.host, self.profile, check_cmd, &idle_cancel, null, controlTimeoutMs(self.profile), 0, null);
    defer result.deinit(self.host.allocator);
    if (result.timed_out) return error.RemoteTimedOut;
    if (result.exit_code != 0) return error.RemoteAttachFailed;
}

pub fn probe(host: Host, profile_config: Profile, cwd: ?[]const u8, timeout_ms: u64) Liveness {
    if (!profile_config.valid()) return .unknown;
    const cmd = if (cwd) |dir|
        buildCheckCwdCommand(host.allocator, dir) catch return .unknown
    else
        host.allocator.dupe(u8, "true") catch return .unknown;
    defer host.allocator.free(cmd);

    const result = runSsh(host, profile_config, cmd, &idle_cancel, null, timeout_ms, 0, null) catch return .unknown;
    defer result.deinit(host.allocator);
    if (result.timed_out) return .unknown;
    if (result.exit_code == 0) return .attachable;
    return .missing;
}

fn runSsh(
    host: Host,
    profile_config: Profile,
    remote_command: []const u8,
    cancelled: *const Cancel,
    stdin: ?[]const u8,
    timeout_ms: u64,
    idle_timeout_ms: u64,
    blob_workspace: ?Dir,
) !bash.BashResult {
    if (cancelled.load(.acquire)) return error.Cancelled;
    const built = try buildSshArgv(host.allocator, profile_config, remote_command);
    defer built.deinit(host.allocator);

    const result = host.runExec(.{
        .argv = built.argv,
        .stdin = stdin,
        .timeout_ms = timeout_ms,
        .idle_timeout_ms = idle_timeout_ms,
        .blob_workspace = blob_workspace,
        .environ_map = host.environ_map,
    }, cancelled) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled => return err,
        else => return error.RemoteDisconnected,
    };
    errdefer result.deinit(host.allocator);
    if (!result.timed_out and result.exit_code == 255) return error.RemoteDisconnected;
    return result;
}

pub fn execBash(
    self: Remote,
    command: []const u8,
    cancelled: *const Cancel,
    stdin: ?[]const u8,
    timeout_ms: u64,
    idle_timeout_ms: u64,
    blob_workspace: ?Dir,
) !bash.BashResult {
    const remote_cmd = try buildCdBashCommand(self.host.allocator, self.cwd, command);
    defer self.host.allocator.free(remote_cmd);
    return runSsh(self.host, self.profile, remote_cmd, cancelled, stdin, timeout_ms, idle_timeout_ms, blob_workspace);
}

pub fn execArgv(
    self: Remote,
    argv: []const []const u8,
    cancelled: *const Cancel,
    stdin: ?[]const u8,
    timeout_ms: u64,
    idle_timeout_ms: u64,
    blob_workspace: ?Dir,
) !bash.BashResult {
    const remote_cmd = try buildCdArgvCommand(self.host.allocator, self.cwd, argv);
    defer self.host.allocator.free(remote_cmd);
    return runSsh(self.host, self.profile, remote_cmd, cancelled, stdin, timeout_ms, idle_timeout_ms, blob_workspace);
}

pub fn runCommand(self: Remote, command: []const u8, cancelled: *const Cancel, timeout_ms: u64) !bash.BashResult {
    return self.execBash(command, cancelled, null, timeout_ms, 0, self.host.state_dir);
}

pub fn readFileBytes(self: Remote, path: []const u8, cancelled: *const Cancel, timeout_ms: u64) ![]u8 {
    const remote_cmd = try buildReadFileCommand(self.host.allocator, self.cwd, path);
    defer self.host.allocator.free(remote_cmd);
    const result = try runSsh(self.host, self.profile, remote_cmd, cancelled, null, timeout_ms, 0, null);
    errdefer result.deinit(self.host.allocator);
    if (result.timed_out) return error.RemoteTimedOut;
    if (result.exit_code != 0) return error.RemoteReadFailed;
    if (result.stdout_truncated) return error.RemoteOutputTooLarge;
    self.host.allocator.free(result.stderr);
    if (result.stdout_blob) |p| self.host.allocator.free(p);
    if (result.stderr_blob) |p| self.host.allocator.free(p);
    return result.stdout;
}

pub fn writeFileBytes(self: Remote, path: []const u8, content: []const u8, cancelled: *const Cancel, timeout_ms: u64) !void {
    const remote_cmd = try buildWriteFileCommand(self.host.allocator, self.cwd, path);
    defer self.host.allocator.free(remote_cmd);
    const result = try runSsh(self.host, self.profile, remote_cmd, cancelled, content, timeout_ms, 0, null);
    defer result.deinit(self.host.allocator);
    if (result.timed_out) return error.RemoteTimedOut;
    if (result.exit_code != 0) return error.RemoteWriteFailed;
}

pub fn loadInstructions(self: Remote, base_prompt: []const u8) !instructions.LoadedInstructions {
    const allocator = self.host.allocator;
    var prompt: std.ArrayList(u8) = .empty;
    defer prompt.deinit(allocator);
    var paths: std.ArrayList([]u8) = .empty;
    defer paths.deinit(allocator);
    errdefer for (paths.items) |path| allocator.free(path);
    try prompt.appendSlice(allocator, base_prompt);

    var probe_cmd: std.ArrayList(u8) = .empty;
    defer probe_cmd.deinit(allocator);
    try probe_cmd.appendSlice(allocator, "cd -- ");
    try appendShellSingleQuoted(&probe_cmd, allocator, self.cwd);
    try probe_cmd.appendSlice(allocator, " && for f in AGENTS.override.md AGENTS.md AGENTS.local.md; do if [ -f \"$f\" ] && [ -s \"$f\" ]; then printf '%s\\n' \"$f\"; fi; done");

    const found_res = try runSsh(self.host, self.profile, probe_cmd.items, &idle_cancel, null, controlTimeoutMs(self.profile), 0, null);
    defer found_res.deinit(allocator);
    if (found_res.timed_out) return error.RemoteTimedOut;
    if (found_res.exit_code != 0) return error.RemoteCommandFailed;

    var has_override = false;
    var has_agents = false;
    var has_local = false;
    var lines = std.mem.tokenizeAny(u8, found_res.stdout, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "AGENTS.override.md")) has_override = true;
        if (std.mem.eql(u8, line, "AGENTS.md")) has_agents = true;
        if (std.mem.eql(u8, line, "AGENTS.local.md")) has_local = true;
    }

    var remaining = instructions.max_instruction_bytes;
    if (has_override) {
        try self.appendInstruction(&prompt, &paths, &remaining, "AGENTS.override.md");
    } else if (has_agents) {
        try self.appendInstruction(&prompt, &paths, &remaining, "AGENTS.md");
    }
    if (has_local and remaining > 0) {
        try self.appendInstruction(&prompt, &paths, &remaining, "AGENTS.local.md");
    }

    const system_prompt = try prompt.toOwnedSlice(allocator);
    errdefer allocator.free(system_prompt);
    return .{ .system_prompt = system_prompt, .paths = try paths.toOwnedSlice(allocator) };
}

fn appendInstruction(self: Remote, prompt: *std.ArrayList(u8), paths: *std.ArrayList([]u8), remaining: *usize, name: []const u8) !void {
    if (remaining.* == 0) return;
    const allocator = self.host.allocator;
    const full_path = try std.fs.path.join(allocator, &.{ self.cwd, name });
    var owned = false;
    defer if (!owned) allocator.free(full_path);

    const bytes = try self.readFileBytes(name, &idle_cancel, controlTimeoutMs(self.profile));
    defer allocator.free(bytes);
    if (bytes.len == 0) return;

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
}

const CallOut = extern struct {
    json_ptr: ?[*]const u8 = null,
    json_len: usize = 0,
    error_ptr: ?[*]const u8 = null,
    error_len: usize = 0,
    is_type_error: bool = false,
    fatal_error: i32 = 0,
};

const QjsHost = extern struct {
    ctx: *anyopaque,
    is_cancelled: *const fn (*anyopaque) callconv(.c) bool,
    on_call: *const fn (*anyopaque, [*]const u8, usize, [*]const u8, usize, *CallOut) callconv(.c) void,
    on_call_start: ?*const fn (*anyopaque, [*]const u8, usize, [*]const u8, usize, *u64, *CallOut) callconv(.c) bool = null,
    on_call_poll: ?*const fn (*anyopaque, u32, *u64, *CallOut) callconv(.c) bool = null,
    on_abort_pending: ?*const fn (*anyopaque) callconv(.c) void = null,
    on_call_free: *const fn (*anyopaque, *CallOut) callconv(.c) void,
};

const RawResult = extern struct {
    value_ptr: ?[*]u8,
    value_len: usize,
    failed: bool,
    fatal_error: i32,
};

extern "c" fn simplex_qjs_exec([*]const u8, usize, *const QjsHost, *RawResult) void;
extern "c" fn simplex_qjs_free_result(*RawResult) void;

pub fn execute(remote: Remote, code: []const u8, execution: Execution) codemode.Error!codemode.ExecutionResult {
    var context: RemoteToolContext = .{ .remote = remote, .execution = execution };
    const qjs_host: QjsHost = .{
        .ctx = &context,
        .is_cancelled = RemoteToolContext.isCancelled,
        .on_call = RemoteToolContext.onCall,
        .on_call_free = RemoteToolContext.freeCall,
    };
    const io = remote.host.io;
    const started = Io.Clock.awake.now(io);
    if (execution.cancelled.load(.acquire)) return error.Cancelled;
    var raw: RawResult = undefined;
    simplex_qjs_exec(code.ptr, code.len, &qjs_host, &raw);
    defer simplex_qjs_free_result(&raw);
    if (execution.cancelled.load(.acquire) or raw.fatal_error == 1) return error.Cancelled;
    if (raw.fatal_error == 4) return error.OutOfMemory;
    if (raw.fatal_error != 0) return error.BashOutcomeUnknown;
    return .{
        .value = try remote.host.allocator.dupe(u8, if (raw.value_ptr) |ptr| ptr[0..raw.value_len] else ""),
        .failed = raw.failed,
        .invoked_recall = false,
        .bash_calls = context.bash_calls,
        .elapsed_ms = @intCast(@max(0, started.durationTo(Io.Clock.awake.now(io)).toMilliseconds())),
    };
}

pub const RemoteToolContext = struct {
    remote: Remote,
    execution: Execution,
    bash_calls: usize = 0,
    contact_lost: bool = false,

    fn isCancelled(raw: *anyopaque) callconv(.c) bool {
        const self: *RemoteToolContext = @ptrCast(@alignCast(raw));
        return self.execution.cancelled.load(.acquire);
    }

    fn onCall(raw: *anyopaque, name_ptr: [*]const u8, name_len: usize, json_ptr: [*]const u8, json_len: usize, out: *CallOut) callconv(.c) void {
        const self: *RemoteToolContext = @ptrCast(@alignCast(raw));
        const allocator = self.remote.host.allocator;
        if (self.contact_lost) {
            out.fatal_error = 3;
            return;
        }
        if (self.execution.cancelled.load(.acquire)) {
            out.fatal_error = 1;
            return;
        }
        const parsed = std.json.parseFromSlice([]std.json.Value, allocator, json_ptr[0..json_len], .{}) catch |err| {
            if (err == error.OutOfMemory) out.fatal_error = 4 else self.setError(out, "Invalid tool arguments", true);
            return;
        };
        defer parsed.deinit();
        const name = name_ptr[0..name_len];
        const args = parsed.value;
        if (std.mem.startsWith(u8, name, "delegate.")) {
            const method = name["delegate.".len..];
            if (std.meta.stringToEnum(enum { progress, split, question, finish, emit }, method) == null) {
                self.setError(out, "Only worker-scoped delegation actions are available in remote isolation", false);
                return;
            }
            const bridge = self.execution.delegation;
            const result = bridge.onCall(bridge.ctx, allocator, method, args) catch {
                out.fatal_error = 4;
                return;
            };
            switch (result) {
                .json => |json| setJson(out, json),
                .err => |err| {
                    out.error_ptr = err.message.ptr;
                    out.error_len = err.message.len;
                    out.is_type_error = err.is_type_error;
                },
                .started => |started| {
                    defer started.queued.deinit(allocator);
                    if (self.execution.observer.onDelegationQueued) |notify| notify(self.execution.observer.ctx, started.queued);
                    setJson(out, started.json);
                },
            }
            return;
        }
        const json = self.dispatch(name, args) catch |err| {
            switch (err) {
                error.Cancelled => out.fatal_error = 1,
                error.OutOfMemory => out.fatal_error = 4,
                error.RemoteDisconnected, error.BashOutcomeUnknown => {
                    self.contact_lost = true;
                    out.fatal_error = 3;
                },
                error.InvalidArguments, error.InvalidCommand => self.setError(out, "Invalid remote tool arguments", true),
                error.UnsupportedOption => self.setError(out, "Background jobs and waitMs are unavailable in remote isolation", false),
                error.UnsupportedTool => self.setError(out, "Tool unavailable in remote isolation; host fallback is disabled", false),
                error.RemoteReadFailed => self.setError(out, "Remote readFile failed; host fallback is disabled", false),
                error.RemoteWriteFailed => self.setError(out, "Remote writeFile failed; host fallback is disabled", false),
                error.RemoteTimedOut => self.setError(out, "Remote operation timed out; host fallback is disabled", false),
                error.RemoteOutputTooLarge => self.setError(out, "Remote file exceeds maximum read size", false),
                else => self.setError(out, @errorName(err), false),
            }
            return;
        };
        setJson(out, json);
    }

    fn setJson(out: *CallOut, json: []u8) void {
        out.json_ptr = json.ptr;
        out.json_len = json.len;
    }

    fn setError(self: *RemoteToolContext, out: *CallOut, message: []const u8, type_error: bool) void {
        const copy = self.remote.host.allocator.dupe(u8, message) catch {
            out.fatal_error = 4;
            return;
        };
        out.error_ptr = copy.ptr;
        out.error_len = copy.len;
        out.is_type_error = type_error;
    }

    fn freeCall(raw: *anyopaque, out: *CallOut) callconv(.c) void {
        const self: *RemoteToolContext = @ptrCast(@alignCast(raw));
        const allocator = self.remote.host.allocator;
        if (out.json_ptr) |ptr| allocator.free(ptr[0..out.json_len]);
        if (out.error_ptr) |ptr| allocator.free(ptr[0..out.error_len]);
    }

    fn dispatch(self: *RemoteToolContext, name: []const u8, args: []const std.json.Value) ![]u8 {
        if (self.execution.readonly and !std.mem.eql(u8, name, "readFile")) return error.UnsupportedTool;
        if (std.mem.eql(u8, name, "bash")) return self.runBash(args);
        const is_read = std.mem.eql(u8, name, "readFile");
        const is_write = std.mem.eql(u8, name, "writeFile");
        if (!is_read and !is_write) return error.UnsupportedTool;
        if (args.len == 0 or args[0] != .string or args[0].string.len == 0 or hasNul(args[0].string)) return error.InvalidArguments;
        const path = args[0].string;
        const allocator = self.remote.host.allocator;
        if (is_read) {
            const bytes = try self.remote.readFileBytes(path, self.execution.cancelled, file_timeout_ms);
            defer allocator.free(bytes);
            const text = try journal.sanitizeUtf8Alloc(allocator, bytes);
            defer allocator.free(text);
            return std.json.Stringify.valueAlloc(allocator, text, .{});
        }
        if (args.len < 2 or args[1] != .string) return error.InvalidArguments;
        const content = args[1].string;
        try self.remote.writeFileBytes(path, content, self.execution.cancelled, file_timeout_ms);
        return std.json.Stringify.valueAlloc(allocator, .{ .bytesWritten = content.len }, .{});
    }

    fn runBash(self: *RemoteToolContext, args: []const std.json.Value) ![]u8 {
        if (args.len == 0) return error.InvalidArguments;
        var shell_command: ?[]const u8 = null;
        var raw_argv: ?[]const std.json.Value = null;
        switch (args[0]) {
            .string => |cmd| {
                if (cmd.len == 0 or hasNul(cmd)) return error.InvalidArguments;
                shell_command = cmd;
            },
            .array => |arr| {
                if (arr.items.len == 0) return error.InvalidArguments;
                for (arr.items) |item| {
                    if (item != .string or hasNul(item.string)) return error.InvalidArguments;
                }
                if (arr.items[0].string.len == 0) return error.InvalidArguments;
                raw_argv = arr.items;
            },
            else => return error.InvalidArguments,
        }
        var stdin: ?[]const u8 = null;
        var wall = bash.default_timeout_ms;
        var idle = bash.default_idle_timeout_ms;
        if (args.len > 1) switch (args[1]) {
            .string, .null => {},
            .object => |opts| {
                if (opts.get("background")) |background| {
                    if (background != .bool) return error.InvalidArguments;
                    if (background.bool) return error.UnsupportedOption;
                }
                if (opts.contains("waitMs")) return error.UnsupportedOption;
                if (opts.get("stdin")) |arg| stdin = switch (arg) {
                    .string => arg.string,
                    .null => null,
                    else => return error.InvalidArguments,
                };
                if (opts.get("timeoutMs")) |arg| wall = try timeoutArg(arg);
                if (opts.get("idleTimeoutMs")) |arg| idle = try timeoutArg(arg);
            },
            else => return error.InvalidArguments,
        };
        const allocator = self.remote.host.allocator;
        var owned_argv: ?[][]const u8 = null;
        defer if (owned_argv) |argv| allocator.free(argv);
        var owned_preview: ?[]u8 = null;
        defer if (owned_preview) |preview| allocator.free(preview);
        if (raw_argv) |items| {
            const argv = try allocator.alloc([]const u8, items.len);
            for (items, 0..) |item, idx| argv[idx] = item.string;
            owned_argv = argv;
            owned_preview = try bash.formatArgvPreview(allocator, argv);
        }
        const command = owned_preview orelse shell_command.?;
        self.bash_calls += 1;
        const started = Io.Clock.awake.now(self.remote.host.io);
        self.emit(command, null, started, "");
        const result = if (owned_argv) |argv|
            try self.remote.execArgv(argv, self.execution.cancelled, stdin, wall, idle, self.remote.host.state_dir)
        else
            try self.remote.execBash(command, self.execution.cancelled, stdin, wall, idle, self.remote.host.state_dir);
        defer result.deinit(allocator);
        const stdout = try journal.sanitizeUtf8Alloc(allocator, result.stdout);
        defer allocator.free(stdout);
        const stderr = try journal.sanitizeUtf8Alloc(allocator, result.stderr);
        defer allocator.free(stderr);
        self.emit(command, result.exit_code, started, if (stdout.len != 0) stdout else stderr);
        return std.json.Stringify.valueAlloc(allocator, .{
            .exitCode = result.exit_code,
            .timedOut = result.timed_out,
            .timeoutReason = if (result.timeout_reason) |reason| reason.name() else null,
            .stdout = stdout,
            .stderr = stderr,
            .stdoutBytes = result.stdout_bytes,
            .stderrBytes = result.stderr_bytes,
            .stdoutTruncated = result.stdout_truncated,
            .stderrTruncated = result.stderr_truncated,
            .stdoutBlob = result.stdout_blob,
            .stderrBlob = result.stderr_blob,
        }, .{});
    }

    fn emit(self: *RemoteToolContext, command: []const u8, exit_code: ?i32, started: Io.Timestamp, output: []const u8) void {
        const allocator = self.remote.host.allocator;
        const tool_name = allocator.dupe(u8, "bash") catch return;
        const owned_command = allocator.dupe(u8, command) catch {
            allocator.free(tool_name);
            return;
        };
        const owned_output = allocator.dupe(u8, output[0..@min(output.len, 1024)]) catch {
            allocator.free(owned_command);
            allocator.free(tool_name);
            return;
        };
        const card: tools.ToolCard = .{
            .tool_name = tool_name,
            .reasoning = &.{},
            .command = owned_command,
            .output = owned_output,
            .state = if (exit_code) |code| (if (code == 0) .success else .failed) else .running,
            .exit_code = exit_code,
            .started_at_ms = started.toMilliseconds(),
            .elapsed_ms = @intCast(@max(0, started.durationTo(Io.Clock.awake.now(self.remote.host.io)).toMilliseconds())),
        };
        const observer = self.execution.observer;
        if (exit_code == null) observer.onToolStarted(observer.ctx, card) else observer.onToolFinished(observer.ctx, card);
    }
};

fn hasNul(value: []const u8) bool {
    return std.mem.indexOfScalar(u8, value, 0) != null;
}

fn timeoutArg(value: std.json.Value) !u64 {
    if (value != .integer or value.integer < 0) return error.InvalidArguments;
    return @intCast(value.integer);
}

pub const TestLoopbackDriver = struct {
    expected_host: []const u8,
    fail_after_calls: ?usize = null,
    disconnect_exit_255: bool = false,
    calls: usize = 0,
    last_argv_count: usize = 0,
    saw_batch_mode: bool = false,
    saw_no_tty: bool = false,
    saw_separator: bool = false,

    pub fn driver(self: *TestLoopbackDriver) Driver {
        return .{ .ctx = self, .runFn = run };
    }

    fn run(raw: *anyopaque, allocator: Allocator, io: Io, request: ExecRequest, cancelled: *const Cancel) anyerror!bash.BashResult {
        const self: *TestLoopbackDriver = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.last_argv_count = request.argv.len;
        if (request.argv.len < 6 or !std.mem.eql(u8, request.argv[0], "ssh")) return error.InvalidSshInvocation;
        self.saw_no_tty = false;
        self.saw_batch_mode = false;
        self.saw_separator = false;
        var sep_index: ?usize = null;
        for (request.argv, 0..) |arg, idx| {
            if (std.mem.eql(u8, arg, "-T")) self.saw_no_tty = true;
            if (std.mem.eql(u8, arg, "BatchMode=yes") and idx > 0 and std.mem.eql(u8, request.argv[idx - 1], "-o")) self.saw_batch_mode = true;
            if (std.mem.eql(u8, arg, "--")) {
                sep_index = idx;
                self.saw_separator = true;
                break;
            }
        }
        const sep = sep_index orelse return error.InvalidSshInvocation;
        if (sep + 2 >= request.argv.len) return error.InvalidSshInvocation;
        if (!std.mem.eql(u8, request.argv[sep + 1], self.expected_host)) return error.UnexpectedSshHost;
        if (!self.saw_no_tty or !self.saw_batch_mode) return error.UnsafeSshInvocation;

        if (self.fail_after_calls) |limit| {
            if (self.calls > limit) {
                if (self.disconnect_exit_255) {
                    return .{
                        .exit_code = 255,
                        .stdout = try allocator.dupe(u8, ""),
                        .stderr = try allocator.dupe(u8, "ssh: Connection closed by remote host\n"),
                        .output_hash = @splat(0),
                    };
                }
                return error.ConnectionResetByPeer;
            }
        }

        const remote_cmd = request.argv[sep + 2];
        return bash.runArgv(allocator, io, &.{ "/bin/sh", "-c", remote_cmd }, cancelled, .{
            .stdin_data = request.stdin,
            .timeout_ms = request.timeout_ms,
            .idle_timeout_ms = request.idle_timeout_ms,
            .blob_workspace = request.blob_workspace,
            .environ_map = request.environ_map,
        });
    }
};

test "remote boundary builds safe SSH argv with BatchMode, timeout, port, identity_file, ssh_args, and -- separator" {
    const allocator = std.testing.allocator;
    const profile: Profile = .{
        .name = "reef",
        .kind = .ssh,
        .host = "dev@reef.internal",
        .port = 2222,
        .cwd = "/srv/app",
        .identity_file = "/home/dev/.ssh/id_ed25519",
        .ssh_args = &.{ "-J", "bastion", "-o", "ServerAliveInterval=30" },
        .connect_timeout_secs = 15,
    };
    const built = try buildSshArgv(allocator, profile, "true");
    defer built.deinit(allocator);

    const expected = [_][]const u8{
        "ssh",
        "-T",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=15",
        "-p",
        "2222",
        "-i",
        "/home/dev/.ssh/id_ed25519",
        "-J",
        "bastion",
        "-o",
        "ServerAliveInterval=30",
        "--",
        "dev@reef.internal",
        "true",
    };
    try std.testing.expectEqual(expected.len, built.argv.len);
    for (expected, built.argv) |want, got| {
        try std.testing.expectEqualStrings(want, got);
    }
}

test "loopback remote driver executes bash, readFile, writeFile with special chars and binary payloads strictly in remote cwd" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "local");
    try tmp.dir.createDirPath(io, "remote/sub dir");
    try tmp.dir.createDirPath(io, "state");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const remote_cwd = try std.fs.path.join(allocator, &.{ root, "remote" });
    defer allocator.free(remote_cwd);
    var state_dir = try tmp.dir.openDir(io, "state", .{});
    defer state_dir.close(io);

    var loopback = TestLoopbackDriver{ .expected_host = "dev@reef" };
    const host: Host = .{
        .allocator = allocator,
        .io = io,
        .state_dir = state_dir,
        .environ_map = null,
        .driver = loopback.driver(),
    };
    const profile: Profile = .{ .name = "reef", .host = "dev@reef", .cwd = remote_cwd };

    const runtime = try prepare(host, profile, remote_cwd, "dlg_99", 1);
    defer runtime.deinit(allocator);
    try std.testing.expectEqualStrings("ssh-reef-dlg_99-1", runtime.handle.remote);
    try std.testing.expect(loopback.saw_batch_mode);
    try std.testing.expect(loopback.saw_no_tty);
    try std.testing.expect(loopback.saw_separator);

    const remote = try init(host, profile, runtime.handle.remote, remote_cwd);
    defer remote.deinit();
    try remote.attach();

    const cancelled = Cancel.init(false);
    const weird_path = "nested dir/it's a \"file\" $HOME `id`.bin";
    const binary_payload = [_]u8{ 0x00, 0x01, 0x7f, 0x80, 0xff, '\'', '"', '$', '\n', 0x00, 'o', 'k' };
    try remote.writeFileBytes(weird_path, &binary_payload, &cancelled, 5_000);
    const read_back = try remote.readFileBytes(weird_path, &cancelled, 5_000);
    defer allocator.free(read_back);
    try std.testing.expectEqualSlices(u8, &binary_payload, read_back);

    const dash_path = "-leading-dash.txt";
    try remote.writeFileBytes(dash_path, "dash-content", &cancelled, 5_000);
    const dash_read = try remote.readFileBytes(dash_path, &cancelled, 5_000);
    defer allocator.free(dash_read);
    try std.testing.expectEqualStrings("dash-content", dash_read);

    const big = try remote.runCommand("head -c 33000 /dev/zero; printf remote-tail", &cancelled, 5_000);
    defer big.deinit(allocator);
    try std.testing.expectEqual(@as(i32, 0), big.exit_code);
    try std.testing.expect(big.stdout_truncated);
    const blob = try journal.readBlob(allocator, io, state_dir, big.stdout_blob.?, null);
    defer allocator.free(blob);
    try std.testing.expectEqual(@as(usize, 33011), blob.len);
    try std.testing.expectEqualStrings("remote-tail", blob[33000..]);

    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "local/-leading-dash.txt", .{}));
}

test "remote execution fails cleanly on SSH disconnect with zero local host fallback" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "remote");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const remote_cwd = try std.fs.path.join(allocator, &.{ root, "remote" });
    defer allocator.free(remote_cwd);

    var loopback = TestLoopbackDriver{
        .expected_host = "dev@reef",
        .fail_after_calls = 1,
        .disconnect_exit_255 = true,
    };
    const host: Host = .{
        .allocator = allocator,
        .io = io,
        .state_dir = tmp.dir,
        .environ_map = null,
        .driver = loopback.driver(),
    };
    const profile: Profile = .{ .name = "reef", .host = "dev@reef", .cwd = remote_cwd };
    const remote = try init(host, profile, "ssh-reef-dlg_1-1", remote_cwd);
    defer remote.deinit();
    try remote.attach();

    const cancelled = Cancel.init(false);
    const marker = try std.fs.path.join(allocator, &.{ root, "should-not-exist" });
    defer allocator.free(marker);
    const cmd = try std.fmt.allocPrint(allocator, "touch '{s}'", .{marker});
    defer allocator.free(cmd);

    try std.testing.expectError(error.RemoteDisconnected, remote.runCommand(cmd, &cancelled, 5_000));
    try std.testing.expectError(error.RemoteDisconnected, remote.writeFileBytes("out.txt", "data", &cancelled, 5_000));
    try std.testing.expectError(error.RemoteDisconnected, remote.readFileBytes("out.txt", &cancelled, 5_000));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "should-not-exist", .{}));
    try std.testing.expectEqual(Liveness.unknown, probe(host, profile, remote_cwd, 1_000));
}

test "buildCdArgvCommand avoids exec -- for dash portability and omits exec for leading-dash argv[0]" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "bin");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const work_cwd = try std.fs.path.join(allocator, &.{ root, "work" });
    defer allocator.free(work_cwd);
    const bin_dir = try std.fs.path.join(allocator, &.{ root, "bin" });
    defer allocator.free(bin_dir);

    try std.testing.expectError(error.InvalidCommand, buildCdArgvCommand(allocator, work_cwd, &.{}));
    try std.testing.expectError(error.InvalidCommand, buildCdArgvCommand(allocator, work_cwd, &.{""}));

    const payload = "space 'single' \"double\" $HOME `id` ; | && -leading-dash";
    const normal_cmd = try buildCdArgvCommand(allocator, work_cwd, &.{
        "/bin/sh",
        "-c",
        "printf '%s|%s' \"$1\" \"$2\"",
        "_",
        payload,
        "-c",
    });
    defer allocator.free(normal_cmd);
    try std.testing.expect(std.mem.indexOf(u8, normal_cmd, " || exit 126; exec '/bin/sh' '-c'") != null);
    try std.testing.expect(std.mem.indexOf(u8, normal_cmd, "exec --") == null);

    const dash_cmd = try buildCdArgvCommand(allocator, work_cwd, &.{
        "-dash-bin",
        payload,
    });
    defer allocator.free(dash_cmd);
    try std.testing.expect(std.mem.indexOf(u8, dash_cmd, " || exit 126; '-dash-bin'") != null);
    try std.testing.expect(std.mem.indexOf(u8, dash_cmd, " || exit 126; exec") == null);
    try std.testing.expect(std.mem.indexOf(u8, dash_cmd, "exec --") == null);

    const dash_file = std.Io.Dir.openFileAbsolute(io, "/bin/dash", .{}) catch null;
    if (dash_file) |f| {
        f.close(io);
        const cancelled = Cancel.init(false);

        const normal_res = try bash.runArgv(allocator, io, &.{ "/bin/dash", "-c", normal_cmd }, &cancelled, .{
            .timeout_ms = 5_000,
        });
        defer normal_res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), normal_res.exit_code);
        try std.testing.expectEqualStrings(payload ++ "|-c", normal_res.stdout);

        try tmp.dir.writeFile(io, .{
            .sub_path = "bin/-dash-bin",
            .data =
            \\#!/bin/sh
            \\printf '%s' "$1"
            \\
            ,
        });
        {
            const script = try tmp.dir.openFile(io, "bin/-dash-bin", .{});
            defer script.close(io);
            try script.setPermissions(io, .fromMode(0o755));
        }
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        const path_val = try std.fmt.allocPrint(allocator, "{s}:/usr/bin:/bin", .{bin_dir});
        defer allocator.free(path_val);
        try env.put("PATH", path_val);

        const dash_res = try bash.runArgv(allocator, io, &.{ "/bin/dash", "-c", dash_cmd }, &cancelled, .{
            .timeout_ms = 5_000,
            .environ_map = &env,
        });
        defer dash_res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), dash_res.exit_code);
        try std.testing.expectEqualStrings(payload, dash_res.stdout);
    }
}
