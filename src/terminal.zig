const std = @import("std");
const app_mod = @import("app.zig");

const Window = app_mod.Window;

const key = struct {
    const ctrl_c: u8 = 3;
    const backspace_bs: u8 = 8;
    const escape: u8 = 27;
    const first_printable: u8 = 32;
    const last_printable: u8 = 126;
    const backspace_del: u8 = 127;
    const csi_final_min: u8 = 0x40;
    const csi_final_max: u8 = 0x7E;
};

const escape_followup_timeout_ms: i32 = 25;
const csi_byte_timeout_ms: i32 = 10;
const max_csi_bytes: usize = 32;

pub const Event = union(enum) {
    resized: Window,
    char: u8,
    backspace,
    submit,
    quit,
    ignored,
};

pub const Terminal = struct {
    stdin_fd: std.posix.fd_t,
    saved_termios: ?std.posix.termios,
    resize_watcher: ResizeWatcher,
    last_window: Window,

    pub fn init() !Terminal {
        const stdin_fd = std.posix.STDIN_FILENO;
        const saved_termios = try enterRawModeIfTty(stdin_fd);
        return .{
            .stdin_fd = stdin_fd,
            .saved_termios = saved_termios,
            .resize_watcher = ResizeWatcher.init(),
            .last_window = detectWindow(),
        };
    }

    pub fn deinit(self: *Terminal) void {
        self.resize_watcher.deinit();
        if (self.saved_termios) |original| {
            std.posix.tcsetattr(self.stdin_fd, .FLUSH, original) catch {};
            self.saved_termios = null;
        }
    }

    pub fn windowSize(self: *const Terminal) Window {
        return self.last_window;
    }

    pub fn nextEvent(self: *Terminal) !?Event {
        var poll_fds: [2]std.posix.pollfd = undefined;
        poll_fds[0] = .{
            .fd = self.stdin_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        };
        const fd_count: usize = if (self.resize_watcher.read_fd >= 0) blk: {
            poll_fds[1] = .{
                .fd = self.resize_watcher.read_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            break :blk 2;
        } else 1;

        _ = try std.posix.poll(poll_fds[0..fd_count], -1);

        if (fd_count == 2 and (poll_fds[1].revents & std.posix.POLL.IN) != 0) {
            self.resize_watcher.drain();
            self.last_window = detectWindow();
            return .{ .resized = self.last_window };
        }

        const stdin_events = poll_fds[0].revents;
        const stdin_ready = (stdin_events & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0;
        if (!stdin_ready) return .ignored;

        const current_window = detectWindow();
        if (!current_window.eql(self.last_window)) {
            self.last_window = current_window;
            return .{ .resized = current_window };
        }

        return try self.readInputEvent();
    }

    fn readInputEvent(self: *Terminal) !?Event {
        var byte: [1]u8 = undefined;
        const bytes_read = try std.posix.read(self.stdin_fd, &byte);
        if (bytes_read == 0) return null;

        return switch (byte[0]) {
            key.ctrl_c => .quit,
            key.escape => if (consumeEscapeSequence(self.stdin_fd)) .ignored else .quit,
            '\r', '\n' => .submit,
            key.backspace_del, key.backspace_bs => .backspace,
            key.first_printable...key.last_printable => .{ .char = byte[0] },
            else => .ignored,
        };
    }
};

pub fn detectWindow() Window {
    const raw = queryWindowSize(std.posix.STDOUT_FILENO) orelse
        queryWindowSize(std.posix.STDIN_FILENO) orelse
        Window{};
    return raw.constrain();
}

fn queryWindowSize(fd: std.posix.fd_t) ?Window {
    var size: std.posix.winsize = undefined;
    if (std.c.ioctl(fd, std.posix.T.IOCGWINSZ, &size) != 0) return null;
    if (size.row == 0 or size.col == 0) return null;
    return .{
        .rows = size.row,
        .cols = size.col,
    };
}

fn enterRawModeIfTty(fd: std.posix.fd_t) !?std.posix.termios {
    if (std.c.isatty(fd) == 0) return null;

    const original = std.posix.tcgetattr(fd) catch |err| switch (err) {
        error.NotATerminal => return null,
        else => return err,
    };

    var raw = original;
    raw.iflag.IXON = false;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;
    try std.posix.tcsetattr(fd, .FLUSH, raw);

    return original;
}

fn consumeEscapeSequence(stdin_fd: std.posix.fd_t) bool {
    const lead = readByteWithTimeout(stdin_fd, escape_followup_timeout_ms) orelse return false;

    if (lead == '[') {
        for (0..max_csi_bytes) |_| {
            const byte = readByteWithTimeout(stdin_fd, csi_byte_timeout_ms) orelse break;
            if (byte >= key.csi_final_min and byte <= key.csi_final_max) break;
        }
    } else if (lead == 'O') {
        _ = readByteWithTimeout(stdin_fd, csi_byte_timeout_ms);
    }

    return true;
}

fn readByteWithTimeout(fd: std.posix.fd_t, timeout_ms: i32) ?u8 {
    var poll_fds = [1]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};

    const ready = std.posix.poll(&poll_fds, timeout_ms) catch return null;
    if (ready == 0 or (poll_fds[0].revents & std.posix.POLL.IN) == 0) return null;

    var byte: [1]u8 = undefined;
    const bytes_read = std.posix.read(fd, &byte) catch return null;
    if (bytes_read == 0) return null;
    return byte[0];
}

var sigwinch_write_fd = std.atomic.Value(std.posix.fd_t).init(-1);

fn handleSigwinch(_: std.posix.SIG) callconv(.c) void {
    const fd = sigwinch_write_fd.load(.monotonic);
    if (fd >= 0) {
        const marker = [1]u8{'w'};
        _ = std.c.write(fd, &marker, 1);
    }
}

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

const ResizeWatcher = struct {
    read_fd: std.posix.fd_t = -1,
    write_fd: std.posix.fd_t = -1,
    previous_action: std.posix.Sigaction = undefined,
    installed: bool = false,

    fn init() ResizeWatcher {
        var pipe_fds: [2]std.posix.fd_t = undefined;
        if (std.c.pipe(&pipe_fds) != 0) return .{};

        setNonBlockingAndCloexec(pipe_fds[0]);
        setNonBlockingAndCloexec(pipe_fds[1]);
        sigwinch_write_fd.store(pipe_fds[1], .release);

        var watcher = ResizeWatcher{
            .read_fd = pipe_fds[0],
            .write_fd = pipe_fds[1],
            .installed = true,
        };
        const action = std.posix.Sigaction{
            .handler = .{ .handler = handleSigwinch },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.WINCH, &action, &watcher.previous_action);
        return watcher;
    }

    fn deinit(self: *ResizeWatcher) void {
        if (self.installed) {
            std.posix.sigaction(std.posix.SIG.WINCH, &self.previous_action, null);
            sigwinch_write_fd.store(-1, .release);
            self.installed = false;
        }
        if (self.read_fd >= 0) {
            _ = std.c.close(self.read_fd);
            self.read_fd = -1;
        }
        if (self.write_fd >= 0) {
            _ = std.c.close(self.write_fd);
            self.write_fd = -1;
        }
    }

    fn drain(self: *ResizeWatcher) void {
        if (self.read_fd < 0) return;
        var discard: [64]u8 = undefined;
        while (std.c.read(self.read_fd, &discard, discard.len) > 0) {}
    }
};
