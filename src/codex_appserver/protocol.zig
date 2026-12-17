const std = @import("std");
const acp_protocol = @import("../acp/protocol.zig");
const image = @import("../image.zig");
const provider_mod = @import("../providers/provider.zig");
const stdio_rpc = @import("../stdio_rpc.zig");

const Allocator = std.mem.Allocator;

pub const SandboxMode = enum {
    read_only,
    workspace_write,
    danger_full_access,

    pub fn wireValue(self: SandboxMode) []const u8 {
        return switch (self) {
            .read_only => "read-only",
            .workspace_write => "workspace-write",
            .danger_full_access => "danger-full-access",
        };
    }
};

pub const ApprovalPolicy = enum {
    never,
    on_request,
    untrusted,

    pub fn wireValue(self: ApprovalPolicy) []const u8 {
        return switch (self) {
            .never => "never",
            .on_request => "on-request",
            .untrusted => "untrusted",
        };
    }
};

pub const ModelInfo = struct {
    id: []u8,
    display_name: []u8,
    is_default: bool = false,
    default_effort: ?[]u8 = null,
    supported_efforts: [][]u8 = &.{},

    pub fn deinit(self: ModelInfo, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.display_name);
        if (self.default_effort) |e| allocator.free(e);
        for (self.supported_efforts) |e| allocator.free(e);
        if (self.supported_efforts.len > 0) allocator.free(self.supported_efforts);
    }
};

pub const ModelsPage = struct {
    models: []ModelInfo,
    next_cursor: ?[]u8 = null,

    pub fn deinit(self: ModelsPage, allocator: Allocator) void {
        for (self.models) |m| m.deinit(allocator);
        if (self.models.len > 0) allocator.free(self.models);
        if (self.next_cursor) |c| allocator.free(c);
    }
};

pub const ThreadStartParams = struct {
    cwd: []const u8,
    model: ?[]const u8 = null,
    sandbox: SandboxMode = .workspace_write,
    approval_policy: ApprovalPolicy = .never,
    ephemeral: bool = true,
    developer_instructions: ?[]const u8 = null,
};

pub const ThreadMeta = struct {
    thread_id: []u8,
    model: []u8,
    reasoning_effort: ?[]u8 = null,

    pub fn deinit(self: ThreadMeta, allocator: Allocator) void {
        allocator.free(self.thread_id);
        allocator.free(self.model);
        if (self.reasoning_effort) |e| allocator.free(e);
    }
};

pub const TurnStartParams = struct {
    thread_id: []const u8,
    text: []const u8,
    images: []const image.Attachment = &.{},
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};

pub const TokenTotals = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    total_tokens: u64 = 0,
    context_window: ?u64 = null,
};

pub const ItemUpdate = struct {
    item_type: []u8,
    item_id: []u8,
    agent_text: ?[]u8 = null,
    tool: ?acp_protocol.ToolEvent = null,

    pub fn deinit(self: ItemUpdate, allocator: Allocator) void {
        allocator.free(self.item_type);
        allocator.free(self.item_id);
        if (self.agent_text) |t| allocator.free(t);
        if (self.tool) |t| t.deinit(allocator);
    }
};

pub const ItemDelta = struct {
    item_id: []u8,
    delta: []u8,

    pub fn deinit(self: ItemDelta, allocator: Allocator) void {
        allocator.free(self.item_id);
        allocator.free(self.delta);
    }
};

pub const TurnCompletion = struct {
    turn_id: []u8,
    status: []u8,
    error_message: ?[]u8 = null,

    pub fn deinit(self: TurnCompletion, allocator: Allocator) void {
        allocator.free(self.turn_id);
        allocator.free(self.status);
        if (self.error_message) |m| allocator.free(m);
    }
};

pub const ServerError = struct {
    message: []u8,
    will_retry: bool = false,

    pub fn deinit(self: ServerError, allocator: Allocator) void {
        allocator.free(self.message);
    }
};

pub const Notification = union(enum) {
    turn_started: []u8,
    turn_completed: TurnCompletion,
    agent_message_delta: []u8,
    plan_delta: []u8,
    reasoning_delta: []u8,
    command_output_delta: ItemDelta,
    mcp_progress: ItemDelta,
    item_started: ItemUpdate,
    item_completed: ItemUpdate,
    token_usage: struct {
        last: TokenTotals,
        total: TokenTotals,
    },
    server_error: ServerError,
    other,

    pub fn deinit(self: Notification, allocator: Allocator) void {
        switch (self) {
            .turn_started => |s| allocator.free(s),
            .turn_completed => |c| c.deinit(allocator),
            .agent_message_delta, .plan_delta, .reasoning_delta => |s| allocator.free(s),
            .command_output_delta, .mcp_progress => |d| d.deinit(allocator),
            .item_started, .item_completed => |u| u.deinit(allocator),
            .server_error => |e| e.deinit(allocator),
            .token_usage, .other => {},
        }
    }
};

