const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");

const web_dock = @import("web_dock.zig");

pub const max_sessions: usize = 8;
pub const scrollback_capacity: usize = 512 * 1024;
pub const max_input_buf_bytes: usize = 256 * 1024;
pub const max_detected_ports: usize = 16;
pub const min_cols: u16 = 20;
pub const max_cols: u16 = 400;
pub const default_cols: u16 = 100;
pub const min_rows: u16 = 5;
pub const max_rows: u16 = 160;
pub const default_rows: u16 = 30;
pub const reap_grace_ms: i64 = 1500;

extern "c" fn openpty(
    amaster: *c_int,
    aslave: *c_int,
    name: ?[*:0]u8,
    termp: ?*const anyopaque,
    winp: ?*const std.posix.winsize,
) c_int;

extern "c" fn fork() std.posix.pid_t;
extern "c" fn setsid() std.posix.pid_t;
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn execve(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) c_int;
extern "c" fn _exit(status: c_int) noreturn;
extern "c" fn waitpid(pid: std.posix.pid_t, status: ?*c_int, options: c_int) std.posix.pid_t;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;

const X_OK: c_int = 1;
const WNOHANG: c_int = 1;

const tty = if (builtin.os.tag.isDarwin()) struct {
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

    const IOC_VOID = 0x20000000;
    const IOC_IN = 0x80000000;
    const TIOCSCTTY = IOC_VOID | ('t' << 8) | 97;
    const TIOCSWINSZ = IOC_IN | (@sizeOf(std.posix.winsize) << 16) | ('t' << 8) | 103;
} else struct {
    const ioctl = std.c.ioctl;
    const TIOCSCTTY = std.posix.T.IOCSCTTY;
    const TIOCSWINSZ = std.posix.T.IOCSWINSZ;
};

pub const Controller = enum {
    human,
    agent,

    pub fn asSlice(self: Controller) []const u8 {
        return switch (self) {
            .human => "human",
            .agent => "agent",
        };
    }

    pub fn parse(raw: []const u8) ?Controller {
        if (std.mem.eql(u8, raw, "human")) return .human;
        if (std.mem.eql(u8, raw, "agent")) return .agent;
        return null;
    }
};

pub const SpawnError = error{
    ReadonlyHat,
    MaxSessionsReached,
    InvalidPath,
    ForbiddenPath,
    FileNotFound,
    NoWorkspaceRoot,
    InvalidShell,
    OpenPtyFailed,
    ForkFailed,
    OutOfMemory,
};

pub const SpawnOptions = struct {
    cwd: ?[]const u8 = null,
    title: ?[]const u8 = null,
    shell: ?[]const u8 = null,
    cols: u16 = default_cols,
    rows: u16 = default_rows,
    controller: Controller = .human,
    readonly: bool = false,
};

pub const DetectedPort = struct {
    port: u16,
    url: []u8,
    detected_at_ms: i64,
};

pub const ScrollbackRing = struct {
    buf: []u8,
    head: usize = 0,
    len: usize = 0,
    total_written: u64 = 0,

    pub fn init(allocator: Allocator, capacity: usize) Allocator.Error!ScrollbackRing {
        const buf = try allocator.alloc(u8, capacity);
        return .{ .buf = buf };
    }

    pub fn deinit(self: *ScrollbackRing, allocator: Allocator) void {
        allocator.free(self.buf);
        self.buf = &.{};
        self.head = 0;
        self.len = 0;
    }

    pub fn clear(self: *ScrollbackRing) void {
        self.head = 0;
        self.len = 0;
    }

    pub fn append(self: *ScrollbackRing, data: []const u8) void {
        if (data.len == 0 or self.buf.len == 0) return;
        self.total_written += data.len;
        const cap = self.buf.len;
        if (data.len >= cap) {
            const tail = data[data.len - cap ..];
            @memcpy(self.buf[0..cap], tail);
            self.head = 0;
            self.len = cap;
            return;
        }
        const write_pos = (self.head + self.len) % cap;
        const first_len = @min(data.len, cap - write_pos);
        @memcpy(self.buf[write_pos .. write_pos + first_len], data[0..first_len]);
        if (data.len > first_len) {
            const rem = data.len - first_len;
            @memcpy(self.buf[0..rem], data[first_len..]);
        }
        if (self.len + data.len > cap) {
            const overflow = self.len + data.len - cap;
            self.head = (self.head + overflow) % cap;
            self.len = cap;
        } else {
            self.len += data.len;
        }
    }

    pub fn copySnapshot(self: *const ScrollbackRing, allocator: Allocator) Allocator.Error![]u8 {
        const out = try allocator.alloc(u8, self.len);
        if (self.len == 0) return out;
        const cap = self.buf.len;
        const first_len = @min(self.len, cap - self.head);
        @memcpy(out[0..first_len], self.buf[self.head .. self.head + first_len]);
        if (self.len > first_len) {
            const rem = self.len - first_len;
            @memcpy(out[first_len..], self.buf[0..rem]);
        }
        return out;
    }
};

const AnsiState = enum {
    normal,
    esc,
    csi,
    osc,
    osc_esc,
};

pub const PortScanner = struct {
    ansi: AnsiState = .normal,
    line_buf: [512]u8 = undefined,
    line_len: usize = 0,

    pub fn feed(
        self: *PortScanner,
        allocator: Allocator,
        chunk: []const u8,
        ports: *std.ArrayList(DetectedPort),
        now_ms: i64,
    ) Allocator.Error!bool {
        var changed = false;
        for (chunk) |ch| {
            switch (self.ansi) {
                .normal => {
                    if (ch == 0x1b) {
                        self.ansi = .esc;
                        continue;
                    }
                    if (ch == '\r' or ch == '\n') {
                        if (self.line_len > 0) {
                            if (try scanLineForPorts(allocator, self.line_buf[0..self.line_len], ports, now_ms)) {
                                changed = true;
                            }
                            self.line_len = 0;
                        }
                        continue;
                    }
                    if (ch < 0x20 or ch == 0x7f) continue;
                    if (self.line_len == self.line_buf.len) {
                        if (try scanLineForPorts(allocator, self.line_buf[0..self.line_len], ports, now_ms)) {
                            changed = true;
                        }
                        const keep: usize = 128;
                        std.mem.copyForwards(u8, self.line_buf[0..keep], self.line_buf[self.line_len - keep .. self.line_len]);
                        self.line_len = keep;
                    }
                    self.line_buf[self.line_len] = ch;
                    self.line_len += 1;
                },
                .esc => {
                    if (ch == '[') {
                        self.ansi = .csi;
                    } else if (ch == ']') {
                        self.ansi = .osc;
                    } else {
                        self.ansi = .normal;
                    }
                },
                .csi => {
                    if (ch >= 0x40 and ch <= 0x7e) {
                        self.ansi = .normal;
                    }
                },
                .osc => {
                    if (ch == 0x07) {
                        self.ansi = .normal;
                    } else if (ch == 0x1b) {
                        self.ansi = .osc_esc;
                    }
                },
                .osc_esc => {
                    self.ansi = .normal;
                },
            }
        }
        if (self.line_len > 0) {
            if (try scanLineForPorts(allocator, self.line_buf[0..self.line_len], ports, now_ms)) {
                changed = true;
            }
        }
        return changed;
    }
};

