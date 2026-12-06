const std = @import("std");
const codemode_mod = @import("../agent/codemode.zig");
const tool_card_mod = @import("../tui/tool_card.zig");
const WakePipe = @import("../tui/wake_pipe.zig").WakePipe;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ToolCard = tool_card_mod.ToolCard;
const ToolState = tool_card_mod.ToolState;

pub const worker_env_var_name = "SIMPLEX_ACP_WORKER_SOCKET";

pub const env_var_name = "SIMPLEX_EVENT_SOCKET";
pub const delegate_env_var_name = "SIMPLEX_DELEGATE_SOCKET";
pub const shell_job_env_var_name = "SIMPLEX_SHELL_JOB_SOCKET";

pub const EventKind = enum {
    started,
    finished,
    delegation_queued,
};

pub const NestedToolEvent = struct {
    kind: EventKind,
    card: ToolCard = .{
        .tool_name = "",
        .reasoning = "",
        .command = "",
        .output = "",
        .state = .success,
        .started_at_ms = 0,
        .elapsed_ms = 0,
    },
    queued: ?codemode_mod.DelegationQueued = null,

    pub fn deinit(self: NestedToolEvent, allocator: Allocator) void {
        if (self.kind == .delegation_queued) {
            if (self.queued) |q| q.deinit(allocator);
            return;
        }
        self.card.deinit(allocator);
    }
};

var next_socket_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(1);

const max_clients: usize = 4;
const max_line_bytes: usize = 256 * 1024;
const event_write_timeout_ms: i32 = 1_000;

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

    fn writeBytes(io: Io, fd: std.posix.fd_t, bytes: []const u8, timeout_ms: i32) bool {
        const deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline_ms) return false;
            const flags = std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT;
            const rc = std.c.send(fd, bytes.ptr + offset, bytes.len - offset, flags);
            if (rc > 0) {
                offset += @intCast(rc);
                continue;
            }
            if (rc == 0) return false;
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => if (!waitWritable(io, fd, deadline_ms)) return false,
                else => return false,
            }
        }
        return true;
    }

    fn waitWritable(io: Io, fd: std.posix.fd_t, deadline_ms: i64) bool {
        var pfds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
        while (true) {
            const remaining_ms = deadline_ms - std.Io.Clock.awake.now(io).toMilliseconds();
            if (remaining_ms <= 0) return false;
            const ready = std.c.poll(&pfds, pfds.len, @intCast(remaining_ms));
            if (ready < 0 and std.c.errno(ready) == .INTR) continue;
            const failed = std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL;
            return ready > 0 and (pfds[0].revents & failed) == 0 and (pfds[0].revents & std.posix.POLL.OUT) != 0;
        }
    }

    fn sendLine(self: *EventSender, line: []const u8) void {
        var attempts: usize = 0;
        while (attempts < 2) : (attempts += 1) {
            const fd = self.ensureConnected() orelse return;
            if (writeBytes(self.io, fd, line, event_write_timeout_ms)) return;
            self.closeFd();
        }
    }

    pub fn send(self: *EventSender, kind: EventKind, card: ToolCard) void {
        const line = encodeEventLine(self.allocator, kind, card) catch return;
        defer self.allocator.free(line);
        self.sendLine(line);
    }

    pub fn sendDelegationQueued(self: *EventSender, queued: codemode_mod.DelegationQueued) void {
        const line = encodeDelegationQueuedLine(self.allocator, queued) catch return;
        defer self.allocator.free(line);
        self.sendLine(line);
    }
};

