const std = @import("std");
const tool_card_mod = @import("../tui/tool_card.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ToolCard = tool_card_mod.ToolCard;
const ToolState = tool_card_mod.ToolState;

pub const env_var_name = "SIMPLEX_EVENT_SOCKET";

pub const EventKind = enum {
    started,
    finished,
};

pub const NestedToolEvent = struct {
    kind: EventKind,
    card: ToolCard,

    pub fn deinit(self: NestedToolEvent, allocator: Allocator) void {
        self.card.deinit(allocator);
    }
};

var next_socket_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(1);

const max_clients: usize = 4;
const max_line_bytes: usize = 256 * 1024;

const ClientSlot = struct {
    fd: std.posix.fd_t,
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *ClientSlot, allocator: Allocator) void {
        _ = std.c.close(self.fd);
        self.buf.deinit(allocator);
    }
};

fn setNonBlocking(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFL);
    if (flags < 0) return;
    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
    _ = std.c.fcntl(fd, std.posix.F.SETFL, flags | nonblock);
}

fn unlinkPath(path: []const u8) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= path_buf.len) return;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(path_buf[0..path.len :0]);
    _ = std.c.unlink(path_z);
}

fn chmodOwnerOnly(path: []const u8) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= path_buf.len) return;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(path_buf[0..path.len :0]);
    _ = std.c.chmod(path_z, 0o600);
}

pub const EventServer = struct {
    allocator: Allocator,
    io: Io,
    path: []u8,
    listen_fd: std.posix.fd_t,
    clients: [max_clients]?ClientSlot = @splat(null),

    pub fn init(allocator: Allocator, io: Io) !EventServer {
        const pid = std.c.getpid();
        const seq = next_socket_seq.fetchAdd(1, .monotonic);
        const path = try std.fmt.allocPrint(allocator, "/tmp/simplex-ev-{d}-{d}.sock", .{ pid, seq });
        errdefer allocator.free(path);

        unlinkPath(path);
        const addr = try std.Io.net.UnixAddress.init(path);
        const server = try addr.listen(io, .{ .kernel_backlog = 8 });
        errdefer {
            _ = std.c.close(server.socket.handle);
            unlinkPath(path);
        }

        chmodOwnerOnly(path);
        setNonBlocking(server.socket.handle);

        return .{
            .allocator = allocator,
            .io = io,
            .path = path,
            .listen_fd = server.socket.handle,
        };
    }

    pub fn deinit(self: *EventServer) void {
        for (&self.clients) |*slot| {
            if (slot.*) |*client| {
                client.deinit(self.allocator);
                slot.* = null;
            }
        }
        _ = std.c.close(self.listen_fd);
        unlinkPath(self.path);
        self.allocator.free(self.path);
    }

    pub fn socketPath(self: *const EventServer) []const u8 {
        return self.path;
    }

    pub fn appendPollFds(self: *const EventServer, fds: []std.posix.pollfd, start_len: usize) usize {
        var len = start_len;
        if (len < fds.len) {
            fds[len] = .{ .fd = self.listen_fd, .events = std.posix.POLL.IN, .revents = 0 };
            len += 1;
        }
        for (self.clients) |slot| {
            if (slot) |client| {
                if (len < fds.len) {
                    fds[len] = .{ .fd = client.fd, .events = std.posix.POLL.IN, .revents = 0 };
                    len += 1;
                }
            }
        }
        return len;
    }

    fn acceptPending(self: *EventServer) void {
        while (true) {
            const rc = std.c.accept(self.listen_fd, null, null);
            if (rc < 0) break;
            const client_fd: std.posix.fd_t = @intCast(rc);
            setNonBlocking(client_fd);

            var placed = false;
            for (&self.clients) |*slot| {
                if (slot.* == null) {
                    slot.* = .{ .fd = client_fd };
                    placed = true;
                    break;
                }
            }
            if (!placed) {
                if (self.clients[0]) |*old| {
                    old.deinit(self.allocator);
                }
                self.clients[0] = .{ .fd = client_fd };
            }
        }
    }

    pub fn drainEvents(self: *EventServer, out: *std.ArrayList(NestedToolEvent)) error{OutOfMemory}!void {
        self.acceptPending();

        var chunk: [4096]u8 = undefined;
        for (&self.clients) |*slot| {
            if (slot.*) |*client| {
                var eof = false;
                while (true) {
                    const n = std.posix.read(client.fd, &chunk) catch |err| switch (err) {
                        error.WouldBlock => break,
                        else => {
                            eof = true;
                            break;
                        },
                    };
                    if (n == 0) {
                        eof = true;
                        break;
                    }
                    if (client.buf.items.len + n <= max_line_bytes) {
                        try client.buf.appendSlice(self.allocator, chunk[0..n]);
                    } else {
                        client.buf.clearRetainingCapacity();
                    }
                }

                while (std.mem.indexOfScalar(u8, client.buf.items, '\n')) |nl| {
                    const line = std.mem.trim(u8, client.buf.items[0..nl], " \t\r\n");
                    if (line.len > 0) {
                        if (decodeEventLine(self.allocator, self.io, line) catch null) |ev| {
                            try out.append(self.allocator, ev);
                        }
                    }
                    const rest_len = client.buf.items.len - (nl + 1);
                    if (rest_len > 0) {
                        std.mem.copyForwards(u8, client.buf.items[0..rest_len], client.buf.items[nl + 1 ..]);
                    }
                    client.buf.items.len = rest_len;
                }

                if (eof) {
                    client.deinit(self.allocator);
                    slot.* = null;
                }
            }
        }
    }
};

