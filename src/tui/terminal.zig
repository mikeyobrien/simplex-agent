const std = @import("std");
const app_mod = @import("app.zig");
const wake_pipe_mod = @import("wake_pipe.zig");

const WakePipe = wake_pipe_mod.WakePipe;
const Window = app_mod.Window;

const key = struct {
    const ctrl_a: u8 = 1;
    const ctrl_b: u8 = 2;
    const ctrl_c: u8 = 3;
    const ctrl_d: u8 = 4;
    const ctrl_e: u8 = 5;
    const ctrl_g: u8 = 7;
    const ctrl_n: u8 = 14;
    const ctrl_o: u8 = 15;
    const ctrl_p: u8 = 16;
    const ctrl_t: u8 = 20;
    const ctrl_u: u8 = 21;
    const ctrl_w: u8 = 23;
    const ctrl_z: u8 = 26;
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
const max_csi_bytes: usize = 48;
const input_buffer_capacity: usize = 4096;

pub const MouseKind = enum {
    press,
    drag,
    release,
};

pub const MouseEvent = struct {
    kind: MouseKind,
    row: usize,
    col: usize,
};

pub const ScrollDirection = enum {
    up_line,
    down_line,
    up_wheel,
    down_wheel,
    up_page,
    down_page,
    top,
    bottom,
};

pub const Event = union(enum) {
    resized: Window,
    wake,
    tick,
    mouse: MouseEvent,
    wheel: struct { direction: ScrollDirection, row: usize, col: usize },
    scroll: ScrollDirection,
    char: u8,
    repeated_work_key: u8,
    backspace,
    delete_forward,
    delete_word,
    delete_word_backward,
    kill_line,
    cursor_up,
    cursor_down,
    cursor_left,
    cursor_right,
    cursor_home,
    cursor_end,
    submit,
    tab,
    toggle_tools,
    open_editor,
    deepen_prompt,
    undo_deepen,
    open_work_list,
    toggle_work_rail,
    focus_answer,
    focus_in,
    focus_out,
    focus_next_link,
    focus_prev_link,
    paste_start,
    paste_end,
    paste_clipboard,
    escape,
    ctrl_c,
    ignored,
};

const PollSet = struct {
    fds: [8]std.posix.pollfd = undefined,
    len: usize = 0,

    fn add(self: *PollSet, fd: ?std.posix.fd_t) ?usize {
        return self.addWithEvents(fd, std.posix.POLL.IN);
    }

    fn addWithEvents(self: *PollSet, fd: ?std.posix.fd_t, events: i16) ?usize {
        const valid_fd = fd orelse return null;
        if (valid_fd < 0 or self.len >= self.fds.len) return null;
        const index = self.len;
        self.fds[index] = .{
            .fd = valid_fd,
            .events = events,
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
        const mask = std.posix.POLL.IN | std.posix.POLL.OUT | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;
        return (self.fds[index].revents & mask) != 0;
    }

    fn hasOptionalActivity(self: *const PollSet, slot: ?usize) bool {
        const index = slot orelse return false;
        return self.hasActivity(index);
    }
};

const InputBuffer = struct {
    data: [input_buffer_capacity]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn len(self: *const InputBuffer) usize {
        return self.end - self.start;
    }

    fn isEmpty(self: *const InputBuffer) bool {
        return self.start == self.end;
    }

    fn popByte(self: *InputBuffer) ?u8 {
        if (self.isEmpty()) return null;
        const byte = self.data[self.start];
        self.start += 1;
        if (self.start == self.end) {
            self.start = 0;
            self.end = 0;
        }
        return byte;
    }

    fn compact(self: *InputBuffer) void {
        if (self.start == 0) return;
        const remaining = self.len();
        if (remaining > 0) {
            std.mem.copyForwards(u8, self.data[0..remaining], self.data[self.start..self.end]);
        }
        self.start = 0;
        self.end = remaining;
    }

    fn fillFromFd(self: *InputBuffer, fd: std.posix.fd_t) !usize {
        self.compact();
        if (self.end == self.data.len) return 0;
        const bytes_read = try std.posix.read(fd, self.data[self.end..]);
        self.end += bytes_read;
        return bytes_read;
    }

    fn nextByteWithTimeout(self: *InputBuffer, fd: std.posix.fd_t, timeout_ms: i32) ?u8 {
        if (self.popByte()) |byte| return byte;

        var poll_fds = [1]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&poll_fds, timeout_ms) catch return null;
        if (ready == 0 or (poll_fds[0].revents & std.posix.POLL.IN) == 0) return null;

        const filled = self.fillFromFd(fd) catch return null;
        if (filled == 0) return null;
        return self.popByte();
    }
};

pub const max_paste_bytes: usize = 256 * 1024;
const max_paste_idle_ticks: u8 = 4;

pub const CsiBuf = struct {
    params: [max_csi_bytes]u8 = undefined,
    len: usize = 0,

    fn append(self: *CsiBuf, byte: u8) void {
        if (self.len < self.params.len) {
            self.params[self.len] = byte;
            self.len += 1;
        }
    }

    fn slice(self: *const CsiBuf) []const u8 {
        return self.params[0..self.len];
    }
};

pub const PasteState = struct {
    saw_cr: bool = false,
    bytes_received: usize = 0,
    idle_ticks: u8 = 0,
};

pub const ParserState = union(enum) {
    ground,
    paste: PasteState,
    paste_csi: struct {
        paste: PasteState,
        csi: CsiBuf = .{},
    },

    pub fn isPasting(self: ParserState) bool {
        return self != .ground;
    }
};

pub const Terminal = struct {
    stdin_fd: std.posix.fd_t,
    saved_termios: ?std.posix.termios,
    resize_watcher: ResizeWatcher,
    last_window: Window,
    input: InputBuffer = .{},
    parser_state: ParserState = .ground,
    pending_event: ?Event = null,

    pub fn isInPaste(self: *const Terminal) bool {
        return self.parser_state.isPasting();
    }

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

    pub fn suspendRawMode(self: *Terminal) void {
        if (self.saved_termios) |original| {
            std.posix.tcsetattr(self.stdin_fd, .FLUSH, original) catch {};
        }
    }

    pub fn resumeRawMode(self: *Terminal) void {
        if (self.saved_termios) |original| {
            applyRawMode(self.stdin_fd, original) catch {};
        }
        self.input.start = 0;
        self.input.end = 0;
        self.parser_state = .ground;
        self.pending_event = null;
        self.resize_watcher.drain();
        self.last_window = detectWindow();
    }

    pub fn windowSize(self: *const Terminal) Window {
        return self.last_window;
    }

    pub fn initTestBuffered(bytes: []const u8) Terminal {
        var term = Terminal{
            .stdin_fd = -1,
            .saved_termios = null,
            .resize_watcher = .{},
            .last_window = .{},
        };
        const len = @min(bytes.len, term.input.data.len);
        @memcpy(term.input.data[0..len], bytes[0..len]);
        term.input.end = len;
        return term;
    }

    pub fn feedTestBytes(self: *Terminal, bytes: []const u8) void {
        self.input.compact();
        const avail = self.input.data.len - self.input.end;
        const len = @min(bytes.len, avail);
        @memcpy(self.input.data[self.input.end .. self.input.end + len], bytes[0..len]);
        self.input.end += len;
    }

    pub fn tryNextBufferedEvent(self: *Terminal) ?Event {
        if (self.pending_event) |ev| {
            self.pending_event = null;
            return ev;
        }
        if (self.input.isEmpty()) return null;
        return self.decodeBufferedEvent();
    }

    pub fn nextEvent(self: *Terminal, wake_fd: ?std.posix.fd_t, timeout_ms: i32) !?Event {
        return self.nextEventWithExtraWake(wake_fd, null, timeout_ms);
    }

    pub fn nextEventWithExtraWake(
        self: *Terminal,
        wake_fd: ?std.posix.fd_t,
        extra_wake_fd: ?std.posix.fd_t,
        timeout_ms: i32,
    ) !?Event {
        const extra = [_]?std.posix.fd_t{extra_wake_fd};
        return self.nextEventWithWakes(wake_fd, false, &extra, timeout_ms);
    }

    pub fn nextEventWithWakes(
        self: *Terminal,
        wake_fd: ?std.posix.fd_t,
        wake_wants_write: bool,
        extra_wake_fds: []const ?std.posix.fd_t,
        timeout_ms: i32,
    ) !?Event {
        if (self.pending_event) |ev| {
            self.pending_event = null;
            return ev;
        }
        if (!self.input.isEmpty()) {
            return self.decodeBufferedEvent();
        }

        var poll_set = PollSet{};
        const stdin_slot = poll_set.add(self.stdin_fd).?;
        const resize_slot = poll_set.add(self.resize_watcher.readFd());
        const wake_events: i16 = if (wake_wants_write) (std.posix.POLL.IN | std.posix.POLL.OUT) else std.posix.POLL.IN;
        const wake_slot = poll_set.addWithEvents(wake_fd, wake_events);
        var extra_slots: [4]?usize = .{ null, null, null, null };
        for (extra_wake_fds[0..@min(extra_wake_fds.len, extra_slots.len)], 0..) |fd, i| {
            extra_slots[i] = poll_set.add(fd);
        }

        if (try poll_set.wait(timeout_ms) == 0) {
            if (self.onPasteIdleTick()) |ev| return ev;
            return .tick;
        }

        if (poll_set.isReadable(resize_slot)) {
            self.resize_watcher.drain();
            self.last_window = detectWindow();
            return .{ .resized = self.last_window };
        }

        if (poll_set.hasActivity(stdin_slot)) {
            const filled = try self.input.fillFromFd(self.stdin_fd);
            if (filled == 0) return null;
            return self.decodeBufferedEvent();
        }

        if (poll_set.hasOptionalActivity(wake_slot)) return .wake;
        for (extra_slots) |slot| {
            if (poll_set.hasOptionalActivity(slot)) return .wake;
        }
        return .ignored;
    }

    fn onPasteIdleTick(self: *Terminal) ?Event {
        switch (self.parser_state) {
            .ground => return null,
            .paste => |*p| {
                p.idle_ticks +|= 1;
                if (p.idle_ticks >= max_paste_idle_ticks) {
                    self.parser_state = .ground;
                    return .paste_end;
                }
                return null;
            },
            .paste_csi => |*pc| {
                pc.paste.idle_ticks +|= 1;
                if (pc.paste.idle_ticks >= max_paste_idle_ticks) {
                    self.parser_state = .ground;
                    return .paste_end;
                }
                return null;
            },
        }
    }

    fn abortPasteWithFollowup(self: *Terminal, followup: ?Event) Event {
        self.parser_state = .ground;
        if (followup) |ev| self.pending_event = ev;
        return .paste_end;
    }

    fn finishPasteCsi(self: *Terminal, paste: PasteState, params: []const u8, final_byte: u8) Event {
        if (final_byte == '~' and std.mem.eql(u8, params, "201")) {
            return self.abortPasteWithFollowup(null);
        }
        if (params.len == 0 and final_byte == 'O') {
            return self.abortPasteWithFollowup(.focus_out);
        }
        if (params.len == 0 and final_byte == 'I') {
            return self.abortPasteWithFollowup(.focus_in);
        }
        self.parser_state = .{ .paste = paste };
        return .ignored;
    }

    fn consumePasteCsi(self: *Terminal, paste: PasteState, initial_csi: CsiBuf) Event {
        var csi = initial_csi;
        while (csi.len < max_csi_bytes) {
            const next = self.input.nextByteWithTimeout(self.stdin_fd, csi_byte_timeout_ms) orelse {
                self.parser_state = .{ .paste_csi = .{ .paste = paste, .csi = csi } };
                return .ignored;
            };
            if (next >= key.csi_final_min and next <= key.csi_final_max) {
                return self.finishPasteCsi(paste, csi.slice(), next);
            }
            if (next == key.escape) {
                return self.abortPasteWithFollowup(.escape);
            }
            if (next == key.ctrl_c and self.input.isEmpty()) {
                return self.abortPasteWithFollowup(.ctrl_c);
            }
            csi.append(next);
        }
        self.parser_state = .{ .paste = paste };
        return .ignored;
    }

    fn decodeBufferedEvent(self: *Terminal) Event {
        if (self.pending_event) |ev| {
            self.pending_event = null;
            return ev;
        }
        const byte = self.input.popByte() orelse return .ignored;

        switch (self.parser_state) {
            .paste_csi => |pc| {
                var paste = pc.paste;
                paste.idle_ticks = 0;
                if (byte >= key.csi_final_min and byte <= key.csi_final_max) {
                    return self.finishPasteCsi(paste, pc.csi.slice(), byte);
                }
                if (byte == key.escape) {
                    return self.abortPasteWithFollowup(.escape);
                }
                if (byte == key.ctrl_c and self.input.isEmpty()) {
                    return self.abortPasteWithFollowup(.ctrl_c);
                }
                var csi = pc.csi;
                csi.append(byte);
                return self.consumePasteCsi(paste, csi);
            },
            .paste => |*paste| {
                paste.idle_ticks = 0;
                if (byte == key.escape) {
                    paste.saw_cr = false;
                    const lead = self.input.nextByteWithTimeout(self.stdin_fd, csi_byte_timeout_ms) orelse {
                        return self.abortPasteWithFollowup(.escape);
                    };
                    if (lead == '[') {
                        return self.consumePasteCsi(paste.*, .{});
                    }
                    if (lead == key.escape) {
                        return self.abortPasteWithFollowup(.escape);
                    }
                    return .ignored;
                }
                if (byte == key.ctrl_c and self.input.isEmpty()) {
                    return self.abortPasteWithFollowup(.ctrl_c);
                }
                if (byte == '\r') {
                    paste.saw_cr = true;
                    return self.emitPasteByte(paste, '\n');
                }
                if (byte == '\n') {
                    if (paste.saw_cr) {
                        paste.saw_cr = false;
                        return .ignored;
                    }
                    return self.emitPasteByte(paste, '\n');
                }
                paste.saw_cr = false;
                if (byte == '\t' or (byte >= key.first_printable and byte <= key.last_printable) or byte >= 0x80) {
                    return self.emitPasteByte(paste, byte);
                }
                return .ignored;
            },
            .ground => {},
        }

        return switch (byte) {
            key.ctrl_a => .cursor_home,
            key.ctrl_b => .toggle_work_rail,
            key.ctrl_c => .ctrl_c,
            key.ctrl_d => .deepen_prompt,
            key.ctrl_e => .cursor_end,
            key.ctrl_g => .open_editor,
            key.ctrl_n => .cursor_down,
            key.ctrl_o => .toggle_tools,
            key.ctrl_p => .cursor_up,
            key.ctrl_t => .open_work_list,
            key.ctrl_u => .kill_line,
            0x16 => .paste_clipboard,
            key.ctrl_w => .delete_word,
            key.ctrl_z => .undo_deepen,
            key.escape => decodeEscapeEvent(&self.input, self.stdin_fd, &self.parser_state),
            '\r' => .submit,
            '\n' => if (self.saved_termios != null) .{ .char = '\n' } else .submit,
            '\t' => .tab,
            key.backspace_del, key.backspace_bs => .backspace,
            key.first_printable...key.last_printable, 0x80...0xFF => .{ .char = byte },
            else => .ignored,
        };
    }

    fn emitPasteByte(self: *Terminal, paste: *PasteState, ch: u8) Event {
        paste.bytes_received += 1;
        if (paste.bytes_received >= max_paste_bytes) {
            self.parser_state = .ground;
            self.pending_event = .paste_end;
        }
        return .{ .char = ch };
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

    try applyRawMode(fd, original);
    return original;
}

fn applyRawMode(fd: std.posix.fd_t, original: std.posix.termios) !void {
    var raw = original;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;
    try std.posix.tcsetattr(fd, .FLUSH, raw);
}

fn decodeEscapeEvent(input: *InputBuffer, stdin_fd: std.posix.fd_t, parser_state: *ParserState) Event {
    const lead = input.nextByteWithTimeout(stdin_fd, escape_followup_timeout_ms) orelse return .escape;

    if (lead == '\r' or lead == '\n') return .{ .char = '\n' };
    if (lead == key.backspace_del or lead == key.backspace_bs) return .delete_word_backward;
    if (lead == '<') return .{ .scroll = .top };
    if (lead == '>') return .{ .scroll = .bottom };
    if (lead == 'a' or lead == 'A') return .focus_answer;
    if (lead == 'n' or lead == 'N') return .focus_next_link;
    if (lead == 'p' or lead == 'P') return .focus_prev_link;

    if (lead == '[') {
        var params: [max_csi_bytes]u8 = undefined;
        var param_len: usize = 0;
        var final_byte: u8 = 0;

        for (0..max_csi_bytes) |_| {
            const byte = input.nextByteWithTimeout(stdin_fd, csi_byte_timeout_ms) orelse break;
            if (byte >= key.csi_final_min and byte <= key.csi_final_max) {
                final_byte = byte;
                break;
            }
            if (param_len < params.len) {
                params[param_len] = byte;
                param_len += 1;
            }
        }

        if (final_byte == '~') {
            if (std.mem.eql(u8, params[0..param_len], "200")) {
                parser_state.* = .{ .paste = .{} };
                return .paste_start;
            }
            if (std.mem.eql(u8, params[0..param_len], "201")) {
                parser_state.* = .ground;
                return .paste_end;
            }
        }

        if (parseCsiEvent(params[0..param_len], final_byte)) |event| {
            return event;
        }
    } else if (lead == 'O') {
        const byte = input.nextByteWithTimeout(stdin_fd, csi_byte_timeout_ms) orelse return .ignored;
        return switch (byte) {
            'A' => .cursor_up,
            'B' => .cursor_down,
            'C' => .cursor_right,
            'D' => .cursor_left,
            'H' => .{ .scroll = .top },
            'F' => .{ .scroll = .bottom },
            else => .ignored,
        };
    }

    return .ignored;
}

pub fn parseCsiEvent(params: []const u8, final_byte: u8) ?Event {
    if (params.len == 0) {
        return switch (final_byte) {
            'I' => .focus_in,
            'O' => .focus_out,
            'A' => .cursor_up,
            'B' => .cursor_down,
            'C' => .cursor_right,
            'D' => .cursor_left,
            'H' => .{ .scroll = .top },
            'F' => .{ .scroll = .bottom },
            else => null,
        };
    }

    if (final_byte == 'A' or final_byte == 'B' or final_byte == 'C' or final_byte == 'D' or final_byte == 'H' or final_byte == 'F') {
        if (parseModifiedNavEvent(params, final_byte)) |event| return event;
    }

    if (final_byte == '~') {
        if (std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7")) return .{ .scroll = .top };
        if (std.mem.eql(u8, params, "3")) return .delete_forward;
        if (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8")) return .{ .scroll = .bottom };
        if (std.mem.eql(u8, params, "5")) return .{ .scroll = .up_page };
        if (std.mem.eql(u8, params, "6")) return .{ .scroll = .down_page };
        if (std.mem.eql(u8, params, "27;2;13") or std.mem.eql(u8, params, "27;3;13")) return .{ .char = '\n' };
        if (std.mem.eql(u8, params, "27;3;97") or std.mem.eql(u8, params, "27;3;65")) return .focus_answer;
        if (std.mem.eql(u8, params, "27;5;97") or std.mem.eql(u8, params, "27;5;65")) return .cursor_home;
        if (std.mem.eql(u8, params, "27;5;98") or std.mem.eql(u8, params, "27;5;66")) return .toggle_work_rail;
        if (std.mem.eql(u8, params, "27;5;99") or std.mem.eql(u8, params, "27;5;67")) return .ctrl_c;
        if (std.mem.eql(u8, params, "27;5;100") or std.mem.eql(u8, params, "27;5;68")) return .deepen_prompt;
        if (std.mem.eql(u8, params, "27;5;101") or std.mem.eql(u8, params, "27;5;69")) return .cursor_end;
        if (std.mem.eql(u8, params, "27;5;103") or std.mem.eql(u8, params, "27;5;71")) return .open_editor;
        if (std.mem.eql(u8, params, "27;5;111") or std.mem.eql(u8, params, "27;5;79")) return .toggle_tools;
        if (std.mem.eql(u8, params, "27;5;116") or std.mem.eql(u8, params, "27;5;84")) return .open_work_list;
        if (std.mem.eql(u8, params, "27;5;117") or std.mem.eql(u8, params, "27;5;85")) return .kill_line;
        if (std.mem.eql(u8, params, "27;5;118") or std.mem.eql(u8, params, "27;5;86")) return .paste_clipboard;
        if (std.mem.eql(u8, params, "27;5;119") or std.mem.eql(u8, params, "27;5;87")) return .delete_word;
        if (std.mem.eql(u8, params, "27;5;122") or std.mem.eql(u8, params, "27;5;90")) return .undo_deepen;
        if (std.mem.eql(u8, params, "27;3;127") or std.mem.eql(u8, params, "27;3;8")) return .delete_word_backward;
        return null;
    }

    if (final_byte == 't') {
        if (parseInBandResizeEvent(params)) |window| return .{ .resized = window };
    }

    if (final_byte == 'u') {
        if (parseCsiUEvent(params)) |event| return event;
    }

    if (parseSgrPacket(params, final_byte)) |packet| {
        if (decodeSgrWheel(packet)) |direction| return .{ .wheel = .{ .direction = direction, .row = packet.row, .col = packet.col } };
        if (decodeSgrMouse(packet)) |mouse| return .{ .mouse = mouse };
    }

    return null;
}

fn parseModifiedNavEvent(params: []const u8, final_byte: u8) ?Event {
    var parts = std.mem.splitScalar(u8, params, ';');
    const first = parts.next() orelse return null;
    if (first.len > 0 and !std.mem.eql(u8, first, "1")) return null;
    const mod_field = parts.next() orelse return null;
    if (parts.next() != null) return null;

    var modifier: u32 = 1;
    if (std.mem.indexOfScalar(u8, mod_field, ':')) |colon| {
        modifier = std.fmt.parseInt(u32, mod_field[0..colon], 10) catch return null;
        const event_type = std.fmt.parseInt(u32, mod_field[colon + 1 ..], 10) catch return null;
        if (event_type == 3) return null;
    } else {
        modifier = std.fmt.parseInt(u32, mod_field, 10) catch return null;
    }

    const mods = modifier -| 1;
    if (mods == 0) {
        return switch (final_byte) {
            'A' => .cursor_up,
            'B' => .cursor_down,
            'C' => .cursor_right,
            'D' => .cursor_left,
            'H' => .{ .scroll = .top },
            'F' => .{ .scroll = .bottom },
            else => null,
        };
    }
    const has_alt_ctrl_or_super = (mods & 14) != 0;
    if (has_alt_ctrl_or_super) {
        return switch (final_byte) {
            'A' => .{ .scroll = .top },
            'B' => .{ .scroll = .bottom },
            else => null,
        };
    }
    return switch (final_byte) {
        'A' => .{ .scroll = .up_line },
        'B' => .{ .scroll = .down_line },
        else => null,
    };
}

fn parseInBandResizeEvent(params: []const u8) ?Window {
    var parts = std.mem.splitScalar(u8, params, ';');
    const tag = parts.next() orelse return null;
    if (!std.mem.eql(u8, tag, "48")) return null;
    const rows_field = parts.next() orelse return null;
    const cols_field = parts.next() orelse return null;
    const rows = std.fmt.parseInt(usize, rows_field, 10) catch return null;
    const cols = std.fmt.parseInt(usize, cols_field, 10) catch return null;
    if (rows == 0 or cols == 0) return null;
    return .{ .rows = rows, .cols = cols };
}

fn parseCsiUEvent(params: []const u8) ?Event {
    var parts = std.mem.splitScalar(u8, params, ';');
    const code_field = parts.next() orelse return null;
    const mod_field = parts.next();

    const code_end = std.mem.indexOfScalar(u8, code_field, ':') orelse code_field.len;
    const codepoint = std.fmt.parseInt(u32, code_field[0..code_end], 10) catch return null;

    var modifier: u32 = 1;
    var repeat = false;
    if (mod_field) |raw_mod| {
        if (std.mem.indexOfScalar(u8, raw_mod, ':')) |colon| {
            modifier = std.fmt.parseInt(u32, raw_mod[0..colon], 10) catch return null;
            const event_type = std.fmt.parseInt(u32, raw_mod[colon + 1 ..], 10) catch return null;
            if (event_type == 3) return null;
            repeat = event_type == 2;
        } else {
            modifier = std.fmt.parseInt(u32, raw_mod, 10) catch return null;
        }
    }
    const mods = modifier -| 1;
    const has_alt = (mods & 2) != 0;
    const has_ctrl = (mods & 4) != 0;
    const has_super = (mods & 8) != 0;
    if (mods == 0 and repeat and (codepoint == 'd' or codepoint == 'u')) return .{ .repeated_work_key = @intCast(codepoint) };

    if (has_alt and !has_ctrl and !has_super and (codepoint == 'a' or codepoint == 'A')) return if (repeat) null else .focus_answer;
    if (has_ctrl and (codepoint == 'a' or codepoint == 'A')) return .cursor_home;
    if (has_ctrl and (codepoint == 'b' or codepoint == 'B')) return if (repeat) null else .toggle_work_rail;
    if (has_ctrl and (codepoint == 'c' or codepoint == 'C')) return .ctrl_c;
    if (has_ctrl and (codepoint == 'd' or codepoint == 'D')) return if (repeat) null else .deepen_prompt;
    if (has_ctrl and (codepoint == 'e' or codepoint == 'E')) return .cursor_end;
    if (has_ctrl and (codepoint == 'g' or codepoint == 'G')) return .open_editor;
    if (has_ctrl and (codepoint == 'j' or codepoint == 'J')) return .{ .char = '\n' };
    if (has_ctrl and (codepoint == 'n' or codepoint == 'N')) return .cursor_down;
    if (has_ctrl and (codepoint == 'o' or codepoint == 'O')) return .toggle_tools;
    if (has_ctrl and (codepoint == 'p' or codepoint == 'P')) return .cursor_up;
    if (has_ctrl and (codepoint == 't' or codepoint == 'T')) return if (repeat) null else .open_work_list;
    if (has_ctrl and (codepoint == 'u' or codepoint == 'U')) return .kill_line;
    if (has_ctrl and (codepoint == 'w' or codepoint == 'W')) return .delete_word;
    if (has_alt and !has_ctrl and !has_super and (codepoint == key.backspace_del or codepoint == key.backspace_bs)) return .delete_word_backward;
    if ((has_super or has_ctrl) and (codepoint == 'v' or codepoint == 'V')) return .paste_clipboard;
    if ((has_super or has_ctrl) and (codepoint == 'z' or codepoint == 'Z')) return if (repeat) null else .undo_deepen;
    if (codepoint == 13 and (mods == 1 or mods == 2)) return .{ .char = '\n' };
    if (mods == 0) {
        return switch (codepoint) {
            27 => .escape,
            13 => .submit,
            9 => .tab,
            127, 8 => .backspace,
            key.first_printable...key.last_printable => .{ .char = @intCast(codepoint) },
            else => null,
        };
    }
    if (mods == 1 and codepoint >= key.first_printable and codepoint <= key.last_printable) {
        return .{ .char = @intCast(codepoint) };
    }
    return null;
}

const SgrPacket = struct {
    cb: u16,
    col: usize,
    row: usize,
    released: bool,

    fn isWheel(self: SgrPacket) bool {
        return (self.cb & 64) != 0;
    }

    fn button(self: SgrPacket) u16 {
        return self.cb & 0x03;
    }

    fn isMotion(self: SgrPacket) bool {
        return (self.cb & 32) != 0;
    }
};

fn parseSgrPacket(params: []const u8, final_byte: u8) ?SgrPacket {
    if (final_byte != 'M' and final_byte != 'm') return null;
    if (params.len < 6 or params[0] != '<') return null;

    var parts = std.mem.splitScalar(u8, params[1..], ';');
    const cb_text = parts.next() orelse return null;
    const cx_text = parts.next() orelse return null;
    const cy_text = parts.next() orelse return null;
    if (parts.next() != null) return null;

    const cb = std.fmt.parseInt(u16, cb_text, 10) catch return null;
    const cx = std.fmt.parseInt(usize, cx_text, 10) catch return null;
    const cy = std.fmt.parseInt(usize, cy_text, 10) catch return null;

    return .{
        .cb = cb,
        .col = cx -| 1,
        .row = cy -| 1,
        .released = final_byte == 'm',
    };
}

fn decodeSgrWheel(packet: SgrPacket) ?ScrollDirection {
    if (packet.released or !packet.isWheel()) return null;

    return switch (packet.button()) {
        0 => .up_wheel,
        1 => .down_wheel,
        else => null,
    };
}

fn decodeSgrMouse(packet: SgrPacket) ?MouseEvent {
    if (packet.isWheel() or packet.button() != 0) return null;

    const kind: MouseKind = if (packet.released)
        .release
    else if (packet.isMotion())
        .drag
    else
        .press;

    return .{
        .kind = kind,
        .row = packet.row,
        .col = packet.col,
    };
}

pub fn parseSgrWheel(params: []const u8, final_byte: u8) ?ScrollDirection {
    const packet = parseSgrPacket(params, final_byte) orelse return null;
    return decodeSgrWheel(packet);
}

pub fn parseSgrMouse(params: []const u8, final_byte: u8) ?MouseEvent {
    const packet = parseSgrPacket(params, final_byte) orelse return null;
    return decodeSgrMouse(packet);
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

test "parses SGR mouse press, drag, and release coordinates and ignores wheel or right-click" {
    const press = parseSgrMouse("<0;12;5", 'M') orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(MouseKind.press, press.kind);
    try std.testing.expectEqual(@as(usize, 4), press.row);
    try std.testing.expectEqual(@as(usize, 11), press.col);

    const drag = parseSgrMouse("<32;240;18", 'M') orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(MouseKind.drag, drag.kind);
    try std.testing.expectEqual(@as(usize, 17), drag.row);
    try std.testing.expectEqual(@as(usize, 239), drag.col);

    const release = parseSgrMouse("<0;25;6", 'm') orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(MouseKind.release, release.kind);
    try std.testing.expectEqual(@as(usize, 5), release.row);
    try std.testing.expectEqual(@as(usize, 24), release.col);

    try std.testing.expect(parseSgrMouse("<64;10;5", 'M') == null);
    try std.testing.expect(parseSgrMouse("<2;10;5", 'M') == null);
    try std.testing.expect(parseSgrMouse("<0;10", 'M') == null);
    try std.testing.expect(parseSgrMouse("0;10;5", 'M') == null);
}

test "parses SGR mouse wheel and keyboard navigation into scroll events" {
    try std.testing.expectEqual(Event{ .wheel = .{ .direction = .up_wheel, .row = 4, .col = 9 } }, parseCsiEvent("<64;10;5", 'M').?);
    try std.testing.expectEqual(Event{ .wheel = .{ .direction = .down_wheel, .row = 4, .col = 9 } }, parseCsiEvent("<65;10;5", 'M').?);
    try std.testing.expectEqual(Event.cursor_up, parseCsiEvent("", 'A').?);
    try std.testing.expectEqual(Event.cursor_down, parseCsiEvent("", 'B').?);
    try std.testing.expectEqual(Event.cursor_up, parseCsiEvent("1;1:1", 'A').?);
    try std.testing.expectEqual(@as(?Event, null), parseCsiEvent("1;1:3", 'A'));
    try std.testing.expectEqual(Event{ .scroll = .up_line }, parseCsiEvent("1;2", 'A').?);
    try std.testing.expectEqual(Event{ .scroll = .down_line }, parseCsiEvent("1;2", 'B').?);
    try std.testing.expectEqual(Event{ .scroll = .top }, parseCsiEvent("1;5", 'A').?);
    try std.testing.expectEqual(Event{ .scroll = .top }, parseCsiEvent("1;3", 'A').?);
    try std.testing.expectEqual(Event{ .scroll = .bottom }, parseCsiEvent("1;3", 'B').?);
    try std.testing.expectEqual(Event{ .scroll = .bottom }, parseCsiEvent("1;5", 'B').?);
    try std.testing.expectEqual(Event.cursor_up, parseCsiEvent("112;5", 'u').?);
    try std.testing.expectEqual(Event.cursor_down, parseCsiEvent("110;5", 'u').?);
    try std.testing.expectEqual(Event{ .scroll = .up_page }, parseCsiEvent("5", '~').?);
    try std.testing.expectEqual(Event{ .scroll = .down_page }, parseCsiEvent("6", '~').?);
    try std.testing.expectEqual(Event{ .scroll = .top }, parseCsiEvent("", 'H').?);
    try std.testing.expectEqual(Event{ .scroll = .bottom }, parseCsiEvent("", 'F').?);
    try std.testing.expectEqual(Event{ .scroll = .top }, parseCsiEvent("1", '~').?);
    try std.testing.expectEqual(Event{ .scroll = .bottom }, parseCsiEvent("4", '~').?);
    try std.testing.expectEqual(Event.toggle_work_rail, parseCsiEvent("98;5", 'u').?);
    try std.testing.expectEqual(Event.toggle_work_rail, parseCsiEvent("27;5;98", '~').?);
    try std.testing.expectEqual(Event.ctrl_c, parseCsiEvent("99;5", 'u').?);
    try std.testing.expectEqual(Event{ .repeated_work_key = 'd' }, parseCsiEvent("100;1:2", 'u').?);
    try std.testing.expectEqual(Event.ctrl_c, parseCsiEvent("67;5:1", 'u').?);
    try std.testing.expectEqual(@as(?Event, null), parseCsiEvent("99;5:3", 'u'));
    try std.testing.expectEqual(@as(?Event, null), parseCsiEvent("67;5:3", 'u'));
    try std.testing.expectEqual(Event.ctrl_c, parseCsiEvent("27;5;99", '~').?);
    try std.testing.expectEqual(Event.toggle_tools, parseCsiEvent("111;5", 'u').?);
    try std.testing.expectEqual(Event.toggle_tools, parseCsiEvent("27;5;111", '~').?);
    try std.testing.expectEqual(Event.escape, parseCsiEvent("27", 'u').?);
    try std.testing.expectEqual(Event.submit, parseCsiEvent("13", 'u').?);
    try std.testing.expectEqual(Event.backspace, parseCsiEvent("127", 'u').?);
}

test "decodes burst of buffered SGR scroll events without extra reads" {
    var terminal = Terminal{
        .stdin_fd = -1,
        .saved_termios = null,
        .resize_watcher = .{},
        .last_window = .{},
    };
    const burst = "\x1b[<65;10;5M\x1b[<65;10;5M\x1b[<64;10;5M";
    @memcpy(terminal.input.data[0..burst.len], burst);
    terminal.input.end = burst.len;

    try std.testing.expectEqual(Event{ .wheel = .{ .direction = .down_wheel, .row = 4, .col = 9 } }, terminal.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event{ .wheel = .{ .direction = .down_wheel, .row = 4, .col = 9 } }, terminal.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event{ .wheel = .{ .direction = .up_wheel, .row = 4, .col = 9 } }, terminal.tryNextBufferedEvent().?);
    try std.testing.expect(terminal.tryNextBufferedEvent() == null);
}

test "decodes bracketed paste with multiline CRLF, UTF-8, and embedded Ctrl-C without premature submit or quit" {
    var terminal = Terminal{
        .stdin_fd = -1,
        .saved_termios = null,
        .resize_watcher = .{},
        .last_window = .{},
    };
    const payload = "\x1b[200~hello\r\n“café”\x03\nend\x1b[201~\r";
    @memcpy(terminal.input.data[0..payload.len], payload);
    terminal.input.end = payload.len;

    var collected: std.ArrayList(u8) = .empty;
    defer collected.deinit(std.testing.allocator);
    var saw_paste_start = false;
    var saw_paste_end = false;
    var saw_submit = false;
    var saw_quit = false;

    while (terminal.tryNextBufferedEvent()) |ev| {
        switch (ev) {
            .paste_start => saw_paste_start = true,
            .paste_end => saw_paste_end = true,
            .char => |b| try collected.append(std.testing.allocator, b),
            .submit => saw_submit = true,
            .ctrl_c => saw_quit = true,
            else => {},
        }
    }

    try std.testing.expect(saw_paste_start);
    try std.testing.expect(saw_paste_end);
    try std.testing.expect(!saw_quit);
    try std.testing.expect(saw_submit);
    try std.testing.expect(!terminal.isInPaste());
    try std.testing.expectEqualStrings("hello\n“café”\nend", collected.items);
    try std.testing.expectEqual(Event.paste_clipboard, parseCsiEvent("118;9", 'u').?);
    try std.testing.expectEqual(Event{ .char = '\n' }, parseCsiEvent("13;2", 'u').?);
    try std.testing.expectEqual(Event{ .char = '\n' }, parseCsiEvent("13;3", 'u').?);
    try std.testing.expectEqual(Event{ .char = '\n' }, parseCsiEvent("27;2;13", '~').?);
    try std.testing.expectEqual(Event{ .char = '\n' }, parseCsiEvent("106;5", 'u').?);
    try std.testing.expectEqual(Event.cursor_left, parseCsiEvent("", 'D').?);
    try std.testing.expectEqual(Event.cursor_right, parseCsiEvent("", 'C').?);
    try std.testing.expectEqual(Event.delete_forward, parseCsiEvent("3", '~').?);
    try std.testing.expectEqual(Event.cursor_home, parseCsiEvent("97;5", 'u').?);
    try std.testing.expectEqual(Event.cursor_end, parseCsiEvent("101;5", 'u').?);
    try std.testing.expectEqual(Event.open_editor, parseCsiEvent("103;5", 'u').?);
    try std.testing.expectEqual(Event.open_editor, parseCsiEvent("71;5:1", 'u').?);
    try std.testing.expectEqual(Event.open_editor, parseCsiEvent("27;5;103", '~').?);

    var ctrl_g_term = Terminal{
        .stdin_fd = -1,
        .saved_termios = null,
        .resize_watcher = .{},
        .last_window = .{},
    };
    ctrl_g_term.input.data[0] = 7;
    ctrl_g_term.input.end = 1;
    try std.testing.expectEqual(Event.open_editor, ctrl_g_term.tryNextBufferedEvent().?);
}

test "parses DEC mode 2048 in-band resize CSI reports and ignores non-48 or zero-sized reports" {
    const with_pixels = parseCsiEvent("48;42;120;1008;1440", 't').?;
    try std.testing.expectEqual(Event{ .resized = .{ .rows = 42, .cols = 120 } }, with_pixels);

    const cells_only = parseCsiEvent("48;24;80", 't').?;
    try std.testing.expectEqual(Event{ .resized = .{ .rows = 24, .cols = 80 } }, cells_only);

    try std.testing.expect(parseCsiEvent("48;0;80;0;0", 't') == null);
    try std.testing.expect(parseCsiEvent("48;24;0;0;0", 't') == null);
    try std.testing.expect(parseCsiEvent("8;24;80", 't') == null);
}

test "raw and CSI Tab are completion keys, but pasted Tab stays text" {
    var terminal = Terminal{
        .stdin_fd = -1,
        .saved_termios = null,
        .resize_watcher = .{},
        .last_window = .{},
    };
    const keys = "\t\x1b[9u\x1b[200~\t\x1b[201~";
    @memcpy(terminal.input.data[0..keys.len], keys);
    terminal.input.end = keys.len;
    try std.testing.expectEqual(Event.tab, terminal.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event.tab, terminal.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event.paste_start, terminal.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event{ .char = '\t' }, terminal.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event.paste_end, terminal.tryNextBufferedEvent().?);
}

test "decodes Ctrl-D and Ctrl-Z as deepen_prompt and undo_deepen across raw bytes and CSI sequences" {
    var raw_term = Terminal{
        .stdin_fd = -1,
        .saved_termios = null,
        .resize_watcher = .{},
        .last_window = .{},
    };
    raw_term.input.data[0] = key.ctrl_d;
    raw_term.input.data[1] = key.ctrl_z;
    raw_term.input.end = 2;
    try std.testing.expectEqual(Event.deepen_prompt, raw_term.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event.undo_deepen, raw_term.tryNextBufferedEvent().?);

    try std.testing.expectEqual(Event.deepen_prompt, parseCsiEvent("100;5", 'u').?);
    try std.testing.expectEqual(Event.deepen_prompt, parseCsiEvent("27;5;100", '~').?);
    try std.testing.expectEqual(Event.undo_deepen, parseCsiEvent("122;5", 'u').?);
    try std.testing.expectEqual(Event.undo_deepen, parseCsiEvent("122;9", 'u').?);
    try std.testing.expectEqual(Event.undo_deepen, parseCsiEvent("27;5;122", '~').?);
}

test "Alt+Backspace decodes to delete_word_backward across escape bytes, CSI-u, and modifyOtherKeys" {
    var raw_term = Terminal{
        .stdin_fd = -1,
        .saved_termios = null,
        .resize_watcher = .{},
        .last_window = .{},
    };
    raw_term.input.data[0] = key.escape;
    raw_term.input.data[1] = key.backspace_del;
    raw_term.input.data[2] = key.escape;
    raw_term.input.data[3] = key.backspace_bs;
    raw_term.input.end = 4;
    try std.testing.expectEqual(Event.delete_word_backward, raw_term.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event.delete_word_backward, raw_term.tryNextBufferedEvent().?);

    try std.testing.expectEqual(Event.delete_word_backward, parseCsiEvent("127;3", 'u').?);
    try std.testing.expectEqual(Event.delete_word_backward, parseCsiEvent("127;3:1", 'u').?);
    try std.testing.expectEqual(Event.delete_word_backward, parseCsiEvent("127;3:2", 'u').?);
    try std.testing.expectEqual(Event.delete_word_backward, parseCsiEvent("8;3", 'u').?);
    try std.testing.expectEqual(Event.delete_word_backward, parseCsiEvent("27;3;127", '~').?);
    try std.testing.expectEqual(Event.delete_word_backward, parseCsiEvent("27;3;8", '~').?);
}

test "Ctrl+T decodes to open_work_list across raw byte, CSI-u, and modifyOtherKeys" {
    var raw_term = Terminal{
        .stdin_fd = -1,
        .saved_termios = null,
        .resize_watcher = .{},
        .last_window = .{},
    };
    raw_term.input.data[0] = key.ctrl_t;
    raw_term.input.end = 1;
    try std.testing.expectEqual(Event.open_work_list, raw_term.tryNextBufferedEvent().?);

    try std.testing.expectEqual(Event.open_work_list, parseCsiEvent("116;5", 'u').?);
    try std.testing.expectEqual(Event.open_work_list, parseCsiEvent("84;5", 'u').?);
    try std.testing.expectEqual(Event.open_work_list, parseCsiEvent("116;5:1", 'u').?);
    try std.testing.expect(parseCsiEvent("116;5:2", 'u') == null);
    try std.testing.expect(parseCsiEvent("116;5:3", 'u') == null);
    try std.testing.expectEqual(Event.open_work_list, parseCsiEvent("27;5;116", '~').?);
    try std.testing.expectEqual(Event.open_work_list, parseCsiEvent("27;5;84", '~').?);
}

test "modifyOtherKeys decodes Ctrl+A/E/U/V/W for draft editing" {
    try std.testing.expectEqual(Event.cursor_home, parseCsiEvent("27;5;97", '~').?);
    try std.testing.expectEqual(Event.cursor_home, parseCsiEvent("27;5;65", '~').?);
    try std.testing.expectEqual(Event.cursor_end, parseCsiEvent("27;5;101", '~').?);
    try std.testing.expectEqual(Event.cursor_end, parseCsiEvent("27;5;69", '~').?);
    try std.testing.expectEqual(Event.kill_line, parseCsiEvent("27;5;117", '~').?);
    try std.testing.expectEqual(Event.kill_line, parseCsiEvent("27;5;85", '~').?);
    try std.testing.expectEqual(Event.paste_clipboard, parseCsiEvent("27;5;118", '~').?);
    try std.testing.expectEqual(Event.paste_clipboard, parseCsiEvent("27;5;86", '~').?);
    try std.testing.expectEqual(Event.delete_word, parseCsiEvent("27;5;119", '~').?);
    try std.testing.expectEqual(Event.delete_word, parseCsiEvent("27;5;87", '~').?);
}

test "Alt+A focuses the answer across terminal protocols and focus reports stay distinct from text" {
    var term = Terminal.initTestBuffered("\x1ba\x1b[O\x1b[Ia");
    try std.testing.expectEqual(Event.focus_answer, term.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event.focus_out, term.tryNextBufferedEvent().?);
    try std.testing.expectEqual(Event.focus_in, term.tryNextBufferedEvent().?);
    try std.testing.expectEqual(@as(u8, 'a'), term.tryNextBufferedEvent().?.char);
    try std.testing.expectEqual(Event.focus_answer, parseCsiEvent("97;3", 'u').?);
    try std.testing.expectEqual(Event.focus_answer, parseCsiEvent("27;3;97", '~').?);
    try std.testing.expect(parseCsiEvent("97;3:2", 'u') == null);
}

test "ParserState recovers from lost paste end on bare Escape, standalone Ctrl+C, focus change, split terminator, and idle ticks" {
    {
        var t = Terminal.initTestBuffered("\x1b[200~stuck\x1b");
        try std.testing.expectEqual(Event.paste_start, t.tryNextBufferedEvent().?);
        try std.testing.expect(t.isInPaste());
        for ("stuck") |ch| try std.testing.expectEqual(Event{ .char = ch }, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event.paste_end, t.tryNextBufferedEvent().?);
        try std.testing.expect(!t.isInPaste());
        try std.testing.expectEqual(Event.escape, t.tryNextBufferedEvent().?);
        try std.testing.expect(t.tryNextBufferedEvent() == null);
    }
    {
        var t = Terminal.initTestBuffered("\x1b[200~ab\x03");
        try std.testing.expectEqual(Event.paste_start, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event{ .char = 'a' }, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event{ .char = 'b' }, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event.paste_end, t.tryNextBufferedEvent().?);
        try std.testing.expect(!t.isInPaste());
        try std.testing.expectEqual(Event.ctrl_c, t.tryNextBufferedEvent().?);
    }
    {
        var t = Terminal.initTestBuffered("\x1b[200~hi\x1b[O");
        try std.testing.expectEqual(Event.paste_start, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event{ .char = 'h' }, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event{ .char = 'i' }, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event.paste_end, t.tryNextBufferedEvent().?);
        try std.testing.expect(!t.isInPaste());
        try std.testing.expectEqual(Event.focus_out, t.tryNextBufferedEvent().?);
    }
    {
        var t = Terminal.initTestBuffered("\x1b[200~ok\x1b[20");
        try std.testing.expectEqual(Event.paste_start, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event{ .char = 'o' }, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event{ .char = 'k' }, t.tryNextBufferedEvent().?);
        try std.testing.expectEqual(Event.ignored, t.tryNextBufferedEvent().?);
        try std.testing.expect(t.isInPaste());
        t.feedTestBytes("1~x");
        try std.testing.expectEqual(Event.paste_end, t.tryNextBufferedEvent().?);
        try std.testing.expect(!t.isInPaste());
        try std.testing.expectEqual(Event{ .char = 'x' }, t.tryNextBufferedEvent().?);
    }
    {
        var t = Terminal.initTestBuffered("\x1b[200~unterminated");
        try std.testing.expectEqual(Event.paste_start, t.tryNextBufferedEvent().?);
        while (t.tryNextBufferedEvent()) |_| {}
        try std.testing.expect(t.isInPaste());
        var ended = false;
        for (0..max_paste_idle_ticks) |_| {
            if (t.onPasteIdleTick()) |ev| {
                try std.testing.expectEqual(Event.paste_end, ev);
                ended = true;
            }
        }
        try std.testing.expect(ended);
        try std.testing.expect(!t.isInPaste());
    }
}
