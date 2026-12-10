const std = @import("std");
const image = @import("../image.zig");
const provider_mod = @import("../providers/provider.zig");
const stdio_rpc = @import("../stdio_rpc.zig");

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
    has_config_options: bool = false,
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
    config_options_update: SessionMeta,
    current_mode_update: []u8,
    other,

    pub fn deinit(self: SessionUpdate, allocator: Allocator) void {
        switch (self) {
            .agent_message_chunk, .agent_thought_chunk => |t| allocator.free(t),
            .tool_call, .tool_call_update => |ev| ev.deinit(allocator),
            .config_options_update => |meta| meta.deinit(allocator),
            .current_mode_update => |mode| allocator.free(mode),
            .other => {},
        }
    }
};

pub const RpcError = struct {
    code: i64,
    auth_error: bool = false,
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
    session_closed: bool = false,

    pub fn deinit(self: PromptResponse, allocator: Allocator) void {
        allocator.free(self.stop_reason);
    }
};

pub fn buildInitializeRequest(allocator: Allocator, id: u64) error{OutOfMemory}![]u8 {
    const build_options = @import("build_options");
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "initialize",
        .params = .{
            .protocolVersion = acp_protocol_version,
            .clientCapabilities = stdio_rpc.EmptyObject{},
            .clientInfo = .{
                .name = "simplex-agent",
                .version = build_options.version,
            },
        },
    });
}

pub fn parseWorkerCapability(allocator: Allocator, result_json: []const u8) !bool {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result_json, .{});
    defer parsed.deinit();
    var value = parsed.value;
    for ([_][]const u8{ "agentCapabilities", "_meta", "antigravity", "systemPrompt", "append" }) |key| {
        if (value != .object) return false;
        value = value.object.get(key) orelse return false;
    }
    return value == .bool and value.bool;
}

pub fn buildUnsupportedClientRequest(allocator: Allocator, id_json: []const u8) Allocator.Error![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = stdio_rpc.RawJson{ .raw = id_json },
        .@"error" = .{ .code = @as(i32, -32601), .message = "Client method unavailable in this ACP session" },
    });
}

pub fn parsePromptImageCapability(allocator: Allocator, result_json: []const u8) !bool {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const agent_caps = parsed.value.object.get("agentCapabilities") orelse return false;
    if (agent_caps != .object) return false;
    const prompt_caps = agent_caps.object.get("promptCapabilities") orelse return false;
    if (prompt_caps != .object) return false;
    const image_cap = prompt_caps.object.get("image") orelse return false;
    return image_cap == .bool and image_cap.bool;
}

pub fn buildSessionNewRequest(
    allocator: Allocator,
    id: u64,
    cwd: []const u8,
    mcp_servers: []const McpServerSpec,
    system_prompt_append: ?[]const u8,
) error{OutOfMemory}![]u8 {
    const trimmed_append = if (system_prompt_append) |append_text| blk: {
        const trimmed = std.mem.trim(u8, append_text, " \t\r\n");
        break :blk if (trimmed.len > 0) trimmed else null;
    } else null;
    if (trimmed_append) |append| {
        return stdio_rpc.encodeJsonLine(allocator, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = "session/new",
            .params = .{
                .cwd = cwd,
                .mcpServers = mcp_servers,
                ._meta = .{
                    .antigravity = .{
                        .systemPrompt = .{
                            .append = append,
                        },
                    },
                },
            },
        });
    }
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/new",
        .params = .{
            .cwd = cwd,
            .mcpServers = mcp_servers,
        },
    });
}

pub fn buildSessionLoadRequest(
    allocator: Allocator,
    id: u64,
    session_id: []const u8,
    cwd: []const u8,
    mcp_servers: []const McpServerSpec,
) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/load",
        .params = .{
            .sessionId = session_id,
            .cwd = cwd,
            .mcpServers = mcp_servers,
        },
    });
}

pub fn buildSetConfigOptionRequest(
    allocator: Allocator,
    id: u64,
    session_id: []const u8,
    config_id: []const u8,
    value: []const u8,
) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/set_config_option",
        .params = .{
            .sessionId = session_id,
            .configId = config_id,
            .value = value,
        },
    });
}

const PromptPart = struct {
    type: []const u8,
    text: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    data: ?[]const u8 = null,
};