pub fn encodeDelegationQueuedLine(allocator: Allocator, queued: codemode_mod.DelegationQueued) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("event") catch return error.OutOfMemory;
    jw.write("delegation_queued") catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    jw.write(queued.id) catch return error.OutOfMemory;
    jw.objectField("numeric_id") catch return error.OutOfMemory;
    jw.write(queued.numeric_id) catch return error.OutOfMemory;
    jw.objectField("title") catch return error.OutOfMemory;
    jw.write(queued.title) catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn encodeEventLine(allocator: Allocator, kind: EventKind, card: ToolCard) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("event") catch return error.OutOfMemory;
    jw.write(switch (kind) {
        .started => "nested_tool_started",
        .finished => "nested_tool_finished",
        .delegation_queued => "delegation_queued",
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
    if (std.mem.eql(u8, event_s, "delegation_queued")) {
        const id_s = getString(obj, "id") orelse return null;
        const title_s = getString(obj, "title") orelse "";
        const num_val = obj.get("numeric_id") orelse return null;
        if (num_val != .integer or num_val.integer < 0) return null;
        const id_copy = try allocator.dupe(u8, id_s);
        errdefer allocator.free(id_copy);
        const title_copy = try allocator.dupe(u8, title_s);
        return .{
            .kind = .delegation_queued,
            .queued = .{
                .id = id_copy,
                .numeric_id = @intCast(num_val.integer),
                .title = title_copy,
            },
        };
    }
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

const max_delegate_rpc_bytes: usize = 2 * 1024 * 1024;
const delegate_rpc_timeout_ms: i32 = 30_000;

fn readLineWithTimeout(allocator: Allocator, io: Io, fd: std.posix.fd_t, timeout_ms: ?i64, stopping: ?*const std.atomic.Value(bool)) !?[]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    const deadline_ms: ?i64 = if (timeout_ms) |limit| std.Io.Clock.awake.now(io).toMilliseconds() + limit else null;

    while (true) {
        if (stopping) |flag| if (flag.load(.acquire)) {
            buf.deinit(allocator);
            return null;
        };
        if (std.mem.indexOfScalar(u8, buf.items, '\n')) |nl| {
            const line = try allocator.dupe(u8, std.mem.trim(u8, buf.items[0..nl], " \t\r\n"));
            buf.deinit(allocator);
            return line;
        }
        const wait_ms: i32 = if (deadline_ms) |deadline| blk: {
            const remaining = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
            if (remaining <= 0) {
                buf.deinit(allocator);
                return null;
            }
            break :blk @intCast(@min(remaining, 100));
        } else 100;
        var pfds = [1]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfds, wait_ms) catch 0;
        if (ready == 0) continue;

        const n = std.posix.read(fd, &chunk) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => {
                buf.deinit(allocator);
                return null;
            },
        };
        if (n == 0) break;
        if (buf.items.len + n > max_delegate_rpc_bytes) {
            buf.deinit(allocator);
            return null;
        }
        try buf.appendSlice(allocator, chunk[0..n]);
    }

    if (buf.items.len == 0) {
        buf.deinit(allocator);
        return null;
    }
    const line = try allocator.dupe(u8, std.mem.trim(u8, buf.items, " \t\r\n"));
    buf.deinit(allocator);
    return line;
}

fn encodeDelegationResponse(allocator: Allocator, result: codemode_mod.DelegationCallResult) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    switch (result) {
        .json => |buf| {
            jw.objectField("kind") catch return error.OutOfMemory;
            jw.write("json") catch return error.OutOfMemory;
            jw.objectField("json") catch return error.OutOfMemory;
            jw.write(buf) catch return error.OutOfMemory;
        },
        .started => |started| {
            jw.objectField("kind") catch return error.OutOfMemory;
            jw.write("started") catch return error.OutOfMemory;
            jw.objectField("json") catch return error.OutOfMemory;
            jw.write(started.json) catch return error.OutOfMemory;
            jw.objectField("queued") catch return error.OutOfMemory;
            jw.beginObject() catch return error.OutOfMemory;
            jw.objectField("id") catch return error.OutOfMemory;
            jw.write(started.queued.id) catch return error.OutOfMemory;
            jw.objectField("numeric_id") catch return error.OutOfMemory;
            jw.write(started.queued.numeric_id) catch return error.OutOfMemory;
            jw.objectField("title") catch return error.OutOfMemory;
            jw.write(started.queued.title) catch return error.OutOfMemory;
            jw.endObject() catch return error.OutOfMemory;
        },
        .err => |err_res| {
            jw.objectField("kind") catch return error.OutOfMemory;
            jw.write("err") catch return error.OutOfMemory;
            jw.objectField("message") catch return error.OutOfMemory;
            jw.write(err_res.message) catch return error.OutOfMemory;
            jw.objectField("is_type_error") catch return error.OutOfMemory;
            jw.write(err_res.is_type_error) catch return error.OutOfMemory;
        },
    }
    jw.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn freeDelegationResult(allocator: Allocator, result: codemode_mod.DelegationCallResult) void {
    switch (result) {
        .json => |buf| allocator.free(buf),
        .started => |started| {
            allocator.free(started.json);
            started.queued.deinit(allocator);
        },
        .err => |err_res| allocator.free(err_res.message),
    }
}

