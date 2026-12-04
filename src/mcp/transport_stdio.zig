const std = @import("std");
const cache_mod = @import("cache.zig");
const config_mod = @import("config.zig");
const protocol = @import("protocol.zig");

const Allocator = std.mem.Allocator;
const CachedTool = cache_mod.CachedTool;
const Io = std.Io;
const ServerConfig = config_mod.ServerConfig;

const default_handshake_timeout_ms: i64 = 15_000;
const max_rpc_line_bytes: usize = 16 * 1024 * 1024;
const stderr_ring_capacity: usize = 4096;

pub const TransportError = error{
    SpawnFailed,
    WriteFailed,
    ServerExited,
    Timeout,
    Cancelled,
    InvalidResponse,
    RpcError,
    UnsupportedTransport,
    OutOfMemory,
};

pub const StdioTransport = struct {
    child: std.process.Child,
    next_id: u64 = 1,
    stdout_buf: std.ArrayList(u8) = .empty,
    stderr_ring: [stderr_ring_capacity]u8 = undefined,
    stderr_len: usize = 0,
    last_error_msg: ?[]u8 = null,
    alive: bool = true,

    pub fn connect(
        allocator: Allocator,
        io: Io,
        server: *const ServerConfig,
        host_environ: ?*const std.process.Environ.Map,
        workspace: ?std.Io.Dir,
        cancelled: *const std.atomic.Value(bool),
    ) TransportError!StdioTransport {
        const cmd = server.command orelse return error.UnsupportedTransport;
        if (cancelled.load(.acquire)) return error.Cancelled;

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, cmd);
        for (server.args) |arg| try argv.append(allocator, arg);

        var env_map_storage: ?std.process.Environ.Map = null;
        defer if (env_map_storage) |*m| m.deinit();

        if (server.env.len > 0) {
            var merged = if (host_environ) |he|
                try he.clone(allocator)
            else
                std.process.Environ.Map.init(allocator);
            errdefer merged.deinit();

            for (server.env) |entry| {
                const expanded = try config_mod.expandEnvTemplate(allocator, entry.value, host_environ);
                defer allocator.free(expanded);
                try merged.put(entry.key, expanded);
            }
            env_map_storage = merged;
        }

        const spawn_cwd: std.process.Child.Cwd = if (workspace) |ws|
            (if (ws.handle != std.Io.Dir.cwd().handle) .{ .dir = ws } else .inherit)
        else
            .inherit;

        const child = std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = spawn_cwd,
            .environ_map = if (env_map_storage) |*m| m else host_environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        }) catch return error.SpawnFailed;

        var transport = StdioTransport{ .child = child };
        errdefer transport.close(allocator, io);

        const init_id = transport.allocId();
        const init_req = try protocol.buildInitializeRequest(allocator, init_id);
        defer allocator.free(init_req);
        const init_res = try transport.exchange(allocator, io, init_req, init_id, default_handshake_timeout_ms, cancelled);
        allocator.free(init_res);

        const notif = try protocol.buildInitializedNotification(allocator);
        defer allocator.free(notif);
        try transport.writeAll(io, notif);

        return transport;
    }

    pub fn close(self: *StdioTransport, allocator: Allocator, io: Io) void {
        if (self.alive) {
            self.alive = false;
            if (self.child.id) |pid| {
                if (pid > 0) {
                    std.posix.kill(-pid, std.posix.SIG.TERM) catch {};
                    io.sleep(.fromMilliseconds(40), .awake) catch {};
                    std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
                }
            }
            self.child.kill(io);
        }
        self.stdout_buf.deinit(allocator);
        if (self.last_error_msg) |m| {
            allocator.free(m);
            self.last_error_msg = null;
        }
    }

    pub fn stderrTail(self: *const StdioTransport) []const u8 {
        return std.mem.trim(u8, self.stderr_ring[0..self.stderr_len], " \t\r\n");
    }

    pub fn listTools(
        self: *StdioTransport,
        allocator: Allocator,
        io: Io,
        timeout_ms: i64,
        cancelled: *const std.atomic.Value(bool),
    ) TransportError![]CachedTool {
        var all: std.ArrayList(CachedTool) = .empty;
        errdefer {
            for (all.items) |t| t.deinit(allocator);
            all.deinit(allocator);
        }

        var cursor: ?[]u8 = null;
        defer if (cursor) |c| allocator.free(c);

        for (0..32) |_| {
            const req_id = self.allocId();
            const req = try protocol.buildToolsListRequest(allocator, req_id, cursor);
            defer allocator.free(req);

            const result_json = try self.exchange(allocator, io, req, req_id, timeout_ms, cancelled);
            defer allocator.free(result_json);

            const page = protocol.parseToolsListResult(allocator, result_json) catch return error.InvalidResponse;
            defer {
                if (page.tools.len > 0) allocator.free(page.tools);
                if (page.next_cursor) |nc| allocator.free(nc);
            }

            for (page.tools) |tool| {
                try all.append(allocator, tool);
            }

            if (cursor) |old| allocator.free(old);
            cursor = if (page.next_cursor) |nc| try allocator.dupe(u8, nc) else null;
            if (cursor == null) break;
        }

        return all.toOwnedSlice(allocator);
    }

    pub fn callTool(
        self: *StdioTransport,
        allocator: Allocator,
        io: Io,
        tool_name: []const u8,
        arguments_json: []const u8,
        timeout_ms: i64,
        cancelled: *const std.atomic.Value(bool),
    ) TransportError!protocol.ParsedCallResult {
        const req_id = self.allocId();
        const req = try protocol.buildToolsCallRequest(allocator, req_id, tool_name, arguments_json);
        defer allocator.free(req);

        const result_json = try self.exchange(allocator, io, req, req_id, timeout_ms, cancelled);
        defer allocator.free(result_json);

        return protocol.parseToolsCallResult(allocator, result_json) catch return error.InvalidResponse;
    }

    fn allocId(self: *StdioTransport) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn writeAll(self: *StdioTransport, io: Io, bytes: []const u8) TransportError!void {
        const stdin_file = self.child.stdin orelse return error.WriteFailed;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = stdin_file.writeStreaming(io, &.{}, &.{bytes[offset..]}, 1) catch return error.WriteFailed;
            if (n == 0) return error.WriteFailed;
            offset += n;
        }
    }

    fn setLastError(self: *StdioTransport, allocator: Allocator, msg: []const u8) void {
        if (self.last_error_msg) |old| allocator.free(old);
        self.last_error_msg = allocator.dupe(u8, msg) catch null;
    }

    fn exchange(
        self: *StdioTransport,
        allocator: Allocator,
        io: Io,
        payload: []const u8,
        expected_id: u64,
        timeout_ms: i64,
        cancelled: *const std.atomic.Value(bool),
    ) TransportError![]u8 {
        if (!self.alive) return error.ServerExited;
        if (cancelled.load(.acquire)) return error.Cancelled;

        try self.writeAll(io, payload);

        const start_ms = std.Io.Clock.awake.now(io).toMilliseconds();
        const deadline_ms = start_ms + @max(timeout_ms, 100);

        while (true) {
            if (try self.popBufferedLine(allocator)) |line| {
                defer allocator.free(line);
                const trimmed = std.mem.trim(u8, line, " \t\r\n");
                if (trimmed.len == 0) continue;

                const env = protocol.parseRpcLine(allocator, trimmed) catch continue;
                switch (env) {
                    .notification => continue,
                    .response => |resp| {
                        if (resp.id == expected_id) return resp.result_json;
                        allocator.free(resp.result_json);
                        continue;
                    },
                    .rpc_error => |rpc_err| {
                        defer rpc_err.err.deinit(allocator);
                        if (rpc_err.id == null or rpc_err.id.? == expected_id) {
                            self.setLastError(allocator, rpc_err.err.message);
                            return error.RpcError;
                        }
                        continue;
                    },
                }
            }

            if (cancelled.load(.acquire)) {
                if (protocol.buildCancelledNotification(allocator, expected_id, "cancelled by user")) |cancel_msg| {
                    defer allocator.free(cancel_msg);
                    self.writeAll(io, cancel_msg) catch {};
                } else |_| {}
                return error.Cancelled;
            }

            const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
            if (now_ms >= deadline_ms) return error.Timeout;

            var poll_fds: [2]std.posix.pollfd = undefined;
            var poll_len: usize = 0;
            var stdout_slot: ?usize = null;
            var stderr_slot: ?usize = null;

            if (self.child.stdout) |out_f| {
                stdout_slot = poll_len;
                poll_fds[poll_len] = .{
                    .fd = out_f.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                };
                poll_len += 1;
            }
            if (self.child.stderr) |err_f| {
                stderr_slot = poll_len;
                poll_fds[poll_len] = .{
                    .fd = err_f.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                };
                poll_len += 1;
            }
            if (poll_len == 0) return error.ServerExited;

            const remaining_ms = deadline_ms - now_ms;
            const wait_ms: i32 = @intCast(@min(remaining_ms, 25));
            const ready = std.posix.poll(poll_fds[0..poll_len], wait_ms) catch 0;
            if (ready == 0) continue;

            if (stderr_slot) |slot| {
                if ((poll_fds[slot].revents & std.posix.POLL.IN) != 0) {
                    self.drainStderr(self.child.stderr.?.handle);
                }
            }

            if (stdout_slot) |slot| {
                const revents = poll_fds[slot].revents;
                if ((revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                    var chunk: [4096]u8 = undefined;
                    const n = std.posix.read(self.child.stdout.?.handle, &chunk) catch 0;
                    if (n == 0) {
                        if (self.child.stderr) |err_f| self.drainStderr(err_f.handle);
                        return error.ServerExited;
                    }
                    if (self.stdout_buf.items.len + n > max_rpc_line_bytes) {
                        return error.InvalidResponse;
                    }
                    try self.stdout_buf.appendSlice(allocator, chunk[0..n]);
                }
            }
        }
    }

    fn popBufferedLine(self: *StdioTransport, allocator: Allocator) error{OutOfMemory}!?[]u8 {
        const nl = std.mem.indexOfScalar(u8, self.stdout_buf.items, '\n') orelse return null;
        const line = try allocator.dupe(u8, self.stdout_buf.items[0..nl]);
        const rest = self.stdout_buf.items.len - (nl + 1);
        if (rest > 0) {
            std.mem.copyForwards(u8, self.stdout_buf.items[0..rest], self.stdout_buf.items[nl + 1 ..]);
        }
        self.stdout_buf.shrinkRetainingCapacity(rest);
        return line;
    }

    fn drainStderr(self: *StdioTransport, fd: std.posix.fd_t) void {
        var tmp: [1024]u8 = undefined;
        const n = std.posix.read(fd, &tmp) catch return;
        if (n == 0) return;
        if (n >= stderr_ring_capacity) {
            @memcpy(self.stderr_ring[0..stderr_ring_capacity], tmp[n - stderr_ring_capacity .. n]);
            self.stderr_len = stderr_ring_capacity;
            return;
        }
        if (self.stderr_len + n > stderr_ring_capacity) {
            const drop = (self.stderr_len + n) - stderr_ring_capacity;
            const keep = self.stderr_len - drop;
            std.mem.copyForwards(u8, self.stderr_ring[0..keep], self.stderr_ring[drop..self.stderr_len]);
            self.stderr_len = keep;
        }
        @memcpy(self.stderr_ring[self.stderr_len .. self.stderr_len + n], tmp[0..n]);
        self.stderr_len += n;
    }
};
