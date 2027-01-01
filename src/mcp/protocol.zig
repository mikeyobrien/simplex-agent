const std = @import("std");
const stdio_rpc = @import("../stdio_rpc.zig");
const cache_mod = @import("cache.zig");

const Allocator = std.mem.Allocator;
const CachedTool = cache_mod.CachedTool;

pub const protocol_version = "2025-03-26";

const InitializeResult = struct {
    protocolVersion: []const u8 = "",
    capabilities: struct { resources: ?std.json.Value = null } = .{},

    pub fn supportsResources(self: InitializeResult) bool {
        const resources = self.capabilities.resources orelse return false;
        return resources == .object;
    }
};

pub fn parseInitializeResult(allocator: Allocator, json: []const u8) error{ OutOfMemory, InvalidResponse }!std.json.Parsed(InitializeResult) {
    return parseResult(InitializeResult, allocator, json);
}

pub const ToolsListPage = struct {
    tools: []CachedTool,
    next_cursor: ?[]u8 = null,

    pub fn deinit(self: ToolsListPage, allocator: Allocator) void {
        for (self.tools) |t| t.deinit(allocator);
        if (self.tools.len > 0) allocator.free(self.tools);
        if (self.next_cursor) |c| allocator.free(c);
    }
};

pub const ParsedCallResult = struct {
    is_error: bool,
    text: []u8,
    structured_json: ?[]u8 = null,
    content_json: []u8,

    pub fn deinit(self: ParsedCallResult, allocator: Allocator) void {
        allocator.free(self.text);
        if (self.structured_json) |s| allocator.free(s);
        allocator.free(self.content_json);
    }
};

pub const RpcErrorInfo = struct {
    code: i64,
    message: []u8,

    pub fn deinit(self: RpcErrorInfo, allocator: Allocator) void {
        allocator.free(self.message);
    }
};

pub const RpcEnvelope = union(enum) {
    notification,
    response: struct {
        id: u64,
        result_json: []u8,
    },
    rpc_error: struct {
        id: ?u64,
        err: RpcErrorInfo,
    },

    pub fn deinit(self: RpcEnvelope, allocator: Allocator) void {
        switch (self) {
            .notification => {},
            .response => |r| allocator.free(r.result_json),
            .rpc_error => |e| e.err.deinit(allocator),
        }
    }
};

pub fn buildInitializeRequest(allocator: Allocator, id: u64) error{OutOfMemory}![]u8 {
    const build_options = @import("build_options");
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "initialize",
        .params = .{
            .protocolVersion = protocol_version,
            .capabilities = stdio_rpc.EmptyObject{},
            .clientInfo = .{
                .name = "simplex-agent",
                .version = build_options.version,
            },
        },
    });
}

pub fn buildInitializedNotification(allocator: Allocator) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .method = "notifications/initialized",
    });
}

pub fn buildToolsListRequest(allocator: Allocator, id: u64, cursor: ?[]const u8) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "tools/list",
        .params = .{
            .cursor = cursor,
        },
    });
}

pub fn buildResourcesListRequest(allocator: Allocator, id: u64, cursor: ?[]const u8) error{OutOfMemory}![]u8 {
    if (cursor) |value| return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "resources/list",
        .params = .{ .cursor = value },
    });
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "resources/list",
    });
}

pub fn buildResourcesReadRequest(allocator: Allocator, id: u64, uri: []const u8) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "resources/read",
        .params = .{ .uri = uri },
    });
}

pub fn buildToolsCallRequest(
    allocator: Allocator,
    id: u64,
    tool_name: []const u8,
    arguments_json: []const u8,
) error{OutOfMemory}![]u8 {
    const trimmed_args = std.mem.trim(u8, arguments_json, " \t\r\n");
    const safe_args = if (trimmed_args.len > 0 and trimmed_args[0] == '{') trimmed_args else "{}";
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "tools/call",
        .params = .{
            .name = tool_name,
            .arguments = stdio_rpc.RawJson{ .raw = safe_args },
        },
    });
}

pub fn buildCancelledNotification(allocator: Allocator, request_id: u64, reason: []const u8) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .method = "notifications/cancelled",
        .params = .{
            .requestId = request_id,
            .reason = reason,
        },
    });
}