fn decodeDelegationResponse(allocator: Allocator, line: []const u8) error{OutOfMemory}!codemode_mod.DelegationCallResult {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = .{ .message = try allocator.dupe(u8, "invalid delegation bridge response") } },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .err = .{ .message = try allocator.dupe(u8, "invalid delegation bridge response") } };
    }
    const obj = parsed.value.object;
    const kind = getString(obj, "kind") orelse {
        return .{ .err = .{ .message = try allocator.dupe(u8, "invalid delegation bridge response") } };
    };
    if (std.mem.eql(u8, kind, "json")) {
        const json_s = getString(obj, "json") orelse "null";
        return .{ .json = try allocator.dupe(u8, json_s) };
    }
    if (std.mem.eql(u8, kind, "started")) {
        const json_s = getString(obj, "json") orelse "{}";
        const q_val = obj.get("queued") orelse return .{ .err = .{ .message = try allocator.dupe(u8, "missing queued metadata") } };
        if (q_val != .object) return .{ .err = .{ .message = try allocator.dupe(u8, "invalid queued metadata") } };
        const q_obj = q_val.object;
        const id_s = getString(q_obj, "id") orelse "";
        const title_s = getString(q_obj, "title") orelse "";
        const num_val = q_obj.get("numeric_id") orelse return .{ .err = .{ .message = try allocator.dupe(u8, "missing queued numeric_id") } };
        if (num_val != .integer or num_val.integer < 0) return .{ .err = .{ .message = try allocator.dupe(u8, "invalid queued numeric_id") } };
        const json_copy = try allocator.dupe(u8, json_s);
        errdefer allocator.free(json_copy);
        const id_copy = try allocator.dupe(u8, id_s);
        errdefer allocator.free(id_copy);
        const title_copy = try allocator.dupe(u8, title_s);
        return .{ .started = .{
            .json = json_copy,
            .queued = .{
                .id = id_copy,
                .numeric_id = @intCast(num_val.integer),
                .title = title_copy,
            },
        } };
    }
    if (std.mem.eql(u8, kind, "err")) {
        const msg_s = getString(obj, "message") orelse "delegation call failed";
        const is_type_error = if (obj.get("is_type_error")) |v| (v == .bool and v.bool) else false;
        return .{ .err = .{
            .message = try allocator.dupe(u8, msg_s),
            .is_type_error = is_type_error,
        } };
    }
    return .{ .err = .{ .message = try allocator.dupe(u8, "unknown delegation bridge response") } };
}

