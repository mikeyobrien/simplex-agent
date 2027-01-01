const std = @import("std");
const config = @import("config.zig");
const Manager = @import("manager.zig").Manager;
const Io = std.Io;
const testing = std.testing;

const Step = enum { initialize, initialized, tools, next_tools, call, resource_list, resource_read, timeout, expired, reconnect, reinitialized, recovered, cancelled };

test "McpManager uses Streamable HTTP with auth, paginated discovery, SSE and session recovery" {
    const io = testing.io;
    const allocator = testing.allocator;
    var listener = try (try Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/mcp", .{listener.socket.address.getPort()});
    const raw_config = try std.json.Stringify.valueAlloc(allocator, .{ .mcpServers = .{ .fixture = .{
        .url = url,
        .headers = .{ .Authorization = "Bearer " ++ "$" ++ "{MCP_TEST_TOKEN}" },
        .allowTools = .{ "echo", "blocked", "slow", "cancel" },
        .denyTools = .{"blocked"},
        .callTimeoutSec = 1,
    } } }, .{});
    defer allocator.free(raw_config);
    try tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data = raw_config });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("MCP_TEST_TOKEN", "fixture-secret");
    const loaded = try config.load(allocator, io, null, path[0..path_len]);
    var manager = try Manager.init(allocator, io, loaded, null, &env, tmp.dir);
    defer manager.deinit();

    var cancelled = std.atomic.Value(bool).init(false);
    var server = try io.concurrent(serve, .{ &listener, &cancelled });
    defer server.cancel(io) catch {};

    const desc = try manager.describe(allocator, "fixture", "echo", &cancelled);
    defer desc.deinit(allocator);
    try testing.expectEqualStrings("Echo a message", desc.description);
    const hits = try manager.search(allocator, "", "fixture", 10);
    defer {
        for (hits) |hit| hit.deinit(allocator);
        allocator.free(hits);
    }
    try testing.expectEqual(1, hits.len);
    try testing.expectEqualStrings("echo", hits[0].tool);

    const echo = try manager.call(allocator, "fixture", "echo", "{\"msg\":\"hello\"}", &cancelled);
    defer echo.deinit(allocator);
    try testing.expect(echo.ok);
    try testing.expectEqualStrings("hello", echo.text);
    try testing.expectEqualStrings("{\"echoed\":\"hello\"}", echo.structured_json.?);

    const listed = try manager.runOperation(allocator, "fixture", .list_resources, &cancelled);
    defer listed.deinit(allocator);
    try testing.expect(listed.ok);
    try testing.expectEqualStrings("[{\"uri\":\"fixture://public\",\"name\":\"Public guide\"}]", listed.content_json);

    const read = try manager.runOperation(allocator, "fixture", .{ .read_resource = "fixture://public" }, &cancelled);
    defer read.deinit(allocator);
    try testing.expect(read.ok);
    try testing.expectEqualStrings("Guide via HTTP", read.text);

    const timed_out = try manager.call(allocator, "fixture", "slow", "{}", &cancelled);
    defer timed_out.deinit(allocator);
    try testing.expect(!timed_out.ok);
    try testing.expect(std.mem.indexOf(u8, timed_out.text, "Timeout") != null);

    const expired = try manager.call(allocator, "fixture", "echo", "{}", &cancelled);
    defer expired.deinit(allocator);
    try testing.expect(!expired.ok);
    try testing.expect(std.mem.indexOf(u8, expired.text, "session expired") != null);

    const recovered = try manager.call(allocator, "fixture", "echo", "{}", &cancelled);
    defer recovered.deinit(allocator);
    try testing.expect(recovered.ok);
    try testing.expectEqualStrings("reconnected", recovered.text);

    try testing.expectError(error.Cancelled, manager.call(allocator, "fixture", "cancel", "{}", &cancelled));
    try server.await(io);
}

fn serve(listener: *Io.net.Server, cancelled: *std.atomic.Value(bool)) anyerror!void {
    const io = testing.io;
    const connections: []const []const Step = &.{
        &.{.initialize},
        &.{ .initialized, .tools },
        &.{.next_tools},
        &.{.call},
        &.{.resource_list},
        &.{.resource_read},
        &.{.timeout},
        &.{.expired},
        &.{.reconnect},
        &.{ .reinitialized, .recovered },
        &.{.cancelled},
    };
    for (connections) |steps| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var read_buf: [4096]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var input = stream.reader(io, &read_buf);
        var output = stream.writer(io, &write_buf);
        var server = std.http.Server.init(&input.interface, &output.interface);
        for (steps, 0..) |step, index| {
            try respondStep(&server, step, index + 1 < steps.len, cancelled);
        }
    }
}

