const std = @import("std");
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const CachedTool = @import("cache.zig").CachedTool;
const HttpTransport = @import("transport_http.zig").HttpTransport;
const StdioTransport = @import("transport_stdio.zig").StdioTransport;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const CancelFlag = std.atomic.Value(bool);

pub const Transport = union(config.TransportKind) {
    stdio: StdioTransport,
    http: HttpTransport,

    pub fn connect(
        allocator: Allocator,
        io: Io,
        server: *const config.ServerConfig,
        host_environ: ?*const std.process.Environ.Map,
        workspace: ?Io.Dir,
        cancelled: *const CancelFlag,
    ) !Transport {
        return switch (server.transportKind()) {
            .stdio => .{ .stdio = try StdioTransport.connect(allocator, io, server, host_environ, workspace, cancelled) },
            .http => .{ .http = try HttpTransport.connect(allocator, io, server, host_environ, cancelled) },
        };
    }

    pub fn close(self: *Transport, allocator: Allocator, io: Io) void {
        switch (self.*) {
            inline else => |*transport| transport.close(allocator, io),
        }
    }

    pub fn errorDetail(self: *const Transport, err: anyerror) ?[]const u8 {
        return switch (self.*) {
            .stdio => |*transport| if (err == error.RpcError) transport.last_error_msg else null,
            .http => |*transport| switch (err) {
                error.RpcError, error.HttpStatus, error.SessionExpired => transport.last_error_msg,
                else => null,
            },
        };
    }

    pub fn stderrTail(self: *const Transport) []const u8 {
        return switch (self.*) {
            .stdio => |*transport| transport.stderrTail(),
            .http => "",
        };
    }

    pub fn listTools(
        self: *Transport,
        allocator: Allocator,
        io: Io,
        timeout_ms: i64,
        cancelled: *const CancelFlag,
    ) ![]CachedTool {
        var all: std.ArrayList(CachedTool) = .empty;
        errdefer {
            for (all.items) |tool| tool.deinit(allocator);
            all.deinit(allocator);
        }
        var cursor: ?[]u8 = null;
        defer if (cursor) |value| allocator.free(value);

        for (0..32) |_| {
            const id = self.allocId();
            const request = try protocol.buildToolsListRequest(allocator, id, cursor);
            defer allocator.free(request);
            const result = try self.exchange(allocator, io, request, id, timeout_ms, cancelled);
            defer allocator.free(result);

            const page = try protocol.parseToolsListResult(allocator, result);
            errdefer page.deinit(allocator);
            try all.appendSlice(allocator, page.tools);
            if (page.tools.len > 0) allocator.free(page.tools);
            if (cursor) |old| allocator.free(old);
            cursor = page.next_cursor;
            if (cursor == null) break;
        }
        return all.toOwnedSlice(allocator);
    }

    pub fn callTool(
        self: *Transport,
        allocator: Allocator,
        io: Io,
        tool_name: []const u8,
        arguments_json: []const u8,
        timeout_ms: i64,
        cancelled: *const CancelFlag,
    ) !protocol.ParsedCallResult {
        const id = self.allocId();
        const request = try protocol.buildToolsCallRequest(allocator, id, tool_name, arguments_json);
        defer allocator.free(request);
        const result = try self.exchange(allocator, io, request, id, timeout_ms, cancelled);
        defer allocator.free(result);
        return protocol.parseToolsCallResult(allocator, result) catch return error.InvalidResponse;
    }

    fn allocId(self: *Transport) u64 {
        return switch (self.*) {
            inline else => |*transport| transport.allocId(),
        };
    }

    fn exchange(
        self: *Transport,
        allocator: Allocator,
        io: Io,
        payload: []u8,
        id: u64,
        timeout_ms: i64,
        cancelled: *const CancelFlag,
    ) ![]u8 {
        return switch (self.*) {
            inline else => |*transport| transport.exchange(allocator, io, payload, id, timeout_ms, cancelled),
        };
    }
};