pub const EventSender = struct {
    allocator: Allocator,
    io: Io,
    path: []u8,
    fd: ?std.posix.fd_t = null,

    pub fn initFromPath(allocator: Allocator, io: Io, path: []const u8) error{OutOfMemory}!EventSender {
        return .{
            .allocator = allocator,
            .io = io,
            .path = try allocator.dupe(u8, path),
        };
    }

    pub fn initFromEnv(allocator: Allocator, io: Io, env_map: ?*const std.process.Environ.Map) error{OutOfMemory}!?EventSender {
        const env = env_map orelse return null;
        const path = env.get(env_var_name) orelse return null;
        if (path.len == 0) return null;
        return try initFromPath(allocator, io, path);
    }

    pub fn deinit(self: *EventSender) void {
        self.closeFd();
        self.allocator.free(self.path);
    }

    fn closeFd(self: *EventSender) void {
        if (self.fd) |fd| {
            _ = std.c.close(fd);
            self.fd = null;
        }
    }

    fn ensureConnected(self: *EventSender) ?std.posix.fd_t {
        if (self.fd) |fd| return fd;
        const addr = std.Io.net.UnixAddress.init(self.path) catch return null;
        const stream = addr.connect(self.io) catch return null;
        self.fd = stream.socket.handle;
        return self.fd;
    }

    fn writeBytes(fd: std.posix.fd_t, bytes: []const u8) bool {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const rc = std.c.send(fd, bytes.ptr + offset, bytes.len - offset, std.posix.MSG.NOSIGNAL);
            if (rc <= 0) return false;
            offset += @intCast(rc);
        }
        return true;
    }

    pub fn send(self: *EventSender, kind: EventKind, card: ToolCard) void {
        const line = encodeEventLine(self.allocator, kind, card) catch return;
        defer self.allocator.free(line);

        var attempts: usize = 0;
        while (attempts < 2) : (attempts += 1) {
            const fd = self.ensureConnected() orelse return;
            if (writeBytes(fd, line)) return;
            self.closeFd();
        }
    }
};

