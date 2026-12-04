const std = @import("std");
const provider_mod = @import("provider.zig");
const tool_card_mod = @import("tool_card.zig");

pub const ToolCard = tool_card_mod.ToolCard;
pub const max_stream_bytes: usize = 32 * 1024;
pub const max_command_display_cols: usize = 72;

pub const bash_parameters_json =
    \\{"type":"object","properties":{"reasoning":{"type":"string","description":"Short phrase (<=12 words) stating the GOAL behind this call — the why-in-context, not the what. Do not restate the command; give the intent or what you expect to find or confirm. Present-tense, no period."},"command":{"type":"string","description":"Shell command to execute with bash -c"}},"required":["reasoning","command"],"additionalProperties":false}
;

pub const bash_codeshape_parameters_json =
    \\{"type":"object","properties":{"reasoning":{"type":"string","description":"Clear 1-2 sentence explanation of the GOAL and reasoning behind this call — why it matters in context and what you expect to find or confirm. Write natural prose (clause structure works well) and do not restate the raw command."},"command":{"type":"string","description":"Shell command to execute with bash -c"}},"required":["reasoning","command"],"additionalProperties":false}
;

pub const park_parameters_json =
    \\{"type":"object","properties":{"reasoning":{"type":"string","description":"Short phrase (<=12 words) stating why you are parking, listing, or clearing this item."},"action":{"type":"string","enum":["add","clear","list"],"description":"Action on the parking lot: add a message to hold for later in this turn, clear an addressed item (by id, or omit id to clear all), or list parked items. Defaults to add."},"message":{"type":"string","description":"The user message or follow-up item to park (required when action is add)."},"id":{"type":"integer","description":"Parked item ID to clear (optional when action is clear; omit to clear all)."}},"required":["reasoning"],"additionalProperties":false}
;

pub const park_codeshape_parameters_json =
    \\{"type":"object","properties":{"reasoning":{"type":"string","description":"Clear 1-2 sentence explanation of why you are parking, listing, or clearing this item in context."},"action":{"type":"string","enum":["add","clear","list"],"description":"Action on the parking lot: add a message to hold for later in this turn, clear an addressed item (by id, or omit id to clear all), or list parked items. Defaults to add."},"message":{"type":"string","description":"The user message or follow-up item to park (required when action is add)."},"id":{"type":"integer","description":"Parked item ID to clear (optional when action is clear; omit to clear all)."}},"required":["reasoning"],"additionalProperties":false}
;

pub const default_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "bash",
        .description = "Run a bash command in the workspace and return exit_code, stdout, and stderr. Use it to read files, edit code, run builds and tests, and inspect git diffs.",
        .parameters_json = bash_parameters_json,
    },
    .{
        .name = "park",
        .description = "Manage the turn's parking lot for follow-up user messages. When a new user message arrives mid-turn (or a secondary request should wait), either address it right away or park it with action=\"add\". Your turn cannot end until every parked item is addressed and cleared with action=\"clear\".",
        .parameters_json = park_parameters_json,
    },
};

pub const codeshape_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "bash",
        .description = "Run a bash command in the workspace and return exit_code, stdout, and stderr. Use it to read files, edit code, run builds and tests, and inspect git diffs.",
        .parameters_json = bash_codeshape_parameters_json,
    },
    .{
        .name = "park",
        .description = "Manage the turn's parking lot for follow-up user messages. When a new user message arrives mid-turn (or a secondary request should wait), either address it right away or park it with action=\"add\". Your turn cannot end until every parked item is addressed and cleared with action=\"clear\".",
        .parameters_json = park_codeshape_parameters_json,
    },
};

pub fn toolsForMode(mode: tool_card_mod.ToolReasoningMode) []const provider_mod.ToolDefinition {
    return switch (mode) {
        .single_line => default_tools[0..],
        .codeshape => codeshape_tools[0..],
    };
}

pub const default_system_prompt =
    "You are Simplex, a concise coding assistant running in the user's local workspace. " ++
    "Use the bash tool when you need to inspect files, edit code, run builds or tests, or verify git diffs. " ++
    "If a new user message arrives mid-turn, decide whether to address it immediately or call the park tool (action=\"add\") to hold it in the parking lot while you finish your current step. " ++
    "Your turn cannot end while any items remain in the parking lot; address each parked item and call park (action=\"clear\") before finishing. " ++
    "Check AGENTS.md before making repository changes if it exists. " ++
    "Keep final answers clear and grounded in observed tool output.";