pub fn buildInitializeRequest(
    allocator: Allocator,
    id: u64,
    client_name: []const u8,
    client_version: []const u8,
) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "initialize",
        .params = .{
            .clientInfo = .{
                .name = client_name,
                .title = "Simplex",
                .version = client_version,
            },
            .capabilities = .{
                .experimentalApi = false,
            },
        },
    });
}

pub fn buildInitializedNotification(allocator: Allocator) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .method = "initialized",
        .params = stdio_rpc.EmptyObject{},
    });
}

pub fn buildModelListRequest(allocator: Allocator, id: u64, cursor: ?[]const u8) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "model/list",
        .params = .{
            .cursor = cursor,
        },
    });
}

pub fn buildThreadStartRequest(allocator: Allocator, id: u64, params: ThreadStartParams) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "thread/start",
        .params = .{
            .cwd = params.cwd,
            .model = params.model,
            .sandbox = params.sandbox.wireValue(),
            .approvalPolicy = params.approval_policy.wireValue(),
            .ephemeral = params.ephemeral,
            .developerInstructions = params.developer_instructions,
        },
    });
}

pub fn buildTurnStartRequest(allocator: Allocator, id: u64, params: TurnStartParams) error{OutOfMemory}![]u8 {
    const input_json = try encodeUserInputArray(allocator, params.text, params.images);
    defer allocator.free(input_json);
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "turn/start",
        .params = .{
            .threadId = params.thread_id,
            .input = stdio_rpc.RawJson{ .raw = input_json },
            .model = params.model,
            .effort = params.effort,
        },
    });
}

pub fn buildTurnSteerRequest(
    allocator: Allocator,
    id: u64,
    thread_id: []const u8,
    turn_id: []const u8,
    text: []const u8,
) error{OutOfMemory}![]u8 {
    const input_json = try encodeUserInputArray(allocator, text, &.{});
    defer allocator.free(input_json);
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "turn/steer",
        .params = .{
            .threadId = thread_id,
            .expectedTurnId = turn_id,
            .input = stdio_rpc.RawJson{ .raw = input_json },
        },
    });
}

pub fn buildTurnInterruptRequest(
    allocator: Allocator,
    id: u64,
    thread_id: []const u8,
    turn_id: []const u8,
) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "turn/interrupt",
        .params = .{
            .threadId = thread_id,
            .turnId = turn_id,
        },
    });
}

pub fn buildApprovalDeclineResponse(
    allocator: Allocator,
    id_val: std.json.Value,
    method: []const u8,
) error{OutOfMemory}![]u8 {
    const id_json = try stdio_rpc.encodeJson(allocator, id_val);
    defer allocator.free(id_json);
    if (std.mem.eql(u8, method, "item/commandExecution/requestApproval") or
        std.mem.eql(u8, method, "item/fileChange/requestApproval"))
    {
        return stdio_rpc.encodeJsonLine(allocator, .{
            .jsonrpc = "2.0",
            .id = stdio_rpc.RawJson{ .raw = id_json },
            .result = .{ .decision = "decline" },
        });
    }
    if (std.mem.eql(u8, method, "item/permissions/requestApproval")) {
        return stdio_rpc.encodeJsonLine(allocator, .{
            .jsonrpc = "2.0",
            .id = stdio_rpc.RawJson{ .raw = id_json },
            .result = .{ .permissions = stdio_rpc.EmptyObject{} },
        });
    }
    if (std.mem.eql(u8, method, "mcpServer/elicitation/request")) {
        return stdio_rpc.encodeJsonLine(allocator, .{
            .jsonrpc = "2.0",
            .id = stdio_rpc.RawJson{ .raw = id_json },
            .result = .{ .action = "decline" },
        });
    }
    if (std.mem.eql(u8, method, "item/tool/requestUserInput")) {
        return stdio_rpc.encodeJsonLine(allocator, .{
            .jsonrpc = "2.0",
            .id = stdio_rpc.RawJson{ .raw = id_json },
            .result = .{ .answers = stdio_rpc.EmptyObject{} },
        });
    }
    if (std.mem.eql(u8, method, "applyPatchApproval") or
        std.mem.eql(u8, method, "execCommandApproval"))
    {
        return stdio_rpc.encodeJsonLine(allocator, .{
            .jsonrpc = "2.0",
            .id = stdio_rpc.RawJson{ .raw = id_json },
            .result = .{ .decision = .{ .denied = .{ .rejection = "Denied by Simplex policy" } } },
        });
    }
    return stdio_rpc.encodeJsonLine(allocator, .{
        .jsonrpc = "2.0",
        .id = stdio_rpc.RawJson{ .raw = id_json },
        .@"error" = .{
            .code = -32601,
            .message = "Unsupported client request",
        },
    });
}