fn respondStep(server: *std.http.Server, step: Step, keep_alive: bool, cancelled: *std.atomic.Value(bool)) !void {
    const allocator = testing.allocator;
    var request = try server.receiveHead();
    try testing.expectEqual(.POST, request.head.method);
    try testing.expectEqualStrings("/mcp", request.head.target);
    try testing.expectEqualStrings("application/json", request.head.content_type orelse "");

    var headers = request.iterateHeaders();
    var authorization: ?[]const u8 = null;
    var accept: ?[]const u8 = null;
    var session: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) authorization = header.value;
        if (std.ascii.eqlIgnoreCase(header.name, "accept")) accept = header.value;
        if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) session = header.value;
        if (std.ascii.eqlIgnoreCase(header.name, "mcp-protocol-version")) version = header.value;
    }
    try testing.expectEqualStrings("Bearer fixture-secret", authorization orelse "");
    try testing.expectEqualStrings("application/json, text/event-stream", accept orelse "");
    switch (step) {
        .initialize, .reconnect => {
            try testing.expect(session == null);
            try testing.expect(version == null);
        },
        .reinitialized, .recovered, .cancelled => {
            try testing.expectEqualStrings("session-two", session orelse "");
            try testing.expectEqualStrings("2025-06-18", version orelse "");
        },
        else => {
            try testing.expectEqualStrings("session-one", session orelse "");
            try testing.expectEqualStrings("2025-06-18", version orelse "");
        },
    }

    var body_buf: [128]u8 = undefined;
    const request_body = try request.readerExpectNone(&body_buf).allocRemaining(allocator, .limited(4096));
    defer allocator.free(request_body);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, request_body, .{});
    defer parsed.deinit();
    const rpc = parsed.value.object;
    try testing.expectEqualStrings("2.0", rpc.get("jsonrpc").?.string);
    const method: []const u8 = switch (step) {
        .initialize, .reconnect => "initialize",
        .initialized, .reinitialized => "notifications/initialized",
        .tools, .next_tools => "tools/list",
        .resource_list => "resources/list",
        .resource_read => "resources/read",
        else => "tools/call",
    };
    try testing.expectEqualStrings(method, rpc.get("method").?.string);
    if (step == .initialized or step == .reinitialized) {
        try testing.expect(rpc.get("id") == null);
        return request.respond("", .{ .status = .accepted, .keep_alive = keep_alive });
    }
    const id = rpc.get("id").?.integer;
    switch (step) {
        .initialize, .reconnect => {
            try testing.expectEqualStrings("2025-03-26", rpc.get("params").?.object.get("protocolVersion").?.string);
            const session_id = if (step == .initialize) "session-one" else "session-two";
            return sendResult(&request, id, "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{},\"resources\":{}},\"serverInfo\":{\"name\":\"fixture\",\"version\":\"1\"}}", &.{.{ .name = "mCP-SeSSion-ID", .value = session_id }});
        },
        .tools => return sendResult(&request, id, "{\"tools\":[],\"nextCursor\":\"page-2\"}", &.{}),
        .next_tools => {
            try testing.expectEqualStrings("page-2", rpc.get("params").?.object.get("cursor").?.string);
            return sendResult(&request, id, "{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo a message\",\"inputSchema\":{\"type\":\"object\"}},{\"name\":\"blocked\"},{\"name\":\"unlisted\"}]}", &.{});
        },
        .call => {
            const params = rpc.get("params").?.object;
            try testing.expectEqualStrings("echo", params.get("name").?.string);
            try testing.expectEqualStrings("hello", params.get("arguments").?.object.get("msg").?.string);
            var body = try eventStream(&request);
            try body.writer.writeAll(": heartbeat\r\nid: 1\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\n");
            try body.writer.print("data: {{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}\n\nevent: message\r", .{id + 100});
            try body.flush();
            try body.writer.print("\ndata: {{\"jsonrpc\":\"2.0\",\"id\":{d},\r\n", .{id});
            try body.writer.writeAll("data: \"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hello\"}],\"structuredContent\":{\"echoed\":\"hello\"}}}\r\n\r\n");
            try body.flush();
            try testing.expectError(error.EndOfStream, server.reader.in.takeByte());
        },
        .resource_list => return sendResult(&request, id, "{\"resources\":[{\"uri\":\"fixture://public\",\"name\":\"Public guide\"}]}", &.{}),
        .resource_read => {
            try testing.expectEqualStrings("fixture://public", rpc.get("params").?.object.get("uri").?.string);
            return sendResult(&request, id, "{\"contents\":[{\"uri\":\"fixture://public\",\"text\":\"Guide via HTTP\"}]}", &.{});
        },
        .timeout, .cancelled => {
            const name = if (step == .timeout) "slow" else "cancel";
            try testing.expectEqualStrings(name, rpc.get("params").?.object.get("name").?.string);
            var body = try eventStream(&request);
            try body.writer.writeAll(": no response yet\n\n");
            try body.flush();
            if (step == .cancelled) cancelled.store(true, .release);
            try testing.expectError(error.EndOfStream, server.reader.in.takeByte());
        },
        .expired => return request.respond("", .{ .status = .not_found, .keep_alive = false }),
        .recovered => return sendResult(&request, id, "{\"content\":[{\"type\":\"text\",\"text\":\"reconnected\"}]}", &.{}),
        .initialized, .reinitialized => unreachable,
    }
}

fn sendResult(request: *std.http.Server.Request, id: i64, result: []const u8, extra_headers: []const std.http.Header) !void {
    var buf: [1024]u8 = undefined;
    var headers: [2]std.http.Header = undefined;
    headers[0] = .{ .name = "Content-Type", .value = "application/json; charset=utf-8" };
    @memcpy(headers[1 .. 1 + extra_headers.len], extra_headers);
    const json = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result });
    return request.respond(json, .{ .keep_alive = false, .extra_headers = headers[0 .. 1 + extra_headers.len] });
}

fn eventStream(request: *std.http.Server.Request) !std.http.BodyWriter {
    return request.respondStreaming(&.{}, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream; charset=utf-8" }},
    } });
}