pub const ParkedItem = struct {
    id: usize,
    message: []u8,

    pub fn deinit(self: ParkedItem, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
    }
};

pub const ParkingLot = struct {
    items: std.ArrayList(ParkedItem) = .empty,
    next_id: usize = 1,

    pub fn deinit(self: *ParkingLot, allocator: std.mem.Allocator) void {
        for (self.items.items) |item| item.deinit(allocator);
        self.items.deinit(allocator);
    }

    pub fn count(self: *const ParkingLot) usize {
        return self.items.items.len;
    }

    pub fn add(self: *ParkingLot, allocator: std.mem.Allocator, message: []const u8) error{OutOfMemory}!usize {
        const id = self.next_id;
        const owned = try allocator.dupe(u8, message);
        errdefer allocator.free(owned);
        try self.items.append(allocator, .{ .id = id, .message = owned });
        self.next_id += 1;
        return id;
    }

    pub fn clearById(self: *ParkingLot, allocator: std.mem.Allocator, id: usize) bool {
        for (self.items.items, 0..) |item, idx| {
            if (item.id == id) {
                const removed = self.items.orderedRemove(idx);
                removed.deinit(allocator);
                return true;
            }
        }
        return false;
    }

    pub fn clearAll(self: *ParkingLot, allocator: std.mem.Allocator) usize {
        const cleared = self.items.items.len;
        for (self.items.items) |item| item.deinit(allocator);
        self.items.clearRetainingCapacity();
        return cleared;
    }

    pub fn formatUnfinishedPrompt(self: *const ParkingLot, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        const noun = if (self.items.items.len == 1) "item" else "items";
        const header = try std.fmt.allocPrint(
            allocator,
            "The parking lot still has {d} {s}. Your turn cannot end until every parked item is addressed and cleared with the `park` tool (action=\"clear\"):",
            .{ self.items.items.len, noun },
        );
        defer allocator.free(header);
        try out.appendSlice(allocator, header);

        for (self.items.items) |item| {
            const line = try std.fmt.allocPrint(allocator, "\n- #{d}: {s}", .{ item.id, item.message });
            defer allocator.free(line);
            try out.appendSlice(allocator, line);
        }
        return out.toOwnedSlice(allocator);
    }

    fn formatPreview(self: *const ParkingLot, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        if (self.items.items.len == 0) return allocator.dupe(u8, "(parking lot empty)");
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.items.items, 0..) |item, idx| {
            if (idx > 0) try out.append(allocator, '\n');
            const line = try std.fmt.allocPrint(allocator, "#{d}: {s}", .{ item.id, item.message });
            defer allocator.free(line);
            try out.appendSlice(allocator, line);
        }
        return out.toOwnedSlice(allocator);
    }
};