fn encodeUserInputArray(
    allocator: Allocator,
    text: []const u8,
    images: []const image.Attachment,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    var count: usize = 0;

    if (text.len > 0 or images.len == 0) {
        const text_item = try stdio_rpc.encodeJson(allocator, .{
            .type = "text",
            .text = text,
        });
        defer allocator.free(text_item);
        try out.appendSlice(allocator, text_item);
        count += 1;
    }

    for (images) |attachment| {
        if (count > 0) try out.append(allocator, ',');
        const b64_len = std.base64.standard.Encoder.calcSize(attachment.bytes.len);
        const b64 = try allocator.alloc(u8, b64_len);
        defer allocator.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, attachment.bytes);
        const data_url = try std.fmt.allocPrint(allocator, "data:{s};base64,{s}", .{ attachment.format.mimeType(), b64 });
        defer allocator.free(data_url);
        const img_item = try stdio_rpc.encodeJson(allocator, .{
            .type = "image",
            .url = data_url,
        });
        defer allocator.free(img_item);
        try out.appendSlice(allocator, img_item);
        count += 1;
    }

    try out.append(allocator, ']');
    return out.toOwnedSlice(allocator);
}

pub fn appendTomlBasicString(allocator: Allocator, out: *std.ArrayList(u8), value: []const u8) error{OutOfMemory}!void {
    try out.append(allocator, '"');
    for (value) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => if (ch < 0x20 or ch == 0x7f) {
                try out.print(allocator, "\\u{x:0>4}", .{ch});
            } else {
                try out.append(allocator, ch);
            },
        }
    }
    try out.append(allocator, '"');
}

pub fn appendMcpServerConfigArgs(
    allocator: Allocator,
    argv: *std.ArrayList([]u8),
    server_name: []const u8,
    exe_path: []const u8,
    server_args: []const []const u8,
    cwd: []const u8,
    env_vars: []const acp_protocol.McpEnvVar,
    approved_tools: []const []const u8,
) error{OutOfMemory}!void {
    {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.print(allocator, "mcp_servers.{s}.command=", .{server_name});
        try appendTomlBasicString(allocator, &buf, exe_path);
        const flag = try allocator.dupe(u8, "-c");
        errdefer allocator.free(flag);
        try argv.append(allocator, flag);
        const val = try buf.toOwnedSlice(allocator);
        errdefer allocator.free(val);
        try argv.append(allocator, val);
    }

    {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.print(allocator, "mcp_servers.{s}.args=[", .{server_name});
        for (server_args, 0..) |arg, idx| {
            if (idx > 0) try buf.append(allocator, ',');
            try appendTomlBasicString(allocator, &buf, arg);
        }
        try buf.append(allocator, ']');
        const flag = try allocator.dupe(u8, "-c");
        errdefer allocator.free(flag);
        try argv.append(allocator, flag);
        const val = try buf.toOwnedSlice(allocator);
        errdefer allocator.free(val);
        try argv.append(allocator, val);
    }

    {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.print(allocator, "mcp_servers.{s}.cwd=", .{server_name});
        try appendTomlBasicString(allocator, &buf, cwd);
        const flag = try allocator.dupe(u8, "-c");
        errdefer allocator.free(flag);
        try argv.append(allocator, flag);
        const val = try buf.toOwnedSlice(allocator);
        errdefer allocator.free(val);
        try argv.append(allocator, val);
    }

    if (env_vars.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.print(allocator, "mcp_servers.{s}.env={{", .{server_name});
        for (env_vars, 0..) |entry, idx| {
            if (idx > 0) try buf.append(allocator, ',');
            try buf.appendSlice(allocator, entry.name);
            try buf.append(allocator, '=');
            try appendTomlBasicString(allocator, &buf, entry.value);
        }
        try buf.append(allocator, '}');
        const flag = try allocator.dupe(u8, "-c");
        errdefer allocator.free(flag);
        try argv.append(allocator, flag);
        const val = try buf.toOwnedSlice(allocator);
        errdefer allocator.free(val);
        try argv.append(allocator, val);
    }

    for (approved_tools) |tool_name| {
        const flag = try allocator.dupe(u8, "-c");
        errdefer allocator.free(flag);
        try argv.append(allocator, flag);
        const rule = try std.fmt.allocPrint(allocator, "mcp_servers.{s}.tools.{s}.approval_mode=\"approve\"", .{ server_name, tool_name });
        errdefer allocator.free(rule);
        try argv.append(allocator, rule);
    }

    {
        const flag = try allocator.dupe(u8, "-c");
        errdefer allocator.free(flag);
        try argv.append(allocator, flag);
        const enabled = try std.fmt.allocPrint(allocator, "mcp_servers.{s}.enabled=true", .{server_name});
        errdefer allocator.free(enabled);
        try argv.append(allocator, enabled);
    }
}