pub fn encodeEventLine(allocator: Allocator, kind: EventKind, card: ToolCard) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("event") catch return error.OutOfMemory;
    jw.write(switch (kind) {
        .started => "nested_tool_started",
        .finished => "nested_tool_finished",
    }) catch return error.OutOfMemory;
    jw.objectField("tool_name") catch return error.OutOfMemory;
    jw.write(card.tool_name) catch return error.OutOfMemory;
    jw.objectField("reasoning") catch return error.OutOfMemory;
    jw.write(card.reasoning) catch return error.OutOfMemory;
    jw.objectField("command") catch return error.OutOfMemory;
    jw.write(card.command) catch return error.OutOfMemory;
    jw.objectField("output") catch return error.OutOfMemory;
    jw.write(card.output) catch return error.OutOfMemory;
    jw.objectField("state") catch return error.OutOfMemory;
    jw.write(switch (card.state) {
        .running => "running",
        .success => "success",
        .failed => "failed",
    }) catch return error.OutOfMemory;
    if (card.exit_code) |code| {
        jw.objectField("exit_code") catch return error.OutOfMemory;
        jw.write(code) catch return error.OutOfMemory;
    }
    jw.objectField("started_at_ms") catch return error.OutOfMemory;
    jw.write(card.started_at_ms) catch return error.OutOfMemory;
    jw.objectField("elapsed_ms") catch return error.OutOfMemory;
    jw.write(card.elapsed_ms) catch return error.OutOfMemory;
    jw.objectField("depth") catch return error.OutOfMemory;
    jw.write(card.depth) catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn decodeEventLine(allocator: Allocator, io: Io, line: []const u8) !?NestedToolEvent {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;

    const event_s = getString(obj, "event") orelse return null;
    const kind: EventKind = if (std.mem.eql(u8, event_s, "nested_tool_started"))
        .started
    else if (std.mem.eql(u8, event_s, "nested_tool_finished"))
        .finished
    else
        return null;

    const tool_name = try allocator.dupe(u8, getString(obj, "tool_name") orelse "bash");
    errdefer allocator.free(tool_name);
    const reasoning = try allocator.dupe(u8, getString(obj, "reasoning") orelse "");
    errdefer allocator.free(reasoning);
    const command = try allocator.dupe(u8, getString(obj, "command") orelse "");
    errdefer allocator.free(command);
    const output = try allocator.dupe(u8, getString(obj, "output") orelse "");
    errdefer allocator.free(output);

    const state_s = getString(obj, "state") orelse if (kind == .started) "running" else "success";
    const state: ToolState = if (std.mem.eql(u8, state_s, "running"))
        .running
    else if (std.mem.eql(u8, state_s, "failed"))
        .failed
    else
        .success;

    const exit_code: ?i32 = blk: {
        if (obj.get("exit_code")) |v| {
            if (v == .integer) {
                break :blk std.math.cast(i32, v.integer);
            }
        }
        break :blk null;
    };

    const started_at_ms: i64 = blk: {
        if (obj.get("started_at_ms")) |v| {
            if (v == .integer and v.integer > 0) break :blk v.integer;
        }
        break :blk std.Io.Clock.awake.now(io).toMilliseconds();
    };

    const elapsed_ms: u64 = blk: {
        if (obj.get("elapsed_ms")) |v| {
            if (v == .integer and v.integer >= 0) break :blk @intCast(v.integer);
        }
        break :blk 0;
    };

    const depth: u8 = blk: {
        if (obj.get("depth")) |v| {
            if (v == .integer and v.integer >= 0 and v.integer <= 255) break :blk @intCast(v.integer);
        }
        break :blk 1;
    };

    return .{
        .kind = kind,
        .card = .{
            .tool_name = tool_name,
            .reasoning = reasoning,
            .command = command,
            .output = output,
            .state = state,
            .exit_code = exit_code,
            .started_at_ms = started_at_ms,
            .elapsed_ms = elapsed_ms,
            .depth = depth,
        },
    };
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

test "EventServer and EventSender stream nested bash, recall, and mcp ToolCards in order over Unix socket" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var server = try EventServer.init(allocator, io);
    defer server.deinit();

    var sender = try EventSender.initFromPath(allocator, io, server.socketPath());
    defer sender.deinit();

    sender.send(.started, .{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("git status"),
        .command = @constCast("git status --short"),
        .output = @constCast(""),
        .state = .running,
        .started_at_ms = 12345,
        .depth = 1,
    });
    sender.send(.finished, .{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("git status"),
        .command = @constCast("git status --short"),
        .output = @constCast("M src/main.zig"),
        .state = .success,
        .exit_code = 0,
        .started_at_ms = 12345,
        .elapsed_ms = 19,
        .depth = 1,
    });
    sender.send(.finished, .{
        .tool_name = @constCast("mcp"),
        .reasoning = @constCast("demo.echo"),
        .command = @constCast("demo.echo {\"text\":\"hi\"}"),
        .output = @constCast("hi"),
        .state = .success,
        .elapsed_ms = 8,
        .depth = 1,
    });

    var events: std.ArrayList(NestedToolEvent) = .empty;
    defer {
        for (events.items) |ev| ev.deinit(allocator);
        events.deinit(allocator);
    }

    var attempts: usize = 0;
    while (events.items.len < 3 and attempts < 50) : (attempts += 1) {
        var fds: [8]std.posix.pollfd = undefined;
        const n = server.appendPollFds(&fds, 0);
        _ = std.posix.poll(fds[0..n], 20) catch 0;
        try server.drainEvents(&events);
    }

    try std.testing.expectEqual(@as(usize, 3), events.items.len);
    try std.testing.expectEqual(EventKind.started, events.items[0].kind);
    try std.testing.expectEqualStrings("bash", events.items[0].card.tool_name);
    try std.testing.expectEqual(@as(u8, 1), events.items[0].card.depth);
    try std.testing.expectEqual(ToolState.running, events.items[0].card.state);

    try std.testing.expectEqual(EventKind.finished, events.items[1].kind);
    try std.testing.expectEqualStrings("M src/main.zig", events.items[1].card.output);
    try std.testing.expectEqual(@as(?i32, 0), events.items[1].card.exit_code);
    try std.testing.expectEqual(@as(u64, 19), events.items[1].card.elapsed_ms);

    try std.testing.expectEqual(EventKind.finished, events.items[2].kind);
    try std.testing.expectEqualStrings("mcp", events.items[2].card.tool_name);
    try std.testing.expectEqualStrings("hi", events.items[2].card.output);
}