pub const BashResult = struct {
    exit_code: i32,
    stdout: []u8,
    stderr: []u8,
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,

    pub fn deinit(self: BashResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

pub const ToolExecution = struct {
    output_json: []u8,
    output_preview: []u8,
    ok: bool,
    exit_code: ?i32 = null,
    elapsed_ms: u64 = 0,

    pub fn deinit(self: ToolExecution, allocator: std.mem.Allocator) void {
        allocator.free(self.output_json);
        allocator.free(self.output_preview);
    }
};

const BashArgs = struct {
    reasoning: ?[]const u8 = null,
    command: ?[]const u8 = null,
};

pub const ParsedBashArgs = struct {
    reasoning: []u8,
    command: []u8,

    pub fn deinit(self: ParsedBashArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.reasoning);
        allocator.free(self.command);
    }
};

pub fn extractBashArgs(allocator: std.mem.Allocator, arguments_json: []const u8) error{OutOfMemory}!?ParsedBashArgs {
    const parsed = std.json.parseFromSlice(BashArgs, allocator, arguments_json, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();

    const cmd = parsed.value.command orelse return null;
    if (cmd.len == 0) return null;

    const reasoning_raw = std.mem.trim(u8, parsed.value.reasoning orelse "", " \t\r\n");
    const reasoning = try allocator.dupe(u8, reasoning_raw);
    errdefer allocator.free(reasoning);
    const command = try allocator.dupe(u8, cmd);
    return .{
        .reasoning = reasoning,
        .command = command,
    };
}

const ParkArgs = struct {
    reasoning: ?[]const u8 = null,
    action: ?[]const u8 = null,
    message: ?[]const u8 = null,
    id: ?usize = null,
};

const ParsedParkArgs = struct {
    reasoning: []u8,
    action: []u8,
    message: ?[]u8,
    id: ?usize,

    fn deinit(self: ParsedParkArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.reasoning);
        allocator.free(self.action);
        if (self.message) |m| allocator.free(m);
    }

    fn summaryCommand(self: ParsedParkArgs, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        if (std.ascii.eqlIgnoreCase(self.action, "clear")) {
            if (self.id) |id| return std.fmt.allocPrint(allocator, "park clear #{d}", .{id});
            return allocator.dupe(u8, "park clear all");
        }
        if (std.ascii.eqlIgnoreCase(self.action, "list")) {
            return allocator.dupe(u8, "park list");
        }
        if (self.message) |msg| {
            return std.fmt.allocPrint(allocator, "park: {s}", .{msg});
        }
        return allocator.dupe(u8, "park");
    }
};

fn extractParkArgs(allocator: std.mem.Allocator, arguments_json: []const u8) error{OutOfMemory}!?ParsedParkArgs {
    const parsed = std.json.parseFromSlice(ParkArgs, allocator, arguments_json, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();

    const reasoning = try allocator.dupe(u8, std.mem.trim(u8, parsed.value.reasoning orelse "", " \t\r\n"));
    errdefer allocator.free(reasoning);
    const raw_action = std.mem.trim(u8, parsed.value.action orelse "add", " \t\r\n");
    const action = try allocator.dupe(u8, if (raw_action.len > 0) raw_action else "add");
    errdefer allocator.free(action);
    const message: ?[]u8 = if (parsed.value.message) |m| blk: {
        const trimmed = std.mem.trim(u8, m, " \t\r\n");
        break :blk if (trimmed.len > 0) try allocator.dupe(u8, trimmed) else null;
    } else null;

    return .{
        .reasoning = reasoning,
        .action = action,
        .message = message,
        .id = parsed.value.id,
    };
}

pub fn makeRunningCard(
    allocator: std.mem.Allocator,
    io: std.Io,
    call: provider_mod.ToolCall,
) error{OutOfMemory}!ToolCard {
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    const tool_name = try allocator.dupe(u8, call.name);
    errdefer allocator.free(tool_name);

    if (std.mem.eql(u8, call.name, "bash")) {
        if (try extractBashArgs(allocator, call.arguments)) |parsed| {
            return .{
                .tool_name = tool_name,
                .reasoning = parsed.reasoning,
                .command = parsed.command,
                .output = try allocator.dupe(u8, ""),
                .state = .running,
                .started_at_ms = now_ms,
            };
        }
    } else if (std.mem.eql(u8, call.name, "park")) {
        if (try extractParkArgs(allocator, call.arguments)) |parsed| {
            defer parsed.deinit(allocator);
            const reasoning = try allocator.dupe(u8, parsed.reasoning);
            errdefer allocator.free(reasoning);
            const command = try parsed.summaryCommand(allocator);
            errdefer allocator.free(command);
            return .{
                .tool_name = tool_name,
                .reasoning = reasoning,
                .command = command,
                .output = try allocator.dupe(u8, ""),
                .state = .running,
                .started_at_ms = now_ms,
            };
        }
    }

    const reasoning = try allocator.dupe(u8, "");
    errdefer allocator.free(reasoning);
    const command = try allocator.dupe(u8, call.arguments);
    errdefer allocator.free(command);
    const output = try allocator.dupe(u8, "");
    return .{
        .tool_name = tool_name,
        .reasoning = reasoning,
        .command = command,
        .output = output,
        .state = .running,
        .started_at_ms = now_ms,
    };
}

pub fn makeFinishedCard(
    allocator: std.mem.Allocator,
    call: provider_mod.ToolCall,
    exec: ToolExecution,
) error{OutOfMemory}!ToolCard {
    const tool_name = try allocator.dupe(u8, call.name);
    errdefer allocator.free(tool_name);

    var reasoning: []u8 = undefined;
    var command: []u8 = undefined;

    if (std.mem.eql(u8, call.name, "bash")) {
        if (try extractBashArgs(allocator, call.arguments)) |parsed| {
            reasoning = parsed.reasoning;
            command = parsed.command;
        } else {
            reasoning = try allocator.dupe(u8, "");
            errdefer allocator.free(reasoning);
            command = try allocator.dupe(u8, call.arguments);
        }
    } else if (std.mem.eql(u8, call.name, "park")) {
        if (try extractParkArgs(allocator, call.arguments)) |parsed| {
            defer parsed.deinit(allocator);
            reasoning = try allocator.dupe(u8, parsed.reasoning);
            errdefer allocator.free(reasoning);
            command = try parsed.summaryCommand(allocator);
        } else {
            reasoning = try allocator.dupe(u8, "");
            errdefer allocator.free(reasoning);
            command = try allocator.dupe(u8, call.arguments);
        }
    } else {
        reasoning = try allocator.dupe(u8, "");
        errdefer allocator.free(reasoning);
        command = try allocator.dupe(u8, call.arguments);
    }
    errdefer allocator.free(reasoning);
    errdefer allocator.free(command);

    const output = try allocator.dupe(u8, exec.output_preview);
    return .{
        .tool_name = tool_name,
        .reasoning = reasoning,
        .command = command,
        .output = output,
        .state = if (exec.ok) .success else .failed,
        .exit_code = exec.exit_code,
        .elapsed_ms = exec.elapsed_ms,
    };
}

pub fn extractBashCommand(allocator: std.mem.Allocator, arguments_json: []const u8) error{OutOfMemory}!?[]u8 {
    const parsed = (try extractBashArgs(allocator, arguments_json)) orelse return null;
    allocator.free(parsed.reasoning);
    return parsed.command;
}

pub fn formatToolStatusLine(
    allocator: std.mem.Allocator,
    call: provider_mod.ToolCall,
    completed: ?ToolExecution,
) error{OutOfMemory}![]u8 {
    var summary_buf: std.ArrayList(u8) = .empty;
    defer summary_buf.deinit(allocator);

    if (std.mem.eql(u8, call.name, "bash")) {
        try summary_buf.appendSlice(allocator, "$ ");
        const maybe_cmd = try extractBashCommand(allocator, call.arguments);
        defer if (maybe_cmd) |c| allocator.free(c);
        const raw = maybe_cmd orelse call.arguments;
        try appendSingleLinePreview(allocator, &summary_buf, raw, max_command_display_cols);
    } else {
        try summary_buf.appendSlice(allocator, "[tool: ");
        try summary_buf.appendSlice(allocator, call.name);
        try summary_buf.append(allocator, ']');
    }

    if (completed) |done| {
        if (done.ok) {
            try summary_buf.appendSlice(allocator, "  ✓");
        } else if (done.exit_code) |code| {
            var code_buf: [24]u8 = undefined;
            const badge = std.fmt.bufPrint(&code_buf, "  ✗ exit {d}", .{code}) catch "  ✗";
            try summary_buf.appendSlice(allocator, badge);
        } else {
            try summary_buf.appendSlice(allocator, "  ✗ error");
        }
    }

    return summary_buf.toOwnedSlice(allocator);
}

fn appendSingleLinePreview(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
    max_len: usize,
) error{OutOfMemory}!void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var emitted: usize = 0;
    var last_space = false;

    for (trimmed) |byte| {
        const mapped: u8 = if (byte == '\n' or byte == '\r' or byte == '\t') ' ' else byte;
        if (mapped == ' ') {
            if (last_space) continue;
            last_space = true;
        } else {
            last_space = false;
        }
        if (emitted >= max_len) {
            try out.appendSlice(allocator, "…");
            return;
        }
        try out.append(allocator, mapped);
        emitted += 1;
    }
}

pub fn executeToolCall(
    allocator: std.mem.Allocator,
    io: std.Io,
    call: provider_mod.ToolCall,
    cancelled: *const std.atomic.Value(bool),
) error{ Cancelled, OutOfMemory }!ToolExecution {
    return executeToolCallWithParkingLot(allocator, io, call, cancelled, null);
}

pub fn executeToolCallWithParkingLot(
    allocator: std.mem.Allocator,
    io: std.Io,
    call: provider_mod.ToolCall,
    cancelled: *const std.atomic.Value(bool),
    parking_lot: ?*ParkingLot,
) error{ Cancelled, OutOfMemory }!ToolExecution {
    const started_at = std.Io.Clock.awake.now(io);
    if (std.mem.eql(u8, call.name, "park")) {
        return executeParkTool(allocator, io, call.arguments, parking_lot, started_at);
    }
    if (!std.mem.eql(u8, call.name, "bash")) {
        const msg = try std.json.Stringify.valueAlloc(allocator, .{
            .@"error" = "unknown tool",
            .tool = call.name,
        }, .{});
        errdefer allocator.free(msg);
        return .{
            .output_json = msg,
            .output_preview = try allocator.dupe(u8, "unknown tool"),
            .ok = false,
            .elapsed_ms = elapsedSince(io, started_at),
        };
    }

    const command = (try extractBashCommand(allocator, call.arguments)) orelse {
        const msg = try allocator.dupe(u8, "{\"error\":\"missing or invalid bash command argument\"}");
        errdefer allocator.free(msg);
        return .{
            .output_json = msg,
            .output_preview = try allocator.dupe(u8, "missing or invalid bash command argument"),
            .ok = false,
            .elapsed_ms = elapsedSince(io, started_at),
        };
    };
    defer allocator.free(command);

    const bash_result = runBash(allocator, io, command, cancelled) catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const msg = try allocator.dupe(u8, "{\"error\":\"failed to start bash\"}");
            errdefer allocator.free(msg);
            return .{
                .output_json = msg,
                .output_preview = try allocator.dupe(u8, "failed to start bash"),
                .ok = false,
                .elapsed_ms = elapsedSince(io, started_at),
            };
        },
    };
    defer bash_result.deinit(allocator);

    const elapsed_ms = elapsedSince(io, started_at);
    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .exit_code = bash_result.exit_code,
        .stdout = bash_result.stdout,
        .stderr = bash_result.stderr,
        .stdout_truncated = bash_result.stdout_truncated,
        .stderr_truncated = bash_result.stderr_truncated,
    }, .{});
    errdefer allocator.free(payload);

    const preview = try combineOutputPreview(allocator, bash_result.stdout, bash_result.stderr);
    return .{
        .output_json = payload,
        .output_preview = preview,
        .ok = bash_result.exit_code == 0,
        .exit_code = bash_result.exit_code,
        .elapsed_ms = elapsed_ms,
    };
}