pub fn parseModelsPage(allocator: Allocator, result: std.json.Value) error{ OutOfMemory, InvalidResponse }!ModelsPage {
    if (result != .object) return error.InvalidResponse;
    const data_val = result.object.get("data") orelse return error.InvalidResponse;
    if (data_val != .array) return error.InvalidResponse;

    var models: std.ArrayList(ModelInfo) = .empty;
    errdefer {
        for (models.items) |m| m.deinit(allocator);
        models.deinit(allocator);
    }

    for (data_val.array.items) |entry| {
        if (entry != .object) continue;
        const hidden = boolField(entry.object, "hidden") orelse false;
        if (hidden) continue;
        const raw_id = stringField(entry.object, "id") orelse stringField(entry.object, "model") orelse continue;
        if (raw_id.len == 0) continue;
        const raw_display = stringField(entry.object, "displayName") orelse raw_id;

        const id = try allocator.dupe(u8, raw_id);
        errdefer allocator.free(id);
        const display_name = try allocator.dupe(u8, raw_display);
        errdefer allocator.free(display_name);
        const default_effort = if (stringField(entry.object, "defaultReasoningEffort")) |e|
            if (e.len > 0) try allocator.dupe(u8, e) else null
        else
            null;
        errdefer if (default_effort) |e| allocator.free(e);

        var efforts: std.ArrayList([]u8) = .empty;
        errdefer {
            for (efforts.items) |e| allocator.free(e);
            efforts.deinit(allocator);
        }
        if (entry.object.get("supportedReasoningEfforts")) |eff_val| {
            if (eff_val == .array) {
                for (eff_val.array.items) |opt| {
                    const eff_str: ?[]const u8 = switch (opt) {
                        .string => |s| s,
                        .object => |o| stringField(o, "reasoningEffort") orelse stringField(o, "effort") orelse stringField(o, "value"),
                        else => null,
                    };
                    if (eff_str) |s| {
                        if (s.len == 0) continue;
                        const copy = try allocator.dupe(u8, s);
                        errdefer allocator.free(copy);
                        try efforts.append(allocator, copy);
                    }
                }
            }
        }
        const owned_efforts = try efforts.toOwnedSlice(allocator);
        errdefer {
            for (owned_efforts) |e| allocator.free(e);
            if (owned_efforts.len > 0) allocator.free(owned_efforts);
        }

        try models.append(allocator, .{
            .id = id,
            .display_name = display_name,
            .is_default = boolField(entry.object, "isDefault") orelse false,
            .default_effort = default_effort,
            .supported_efforts = owned_efforts,
        });
    }

    const next_cursor = if (stringField(result.object, "nextCursor")) |c|
        if (c.len > 0) try allocator.dupe(u8, c) else null
    else
        null;
    errdefer if (next_cursor) |c| allocator.free(c);

    return .{
        .models = try models.toOwnedSlice(allocator),
        .next_cursor = next_cursor,
    };
}

pub fn parseThreadStartResult(allocator: Allocator, result: std.json.Value) error{ OutOfMemory, InvalidResponse }!ThreadMeta {
    if (result != .object) return error.InvalidResponse;
    const thread_val = result.object.get("thread") orelse return error.InvalidResponse;
    if (thread_val != .object) return error.InvalidResponse;
    const raw_id = stringField(thread_val.object, "id") orelse return error.InvalidResponse;
    if (raw_id.len == 0) return error.InvalidResponse;
    const raw_model = stringField(result.object, "model") orelse stringField(thread_val.object, "model") orelse "codex";
    const raw_effort = stringField(result.object, "reasoningEffort") orelse stringField(thread_val.object, "reasoningEffort");

    const thread_id = try allocator.dupe(u8, raw_id);
    errdefer allocator.free(thread_id);
    const model = try allocator.dupe(u8, raw_model);
    errdefer allocator.free(model);
    const reasoning_effort = if (raw_effort) |e|
        if (e.len > 0) try allocator.dupe(u8, e) else null
    else
        null;

    return .{
        .thread_id = thread_id,
        .model = model,
        .reasoning_effort = reasoning_effort,
    };
}

pub fn parseTurnStartResult(allocator: Allocator, result: std.json.Value) error{ OutOfMemory, InvalidResponse }![]u8 {
    if (result != .object) return error.InvalidResponse;
    const turn_val = result.object.get("turn") orelse return error.InvalidResponse;
    if (turn_val != .object) return error.InvalidResponse;
    const raw_id = stringField(turn_val.object, "id") orelse return error.InvalidResponse;
    if (raw_id.len == 0) return error.InvalidResponse;
    return allocator.dupe(u8, raw_id);
}

pub fn extractRpcError(allocator: Allocator, root: std.json.Value) error{OutOfMemory}!?[]u8 {
    if (root != .object) return null;
    const err_val = root.object.get("error") orelse return null;
    if (err_val != .object) return try allocator.dupe(u8, "RPC error");
    const msg = stringField(err_val.object, "message") orelse "RPC error";
    return try allocator.dupe(u8, msg);
}

