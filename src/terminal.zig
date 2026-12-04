const std = @import("std");
const app_mod = @import("app.zig");
const wake_pipe_mod = @import("wake_pipe.zig");

const WakePipe = wake_pipe_mod.WakePipe;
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
    wake,
    tick,
    char: u8,
    backspace,
    submit,
    quit,
    ignored,
};

const PollSet = struct {
    fds: [3]std.posix.pollfd = undefined,
    len: usize = 0,

    fn add(self: *PollSet, fd: ?std.posix.fd_t) ?usize {
        const valid_fd = fd orelse return null;
        if (valid_fd < 0) return null;
        const index = self.len;
        self.fds[index] = .{
            .fd = valid_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        };
        self.len += 1;
        return index;
    }

    fn wait(self: *PollSet, timeout_ms: i32) !usize {
        return std.posix.poll(self.fds[0..self.len], timeout_ms);
    }

    fn isReadable(self: *const PollSet, slot: ?usize) bool {
        const index = slot orelse return false;
        return (self.fds[index].revents & std.posix.POLL.IN) != 0;
    }

    fn hasActivity(self: *const PollSet, index: usize) bool {
        const mask = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;
        return (self.fds[index].revents & mask) != 0;
    }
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

    pub fn nextEvent(self: *Terminal, wake_fd: ?std.posix.fd_t, timeout_ms: i32) !?Event {
        var poll_set = PollSet{};
        const stdin_slot = poll_set.add(self.stdin_fd).?;
        const resize_slot = poll_set.add(self.resize_watcher.readFd());
        const wake_slot = poll_set.add(wake_fd);

        if (try poll_set.wait(timeout_ms) == 0) return .tick;

        if (poll_set.isReadable(resize_slot)) {
            self.resize_watcher.drain();
            self.last_window = detectWindow();
            return .{ .resized = self.last_window };
        }

        if (poll_set.isReadable(wake_slot)) return .wake;
        if (!poll_set.hasActivity(stdin_slot)) return .ignored;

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
    WakePipe.notifyFd(sigwinch_write_fd.load(.monotonic));
}

const ResizeWatcher = struct {
    pipe: WakePipe = .{},
    previous_action: std.posix.Sigaction = undefined,
    installed: bool = false,

    fn init() ResizeWatcher {
        const pipe = WakePipe.init();
        if (pipe.readFd() == null) return .{};

        sigwinch_write_fd.store(pipe.write_fd, .release);

        var watcher = ResizeWatcher{
            .pipe = pipe,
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
        self.pipe.deinit();
    }

    fn readFd(self: *const ResizeWatcher) ?std.posix.fd_t {
        return self.pipe.readFd();
    }

    fn drain(self: *const ResizeWatcher) void {
        self.pipe.drain();
    }
};