fn isUrlPathChar(c: u8) bool {
    if (std.ascii.isAlphanumeric(c)) return true;
    return switch (c) {
        '/', '-', '_', '.', '~', '?', '&', '=', '#', '%', '+' => true,
        else => false,
    };
}

fn scanLineForPorts(
    allocator: Allocator,
    line: []const u8,
    ports: *std.ArrayList(DetectedPort),
    now_ms: i64,
) Allocator.Error!bool {
    const hosts = [_][]const u8{
        "localhost:",
        "127.0.0.1:",
        "0.0.0.0:",
        "[::1]:",
        "[::]:",
    };
    var changed = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        var matched_host: ?[]const u8 = null;
        for (hosts) |h| {
            if (i + h.len <= line.len and std.ascii.eqlIgnoreCase(line[i .. i + h.len], h)) {
                if (i > 0) {
                    const prev = line[i - 1];
                    if (std.ascii.isAlphanumeric(prev) or prev == '.' or prev == '-' or prev == '_') {
                        continue;
                    }
                }
                matched_host = h;
                break;
            }
        }
        const host = matched_host orelse continue;

        const scheme: []const u8 = blk: {
            if (i >= 8 and std.ascii.eqlIgnoreCase(line[i - 8 .. i], "https://")) break :blk "https";
            if (i >= 7 and std.ascii.eqlIgnoreCase(line[i - 7 .. i], "http://")) break :blk "http";
            break :blk "http";
        };

        const port_start = i + host.len;
        var port_end = port_start;
        while (port_end < line.len and std.ascii.isDigit(line[port_end]) and port_end - port_start < 5) {
            port_end += 1;
        }
        if (port_end == port_start) continue;
        if (port_end < line.len and std.ascii.isDigit(line[port_end])) continue;

        const port_val = std.fmt.parseInt(u32, line[port_start..port_end], 10) catch continue;
        if (port_val == 0 or port_val > 65535) continue;
        const port_u16: u16 = @intCast(port_val);

        var path_end = port_end;
        if (path_end < line.len and line[path_end] == '/') {
            while (path_end < line.len and isUrlPathChar(line[path_end])) {
                path_end += 1;
            }
            while (path_end > port_end and (line[path_end - 1] == '.' or line[path_end - 1] == ',' or line[path_end - 1] == ')')) {
                path_end -= 1;
            }
        }
        const url_path = line[port_end..path_end];

        const canonical_url = try std.fmt.allocPrint(allocator, "{s}://127.0.0.1:{d}{s}", .{ scheme, port_u16, url_path });
        var found = false;
        for (ports.items) |*existing| {
            if (existing.port == port_u16) {
                found = true;
                if (!std.mem.eql(u8, existing.url, canonical_url)) {
                    allocator.free(existing.url);
                    existing.url = canonical_url;
                    existing.detected_at_ms = now_ms;
                    changed = true;
                } else {
                    allocator.free(canonical_url);
                }
                break;
            }
        }
        if (!found) {
            if (ports.items.len >= max_detected_ports) {
                allocator.free(ports.items[0].url);
                _ = ports.orderedRemove(0);
            }
            try ports.ensureUnusedCapacity(allocator, 1);
            ports.appendAssumeCapacity(.{
                .port = port_u16,
                .url = canonical_url,
                .detected_at_ms = now_ms,
            });
            changed = true;
        }
        i = port_end;
    }
    return changed;
}

pub const ReadResult = struct {
    len: usize = 0,
    ports_changed: bool = false,
    eof: bool = false,
};

pub const ActivePty = struct {
    pid: std.posix.pid_t,
    master_fd: std.posix.fd_t,
};

pub const ExitedPty = struct {
    pid: std.posix.pid_t,
    exit_code: ?i32 = null,
    notified: bool = false,
    draining_fd: ?std.posix.fd_t = null,
};

pub const PtyLifecycle = union(enum) {
    running: ActivePty,
    fd_closed_awaiting_exit: std.posix.pid_t,
    exited: ExitedPty,
};