pub fn parseNotification(allocator: Allocator, method: []const u8, params: ?std.json.Value) error{OutOfMemory}!Notification {
    const p = params orelse return .other;
    if (p != .object) return .other;

    if (std.mem.eql(u8, method, "item/agentMessage/delta")) {
        const delta = stringField(p.object, "delta") orelse return .other;
        return .{ .agent_message_delta = try allocator.dupe(u8, delta) };
    }
    if (std.mem.eql(u8, method, "item/plan/delta")) {
        const delta = stringField(p.object, "delta") orelse return .other;
        return .{ .plan_delta = try allocator.dupe(u8, delta) };
    }
    if (std.mem.eql(u8, method, "item/reasoning/textDelta") or
        std.mem.eql(u8, method, "item/reasoning/summaryTextDelta"))
    {
        const delta = stringField(p.object, "delta") orelse return .other;
        return .{ .reasoning_delta = try allocator.dupe(u8, delta) };
    }
    if (std.mem.eql(u8, method, "item/commandExecution/outputDelta")) {
        const item_id = stringField(p.object, "itemId") orelse return .other;
        const delta = stringField(p.object, "delta") orelse return .other;
        const owned_id = try allocator.dupe(u8, item_id);
        errdefer allocator.free(owned_id);
        const owned_delta = try allocator.dupe(u8, delta);
        return .{ .command_output_delta = .{ .item_id = owned_id, .delta = owned_delta } };
    }
    if (std.mem.eql(u8, method, "item/mcpToolCall/progress")) {
        const item_id = stringField(p.object, "itemId") orelse return .other;
        const msg = stringField(p.object, "message") orelse return .other;
        const owned_id = try allocator.dupe(u8, item_id);
        errdefer allocator.free(owned_id);
        const owned_delta = try allocator.dupe(u8, msg);
        return .{ .mcp_progress = .{ .item_id = owned_id, .delta = owned_delta } };
    }
    if (std.mem.eql(u8, method, "item/started")) {
        const item_val = p.object.get("item") orelse return .other;
        const update = try parseItemUpdate(allocator, item_val, false) orelse return .other;
        return .{ .item_started = update };
    }
    if (std.mem.eql(u8, method, "item/completed")) {
        const item_val = p.object.get("item") orelse return .other;
        const update = try parseItemUpdate(allocator, item_val, true) orelse return .other;
        return .{ .item_completed = update };
    }
    if (std.mem.eql(u8, method, "thread/tokenUsage/updated")) {
        const tu_val = p.object.get("tokenUsage") orelse return .other;
        if (tu_val != .object) return .other;
        const ctx_win = uintField(tu_val.object, "modelContextWindow");
        var last = parseTokenBreakdown(tu_val.object.get("last"));
        var total = parseTokenBreakdown(tu_val.object.get("total"));
        last.context_window = ctx_win;
        total.context_window = ctx_win;
        return .{ .token_usage = .{ .last = last, .total = total } };
    }
    if (std.mem.eql(u8, method, "turn/started")) {
        const turn_val = p.object.get("turn") orelse return .other;
        if (turn_val != .object) return .other;
        const raw_id = stringField(turn_val.object, "id") orelse return .other;
        return .{ .turn_started = try allocator.dupe(u8, raw_id) };
    }
    if (std.mem.eql(u8, method, "turn/completed")) {
        const turn_val = p.object.get("turn") orelse return .other;
        if (turn_val != .object) return .other;
        const raw_id = stringField(turn_val.object, "id") orelse "";
        const raw_status = stringField(turn_val.object, "status") orelse "completed";
        const err_msg: ?[]u8 = if (turn_val.object.get("error")) |ev| blk: {
            if (ev != .object) break :blk null;
            const m = stringField(ev.object, "message") orelse break :blk null;
            break :blk try allocator.dupe(u8, m);
        } else null;
        errdefer if (err_msg) |m| allocator.free(m);
        const turn_id = try allocator.dupe(u8, raw_id);
        errdefer allocator.free(turn_id);
        const status = try allocator.dupe(u8, raw_status);
        return .{ .turn_completed = .{
            .turn_id = turn_id,
            .status = status,
            .error_message = err_msg,
        } };
    }
    if (std.mem.eql(u8, method, "error")) {
        const err_val = p.object.get("error") orelse return .other;
        if (err_val != .object) return .other;
        const msg = stringField(err_val.object, "message") orelse "Codex server error";
        return .{ .server_error = .{
            .message = try allocator.dupe(u8, msg),
            .will_retry = boolField(p.object, "willRetry") orelse false,
        } };
    }
    return .other;
}

pub fn usageFromTokenDelta(prev_total: TokenTotals, current_total: TokenTotals, last_breakdown: TokenTotals) provider_mod.Usage {
    if (current_total.total_tokens > prev_total.total_tokens or
        current_total.input_tokens > prev_total.input_tokens or
        current_total.output_tokens > prev_total.output_tokens)
    {
        return .{
            .prompt_tokens = satSub(current_total.input_tokens, prev_total.input_tokens),
            .completion_tokens = satSub(current_total.output_tokens, prev_total.output_tokens),
            .cached_tokens = satSub(current_total.cached_tokens, prev_total.cached_tokens),
            .reasoning_tokens = satSub(current_total.reasoning_tokens, prev_total.reasoning_tokens),
        };
    }
    return .{
        .prompt_tokens = last_breakdown.input_tokens,
        .completion_tokens = last_breakdown.output_tokens,
        .cached_tokens = last_breakdown.cached_tokens,
        .reasoning_tokens = last_breakdown.reasoning_tokens,
    };
}

