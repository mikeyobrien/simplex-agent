const std = @import("std");
const event_log = @import("../journal/event_log.zig");

pub const inline_stream_bytes: usize = 32 * 1024;
pub const max_stream_bytes: usize = inline_stream_bytes;
pub const max_memory_capture_bytes: usize = 16 * 1024 * 1024;

pub const BashError = error{BashOutcomeUnknown};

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
    return runBashWithWorkspace(allocator, io, command, cancelled, null);
}

pub fn runBashWithWorkspace(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    cancelled: *const std.atomic.Value(bool),
    workspace: ?std.Io.Dir,
) !BashResult {
    if (cancelled.load(.acquire)) return error.Cancelled;

    const spawn_cwd: std.process.Child.Cwd = if (workspace) |ws|
        (if (ws.handle != std.Io.Dir.cwd().handle) .{ .dir = ws } else .inherit)
    else
        .inherit;

    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/bash", "-c", command },
        .cwd = spawn_cwd,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    errdefer terminateProcessGroup(&child, io);

    var stdout_cap: StreamCapture = .{};
    errdefer stdout_cap.deinit(allocator, io);
    var stderr_cap: StreamCapture = .{};
    errdefer stderr_cap.deinit(allocator, io);

    var stdout_open = child.stdout != null;
    var stderr_open = child.stderr != null;

    while (stdout_open or stderr_open) {
        if (cancelled.load(.acquire)) return error.Cancelled;

        var poll_fds: [2]std.posix.pollfd = undefined;
        var poll_len: usize = 0;
        var stdout_slot: ?usize = null;
        var stderr_slot: ?usize = null;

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

        const ready = std.posix.poll(poll_fds[0..poll_len], 25) catch 0;
        if (ready == 0) continue;

        if (stdout_slot) |slot| {
            if ((poll_fds[slot].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                stdout_open = try drainPipe(allocator, io, workspace, child.stdout.?.handle, &stdout_cap);
            }
        }
        if (stderr_slot) |slot| {
            if ((poll_fds[slot].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                stderr_open = try drainPipe(allocator, io, workspace, child.stderr.?.handle, &stderr_cap);
            }
        }
    }

    if (cancelled.load(.acquire)) return error.Cancelled;

    const term = try child.wait(io);
    const exit_code: i32 = switch (term) {
        .exited => |code| @intCast(code),
        .signal => |sig| 128 + @as(i32, @intCast(@backingInt(sig))),
        else => 1,
    };

    const stdout_done = try stdout_cap.finish(allocator, io, workspace);
    errdefer {
        allocator.free(stdout_done.text);
        if (stdout_done.blob_path) |p| allocator.free(p);
    }
    const stderr_done = try stderr_cap.finish(allocator, io, workspace);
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
