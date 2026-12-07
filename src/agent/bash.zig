const builtin = @import("builtin");
const std = @import("std");
const event_log = @import("../journal/event_log.zig");

pub const inline_stream_bytes: usize = 32 * 1024;
pub const max_stream_bytes: usize = inline_stream_bytes;
pub const max_memory_capture_bytes: usize = 16 * 1024 * 1024;
pub const default_timeout_ms: u64 = 600_000;
pub const default_idle_timeout_ms: u64 = 120_000;

pub const BashError = error{BashOutcomeUnknown};

pub const TimeoutReason = enum {
    idle,
    wall,

    pub fn name(self: TimeoutReason) []const u8 {
        return switch (self) {
            .idle => "idle",
            .wall => "wall",
        };
    }
};

pub const BashOptions = struct {
    workspace: ?std.Io.Dir = null,
    workspace_path: ?[]const u8 = null,
    blob_workspace: ?std.Io.Dir = null,
    environ_map: ?*const std.process.Environ.Map = null,
    stdin_data: ?[]const u8 = null,
    timeout_ms: ?u64 = null,
    idle_timeout_ms: ?u64 = null,
    max_capture_bytes: ?usize = null,
};

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const BashResult = struct {
    exit_code: i32,
    stdout: []u8,
    stderr: []u8,
    stdout_bytes: u64 = 0,
    stderr_bytes: u64 = 0,
    stdout_blob: ?[]u8 = null,
    stderr_blob: ?[]u8 = null,
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,
    timed_out: bool = false,
    killed: bool = false,
    timeout_reason: ?TimeoutReason = null,
    output_hash: [Sha256.digest_length]u8,

    pub fn deinit(self: BashResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        if (self.stdout_blob) |p| allocator.free(p);
        if (self.stderr_blob) |p| allocator.free(p);
    }
};

const FinishedStream = struct {
    text: []u8,
    total_bytes: u64,
    blob_path: ?[]u8,
    truncated: bool,
};

const StreamCapture = struct {
    inline_buf: std.ArrayList(u8) = .empty,
    memory_limit: usize = max_memory_capture_bytes,
    total_bytes: u64 = 0,
    truncated: bool = false,
    spilled: bool = false,
    blobs_dir: ?std.Io.Dir = null,
    tmp_file: ?std.Io.File = null,
    tmp_name_buf: [32]u8 = undefined,
    tmp_name_len: usize = 0,
    write_offset: u64 = 0,
    hasher: Sha256 = Sha256.init(.{}),

    fn deinit(self: *StreamCapture, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.tmp_file) |f| {
            f.close(io);
            self.tmp_file = null;
        }
        if (self.blobs_dir) |d| {
            if (self.tmp_name_len > 0) {
                d.deleteFile(io, self.tmp_name_buf[0..self.tmp_name_len]) catch {};
                self.tmp_name_len = 0;
            }
            d.close(io);
            self.blobs_dir = null;
        }
        self.inline_buf.deinit(allocator);
    }

    fn appendChunk(
        self: *StreamCapture,
        allocator: std.mem.Allocator,
        io: std.Io,
        workspace: ?std.Io.Dir,
        chunk: []const u8,
    ) !void {
        if (chunk.len == 0) return;
        self.total_bytes += chunk.len;
        self.hasher.update(chunk);

        if (workspace) |ws| {
            if (!self.spilled) {
                if (self.inline_buf.items.len + chunk.len <= inline_stream_bytes) {
                    try self.inline_buf.appendSlice(allocator, chunk);
                    return;
                }
                const prev_len = self.inline_buf.items.len;
                const room = inline_stream_bytes - prev_len;
                const keep = @min(room, chunk.len);
                if (keep > 0) try self.inline_buf.appendSlice(allocator, chunk[0..keep]);
                self.truncated = true;
                try self.beginSpill(io, ws, self.inline_buf.items[0..prev_len], chunk);
                return;
            }
            try self.tmp_file.?.writePositionalAll(io, chunk, self.write_offset);
            self.write_offset += chunk.len;
            return;
        }

        if (self.inline_buf.items.len < self.memory_limit) {
            const room = self.memory_limit - self.inline_buf.items.len;
            const keep = @min(room, chunk.len);
            try self.inline_buf.appendSlice(allocator, chunk[0..keep]);
            if (keep < chunk.len) self.truncated = true;
        } else {
            self.truncated = true;
        }
    }

    fn beginSpill(
        self: *StreamCapture,
        io: std.Io,
        workspace: std.Io.Dir,
        prior_bytes: []const u8,
        chunk: []const u8,
    ) !void {
        var blobs = try event_log.ensureBlobDir(io, workspace);
        errdefer blobs.close(io);

        var rand_bytes: [8]u8 = undefined;
        io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const tmp_name = try std.fmt.bufPrint(&self.tmp_name_buf, ".tmp-{s}", .{&rand_hex});
        self.tmp_name_len = tmp_name.len;

        var tmp_file = try blobs.createFile(io, tmp_name, .{
            .read = false,
            .exclusive = true,
            .truncate = true,
            .permissions = .fromMode(0o600),
        });
        errdefer {
            tmp_file.close(io);
            blobs.deleteFile(io, tmp_name) catch {};
            self.tmp_name_len = 0;
        }

        self.write_offset = 0;
        if (prior_bytes.len > 0) {
            try tmp_file.writePositionalAll(io, prior_bytes, self.write_offset);
            self.write_offset += prior_bytes.len;
        }
        if (chunk.len > 0) {
            try tmp_file.writePositionalAll(io, chunk, self.write_offset);
            self.write_offset += chunk.len;
        }

        self.blobs_dir = blobs;
        self.tmp_file = tmp_file;
        self.spilled = true;
    }

    fn finish(self: *StreamCapture, allocator: std.mem.Allocator, io: std.Io, workspace: ?std.Io.Dir) !FinishedStream {
        if (self.spilled) {
            const blobs = self.blobs_dir.?;
            const tmp_file = self.tmp_file.?;
            try event_log.syncFile(io, tmp_file);
            tmp_file.close(io);
            self.tmp_file = null;

            const digest = self.hasher.peek();
            const hex_name = std.fmt.bytesToHex(digest, .lower);
            const tmp_name = self.tmp_name_buf[0..self.tmp_name_len];
            try std.Io.Dir.rename(blobs, tmp_name, blobs, &hex_name, io);
            self.tmp_name_len = 0;
            try event_log.syncDir(io, blobs);
            blobs.close(io);
            self.blobs_dir = null;

            const blob_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ event_log.blob_path_prefix, &hex_name });
            errdefer allocator.free(blob_path);
            const trimmed = trimTrailingPartialUtf8(self.inline_buf.items);
            const safe = try event_log.sanitizeUtf8Alloc(allocator, trimmed);
            self.inline_buf.deinit(allocator);
            self.inline_buf = .empty;
            return .{
                .text = safe,
                .total_bytes = self.total_bytes,
                .blob_path = blob_path,
                .truncated = true,
            };
        }

        if (workspace) |ws| {
            if (!std.unicode.utf8ValidateSlice(self.inline_buf.items)) {
                const blob_path = try event_log.writeBlob(allocator, io, ws, self.inline_buf.items);
                errdefer allocator.free(blob_path);
                const safe = try event_log.sanitizeUtf8Alloc(allocator, self.inline_buf.items);
                self.inline_buf.deinit(allocator);
                self.inline_buf = .empty;
                return .{
                    .text = safe,
                    .total_bytes = self.total_bytes,
                    .blob_path = blob_path,
                    .truncated = false,
                };
            }
        }

        const owned = try self.inline_buf.toOwnedSlice(allocator);
        return .{
            .text = owned,
            .total_bytes = self.total_bytes,
            .blob_path = null,
            .truncated = self.truncated,
        };
    }
};

