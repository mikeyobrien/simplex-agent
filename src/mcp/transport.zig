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

    pub fn needsReconnect(self: *const Transport, err: anyerror) bool {
        return switch (self.*) {
            .stdio => |*transport| transport.write_failed,
            .http => err == error.SessionExpired,
        };
    }

    pub const max_tool_pages = 32;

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
        var cursors: [max_tool_pages][]u8 = undefined;
        var seen: std.ArrayList([]u8) = .initBuffer(&cursors);
        defer for (seen.items) |cursor| allocator.free(cursor);

        const deadline = Io.Clock.awake.now(io).toMilliseconds() +| timeout_ms;
        for (0..max_tool_pages) |_| {
            if (cancelled.load(.acquire)) return error.Cancelled;
            const id = self.allocId();
            const request = try protocol.buildToolsListRequest(allocator, id, seen.getLastOrNull());
            defer allocator.free(request);
            const remaining = deadline - Io.Clock.awake.now(io).toMilliseconds();
            if (remaining <= 0) return error.Timeout;
            const result = try self.exchange(allocator, io, request, id, remaining, cancelled);
            defer allocator.free(result);

            const page = try protocol.parseToolsListResult(allocator, result);
            errdefer page.deinit(allocator);
            if (cancelled.load(.acquire)) return error.Cancelled;
            if (Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.Timeout;
            if (page.next_cursor) |next| {
                for (seen.items) |prior| {
                    if (std.mem.eql(u8, prior, next)) return error.RepeatedToolListCursor;
                }
            }
            try all.appendSlice(allocator, page.tools);
            allocator.free(page.tools);
            seen.appendAssumeCapacity(page.next_cursor orelse break);
        } else return error.ToolListLimitExceeded;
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
        return protocol.parseToolsCallResult(allocator, result) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidResponse,
        };
    }

    const max_resource_pages = 32;
    const max_resource_list_bytes = 16 * 1024 * 1024;

    pub fn listResources(
        self: *Transport,
        allocator: Allocator,
        io: Io,
        timeout_ms: i64,
        cancelled: *const CancelFlag,
    ) !protocol.ParsedCallResult {
        if (!self.supportsResources()) return .{
            .is_error = false,
            .text = &.{},
            .content_json = try allocator.dupe(u8, "[]"),
        };
        var output: Io.Writer.Allocating = .init(allocator);
        errdefer output.deinit();
        var writer: std.json.Stringify = .{ .writer = &output.writer };
        writer.beginArray() catch return error.OutOfMemory;
        var cursor: ?[]u8 = null;
        defer if (cursor) |value| allocator.free(value);

        const deadline = Io.Clock.awake.now(io).toMilliseconds() +| timeout_ms;
        for (0..max_resource_pages) |_| {
            const remaining = deadline - Io.Clock.awake.now(io).toMilliseconds();
            if (remaining <= 0) return error.Timeout;
            const id = self.allocId();
            const request = try protocol.buildResourcesListRequest(allocator, id, cursor);
            defer allocator.free(request);
            const result = try self.exchange(allocator, io, request, id, remaining, cancelled);
            defer allocator.free(result);
            const page = try protocol.parseResourcesListResult(allocator, result);
            defer page.deinit();
            for (page.value.resources) |item| {
                writer.write(item) catch return error.OutOfMemory;
                if (output.written().len > max_resource_list_bytes) return error.ResourceListLimitExceeded;
            }
            const next = page.value.nextCursor orelse {
                writer.endArray() catch return error.OutOfMemory;
                return .{ .is_error = false, .text = &.{}, .content_json = try output.toOwnedSlice() };
            };
            const next_cursor = try allocator.dupe(u8, next);
            if (cursor) |old| allocator.free(old);
            cursor = next_cursor;
        }
        return error.ResourceListLimitExceeded;
    }

    pub fn readResource(
        self: *Transport,
        allocator: Allocator,
        io: Io,
        uri: []const u8,
        timeout_ms: i64,
        cancelled: *const CancelFlag,
    ) !protocol.ParsedCallResult {
        if (!self.supportsResources()) return error.ResourcesUnsupported;
        const id = self.allocId();
        const request = try protocol.buildResourcesReadRequest(allocator, id, uri);
        defer allocator.free(request);
        const result = try self.exchange(allocator, io, request, id, timeout_ms, cancelled);
        defer allocator.free(result);
        return protocol.parseResourcesReadResult(allocator, result);
    }

    fn supportsResources(self: *const Transport) bool {
        return switch (self.*) {
            inline else => |*transport| transport.supports_resources,
        };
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