pub fn buildSessionPromptRequest(
    allocator: Allocator,
    id: u64,
    session_id: []const u8,
    prompt_text: []const u8,
) error{OutOfMemory}![]u8 {
    return buildSessionPromptRequestWithImages(allocator, id, session_id, prompt_text, &.{});
}

pub fn buildSessionPromptRequestWithImages(
    allocator: Allocator,
    id: u64,
    session_id: []const u8,
    prompt_text: []const u8,
    images: []const image.Attachment,
) error{OutOfMemory}![]u8 {
    const text_part: PromptPart = .{ .type = "text", .text = prompt_text };
    if (images.len == 0) return encodePromptParts(allocator, id, session_id, &.{text_part});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const text_count: usize = if (prompt_text.len == 0) 0 else 1;
    const parts = try scratch.alloc(PromptPart, text_count + images.len);
    if (text_count != 0) parts[0] = text_part;
    const encoder = std.base64.standard.Encoder;
    for (images, parts[text_count..]) |attachment, *part| {
        const buffer = try scratch.alloc(u8, encoder.calcSize(attachment.bytes.len));
        part.* = .{
            .type = "image",
            .mimeType = attachment.format.mimeType(),
            .data = encoder.encode(buffer, attachment.bytes),
        };
    }
    return encodePromptParts(allocator, id, session_id, parts);
}

fn encodePromptParts(
    allocator: Allocator,
    id: u64,
    session_id: []const u8,
    parts: []const PromptPart,
) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/prompt",
        .params = .{
            .sessionId = session_id,
            .prompt = parts,
        },
    });
}

pub fn buildSessionCancelNotification(allocator: Allocator, session_id: []const u8) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .method = "session/cancel",
        .params = .{
            .sessionId = session_id,
        },
    });
}

pub fn buildPermissionSelectedResponse(
    allocator: Allocator,
    id_json: []const u8,
    option_id: ?[]const u8,
) error{OutOfMemory}![]u8 {
    if (option_id) |opt| {
        return stdio_rpc.encodeJsonLine(allocator, .{
            .jsonrpc = "2.0",
            .id = stdio_rpc.RawJson{ .raw = id_json },
            .result = .{
                .outcome = .{
                    .outcome = "selected",
                    .optionId = opt,
                },
            },
        });
    }
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = stdio_rpc.RawJson{ .raw = id_json },
        .result = .{
            .outcome = .{
                .outcome = "cancelled",
            },
        },
    });
}

pub const PermissionDenial = union(enum) {
    selected: []const u8,
    cancelled,
};

pub fn selectPermissionDenial(options: std.json.Value) PermissionDenial {
    if (options != .array) return .cancelled;
    for (options.array.items) |option| {
        const id = rejectOptionId(option) orelse continue;
        if (std.mem.eql(u8, id, "denied")) return .{ .selected = id };
    }
    for (options.array.items) |option| {
        const id = rejectOptionId(option) orelse continue;
        if (!std.mem.eql(u8, id, "abort") and !std.mem.eql(u8, id, "timed_out")) return .{ .selected = id };
    }
    return .cancelled;
}

fn rejectOptionId(option: std.json.Value) ?[]const u8 {
    if (option != .object) return null;
    const kind = getStringField(option.object, "kind") orelse return null;
    if (!std.mem.eql(u8, kind, "reject_once") and !std.mem.eql(u8, kind, "reject_always")) return null;
    const id = getStringField(option.object, "optionId") orelse return null;
    return if (id.len > 0) id else null;
}