fn trimTrailingPartialUtf8(slice: []const u8) []const u8 {
    if (slice.len == 0) return slice;
    var back: usize = 0;
    while (back < 3 and back < slice.len) : (back += 1) {
        const idx = slice.len - 1 - back;
        const b = slice[idx];
        if ((b & 0xC0) != 0x80) {
            const expected = std.unicode.utf8ByteSequenceLength(b) catch return slice;
            if (idx + expected > slice.len) return slice[0..idx];
            return slice;
        }
    }
    return slice;
}

pub fn runBash(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    cancelled: *const std.atomic.Value(bool),
) !BashResult {
    return runBashWithOptions(allocator, io, command, cancelled, .{});
}

pub fn runBashWithWorkspace(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    cancelled: *const std.atomic.Value(bool),
    workspace: ?std.Io.Dir,
) !BashResult {
    return runBashWithOptions(allocator, io, command, cancelled, .{
        .workspace = workspace,
    });
}

const noninteractive_env_defaults = [_]struct { key: []const u8, val: []const u8 }{
    .{ .key = "DEBIAN_FRONTEND", .val = "noninteractive" },
    .{ .key = "GIT_TERMINAL_PROMPT", .val = "0" },
    .{ .key = "GIT_EDITOR", .val = "true" },
    .{ .key = "PAGER", .val = "cat" },
};

extern "c" fn _NSGetEnviron() *?[*:null]?[*:0]u8;
extern "c" var environ: ?[*:null]?[*:0]u8;

fn currentProcessEnviron() ?[*:null]?[*:0]u8 {
    if (builtin.os.tag == .macos) {
        return _NSGetEnviron().*;
    }
    return environ;
}

fn buildChildEnviron(
    allocator: std.mem.Allocator,
    host_environ: ?*const std.process.Environ.Map,
) error{OutOfMemory}!std.process.Environ.Map {
    var env_map = if (host_environ) |host|
        try host.clone(allocator)
    else blk: {
        var map = std.process.Environ.Map.init(allocator);
        errdefer map.deinit();
        if (currentProcessEnviron()) |envp| {
            var idx: usize = 0;
            while (envp[idx]) |entry_ptr| : (idx += 1) {
                const entry = std.mem.sliceTo(entry_ptr, 0);
                if (std.mem.indexOfScalar(u8, entry, '=')) |eq| {
                    try map.put(entry[0..eq], entry[eq + 1 ..]);
                }
            }
        }
        break :blk map;
    };
    errdefer env_map.deinit();

    for (noninteractive_env_defaults) |pair| {
        if (env_map.get(pair.key) == null) {
            try env_map.put(pair.key, pair.val);
        }
    }
    return env_map;
}

fn resolveTimeoutMs(
    override: ?u64,
    env_map: *const std.process.Environ.Map,
    env_key: []const u8,
    default_ms: u64,
) u64 {
    if (override) |ms| return ms;
    if (env_map.get(env_key)) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.fmt.parseInt(u64, trimmed, 10)) |parsed| {
            return parsed;
        } else |_| {}
    }
    return default_ms;
}

fn elapsedMsSince(io: std.Io, started: std.Io.Timestamp) u64 {
    const signed = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    return if (signed > 0) @intCast(signed) else 0;
}