pub const PtySession = struct {
    id: []u8,
    title: []u8,
    cwd: []u8,
    shell: []u8,
    cols: u16,
    rows: u16,
    lifecycle: PtyLifecycle,
    controller: Controller = .human,
    created_at_ms: i64,
    last_activity_ms: i64,
    scrollback: ScrollbackRing,
    input_buf: std.ArrayList(u8) = .empty,
    input_offset: usize = 0,
    ports: std.ArrayList(DetectedPort) = .empty,
    port_scanner: PortScanner = .{},

    pub fn isAlive(self: *const PtySession) bool {
        return self.lifecycle != .exited;
    }

    pub fn masterFd(self: *const PtySession) ?std.posix.fd_t {
        return switch (self.lifecycle) {
            .running => |a| a.master_fd,
            .fd_closed_awaiting_exit => null,
            .exited => |e| e.draining_fd,
        };
    }

    pub fn childPid(self: *const PtySession) std.posix.pid_t {
        return switch (self.lifecycle) {
            .running => |a| a.pid,
            .fd_closed_awaiting_exit => |p| p,
            .exited => |e| e.pid,
        };
    }

    pub fn exitCode(self: *const PtySession) ?i32 {
        return switch (self.lifecycle) {
            .exited => |e| e.exit_code,
            .running, .fd_closed_awaiting_exit => null,
        };
    }

    pub fn isExitedUnnotified(self: *const PtySession) bool {
        return switch (self.lifecycle) {
            .exited => |e| !e.notified,
            .running, .fd_closed_awaiting_exit => false,
        };
    }

    pub fn markExitedNotified(self: *PtySession) void {
        switch (self.lifecycle) {
            .exited => |*e| e.notified = true,
            .running, .fd_closed_awaiting_exit => {},
        }
    }

    fn closeMasterFd(self: *PtySession) void {
        switch (self.lifecycle) {
            .running => |a| {
                _ = std.c.close(a.master_fd);
                self.lifecycle = .{ .fd_closed_awaiting_exit = a.pid };
            },
            .fd_closed_awaiting_exit => {},
            .exited => |*e| {
                if (e.draining_fd) |fd| {
                    _ = std.c.close(fd);
                    e.draining_fd = null;
                }
            },
        }
    }

    pub fn hasPendingInputWrite(self: *const PtySession) bool {
        return self.lifecycle == .running and self.input_offset < self.input_buf.items.len;
    }

    pub fn compactInputBuf(self: *PtySession) void {
        if (self.input_offset == 0) return;
        if (self.input_offset >= self.input_buf.items.len) {
            self.input_buf.clearRetainingCapacity();
            self.input_offset = 0;
            return;
        }
        if (self.input_offset >= 4096 and self.input_offset * 2 >= self.input_buf.items.len) {
            const rem = self.input_buf.items.len - self.input_offset;
            std.mem.copyForwards(u8, self.input_buf.items[0..rem], self.input_buf.items[self.input_offset..]);
            self.input_buf.items.len = rem;
            self.input_offset = 0;
        }
    }

    fn deinit(self: *PtySession, allocator: Allocator) void {
        self.closeMasterFd();
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.cwd);
        allocator.free(self.shell);
        self.scrollback.deinit(allocator);
        self.input_buf.deinit(allocator);
        for (self.ports.items) |p| allocator.free(p.url);
        self.ports.deinit(allocator);
        allocator.destroy(self);
    }
};

const ReapPhase = union(enum) {
    grace: i64,
    kill_sent,
};

const ReapingChild = struct {
    pid: std.posix.pid_t,
    phase: ReapPhase,
};