fn satSub(a: u64, b: u64) u64 {
    return if (a >= b) a - b else a;
}

fn parseTokenBreakdown(maybe_val: ?std.json.Value) TokenTotals {
    const val = maybe_val orelse return .{};
    if (val != .object) return .{};
    return .{
        .input_tokens = uintField(val.object, "inputTokens") orelse 0,
        .output_tokens = uintField(val.object, "outputTokens") orelse 0,
        .cached_tokens = uintField(val.object, "cachedInputTokens") orelse 0,
        .reasoning_tokens = uintField(val.object, "reasoningOutputTokens") orelse 0,
        .total_tokens = uintField(val.object, "totalTokens") orelse 0,
    };
}

fn parseItemUpdate(allocator: Allocator, item_val: std.json.Value, completed: bool) error{OutOfMemory}!?ItemUpdate {
    if (item_val != .object) return null;
    const raw_type = stringField(item_val.object, "type") orelse return null;
    const raw_id = stringField(item_val.object, "id") orelse "";

    const item_type = try allocator.dupe(u8, raw_type);
    errdefer allocator.free(item_type);
    const item_id = try allocator.dupe(u8, raw_id);
    errdefer allocator.free(item_id);

    var agent_text: ?[]u8 = null;
    errdefer if (agent_text) |t| allocator.free(t);
    var tool: ?acp_protocol.ToolEvent = null;
    errdefer if (tool) |t| t.deinit(allocator);

    if (std.mem.eql(u8, raw_type, "agentMessage")) {
        if (stringField(item_val.object, "text")) |t| {
            agent_text = try allocator.dupe(u8, t);
        }
    } else if (std.mem.eql(u8, raw_type, "mcpToolCall")) {
        tool = try parseMcpToolItem(allocator, item_val.object, raw_id, completed);
    } else if (std.mem.eql(u8, raw_type, "commandExecution")) {
        tool = try parseCommandItem(allocator, item_val.object, raw_id, completed);
    } else if (std.mem.eql(u8, raw_type, "fileChange")) {
        tool = try parseFileChangeItem(allocator, item_val.object, raw_id, completed);
    } else if (std.mem.eql(u8, raw_type, "webSearch")) {
        tool = try parseWebSearchItem(allocator, item_val.object, raw_id, completed);
    } else if (std.mem.eql(u8, raw_type, "dynamicToolCall")) {
        tool = try parseDynamicToolItem(allocator, item_val.object, raw_id, completed);
    }

    return .{
        .item_type = item_type,
        .item_id = item_id,
        .agent_text = agent_text,
        .tool = tool,
    };
}

fn parseMcpToolItem(
    allocator: Allocator,
    obj: std.json.ObjectMap,
    raw_id: []const u8,
    completed: bool,
) error{OutOfMemory}!acp_protocol.ToolEvent {
    const server = stringField(obj, "server") orelse "mcp";
    const tool_name = stringField(obj, "tool") orelse "tool";
    const full_name = if (server.len > 0)
        try std.fmt.allocPrint(allocator, "{s}.{s}", .{ server, tool_name })
    else
        try allocator.dupe(u8, tool_name);
    errdefer allocator.free(full_name);

    const command = if (obj.get("arguments")) |args_val|
        try stdio_rpc.encodeJson(allocator, args_val)
    else
        try allocator.dupe(u8, "{}");
    errdefer allocator.free(command);

    const output = try extractMcpOutput(allocator, obj);
    errdefer allocator.free(output);

    const status = parseItemStatus(stringField(obj, "status"), completed);
    const id_copy = try allocator.dupe(u8, raw_id);
    errdefer allocator.free(id_copy);
    const kind_copy = try allocator.dupe(u8, "mcp");
    errdefer allocator.free(kind_copy);
    const title_copy = try allocator.dupe(u8, full_name);

    return .{
        .tool_call_id = id_copy,
        .name = full_name,
        .kind = kind_copy,
        .title = title_copy,
        .command = command,
        .output = output,
        .status = status,
    };
}

fn extractMcpOutput(allocator: Allocator, obj: std.json.ObjectMap) error{OutOfMemory}![]u8 {
    if (obj.get("error")) |err_val| {
        if (err_val == .object) {
            if (stringField(err_val.object, "message")) |msg| {
                return allocator.dupe(u8, msg);
            }
        }
    }
    const res_val = obj.get("result") orelse return allocator.dupe(u8, "");
    if (res_val != .object) return stdio_rpc.encodeJson(allocator, res_val);
    if (res_val.object.get("content")) |content_val| {
        if (content_val == .array) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            for (content_val.array.items) |part| {
                if (part != .object) continue;
                if (stringField(part.object, "text")) |t| {
                    if (out.items.len > 0) try out.append(allocator, '\n');
                    try out.appendSlice(allocator, t);
                }
            }
            if (out.items.len > 0) return out.toOwnedSlice(allocator);
            out.deinit(allocator);
        }
    }
    if (res_val.object.get("structuredContent")) |sc| {
        if (sc != .null) return stdio_rpc.encodeJson(allocator, sc);
    }
    return allocator.dupe(u8, "");
}