fn setNonBlocking(fd: std.posix.fd_t) void {
    const status_flags = std.c.fcntl(fd, std.posix.F.GETFL);
    if (status_flags >= 0) {
        const nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
        _ = std.c.fcntl(fd, std.posix.F.SETFL, status_flags | nonblock);
    }
}

const RunningBash = struct {
    child: std.process.Child,
    timeout_ms: u64,
    idle_ms: u64,
};

fn childCwd(opts: BashOptions) std.process.Child.Cwd {
    if (opts.workspace_path) |path| return .{ .path = path };
    if (opts.workspace) |workspace| {
        if (workspace.handle != std.Io.Dir.cwd().handle) return .{ .dir = workspace };
    }
    return .inherit;
}

fn spawnArgv(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, opts: BashOptions, interactive: bool) !RunningBash {
    const spawn_cwd = childCwd(opts);
    var child_env = try buildChildEnviron(allocator, opts.environ_map);
    defer child_env.deinit();

    const effective_timeout_ms = resolveTimeoutMs(opts.timeout_ms, &child_env, "SIMPLEX_BASH_TIMEOUT_MS", default_timeout_ms);
    const effective_idle_ms = resolveTimeoutMs(opts.idle_timeout_ms, &child_env, "SIMPLEX_BASH_IDLE_TIMEOUT_MS", default_idle_timeout_ms);

    const child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = spawn_cwd,
        .environ_map = &child_env,
        .stdin = if (interactive or opts.stdin_data != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    return .{ .child = child, .timeout_ms = effective_timeout_ms, .idle_ms = effective_idle_ms };
}

fn spawnBash(allocator: std.mem.Allocator, io: std.Io, command: []const u8, opts: BashOptions, interactive: bool) !RunningBash {
    return spawnArgv(allocator, io, &.{ "/bin/bash", "-c", command }, opts, interactive);
}

fn isSafeBareArgByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        '_', '-', '.', '/', ':', '@', '%', '+', '=', ',' => true,
        else => false,
    };
}

pub fn formatArgvPreview(allocator: std.mem.Allocator, argv: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (argv, 0..) |arg, idx| {
        if (idx > 0) try out.append(allocator, ' ');
        var needs_quotes = arg.len == 0;
        for (arg) |byte| {
            if (!isSafeBareArgByte(byte)) {
                needs_quotes = true;
                break;
            }
        }
        if (!needs_quotes) {
            try out.appendSlice(allocator, arg);
            continue;
        }
        try out.append(allocator, '\'');
        for (arg) |byte| {
            if (byte == '\'') {
                try out.appendSlice(allocator, "'\\''");
            } else {
                try out.append(allocator, byte);
            }
        }
        try out.append(allocator, '\'');
    }
    return out.toOwnedSlice(allocator);
}

pub fn runArgv(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cancelled: *const std.atomic.Value(bool),
    opts: BashOptions,
) !BashResult {
    if (cancelled.load(.acquire)) return error.Cancelled;
    return collectBash(allocator, io, try spawnArgv(allocator, io, argv, opts, false), cancelled, opts, null);
}

pub fn runBashWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    cancelled: *const std.atomic.Value(bool),
    opts: BashOptions,
) !BashResult {
    if (cancelled.load(.acquire)) return error.Cancelled;
    return collectBash(allocator, io, try spawnBash(allocator, io, command, opts, false), cancelled, opts, null);
}