pub const PtyManager = struct {
    allocator: Allocator,
    sessions: std.ArrayList(*PtySession) = .empty,
    reaping: std.ArrayList(ReapingChild) = .empty,
    next_seq: u64 = 1,

    pub fn init(allocator: Allocator) PtyManager {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PtyManager) void {
        for (self.sessions.items) |sess| {
            sess.closeMasterFd();
            const live_pid: ?std.posix.pid_t = switch (sess.lifecycle) {
                .running => |a| a.pid,
                .fd_closed_awaiting_exit => |p| p,
                .exited => null,
            };
            if (live_pid) |pid| {
                if (pid > 0) {
                    signalProcessGroup(pid, std.posix.SIG.HUP);
                    signalProcessGroup(pid, std.posix.SIG.TERM);
                    self.reapChildBlocking(pid);
                }
                sess.lifecycle = .{ .exited = .{ .pid = pid, .exit_code = null, .notified = true } };
            }
            sess.deinit(self.allocator);
        }
        self.sessions.deinit(self.allocator);

        for (self.reaping.items) |rc| {
            if (rc.pid > 0) {
                signalProcessGroup(rc.pid, std.posix.SIG.TERM);
                self.reapChildBlocking(rc.pid);
            }
        }
        self.reaping.deinit(self.allocator);
    }

    fn reapChildBlocking(_: *PtyManager, pid: std.posix.pid_t) void {
        var status: c_int = 0;
        var tries: usize = 0;
        while (tries < 20) : (tries += 1) {
            const w = waitpid(pid, &status, WNOHANG);
            if (w == pid or w < 0) return;
            var ts = std.posix.timespec{ .sec = 0, .nsec = 10_000_000 };
            _ = std.c.nanosleep(&ts, null);
        }
        signalProcessGroup(pid, std.posix.SIG.KILL);
        _ = waitpid(pid, &status, 0);
    }

    pub fn countAlive(self: *const PtyManager) usize {
        var n: usize = 0;
        for (self.sessions.items) |s| {
            if (s.isAlive()) n += 1;
        }
        return n;
    }

    pub fn findById(self: *const PtyManager, id: []const u8) ?*PtySession {
        if (!isValidSessionId(id)) return null;
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, s.id, id)) return s;
        }
        return null;
    }

    pub fn spawn(
        self: *PtyManager,
        io: Io,
        ctx: *const web_dock.WorkspaceContext,
        opts: SpawnOptions,
        now_ms: i64,
    ) SpawnError!*PtySession {
        if (opts.readonly) return error.ReadonlyHat;
        if (self.countAlive() >= max_sessions) return error.MaxSessionsReached;

        const cwd = web_dock.resolveAuthorizedDirPath(self.allocator, io, ctx, opts.cwd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPath => return error.InvalidPath,
            error.ForbiddenPath => return error.ForbiddenPath,
            error.FileNotFound, error.NotAFile => return error.FileNotFound,
            error.NoWorkspaceRoot => return error.NoWorkspaceRoot,
        };
        errdefer self.allocator.free(cwd);

        const shell = resolveAllowedShell(self.allocator, opts.shell) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidShell => return error.InvalidShell,
        };
        errdefer self.allocator.free(shell);

        const cols = clampCols(opts.cols);
        const rows = clampRows(opts.rows);

        const raw_title = if (opts.title) |t| std.mem.trim(u8, t, " \t\r\n") else "";
        const title_src = if (raw_title.len > 0 and raw_title.len <= 64 and !hasControlChars(raw_title))
            raw_title
        else
            std.fs.path.basename(shell);
        const title = try self.allocator.dupe(u8, title_src);
        errdefer self.allocator.free(title);

        const id = try std.fmt.allocPrint(self.allocator, "pty_{d}", .{self.next_seq});
        errdefer self.allocator.free(id);

        const cwd_z = try dupeZAlloc(self.allocator, cwd);
        defer self.allocator.free(cwd_z);
        const shell_z = try dupeZAlloc(self.allocator, shell);
        defer self.allocator.free(shell_z);

        var env_owned: std.ArrayList([:0]u8) = .empty;
        defer {
            for (env_owned.items) |e| self.allocator.free(e);
            env_owned.deinit(self.allocator);
        }
        try buildAllowlistedEnv(self.allocator, &env_owned, cwd, shell);

        const env_ptrs = try self.allocator.allocSentinel(?[*:0]const u8, env_owned.items.len, null);
        defer self.allocator.free(env_ptrs);
        for (env_owned.items, 0..) |entry, idx| {
            env_ptrs[idx] = entry.ptr;
        }
        var argv_buf = [_:null]?[*:0]const u8{ shell_z.ptr, null };

        var ring = try ScrollbackRing.init(self.allocator, scrollback_capacity);
        errdefer ring.deinit(self.allocator);

        const sess = try self.allocator.create(PtySession);
        errdefer self.allocator.destroy(sess);

        try self.sessions.ensureUnusedCapacity(self.allocator, 1);

        var ws = std.posix.winsize{
            .row = rows,
            .col = cols,
            .xpixel = 0,
            .ypixel = 0,
        };
        var master_c: c_int = -1;
        var slave_c: c_int = -1;
        if (openpty(&master_c, &slave_c, null, null, &ws) != 0) {
            return error.OpenPtyFailed;
        }
        const master_fd: std.posix.fd_t = @intCast(master_c);
        const slave_fd: std.posix.fd_t = @intCast(slave_c);
        errdefer _ = std.c.close(master_fd);

        setCloseOnExec(master_fd);
        setNonBlocking(master_fd);

        const pid = fork();
        if (pid < 0) {
            _ = std.c.close(slave_fd);
            return error.ForkFailed;
        }
        if (pid == 0) {
            _ = std.c.close(master_fd);
            resetChildSignals();
            _ = setsid();
            _ = tty.ioctl(slave_fd, tty.TIOCSCTTY, @as(c_int, 0));
            _ = dup2(slave_fd, 0);
            _ = dup2(slave_fd, 1);
            _ = dup2(slave_fd, 2);
            if (slave_fd > 2) _ = std.c.close(slave_fd);
            closeInheritedFdsFrom(3);
            if (chdir(cwd_z.ptr) != 0) _exit(126);
            _ = execve(shell_z.ptr, @ptrCast(&argv_buf), env_ptrs.ptr);
            _exit(127);
        }

        _ = std.c.close(slave_fd);

        sess.* = .{
            .id = id,
            .title = title,
            .cwd = cwd,
            .shell = shell,
            .cols = cols,
            .rows = rows,
            .lifecycle = .{ .running = .{
                .pid = pid,
                .master_fd = master_fd,
            } },
            .controller = opts.controller,
            .created_at_ms = now_ms,
            .last_activity_ms = now_ms,
            .scrollback = ring,
        };

        if (self.sessions.items.len >= max_sessions * 2) {
            _ = self.pruneOldestExited(null);
        }
        self.sessions.appendAssumeCapacity(sess);
        self.next_seq += 1;
        return sess;
    }

    pub fn pruneOldestExited(self: *PtyManager, out_id_buf: ?*[32]u8) ?[]const u8 {
        for (self.sessions.items, 0..) |s, idx| {
            if (!s.isAlive()) {
                var id_len: usize = 0;
                if (out_id_buf) |buf| {
                    id_len = @min(s.id.len, buf.len);
                    @memcpy(buf[0..id_len], s.id[0..id_len]);
                }
                const removed = self.sessions.orderedRemove(idx);
                removed.deinit(self.allocator);
                if (out_id_buf) |buf| return buf[0..id_len];
                return "";
            }
        }
        return null;
    }

    pub fn resize(self: *PtyManager, id: []const u8, raw_cols: u16, raw_rows: u16, now_ms: i64) ?*PtySession {
        const sess = self.findById(id) orelse return null;
        const cols = clampCols(raw_cols);
        const rows = clampRows(raw_rows);
        sess.cols = cols;
        sess.rows = rows;
        sess.last_activity_ms = now_ms;
        switch (sess.lifecycle) {
            .running => |active| {
                var ws = std.posix.winsize{
                    .row = rows,
                    .col = cols,
                    .xpixel = 0,
                    .ypixel = 0,
                };
                _ = tty.ioctl(active.master_fd, tty.TIOCSWINSZ, &ws);
                if (active.pid > 0) {
                    signalProcessGroup(active.pid, std.posix.SIG.WINCH);
                }
            },
            .fd_closed_awaiting_exit, .exited => {},
        }
        return sess;
    }

    pub fn setController(self: *PtyManager, id: []const u8, controller: Controller, now_ms: i64) ?*PtySession {
        const sess = self.findById(id) orelse return null;
        sess.controller = controller;
        sess.last_activity_ms = now_ms;
        return sess;
    }

    pub fn enqueueInput(self: *PtyManager, sess: *PtySession, data: []const u8, now_ms: i64) bool {
        if (sess.lifecycle != .running or data.len == 0) return false;
        sess.last_activity_ms = now_ms;
        const pending = sess.input_buf.items.len - sess.input_offset;
        if (pending + data.len > max_input_buf_bytes) return false;
        sess.input_buf.appendSlice(self.allocator, data) catch return false;
        self.flushInput(sess);
        return true;
    }

    pub fn flushInput(_: *PtyManager, sess: *PtySession) void {
        const master_fd = switch (sess.lifecycle) {
            .running => |active| active.master_fd,
            .fd_closed_awaiting_exit, .exited => return,
        };
        while (sess.input_offset < sess.input_buf.items.len) {
            const slice = sess.input_buf.items[sess.input_offset..];
            const rc = std.c.write(master_fd, slice.ptr, slice.len);
            if (rc > 0) {
                sess.input_offset += @intCast(rc);
                continue;
            }
            if (rc == 0) break;
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => break,
                else => {
                    sess.closeMasterFd();
                    break;
                },
            }
        }
        sess.compactInputBuf();
    }

    pub fn readOutput(self: *PtyManager, sess: *PtySession, out_buf: []u8, now_ms: i64) ReadResult {
        var res = ReadResult{};
        const master_fd = sess.masterFd() orelse return res;
        if (out_buf.len == 0) return res;
        const rc = std.c.read(master_fd, out_buf.ptr, out_buf.len);
        if (rc > 0) {
            const n: usize = @intCast(rc);
            sess.last_activity_ms = now_ms;
            sess.scrollback.append(out_buf[0..n]);
            res.ports_changed = sess.port_scanner.feed(self.allocator, out_buf[0..n], &sess.ports, now_ms) catch false;
            res.len = n;
            return res;
        }
        if (rc == 0) {
            res.eof = true;
            sess.closeMasterFd();
            self.pollChildStatus(sess);
            return res;
        }
        switch (std.c.errno(rc)) {
            .AGAIN, .INTR => return res,
            .IO => {
                res.eof = true;
                sess.closeMasterFd();
                self.pollChildStatus(sess);
                return res;
            },
            else => {
                res.eof = true;
                sess.closeMasterFd();
                self.pollChildStatus(sess);
                return res;
            },
        }
    }

    pub fn deleteSession(self: *PtyManager, id: []const u8, now_ms: i64) bool {
        if (!isValidSessionId(id)) return false;
        var found_idx: ?usize = null;
        for (self.sessions.items, 0..) |s, idx| {
            if (std.mem.eql(u8, s.id, id)) {
                found_idx = idx;
                break;
            }
        }
        const idx = found_idx orelse return false;
        const sess = self.sessions.orderedRemove(idx);
        const live_pid: ?std.posix.pid_t = switch (sess.lifecycle) {
            .running => |a| a.pid,
            .fd_closed_awaiting_exit => |p| p,
            .exited => null,
        };
        sess.deinit(self.allocator);

        if (live_pid) |pid| {
            if (pid > 0) {
                signalProcessGroup(pid, std.posix.SIG.HUP);
                signalProcessGroup(pid, std.posix.SIG.TERM);
                var status: c_int = 0;
                const w = waitpid(pid, &status, WNOHANG);
                if (w == 0) {
                    self.reaping.append(self.allocator, .{
                        .pid = pid,
                        .phase = .{ .grace = now_ms + reap_grace_ms },
                    }) catch {
                        self.reapChildBlocking(pid);
                    };
                }
            }
        }
        return true;
    }

    pub fn housekeep(self: *PtyManager, now_ms: i64) void {
        for (self.sessions.items) |sess| {
            if (sess.isAlive()) {
                self.pollChildStatus(sess);
            }
        }
        var i: usize = 0;
        while (i < self.reaping.items.len) {
            const entry = &self.reaping.items[i];
            var status: c_int = 0;
            const w = waitpid(entry.pid, &status, WNOHANG);
            if (w == entry.pid or w < 0) {
                _ = self.reaping.swapRemove(i);
                continue;
            }
            switch (entry.phase) {
                .grace => |deadline_ms| {
                    if (now_ms >= deadline_ms) {
                        signalProcessGroup(entry.pid, std.posix.SIG.KILL);
                        entry.phase = .kill_sent;
                    }
                },
                .kill_sent => {},
            }
            i += 1;
        }
    }

    fn pollChildStatus(_: *PtyManager, sess: *PtySession) void {
        const pid: std.posix.pid_t, const open_fd: ?std.posix.fd_t = switch (sess.lifecycle) {
            .running => |a| .{ a.pid, a.master_fd },
            .fd_closed_awaiting_exit => |p| .{ p, null },
            .exited => return,
        };
        if (pid <= 0) return;
        var status: c_int = 0;
        const w = waitpid(pid, &status, WNOHANG);
        if (w == pid) {
            sess.lifecycle = .{ .exited = .{
                .pid = pid,
                .exit_code = decodeWaitStatus(status),
                .notified = false,
                .draining_fd = open_fd,
            } };
        } else if (w < 0) {
            sess.lifecycle = .{ .exited = .{
                .pid = pid,
                .exit_code = null,
                .notified = false,
                .draining_fd = open_fd,
            } };
        }
    }

    pub fn encodeSessionListJson(self: *const PtyManager, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("ok") catch return error.OutOfMemory;
        jw.write(true) catch return error.OutOfMemory;
        jw.objectField("maxSessions") catch return error.OutOfMemory;
        jw.write(max_sessions) catch return error.OutOfMemory;
        jw.objectField("sessions") catch return error.OutOfMemory;
        jw.beginArray() catch return error.OutOfMemory;
        for (self.sessions.items) |sess| {
            writeSessionObject(&jw, sess) catch return error.OutOfMemory;
        }
        jw.endArray() catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
        return allocator.dupe(u8, out.written());
    }

    pub fn encodeSessionResponseJson(allocator: Allocator, sess: *const PtySession) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("ok") catch return error.OutOfMemory;
        jw.write(true) catch return error.OutOfMemory;
        jw.objectField("session") catch return error.OutOfMemory;
        writeSessionObject(&jw, sess) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
        return allocator.dupe(u8, out.written());
    }

    pub fn encodeHelloEventJson(allocator: Allocator, sess: *const PtySession) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("type") catch return error.OutOfMemory;
        jw.write("hello") catch return error.OutOfMemory;
        jw.objectField("session") catch return error.OutOfMemory;
        writeSessionObject(&jw, sess) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
        return allocator.dupe(u8, out.written());
    }

    pub fn encodePortsEventJson(allocator: Allocator, sess: *const PtySession) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("type") catch return error.OutOfMemory;
        jw.write("ports") catch return error.OutOfMemory;
        jw.objectField("sessionId") catch return error.OutOfMemory;
        jw.write(sess.id) catch return error.OutOfMemory;
        jw.objectField("detectedPorts") catch return error.OutOfMemory;
        writePortsArray(&jw, sess.ports.items) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
        return allocator.dupe(u8, out.written());
    }
};

