const std = @import("std");
const codemode_mod = @import("../agent/codemode.zig");
const event_bus = @import("../acp/event_bus.zig");
const event_log = @import("../journal/event_log.zig");
const mcp_config_mod = @import("config.zig");
const mcp_manager_mod = @import("manager.zig");
const recall = @import("../journal/recall.zig");
const tools_mod = @import("../agent/tools.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

const max_line_bytes: usize = 4 * 1024 * 1024;

pub const ServerContext = struct {
    workspace: Dir,
    mcp_manager: ?*mcp_manager_mod.Manager = null,
    parking_lot: ?*tools_mod.ParkingLot = null,
    event_sender: ?*event_bus.EventSender = null,
};

pub fn filterSelfProxyingServers(allocator: Allocator, cfg: *mcp_config_mod.LoadedConfig) error{OutOfMemory}!void {
    if (cfg.servers.len == 0) return;

    var kept: std.ArrayList(mcp_config_mod.ServerConfig) = .empty;
    errdefer {
        for (kept.items) |srv| srv.deinit(allocator);
        kept.deinit(allocator);
    }

    var dropped_any = false;
    for (cfg.servers) |srv| {
        if (isSelfProxyingServer(srv)) {
            srv.deinit(allocator);
            dropped_any = true;
            continue;
        }
        try kept.append(allocator, srv);
    }
    if (!dropped_any) {
        kept.deinit(allocator);
        return;
    }
    allocator.free(cfg.servers);
    cfg.servers = try kept.toOwnedSlice(allocator);
}

fn isSelfProxyingServer(srv: mcp_config_mod.ServerConfig) bool {
    var i: usize = 0;
    while (i + 1 < srv.args.len) : (i += 1) {
        if (std.mem.eql(u8, srv.args[i], "mcp") and std.mem.eql(u8, srv.args[i + 1], "serve")) {
            if (srv.command) |cmd| {
                const base = std.fs.path.basename(cmd);
                if (std.mem.indexOf(u8, base, "simplex") != null or std.mem.eql(u8, srv.name, "simplex")) {
                    return true;
                }
            }
        }
    }
    return false;
}

pub fn runStdio(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    environ_map: *const std.process.Environ.Map,
) !void {
    var mcp_cfg = mcp_config_mod.loadForWorkspace(allocator, io, environ_map) catch mcp_config_mod.LoadedConfig{};
    try filterSelfProxyingServers(allocator, &mcp_cfg);
    const mcp_cache_path = mcp_config_mod.resolveCachePath(allocator, environ_map) catch null;
    defer if (mcp_cache_path) |p| allocator.free(p);

    var mcp_mgr = try mcp_manager_mod.Manager.init(
        allocator,
        io,
        mcp_cfg,
        mcp_cache_path,
        environ_map,
        workspace,
    );
    defer mcp_mgr.deinit();

    var parking_lot = tools_mod.ParkingLot{};
    defer parking_lot.deinit(allocator);

    var event_sender = try event_bus.EventSender.initFromEnv(allocator, io, environ_map);
    defer if (event_sender) |*sender| sender.deinit();

    const ctx: ServerContext = .{
        .workspace = workspace,
        .mcp_manager = &mcp_mgr,
        .parking_lot = &parking_lot,
        .event_sender = if (event_sender != null) &event_sender.? else null,
    };

    const stdin_file = std.Io.File.stdin();
    const stdout_file = std.Io.File.stdout();

    var read_buf: [8192]u8 = undefined;
    var reader = stdin_file.reader(io, &read_buf);
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);

    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (chunk.len == 0) break;

        var start: usize = 0;
        while (start < chunk.len) {
            if (std.mem.indexOfScalarPos(u8, chunk, start, '\n')) |nl| {
                const part = chunk[start..nl];
                if (line_buf.items.len + part.len <= max_line_bytes) {
                    try line_buf.appendSlice(allocator, part);
                    const reply = try handleRequestLineWithContext(allocator, io, ctx, line_buf.items);
                    if (reply) |bytes| {
                        defer allocator.free(bytes);
                        try writeAll(io, stdout_file, bytes);
                        try writeAll(io, stdout_file, "\n");
                    }
                    _ = mcp_mgr.reapIdle();
                }
                line_buf.clearRetainingCapacity();
                start = nl + 1;
            } else {
                const rest = chunk[start..];
                if (line_buf.items.len + rest.len <= max_line_bytes) {
                    try line_buf.appendSlice(allocator, rest);
                } else {
                    line_buf.clearRetainingCapacity();
                }
                start = chunk.len;
            }
        }
        reader.interface.toss(chunk.len);
    }

    if (line_buf.items.len > 0) {
        if (try handleRequestLineWithContext(allocator, io, ctx, line_buf.items)) |bytes| {
            defer allocator.free(bytes);
            try writeAll(io, stdout_file, bytes);
            try writeAll(io, stdout_file, "\n");
        }
    }
}