fn collectBash(
    allocator: std.mem.Allocator,
    io: std.Io,
    running: RunningBash,
    cancelled: *const std.atomic.Value(bool),
    opts: BashOptions,
    job: ?*Job,
) !BashResult {
    var child = running.child;
    errdefer terminateProcessGroup(&child, io);
    const blob_workspace = opts.blob_workspace orelse opts.workspace;
    const stdin_bytes = opts.stdin_data orelse "";
    var stdin_offset: usize = 0;
    if (child.stdin) |file| {
        if (job == null and stdin_bytes.len == 0) {
            file.close(io);
            child.stdin = null;
        } else {
            setNonBlocking(file.handle);
        }
    }

    const memory_limit = opts.max_capture_bytes orelse if (job == null) max_memory_capture_bytes else inline_stream_bytes;
    var stdout_cap: StreamCapture = .{ .memory_limit = memory_limit };
    defer stdout_cap.deinit(allocator, io);
    var stderr_cap: StreamCapture = .{ .memory_limit = memory_limit };
    defer stderr_cap.deinit(allocator, io);
    var stdout_open = child.stdout != null;
    var stderr_open = child.stderr != null;
    const started = std.Io.Clock.awake.now(io);
    var last_activity = started;
    var timeout_reason: ?TimeoutReason = null;
    var stopped = false;
    var finishing = false;
    var drain_deadline: ?std.Io.Timestamp = null;

    while (true) {
        const was_cancelled = cancelled.load(.acquire);
        if (job == null and was_cancelled) return error.Cancelled;
        if (!finishing) {
            stopped = if (job) |j| was_cancelled or j.stop.load(.acquire) else false;
            const leader_exited = try childExited(child.id.?);
            if (!stopped and (!leader_exited or (job == null and (stdout_open or stderr_open)))) {
                if (running.timeout_ms > 0 and elapsedMsSince(io, started) >= running.timeout_ms) {
                    timeout_reason = .wall;
                } else if (running.idle_ms > 0 and elapsedMsSince(io, last_activity) >= running.idle_ms) {
                    timeout_reason = .idle;
                }
            }
            finishing = stopped or timeout_reason != null or (job != null and leader_exited);
            if (finishing) {
                signalProcessGroup(&child, io, !leader_exited);
                drain_deadline = std.Io.Clock.awake.now(io);
            }
            if (leader_exited or finishing) {
                closeStdin(io, &child, job);
            }
            if (leader_exited and !stdout_open and !stderr_open) break;
        } else if ((!stdout_open and !stderr_open) or elapsedMsSince(io, drain_deadline.?) >= 100) break;

        var poll_fds: [3]std.posix.pollfd = undefined;
        var poll_len: usize = 0;
        const stdout_slot = addPollFd(&poll_fds, &poll_len, if (stdout_open) child.stdout else null, std.posix.POLL.IN);
        const stderr_slot = addPollFd(&poll_fds, &poll_len, if (stderr_open) child.stderr else null, std.posix.POLL.IN);
        const poll_stdin = if (job) |j| j.hasInput() else stdin_offset < stdin_bytes.len;
        const stdin_slot = addPollFd(&poll_fds, &poll_len, child.stdin, if (poll_stdin) std.posix.POLL.OUT else 0);

        const ready = std.posix.poll(poll_fds[0..poll_len], if (finishing) 0 else 25) catch 0;
        if (ready == 0 and finishing) break;
        var had_activity = false;
        if (stdin_slot) |slot| {
            had_activity = serviceStdin(io, &child, poll_fds[slot].revents, job, stdin_bytes, &stdin_offset);
        }
        if (stdout_slot) |slot| {
            if (pipeReady(poll_fds[slot])) {
                const prev_bytes = stdout_cap.total_bytes;
                stdout_open = try drainPipe(allocator, io, blob_workspace, child.stdout.?.handle, &stdout_cap, job, false);
                had_activity = had_activity or stdout_cap.total_bytes > prev_bytes;
            }
        }
        if (stderr_slot) |slot| {
            if (pipeReady(poll_fds[slot])) {
                const prev_bytes = stderr_cap.total_bytes;
                stderr_open = try drainPipe(allocator, io, blob_workspace, child.stderr.?.handle, &stderr_cap, job, true);
                had_activity = had_activity or stderr_cap.total_bytes > prev_bytes;
            }
        }
        if (had_activity) last_activity = std.Io.Clock.awake.now(io);
    }

    const term = try child.wait(io);
    const exit_code: i32 = if (timeout_reason != null) 124 else if (stopped) 143 else switch (term) {
        .exited => |code| @intCast(code),
        .signal => |sig| 128 + @as(i32, @intCast(@backingInt(sig))),
        else => 1,
    };

    return finishCapture(allocator, io, blob_workspace, &stdout_cap, &stderr_cap, exit_code, timeout_reason, stopped);
}

fn finishCapture(
    allocator: std.mem.Allocator,
    io: std.Io,
    blob_workspace: ?std.Io.Dir,
    stdout_cap: *StreamCapture,
    stderr_cap: *StreamCapture,
    exit_code: i32,
    timeout_reason: ?TimeoutReason,
    stopped: bool,
) !BashResult {
    const stdout_done = try stdout_cap.finish(allocator, io, blob_workspace);
    errdefer {
        allocator.free(stdout_done.text);
        if (stdout_done.blob_path) |p| allocator.free(p);
    }
    const stderr_done = try stderr_cap.finish(allocator, io, blob_workspace);
    errdefer {
        allocator.free(stderr_done.text);
        if (stderr_done.blob_path) |p| allocator.free(p);
    }

    var output_hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&(stdout_cap.hasher.peek() ++ stderr_cap.hasher.peek()), &output_hash, .{});
    return .{
        .exit_code = exit_code,
        .stdout = stdout_done.text,
        .stderr = stderr_done.text,
        .stdout_bytes = stdout_done.total_bytes,
        .stderr_bytes = stderr_done.total_bytes,
        .stdout_blob = stdout_done.blob_path,
        .stderr_blob = stderr_done.blob_path,
        .stdout_truncated = stdout_done.truncated,
        .stderr_truncated = stderr_done.truncated,
        .timed_out = timeout_reason != null,
        .killed = stopped,
        .timeout_reason = timeout_reason,
        .output_hash = output_hash,
    };
}