fn writePortsArray(jw: *std.json.Stringify, ports: []const DetectedPort) !void {
    try jw.beginArray();
    for (ports) |p| {
        try jw.beginObject();
        try jw.objectField("port");
        try jw.write(p.port);
        try jw.objectField("url");
        try jw.write(p.url);
        try jw.objectField("detectedAtMs");
        try jw.write(p.detected_at_ms);
        try jw.endObject();
    }
    try jw.endArray();
}

fn writeSessionObject(jw: *std.json.Stringify, sess: *const PtySession) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(sess.id);
    try jw.objectField("title");
    try jw.write(sess.title);
    try jw.objectField("cwd");
    try jw.write(sess.cwd);
    try jw.objectField("shell");
    try jw.write(sess.shell);
    try jw.objectField("cols");
    try jw.write(sess.cols);
    try jw.objectField("rows");
    try jw.write(sess.rows);
    try jw.objectField("pid");
    try jw.write(sess.childPid());
    try jw.objectField("alive");
    try jw.write(sess.isAlive());
    try jw.objectField("exitCode");
    try jw.write(sess.exitCode());
    try jw.objectField("controller");
    try jw.write(sess.controller.asSlice());
    try jw.objectField("detectedPorts");
    try writePortsArray(jw, sess.ports.items);
    try jw.objectField("createdAtMs");
    try jw.write(sess.created_at_ms);
    try jw.objectField("lastActivity");
    try jw.write(sess.last_activity_ms);
    try jw.objectField("scrollbackBytes");
    try jw.write(sess.scrollback.len);
    try jw.endObject();
}

