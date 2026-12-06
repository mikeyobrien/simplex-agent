const std = @import("std");
const config = @import("config.zig");
const protocol = @import("protocol.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const Client = std.http.Client;
const max_message_bytes = 16 * 1024 * 1024;
const handshake_timeout_ms = 15_000;
const session_header = "Mcp-Session-Id";
const version_header = "MCP-Protocol-Version";

pub const HttpTransport = struct {
    client: *Client,
    uri: std.Uri,
    header_arena: std.heap.ArenaAllocator,
    headers: []Header,
    session_id: ?[]u8 = null,
    protocol_version: ?[]const u8 = null,
    next_id: u64 = 1,
    supports_resources: bool = false,
    last_error_msg: ?[]u8 = null,

    pub fn connect(
        allocator: Allocator,
        io: Io,
        server: *const config.ServerConfig,
        host_environ: ?*const std.process.Environ.Map,
        cancelled: *const std.atomic.Value(bool),
    ) !HttpTransport {
        if (cancelled.load(.acquire)) return error.Cancelled;
        const uri = std.Uri.parse(server.url orelse return error.InvalidMcpUrl) catch return error.InvalidMcpUrl;
        if ((!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) or
            uri.host == null or uri.fragment != null or uri.user != null or uri.password != null)
            return error.InvalidMcpUrl;

        const client = try allocator.create(Client);
        client.* = .{ .allocator = allocator, .io = io };
        var transport: HttpTransport = .{
            .client = client,
            .uri = uri,
            .header_arena = .init(allocator),
            .headers = &.{},
        };
        errdefer transport.close(allocator, io);

        const arena = transport.header_arena.allocator();
        const headers = try arena.alloc(Header, server.headers.len + 3);
        headers[0] = .{ .name = "Accept", .value = "application/json, text/event-stream" };
        for (server.headers, headers[1 .. headers.len - 2]) |entry, *header| {
            const value = try config.expandEnvTemplate(arena, entry.value, host_environ);
            if (!validHeader(entry.key, value)) return error.InvalidMcpHeader;
            header.* = .{ .name = entry.key, .value = value };
        }
        transport.headers = headers;

        const id = transport.allocId();
        const init = try protocol.buildInitializeRequest(allocator, id);
        defer allocator.free(init);
        const result = try transport.exchange(allocator, io, init, id, handshake_timeout_ms, cancelled);
        defer allocator.free(result);
        const initialization = try protocol.parseInitializeResult(allocator, result);
        defer initialization.deinit();
        transport.protocol_version = try negotiatedVersion(initialization.value.protocolVersion);
        transport.supports_resources = initialization.value.supportsResources();

        const initialized = try protocol.buildInitializedNotification(allocator);
        defer allocator.free(initialized);
        _ = try transport.post(allocator, io, initialized, null, handshake_timeout_ms, cancelled);
        return transport;
    }

    pub fn close(self: *HttpTransport, allocator: Allocator, _: Io) void {
        self.client.deinit();
        allocator.destroy(self.client);
        self.header_arena.deinit();
        if (self.session_id) |id| allocator.free(id);
        if (self.last_error_msg) |msg| allocator.free(msg);
    }

    pub fn allocId(self: *HttpTransport) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    pub fn exchange(
        self: *HttpTransport,
        allocator: Allocator,
        io: Io,
        payload: []u8,
        expected_id: u64,
        timeout_ms: i64,
        cancelled: *const std.atomic.Value(bool),
    ) ![]u8 {
        return (try self.post(allocator, io, payload, expected_id, timeout_ms, cancelled)) orelse error.InvalidResponse;
    }

    fn post(
        self: *HttpTransport,
        allocator: Allocator,
        io: Io,
        payload: []u8,
        expected_id: ?u64,
        timeout_ms: i64,
        cancelled: *const std.atomic.Value(bool),
    ) !?[]u8 {
        if (cancelled.load(.acquire)) return error.Cancelled;
        if (self.last_error_msg) |old| self.client.allocator.free(old);
        self.last_error_msg = null;

        const Result = union(enum) {
            response: anyerror!?[]u8,
            watchdog: error{ Cancelled, Timeout },
        };
        var results: [2]Result = undefined;
        var select = Io.Select(Result).init(io, &results);
        defer while (select.cancel()) |remaining| switch (remaining) {
            .response => |res| if (res catch null) |json| allocator.free(json),
            .watchdog => {},
        };
        try select.concurrent(.watchdog, watch, .{ io, timeout_ms, cancelled });
        try select.concurrent(.response, executePost, .{ self, allocator, payload, expected_id });
        return switch (select.await() catch return error.Cancelled) {
            .response => |res| res,
            .watchdog => |err| err,
        };
    }

    fn executePost(self: *HttpTransport, allocator: Allocator, payload: []u8, expected_id: ?u64) anyerror!?[]u8 {
        var count = self.headers.len - 2;
        if (self.session_id) |id| {
            self.headers[count] = .{ .name = session_header, .value = id };
            count += 1;
        }
        if (self.protocol_version) |version| {
            self.headers[count] = .{ .name = version_header, .value = version };
            count += 1;
        }
        var request = try self.client.request(.POST, self.uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = self.headers[0..count],
        });
        defer request.deinit();
        errdefer request.connection.?.closing = true;
        try request.sendBodyComplete(payload);
        var response = try request.receiveHead(&.{});
        const status = response.head.status;
        if (status.class() != .success) {
            if (status == .not_found and self.session_id != null) {
                self.last_error_msg = self.client.allocator.dupe(u8, "HTTP 404: MCP session expired") catch null;
                return error.SessionExpired;
            }
            self.last_error_msg = std.fmt.allocPrint(self.client.allocator, "HTTP {d}", .{@backingInt(status)}) catch null;
            return error.HttpStatus;
        }

        const id = expected_id orelse {
            if (status != .accepted) return error.InvalidResponse;
            if (response.head.content_length != 0 or response.head.transfer_encoding != .none) {
                request.connection.?.closing = true;
            }
            return null;
        };
        if (status != .ok or response.head.content_encoding != .identity) return error.InvalidResponse;
        if (self.protocol_version == null) try self.captureSessionId(response.head);

        const content_type = response.head.content_type orelse return error.InvalidResponse;
        const media_type = std.mem.trim(u8, content_type[0 .. std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len], " \t");
        const is_sse = std.ascii.eqlIgnoreCase(media_type, "text/event-stream");
        if (!is_sse and !std.ascii.eqlIgnoreCase(media_type, "application/json")) return error.InvalidResponse;

        var buffer: [4096]u8 = undefined;
        const reader = response.reader(&buffer);
        if (is_sse) {
            request.connection.?.closing = true;
            return try self.readEventStream(allocator, reader, id);
        }
        const body = try reader.allocRemaining(allocator, .limited(max_message_bytes));
        defer allocator.free(body);
        return (try self.matchResponse(allocator, body, id)) orelse error.InvalidResponse;
    }

    fn captureSessionId(self: *HttpTransport, head: Client.Response.Head) !void {
        var headers = head.iterateHeaders();
        while (headers.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, session_header)) continue;
            if (self.session_id != null or header.value.len == 0) return error.InvalidMcpSessionId;
            for (header.value) |c| if (c < 0x21 or c > 0x7e) return error.InvalidMcpSessionId;
            self.session_id = try self.client.allocator.dupe(u8, header.value);
        }
    }

    fn matchResponse(self: *HttpTransport, allocator: Allocator, json: []const u8, id: u64) !?[]u8 {
        return switch (try protocol.parseRpcLine(allocator, json)) {
            .notification => null,
            .response => |response| if (response.id == id) response.result_json else blk: {
                allocator.free(response.result_json);
                break :blk null;
            },
            .rpc_error => |rpc_error| blk: {
                defer rpc_error.err.deinit(allocator);
                if (rpc_error.id == null or rpc_error.id.? == id) {
                    self.last_error_msg = self.client.allocator.dupe(u8, rpc_error.err.message) catch null;
                    return error.RpcError;
                }
                break :blk null;
            },
        };
    }

    fn readEventStream(self: *HttpTransport, allocator: Allocator, reader: *Io.Reader, id: u64) ![]u8 {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(allocator);
        var first_line = true;
        var skip_lf = false;

        while (true) {
            line.clearRetainingCapacity();
            try readSseLine(allocator, reader, &line, &skip_lf);
            var field = line.items;
            if (first_line and std.mem.startsWith(u8, field, "\xef\xbb\xbf")) field = field[3..];
            first_line = false;

            if (field.len == 0) {
                if (data.items.len > 1) {
                    if (try self.matchResponse(allocator, data.items[0 .. data.items.len - 1], id)) |result| return result;
                }
                data.clearRetainingCapacity();
            } else if (std.mem.eql(u8, field, "data") or std.mem.startsWith(u8, field, "data:")) {
                var value = field[@min(field.len, "data:".len)..];
                if (value.len > 0 and value[0] == ' ') value = value[1..];
                if (data.items.len + value.len + 1 > max_message_bytes) return error.StreamTooLong;
                try data.appendSlice(allocator, value);
                try data.append(allocator, '\n');
            }
        }
    }
};