fn executeParkTool(
    allocator: std.mem.Allocator,
    io: std.Io,
    arguments_json: []const u8,
    maybe_lot: ?*ParkingLot,
    started_at: std.Io.Timestamp,
) error{OutOfMemory}!ToolExecution {
    const lot = maybe_lot orelse {
        const msg = try allocator.dupe(u8, "{\"error\":\"parking lot is unavailable\"}");
        errdefer allocator.free(msg);
        return .{
            .output_json = msg,
            .output_preview = try allocator.dupe(u8, "parking lot is unavailable"),
            .ok = false,
            .elapsed_ms = elapsedSince(io, started_at),
        };
    };

    const parsed = (try extractParkArgs(allocator, arguments_json)) orelse {
        const msg = try allocator.dupe(u8, "{\"error\":\"invalid park arguments\"}");
        errdefer allocator.free(msg);
        return .{
            .output_json = msg,
            .output_preview = try allocator.dupe(u8, "invalid park arguments"),
            .ok = false,
            .elapsed_ms = elapsedSince(io, started_at),
        };
    };
    defer parsed.deinit(allocator);

    if (std.ascii.eqlIgnoreCase(parsed.action, "add")) {
        const message = parsed.message orelse {
            const msg = try allocator.dupe(u8, "{\"error\":\"park add requires a non-empty message\"}");
            errdefer allocator.free(msg);
            return .{
                .output_json = msg,
                .output_preview = try allocator.dupe(u8, "park add requires a non-empty message"),
                .ok = false,
                .elapsed_ms = elapsedSince(io, started_at),
            };
        };
        const id = try lot.add(allocator, message);
        const payload = try encodeParkingLotState(allocator, "add", id, null, lot);
        errdefer allocator.free(payload);
        const preview = try std.fmt.allocPrint(allocator, "parked #{d}: {s}", .{ id, message });
        return .{
            .output_json = payload,
            .output_preview = preview,
            .ok = true,
            .elapsed_ms = elapsedSince(io, started_at),
        };
    }

    if (std.ascii.eqlIgnoreCase(parsed.action, "clear")) {
        if (parsed.id) |id| {
            if (!lot.clearById(allocator, id)) {
                const msg = try std.fmt.allocPrint(allocator, "{{\"error\":\"parked item not found\",\"id\":{d},\"parked_count\":{d}}}", .{ id, lot.count() });
                errdefer allocator.free(msg);
                const preview = try std.fmt.allocPrint(allocator, "parked item #{d} not found", .{id});
                return .{
                    .output_json = msg,
                    .output_preview = preview,
                    .ok = false,
                    .elapsed_ms = elapsedSince(io, started_at),
                };
            }
            const payload = try encodeParkingLotState(allocator, "clear", id, 1, lot);
            errdefer allocator.free(payload);
            const preview = try std.fmt.allocPrint(allocator, "cleared #{d} ({d} remaining)", .{ id, lot.count() });
            return .{
                .output_json = payload,
                .output_preview = preview,
                .ok = true,
                .elapsed_ms = elapsedSince(io, started_at),
            };
        }
        const cleared = lot.clearAll(allocator);
        const payload = try encodeParkingLotState(allocator, "clear", null, cleared, lot);
        errdefer allocator.free(payload);
        const preview = try std.fmt.allocPrint(allocator, "cleared {d} parked item(s)", .{cleared});
        return .{
            .output_json = payload,
            .output_preview = preview,
            .ok = true,
            .elapsed_ms = elapsedSince(io, started_at),
        };
    }

    if (std.ascii.eqlIgnoreCase(parsed.action, "list")) {
        const payload = try encodeParkingLotState(allocator, "list", null, null, lot);
        errdefer allocator.free(payload);
        const preview = try lot.formatPreview(allocator);
        return .{
            .output_json = payload,
            .output_preview = preview,
            .ok = true,
            .elapsed_ms = elapsedSince(io, started_at),
        };
    }

    const msg = try allocator.dupe(u8, "{\"error\":\"unknown park action; expected add, clear, or list\"}");
    errdefer allocator.free(msg);
    return .{
        .output_json = msg,
        .output_preview = try allocator.dupe(u8, "unknown park action"),
        .ok = false,
        .elapsed_ms = elapsedSince(io, started_at),
    };
}