fn serviceStdin(
    io: std.Io,
    child: *std.process.Child,
    events: i16,
    job: ?*Job,
    stdin_bytes: []const u8,
    stdin_offset: *usize,
) bool {
    if ((events & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
        closeStdin(io, child, job);
        return false;
    }
    if ((events & std.posix.POLL.OUT) == 0) return false;

    const fd = child.stdin.?.handle;
    if (job) |j| {
        var close = false;
        const wrote = j.writeInput(fd, &close);
        if (close) closeStdin(io, child, job);
        return wrote;
    }
    const rc = writeStdin(fd, stdin_bytes[stdin_offset.*..]);
    if (rc > 0) {
        stdin_offset.* += @intCast(rc);
        if (stdin_offset.* == stdin_bytes.len) closeStdin(io, child, null);
        return true;
    }
    if (rc < 0) {
        const err = std.posix.errno(rc);
        if (err != .AGAIN and err != .INTR) closeStdin(io, child, null);
    }
    return false;
}

fn closeStdin(io: std.Io, child: *std.process.Child, job: ?*Job) void {
    if (child.stdin) |file| file.close(io);
    child.stdin = null;
    if (job) |j| j.noteStdinClosed();
}

fn drainPipe(
    allocator: std.mem.Allocator,
    io: std.Io,
    workspace: ?std.Io.Dir,
    fd: std.posix.fd_t,
    dest: *StreamCapture,
    job: ?*Job,
    is_stderr: bool,
) !bool {
    var chunk: [4096]u8 = undefined;
    const count = std.posix.read(fd, &chunk) catch return false;
    if (count == 0) return false;
    if (job) |j| j.appendTail(chunk[0..count], is_stderr);
    try dest.appendChunk(allocator, io, workspace, chunk[0..count]);
    return true;
}

fn addPollFd(fds: *[3]std.posix.pollfd, len: *usize, file: ?std.Io.File, events: i16) ?usize {
    const f = file orelse return null;
    const idx = len.*;
    fds[idx] = .{ .fd = f.handle, .events = events, .revents = 0 };
    len.* += 1;
    return idx;
}

fn pipeReady(fd: std.posix.pollfd) bool {
    return (fd.revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0;
}

extern "c" fn waitid(id_type: c_int, id: std.posix.pid_t, info: *std.posix.siginfo_t, flags: c_int) c_int;

fn childExited(pid: std.posix.pid_t) !bool {
    const exited = if (builtin.os.tag == .macos) 0x4 else std.posix.W.EXITED;
    const nowait = if (builtin.os.tag == .macos) 0x20 else std.posix.W.NOWAIT;
    var info: std.posix.siginfo_t = std.mem.zeroes(std.posix.siginfo_t);
    while (true) {
        const rc = waitid(1, pid, &info, std.posix.W.NOHANG | exited | nowait);
        if (rc == 0) return @backingInt(info.signo) != 0;
        if (std.posix.errno(rc) != .INTR) return error.BashOutcomeUnknown;
    }
}

extern "c" fn sigpending(set: *std.posix.sigset_t) c_int;

fn writeStdin(fd: std.posix.fd_t, data: []const u8) isize {
    const how_block = if (builtin.os.tag == .linux) 0 else 1;
    const how_setmask = if (builtin.os.tag == .linux) 2 else 3;
    var pipe_mask = std.posix.sigemptyset();
    std.posix.sigaddset(&pipe_mask, .PIPE);
    var old_mask: std.posix.sigset_t = undefined;
    if (std.c.pthread_sigmask(how_block, &pipe_mask, &old_mask) != 0) return 0;
    var pending: std.posix.sigset_t = undefined;
    const already_pending = sigpending(&pending) == 0 and std.posix.sigismember(&pending, .PIPE);
    const rc = std.c.write(fd, data.ptr, data.len);
    const saved_errno = std.c._errno().*;
    if (rc < 0 and std.posix.errno(rc) == .PIPE and !already_pending and
        sigpending(&pending) == 0 and std.posix.sigismember(&pending, .PIPE))
    {
        var signal: c_int = undefined;
        _ = std.c.sigwait(&pipe_mask, &signal);
    }
    _ = std.c.pthread_sigmask(how_setmask, &old_mask, &pending);
    std.c._errno().* = saved_errno;
    return rc;
}

fn signalProcessGroup(child: *std.process.Child, io: std.Io, grace: bool) void {
    if (child.id) |pid| {
        if (pid > 0) {
            if (grace) {
                std.posix.kill(-pid, std.posix.SIG.TERM) catch {};
                io.sleep(.fromMilliseconds(40), .awake) catch {};
            }
            std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
        }
    }
}

fn terminateProcessGroup(child: *std.process.Child, io: std.Io) void {
    signalProcessGroup(child, io, true);
    child.kill(io);
}

pub const JobState = enum { running, exited, killed, timed_out, failed };
const tail_bytes = 16 * 1024;
const max_jobs = 128;
var next_job_ids: std.atomic.Value(u32) = .init(1);
const max_input_bytes = 1024 * 1024;

pub const JobInfo = struct {
    jobId: u32,
    state: JobState,
    command: []const u8,
    stdinOpen: bool,
    exitCode: ?i32,
    timedOut: bool,
    timeoutReason: ?TimeoutReason,
    stdoutBytes: u64,
    stderrBytes: u64,
};

pub const JobCompletion = struct {
    ctx: *anyopaque,
    onFinish: *const fn (*anyopaque, JobInfo, ?BashResult, ?event_log.Offset, u64, bool) void,
};

pub const JobScope = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cancelled: *const std.atomic.Value(bool),
    completion: ?JobCompletion = null,
    mutex: std.Io.Mutex = .init,
    first_id: ?u32 = null,
    jobs: std.ArrayList(*Job) = .empty,

    pub fn deinit(self: *JobScope) void {
        for (self.jobs.items) |job| {
            job.stop.store(true, .release);
            job.markYielded(false);
        }
        for (self.jobs.items) |job| {
            job.thread.join();
            job.destroy();
        }
        self.jobs.deinit(self.allocator);
    }

    pub fn start(self: *JobScope, command: []const u8, opts: BashOptions, journal_call: ?event_log.Offset) !*Job {
        return self.startArgv(command, &.{ "/bin/bash", "-c", command }, opts, journal_call);
    }

    pub fn startArgv(self: *JobScope, display_command: []const u8, argv: []const []const u8, opts: BashOptions, journal_call: ?event_log.Offset) !*Job {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (opts.stdin_data) |data| {
            if (data.len > max_input_bytes) return error.StdinQueueFull;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.jobs.items.len >= max_jobs) return error.TooManyJobs;
        var active: usize = 0;
        for (self.jobs.items) |existing| {
            if (!existing.done.load(.acquire)) active += 1;
        }
        if (active >= 16) return error.TooManyJobs;
        try self.jobs.ensureUnusedCapacity(self.allocator, 1);
        if (self.first_id == null) self.first_id = next_job_ids.fetchAdd(max_jobs, .monotonic);
        const id = self.first_id.? + @as(u32, @intCast(self.jobs.items.len));
        const job = try Job.prepare(self, id, display_command, opts, journal_call);
        errdefer job.destroy();
        job.running = try spawnArgv(self.allocator, self.io, argv, opts, true);
        errdefer terminateProcessGroup(&job.running.child, self.io);
        job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
        self.jobs.appendAssumeCapacity(job);
        return job;
    }

    pub fn getPending(self: *JobScope, id: u32) !*Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const first = self.first_id orelse return error.UnknownJob;
        const index = id -% first;
        if (index >= self.jobs.items.len) return error.UnknownJob;
        return self.jobs.items[index];
    }

    pub fn get(self: *JobScope, id: u32) !*Job {
        const job = try self.getPending(id);
        if (!job.isVisible()) return error.UnknownJob;
        return job;
    }

    pub fn listJson(self: *JobScope, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var infos: [max_jobs]JobInfo = undefined;
        var count: usize = 0;
        for (self.jobs.items) |job| {
            if (job.isVisible()) {
                infos[count] = job.info();
                count += 1;
            }
        }
        return std.json.Stringify.valueAlloc(allocator, infos[0..count], .{});
    }
};

