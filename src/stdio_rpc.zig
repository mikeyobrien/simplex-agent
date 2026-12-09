const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;

const max_rpc_line_bytes = 16 * 1024 * 1024;
const stderr_ring_capacity = 4096;
pub const max_wake_fds = 6;

pub const Error = error{ SpawnFailed, WriteFailed, ServerExited, InvalidResponse, OutOfMemory };

pub const EmptyObject = struct {};

pub const RawJson = struct {
    raw: []const u8,

    pub fn jsonStringify(self: RawJson, jw: *std.json.Stringify) !void {
        try jw.beginWriteRaw();
        try jw.writer.writeAll(self.raw);
        jw.endWriteRaw();
    }
};

pub fn encodeJson(allocator: Allocator, value: anytype) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{
        .emit_null_optional_fields = false,
    });
}

pub fn encodeJsonLine(allocator: Allocator, value: anytype) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    std.json.Stringify.value(value, .{
        .emit_null_optional_fields = false,
    }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub const SpawnOptions = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    bounded_writes: bool = false,
    environ_map: ?*const std.process.Environ.Map = null,
};

pub const PollOptions = struct {
    timeout_ms: i32,
    wake_fds: []const posix.pollfd = &.{},
    stderr_at_eof: enum { single_read, poll_available } = .single_read,
};

pub const Transport = struct {
    child: ?std.process.Child = null,
    stdout_buf: std.ArrayList(u8) = .empty,
    stderr_ring: [stderr_ring_capacity]u8 = undefined,
    stderr_len: usize = 0,

    pub fn spawn(self: *Transport, io: Io, options: SpawnOptions) error{SpawnFailed}!void {
        std.debug.assert(!self.isOpen());
        self.child = std.process.spawn(io, .{
            .argv = options.argv,
            .cwd = options.cwd,
            .environ_map = options.environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        }) catch return error.SpawnFailed;
        errdefer self.close(io);
        if (options.bounded_writes) {
            const fd = self.child.?.stdin.?.handle;
            const flags = std.c.fcntl(fd, posix.F.GETFL);
            const nonblock: c_int = @bitCast(posix.O{ .NONBLOCK = true });
            if (flags < 0 or std.c.fcntl(fd, posix.F.SETFL, flags | nonblock) < 0) return error.SpawnFailed;
        }
    }

    pub fn isOpen(self: *const Transport) bool {
        return self.child != null;
    }

    pub fn clearStderr(self: *Transport) void {
        self.stderr_len = 0;
    }

    pub fn close(self: *Transport, io: Io) void {
        if (self.child) |*child| {
            if (child.id) |pid| {
                if (pid > 0) {
                    posix.kill(-pid, posix.SIG.TERM) catch {};
                    io.sleep(.fromMilliseconds(40), .awake) catch {};
                    posix.kill(-pid, posix.SIG.KILL) catch {};
                }
            }
            child.kill(io);
            self.child = null;
        }
        self.stdout_buf.clearRetainingCapacity();
    }

    pub fn deinit(self: *Transport, allocator: Allocator, io: Io) void {
        self.close(io);
        self.stdout_buf.deinit(allocator);
    }

    pub fn writeAll(self: *const Transport, io: Io, bytes: []const u8) error{ ServerExited, WriteFailed }!void {
        var written: usize = 0;
        try self.writeAllTracked(io, bytes, &written);
    }

    pub fn writeAllTracked(self: *const Transport, io: Io, bytes: []const u8, written: *usize) error{ ServerExited, WriteFailed }!void {
        const child = self.child orelse return error.ServerExited;
        const stdin_file = child.stdin orelse return error.WriteFailed;
        while (written.* < bytes.len) {
            const n = stdin_file.writeStreaming(io, &.{}, &.{bytes[written.*..]}, 1) catch return error.WriteFailed;
            if (n == 0) return error.WriteFailed;
            written.* += n;
        }
    }

    pub fn writeBefore(self: *const Transport, io: Io, bytes: []const u8, deadline_ms: ?i64, cancelled: ?*const std.atomic.Value(bool)) error{ ServerExited, WriteFailed, Timeout, Cancelled }!void {
        const child = self.child orelse return error.ServerExited;
        const fd = (child.stdin orelse return error.WriteFailed).handle;
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (cancelled) |flag| if (flag.load(.acquire)) return error.Cancelled;
            const poll_ms: i32 = if (deadline_ms) |deadline| blk: {
                const remaining = deadline - Io.Clock.awake.now(io).toMilliseconds();
                if (remaining <= 0) return error.Timeout;
                break :blk @intCast(@min(remaining, 25));
            } else 25;
            var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
            if ((posix.poll(&fds, poll_ms) catch return error.WriteFailed) == 0) continue;
            if ((fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0) return error.WriteFailed;
            const n = std.c.write(fd, bytes.ptr + offset, bytes.len - offset);
            if (n < 0) switch (std.c.errno(n)) {
                .AGAIN, .INTR => continue,
                else => return error.WriteFailed,
            };
            if (n == 0) return error.WriteFailed;
            offset += @intCast(n);
        }
    }

    pub fn pollOnce(self: *Transport, allocator: Allocator, options: PollOptions) error{ ServerExited, InvalidResponse, OutOfMemory }!void {
        const child = self.child orelse return error.ServerExited;
        if (child.stdout == null and child.stderr == null) return error.ServerExited;

        std.debug.assert(options.wake_fds.len <= max_wake_fds);
        var fds: [2 + max_wake_fds]posix.pollfd = undefined;
        const stdout = &fds[0];
        const stderr = &fds[1];
        stdout.* = readPollFd(if (child.stdout) |file| file.handle else -1);
        stderr.* = readPollFd(if (child.stderr) |file| file.handle else -1);
        const poll_fds = fds[0 .. 2 + options.wake_fds.len];
        @memcpy(poll_fds[2..], options.wake_fds);

        const ready = posix.poll(poll_fds, options.timeout_ms) catch 0;
        if (ready == 0) return;

        if ((stderr.revents & posix.POLL.IN) != 0) _ = self.drainStderr(stderr.fd);
        if ((stdout.revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) == 0) return;

        var chunk: [4096]u8 = undefined;
        const n = posix.read(stdout.fd, &chunk) catch 0;
        if (n == 0) {
            if (child.stderr) |file| {
                switch (options.stderr_at_eof) {
                    .single_read => _ = self.drainStderr(file.handle),
                    .poll_available => self.drainStderrAvailable(file.handle),
                }
            }
            return error.ServerExited;
        }
        if (self.stdout_buf.items.len + n > max_rpc_line_bytes) return error.InvalidResponse;
        try self.stdout_buf.appendSlice(allocator, chunk[0..n]);
    }

    pub fn hasBufferedLine(self: *const Transport) bool {
        return self.lineEnd() != null;
    }

    pub fn popLine(self: *Transport, allocator: Allocator) error{OutOfMemory}!?[]u8 {
        const nl = self.lineEnd() orelse return null;
        const line = try allocator.dupe(u8, self.stdout_buf.items[0..nl]);
        const rest = self.stdout_buf.items[nl + 1 ..];
        std.mem.copyForwards(u8, self.stdout_buf.items[0..rest.len], rest);
        self.stdout_buf.shrinkRetainingCapacity(rest.len);
        return line;
    }

    pub fn stderrTail(self: *const Transport) []const u8 {
        return std.mem.trim(u8, self.stderr_ring[0..self.stderr_len], " \t\r\n");
    }

    fn lineEnd(self: *const Transport) ?usize {
        return std.mem.indexOfScalar(u8, self.stdout_buf.items, '\n');
    }

    fn drainStderrAvailable(self: *Transport, fd: posix.fd_t) void {
        var fds = [_]posix.pollfd{readPollFd(fd)};
        var timeout_ms: i32 = 20;
        for (0..8) |_| {
            if ((posix.poll(&fds, timeout_ms) catch 0) == 0 or (fds[0].revents & posix.POLL.IN) == 0) break;
            if (self.drainStderr(fd) == 0) break;
            timeout_ms = 0;
        }
    }

    fn drainStderr(self: *Transport, fd: posix.fd_t) usize {
        var chunk: [1024]u8 = undefined;
        const n = posix.read(fd, &chunk) catch return 0;
        if (n == 0) return 0;

        if (self.stderr_len + n > stderr_ring_capacity) {
            const drop = self.stderr_len + n - stderr_ring_capacity;
            const keep = self.stderr_len - drop;
            std.mem.copyForwards(u8, self.stderr_ring[0..keep], self.stderr_ring[drop..self.stderr_len]);
            self.stderr_len = keep;
        }
        @memcpy(self.stderr_ring[self.stderr_len .. self.stderr_len + n], chunk[0..n]);
        self.stderr_len += n;
        return n;
    }
};