pub fn isValidSessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 32) return false;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

pub fn clampCols(cols: u16) u16 {
    if (cols == 0) return default_cols;
    return std.math.clamp(cols, min_cols, max_cols);
}

pub fn clampRows(rows: u16) u16 {
    if (rows == 0) return default_rows;
    return std.math.clamp(rows, min_rows, max_rows);
}

fn hasControlChars(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

fn isAllowedShellPath(path: []const u8) bool {
    const allowed = [_][]const u8{
        "/bin/bash",
        "/usr/bin/bash",
        "/bin/zsh",
        "/usr/bin/zsh",
        "/usr/bin/fish",
        "/bin/sh",
        "/usr/bin/sh",
    };
    for (allowed) |a| {
        if (std.mem.eql(u8, path, a)) return true;
    }
    return false;
}

fn dupeZAlloc(allocator: Allocator, s: []const u8) Allocator.Error![:0]u8 {
    const out = try allocator.allocSentinel(u8, s.len, 0);
    @memcpy(out, s);
    return out;
}

fn isExecutableFile(path: [*:0]const u8) bool {
    return access(path, X_OK) == 0;
}

fn resolveAllowedShell(allocator: Allocator, requested: ?[]const u8) error{ InvalidShell, OutOfMemory }![]u8 {
    if (requested) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            if (!isAllowedShellPath(trimmed)) return error.InvalidShell;
            const z = try dupeZAlloc(allocator, trimmed);
            defer allocator.free(z);
            if (!isExecutableFile(z.ptr)) return error.InvalidShell;
            return allocator.dupe(u8, trimmed);
        }
    }
    if (getenv("SHELL")) |env_sh_z| {
        const env_sh = std.mem.span(env_sh_z);
        if (isAllowedShellPath(env_sh) and isExecutableFile(env_sh_z)) {
            return allocator.dupe(u8, env_sh);
        }
    }
    const fallbacks = [_][:0]const u8{ "/bin/bash", "/usr/bin/bash", "/bin/sh" };
    for (fallbacks) |fb| {
        if (isExecutableFile(fb.ptr)) {
            return allocator.dupe(u8, fb);
        }
    }
    return error.InvalidShell;
}

fn appendEnvPair(allocator: Allocator, list: *std.ArrayList([:0]u8), key: []const u8, val: []const u8) Allocator.Error!void {
    const pair = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ key, val }, 0);
    errdefer allocator.free(pair);
    try list.ensureUnusedCapacity(allocator, 1);
    list.appendAssumeCapacity(pair);
}

fn appendHostEnvIfPresent(allocator: Allocator, list: *std.ArrayList([:0]u8), key: [:0]const u8, fallback: ?[]const u8) Allocator.Error!void {
    if (getenv(key.ptr)) |v_z| {
        const v = std.mem.span(v_z);
        if (v.len > 0) {
            try appendEnvPair(allocator, list, key, v);
            return;
        }
    }
    if (fallback) |fb| {
        try appendEnvPair(allocator, list, key, fb);
    }
}

fn buildAllowlistedEnv(allocator: Allocator, list: *std.ArrayList([:0]u8), cwd: []const u8, shell: []const u8) Allocator.Error!void {
    try appendHostEnvIfPresent(allocator, list, "HOME", "/tmp");
    try appendHostEnvIfPresent(allocator, list, "USER", null);
    try appendHostEnvIfPresent(allocator, list, "LOGNAME", null);
    try appendHostEnvIfPresent(allocator, list, "PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
    try appendHostEnvIfPresent(allocator, list, "LANG", "C.UTF-8");
    try appendHostEnvIfPresent(allocator, list, "LC_ALL", null);
    try appendHostEnvIfPresent(allocator, list, "TMPDIR", null);
    try appendEnvPair(allocator, list, "SHELL", shell);
    try appendEnvPair(allocator, list, "PWD", cwd);
    try appendEnvPair(allocator, list, "TERM", "xterm-256color");
    try appendEnvPair(allocator, list, "COLORTERM", "truecolor");
    try appendEnvPair(allocator, list, "TERM_PROGRAM", "ghostty");
    try appendEnvPair(allocator, list, "TERM_PROGRAM_VERSION", "0.4.0");
}

fn setNonBlocking(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        _ = std.c.fcntl(fd, std.posix.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true })));
    }
}

fn setCloseOnExec(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFD, @as(c_int, 0));
    if (flags >= 0) {
        _ = std.c.fcntl(fd, std.posix.F.SETFD, flags | std.posix.FD_CLOEXEC);
    }
}

fn signalProcessGroup(pid: std.posix.pid_t, sig: std.posix.SIG) void {
    if (pid <= 0) return;
    std.posix.kill(-pid, sig) catch {};
}

fn decodeWaitStatus(status: c_int) i32 {
    const u: u32 = @bitCast(status);
    if ((u & 0x7f) == 0) {
        return @intCast((u >> 8) & 0xff);
    }
    return 128 + @as(i32, @intCast(u & 0x7f));
}

fn resetChildSignals() void {
    const sigs = [_]std.posix.SIG{
        std.posix.SIG.PIPE,
        std.posix.SIG.HUP,
        std.posix.SIG.INT,
        std.posix.SIG.QUIT,
        std.posix.SIG.TSTP,
        std.posix.SIG.CHLD,
        std.posix.SIG.TERM,
    };
    const dfl = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (sigs) |sig| {
        std.posix.sigaction(sig, &dfl, null);
    }
}

