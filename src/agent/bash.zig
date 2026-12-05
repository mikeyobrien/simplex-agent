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
    blob_workspace: ?std.Io.Dir = null,
    environ_map: ?*const std.process.Environ.Map = null,
    stdin_data: ?[]const u8 = null,
    timeout_ms: ?u64 = null,
    idle_timeout_ms: ?u64 = null,
};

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
    timeout_reason: ?TimeoutReason = null,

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
    total_bytes: u64 = 0,
    truncated: bool = false,
    spilled: bool = false,
    blobs_dir: ?std.Io.Dir = null,
    tmp_file: ?std.Io.File = null,
    tmp_name_buf: [32]u8 = undefined,
    tmp_name_len: usize = 0,
    write_offset: u64 = 0,
    hasher: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),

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
            self.hasher.update(chunk);
            try self.tmp_file.?.writePositionalAll(io, chunk, self.write_offset);
            self.write_offset += chunk.len;
            return;
        }

        if (self.inline_buf.items.len < max_memory_capture_bytes) {
            const room = max_memory_capture_bytes - self.inline_buf.items.len;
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

        self.hasher = std.crypto.hash.sha2.Sha256.init(.{});
        self.write_offset = 0;
        if (prior_bytes.len > 0) {
            self.hasher.update(prior_bytes);
            try tmp_file.writePositionalAll(io, prior_bytes, self.write_offset);
            self.write_offset += prior_bytes.len;
        }
        if (chunk.len > 0) {
            self.hasher.update(chunk);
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

            var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
            self.hasher.final(&digest);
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

pub fn runBashWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    cancelled: *const std.atomic.Value(bool),
    opts: BashOptions,
) !BashResult {
    if (cancelled.load(.acquire)) return error.Cancelled;

    const workspace = opts.workspace;
    const blob_workspace = opts.blob_workspace orelse workspace;
    const spawn_cwd: std.process.Child.Cwd = if (workspace) |ws|
        (if (ws.handle != std.Io.Dir.cwd().handle) .{ .dir = ws } else .inherit)
    else
        .inherit;

    var child_env = try buildChildEnviron(allocator, opts.environ_map);
    defer child_env.deinit();

    const effective_timeout_ms = resolveTimeoutMs(opts.timeout_ms, &child_env, "SIMPLEX_BASH_TIMEOUT_MS", default_timeout_ms);
    const effective_idle_ms = resolveTimeoutMs(opts.idle_timeout_ms, &child_env, "SIMPLEX_BASH_IDLE_TIMEOUT_MS", default_idle_timeout_ms);

    const has_stdin = opts.stdin_data != null;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/bash", "-c", command },
        .cwd = spawn_cwd,
        .environ_map = &child_env,
        .stdin = if (has_stdin) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    errdefer terminateProcessGroup(&child, io);

    var stdin_bytes: []const u8 = opts.stdin_data orelse "";
    var stdin_offset: usize = 0;
    var stdin_open = child.stdin != null;
    if (stdin_open) {
        if (stdin_bytes.len == 0) {
            child.stdin.?.close(io);
            child.stdin = null;
            stdin_open = false;
        } else {
            setNonBlocking(child.stdin.?.handle);
        }
    }

    var stdout_cap: StreamCapture = .{};
    errdefer stdout_cap.deinit(allocator, io);
    var stderr_cap: StreamCapture = .{};
    errdefer stderr_cap.deinit(allocator, io);

    var stdout_open = child.stdout != null;
    var stderr_open = child.stderr != null;

    const started = std.Io.Clock.awake.now(io);
    var last_activity = started;
    var timed_out = false;
    var timeout_reason: ?TimeoutReason = null;

    while (stdout_open or stderr_open or stdin_open) {
        if (cancelled.load(.acquire)) return error.Cancelled;

        if (effective_timeout_ms > 0 and elapsedMsSince(io, started) >= effective_timeout_ms) {
            timed_out = true;
            timeout_reason = .wall;
            terminateProcessGroup(&child, io);
            break;
        }
        if (effective_idle_ms > 0 and elapsedMsSince(io, last_activity) >= effective_idle_ms) {
            timed_out = true;
            timeout_reason = .idle;
            terminateProcessGroup(&child, io);
            break;
        }

        var poll_fds: [3]std.posix.pollfd = undefined;
        var poll_len: usize = 0;
        var stdout_slot: ?usize = null;
        var stderr_slot: ?usize = null;
        var stdin_slot: ?usize = null;

        if (stdout_open) {
            stdout_slot = poll_len;
            poll_fds[poll_len] = .{
                .fd = child.stdout.?.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            poll_len += 1;
        }
        if (stderr_open) {
            stderr_slot = poll_len;
            poll_fds[poll_len] = .{
                .fd = child.stderr.?.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            poll_len += 1;
        }
        if (stdin_open) {
            stdin_slot = poll_len;
            poll_fds[poll_len] = .{
                .fd = child.stdin.?.handle,
                .events = std.posix.POLL.OUT,
                .revents = 0,
            };
            poll_len += 1;
        }

        const ready = std.posix.poll(poll_fds[0..poll_len], 25) catch 0;
        if (ready == 0) continue;

        var had_activity = false;
        if (stdin_slot) |slot| {
            const rev = poll_fds[slot].revents;
            if ((rev & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
                child.stdin.?.close(io);
                child.stdin = null;
                stdin_open = false;
            } else if ((rev & std.posix.POLL.OUT) != 0) {
                const remaining = stdin_bytes[stdin_offset..];
                const rc = std.c.write(child.stdin.?.handle, remaining.ptr, remaining.len);
                if (rc > 0) {
                    stdin_offset += @intCast(rc);
                    had_activity = true;
                    if (stdin_offset >= stdin_bytes.len and stdin_open) {
                        child.stdin.?.close(io);
                        child.stdin = null;
                        stdin_open = false;
                    }
                } else if (rc < 0) {
                    const err = std.posix.errno(rc);
                    if (err != .AGAIN and err != .INTR) {
                        child.stdin.?.close(io);
                        child.stdin = null;
                        stdin_open = false;
                    }
                }
            }
        }
        if (stdout_slot) |slot| {
            if ((poll_fds[slot].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                const prev_bytes = stdout_cap.total_bytes;
                stdout_open = try drainPipe(allocator, io, blob_workspace, child.stdout.?.handle, &stdout_cap);
                if (stdout_cap.total_bytes > prev_bytes) had_activity = true;
            }
        }
        if (stderr_slot) |slot| {
            if ((poll_fds[slot].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                const prev_bytes = stderr_cap.total_bytes;
                stderr_open = try drainPipe(allocator, io, blob_workspace, child.stderr.?.handle, &stderr_cap);
                if (stderr_cap.total_bytes > prev_bytes) had_activity = true;
            }
        }
        if (had_activity) {
            last_activity = std.Io.Clock.awake.now(io);
        }
    }

    if (cancelled.load(.acquire)) return error.Cancelled;

    const exit_code: i32 = if (timed_out)
        124
    else blk: {
        const term = try child.wait(io);
        break :blk switch (term) {
            .exited => |code| @intCast(code),
            .signal => |sig| 128 + @as(i32, @intCast(@backingInt(sig))),
            else => 1,
        };
    };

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
        .timed_out = timed_out,
        .timeout_reason = timeout_reason,
    };
}

fn drainPipe(
    allocator: std.mem.Allocator,
    io: std.Io,
    workspace: ?std.Io.Dir,
    fd: std.posix.fd_t,
    dest: *StreamCapture,
) !bool {
    var chunk: [4096]u8 = undefined;
    const count = std.posix.read(fd, &chunk) catch return false;
    if (count == 0) return false;
    try dest.appendChunk(allocator, io, workspace, chunk[0..count]);
    return true;
}

fn terminateProcessGroup(child: *std.process.Child, io: std.Io) void {
    if (child.id) |pid| {
        if (pid > 0) {
            std.posix.kill(-pid, std.posix.SIG.TERM) catch {};
            io.sleep(.fromMilliseconds(40), .awake) catch {};
            std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
        }
    }
    child.kill(io);
}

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
