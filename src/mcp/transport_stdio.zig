const std = @import("std");
const cache_mod = @import("cache.zig");
const config_mod = @import("config.zig");
const protocol = @import("protocol.zig");
const stdio_rpc = @import("../stdio_rpc.zig");

const Allocator = std.mem.Allocator;
const CachedTool = cache_mod.CachedTool;
const Io = std.Io;
const ServerConfig = config_mod.ServerConfig;

const default_handshake_timeout_ms: i64 = 15_000;

pub const TransportError = stdio_rpc.Error || error{
    Timeout,
    Cancelled,
    RpcError,
    UnsupportedTransport,
};

pub const StdioTransport = struct {
    stdio: stdio_rpc.Transport = .{},
    next_id: u64 = 1,
    last_error_msg: ?[]u8 = null,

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

        var transport: StdioTransport = .{};
        try transport.stdio.spawn(io, .{
            .argv = argv.items,
            .cwd = spawn_cwd,
            .environ_map = if (env_map_storage) |*m| m else host_environ,
        });
        errdefer transport.close(allocator, io);

        const init_id = transport.allocId();
        const init_req = try protocol.buildInitializeRequest(allocator, init_id);
        defer allocator.free(init_req);
        const init_res = try transport.exchange(allocator, io, init_req, init_id, default_handshake_timeout_ms, cancelled);
        allocator.free(init_res);

        const notif = try protocol.buildInitializedNotification(allocator);
        defer allocator.free(notif);
        try transport.stdio.writeAll(io, notif);

        return transport;
    }

    pub fn close(self: *StdioTransport, allocator: Allocator, io: Io) void {
        self.stdio.deinit(allocator, io);
        if (self.last_error_msg) |m| {
            allocator.free(m);
            self.last_error_msg = null;
        }
    }

    pub fn stderrTail(self: *const StdioTransport) []const u8 {
        return self.stdio.stderrTail();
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
        if (!self.stdio.isOpen()) return error.ServerExited;
        if (cancelled.load(.acquire)) return error.Cancelled;

        try self.stdio.writeAll(io, payload);

        const start_ms = std.Io.Clock.awake.now(io).toMilliseconds();
        const deadline_ms = start_ms + @max(timeout_ms, 100);

        while (true) {
            if (try self.stdio.popLine(allocator)) |line| {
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
                    self.stdio.writeAll(io, cancel_msg) catch {};
                } else |_| {}
                return error.Cancelled;
            }

            const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
            if (now_ms >= deadline_ms) return error.Timeout;

            const wait_ms: i32 = @intCast(@min(deadline_ms - now_ms, 25));
            try self.stdio.pollOnce(allocator, .{ .timeout_ms = wait_ms });
        }
    }
};