const Tail = struct {
    bytes: [tail_bytes]u8 = undefined,
    cursor: usize = 0,
    total: u64 = 0,

    fn append(self: *Tail, chunk: []const u8) void {
        const first = @min(self.bytes.len - self.cursor, chunk.len);
        @memcpy(self.bytes[self.cursor..][0..first], chunk[0..first]);
        @memcpy(self.bytes[0 .. chunk.len - first], chunk[first..]);
        self.cursor = (self.cursor + chunk.len) % self.bytes.len;
        self.total += chunk.len;
    }

    fn copy(self: *const Tail, buffer: *[tail_bytes]u8, limit: usize) []const u8 {
        const len: usize = @intCast(@min(self.total, @min(self.bytes.len, limit)));
        const start = (self.bytes.len + self.cursor - len) % self.bytes.len;
        const first = @min(len, self.bytes.len - start);
        @memcpy(buffer[0..first], self.bytes[start..][0..first]);
        @memcpy(buffer[first..len], self.bytes[0 .. len - first]);
        return trimTrailingPartialUtf8(buffer[0..len]);
    }
};

pub const Job = struct {
    scope: *JobScope,
    command: []u8,
    id: u32,
    journal_call: ?event_log.Offset,
    opts: BashOptions,
    owns_blob_workspace: bool = false,
    running: RunningBash = undefined,
    thread: std.Thread = undefined,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    state: JobState = .running,
    result: ?BashResult = null,
    initial_decision: ?bool = null,
    stdin_open: bool = true,
    close_requested: bool = false,
    input: std.ArrayList(u8) = .empty,
    input_offset: usize = 0,
    stdout: Tail = .{},
    stderr: Tail = .{},

    fn prepare(scope: *JobScope, id: u32, command: []const u8, opts: BashOptions, journal_call: ?event_log.Offset) !*Job {
        const job = try scope.allocator.create(Job);
        errdefer scope.allocator.destroy(job);
        const copied_command = try scope.allocator.dupe(u8, command);
        errdefer scope.allocator.free(copied_command);
        job.* = .{
            .scope = scope,
            .command = copied_command,
            .id = id,
            .opts = opts,
            .journal_call = journal_call,
        };
        if (opts.workspace_path != null and opts.blob_workspace == null) {
            job.opts.blob_workspace = try std.Io.Dir.cwd().openDir(scope.io, opts.workspace_path.?, .{});
            job.owns_blob_workspace = true;
        }
        errdefer if (job.owns_blob_workspace) job.opts.blob_workspace.?.close(scope.io);
        job.opts.workspace_path = null;
        job.opts.stdin_data = null;
        job.opts.environ_map = null;
        errdefer job.input.deinit(scope.allocator);
        if (opts.stdin_data) |data| {
            try job.input.appendSlice(scope.allocator, data);
            job.close_requested = true;
        }
        return job;
    }

    fn destroy(self: *Job) void {
        const allocator = self.scope.allocator;
        if (self.result) |result| result.deinit(allocator);
        self.input.deinit(allocator);
        if (self.owns_blob_workspace) self.opts.blob_workspace.?.close(self.scope.io);
        allocator.free(self.command);
        allocator.destroy(self);
    }

    fn run(self: *Job) void {
        const io = self.scope.io;
        const started = std.Io.Clock.awake.now(io);
        const result = collectBash(self.scope.allocator, io, self.running, self.scope.cancelled, self.opts, self);
        self.noteStdinClosed();
        self.mutex.lockUncancelable(io);
        self.result = result catch null;
        self.state = if (result) |res|
            (if (res.timed_out) .timed_out else if (res.killed) .killed else .exited)
        else |err|
            (if (err == error.Cancelled) .killed else .failed);
        const snapshot = self.infoLocked();
        if (self.scope.completion) |completion| {
            while (self.initial_decision == null) self.cond.waitUncancelable(io, &self.mutex);
            const yielded = self.initial_decision.?;
            self.mutex.unlock(io);
            completion.onFinish(completion.ctx, snapshot, self.result, self.journal_call, elapsedMsSince(io, started), yielded);
        } else self.mutex.unlock(io);
        self.done.store(true, .release);
    }

    pub fn markYielded(self: *Job, background: bool) void {
        self.mutex.lockUncancelable(self.scope.io);
        defer self.mutex.unlock(self.scope.io);
        if (self.initial_decision == null) self.initial_decision = background;
        self.cond.signal(self.scope.io);
    }

    fn isVisible(self: *Job) bool {
        self.mutex.lockUncancelable(self.scope.io);
        defer self.mutex.unlock(self.scope.io);
        return self.initial_decision orelse false;
    }

    pub fn info(self: *Job) JobInfo {
        self.mutex.lockUncancelable(self.scope.io);
        defer self.mutex.unlock(self.scope.io);
        return self.infoLocked();
    }

    fn infoLocked(self: *Job) JobInfo {
        const result = self.result;
        return .{
            .jobId = self.id,
            .state = self.state,
            .command = self.command,
            .stdinOpen = self.stdin_open and !self.close_requested,
            .exitCode = if (result) |res| res.exit_code else null,
            .timedOut = if (result) |res| res.timed_out else false,
            .timeoutReason = if (result) |res| res.timeout_reason else null,
            .stdoutBytes = self.stdout.total,
            .stderrBytes = self.stderr.total,
        };
    }

    pub fn completedResult(self: *Job) ?BashResult {
        self.mutex.lockUncancelable(self.scope.io);
        defer self.mutex.unlock(self.scope.io);
        return self.result;
    }

    pub fn tailJson(self: *Job, allocator: std.mem.Allocator, limit: usize) ![]u8 {
        var stdout: [tail_bytes]u8 = undefined;
        var stderr: [tail_bytes]u8 = undefined;
        self.mutex.lockUncancelable(self.scope.io);
        const out = self.stdout.copy(&stdout, limit);
        const err_out = self.stderr.copy(&stderr, limit);
        const snapshot = self.infoLocked();
        const result = self.result;
        self.mutex.unlock(self.scope.io);
        const clean_out = try event_log.sanitizeUtf8Alloc(allocator, out);
        defer allocator.free(clean_out);
        const clean_err = try event_log.sanitizeUtf8Alloc(allocator, err_out);
        defer allocator.free(clean_err);
        return std.json.Stringify.valueAlloc(allocator, .{
            .jobId = self.id,
            .state = snapshot.state,
            .stdout = clean_out,
            .stderr = clean_err,
            .stdoutBytes = snapshot.stdoutBytes,
            .stderrBytes = snapshot.stderrBytes,
            .stdoutBlob = if (result) |res| res.stdout_blob else null,
            .stderrBlob = if (result) |res| res.stderr_blob else null,
        }, .{});
    }

    pub fn send(self: *Job, data: []const u8, close: bool) !void {
        self.mutex.lockUncancelable(self.scope.io);
        defer self.mutex.unlock(self.scope.io);
        if (!self.stdin_open or self.close_requested or self.stop.load(.acquire)) return error.StdinClosed;
        const pending = self.input.items[self.input_offset..];
        if (data.len > max_input_bytes - pending.len) return error.StdinQueueFull;
        std.mem.copyForwards(u8, self.input.items[0..pending.len], pending);
        self.input.items.len = pending.len;
        self.input_offset = 0;
        try self.input.appendSlice(self.scope.allocator, data);
        self.close_requested = close;
    }

    fn hasInput(self: *Job) bool {
        self.mutex.lockUncancelable(self.scope.io);
        defer self.mutex.unlock(self.scope.io);
        return self.close_requested or self.input_offset < self.input.items.len;
    }

    fn writeInput(self: *Job, fd: std.posix.fd_t, close: *bool) bool {
        self.mutex.lockUncancelable(self.scope.io);
        defer self.mutex.unlock(self.scope.io);
        const pending = self.input.items[self.input_offset..];
        if (pending.len == 0) {
            close.* = self.close_requested;
            return false;
        }
        const rc = writeStdin(fd, pending);
        if (rc > 0) {
            self.input_offset += @intCast(rc);
            close.* = self.close_requested and self.input_offset == self.input.items.len;
            return true;
        }
        if (rc < 0) {
            const err = std.posix.errno(rc);
            close.* = err != .AGAIN and err != .INTR;
        }
        return false;
    }

    fn noteStdinClosed(self: *Job) void {
        self.mutex.lockUncancelable(self.scope.io);
        defer self.mutex.unlock(self.scope.io);
        self.stdin_open = false;
        self.input.deinit(self.scope.allocator);
        self.input = .empty;
        self.input_offset = 0;
    }

    fn appendTail(self: *Job, chunk: []const u8, is_stderr: bool) void {
        self.mutex.lockUncancelable(self.scope.io);
        defer self.mutex.unlock(self.scope.io);
        const tail = if (is_stderr) &self.stderr else &self.stdout;
        tail.append(chunk);
    }
};

