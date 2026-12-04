const std = @import("std");
const provider_mod = @import("../providers/provider.zig");

const Allocator = std.mem.Allocator;

pub const acp_protocol_version: u32 = 1;

pub const McpEnvVar = struct {
    name: []const u8,
    value: []const u8,
};

pub const McpServerSpec = struct {
    name: []const u8,
    command: []const u8,
    args: []const []const u8 = &.{},
    env: []const McpEnvVar = &.{},
};

pub const SessionMeta = struct {
    session_id: []u8,
    current_model: []u8,
    available_models: [][]u8 = &.{},
    current_effort: ?[]u8 = null,
    available_efforts: [][]u8 = &.{},
    current_mode: ?[]u8 = null,
    available_modes: [][]u8 = &.{},

    pub fn deinit(self: SessionMeta, allocator: Allocator) void {
        allocator.free(self.session_id);
        allocator.free(self.current_model);
        for (self.available_models) |m| allocator.free(m);
        if (self.available_models.len > 0) allocator.free(self.available_models);
        if (self.current_effort) |e| allocator.free(e);
        for (self.available_efforts) |e| allocator.free(e);
        if (self.available_efforts.len > 0) allocator.free(self.available_efforts);
        if (self.current_mode) |m| allocator.free(m);
        for (self.available_modes) |m| allocator.free(m);
        if (self.available_modes.len > 0) allocator.free(self.available_modes);
    }
};

pub const ToolStatus = enum {
    pending,
    in_progress,
    completed,
    failed,

    pub fn parse(raw: []const u8) ToolStatus {
        if (std.ascii.eqlIgnoreCase(raw, "completed") or std.ascii.eqlIgnoreCase(raw, "done") or std.ascii.eqlIgnoreCase(raw, "succeeded")) return .completed;
        if (std.ascii.eqlIgnoreCase(raw, "failed") or std.ascii.eqlIgnoreCase(raw, "error") or std.ascii.eqlIgnoreCase(raw, "cancelled")) return .failed;
        if (std.ascii.eqlIgnoreCase(raw, "in_progress") or std.ascii.eqlIgnoreCase(raw, "running")) return .in_progress;
        return .pending;
    }

    pub fn isTerminal(self: ToolStatus) bool {
        return self == .completed or self == .failed;
    }
};

pub const ToolEvent = struct {
    tool_call_id: []u8,
    name: []u8,
    kind: []u8,
    title: []u8,
    command: []u8,
    output: []u8,
    status: ToolStatus,

    pub fn deinit(self: ToolEvent, allocator: Allocator) void {
        allocator.free(self.tool_call_id);
        allocator.free(self.name);
        allocator.free(self.kind);
        allocator.free(self.title);
        allocator.free(self.command);
        allocator.free(self.output);
    }
};

pub const SessionUpdate = union(enum) {
    agent_message_chunk: []u8,
    agent_thought_chunk: []u8,
    tool_call: ToolEvent,
    tool_call_update: ToolEvent,
    other,

    pub fn deinit(self: SessionUpdate, allocator: Allocator) void {
        switch (self) {
            .agent_message_chunk, .agent_thought_chunk => |t| allocator.free(t),
            .tool_call, .tool_call_update => |ev| ev.deinit(allocator),
            .other => {},
        }
    }
};

pub const RpcError = struct {
    code: i64,
    message: []u8,

    pub fn deinit(self: RpcError, allocator: Allocator) void {
        allocator.free(self.message);
    }
};

pub const IncomingMessage = union(enum) {
    response: struct {
        id: u64,
        result_json: []u8,
    },
    rpc_error: struct {
        id: ?u64,
        err: RpcError,
    },
    server_request: struct {
        id_json: []u8,
        method: []u8,
        params_json: []u8,
    },
    session_update: SessionUpdate,
    other_notification,

    pub fn deinit(self: IncomingMessage, allocator: Allocator) void {
        switch (self) {
            .response => |r| allocator.free(r.result_json),
            .rpc_error => |e| e.err.deinit(allocator),
            .server_request => |sr| {
                allocator.free(sr.id_json);
                allocator.free(sr.method);
                allocator.free(sr.params_json);
            },
            .session_update => |u| u.deinit(allocator),
            .other_notification => {},
        }
    }
};