pub fn parseRpcLine(allocator: Allocator, line: []const u8) !RpcEnvelope {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const obj = parsed.value.object;

    const id_val = obj.get("id") orelse return .notification;
    const maybe_id: ?u64 = switch (id_val) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };

    if (obj.get("error")) |err_val| {
        var code: i64 = -32000;
        var msg: []const u8 = "MCP JSON-RPC error";
        if (err_val == .object) {
            if (err_val.object.get("code")) |c| {
                if (c == .integer) code = c.integer;
            }
            if (err_val.object.get("message")) |m| {
                if (m == .string and m.string.len > 0) msg = m.string;
            }
        }
        return .{ .rpc_error = .{
            .id = maybe_id,
            .err = .{
                .code = code,
                .message = try allocator.dupe(u8, msg),
            },
        } };
    }

    const req_id = maybe_id orelse return .notification;
    const res_val = obj.get("result") orelse return error.InvalidResponse;
    const res_json = try std.json.Stringify.valueAlloc(allocator, res_val, .{});
    return .{ .response = .{
        .id = req_id,
        .result_json = res_json,
    } };
}

pub fn parseToolsListResult(allocator: Allocator, result_json: []const u8) !ToolsListPage {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const obj = parsed.value.object;

    var tools: std.ArrayList(CachedTool) = .empty;
    errdefer {
        for (tools.items) |t| t.deinit(allocator);
        tools.deinit(allocator);
    }

    const tools_val = obj.get("tools") orelse return error.InvalidResponse;
    if (tools_val != .array) return error.InvalidResponse;
    for (tools_val.array.items) |item| {
        if (item != .object) return error.InvalidResponse;
        const t_obj = item.object;
        const name_val = t_obj.get("name") orelse return error.InvalidResponse;
        if (name_val != .string or name_val.string.len == 0) return error.InvalidResponse;

        const desc = if (t_obj.get("description")) |d| (if (d == .string) d.string else "") else "";
        const schema_json = if (t_obj.get("inputSchema")) |s|
            try std.json.Stringify.valueAlloc(allocator, s, .{})
        else
            try allocator.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
        errdefer allocator.free(schema_json);

        const name_copy = try allocator.dupe(u8, name_val.string);
        errdefer allocator.free(name_copy);
        const desc_copy = try allocator.dupe(u8, desc);
        errdefer allocator.free(desc_copy);

        try tools.append(allocator, .{
            .name = name_copy,
            .description = desc_copy,
            .input_schema_json = schema_json,
        });
    }
    const next_cursor = switch (obj.get("nextCursor") orelse .null) {
        .null => null,
        .string => |cursor| try allocator.dupe(u8, cursor),
        else => return error.InvalidToolListCursor,
    };
    errdefer if (next_cursor) |cursor| allocator.free(cursor);

    return .{
        .tools = try tools.toOwnedSlice(allocator),
        .next_cursor = next_cursor,
    };
}

const ResourcesListPage = struct {
    resources: []const std.json.Value,
    nextCursor: ?[]const u8 = null,
};

pub fn parseResourcesListResult(allocator: Allocator, json: []const u8) !std.json.Parsed(ResourcesListPage) {
    const parsed = try parseResult(ResourcesListPage, allocator, json);
    errdefer parsed.deinit();
    for (parsed.value.resources) |item| {
        if (stringField(item, "uri") == null or stringField(item, "name") == null) return error.InvalidResponse;
    }
    return parsed;
}

pub fn parseResourcesReadResult(allocator: Allocator, json: []const u8) !ParsedCallResult {
    const parsed = try parseResult(struct { contents: []const std.json.Value }, allocator, json);
    defer parsed.deinit();

    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    for (parsed.value.contents) |item| {
        if (stringField(item, "uri") == null) return error.InvalidResponse;
        const part = stringField(item, "text");
        const blob = stringField(item, "blob");
        if ((part == null) == (blob == null)) return error.InvalidResponse;
        if (part) |value| {
            if (text.items.len > 0) try text.append(allocator, '\n');
            try text.appendSlice(allocator, value);
        }
    }
    const contents = try std.json.Stringify.valueAlloc(allocator, parsed.value.contents, .{});
    errdefer allocator.free(contents);
    return .{ .is_error = false, .text = try text.toOwnedSlice(allocator), .content_json = contents };
}