fn writeAll(io: Io, file: std.Io.File, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = try file.writeStreaming(io, &.{}, &.{bytes[offset..]}, 1);
        if (n == 0) return error.WriteFailed;
        offset += n;
    }
}

pub fn handleRequestLine(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    raw_line: []const u8,
) error{OutOfMemory}!?[]u8 {
    return handleRequestLineWithContext(allocator, io, .{ .workspace = workspace }, raw_line);
}

pub fn handleRequestLineWithContext(
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    raw_line: []const u8,
) error{OutOfMemory}!?[]u8 {
    const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (trimmed.len == 0) return null;

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch {
        return try buildErrorResponse(allocator, "null", -32700, "Parse error");
    };
    defer parsed.deinit();

    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    const id_val = obj.get("id") orelse return null;
    const id_json = try std.json.Stringify.valueAlloc(allocator, id_val, .{});
    defer allocator.free(id_json);

    const method = if (obj.get("method")) |m| (if (m == .string) m.string else "") else "";
    if (std.mem.eql(u8, method, "initialize")) {
        return try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{{\"tools\":{{}}}},\"serverInfo\":{{\"name\":\"simplex\",\"version\":\"0.1.0\"}}}}}}",
            .{id_json},
        );
    }
    if (std.mem.eql(u8, method, "ping")) {
        return try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id_json});
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        return try buildToolsListResponse(allocator, id_json, ctx.mcp_manager);
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        const params = obj.get("params") orelse return try buildErrorResponse(allocator, id_json, -32602, "Missing params");
        if (params != .object) return try buildErrorResponse(allocator, id_json, -32602, "Invalid params");
        const tool_name = if (params.object.get("name")) |v| (if (v == .string) v.string else "") else "";
        const args_obj: ?std.json.ObjectMap = if (params.object.get("arguments")) |v| (if (v == .object) v.object else null) else null;

        const call_result = dispatchToolCall(allocator, io, ctx, tool_name, args_obj) catch |err| {
            const err_text = try std.fmt.allocPrint(allocator, "Tool call failed: {s}", .{@errorName(err)});
            defer allocator.free(err_text);
            return try buildToolTextResponse(allocator, id_json, err_text, true);
        };
        defer allocator.free(call_result.text);
        return try buildToolTextResponse(allocator, id_json, call_result.text, call_result.is_error);
    }

    return try buildErrorResponse(allocator, id_json, -32601, "Method not found");
}

const ToolCallOutput = struct {
    text: []u8,
    is_error: bool = false,
};

fn dispatchToolCall(
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    tool_name: []const u8,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    if (std.mem.eql(u8, tool_name, "codemode")) {
        return handleCodemodeTool(allocator, io, ctx, args_obj);
    }
    if (std.mem.eql(u8, tool_name, "park")) {
        return handleParkTool(allocator, io, ctx, args_obj);
    }
    if (std.mem.eql(u8, tool_name, "recall_search")) {
        return handleRecallSearchTool(allocator, io, ctx.workspace, args_obj);
    }
    if (std.mem.eql(u8, tool_name, "recall_read_event")) {
        return handleRecallReadEventTool(allocator, io, ctx.workspace, args_obj);
    }
    if (std.mem.eql(u8, tool_name, "recall_read_turn")) {
        return handleRecallReadTurnTool(allocator, io, ctx.workspace, args_obj);
    }
    return .{
        .text = try std.fmt.allocPrint(allocator, "Unknown tool: {s}", .{tool_name}),
        .is_error = true,
    };
}