fn readPollFd(fd: posix.fd_t) posix.pollfd {
    return .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
}

test "stdout EOF captures stderr using the selected drain policy" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const prefix: [3072]u8 = @splat('a');
    const diagnostics = prefix ++ "final diagnostic\n";

    for ([_]PollOptions{
        .{ .timeout_ms = 0, .stderr_at_eof = .single_read },
        .{ .timeout_ms = 0, .stderr_at_eof = .poll_available },
    }) |options| {
        var stdout_fds: [2]posix.fd_t = undefined;
        try std.testing.expectEqual(0, std.c.pipe(&stdout_fds));
        defer _ = std.c.close(stdout_fds[0]);
        _ = std.c.close(stdout_fds[1]);

        var stderr_fds: [2]posix.fd_t = undefined;
        try std.testing.expectEqual(0, std.c.pipe(&stderr_fds));
        defer _ = std.c.close(stderr_fds[0]);
        {
            defer _ = std.c.close(stderr_fds[1]);
            const writer: Io.File = .{ .handle = stderr_fds[1], .flags = .{ .nonblocking = false } };
            try writer.writeStreamingAll(io, diagnostics);
        }

        var transport: Transport = .{ .child = .{
            .id = null,
            .thread_handle = {},
            .stdin = null,
            .stdout = .{ .handle = stdout_fds[0], .flags = .{ .nonblocking = false } },
            .stderr = .{ .handle = stderr_fds[0], .flags = .{ .nonblocking = false } },
            .request_resource_usage_statistics = false,
        } };
        defer transport.stdout_buf.deinit(allocator);

        try std.testing.expectError(error.ServerExited, transport.pollOnce(allocator, options));
        const expected = switch (options.stderr_at_eof) {
            .single_read => prefix[0..2048],
            .poll_available => diagnostics[0 .. diagnostics.len - 1],
        };
        try std.testing.expectEqualStrings(expected, transport.stderrTail());
    }
}