fn parseCommandItem(
    allocator: Allocator,
    obj: std.json.ObjectMap,
    raw_id: []const u8,
    completed: bool,
) error{OutOfMemory}!acp_protocol.ToolEvent {
    const cmd = stringField(obj, "command") orelse "";
    const agg = stringField(obj, "aggregatedOutput") orelse "";
    const status = parseItemStatus(stringField(obj, "status"), completed);

    const id_copy = try allocator.dupe(u8, raw_id);
    errdefer allocator.free(id_copy);
    const name_copy = try allocator.dupe(u8, "bash");
    errdefer allocator.free(name_copy);
    const kind_copy = try allocator.dupe(u8, "execute");
    errdefer allocator.free(kind_copy);
    const title_copy = try allocator.dupe(u8, if (cmd.len > 0) cmd else "shell");
    errdefer allocator.free(title_copy);
    const cmd_copy = try allocator.dupe(u8, cmd);
    errdefer allocator.free(cmd_copy);
    const out_copy = try allocator.dupe(u8, agg);

    return .{
        .tool_call_id = id_copy,
        .name = name_copy,
        .kind = kind_copy,
        .title = title_copy,
        .command = cmd_copy,
        .output = out_copy,
        .status = status,
    };
}

fn parseFileChangeItem(
    allocator: Allocator,
    obj: std.json.ObjectMap,
    raw_id: []const u8,
    completed: bool,
) error{OutOfMemory}!acp_protocol.ToolEvent {
    var paths: std.ArrayList(u8) = .empty;
    errdefer paths.deinit(allocator);
    if (obj.get("changes")) |changes_val| {
        if (changes_val == .array) {
            for (changes_val.array.items) |ch| {
                if (ch != .object) continue;
                const p = stringField(ch.object, "path") orelse continue;
                if (paths.items.len > 0) try paths.appendSlice(allocator, ", ");
                try paths.appendSlice(allocator, p);
            }
        }
    }
    const summary = try paths.toOwnedSlice(allocator);
    errdefer allocator.free(summary);

    const status = parseItemStatus(stringField(obj, "status"), completed);
    const id_copy = try allocator.dupe(u8, raw_id);
    errdefer allocator.free(id_copy);
    const name_copy = try allocator.dupe(u8, "file_change");
    errdefer allocator.free(name_copy);
    const kind_copy = try allocator.dupe(u8, "edit");
    errdefer allocator.free(kind_copy);
    const title_copy = if (summary.len > 0)
        try std.fmt.allocPrint(allocator, "Edit {s}", .{summary})
    else
        try allocator.dupe(u8, "Edit files");
    errdefer allocator.free(title_copy);
    const out_copy = if (completed)
        try allocator.dupe(u8, stringField(obj, "status") orelse "completed")
    else
        try allocator.dupe(u8, "");

    return .{
        .tool_call_id = id_copy,
        .name = name_copy,
        .kind = kind_copy,
        .title = title_copy,
        .command = summary,
        .output = out_copy,
        .status = status,
    };
}

fn parseWebSearchItem(
    allocator: Allocator,
    obj: std.json.ObjectMap,
    raw_id: []const u8,
    completed: bool,
) error{OutOfMemory}!acp_protocol.ToolEvent {
    const query = stringField(obj, "query") orelse "";
    const id_copy = try allocator.dupe(u8, raw_id);
    errdefer allocator.free(id_copy);
    const name_copy = try allocator.dupe(u8, "web_search");
    errdefer allocator.free(name_copy);
    const kind_copy = try allocator.dupe(u8, "search");
    errdefer allocator.free(kind_copy);
    const title_copy = try allocator.dupe(u8, if (query.len > 0) query else "web_search");
    errdefer allocator.free(title_copy);
    const cmd_copy = try allocator.dupe(u8, query);
    errdefer allocator.free(cmd_copy);
    const out_copy = try allocator.dupe(u8, "");

    return .{
        .tool_call_id = id_copy,
        .name = name_copy,
        .kind = kind_copy,
        .title = title_copy,
        .command = cmd_copy,
        .output = out_copy,
        .status = if (completed) .completed else .in_progress,
    };
}