pub fn selectWorkerPermissionOption(allocator: Allocator, params_json: []const u8, session_id: []const u8) !?[]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, params_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const params = parsed.value.object;
    if (!std.mem.eql(u8, getStringField(params, "sessionId") orelse return null, session_id)) return null;
    const call = params.get("toolCall") orelse return null;
    if (call != .object or !std.mem.eql(u8, getStringField(call.object, "name") orelse return null, "call_mcp_tool")) return null;
    const input = call.object.get("rawInput") orelse return null;
    if (input != .object) return null;
    if (!std.mem.eql(u8, getStringField(input.object, "ServerName") orelse return null, "simplex")) return null;
    if (!std.mem.eql(u8, getStringField(input.object, "ToolName") orelse return null, "codemode")) return null;
    const options = params.get("options") orelse return null;
    if (options != .array) return null;
    for (options.array.items) |option| {
        if (option != .object) continue;
        const kind = getStringField(option.object, "kind") orelse continue;
        if (!std.mem.eql(u8, kind, "allow_once")) continue;
        const id = getStringField(option.object, "optionId") orelse continue;
        if (id.len == 0) continue;
        return try allocator.dupe(u8, id);
    }
    return null;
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

    for (opts_val.array.items) |item| {
        if (item != .object) continue;
        const id_val = item.object.get("optionId") orelse continue;
        if (id_val != .string or id_val.string.len == 0) continue;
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

    const chosen = allow_once orelse allow_always orelse return null;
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
                .auth_error = code == -32000 or isAuthFailure(ev),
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

fn isAuthFailure(ev: std.json.Value) bool {
    if (ev != .object) return false;
    const data = ev.object.get("data") orelse return false;
    if (data != .object) return false;
    const detail = getStringField(data.object, "message") orelse return false;
    return std.mem.indexOf(u8, detail, "401 Unauthorized") != null or
        std.mem.indexOf(u8, detail, "Incorrect API key") != null;
}

pub fn parsePermissionDenied(allocator: Allocator, json: []const u8, session: []const u8) Allocator.Error!?ToolEvent {
    const root = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer root.deinit();
    if (root.value != .object) return null;
    const params = root.value.object;
    if (!std.mem.eql(u8, getStringField(params, "sessionId") orelse return null, session)) return null;
    const call = params.get("toolCall") orelse return null;
    if (call != .object or getStringField(call.object, "toolCallId") == null) return null;
    var event = try parseToolEvent(allocator, call.object);
    errdefer event.deinit(allocator);
    const title = try allocator.dupe(u8, "Permission denied (optional ACP backend)");
    errdefer allocator.free(title);
    const output = try allocator.dupe(u8, "Simplex cannot request approval here and denied the adapter's permission request.");
    allocator.free(event.title);
    allocator.free(event.output);
    event.title = title;
    event.output = output;
    event.status = .failed;
    return event;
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
    if (std.mem.eql(u8, kind_val.string, "current_mode_update")) {
        if (getStringField(obj, "currentModeId")) |mode| return .{ .current_mode_update = try allocator.dupe(u8, mode) };
    }
    if (std.mem.eql(u8, kind_val.string, "config_option_update")) {
        return .{ .config_options_update = try parseSessionMeta(allocator, obj, "", "") };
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
        if (try tryParseMcpToolEvent(allocator, ri, id_copy, output_owned, ToolStatus.parse(status_s))) |ev| {
            return ev;
        }
    }

    var cmd_s: []const u8 = title_s;
    if (raw_input_obj) |ri| {
        cmd_s = getStringField(ri, "CommandLine") orelse
            getStringField(ri, "command") orelse
            getStringField(ri, "Path") orelse
            getStringField(ri, "query") orelse
            cmd_s;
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

fn tryParseMcpToolEvent(
    allocator: Allocator,
    ri: std.json.ObjectMap,
    id_copy: []u8,
    output_owned: []u8,
    status: ToolStatus,
) error{OutOfMemory}!?ToolEvent {
    const srv = getStringField(ri, "ServerName") orelse getStringField(ri, "server_name") orelse return null;
    const tl = getStringField(ri, "ToolName") orelse getStringField(ri, "tool_name") orelse return null;
    if (srv.len == 0 or tl.len == 0) return null;

    const name_copy = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ srv, tl });
    errdefer allocator.free(name_copy);
    const kind_copy = try allocator.dupe(u8, "mcp");
    errdefer allocator.free(kind_copy);

    const args_val = ri.get("Arguments") orelse ri.get("arguments");
    const args_obj: ?std.json.ObjectMap = if (args_val) |av| (if (av == .object) av.object else null) else null;

    const title_copy = try formatMcpToolTitle(allocator, srv, tl, args_obj);
    errdefer allocator.free(title_copy);
    const cmd_copy = try formatMcpToolCommand(allocator, srv, tl, args_val, args_obj);

    return .{
        .tool_call_id = id_copy,
        .name = name_copy,
        .kind = kind_copy,
        .title = title_copy,
        .command = cmd_copy,
        .output = output_owned,
        .status = status,
    };
}

fn formatMcpToolTitle(
    allocator: Allocator,
    srv: []const u8,
    tl: []const u8,
    args_obj: ?std.json.ObjectMap,
) error{OutOfMemory}![]u8 {
    if (args_obj) |ao| {
        if (getStringField(ao, "reasoning")) |r| {
            const trimmed = std.mem.trim(u8, r, " \t\r\n");
            if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
        }
        if (std.mem.eql(u8, tl, "recall_search")) {
            if (getStringField(ao, "query")) |q| {
                const trimmed = std.mem.trim(u8, q, " \t\r\n");
                if (trimmed.len > 0) return std.fmt.allocPrint(allocator, "recall \"{s}\"", .{trimmed});
            }
            return allocator.dupe(u8, "recall recent");
        }
        if (std.mem.eql(u8, tl, "park")) {
            return formatMcpParkTitle(allocator, ao);
        }
    }
    if (std.mem.eql(u8, tl, "codemode")) return allocator.dupe(u8, "codemode");
    if (std.mem.eql(u8, tl, "park")) return allocator.dupe(u8, "park");
    if (std.ascii.eqlIgnoreCase(srv, "simplex")) return allocator.dupe(u8, tl);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ srv, tl });
}