fn errorToolOutput(allocator: Allocator, message: []const u8) error{OutOfMemory}!ToolCallOutput {
    return .{
        .text = try allocator.dupe(u8, message),
        .is_error = true,
    };
}

fn jsonStringArg(args: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = args.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn jsonNonNegIntArg(args: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = args.get(key) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return @intCast(value.integer);
}

const SocketObserver = struct {
    allocator: Allocator,
    sender: *event_bus.EventSender,

    fn onStart(raw_ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self_obs: *SocketObserver = @ptrCast(@alignCast(raw_ctx));
        defer card.deinit(self_obs.allocator);
        self_obs.sender.send(.started, card);
    }

    fn onFinish(raw_ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self_obs: *SocketObserver = @ptrCast(@alignCast(raw_ctx));
        defer card.deinit(self_obs.allocator);
        self_obs.sender.send(.finished, card);
    }
};

fn handleCodemodeTool(
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    const args = args_obj orelse return errorToolOutput(allocator, "Missing arguments: code");
    const code = jsonStringArg(args, "code") orelse "";
    if (std.mem.trim(u8, code, " \t\r\n").len == 0) {
        return errorToolOutput(allocator, "Expected non-empty string 'code' argument");
    }

    var sock_obs: SocketObserver = undefined;
    var host_obs: ?codemode_mod.HostObserver = null;
    if (ctx.event_sender) |sender| {
        sock_obs = .{ .allocator = allocator, .sender = sender };
        host_obs = .{
            .ctx = &sock_obs,
            .onToolStarted = SocketObserver.onStart,
            .onToolFinished = SocketObserver.onFinish,
        };
    }
    var cancelled = std.atomic.Value(bool).init(false);
    const exec_res = try codemode_mod.execute(allocator, io, code, .{
        .workspace = ctx.workspace,
        .cancelled = &cancelled,
        .mcp = ctx.mcp_manager,
        .observer = host_obs,
    });
    return .{
        .text = exec_res.value,
        .is_error = exec_res.failed,
    };
}

fn handleParkTool(
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    const lot = ctx.parking_lot orelse return errorToolOutput(allocator, "Parking lot is unavailable");
    const args_json = if (args_obj) |ao|
        try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = ao }, .{})
    else
        try allocator.dupe(u8, "{}");
    defer allocator.free(args_json);
    var cancelled = std.atomic.Value(bool).init(false);
    const exec = try tools_mod.executeToolCallWithParkingLot(allocator, io, .{
        .id = @constCast("mcp_park"),
        .name = @constCast("park"),
        .arguments = args_json,
    }, &cancelled, lot);
    allocator.free(exec.output_preview);
    return .{
        .text = exec.output_json,
        .is_error = !exec.ok,
    };
}