fn closeInheritedFdsFrom(start_fd: c_int) void {
    if (comptime builtin.os.tag == .linux) {
        const rc = std.os.linux.syscall3(.close_range, @intCast(start_fd), std.math.maxInt(u32), 0);
        if (@as(isize, @bitCast(rc)) == 0) return;
    }
    var fd: c_int = start_fd;
    while (fd < 1024) : (fd += 1) {
        _ = std.c.close(fd);
    }
}

test "ScrollbackRing wraps cleanly and preserves chronological order" {
    const allocator = std.testing.allocator;
    var ring = try ScrollbackRing.init(allocator, 8);
    defer ring.deinit(allocator);

    ring.append("abcd");
    {
        const snap = try ring.copySnapshot(allocator);
        defer allocator.free(snap);
        try std.testing.expectEqualStrings("abcd", snap);
    }

    ring.append("efghij");
    {
        const snap = try ring.copySnapshot(allocator);
        defer allocator.free(snap);
        try std.testing.expectEqualStrings("cdefghij", snap);
    }

    ring.append("0123456789XY");
    {
        const snap = try ring.copySnapshot(allocator);
        defer allocator.free(snap);
        try std.testing.expectEqualStrings("456789XY", snap);
    }
}

test "PortScanner strips ANSI codes and detects local listening URLs" {
    const allocator = std.testing.allocator;
    var scanner = PortScanner{};
    var ports: std.ArrayList(DetectedPort) = .empty;
    defer {
        for (ports.items) |p| allocator.free(p.url);
        ports.deinit(allocator);
    }

    const chunk1 = "  \x1b[32m➜\x1b[0m  Local:   \x1b[36mhttp://localhost:5173/app\x1b[0m\r\n";
    const changed1 = try scanner.feed(allocator, chunk1, &ports, 1000);
    try std.testing.expect(changed1);
    try std.testing.expectEqual(@as(usize, 1), ports.items.len);
    try std.testing.expectEqual(@as(u16, 5173), ports.items[0].port);
    try std.testing.expectEqualStrings("http://127.0.0.1:5173/app", ports.items[0].url);

    const chunk2 = "Listening on 0.0.0.0:8080 and 127.0.0.1:5173/app\n";
    const changed2 = try scanner.feed(allocator, chunk2, &ports, 2000);
    try std.testing.expect(changed2);
    try std.testing.expectEqual(@as(usize, 2), ports.items.len);
    try std.testing.expectEqual(@as(u16, 8080), ports.items[1].port);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", ports.items[1].url);
}

test "PtyManager enforces cwd containment and readonly_hat block" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.testing.io;

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPath(io, &root_buf);
    const root = try allocator.dupe(u8, root_buf[0..root_len]);
    const roots = try allocator.alloc([]u8, 1);
    roots[0] = root;
    const ctx = web_dock.WorkspaceContext{
        .roots = roots,
        .assistant_dir = null,
        .home_dir = null,
    };
    defer ctx.deinit(allocator);

    var mgr = PtyManager.init(allocator);
    defer mgr.deinit();

    try std.testing.expectError(error.ReadonlyHat, mgr.spawn(io, &ctx, .{ .readonly = true }, 100));
    try std.testing.expectError(error.ForbiddenPath, mgr.spawn(io, &ctx, .{ .cwd = "/etc" }, 100));
    try std.testing.expectError(error.ForbiddenPath, mgr.spawn(io, &ctx, .{ .cwd = "../escape" }, 100));
}

test "PtyManager spawns real PTY, echoes output, resizes TIOCSWINSZ, replays scrollback, and reaps with zero zombies" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.testing.io;

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPath(io, &root_buf);
    const root = try allocator.dupe(u8, root_buf[0..root_len]);
    const roots = try allocator.alloc([]u8, 1);
    roots[0] = root;
    const ctx = web_dock.WorkspaceContext{
        .roots = roots,
        .assistant_dir = null,
        .home_dir = null,
    };
    defer ctx.deinit(allocator);

    var mgr = PtyManager.init(allocator);
    defer mgr.deinit();

    const sess = try mgr.spawn(io, &ctx, .{
        .cols = 90,
        .rows = 28,
        .title = "test-pty",
    }, 1000);
    const pid = sess.childPid();
    try std.testing.expect(sess.isAlive());
    const master_fd = sess.masterFd() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 90), sess.cols);
    try std.testing.expectEqual(@as(u16, 28), sess.rows);

    try std.testing.expect(mgr.resize(sess.id, 120, 36, 1100) != null);
    var actual_ws: std.posix.winsize = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.ioctl(master_fd, std.posix.T.IOCGWINSZ, &actual_ws));
    try std.testing.expectEqual(@as(u16, 120), actual_ws.col);
    try std.testing.expectEqual(@as(u16, 36), actual_ws.row);

    const cmd = "printf 'PTY_BRIDGE_%s\\n' LIVE_OK >/dev/tty && echo Listening http://127.0.0.1:5173 && echo TERM_PROGRAM=$TERM_PROGRAM\n";
    try std.testing.expect(mgr.enqueueInput(sess, cmd, 1200));

    var read_buf: [4096]u8 = undefined;
    var found_marker = false;
    var found_ghostty_env = false;
    var attempts: usize = 0;
    while (attempts < 80) : (attempts += 1) {
        const cur_fd = sess.masterFd() orelse break;
        var pfd = [_]std.posix.pollfd{.{ .fd = cur_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&pfd, 25) catch 0;
        const rr = mgr.readOutput(sess, &read_buf, 1300 + @as(i64, @intCast(attempts * 10)));
        if (rr.len > 0) {
            const snap = try sess.scrollback.copySnapshot(allocator);
            defer allocator.free(snap);
            if (std.mem.indexOf(u8, snap, "PTY_BRIDGE_LIVE_OK") != null) found_marker = true;
            if (std.mem.indexOf(u8, snap, "TERM_PROGRAM=ghostty") != null) found_ghostty_env = true;
            if (found_marker and found_ghostty_env and sess.ports.items.len > 0) break;
        }
    }
    try std.testing.expect(found_marker);
    try std.testing.expect(found_ghostty_env);
    try std.testing.expect(sess.ports.items.len >= 1);
    try std.testing.expectEqual(@as(u16, 5173), sess.ports.items[0].port);

    try std.testing.expect(mgr.setController(sess.id, .agent, 1500) != null);
    try std.testing.expectEqual(Controller.agent, sess.controller);

    const id_copy = try allocator.dupe(u8, sess.id);
    defer allocator.free(id_copy);
    try std.testing.expect(mgr.deleteSession(id_copy, 2000));
    try std.testing.expect(mgr.findById(id_copy) == null);

    var reap_wait: usize = 0;
    while (reap_wait < 40 and mgr.reaping.items.len > 0) : (reap_wait += 1) {
        mgr.housekeep(2000 + @as(i64, @intCast(reap_wait * 100)));
        var ts = std.posix.timespec{ .sec = 0, .nsec = 15_000_000 };
        _ = std.c.nanosleep(&ts, null);
    }
    try std.testing.expectEqual(@as(usize, 0), mgr.reaping.items.len);
    var status: c_int = 0;
    try std.testing.expectEqual(@as(std.posix.pid_t, -1), waitpid(pid, &status, WNOHANG));
}