pub const PromptResponse = struct {
    stop_reason: []u8,
    usage: ?provider_mod.Usage = null,

    pub fn deinit(self: PromptResponse, allocator: Allocator) void {
        allocator.free(self.stop_reason);
    }
};

pub fn buildInitializeRequest(allocator: Allocator, id: u64) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{\"protocolVersion\":{d},\"clientCapabilities\":{{}},\"clientInfo\":{{\"name\":\"simplex-agent\",\"version\":\"0.1.0\"}}}}}}\n",
        .{ id, acp_protocol_version },
    );
}

pub fn buildSessionNewRequest(
    allocator: Allocator,
    id: u64,
    cwd: []const u8,
    mcp_servers: []const McpServerSpec,
    system_prompt_append: ?[]const u8,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write("2.0") catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    jw.write(id) catch return error.OutOfMemory;
    jw.objectField("method") catch return error.OutOfMemory;
    jw.write("session/new") catch return error.OutOfMemory;
    jw.objectField("params") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("cwd") catch return error.OutOfMemory;
    jw.write(cwd) catch return error.OutOfMemory;
    jw.objectField("mcpServers") catch return error.OutOfMemory;
    try writeMcpServersArray(&jw, mcp_servers);
    if (system_prompt_append) |append_text| {
        const trimmed = std.mem.trim(u8, append_text, " \t\r\n");
        if (trimmed.len > 0) {
            jw.objectField("_meta") catch return error.OutOfMemory;
            jw.beginObject() catch return error.OutOfMemory;
            jw.objectField("antigravity") catch return error.OutOfMemory;
            jw.beginObject() catch return error.OutOfMemory;
            jw.objectField("systemPrompt") catch return error.OutOfMemory;
            jw.beginObject() catch return error.OutOfMemory;
            jw.objectField("append") catch return error.OutOfMemory;
            jw.write(trimmed) catch return error.OutOfMemory;
            jw.endObject() catch return error.OutOfMemory;
            jw.endObject() catch return error.OutOfMemory;
            jw.endObject() catch return error.OutOfMemory;
        }
    }
    jw.endObject() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn buildSessionLoadRequest(
    allocator: Allocator,
    id: u64,
    session_id: []const u8,
    cwd: []const u8,
    mcp_servers: []const McpServerSpec,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write("2.0") catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    jw.write(id) catch return error.OutOfMemory;
    jw.objectField("method") catch return error.OutOfMemory;
    jw.write("session/load") catch return error.OutOfMemory;
    jw.objectField("params") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("sessionId") catch return error.OutOfMemory;
    jw.write(session_id) catch return error.OutOfMemory;
    jw.objectField("cwd") catch return error.OutOfMemory;
    jw.write(cwd) catch return error.OutOfMemory;
    jw.objectField("mcpServers") catch return error.OutOfMemory;
    try writeMcpServersArray(&jw, mcp_servers);
    jw.endObject() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeMcpServersArray(jw: *std.json.Stringify, servers: []const McpServerSpec) error{OutOfMemory}!void {
    jw.beginArray() catch return error.OutOfMemory;
    for (servers) |srv| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("name") catch return error.OutOfMemory;
        jw.write(srv.name) catch return error.OutOfMemory;
        jw.objectField("command") catch return error.OutOfMemory;
        jw.write(srv.command) catch return error.OutOfMemory;
        jw.objectField("args") catch return error.OutOfMemory;
        jw.beginArray() catch return error.OutOfMemory;
        for (srv.args) |a| {
            jw.write(a) catch return error.OutOfMemory;
        }
        jw.endArray() catch return error.OutOfMemory;
        jw.objectField("env") catch return error.OutOfMemory;
        jw.beginArray() catch return error.OutOfMemory;
        for (srv.env) |item| {
            jw.beginObject() catch return error.OutOfMemory;
            jw.objectField("name") catch return error.OutOfMemory;
            jw.write(item.name) catch return error.OutOfMemory;
            jw.objectField("value") catch return error.OutOfMemory;
            jw.write(item.value) catch return error.OutOfMemory;
            jw.endObject() catch return error.OutOfMemory;
        }
        jw.endArray() catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
}

pub fn buildSetConfigOptionRequest(
    allocator: Allocator,
    id: u64,
    session_id: []const u8,
    config_id: []const u8,
    value: []const u8,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write("2.0") catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    jw.write(id) catch return error.OutOfMemory;
    jw.objectField("method") catch return error.OutOfMemory;
    jw.write("session/set_config_option") catch return error.OutOfMemory;
    jw.objectField("params") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("sessionId") catch return error.OutOfMemory;
    jw.write(session_id) catch return error.OutOfMemory;
    jw.objectField("configId") catch return error.OutOfMemory;
    jw.write(config_id) catch return error.OutOfMemory;
    jw.objectField("value") catch return error.OutOfMemory;
    jw.write(value) catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn buildSessionPromptRequest(
    allocator: Allocator,
    id: u64,
    session_id: []const u8,
    prompt_text: []const u8,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write("2.0") catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    jw.write(id) catch return error.OutOfMemory;
    jw.objectField("method") catch return error.OutOfMemory;
    jw.write("session/prompt") catch return error.OutOfMemory;
    jw.objectField("params") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("sessionId") catch return error.OutOfMemory;
    jw.write(session_id) catch return error.OutOfMemory;
    jw.objectField("prompt") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("type") catch return error.OutOfMemory;
    jw.write("text") catch return error.OutOfMemory;
    jw.objectField("text") catch return error.OutOfMemory;
    jw.write(prompt_text) catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    jw.endArray() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn buildSessionCancelNotification(allocator: Allocator, session_id: []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write("2.0") catch return error.OutOfMemory;
    jw.objectField("method") catch return error.OutOfMemory;
    jw.write("session/cancel") catch return error.OutOfMemory;
    jw.objectField("params") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("sessionId") catch return error.OutOfMemory;
    jw.write(session_id) catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn buildPermissionSelectedResponse(
    allocator: Allocator,
    id_json: []const u8,
    option_id: ?[]const u8,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw = std.json.Stringify{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write("2.0") catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    jw.beginWriteRaw() catch return error.OutOfMemory;
    out.writer.writeAll(id_json) catch return error.OutOfMemory;
    jw.endWriteRaw();
    jw.objectField("result") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("outcome") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    if (option_id) |opt| {
        jw.objectField("outcome") catch return error.OutOfMemory;
        jw.write("selected") catch return error.OutOfMemory;
        jw.objectField("optionId") catch return error.OutOfMemory;
        jw.write(opt) catch return error.OutOfMemory;
    } else {
        jw.objectField("outcome") catch return error.OutOfMemory;
        jw.write("cancelled") catch return error.OutOfMemory;
    }
    jw.endObject() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn selectPermissionOptionId(allocator: Allocator, params_json: []const u8) error{OutOfMemory}!?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, params_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const opts_val = parsed.value.object.get("options") orelse return null;
    if (opts_val != .array) return null;

    var allow_once: ?[]const u8 = null;
    var allow_always: ?[]const u8 = null;
    var fallback: ?[]const u8 = null;

    for (opts_val.array.items) |item| {
        if (item != .object) continue;
        const id_val = item.object.get("optionId") orelse continue;
        if (id_val != .string or id_val.string.len == 0) continue;
        if (fallback == null) fallback = id_val.string;
        if (item.object.get("kind")) |k| {
            if (k == .string) {
                if (std.mem.eql(u8, k.string, "allow_once") and allow_once == null) {
                    allow_once = id_val.string;
                } else if (std.mem.eql(u8, k.string, "allow_always") and allow_always == null) {
                    allow_always = id_val.string;
                }
            }
        }
    }

    const chosen = allow_once orelse allow_always orelse fallback orelse return null;
    return try allocator.dupe(u8, chosen);
}

pub fn parseIncomingLine(allocator: Allocator, line: []const u8) !IncomingMessage {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const obj = parsed.value.object;

    const method_val = obj.get("method");
    const id_val = obj.get("id");

    if (method_val) |mv| {
        if (mv != .string) return .other_notification;
        if (id_val) |iv| {
            const id_json = try std.json.Stringify.valueAlloc(allocator, iv, .{});
            errdefer allocator.free(id_json);
            const method_copy = try allocator.dupe(u8, mv.string);
            errdefer allocator.free(method_copy);
            const params_json = if (obj.get("params")) |pv|
                try std.json.Stringify.valueAlloc(allocator, pv, .{})
            else
                try allocator.dupe(u8, "{}");
            return .{ .server_request = .{
                .id_json = id_json,
                .method = method_copy,
                .params_json = params_json,
            } };
        }
        if (std.mem.eql(u8, mv.string, "session/update")) {
            if (obj.get("params")) |pv| {
                if (pv == .object) {
                    if (pv.object.get("update")) |uv| {
                        return .{ .session_update = try parseSessionUpdate(allocator, uv) };
                    }
                }
            }
        }
        return .other_notification;
    }

    const maybe_id: ?u64 = if (id_val) |iv| switch (iv) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    } else null;

    if (obj.get("error")) |ev| {
        var code: i64 = -32000;
        var msg: []const u8 = "ACP JSON-RPC error";
        if (ev == .object) {
            if (ev.object.get("code")) |c| {
                if (c == .integer) code = c.integer;
            }
            if (ev.object.get("message")) |m| {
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

    const req_id = maybe_id orelse return .other_notification;
    const res_val = obj.get("result") orelse return error.InvalidResponse;
    const res_json = try std.json.Stringify.valueAlloc(allocator, res_val, .{});
    return .{ .response = .{
        .id = req_id,
        .result_json = res_json,
    } };
}

fn parseSessionUpdate(allocator: Allocator, val: std.json.Value) error{OutOfMemory}!SessionUpdate {
    if (val != .object) return .other;
    const obj = val.object;
    const kind_val = obj.get("sessionUpdate") orelse return .other;
    if (kind_val != .string) return .other;

    if (std.mem.eql(u8, kind_val.string, "agent_message_chunk")) {
        const text = extractContentText(obj) orelse return .other;
        return .{ .agent_message_chunk = try allocator.dupe(u8, text) };
    }
    if (std.mem.eql(u8, kind_val.string, "agent_thought_chunk")) {
        const text = extractContentText(obj) orelse return .other;
        return .{ .agent_thought_chunk = try allocator.dupe(u8, text) };
    }
    if (std.mem.eql(u8, kind_val.string, "tool_call")) {
        return .{ .tool_call = try parseToolEvent(allocator, obj) };
    }
    if (std.mem.eql(u8, kind_val.string, "tool_call_update")) {
        return .{ .tool_call_update = try parseToolEvent(allocator, obj) };
    }
    return .other;
}

fn extractContentText(obj: std.json.ObjectMap) ?[]const u8 {
    const content = obj.get("content") orelse return null;
    if (content == .string) return content.string;
    if (content == .object) {
        if (content.object.get("text")) |tv| {
            if (tv == .string) return tv.string;
        }
    }
    return null;
}

fn parseToolEvent(allocator: Allocator, obj: std.json.ObjectMap) error{OutOfMemory}!ToolEvent {
    const id_s = getStringField(obj, "toolCallId") orelse "";
    const name_s = getStringField(obj, "name") orelse "";
    const kind_s = getStringField(obj, "kind") orelse "";
    const title_s = getStringField(obj, "title") orelse "";
    const status_s = getStringField(obj, "status") orelse "in_progress";

    const raw_input_obj: ?std.json.ObjectMap = blk: {
        if (obj.get("rawInput")) |ri| {
            if (ri == .object) break :blk ri.object;
        }
        if (obj.get("args")) |ai| {
            if (ai == .object) break :blk ai.object;
        }
        break :blk null;
    };

    const output_owned = try extractToolOutputText(allocator, obj);
    errdefer allocator.free(output_owned);
    const id_copy = try allocator.dupe(u8, id_s);
    errdefer allocator.free(id_copy);

    if (raw_input_obj) |ri| {
        const mcp_server = getStringField(ri, "ServerName") orelse getStringField(ri, "server_name");
        const mcp_tool = getStringField(ri, "ToolName") orelse getStringField(ri, "tool_name");
        if (mcp_server != null and mcp_tool != null and mcp_server.?.len > 0 and mcp_tool.?.len > 0) {
            const srv = mcp_server.?;
            const tl = mcp_tool.?;
            const name_copy = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ srv, tl });
            errdefer allocator.free(name_copy);
            const kind_copy = try allocator.dupe(u8, "mcp");
            errdefer allocator.free(kind_copy);

            const args_val = ri.get("Arguments") orelse ri.get("arguments");
            const args_obj: ?std.json.ObjectMap = if (args_val) |av| (if (av == .object) av.object else null) else null;

            const title_copy: []u8 = blk: {
                if (args_obj) |ao| {
                    if (getStringField(ao, "reasoning")) |r| {
                        const trimmed = std.mem.trim(u8, r, " \t\r\n");
                        if (trimmed.len > 0) break :blk try allocator.dupe(u8, trimmed);
                    }
                    if (std.mem.eql(u8, tl, "recall_search")) {
                        if (getStringField(ao, "query")) |q| {
                            const trimmed = std.mem.trim(u8, q, " \t\r\n");
                            if (trimmed.len > 0) break :blk try std.fmt.allocPrint(allocator, "recall \"{s}\"", .{trimmed});
                        }
                        break :blk try allocator.dupe(u8, "recall recent");
                    }
                    if (std.mem.eql(u8, tl, "park")) {
                        const action = getStringField(ao, "action") orelse "add";
                        if (std.ascii.eqlIgnoreCase(action, "clear")) {
                            if (ao.get("id")) |id_v| {
                                if (id_v == .integer and id_v.integer >= 0) {
                                    break :blk try std.fmt.allocPrint(allocator, "park clear #{d}", .{id_v.integer});
                                }
                            }
                            break :blk try allocator.dupe(u8, "park clear all");
                        }
                        if (std.ascii.eqlIgnoreCase(action, "list")) {
                            break :blk try allocator.dupe(u8, "park list");
                        }
                        if (getStringField(ao, "message")) |m| {
                            const trimmed = std.mem.trim(u8, m, " \t\r\n");
                            if (trimmed.len > 0) break :blk try std.fmt.allocPrint(allocator, "park: {s}", .{trimmed});
                        }
                        break :blk try allocator.dupe(u8, "park");
                    }
                }
                if (std.mem.eql(u8, tl, "codemode")) break :blk try allocator.dupe(u8, "codemode");
                if (std.mem.eql(u8, tl, "park")) break :blk try allocator.dupe(u8, "park");
                if (std.ascii.eqlIgnoreCase(srv, "simplex")) break :blk try allocator.dupe(u8, tl);
                break :blk try std.fmt.allocPrint(allocator, "{s}.{s}", .{ srv, tl });
            };
            errdefer allocator.free(title_copy);

            const cmd_copy: []u8 = blk: {
                if (args_obj) |ao| {
                    if (std.mem.eql(u8, tl, "codemode")) {
                        if (getStringField(ao, "code")) |code| {
                            if (code.len > 0) break :blk try allocator.dupe(u8, code);
                        }
                    }
                }
                if (args_val) |av| {
                    if (av != .null) break :blk try std.json.Stringify.valueAlloc(allocator, av, .{});
                }
                if (std.ascii.eqlIgnoreCase(srv, "simplex")) break :blk try allocator.dupe(u8, tl);
                break :blk try std.fmt.allocPrint(allocator, "{s}.{s}", .{ srv, tl });
            };

            return .{
                .tool_call_id = id_copy,
                .name = name_copy,
                .kind = kind_copy,
                .title = title_copy,
                .command = cmd_copy,
                .output = output_owned,
                .status = ToolStatus.parse(status_s),
            };
        }
    }

    var cmd_s: []const u8 = title_s;
    if (raw_input_obj) |ri| {
        if (getStringField(ri, "CommandLine")) |c| {
            cmd_s = c;
        } else if (getStringField(ri, "command")) |c| {
            cmd_s = c;
        } else if (getStringField(ri, "Path")) |p| {
            cmd_s = p;
        } else if (getStringField(ri, "query")) |q| {
            cmd_s = q;
        }
    }
    if (cmd_s.len == 0) cmd_s = name_s;

    const name_copy = try allocator.dupe(u8, name_s);
    errdefer allocator.free(name_copy);
    const kind_copy = try allocator.dupe(u8, kind_s);
    errdefer allocator.free(kind_copy);
    const title_copy = try allocator.dupe(u8, if (title_s.len > 0) title_s else cmd_s);
    errdefer allocator.free(title_copy);
    const cmd_copy = try allocator.dupe(u8, cmd_s);

    return .{
        .tool_call_id = id_copy,
        .name = name_copy,
        .kind = kind_copy,
        .title = title_copy,
        .command = cmd_copy,
        .output = output_owned,
        .status = ToolStatus.parse(status_s),
    };
}

fn extractToolOutputText(allocator: Allocator, obj: std.json.ObjectMap) error{OutOfMemory}![]u8 {
    if (obj.get("content")) |content_val| {
        if (content_val == .array) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            for (content_val.array.items) |item| {
                if (item != .object) continue;
                if (item.object.get("content")) |inner| {
                    if (inner == .object) {
                        if (getStringField(inner.object, "text")) |t| {
                            if (out.items.len > 0) try out.append(allocator, '\n');
                            try out.appendSlice(allocator, t);
                        }
                    }
                } else if (getStringField(item.object, "text")) |t| {
                    if (out.items.len > 0) try out.append(allocator, '\n');
                    try out.appendSlice(allocator, t);
                }
            }
            if (out.items.len > 0) return out.toOwnedSlice(allocator);
            out.deinit(allocator);
        }
    }
    if (obj.get("rawOutput")) |ro| {
        switch (ro) {
            .string => |s| return allocator.dupe(u8, s),
            .object => |ro_obj| {
                if (getStringField(ro_obj, "output")) |s| return allocator.dupe(u8, s);
                if (getStringField(ro_obj, "stdout")) |s| return allocator.dupe(u8, s);
                if (getStringField(ro_obj, "text")) |s| return allocator.dupe(u8, s);
                return std.json.Stringify.valueAlloc(allocator, ro, .{});
            },
            .null => {},
            else => return std.json.Stringify.valueAlloc(allocator, ro, .{}),
        }
    }
    return allocator.dupe(u8, "");
}

pub fn parseSessionNewResult(allocator: Allocator, result_json: []const u8) !SessionMeta {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const obj = parsed.value.object;

    const sid_s = getStringField(obj, "sessionId") orelse return error.InvalidResponse;
    if (sid_s.len == 0) return error.InvalidResponse;

    var current_model: []const u8 = "agy";
    var models_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (models_list.items) |m| allocator.free(m);
        models_list.deinit(allocator);
    }
    var current_effort: ?[]const u8 = null;
    var efforts_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (efforts_list.items) |e| allocator.free(e);
        efforts_list.deinit(allocator);
    }
    var current_mode: ?[]const u8 = null;
    var modes_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (modes_list.items) |m| allocator.free(m);
        modes_list.deinit(allocator);
    }

    if (obj.get("configOptions")) |co_val| {
        if (co_val == .array) {
            for (co_val.array.items) |opt| {
                if (opt != .object) continue;
                const id_s = getStringField(opt.object, "id") orelse continue;
                const cur_s = getStringField(opt.object, "currentValue");
                if (std.mem.eql(u8, id_s, "model")) {
                    if (cur_s) |c| current_model = c;
                    try collectSelectValues(allocator, opt.object, &models_list);
                } else if (std.mem.eql(u8, id_s, "thought_level")) {
                    current_effort = cur_s;
                    try collectSelectValues(allocator, opt.object, &efforts_list);
                } else if (std.mem.eql(u8, id_s, "mode")) {
                    current_mode = cur_s;
                    try collectSelectValues(allocator, opt.object, &modes_list);
                }
            }
        }
    }

    if (models_list.items.len == 0) {
        if (obj.get("models")) |m_val| {
            if (m_val == .object) {
                if (getStringField(m_val.object, "currentModelId")) |c| current_model = c;
                if (m_val.object.get("availableModels")) |av| {
                    if (av == .array) {
                        for (av.array.items) |item| {
                            if (item != .object) continue;
                            if (getStringField(item.object, "modelId")) |mid| {
                                try models_list.append(allocator, try allocator.dupe(u8, mid));
                            }
                        }
                    }
                }
            }
        }
    }

    if (modes_list.items.len == 0) {
        if (obj.get("modes")) |md_val| {
            if (md_val == .object) {
                if (getStringField(md_val.object, "currentModeId")) |c| current_mode = c;
                if (md_val.object.get("availableModes")) |av| {
                    if (av == .array) {
                        for (av.array.items) |item| {
                            if (item != .object) continue;
                            if (getStringField(item.object, "id")) |mid| {
                                try modes_list.append(allocator, try allocator.dupe(u8, mid));
                            }
                        }
                    }
                }
            }
        }
    }

    const sid_copy = try allocator.dupe(u8, sid_s);
    errdefer allocator.free(sid_copy);
    const model_copy = try allocator.dupe(u8, current_model);
    errdefer allocator.free(model_copy);
    const effort_copy = if (current_effort) |e| try allocator.dupe(u8, e) else null;
    errdefer if (effort_copy) |e| allocator.free(e);
    const mode_copy = if (current_mode) |m| try allocator.dupe(u8, m) else null;
    errdefer if (mode_copy) |m| allocator.free(m);

    return .{
        .session_id = sid_copy,
        .current_model = model_copy,
        .available_models = try models_list.toOwnedSlice(allocator),
        .current_effort = effort_copy,
        .available_efforts = try efforts_list.toOwnedSlice(allocator),
        .current_mode = mode_copy,
        .available_modes = try modes_list.toOwnedSlice(allocator),
    };
}

pub fn parsePromptResult(allocator: Allocator, result_json: []const u8) !PromptResponse {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const obj = parsed.value.object;

    const stop_s = getStringField(obj, "stopReason") orelse "end_turn";
    var usage: ?provider_mod.Usage = null;
    if (obj.get("usage")) |uv| {
        if (uv == .object) {
            const uo = uv.object;
            const parsed_usage = provider_mod.Usage{
                .prompt_tokens = getU64Field(uo, "inputTokens"),
                .completion_tokens = getU64Field(uo, "outputTokens"),
                .reasoning_tokens = getU64Field(uo, "thoughtTokens"),
                .cached_tokens = getU64Field(uo, "cachedReadTokens"),
            };
            if (parsed_usage.prompt_tokens != null or parsed_usage.completion_tokens != null or parsed_usage.reasoning_tokens != null) {
                usage = parsed_usage;
            }
        }
    }

    return .{
        .stop_reason = try allocator.dupe(u8, stop_s),
        .usage = usage,
    };
}

fn collectSelectValues(allocator: Allocator, obj: std.json.ObjectMap, list: *std.ArrayList([]u8)) error{OutOfMemory}!void {
    const opts = obj.get("options") orelse return;
    if (opts != .array) return;
    for (opts.array.items) |item| {
        if (item != .object) continue;
        if (getStringField(item.object, "value")) |v| {
            try list.append(allocator, try allocator.dupe(u8, v));
        }
    }
}

fn getStringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getU64Field(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

test "parses agy acp session/new configOptions, streaming updates, permission options, and prompt usage" {
    const allocator = std.testing.allocator;

    const sess_json =
        \\{"sessionId":"abc-123","configOptions":[
        \\  {"id":"model","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon"},{"value":"claude-opus-5-5"}]},
        \\  {"id":"thought_level","currentValue":"high","options":[{"value":"low"},{"value":"high"},{"value":"xhigh"}]},
        \\  {"id":"mode","currentValue":"default","options":[{"value":"default"},{"value":"auto"}]}
        \\]}
    ;
    const meta = try parseSessionNewResult(allocator, sess_json);
    defer meta.deinit(allocator);
    try std.testing.expectEqualStrings("abc-123", meta.session_id);
    try std.testing.expectEqualStrings("gemini-4-neon", meta.current_model);
    try std.testing.expectEqual(@as(usize, 2), meta.available_models.len);
    try std.testing.expectEqualStrings("high", meta.current_effort.?);
    try std.testing.expectEqual(@as(usize, 3), meta.available_efforts.len);

    const chunk_msg = try parseIncomingLine(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"abc-123\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}}}");
    defer chunk_msg.deinit(allocator);
    try std.testing.expectEqualStrings("hi", chunk_msg.session_update.agent_message_chunk);

    const perm_opt = (try selectPermissionOptionId(allocator, "{\"options\":[{\"optionId\":\"deny\",\"kind\":\"reject_once\"},{\"optionId\":\"allow1\",\"kind\":\"allow_once\"}]}")).?;
    defer allocator.free(perm_opt);
    try std.testing.expectEqualStrings("allow1", perm_opt);

    const prompt_res = try parsePromptResult(allocator, "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":15621,\"outputTokens\":27,\"cachedReadTokens\":400,\"thoughtTokens\":24}}");
    defer prompt_res.deinit(allocator);
    try std.testing.expectEqualStrings("end_turn", prompt_res.stop_reason);
    try std.testing.expectEqual(@as(u64, 15621), prompt_res.usage.?.prompt_tokens.?);
    try std.testing.expectEqual(@as(u64, 27), prompt_res.usage.?.completion_tokens.?);
    try std.testing.expectEqual(@as(u64, 400), prompt_res.usage.?.cached_tokens.?);
    try std.testing.expectEqual(@as(u64, 24), prompt_res.usage.?.reasoning_tokens.?);
}

test "parseIncomingLine normalizes call_mcp_tool for codemode and recall and buildSessionNewRequest encodes systemPrompt append" {
    const allocator = std.testing.allocator;

    const req_with_append = try buildSessionNewRequest(allocator, 7, "/tmp/ws", &.{}, "Configured MCP servers: alpha");
    defer allocator.free(req_with_append);
    try std.testing.expect(std.mem.indexOf(u8, req_with_append, "\"_meta\":{\"antigravity\":{\"systemPrompt\":{\"append\":\"Configured MCP servers: alpha\"}}}") != null);

    const req_without_append = try buildSessionNewRequest(allocator, 8, "/tmp/ws", &.{}, null);
    defer allocator.free(req_without_append);
    try std.testing.expect(std.mem.indexOf(u8, req_without_append, "\"_meta\"") == null);

    const cm_line =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"tc1","name":"call_mcp_tool","kind":"execute","status":"in_progress","title":"MCP Tool codemode","rawInput":{"ServerName":"simplex","ToolName":"codemode","Arguments":{"reasoning":"Check git status","code":"return bash('git status').stdout;"}}}}}
    ;
    const cm_msg = try parseIncomingLine(allocator, cm_line);
    defer cm_msg.deinit(allocator);
    const cm_ev = cm_msg.session_update.tool_call;
    try std.testing.expectEqualStrings("simplex.codemode", cm_ev.name);
    try std.testing.expectEqualStrings("mcp", cm_ev.kind);
    try std.testing.expectEqualStrings("Check git status", cm_ev.title);
    try std.testing.expectEqualStrings("return bash('git status').stdout;", cm_ev.command);

    const rc_line =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"tc2","name":"call_mcp_tool","kind":"execute","status":"completed","title":"MCP Tool recall_search","rawInput":{"ServerName":"simplex","ToolName":"recall_search","Arguments":{"query":"ECONNRESET","limit":5}}}}}
    ;
    const rc_msg = try parseIncomingLine(allocator, rc_line);
    defer rc_msg.deinit(allocator);
    const rc_ev = rc_msg.session_update.tool_call;
    try std.testing.expectEqualStrings("simplex.recall_search", rc_ev.name);
    try std.testing.expectEqualStrings("mcp", rc_ev.kind);
    try std.testing.expectEqualStrings("recall \"ECONNRESET\"", rc_ev.title);

    const pk_line =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"tc3","name":"call_mcp_tool","kind":"execute","status":"completed","title":"MCP Tool park","rawInput":{"ServerName":"simplex","ToolName":"park","Arguments":{"action":"add","message":"check logs"}}}}}
    ;
    const pk_msg = try parseIncomingLine(allocator, pk_line);
    defer pk_msg.deinit(allocator);
    const pk_ev = pk_msg.session_update.tool_call;
    try std.testing.expectEqualStrings("simplex.park", pk_ev.name);
    try std.testing.expectEqualStrings("mcp", pk_ev.kind);
    try std.testing.expectEqualStrings("park: check logs", pk_ev.title);

    const rt_line =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"tc4","name":"call_mcp_tool","kind":"execute","status":"completed","title":"MCP Tool recall_read_turn","rawInput":{"ServerName":"simplex","ToolName":"recall_read_turn","Arguments":{"session_id":"s1","turn_id":42}}}}}
    ;
    const rt_msg = try parseIncomingLine(allocator, rt_line);
    defer rt_msg.deinit(allocator);
    const rt_ev = rt_msg.session_update.tool_call;
    try std.testing.expectEqualStrings("simplex.recall_read_turn", rt_ev.name);
    try std.testing.expectEqualStrings("recall_read_turn", rt_ev.title);
}