fn encodeParkingLotState(
    allocator: std.mem.Allocator,
    action: []const u8,
    id: ?usize,
    cleared: ?usize,
    lot: *const ParkingLot,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("ok") catch return error.OutOfMemory;
    jw.write(true) catch return error.OutOfMemory;
    jw.objectField("action") catch return error.OutOfMemory;
    jw.write(action) catch return error.OutOfMemory;
    if (id) |v| {
        jw.objectField("id") catch return error.OutOfMemory;
        jw.write(v) catch return error.OutOfMemory;
    }
    if (cleared) |c| {
        jw.objectField("cleared") catch return error.OutOfMemory;
        jw.write(c) catch return error.OutOfMemory;
    }
    jw.objectField("parked_count") catch return error.OutOfMemory;
    jw.write(lot.count()) catch return error.OutOfMemory;
    jw.objectField("items") catch return error.OutOfMemory;
    jw.beginArray() catch return error.OutOfMemory;
    for (lot.items.items) |item| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("id") catch return error.OutOfMemory;
        jw.write(item.id) catch return error.OutOfMemory;
        jw.objectField("message") catch return error.OutOfMemory;
        jw.write(item.message) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn elapsedSince(io: std.Io, started_at: std.Io.Timestamp) u64 {
    const signed = started_at.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    return if (signed > 0) @intCast(signed) else 0;
}

fn combineOutputPreview(
    allocator: std.mem.Allocator,
    stdout: []const u8,
    stderr: []const u8,
) error{OutOfMemory}![]u8 {
    if (stdout.len == 0) return allocator.dupe(u8, stderr);
    if (stderr.len == 0) return allocator.dupe(u8, stdout);
    const sep = if (std.mem.endsWith(u8, stdout, "\n")) "" else "\n";
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ stdout, sep, stderr });
}