pub const DelegationServer = struct {
    allocator: Allocator,
    io: Io,
    bridge: codemode_mod.DelegationBridge,
    path: []u8,
    listen_fd: std.posix.fd_t,
    wake: WakePipe,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    deadline_ms: ?i64 = null,

    pub fn init(allocator: Allocator, io: Io, bridge: codemode_mod.DelegationBridge) !*DelegationServer {
        return initBounded(allocator, io, bridge, null);
    }

    pub fn initBounded(allocator: Allocator, io: Io, bridge: codemode_mod.DelegationBridge, deadline_ms: ?i64) !*DelegationServer {
        const pid = std.c.getpid();
        const seq = next_socket_seq.fetchAdd(1, .monotonic);
        const path = try std.fmt.allocPrint(allocator, "/tmp/simplex-dlg-{d}-{d}.sock", .{ pid, seq });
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

        const self = try allocator.create(DelegationServer);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .bridge = bridge,
            .deadline_ms = deadline_ms,
            .path = path,
            .listen_fd = server.socket.handle,
            .wake = WakePipe.init(),
        };
        errdefer self.wake.deinit();

        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    pub fn socketPath(self: *const DelegationServer) []const u8 {
        return self.path;
    }

    pub fn deinit(self: *DelegationServer) void {
        self.stopping.store(true, .release);
        self.wake.notify();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        _ = std.c.close(self.listen_fd);
        self.wake.deinit();
        unlinkPath(self.path);
        const allocator = self.allocator;
        allocator.free(self.path);
        allocator.destroy(self);
    }

    fn serveLoop(self: *DelegationServer) void {
        while (!self.stopping.load(.acquire)) {
            var pfds: [2]std.posix.pollfd = undefined;
            pfds[0] = .{ .fd = self.listen_fd, .events = std.posix.POLL.IN, .revents = 0 };
            var count: usize = 1;
            if (self.wake.readFd()) |wfd| {
                pfds[1] = .{ .fd = wfd, .events = std.posix.POLL.IN, .revents = 0 };
                count = 2;
            }
            const ready = std.posix.poll(pfds[0..count], 50) catch 0;
            if (ready == 0) continue;
            if (count == 2 and (pfds[1].revents & std.posix.POLL.IN) != 0) {
                self.wake.drain();
                if (self.stopping.load(.acquire)) break;
            }
            if ((pfds[0].revents & std.posix.POLL.IN) != 0) {
                self.acceptPending();
            }
        }
    }

    fn acceptPending(self: *DelegationServer) void {
        while (!self.stopping.load(.acquire)) {
            const rc = std.c.accept(self.listen_fd, null, null);
            if (rc < 0) break;
            const client_fd: std.posix.fd_t = @intCast(rc);
            defer _ = std.c.close(client_fd);
            self.handleClient(client_fd);
        }
    }

    fn handleClient(self: *DelegationServer, client_fd: std.posix.fd_t) void {
        const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const timeout = if (self.deadline_ms) |deadline| @min(delegate_rpc_timeout_ms, deadline - now) else delegate_rpc_timeout_ms;
        const line = (readLineWithTimeout(self.allocator, self.io, client_fd, timeout, &self.stopping) catch return) orelse return;
        defer self.allocator.free(line);

        const resp_line = self.dispatchRequest(line) catch return;
        defer self.allocator.free(resp_line);
        const write_timeout = if (self.deadline_ms != null) event_write_timeout_ms else delegate_rpc_timeout_ms;
        _ = EventSender.writeBytes(self.io, client_fd, resp_line, write_timeout);
    }

    fn dispatchRequest(self: *DelegationServer, line: []const u8) error{OutOfMemory}![]u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const msg = try self.allocator.dupe(u8, "invalid delegation request");
                defer self.allocator.free(msg);
                return encodeDelegationResponse(self.allocator, .{ .err = .{ .message = msg } });
            },
        };
        defer parsed.deinit();

        if (parsed.value != .object) {
            const msg = try self.allocator.dupe(u8, "invalid delegation request");
            defer self.allocator.free(msg);
            return encodeDelegationResponse(self.allocator, .{ .err = .{ .message = msg } });
        }
        const obj = parsed.value.object;
        const method = getString(obj, "method") orelse {
            const msg = try self.allocator.dupe(u8, "missing delegation method");
            defer self.allocator.free(msg);
            return encodeDelegationResponse(self.allocator, .{ .err = .{ .message = msg } });
        };
        const args: []const std.json.Value = if (obj.get("args")) |av| blk: {
            if (av != .array) {
                return encodeDelegationResponse(self.allocator, .{ .err = .{
                    .message = @constCast("delegation arguments must be an array"),
                    .is_type_error = true,
                } });
            }
            break :blk av.array.items;
        } else &.{};

        const result = try self.bridge.onCall(self.bridge.ctx, self.allocator, method, args);
        defer freeDelegationResult(self.allocator, result);
        return encodeDelegationResponse(self.allocator, result);
    }
};

