const std = @import("std");

pub const WakePipe = struct {
    read_fd: std.posix.fd_t = -1,
    write_fd: std.posix.fd_t = -1,

    pub fn init() WakePipe {
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return .{};

        setNonBlockingAndCloexec(fds[0]);
        setNonBlockingAndCloexec(fds[1]);
        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
        };
    }

    pub fn deinit(self: *WakePipe) void {
        if (self.read_fd >= 0) {
            _ = std.c.close(self.read_fd);
            self.read_fd = -1;
        }
        if (self.write_fd >= 0) {
            _ = std.c.close(self.write_fd);
            self.write_fd = -1;
        }
    }

    pub fn readFd(self: *const WakePipe) ?std.posix.fd_t {
        if (self.read_fd < 0) return null;
        return self.read_fd;
    }

    pub fn notify(self: *const WakePipe) void {
        notifyFd(self.write_fd);
    }

    pub fn notifyFd(fd: std.posix.fd_t) void {
        if (fd < 0) return;
        const marker = [1]u8{'w'};
        _ = std.c.write(fd, &marker, 1);
    }

    pub fn drain(self: *const WakePipe) void {
        if (self.read_fd < 0) return;
        var discard: [64]u8 = undefined;
        while (std.c.read(self.read_fd, &discard, discard.len) > 0) {}
    }
};

fn setNonBlockingAndCloexec(fd: std.posix.fd_t) void {
    const status_flags = std.c.fcntl(fd, std.posix.F.GETFL);
    if (status_flags >= 0) {
        const nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
        _ = std.c.fcntl(fd, std.posix.F.SETFL, status_flags | nonblock);
    }
    const fd_flags = std.c.fcntl(fd, std.posix.F.GETFD);
    if (fd_flags >= 0) {
        _ = std.c.fcntl(fd, std.posix.F.SETFD, fd_flags | @as(c_int, std.posix.FD_CLOEXEC));
    }
}

test "wake pipe becomes readable on notify and clears on drain" {
    var pipe = WakePipe.init();
    defer pipe.deinit();

    const fd = pipe.readFd() orelse return error.TestUnexpectedResult;
    var poll_fds = [1]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};

    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&poll_fds, 0));

    pipe.notify();
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&poll_fds, 0));

    pipe.drain();
    poll_fds[0].revents = 0;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&poll_fds, 0));
}