test "cancelling a running bash command terminates its process group promptly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled = std.atomic.Value(bool).init(false);

    const CancelTrigger = struct {
        io: std.Io,
        flag: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            self.io.sleep(.fromMilliseconds(60), .awake) catch {};
            self.flag.store(true, .release);
        }
    };

    const trigger = try std.Thread.spawn(.{}, CancelTrigger.run, .{CancelTrigger{
        .io = io,
        .flag = &cancelled,
    }});
    defer trigger.join();

    const started = std.Io.Clock.awake.now(io);
    try std.testing.expectError(error.Cancelled, runBash(allocator, io, "sleep 30", &cancelled));
    const elapsed_ms = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try std.testing.expect(elapsed_ms < 2000);
}

test "lossless bash capture spills output larger than 32 KiB to content-addressed blob while keeping inline preview lean" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cancelled = std.atomic.Value(bool).init(false);

    const res = try runBashWithWorkspace(
        allocator,
        io,
        "python3 -c 'import sys; sys.stdout.write(\"A\" * 40000 + \"TAIL_MARKER_99\")'",
        &cancelled,
        tmp.dir,
    );
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(res.stdout_truncated);
    try std.testing.expectEqual(@as(u64, 40014), res.stdout_bytes);
    try std.testing.expectEqual(@as(usize, inline_stream_bytes), res.stdout.len);
    try std.testing.expect(res.stdout_blob != null);

    const full = try event_log.readBlob(allocator, io, tmp.dir, res.stdout_blob.?, null);
    defer allocator.free(full);
    try std.testing.expectEqual(@as(usize, 40014), full.len);
    try std.testing.expect(std.mem.endsWith(u8, full, "TAIL_MARKER_99"));
}