fn readSseLine(allocator: Allocator, reader: *Io.Reader, line: *std.ArrayList(u8), skip_lf: *bool) !void {
    while (true) {
        var chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return error.InvalidResponse,
            else => return err,
        };
        if (skip_lf.*) {
            skip_lf.* = false;
            if (chunk[0] == '\n') {
                reader.toss(1);
                chunk = chunk[1..];
            }
        }
        const delimiter = std.mem.findAny(u8, chunk, "\r\n");
        const len = delimiter orelse chunk.len;
        if (line.items.len + len > max_message_bytes) return error.StreamTooLong;
        try line.appendSlice(allocator, chunk[0..len]);
        if (delimiter != null) {
            skip_lf.* = chunk[len] == '\r';
            reader.toss(len + 1);
            return;
        }
        reader.toss(len);
    }
}

fn watch(io: Io, timeout_ms: i64, cancelled: *const std.atomic.Value(bool)) error{ Cancelled, Timeout } {
    const started = Io.Clock.awake.now(io).toMilliseconds();
    while (!cancelled.load(.acquire)) {
        const elapsed = Io.Clock.awake.now(io).toMilliseconds() - started;
        const remaining = @max(timeout_ms, 100) - elapsed;
        if (remaining <= 0) return error.Timeout;
        io.sleep(.fromMilliseconds(@min(remaining, 25)), .awake) catch return error.Cancelled;
    }
    return error.Cancelled;
}

fn validHeader(name: []const u8, value: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_\x60|~", c) == null) return false;
    }
    for (value) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
    for ([_][]const u8{
        "Accept",       "Accept-Encoding", "Content-Type", "Content-Length", "Transfer-Encoding",
        "Host",         "Connection",      "User-Agent",   "Expect",         session_header,
        version_header,
    }) |reserved| if (std.ascii.eqlIgnoreCase(name, reserved)) return false;
    return true;
}

fn negotiatedVersion(advertised: []const u8) ![]const u8 {
    for ([_][]const u8{ protocol.protocol_version, "2025-06-18", "2025-11-25" }) |version| {
        if (std.mem.eql(u8, advertised, version)) return version;
    }
    return error.UnsupportedMcpProtocolVersion;
}