pub fn runBash(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    cancelled: *const std.atomic.Value(bool),
) !BashResult {
    if (cancelled.load(.acquire)) return error.Cancelled;

    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/bash", "-c", command },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });

    var stdout_buf: std.ArrayList(u8) = .empty;
    errdefer stdout_buf.deinit(allocator);
    var stderr_buf: std.ArrayList(u8) = .empty;
    errdefer stderr_buf.deinit(allocator);

    var stdout_truncated = false;
    var stderr_truncated = false;
    var stdout_open = child.stdout != null;
    var stderr_open = child.stderr != null;

    while (stdout_open or stderr_open) {
        if (cancelled.load(.acquire)) {
            terminateProcessGroup(&child, io);
            return error.Cancelled;
        }

        var poll_fds: [2]std.posix.pollfd = undefined;
        var poll_len: usize = 0;
        var stdout_slot: ?usize = null;
        var stderr_slot: ?usize = null;

        if (stdout_open) {
            stdout_slot = poll_len;
            poll_fds[poll_len] = .{
                .fd = child.stdout.?.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            poll_len += 1;
        }
        if (stderr_open) {
            stderr_slot = poll_len;
            poll_fds[poll_len] = .{
                .fd = child.stderr.?.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            poll_len += 1;
        }

        const ready = std.posix.poll(poll_fds[0..poll_len], 25) catch 0;
        if (ready == 0) continue;

        if (stdout_slot) |slot| {
            if ((poll_fds[slot].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                stdout_open = try drainPipe(allocator, child.stdout.?.handle, &stdout_buf, &stdout_truncated);
            }
        }
        if (stderr_slot) |slot| {
            if ((poll_fds[slot].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                stderr_open = try drainPipe(allocator, child.stderr.?.handle, &stderr_buf, &stderr_truncated);
            }
        }
    }

    if (cancelled.load(.acquire)) {
        terminateProcessGroup(&child, io);
        return error.Cancelled;
    }

    const term = try child.wait(io);
    const exit_code: i32 = switch (term) {
        .exited => |code| @intCast(code),
        .signal => |sig| 128 + @as(i32, @intCast(@backingInt(sig))),
        else => 1,
    };

    return .{
        .exit_code = exit_code,
        .stdout = try stdout_buf.toOwnedSlice(allocator),
        .stderr = try stderr_buf.toOwnedSlice(allocator),
        .stdout_truncated = stdout_truncated,
        .stderr_truncated = stderr_truncated,
    };
}

fn drainPipe(
    allocator: std.mem.Allocator,
    fd: std.posix.fd_t,
    dest: *std.ArrayList(u8),
    truncated: *bool,
) error{OutOfMemory}!bool {
    var chunk: [4096]u8 = undefined;
    const count = std.posix.read(fd, &chunk) catch return false;
    if (count == 0) return false;

    if (dest.items.len < max_stream_bytes) {
        const room = max_stream_bytes - dest.items.len;
        const keep = @min(room, count);
        try dest.appendSlice(allocator, chunk[0..keep]);
        if (keep < count) truncated.* = true;
    } else {
        truncated.* = true;
    }
    return true;
}

fn terminateProcessGroup(child: *std.process.Child, io: std.Io) void {
    if (child.id) |pid| {
        if (pid > 0) {
            std.posix.kill(-pid, std.posix.SIG.TERM) catch {};
            io.sleep(.fromMilliseconds(40), .awake) catch {};
            std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
        }
    }
    child.kill(io);
}

test "executes bash command capturing exit code, stdout, and stderr" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled = std.atomic.Value(bool).init(false);

    const call = provider_mod.ToolCall{
        .id = @constCast("call_1"),
        .name = @constCast("bash"),
        .arguments = @constCast("{\"command\":\"echo hello_out; echo hello_err >&2; exit 7\"}"),
    };

    const result = try executeToolCall(allocator, io, call, &cancelled);
    defer result.deinit(allocator);

    try std.testing.expect(!result.ok);
    try std.testing.expectEqual(@as(?i32, 7), result.exit_code);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.output_json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("hello_out\n", parsed.value.object.get("stdout").?.string);
    try std.testing.expectEqualStrings("hello_err\n", parsed.value.object.get("stderr").?.string);
}

test "cancelling a running bash command terminates its process group promptly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled = std.atomic.Value(bool).init(false);

    const CancelTrigger = struct {
        io: std.Io,
        flag: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            self.io.sleep(.fromMilliseconds(60), .awake) catch {};
            self.flag.store(true, .release);
        }
    };

    const trigger = try std.Thread.spawn(.{}, CancelTrigger.run, .{CancelTrigger{
        .io = io,
        .flag = &cancelled,
    }});
    defer trigger.join();

    const started = std.Io.Clock.awake.now(io);
    try std.testing.expectError(error.Cancelled, runBash(allocator, io, "sleep 30", &cancelled));
    const elapsed_ms = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try std.testing.expect(elapsed_ms < 2000);
}

test "formats concise single-line tool status badges for running, succeeded, and failed commands" {
    const allocator = std.testing.allocator;
    const call = provider_mod.ToolCall{
        .id = @constCast("call_1"),
        .name = @constCast("bash"),
        .arguments = @constCast("{\"command\":\"git status\\n--short\"}"),
    };

    const running = try formatToolStatusLine(allocator, call, null);
    defer allocator.free(running);
    try std.testing.expectEqualStrings("$ git status --short", running);

    const ok_line = try formatToolStatusLine(allocator, call, .{
        .output_json = @constCast("{}"),
        .output_preview = @constCast(""),
        .ok = true,
        .exit_code = 0,
    });
    defer allocator.free(ok_line);
    try std.testing.expectEqualStrings("$ git status --short  ✓", ok_line);

    const fail_line = try formatToolStatusLine(allocator, call, .{
        .output_json = @constCast("{}"),
        .output_preview = @constCast(""),
        .ok = false,
        .exit_code = 2,
    });
    defer allocator.free(fail_line);
    try std.testing.expectEqualStrings("$ git status --short  ✗ exit 2", fail_line);
}

test "park tool adds, lists, clears by id or all, and formats unfinished parking lot prompt" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var never_cancelled = std.atomic.Value(bool).init(false);

    var lot = ParkingLot{};
    defer lot.deinit(allocator);

    const add1 = try executeToolCallWithParkingLot(allocator, io, .{
        .id = @constCast("p1"),
        .name = @constCast("park"),
        .arguments = @constCast("{\"reasoning\":\"hold secondary question\",\"action\":\"add\",\"message\":\"check zig version\"}"),
    }, &never_cancelled, &lot);
    defer add1.deinit(allocator);
    try std.testing.expect(add1.ok);
    try std.testing.expectEqual(@as(usize, 1), lot.count());

    const add2 = try executeToolCallWithParkingLot(allocator, io, .{
        .id = @constCast("p2"),
        .name = @constCast("park"),
        .arguments = @constCast("{\"reasoning\":\"hold third item\",\"message\":\"run lint check\"}"),
    }, &never_cancelled, &lot);
    defer add2.deinit(allocator);
    try std.testing.expect(add2.ok);
    try std.testing.expectEqual(@as(usize, 2), lot.count());

    const reminder = try lot.formatUnfinishedPrompt(allocator);
    defer allocator.free(reminder);
    try std.testing.expect(std.mem.indexOf(u8, reminder, "#1: check zig version") != null);
    try std.testing.expect(std.mem.indexOf(u8, reminder, "#2: run lint check") != null);

    const missing = try executeToolCallWithParkingLot(allocator, io, .{
        .id = @constCast("p3"),
        .name = @constCast("park"),
        .arguments = @constCast("{\"reasoning\":\"clear nonexistent\",\"action\":\"clear\",\"id\":99}"),
    }, &never_cancelled, &lot);
    defer missing.deinit(allocator);
    try std.testing.expect(!missing.ok);
    try std.testing.expectEqual(@as(usize, 2), lot.count());

    const clear1 = try executeToolCallWithParkingLot(allocator, io, .{
        .id = @constCast("p4"),
        .name = @constCast("park"),
        .arguments = @constCast("{\"reasoning\":\"done with item 1\",\"action\":\"clear\",\"id\":1}"),
    }, &never_cancelled, &lot);
    defer clear1.deinit(allocator);
    try std.testing.expect(clear1.ok);
    try std.testing.expectEqual(@as(usize, 1), lot.count());

    const clear_all = try executeToolCallWithParkingLot(allocator, io, .{
        .id = @constCast("p5"),
        .name = @constCast("park"),
        .arguments = @constCast("{\"reasoning\":\"done with remaining\",\"action\":\"clear\"}"),
    }, &never_cancelled, &lot);
    defer clear_all.deinit(allocator);
    try std.testing.expect(clear_all.ok);
    try std.testing.expectEqual(@as(usize, 0), lot.count());
}