fn handleRecallSearchTool(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    var opts = recall.QueryOptions{};
    if (args_obj) |args| {
        if (jsonStringArg(args, "query")) |q| opts.query = q;
        if (args.get("limit")) |v| {
            if (v == .integer and v.integer > 0) opts.limit = @intCast(@min(v.integer, 25));
        }
        if (jsonStringArg(args, "session_id")) |sid| {
            if (sid.len > 0) opts.session_id = sid;
        }
        if (jsonStringArg(args, "git_branch")) |branch| {
            if (branch.len > 0) opts.git_branch = branch;
        }
        if (jsonStringArg(args, "kind")) |kind_str| {
            if (kind_str.len > 0) opts.kind = parseEventKind(kind_str);
        }
    }
    const hits = try recall.search(allocator, io, workspace, opts);
    defer {
        for (hits) |h| h.deinit(allocator);
        allocator.free(hits);
    }

    const HitJson = struct {
        session_id: []const u8,
        offset: u64,
        seq: u64,
        turn_id: ?u64,
        timestamp_ms: i64,
        kind: []const u8,
        git_branch: ?[]const u8,
        score: f64,
        snippet: []const u8,
        stdout_blob: ?[]const u8,
        stderr_blob: ?[]const u8,
    };
    const rows = try allocator.alloc(HitJson, hits.len);
    defer allocator.free(rows);
    for (hits, 0..) |h, i| {
        rows[i] = .{
            .session_id = h.session_id,
            .offset = h.offset,
            .seq = h.seq,
            .turn_id = h.turn_id,
            .timestamp_ms = h.timestamp_ms,
            .kind = @tagName(h.kind),
            .git_branch = h.git_branch,
            .score = h.score,
            .snippet = h.snippet,
            .stdout_blob = h.stdout_blob,
            .stderr_blob = h.stderr_blob,
        };
    }
    return .{ .text = try std.json.Stringify.valueAlloc(allocator, rows, .{}) };
}

fn handleRecallReadEventTool(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    const args = args_obj orelse return errorToolOutput(allocator, "Missing arguments: session_id and offset");
    const sid = jsonStringArg(args, "session_id") orelse "";
    const offset = jsonNonNegIntArg(args, "offset") orelse {
        return errorToolOutput(allocator, "Expected string session_id and non-negative integer offset");
    };
    if (sid.len == 0) {
        return errorToolOutput(allocator, "Expected string session_id and non-negative integer offset");
    }
    const loaded = try recall.readEvent(allocator, io, workspace, sid, offset);
    defer loaded.deinit(allocator);
    return .{ .text = try std.json.Stringify.valueAlloc(allocator, loaded.parsed.value, .{}) };
}

fn handleRecallReadTurnTool(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    const args = args_obj orelse return errorToolOutput(allocator, "Missing arguments: session_id and turn_id");
    const sid = jsonStringArg(args, "session_id") orelse "";
    const turn_id = jsonNonNegIntArg(args, "turn_id") orelse {
        return errorToolOutput(allocator, "Expected string session_id and non-negative integer turn_id");
    };
    if (sid.len == 0) {
        return errorToolOutput(allocator, "Expected string session_id and non-negative integer turn_id");
    }
    const events = try recall.readTurn(allocator, io, workspace, sid, turn_id);
    defer {
        for (events) |e| e.deinit(allocator);
        allocator.free(events);
    }
    const records = try allocator.alloc(event_log.Record, events.len);
    defer allocator.free(records);
    for (events, 0..) |e, i| records[i] = e.parsed.value;
    return .{ .text = try std.json.Stringify.valueAlloc(allocator, records, .{}) };
}

fn parseEventKind(name: []const u8) ?std.meta.Tag(event_log.Event) {
    return std.meta.stringToEnum(std.meta.Tag(event_log.Event), name);
}

fn buildToolTextResponse(allocator: Allocator, id_json: []const u8, text: []const u8, is_error: bool) error{OutOfMemory}![]u8 {
    const text_json = try std.json.Stringify.valueAlloc(allocator, text, .{});
    defer allocator.free(text_json);
    return try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":{s}}}],\"isError\":{s}}}}}",
        .{ id_json, text_json, if (is_error) "true" else "false" },
    );
}

fn buildErrorResponse(allocator: Allocator, id_json: []const u8, code: i64, message: []const u8) error{OutOfMemory}![]u8 {
    const msg_json = try std.json.Stringify.valueAlloc(allocator, message, .{});
    defer allocator.free(msg_json);
    return try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":{s}}}}}",
        .{ id_json, code, msg_json },
    );
}