test "lossless bash capture preserves raw non-UTF-8 bytes in blob while keeping inline stdout valid UTF-8" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cancelled = std.atomic.Value(bool).init(false);

    const res = try runBashWithWorkspace(
        allocator,
        io,
        "printf 'ok\\n\\377\\376end'",
        &cancelled,
        tmp.dir,
    );
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(!res.stdout_truncated);
    try std.testing.expectEqual(@as(u64, 8), res.stdout_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(res.stdout));
    try std.testing.expect(res.stdout_blob != null);

    const exact = try event_log.readBlob(allocator, io, tmp.dir, res.stdout_blob.?, null);
    defer allocator.free(exact);
    try std.testing.expectEqualStrings("ok\n\xff\xfeend", exact);
}

test "standalone runBash captures output larger than 32 KiB without truncating" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled = std.atomic.Value(bool).init(false);

    const res = try runBash(
        allocator,
        io,
        "python3 -c 'import sys; sys.stdout.write(\"B\" * 45000 + \"END\")'",
        &cancelled,
    );
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(!res.stdout_truncated);
    try std.testing.expectEqual(@as(u64, 45003), res.stdout_bytes);
    try std.testing.expectEqual(@as(usize, 45003), res.stdout.len);
    try std.testing.expect(std.mem.endsWith(u8, res.stdout, "END"));
}

test "silent hang triggers idle timeout with exit code 124 and partial output" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled = std.atomic.Value(bool).init(false);

    const started = std.Io.Clock.awake.now(io);
    const res = try runBashWithOptions(allocator, io, "echo partial; sleep 30", &cancelled, .{
        .idle_timeout_ms = 180,
        .timeout_ms = 3000,
    });
    defer res.deinit(allocator);
    const elapsed_ms = elapsedMsSince(io, started);

    try std.testing.expectEqual(@as(i32, 124), res.exit_code);
    try std.testing.expect(res.timed_out);
    try std.testing.expectEqual(TimeoutReason.idle, res.timeout_reason.?);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "partial") != null);
    try std.testing.expect(elapsed_ms < 2000);
}

test "active output stays alive past idle timeout until hitting wall-clock timeout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled = std.atomic.Value(bool).init(false);

    const started = std.Io.Clock.awake.now(io);
    const res = try runBashWithOptions(
        allocator,
        io,
        "while true; do echo tick; sleep 0.04; done",
        &cancelled,
        .{
            .idle_timeout_ms = 200,
            .timeout_ms = 450,
        },
    );
    defer res.deinit(allocator);
    const elapsed_ms = elapsedMsSince(io, started);

    try std.testing.expectEqual(@as(i32, 124), res.exit_code);
    try std.testing.expect(res.timed_out);
    try std.testing.expectEqual(TimeoutReason.wall, res.timeout_reason.?);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "tick") != null);
    try std.testing.expect(elapsed_ms >= 350 and elapsed_ms < 2500);
}

test "non-interactive env defaults are set unless overridden by caller env" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled = std.atomic.Value(bool).init(false);

    var empty_env = std.process.Environ.Map.init(allocator);
    defer empty_env.deinit();
    try empty_env.put("PATH", "/usr/bin:/bin");

    const default_res = try runBashWithOptions(
        allocator,
        io,
        "printf '%s|%s|%s|%s' \"$DEBIAN_FRONTEND\" \"$GIT_TERMINAL_PROMPT\" \"$GIT_EDITOR\" \"$PAGER\"",
        &cancelled,
        .{ .environ_map = &empty_env },
    );
    defer default_res.deinit(allocator);
    try std.testing.expectEqual(@as(i32, 0), default_res.exit_code);
    try std.testing.expectEqualStrings("noninteractive|0|true|cat", default_res.stdout);

    try empty_env.put("PAGER", "less");
    try empty_env.put("GIT_TERMINAL_PROMPT", "1");
    const override_res = try runBashWithOptions(
        allocator,
        io,
        "printf '%s|%s|%s|%s' \"$DEBIAN_FRONTEND\" \"$GIT_TERMINAL_PROMPT\" \"$GIT_EDITOR\" \"$PAGER\"",
        &cancelled,
        .{ .environ_map = &empty_env },
    );
    defer override_res.deinit(allocator);
    try std.testing.expectEqual(@as(i32, 0), override_res.exit_code);
    try std.testing.expectEqualStrings("noninteractive|1|true|less", override_res.stdout);
}

test "bash pipes stdin data verbatim without shell escaping" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled = std.atomic.Value(bool).init(false);

    const payload = "line1 'single' \"double\"\nline2 \\backslash\\ `backtick` $HOME\n";
    const res = try runBashWithOptions(allocator, io, "cat", &cancelled, .{
        .stdin_data = payload,
    });
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings(payload, res.stdout);
}