fn formatMcpParkTitle(allocator: Allocator, ao: std.json.ObjectMap) error{OutOfMemory}![]u8 {
    const action = getStringField(ao, "action") orelse "add";
    if (std.ascii.eqlIgnoreCase(action, "clear")) {
        if (ao.get("id")) |id_v| {
            if (id_v == .integer and id_v.integer >= 0) {
                return std.fmt.allocPrint(allocator, "park clear #{d}", .{id_v.integer});
            }
        }
        return allocator.dupe(u8, "park clear all");
    }
    if (std.ascii.eqlIgnoreCase(action, "list")) {
        return allocator.dupe(u8, "park list");
    }
    if (getStringField(ao, "message")) |m| {
        const trimmed = std.mem.trim(u8, m, " \t\r\n");
        if (trimmed.len > 0) return std.fmt.allocPrint(allocator, "park: {s}", .{trimmed});
    }
    return allocator.dupe(u8, "park");
}

fn formatMcpToolCommand(
    allocator: Allocator,
    srv: []const u8,
    tl: []const u8,
    args_val: ?std.json.Value,
    args_obj: ?std.json.ObjectMap,
) error{OutOfMemory}![]u8 {
    if (args_obj) |ao| {
        if (std.mem.eql(u8, tl, "codemode")) {
            if (getStringField(ao, "code")) |code| {
                if (code.len > 0) return allocator.dupe(u8, code);
            }
        }
    }
    if (args_val) |av| {
        if (av != .null) return std.json.Stringify.valueAlloc(allocator, av, .{});
    }
    if (std.ascii.eqlIgnoreCase(srv, "simplex")) return allocator.dupe(u8, tl);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ srv, tl });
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
    return parseSessionNewResultWithDefault(allocator, result_json, "agy");
}

pub fn parseSessionNewResultWithDefault(allocator: Allocator, result_json: []const u8, default_model: []const u8) !SessionMeta {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const obj = parsed.value.object;

    const sid_s = getStringField(obj, "sessionId") orelse return error.InvalidResponse;
    if (sid_s.len == 0) return error.InvalidResponse;

    return parseSessionMeta(allocator, obj, sid_s, default_model);
}

pub fn parseConfigResult(allocator: Allocator, result_json: []const u8) !SessionMeta {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    return parseSessionMeta(allocator, parsed.value.object, "", "");
}