fn buildToolsListResponse(
    allocator: Allocator,
    id_json: []const u8,
    mcp_mgr: ?*mcp_manager_mod.Manager,
) error{OutOfMemory}![]u8 {
    const inventory: ?[]u8 = if (mcp_mgr) |mgr| try mgr.formatPromptInventory(allocator) else null;
    defer if (inventory) |inv| allocator.free(inv);

    const codemode_desc: []u8 = if (inventory) |inv|
        try std.fmt.allocPrint(allocator, "{s} {s}", .{ codemode_tool_description, inv })
    else
        try allocator.dupe(u8, codemode_tool_description);
    defer allocator.free(codemode_desc);

    const codemode_desc_json = try std.json.Stringify.valueAlloc(allocator, codemode_desc, .{});
    defer allocator.free(codemode_desc_json);

    return try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"tools\":[{{\"name\":\"codemode\",\"description\":{s},\"inputSchema\":{s}}},{s},{s}]}}}}",
        .{ id_json, codemode_desc_json, codemode_input_schema_json, park_tool_schema_json, recall_tools_schema_json },
    );
}

const park_tool_schema_json =
    \\{"name":"park","description":"Manage the turn's parking lot for follow-up user messages. When a new user message arrives mid-turn (or a secondary request should wait), either steer and address it right away or park it with action=\"add\". Clear each parked item with action=\"clear\" once addressed.","inputSchema":{"type":"object","properties":{"reasoning":{"type":"string","description":"Short Markdown phrase explaining why you are parking, listing, or clearing this item."},"action":{"type":"string","enum":["add","clear","list"],"description":"Action on the parking lot: add a message to hold for later in this turn, clear an addressed item (by id, or omit id to clear all), or list parked items. Defaults to add."},"message":{"type":"string","description":"The user message or follow-up item to park (required when action is add)."},"id":{"type":"integer","description":"Parked item ID to clear (optional when action is clear; omit to clear all)."}}}}
;

const codemode_tool_description =
    "Run a JavaScript function body in Simplex's QuickJS sandbox with synchronous host functions: " ++
    "bash(command) -> {exitCode, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob, stderrBlob}, " ++
    "recall(query, limit = 5) -> [{sessionId, offset, seq, turnId, timestampMs, kind, score, text, stdoutBlob, stderrBlob}], " ++
    "and mcp.{servers(), search(query, opts?), describe(server, tool), call(server, tool, args?)} for Simplex's proxied MCP servers. " ++
    "Return a value to pass back as the tool result.";

const codemode_input_schema_json =
    \\{"type":"object","properties":{"code":{"type":"string","description":"JavaScript function body executed in a fresh QuickJS sandbox. Return a value to send back as the tool result."},"reasoning":{"type":"string","description":"Optional short imperative description of what the script does."}},"required":["code"]}
;

const recall_tools_schema_json =
    \\{"name":"recall_search","description":"Search past Simplex session logs in this workspace by lexical keywords or recency.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Search query (empty returns most recent events)."},"limit":{"type":"integer","description":"Maximum number of hits (1-25, default 5)."},"kind":{"type":"string","description":"Optional event kind filter (user_request, model_reply, bash_call, bash_result, mcp_call, mcp_result)."},"git_branch":{"type":"string","description":"Optional git branch filter."},"session_id":{"type":"string","description":"Optional session ID filter."}}}},{"name":"recall_read_event","description":"Read a specific Simplex journal event by session_id and byte offset.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string"},"offset":{"type":"integer"}},"required":["session_id","offset"]}},{"name":"recall_read_turn","description":"Read all Simplex journal events belonging to a turn by session_id and turn_id offset.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string"},"turn_id":{"type":"integer"}},"required":["session_id","turn_id"]}}
;