pub const DelegationClient = struct {
    allocator: Allocator,
    io: Io,
    path: []u8,
    response_timeout_ms: ?i64 = delegate_rpc_timeout_ms,

    pub fn initFromPath(allocator: Allocator, io: Io, path: []const u8) error{OutOfMemory}!DelegationClient {
        return .{
            .allocator = allocator,
            .io = io,
            .path = try allocator.dupe(u8, path),
        };
    }

    pub fn initUnboundedFromPath(allocator: Allocator, io: Io, path: []const u8) error{OutOfMemory}!DelegationClient {
        return .{
            .allocator = allocator,
            .io = io,
            .path = try allocator.dupe(u8, path),
            .response_timeout_ms = null,
        };
    }

    pub fn initFromEnv(allocator: Allocator, io: Io, env_map: ?*const std.process.Environ.Map) error{OutOfMemory}!?DelegationClient {
        return initFromEnvKey(allocator, io, env_map, delegate_env_var_name);
    }

    pub fn initFromEnvKey(allocator: Allocator, io: Io, env_map: ?*const std.process.Environ.Map, key: []const u8) error{OutOfMemory}!?DelegationClient {
        const map = env_map orelse return null;
        const path = map.get(key) orelse return null;
        if (path.len == 0) return null;
        return try initFromPath(allocator, io, path);
    }

    pub fn deinit(self: *DelegationClient) void {
        self.allocator.free(self.path);
    }

    pub fn bridge(self: *DelegationClient) codemode_mod.DelegationBridge {
        return .{
            .ctx = self,
            .onCall = onCall,
        };
    }

    fn onCall(
        raw_ctx: *anyopaque,
        allocator: Allocator,
        method: []const u8,
        args: []const std.json.Value,
    ) error{OutOfMemory}!codemode_mod.DelegationCallResult {
        const self: *DelegationClient = @ptrCast(@alignCast(raw_ctx));

        var req_out: std.Io.Writer.Allocating = .init(allocator);
        defer req_out.deinit();
        var jw = std.json.Stringify{ .writer = &req_out.writer };
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("method") catch return error.OutOfMemory;
        jw.write(method) catch return error.OutOfMemory;
        jw.objectField("args") catch return error.OutOfMemory;
        jw.write(args) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
        req_out.writer.writeByte('\n') catch return error.OutOfMemory;

        const addr = std.Io.net.UnixAddress.init(self.path) catch {
            return .{ .err = .{ .message = try allocator.dupe(u8, "Assistant delegation bridge unavailable") } };
        };
        const stream = addr.connect(self.io) catch {
            return .{ .err = .{ .message = try allocator.dupe(u8, "Assistant delegation bridge unavailable") } };
        };
        const fd = stream.socket.handle;
        defer _ = std.c.close(fd);

        if (!EventSender.writeBytes(self.io, fd, req_out.written(), delegate_rpc_timeout_ms)) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "failed to reach Assistant delegation bridge") } };
        }

        const resp_line = (try readLineWithTimeout(allocator, self.io, fd, self.response_timeout_ms, null)) orelse {
            return .{ .err = .{ .message = try allocator.dupe(u8, "Assistant delegation bridge closed without response") } };
        };
        defer allocator.free(resp_line);

        return decodeDelegationResponse(allocator, resp_line);
    }
};

test "delegation bridge response larger than 64 KiB survives Unix socket backpressure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var outcome: [128 * 1024]u8 = undefined;
    @memset(&outcome, 'x');
    @memcpy(outcome[outcome.len - "End of transcript".len ..], "End of transcript");
    const json = try std.json.Stringify.valueAlloc(allocator, .{ .outcome = outcome[0..] }, .{});
    defer allocator.free(json);
    try std.testing.expect(json.len > 64 * 1024);
    const response = try encodeDelegationResponse(allocator, .{ .json = json });
    defer allocator.free(response);

    var sockets: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
    defer _ = std.c.close(sockets[1]);
    defer _ = std.c.close(sockets[0]);
    const buf_size: c_int = 4096;
    try std.testing.expectEqual(@as(c_int, 0), std.c.setsockopt(sockets[0], std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, &buf_size, @sizeOf(c_int)));
    setNonBlocking(sockets[0]);

    var sent: bool = false;
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(call_io: Io, fd: std.posix.fd_t, bytes: []const u8, complete: *bool) void {
            defer _ = std.c.shutdown(fd, std.c.SHUT.WR);
            complete.* = EventSender.writeBytes(call_io, fd, bytes, 2_000);
        }
    }.run, .{ io, sockets[0], response, &sent });

    var pfds = [_]std.posix.pollfd{.{ .fd = sockets[1], .events = std.posix.POLL.IN, .revents = 0 }};
    const readable = std.posix.poll(&pfds, 1_000) catch 0;
    io.sleep(.fromMilliseconds(25), .awake) catch {};
    const response_line = readLineWithTimeout(allocator, io, sockets[1], 2_000, null);
    writer.join();
    const line = (try response_line) orelse return error.MissingDelegationResponse;
    defer allocator.free(line);
    try std.testing.expect(readable > 0);
    try std.testing.expect(sent);
    const result = try decodeDelegationResponse(allocator, line);
    defer freeDelegationResult(allocator, result);
    try std.testing.expect(result == .json);
    try std.testing.expectEqualStrings(json, result.json);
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