fn parseResult(comptime T: type, allocator: Allocator, json: []const u8) error{ OutOfMemory, InvalidResponse }!std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidResponse,
    };
}

fn stringField(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

pub fn parseToolsCallResult(allocator: Allocator, result_json: []const u8) !ParsedCallResult {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const obj = parsed.value.object;

    const is_error = if (obj.get("isError")) |v| (v == .bool and v.bool) else false;

    const content_json = if (obj.get("content")) |c|
        try std.json.Stringify.valueAlloc(allocator, c, .{})
    else
        try allocator.dupe(u8, "[]");
    errdefer allocator.free(content_json);

    const structured_json: ?[]u8 = if (obj.get("structuredContent")) |sc|
        try std.json.Stringify.valueAlloc(allocator, sc, .{})
    else
        null;
    errdefer if (structured_json) |s| allocator.free(s);

    var text_out: std.ArrayList(u8) = .empty;
    errdefer text_out.deinit(allocator);

    if (obj.get("content")) |content_val| {
        if (content_val == .array) {
            for (content_val.array.items) |block| {
                if (block != .object) continue;
                const b_obj = block.object;
                const b_type = if (b_obj.get("type")) |t| (if (t == .string) t.string else "") else "";
                if (std.mem.eql(u8, b_type, "text")) {
                    if (b_obj.get("text")) |tv| {
                        if (tv == .string) {
                            if (text_out.items.len > 0) try text_out.append(allocator, '\n');
                            try text_out.appendSlice(allocator, tv.string);
                        }
                    }
                } else if (std.mem.eql(u8, b_type, "resource")) {
                    if (b_obj.get("resource")) |rv| {
                        if (rv == .object) {
                            if (rv.object.get("text")) |tv| {
                                if (tv == .string) {
                                    if (text_out.items.len > 0) try text_out.append(allocator, '\n');
                                    try text_out.appendSlice(allocator, tv.string);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (text_out.items.len == 0) {
        if (structured_json) |sc| {
            try text_out.appendSlice(allocator, sc);
        }
    }

    return .{
        .is_error = is_error,
        .text = try text_out.toOwnedSlice(allocator),
        .structured_json = structured_json,
        .content_json = content_json,
    };
}

test "builds and parses MCP JSON-RPC 2.0 requests, tools/list, tools/call, and notifications" {
    const allocator = std.testing.allocator;

    const init_req = try buildInitializeRequest(allocator, 1);
    defer allocator.free(init_req);
    try std.testing.expect(std.mem.indexOf(u8, init_req, "\"capabilities\":{}") != null);

    const call_req = try buildToolsCallRequest(allocator, 7, "query", "{\"sql\":\"SELECT 1\"}");
    defer allocator.free(call_req);
    try std.testing.expect(std.mem.endsWith(u8, call_req, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, call_req, "\"method\":\"tools/call\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, call_req, "\"sql\":\"SELECT 1\"") != null);

    const notif = try parseRpcLine(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{}}");
    defer notif.deinit(allocator);
    try std.testing.expect(notif == .notification);

    const list_env = try parseRpcLine(allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"ping\",\"description\":\"Ping server\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    defer list_env.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 2), list_env.response.id);

    const page = try parseToolsListResult(allocator, list_env.response.result_json);
    defer page.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), page.tools.len);
    try std.testing.expectEqualStrings("ping", page.tools[0].name);

    const call_res = try parseToolsCallResult(allocator, "{\"isError\":false,\"content\":[{\"type\":\"text\",\"text\":\"pong\"}],\"structuredContent\":{\"ok\":true}}");
    defer call_res.deinit(allocator);
    try std.testing.expect(!call_res.is_error);
    try std.testing.expectEqualStrings("pong", call_res.text);
    try std.testing.expectEqualStrings("{\"ok\":true}", call_res.structured_json.?);
}