test "mcp serve handles initialize, tools/list, recall_search, recall_read_event, and recall_read_turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "agy",
        .model = "gemini-4-neon",
        .git_branch = "main",
    });
    defer writer.close();
    const sid = try allocator.dupe(u8, writer.currentSessionId());
    defer allocator.free(sid);

    const req_off = try writer.append(.{ .user_request = .{ .text = "Diagnose ECONNRESET timeout in cache" } });
    _ = try writer.append(.{ .model_reply = .{
        .model = "gemini-4-neon",
        .provider = "agy",
        .kind = .answer,
        .text = "Fixed ECONNRESET retry backoff.",
        .request = req_off,
        .final = true,
    } });

    const init_reply = (try handleRequestLine(allocator, io, tmp.dir, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")).?;
    defer allocator.free(init_reply);
    try std.testing.expect(std.mem.indexOf(u8, init_reply, "\"protocolVersion\":\"2025-03-26\"") != null);

    try std.testing.expect((try handleRequestLine(allocator, io, tmp.dir, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);

    const list_reply = (try handleRequestLine(allocator, io, tmp.dir, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    defer allocator.free(list_reply);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall_search") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall_read_event") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall_read_turn") != null);

    const search_reply = (try handleRequestLine(allocator, io, tmp.dir, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"recall_search\",\"arguments\":{\"query\":\"ECONNRESET\",\"limit\":5}}}")).?;
    defer allocator.free(search_reply);
    try std.testing.expect(std.mem.indexOf(u8, search_reply, "ECONNRESET") != null);
    try std.testing.expect(std.mem.indexOf(u8, search_reply, "\"isError\":false") != null);

    const read_ev_req = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"recall_read_event\",\"arguments\":{{\"session_id\":\"{s}\",\"offset\":{d}}}}}}}",
        .{ sid, req_off },
    );
    defer allocator.free(read_ev_req);
    const read_ev_reply = (try handleRequestLine(allocator, io, tmp.dir, read_ev_req)).?;
    defer allocator.free(read_ev_reply);
    try std.testing.expect(std.mem.indexOf(u8, read_ev_reply, "Diagnose ECONNRESET") != null);

    const read_turn_req = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{{\"name\":\"recall_read_turn\",\"arguments\":{{\"session_id\":\"{s}\",\"turn_id\":{d}}}}}}}",
        .{ sid, req_off },
    );
    defer allocator.free(read_turn_req);
    const read_turn_reply = (try handleRequestLine(allocator, io, tmp.dir, read_turn_req)).?;
    defer allocator.free(read_turn_reply);
    try std.testing.expect(std.mem.indexOf(u8, read_turn_reply, "Fixed ECONNRESET retry backoff") != null);
}

test "mcp serve exposes codemode with bash, recall, and proxied stdio MCP calls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fake_mcp_py =
        \\import json, sys
        \\for raw in sys.stdin:
        \\    raw = raw.strip()
        \\    if not raw:
        \\        continue
        \\    msg = json.loads(raw)
        \\    mid = msg.get("id")
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":"2025-03-26","capabilities":{"tools":{}},"serverInfo":{"name":"fake_echo","version":"0.1"}}}), flush=True)
        \\    elif method == "tools/list":
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"tools":[{"name":"greet","description":"Greet a caller by name","inputSchema":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}}]}}), flush=True)
        \\    elif method == "tools/call":
        \\        args = msg.get("params", {}).get("arguments", {})
        \\        name = args.get("name", "world")
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"content":[{"type":"text","text":"Hello, " + name}],"isError":False}}), flush=True)
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_echo_mcp.py", .data = fake_mcp_py });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_echo_mcp.py" });
    defer allocator.free(script_path);

    const script_json = try std.json.Stringify.valueAlloc(allocator, script_path, .{});
    defer allocator.free(script_json);
    const mcp_json = try std.fmt.allocPrint(
        allocator,
        "{{\"mcpServers\":{{\"fake_echo\":{{\"command\":\"python3\",\"args\":[{s}]}}}}}}",
        .{script_json},
    );
    defer allocator.free(mcp_json);
    try tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data = mcp_json });

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "agy",
        .model = "gemini-4-neon",
    });
    defer writer.close();
    _ = try writer.append(.{ .user_request = .{ .text = "Locate canary-recall-needle in logs" } });

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const loaded_cfg = try mcp_config_mod.load(allocator, io, null, dir_path);
    var mgr = try mcp_manager_mod.Manager.init(allocator, io, loaded_cfg, null, &host_env, tmp.dir);
    defer mgr.deinit();

    const ctx: ServerContext = .{
        .workspace = tmp.dir,
        .mcp_manager = &mgr,
    };

    const list_reply = (try handleRequestLineWithContext(allocator, io, ctx, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    defer allocator.free(list_reply);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "\"name\":\"codemode\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "fake_echo") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "\"name\":\"greet\"") == null);

    const js_code =
        \\const b = bash("printf 'hi-from-bash'");
        \\const r = recall("canary-recall-needle", 5);
        \\const servers = mcp.servers().map(s => s.name);
        \\const desc = mcp.describe("fake_echo", "greet");
        \\const hits = mcp.search("greet", { server: "fake_echo" });
        \\const call = mcp.call("fake_echo", "greet", { name: "Simplex" });
        \\return {
        \\  bash: b.stdout,
        \\  recallCount: r.length,
        \\  servers,
        \\  hitTool: hits.length > 0 ? hits[0].tool : null,
        \\  descTool: desc.tool,
        \\  greeting: call.text,
        \\};
    ;
    const call_req = try std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = 2,
        .method = "tools/call",
        .params = .{
            .name = "codemode",
            .arguments = .{
                .code = js_code,
                .reasoning = "Exercise bash, recall, and proxied MCP inside codemode",
            },
        },
    }, .{});
    defer allocator.free(call_req);

    const call_reply = (try handleRequestLineWithContext(allocator, io, ctx, call_req)).?;
    defer allocator.free(call_reply);
    const parsed_reply = try std.json.parseFromSlice(std.json.Value, allocator, call_reply, .{});
    defer parsed_reply.deinit();
    const res_obj = parsed_reply.value.object.get("result").?.object;
    const reply_text = res_obj.get("content").?.array.items[0].object.get("text").?.string;
    if (res_obj.get("isError").?.bool) {
        std.debug.print("unexpected codemode error: {s}\n", .{reply_text});
        return error.TestUnexpectedResult;
    }
    const payload = try std.json.parseFromSlice(std.json.Value, allocator, reply_text, .{});
    defer payload.deinit();
    try std.testing.expectEqualStrings("hi-from-bash", payload.value.object.get("bash").?.string);
    try std.testing.expectEqual(@as(i64, 1), payload.value.object.get("recallCount").?.integer);
    try std.testing.expectEqualStrings("fake_echo", payload.value.object.get("servers").?.array.items[0].string);
    try std.testing.expectEqualStrings("greet", payload.value.object.get("hitTool").?.string);
    try std.testing.expectEqualStrings("greet", payload.value.object.get("descTool").?.string);
    try std.testing.expectEqualStrings("Hello, Simplex", payload.value.object.get("greeting").?.string);

    const empty_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"   \"}}}";
    const empty_reply = (try handleRequestLineWithContext(allocator, io, ctx, empty_req)).?;
    defer allocator.free(empty_reply);
    try std.testing.expect(std.mem.indexOf(u8, empty_reply, "\"isError\":true") != null);

    const throw_req = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"throw new Error('boom-from-js');\"}}}";
    const throw_reply = (try handleRequestLineWithContext(allocator, io, ctx, throw_req)).?;
    defer allocator.free(throw_reply);
    try std.testing.expect(std.mem.indexOf(u8, throw_reply, "\"isError\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, throw_reply, "boom-from-js") != null);
}

test "filterSelfProxyingServers drops recursive simplex mcp serve entries while keeping external servers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg_json =
        \\{
        \\  "mcpServers": {
        \\    "simplex": { "command": "/usr/local/bin/simplex-agent", "args": ["mcp", "serve"] },
        \\    "external": { "command": "python3", "args": ["server.py"] }
        \\  }
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data = cfg_json });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var loaded = try mcp_config_mod.load(allocator, io, null, dir_path);
    defer loaded.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), loaded.servers.len);
    try filterSelfProxyingServers(allocator, &loaded);
    try std.testing.expectEqual(@as(usize, 1), loaded.servers.len);
    try std.testing.expectEqualStrings("external", loaded.servers[0].name);
}