fn parseSessionMeta(allocator: Allocator, obj: std.json.ObjectMap, sid_s: []const u8, default_model: []const u8) error{OutOfMemory}!SessionMeta {
    var current_model = default_model;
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

    var has_config_options = false;
    if (obj.get("configOptions")) |co_val| {
        if (co_val == .array) {
            has_config_options = true;
            for (co_val.array.items) |opt| {
                if (opt != .object) continue;
                const id_s = getStringField(opt.object, "id") orelse continue;
                const cur_s = getStringField(opt.object, "currentValue");
                if (std.mem.eql(u8, id_s, "model")) {
                    if (cur_s) |c| current_model = c;
                    try collectSelectValues(allocator, opt.object, &models_list);
                } else if (std.mem.eql(u8, id_s, "thought_level") or std.mem.eql(u8, id_s, "reasoning_effort")) {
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
        if (try collectFallbackSelectValues(allocator, obj, "models", "currentModelId", "availableModels", "modelId", &models_list)) |c| {
            current_model = c;
        }
    }
    if (modes_list.items.len == 0) {
        if (try collectFallbackSelectValues(allocator, obj, "modes", "currentModeId", "availableModes", "id", &modes_list)) |c| {
            current_mode = c;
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

    const models = try models_list.toOwnedSlice(allocator);
    errdefer {
        for (models) |model| allocator.free(model);
        allocator.free(models);
    }
    const efforts = try efforts_list.toOwnedSlice(allocator);
    errdefer {
        for (efforts) |effort| allocator.free(effort);
        allocator.free(efforts);
    }
    return .{
        .has_config_options = has_config_options,
        .session_id = sid_copy,
        .current_model = model_copy,
        .available_models = models,
        .current_effort = effort_copy,
        .available_efforts = efforts,
        .current_mode = mode_copy,
        .available_modes = try modes_list.toOwnedSlice(allocator),
    };
}

fn collectFallbackSelectValues(
    allocator: Allocator,
    root: std.json.ObjectMap,
    section_key: []const u8,
    current_key: []const u8,
    available_key: []const u8,
    item_id_key: []const u8,
    out: *std.ArrayList([]u8),
) error{OutOfMemory}!?[]const u8 {
    const section_val = root.get(section_key) orelse return null;
    if (section_val != .object) return null;
    if (section_val.object.get(available_key)) |av| {
        if (av == .array) {
            for (av.array.items) |item| {
                if (item != .object) continue;
                if (getStringField(item.object, item_id_key)) |item_id| {
                    try out.ensureUnusedCapacity(allocator, 1);
                    out.appendAssumeCapacity(try allocator.dupe(u8, item_id));
                }
            }
        }
    }
    return getStringField(section_val.object, current_key);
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
    const session_closed = if (obj.get("_meta")) |meta|
        meta == .object and if (meta.object.get("simplexSessionClosed")) |flag| flag == .bool and flag.bool else false
    else
        false;

    return .{
        .stop_reason = try allocator.dupe(u8, stop_s),
        .usage = usage,
        .session_closed = session_closed,
    };
}

fn collectSelectValues(allocator: Allocator, obj: std.json.ObjectMap, list: *std.ArrayList([]u8)) error{OutOfMemory}!void {
    const opts = obj.get("options") orelse return;
    if (opts != .array) return;
    for (opts.array.items) |item| {
        if (item != .object) continue;
        if (getStringField(item.object, "value")) |v| {
            try list.ensureUnusedCapacity(allocator, 1);
            list.appendAssumeCapacity(try allocator.dupe(u8, v));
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

test "selectPermissionDenial prefers continuing without the action and never picks abort or timeout" {
    const cases = [_]struct { options: []const u8, expected: ?[]const u8 }{
        .{ .options = "[{\"optionId\":\"approved\",\"kind\":\"allow_once\"},{\"optionId\":\"abort\",\"kind\":\"reject_once\"},{\"optionId\":\"denied\",\"kind\":\"reject_once\"}]", .expected = "denied" },
        .{ .options = "[{\"optionId\":\"abort\",\"kind\":\"reject_once\"},{\"optionId\":\"network-policy-amendment-deny\",\"kind\":\"reject_always\"}]", .expected = "network-policy-amendment-deny" },
        .{ .options = "[{\"optionId\":\"approved\",\"kind\":\"allow_once\"},{\"optionId\":\"abort\",\"kind\":\"reject_once\"},{\"optionId\":\"timed_out\",\"kind\":\"reject_once\"}]", .expected = null },
        .{ .options = "[{\"optionId\":\"denied\",\"kind\":\"allow_once\"}]", .expected = null },
        .{ .options = "{}", .expected = null },
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.options, .{});
        defer parsed.deinit();
        switch (selectPermissionDenial(parsed.value)) {
            .selected => |id| try std.testing.expectEqualStrings(case.expected orelse return error.TestUnexpectedResult, id),
            .cancelled => try std.testing.expectEqual(@as(?[]const u8, null), case.expected),
        }
    }
}

test "parseIncomingLine normalizes call_mcp_tool for codemode and recall and buildSessionNewRequest encodes systemPrompt append" {
    const allocator = std.testing.allocator;

    const init_req = try buildInitializeRequest(allocator, 1);
    defer allocator.free(init_req);
    try std.testing.expect(std.mem.indexOf(u8, init_req, "\"clientCapabilities\":{}") != null);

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

test "ACP prompt requests carry ordered inline images with MIME types and unchanged text prompts" {
    const allocator = std.testing.allocator;
    const images = [_]image.Attachment{
        .{ .format = .png, .bytes = "\x00\xff" },
        .{ .format = .jpeg, .bytes = "\xff" },
    };
    const mixed = try buildSessionPromptRequestWithImages(allocator, 10, "session-1", "compare", &images);
    defer allocator.free(mixed);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"session-1\",\"prompt\":[" ++
            "{\"type\":\"text\",\"text\":\"compare\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"AP8=\"}," ++
            "{\"type\":\"image\",\"mimeType\":\"image/jpeg\",\"data\":\"/w==\"}]}}\n",
        mixed,
    );

    const image_only = try buildSessionPromptRequestWithImages(allocator, 11, "session-1", "", images[0..1]);
    defer allocator.free(image_only);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, image_only, .{});
    defer parsed.deinit();
    const parts = parsed.value.object.get("params").?.object.get("prompt").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), parts.len);
    try std.testing.expectEqualStrings("image", parts[0].object.get("type").?.string);

    const text_only = try buildSessionPromptRequest(allocator, 12, "session-1", "plain text");
    defer allocator.free(text_only);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"session-1\",\"prompt\":[{\"type\":\"text\",\"text\":\"plain text\"}]}}\n",
        text_only,
    );
}

test "worker ACP permission is limited to one-time approval of its own codemode tool" {
    const allocator = std.testing.allocator;
    const Request = struct {
        sessionId: []const u8 = "worker-session",
        toolCall: struct {
            name: []const u8 = "call_mcp_tool",
            rawInput: struct { ServerName: []const u8 = "simplex", ToolName: []const u8 = "codemode" } = .{},
        } = .{},
        options: []const struct { kind: []const u8, optionId: []const u8 } = &.{
            .{ .kind = "allow_always", .optionId = "always" },
            .{ .kind = "allow_once", .optionId = "once" },
        },
    };
    const cases = [_]struct { request: Request, allowed: bool = false }{
        .{ .request = .{}, .allowed = true },
        .{ .request = .{ .sessionId = "other-session" } },
        .{ .request = .{ .toolCall = .{ .name = "run_command" } } },
        .{ .request = .{ .toolCall = .{ .rawInput = .{ .ServerName = "other" } } } },
        .{ .request = .{ .toolCall = .{ .rawInput = .{ .ToolName = "recall_search" } } } },
        .{ .request = .{ .options = &.{.{ .kind = "allow_always", .optionId = "always" }} } },
    };
    for (cases) |case| {
        const params = try stdio_rpc.encodeJson(allocator, case.request);
        defer allocator.free(params);
        const choice = try selectWorkerPermissionOption(allocator, params, "worker-session");
        defer if (choice) |id| allocator.free(id);
        if (case.allowed) {
            try std.testing.expectEqualStrings("once", choice orelse return error.MissingPermission);
        } else {
            try std.testing.expectEqual(@as(?[]u8, null), choice);
        }
    }
}

test "selectPermissionOptionId returns null unless allow_once or allow_always is offered" {
    const allocator = std.testing.allocator;

    const reject_only = try selectPermissionOptionId(
        allocator,
        "{\"options\":[{\"optionId\":\"deny_once\",\"kind\":\"reject_once\"},{\"optionId\":\"deny_always\",\"kind\":\"reject_always\"}]}",
    );
    try std.testing.expectEqual(@as(?[]u8, null), reject_only);

    const unknown_kind = try selectPermissionOptionId(
        allocator,
        "{\"options\":[{\"optionId\":\"opt0\",\"kind\":\"prompt_user\"},{\"optionId\":\"opt1\"}]}",
    );
    try std.testing.expectEqual(@as(?[]u8, null), unknown_kind);

    const prefer_once = (try selectPermissionOptionId(
        allocator,
        "{\"options\":[{\"optionId\":\"always\",\"kind\":\"allow_always\"},{\"optionId\":\"once\",\"kind\":\"allow_once\"}]}",
    )).?;
    defer allocator.free(prefer_once);
    try std.testing.expectEqualStrings("once", prefer_once);

    const fallback_always = (try selectPermissionOptionId(
        allocator,
        "{\"options\":[{\"optionId\":\"deny\",\"kind\":\"reject_once\"},{\"optionId\":\"always\",\"kind\":\"allow_always\"}]}",
    )).?;
    defer allocator.free(fallback_always);
    try std.testing.expectEqualStrings("always", fallback_always);
}