fn parseDynamicToolItem(
    allocator: Allocator,
    obj: std.json.ObjectMap,
    raw_id: []const u8,
    completed: bool,
) error{OutOfMemory}!acp_protocol.ToolEvent {
    const tool_name = stringField(obj, "tool") orelse "tool";
    const command = if (obj.get("arguments")) |args_val|
        try stdio_rpc.encodeJson(allocator, args_val)
    else
        try allocator.dupe(u8, "{}");
    errdefer allocator.free(command);

    const status = parseItemStatus(stringField(obj, "status"), completed);
    const id_copy = try allocator.dupe(u8, raw_id);
    errdefer allocator.free(id_copy);
    const name_copy = try allocator.dupe(u8, tool_name);
    errdefer allocator.free(name_copy);
    const kind_copy = try allocator.dupe(u8, "tool");
    errdefer allocator.free(kind_copy);
    const title_copy = try allocator.dupe(u8, tool_name);
    errdefer allocator.free(title_copy);
    const out_copy = try allocator.dupe(u8, "");

    return .{
        .tool_call_id = id_copy,
        .name = name_copy,
        .kind = kind_copy,
        .title = title_copy,
        .command = command,
        .output = out_copy,
        .status = status,
    };
}

fn parseItemStatus(raw: ?[]const u8, completed: bool) acp_protocol.ToolStatus {
    const s = raw orelse return if (completed) .completed else .in_progress;
    if (std.ascii.eqlIgnoreCase(s, "completed")) return .completed;
    if (std.ascii.eqlIgnoreCase(s, "failed") or std.ascii.eqlIgnoreCase(s, "declined")) return .failed;
    if (std.ascii.eqlIgnoreCase(s, "inProgress") or std.ascii.eqlIgnoreCase(s, "in_progress")) return .in_progress;
    return if (completed) .completed else .in_progress;
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn boolField(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn uintField(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

test "codex app-server protocol encodes MCP config TOML args and parses notifications" {
    const allocator = std.testing.allocator;

    var argv: std.ArrayList([]u8) = .empty;
    defer {
        for (argv.items) |a| allocator.free(a);
        argv.deinit(allocator);
    }
    const env_vars = [_]acp_protocol.McpEnvVar{
        .{ .name = "SIMPLEX_EVENT_SOCKET", .value = "/tmp/sock 1" },
    };
    try appendMcpServerConfigArgs(
        allocator,
        &argv,
        "simplex",
        "/opt/my path/simplex-agent",
        &.{ "mcp", "serve" },
        "/work/repo",
        &env_vars,
        &.{ "recall_search", "codemode" },
    );
    try std.testing.expectEqual(@as(usize, 14), argv.items.len);
    try std.testing.expectEqualStrings("-c", argv.items[0]);
    try std.testing.expectEqualStrings("mcp_servers.simplex.command=\"/opt/my path/simplex-agent\"", argv.items[1]);
    try std.testing.expectEqualStrings("mcp_servers.simplex.args=[\"mcp\",\"serve\"]", argv.items[3]);
    try std.testing.expectEqualStrings("mcp_servers.simplex.cwd=\"/work/repo\"", argv.items[5]);
    try std.testing.expectEqualStrings("mcp_servers.simplex.env={SIMPLEX_EVENT_SOCKET=\"/tmp/sock 1\"}", argv.items[7]);
    try std.testing.expectEqualStrings("mcp_servers.simplex.tools.recall_search.approval_mode=\"approve\"", argv.items[9]);
    try std.testing.expectEqualStrings("mcp_servers.simplex.tools.codemode.approval_mode=\"approve\"", argv.items[11]);
    try std.testing.expectEqualStrings("mcp_servers.simplex.enabled=true", argv.items[13]);

    const mcp_json =
        \\{"item":{"type":"mcpToolCall","id":"call_1","server":"simplex","tool":"recall_search","status":"completed","arguments":{"query":"CANARY"},"result":{"content":[{"type":"text","text":"CANARY_7749"}]}}}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, mcp_json, .{});
    defer parsed.deinit();
    const notif = try parseNotification(allocator, "item/completed", parsed.value);
    defer notif.deinit(allocator);
    try std.testing.expect(notif == .item_completed);
    const tool = notif.item_completed.tool.?;
    try std.testing.expectEqualStrings("simplex.recall_search", tool.name);
    try std.testing.expectEqualStrings("mcp", tool.kind);
    try std.testing.expectEqualStrings("CANARY_7749", tool.output);
    try std.testing.expectEqual(acp_protocol.ToolStatus.completed, tool.status);

    const prev = TokenTotals{ .input_tokens = 100, .output_tokens = 20, .cached_tokens = 50, .reasoning_tokens = 5, .total_tokens = 120 };
    const curr = TokenTotals{ .input_tokens = 350, .output_tokens = 90, .cached_tokens = 150, .reasoning_tokens = 25, .total_tokens = 440 };
    const delta = usageFromTokenDelta(prev, curr, .{});
    try std.testing.expectEqual(@as(?u64, 250), delta.prompt_tokens);
    try std.testing.expectEqual(@as(?u64, 70), delta.completion_tokens);
    try std.testing.expectEqual(@as(?u64, 100), delta.cached_tokens);
    try std.testing.expectEqual(@as(?u64, 20), delta.reasoning_tokens);
}