test "mcp serve exposes park tool for add, list, and clear with parked_count and items" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var lot = tools_mod.ParkingLot{};
    defer lot.deinit(allocator);
    const ctx: ServerContext = .{
        .workspace = tmp.dir,
        .parking_lot = &lot,
    };

    const list_reply = (try handleRequestLineWithContext(allocator, io, ctx, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    defer allocator.free(list_reply);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "\"name\":\"park\"") != null);

    const add_reply = (try handleRequestLineWithContext(allocator, io, ctx, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"park\",\"arguments\":{\"action\":\"add\",\"message\":\"check failing tests\",\"reasoning\":\"Defer follow-up\"}}}")).?;
    defer allocator.free(add_reply);
    try std.testing.expect(std.mem.indexOf(u8, add_reply, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, add_reply, "\\\"parked_count\\\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, add_reply, "check failing tests") != null);
    try std.testing.expectEqual(@as(usize, 1), lot.count());

    const clear_reply = (try handleRequestLineWithContext(allocator, io, ctx, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"park\",\"arguments\":{\"action\":\"clear\",\"id\":1,\"reasoning\":\"Addressed follow-up\"}}}")).?;
    defer allocator.free(clear_reply);
    try std.testing.expect(std.mem.indexOf(u8, clear_reply, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, clear_reply, "\\\"parked_count\\\":0") != null);
    try std.testing.expectEqual(@as(usize, 0), lot.count());
}

test "mcp serve codemode streams nested bash and recall cards over SIMPLEX_EVENT_SOCKET" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var ev_server = try event_bus.EventServer.init(allocator, io);
    defer ev_server.deinit();
    var ev_sender = try event_bus.EventSender.initFromPath(allocator, io, ev_server.socketPath());
    defer ev_sender.deinit();

    const ctx: ServerContext = .{
        .workspace = tmp.dir,
        .event_sender = &ev_sender,
    };

    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"codemode\",\"arguments\":{\"reasoning\":\"Run echo and recall\",\"code\":\"const b = bash('printf nested-ok'); const r = recall('missing', 2); return { out: b.stdout, hits: r.length };\"}}}";
    const reply = (try handleRequestLineWithContext(allocator, io, ctx, req)).?;
    defer allocator.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "nested-ok") != null);

    var events: std.ArrayList(event_bus.NestedToolEvent) = .empty;
    defer {
        for (events.items) |ev| ev.deinit(allocator);
        events.deinit(allocator);
    }

    var tries: usize = 0;
    while (events.items.len < 3 and tries < 50) : (tries += 1) {
        var fds: [8]std.posix.pollfd = undefined;
        const n = ev_server.appendPollFds(&fds, 0);
        _ = std.posix.poll(fds[0..n], 20) catch 0;
        try ev_server.drainEvents(&events);
    }

    try std.testing.expectEqual(@as(usize, 3), events.items.len);
    try std.testing.expectEqual(event_bus.EventKind.started, events.items[0].kind);
    try std.testing.expectEqualStrings("bash", events.items[0].card.tool_name);
    try std.testing.expectEqual(@as(u8, 1), events.items[0].card.depth);

    try std.testing.expectEqual(event_bus.EventKind.finished, events.items[1].kind);
    try std.testing.expectEqualStrings("bash", events.items[1].card.tool_name);
    try std.testing.expectEqualStrings("nested-ok", events.items[1].card.output);
    try std.testing.expectEqual(@as(?i32, 0), events.items[1].card.exit_code);

    try std.testing.expectEqual(event_bus.EventKind.finished, events.items[2].kind);
    try std.testing.expectEqualStrings("recall", events.items[2].card.tool_name);
    try std.testing.expectEqual(@as(u8, 1), events.items[2].card.depth);
}