test "PtyLifecycle transitions cleanly from running to exited with exit code and closes master FD" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.testing.io;

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPath(io, &root_buf);
    const root = try allocator.dupe(u8, root_buf[0..root_len]);
    const roots = try allocator.alloc([]u8, 1);
    roots[0] = root;
    const ctx = web_dock.WorkspaceContext{
        .roots = roots,
        .assistant_dir = null,
        .home_dir = null,
    };
    defer ctx.deinit(allocator);

    var mgr = PtyManager.init(allocator);
    defer mgr.deinit();

    const sess = try mgr.spawn(io, &ctx, .{ .title = "exit-lifecycle" }, 1000);
    const raw_fd = sess.masterFd() orelse return error.TestUnexpectedResult;
    try std.testing.expect(sess.lifecycle == .running);
    try std.testing.expect(mgr.enqueueInput(sess, "exit 42\n", 1010));

    var read_buf: [4096]u8 = undefined;
    var attempts: usize = 0;
    while (attempts < 100 and (sess.isAlive() or sess.masterFd() != null)) : (attempts += 1) {
        if (sess.masterFd()) |fd| {
            var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.posix.poll(&pfd, 25) catch 0;
            _ = mgr.readOutput(sess, &read_buf, 1100 + @as(i64, @intCast(attempts * 10)));
        } else {
            var ts = std.posix.timespec{ .sec = 0, .nsec = 15_000_000 };
            _ = std.c.nanosleep(&ts, null);
        }
        mgr.housekeep(1100 + @as(i64, @intCast(attempts * 10)));
    }

    try std.testing.expect(sess.lifecycle == .exited);
    try std.testing.expect(!sess.isAlive());
    try std.testing.expect(sess.masterFd() == null);
    try std.testing.expectEqual(@as(?i32, 42), sess.exitCode());
    try std.testing.expect(sess.isExitedUnnotified());
    sess.markExitedNotified();
    try std.testing.expect(!sess.isExitedUnnotified());

    try std.testing.expect(!mgr.enqueueInput(sess, "nope\n", 3000));
    const fd_check = std.c.fcntl(raw_fd, std.posix.F.GETFD);
    try std.testing.expect(fd_check < 0);
}

test "PtyManager.spawn pre-allocates before fork so OOM never orphans a child process" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.testing.io;

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPath(io, &root_buf);
    const root = try std.testing.allocator.dupe(u8, root_buf[0..root_len]);
    const roots = try std.testing.allocator.alloc([]u8, 1);
    roots[0] = root;
    const ctx = web_dock.WorkspaceContext{
        .roots = roots,
        .assistant_dir = null,
        .home_dir = null,
    };
    defer ctx.deinit(std.testing.allocator);

    var fail_index: usize = 0;
    while (fail_index < 128) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_index,
        });
        var mgr = PtyManager.init(failing.allocator());
        defer mgr.deinit();

        const res = mgr.spawn(io, &ctx, .{ .title = "oom-test" }, 1000);
        if (res) |_| {
            try std.testing.expectEqual(@as(usize, 1), mgr.sessions.items.len);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 0), mgr.sessions.items.len);
            try std.testing.expectEqual(@as(usize, 0), mgr.reaping.items.len);
        }
    }
}

test "PtyManager.pruneOldestExited removes oldest exited session and returns its id" {
    const allocator = std.testing.allocator;
    var mgr = PtyManager.init(allocator);
    defer mgr.deinit();

    const makeExited = struct {
        fn run(alloc: Allocator, id: []const u8) !*PtySession {
            const s = try alloc.create(PtySession);
            errdefer alloc.destroy(s);
            const id_c = try alloc.dupe(u8, id);
            errdefer alloc.free(id_c);
            const title_c = try alloc.dupe(u8, "sh");
            errdefer alloc.free(title_c);
            const cwd_c = try alloc.dupe(u8, "/tmp");
            errdefer alloc.free(cwd_c);
            const shell_c = try alloc.dupe(u8, "/bin/sh");
            errdefer alloc.free(shell_c);
            const ring = try ScrollbackRing.init(alloc, 64);
            s.* = .{
                .id = id_c,
                .title = title_c,
                .cwd = cwd_c,
                .shell = shell_c,
                .cols = 80,
                .rows = 24,
                .lifecycle = .{ .exited = .{ .pid = 1, .exit_code = 0, .notified = true } },
                .created_at_ms = 100,
                .last_activity_ms = 100,
                .scrollback = ring,
            };
            return s;
        }
    }.run;

    try mgr.sessions.ensureUnusedCapacity(allocator, 2);
    mgr.sessions.appendAssumeCapacity(try makeExited(allocator, "pty_1"));
    mgr.sessions.appendAssumeCapacity(try makeExited(allocator, "pty_2"));

    var id_buf: [32]u8 = undefined;
    const pruned = mgr.pruneOldestExited(&id_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("pty_1", pruned);
    try std.testing.expect(mgr.findById("pty_1") == null);
    try std.testing.expect(mgr.findById("pty_2") != null);
}
