const std = @import("std");
const event_log = @import("../journal/event_log.zig");
const provider_mod = @import("../providers/provider.zig");
const tool_card_mod = @import("../tui/tool_card.zig");

pub const ToolCard = tool_card_mod.ToolCard;
pub const inline_stream_bytes: usize = 32 * 1024;
pub const max_stream_bytes: usize = inline_stream_bytes;
pub const max_memory_capture_bytes: usize = 16 * 1024 * 1024;
pub const max_command_display_cols: usize = 72;

const bash_primary_command =
    "Use Markdown: wrap the primary command in inline code backticks (like `git status` or `rg`) so commands are colorized, and use **bold** sparingly when emphasis helps. Name only the primary command. Do not name or explain setup or output-processing commands, even if the user supplied the full pipeline. Example: for cd src && rg -l needle | head -n 1, write: `rg` to find matching files.";

pub const bash_parameters_json = bashParametersJson(
    "Short Markdown phrase (<=12 words). Start with the primary command in backticks (executable and subcommand only, like `git status`; omit flags and arguments), then say why you are running it. " ++
        bash_primary_command ++ " Present-tense, no period.",
);

pub const bash_codeshape_parameters_json = bashParametersJson(
    "In 1-2 Markdown sentences, start by naming the primary command in backticks (executable and subcommand only, like `git status`; omit flags and arguments), then explain why you are running it or what you expect to confirm. " ++
        bash_primary_command,
);

fn bashParametersJson(comptime reasoning_description: []const u8) []const u8 {
    return "{\"type\":\"object\",\"properties\":{\"reasoning\":{\"type\":\"string\",\"description\":\"" ++
        reasoning_description ++
        "\"},\"command\":{\"type\":\"string\",\"description\":\"Shell command to execute with bash -c\"}},\"required\":[\"reasoning\",\"command\"],\"additionalProperties\":false}";
}

pub const park_parameters_json =
    \\{"type":"object","properties":{"reasoning":{"type":"string","description":"Short Markdown phrase (<=12 words) stating why you are parking, listing, or clearing this item; use `inline code` for commands/symbols and **bold** sparingly if needed."},"action":{"type":"string","enum":["add","clear","list"],"description":"Action on the parking lot: add a message to hold for later in this turn, clear an addressed item (by id, or omit id to clear all), or list parked items. Defaults to add."},"message":{"type":"string","description":"The user message or follow-up item to park (required when action is add)."},"id":{"type":"integer","description":"Parked item ID to clear (optional when action is clear; omit to clear all)."}},"required":["reasoning"],"additionalProperties":false}
;

pub const park_codeshape_parameters_json =
    \\{"type":"object","properties":{"reasoning":{"type":"string","description":"Clear 1-2 Markdown sentences explaining why you are parking, listing, or clearing this item in context; use `inline code` for commands/symbols and **bold** sparingly if needed."},"action":{"type":"string","enum":["add","clear","list"],"description":"Action on the parking lot: add a message to hold for later in this turn, clear an addressed item (by id, or omit id to clear all), or list parked items. Defaults to add."},"message":{"type":"string","description":"The user message or follow-up item to park (required when action is add)."},"id":{"type":"integer","description":"Parked item ID to clear (optional when action is clear; omit to clear all)."}},"required":["reasoning"],"additionalProperties":false}
;

pub const codemode_parameters_json = codemodeParametersJson(
    "Short imperative Markdown phrase (<=12 words) stating the action and, when useful, its purpose or the decision it informs. Do not just repeat the commands. Start directly with an action verb; never use first-person openers like I'll, I will, I'm, Let me, or We'll. Wrap key commands/files in inline code backticks (like `zig build test`) and use **bold** sparingly. Example: Check the Zig version before investigating the dependency hash.",
);

pub const codemode_codeshape_parameters_json = codemodeParametersJson(
    "In 1-2 imperative Markdown sentences, state the action and, when useful, its purpose or the decision it informs. Do not just repeat the commands. Start directly with an action verb; never use first-person openers like I'll, I will, I'm, Let me, or We'll. Wrap key commands/files in inline code backticks (like `git diff` or `src/main.zig`) and use **bold** sparingly when emphasis helps. Example: Check which Zig version the repository expects before changing the dependency pin.",
);

fn codemodeParametersJson(comptime reasoning_description: []const u8) []const u8 {
    return "{\"type\":\"object\",\"properties\":{\"reasoning\":{\"type\":\"string\",\"description\":\"" ++
        reasoning_description ++
        "\"},\"code\":{\"type\":\"string\",\"description\":\"JavaScript function body executed in a sandboxed QuickJS context with synchronous bash(command) and recall(query, limit) host functions. Return a value to send back as the tool result.\"}},\"required\":[\"code\"],\"additionalProperties\":false}";
}

const codemode_description =
    "Run a JavaScript function body in a fresh QuickJS sandbox. Provide clear Markdown `reasoning` on the `codemode` call stating the action and, when useful, its purpose or the decision it informs. Available synchronous host functions: bash(command) -> {exitCode, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob, stderrBlob}, and recall(query, limit = 5) -> [{sessionId, offset, seq, turnId, timestampMs, kind, score, text, stdoutBlob, stderrBlob}]. Nested commands display automatically as compact single-line rows under the script reasoning. Return a value to pass back as the tool result. Prefer short, focused calls with simple commands. Call codemode at most once per reply. When a later step depends on an earlier result, run the first step in a focused call and inspect its result before making the next call. Group closely related commands when simple; avoid deeply nested shell and language quoting.";

pub const codemode_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "codemode",
        .description = codemode_description,
        .parameters_json = codemode_parameters_json,
    },
};

pub const codemode_codeshape_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "codemode",
        .description = codemode_description,
        .parameters_json = codemode_codeshape_parameters_json,
    },
};

pub const legacy_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "bash",
        .description = "Run a bash command in the workspace and return exit_code, stdout, and stderr. Use it to read files, edit code, run builds and tests, and inspect git diffs.",
        .parameters_json = bash_parameters_json,
    },
    .{
        .name = "park",
        .description = "Manage the turn's parking lot for follow-up user messages. When a new user message arrives mid-turn (or a secondary request should wait), either address it right away or park it with action=\"add\". Clear each parked item with action=\"clear\" once addressed.",
        .parameters_json = park_parameters_json,
    },
};

pub const default_tools = codemode_tools;

pub const codeshape_tools = codemode_codeshape_tools;

pub fn toolsForMode(mode: tool_card_mod.ToolReasoningMode) []const provider_mod.ToolDefinition {
    return switch (mode) {
        .single_line => default_tools[0..],
        .codeshape => codeshape_tools[0..],
    };
}

pub const default_system_prompt =
    "You are simplex, a terminal coding agent. You have one tool: `codemode`, which runs a JavaScript function body `{ \"reasoning\": \"...\", \"code\": \"...\" }` in a fresh QuickJS sandbox with two synchronous host functions:\n" ++
    "- `bash(command)` runs a shell command in the workspace and returns `{ exitCode, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob, stderrBlob }`. Large or binary outputs are saved losslessly to `stdoutBlob`/`stderrBlob` under `.simplex/blobs/`.\n" ++
    "- `recall(query, limit = 5)` searches earlier workspace session logs under `.simplex/sessions/*.jsonl` and returns matching events.\n\n" ++
    "Always include concise, imperative Markdown `reasoning` on every `codemode` call—start directly with an action verb (never `I'll`, `I will`, `Let me`, or `We'll`), wrap key commands/files in backticks like `git diff` or `src/config.zig`, and use **bold** sparingly. State the action; for routine calls that is enough. When the purpose is not obvious, explain it or name the decision the result will inform. Do not merely repeat the nested command rows. Nested `bash()` and `recall()` calls render automatically as compact single-line rows under the script reasoning.\n" ++
    "When working in a repository, read `AGENTS.md` via `bash(\"cat AGENTS.md\")` inside a `codemode` script before making changes, inspect relevant files, run build/test/lint checks, and inspect `git diff`.\n" ++
    "Only structured `codemode` tool calls execute; assistant prose, tags, and fenced code blocks are never executed. Call `codemode` at most once per reply and return a concise result from the script. Keep final answers clear and grounded in observed tool output.";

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
    stdout_bytes: u64 = 0,
    stderr_bytes: u64 = 0,
    stdout_blob: ?[]u8 = null,
    stderr_blob: ?[]u8 = null,
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,

    pub fn deinit(self: BashResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        if (self.stdout_blob) |p| allocator.free(p);
        if (self.stderr_blob) |p| allocator.free(p);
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

const CardSummary = struct {
    reasoning: []u8,
    command: []u8,
};

fn extractCardSummary(
    allocator: std.mem.Allocator,
    call: provider_mod.ToolCall,
) error{OutOfMemory}!CardSummary {
    if (std.mem.eql(u8, call.name, "codemode")) {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, call.arguments, .{}) catch null;
        if (parsed) |p| {
            defer p.deinit();
            if (p.value == .object) {
                if (p.value.object.get("code")) |code_val| {
                    if (code_val == .string) {
                        const explicit_reason: ?[]const u8 = if (p.value.object.get("reasoning")) |rv|
                            (if (rv == .string) std.mem.trim(u8, rv.string, " \t\r\n") else null)
                        else
                            null;
                        const reasoning = if (explicit_reason) |r| blk: {
                            if (r.len > 0) break :blk try allocator.dupe(u8, r);
                            var preview: std.ArrayList(u8) = .empty;
                            errdefer preview.deinit(allocator);
                            try preview.appendSlice(allocator, "`codemode` ");
                            try appendSingleLinePreview(allocator, &preview, code_val.string, 48);
                            break :blk try preview.toOwnedSlice(allocator);
                        } else blk: {
                            var preview: std.ArrayList(u8) = .empty;
                            errdefer preview.deinit(allocator);
                            try preview.appendSlice(allocator, "`codemode` ");
                            try appendSingleLinePreview(allocator, &preview, code_val.string, 48);
                            break :blk try preview.toOwnedSlice(allocator);
                        };
                        errdefer allocator.free(reasoning);
                        const command = try allocator.dupe(u8, code_val.string);
                        return .{ .reasoning = reasoning, .command = command };
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, call.name, "bash")) {
        if (try extractBashArgs(allocator, call.arguments)) |parsed| {
            return .{ .reasoning = parsed.reasoning, .command = parsed.command };
        }
    } else if (std.mem.eql(u8, call.name, "park")) {
        if (try extractParkArgs(allocator, call.arguments)) |parsed| {
            defer parsed.deinit(allocator);
            const reasoning = try allocator.dupe(u8, parsed.reasoning);
            errdefer allocator.free(reasoning);
            const command = try parsed.summaryCommand(allocator);
            return .{ .reasoning = reasoning, .command = command };
        }
    }
    const reasoning = try allocator.dupe(u8, "");
    errdefer allocator.free(reasoning);
    const command = try allocator.dupe(u8, call.arguments);
    return .{ .reasoning = reasoning, .command = command };
}

pub fn makeRunningCard(
    allocator: std.mem.Allocator,
    io: std.Io,
    call: provider_mod.ToolCall,
) error{OutOfMemory}!ToolCard {
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    const tool_name = try allocator.dupe(u8, call.name);
    errdefer allocator.free(tool_name);
    const summary = try extractCardSummary(allocator, call);
    errdefer {
        allocator.free(summary.reasoning);
        allocator.free(summary.command);
    }
    const output = try allocator.dupe(u8, "");
    return .{
        .tool_name = tool_name,
        .reasoning = summary.reasoning,
        .command = summary.command,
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
    const summary = try extractCardSummary(allocator, call);
    errdefer {
        allocator.free(summary.reasoning);
        allocator.free(summary.command);
    }
    const output = try allocator.dupe(u8, exec.output_preview);
    return .{
        .tool_name = tool_name,
        .reasoning = summary.reasoning,
        .command = summary.command,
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

fn makeToolError(
    allocator: std.mem.Allocator,
    io: std.Io,
    started_at: std.Io.Timestamp,
    message: []const u8,
) error{OutOfMemory}!ToolExecution {
    const output_json = try std.json.Stringify.valueAlloc(allocator, .{ .@"error" = message }, .{});
    errdefer allocator.free(output_json);
    const output_preview = try allocator.dupe(u8, message);
    return .{
        .output_json = output_json,
        .output_preview = output_preview,
        .ok = false,
        .elapsed_ms = elapsedSince(io, started_at),
    };
}

pub fn executeToolCallWithParkingLot(
    allocator: std.mem.Allocator,
    io: std.Io,
    call: provider_mod.ToolCall,
    cancelled: *const std.atomic.Value(bool),
    parking_lot: ?*ParkingLot,
) error{ Cancelled, OutOfMemory }!ToolExecution {
    return executeTurnToolCall(allocator, io, call, cancelled, parking_lot, null) catch |err| switch (err) {
        error.EventLogWriteFailed, error.BashOutcomeUnknown => unreachable,
        else => |tool_err| return tool_err,
    };
}

pub const BashError = error{BashOutcomeUnknown};

pub const BashJournal = struct {
    writer: *event_log.SessionWriter,
    execution: event_log.Offset,
};

pub fn executeTurnToolCall(
    allocator: std.mem.Allocator,
    io: std.Io,
    call: provider_mod.ToolCall,
    cancelled: *const std.atomic.Value(bool),
    parking_lot: ?*ParkingLot,
    journal: ?BashJournal,
) (error{ Cancelled, OutOfMemory } || event_log.WriteError || BashError)!ToolExecution {
    const started_at = std.Io.Clock.awake.now(io);
    if (std.mem.eql(u8, call.name, "park")) {
        return executeParkTool(allocator, io, call.arguments, parking_lot, started_at, journal);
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

    const parsed_args = (try extractBashArgs(allocator, call.arguments)) orelse {
        return makeToolError(allocator, io, started_at, "missing or invalid bash command argument");
    };
    defer parsed_args.deinit(allocator);
    const command = parsed_args.command;
    const reasoning: ?[]const u8 = if (parsed_args.reasoning.len > 0) parsed_args.reasoning else null;

    if (cancelled.load(.acquire)) return error.Cancelled;
    const call_offset = if (journal) |j| try j.writer.append(.{ .bash_call = .{
        .execution = j.execution,
        .command = command,
        .call_id = call.id,
        .reasoning = reasoning,
        .cwd = j.writer.cwd,
    } }) else null;

    const maybe_workspace: ?std.Io.Dir = if (journal) |j| j.writer.workspace else null;
    const bash_result = runBashWithWorkspace(allocator, io, command, cancelled, maybe_workspace) catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (journal != null) return error.BashOutcomeUnknown;
            return makeToolError(allocator, io, started_at, "failed to start bash");
        },
    };
    defer bash_result.deinit(allocator);
    const elapsed_ms = elapsedSince(io, started_at);
    if (journal) |j| {
        _ = try j.writer.append(.{ .bash_result = .{
            .call = call_offset.?,
            .exit_code = bash_result.exit_code,
            .stdout = bash_result.stdout,
            .stderr = bash_result.stderr,
            .stdout_bytes = bash_result.stdout_bytes,
            .stderr_bytes = bash_result.stderr_bytes,
            .stdout_blob = bash_result.stdout_blob,
            .stderr_blob = bash_result.stderr_blob,
            .stdout_truncated = bash_result.stdout_truncated,
            .stderr_truncated = bash_result.stderr_truncated,
            .elapsed_ms = elapsed_ms,
        } });
    }
    const payload = try encodeBashResultJson(allocator, bash_result);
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
    journal: ?BashJournal,
) (error{OutOfMemory} || event_log.WriteError)!ToolExecution {
    const lot = maybe_lot orelse return makeToolError(allocator, io, started_at, "parking lot is unavailable");
    const parsed = (try extractParkArgs(allocator, arguments_json)) orelse {
        return makeToolError(allocator, io, started_at, "invalid park arguments");
    };
    defer parsed.deinit(allocator);

    if (std.ascii.eqlIgnoreCase(parsed.action, "add")) {
        const message = parsed.message orelse {
            return makeToolError(allocator, io, started_at, "park add requires a non-empty message");
        };
        const id = try lot.add(allocator, message);
        if (journal) |j| {
            _ = try j.writer.append(.{ .park_event = .{
                .execution = j.execution,
                .action = .add,
                .item_id = id,
                .message = message,
                .remaining_count = lot.count(),
            } });
        }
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
            if (journal) |j| {
                _ = try j.writer.append(.{ .park_event = .{
                    .execution = j.execution,
                    .action = .clear,
                    .item_id = id,
                    .remaining_count = lot.count(),
                } });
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
        if (journal) |j| {
            _ = try j.writer.append(.{ .park_event = .{
                .execution = j.execution,
                .action = .clear,
                .remaining_count = lot.count(),
            } });
        }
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
        if (journal) |j| {
            _ = try j.writer.append(.{ .park_event = .{
                .execution = j.execution,
                .action = .list,
                .remaining_count = lot.count(),
            } });
        }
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

    return makeToolError(allocator, io, started_at, "unknown park action; expected add, clear, or list");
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

fn encodeBashResultJson(allocator: std.mem.Allocator, result: BashResult) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("exit_code") catch return error.OutOfMemory;
    jw.write(result.exit_code) catch return error.OutOfMemory;
    jw.objectField("stdout") catch return error.OutOfMemory;
    jw.write(result.stdout) catch return error.OutOfMemory;
    jw.objectField("stderr") catch return error.OutOfMemory;
    jw.write(result.stderr) catch return error.OutOfMemory;
    jw.objectField("stdout_bytes") catch return error.OutOfMemory;
    jw.write(result.stdout_bytes) catch return error.OutOfMemory;
    jw.objectField("stderr_bytes") catch return error.OutOfMemory;
    jw.write(result.stderr_bytes) catch return error.OutOfMemory;
    jw.objectField("stdout_truncated") catch return error.OutOfMemory;
    jw.write(result.stdout_truncated) catch return error.OutOfMemory;
    jw.objectField("stderr_truncated") catch return error.OutOfMemory;
    jw.write(result.stderr_truncated) catch return error.OutOfMemory;
    if (result.stdout_blob) |blob| {
        jw.objectField("stdout_blob") catch return error.OutOfMemory;
        jw.write(blob) catch return error.OutOfMemory;
    }
    if (result.stderr_blob) |blob| {
        jw.objectField("stderr_blob") catch return error.OutOfMemory;
        jw.write(blob) catch return error.OutOfMemory;
    }
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const FinishedStream = struct {
    text: []u8,
    total_bytes: u64,
    blob_path: ?[]u8,
    truncated: bool,
};

const StreamCapture = struct {
    inline_buf: std.ArrayList(u8) = .empty,
    total_bytes: u64 = 0,
    truncated: bool = false,
    spilled: bool = false,
    blobs_dir: ?std.Io.Dir = null,
    tmp_file: ?std.Io.File = null,
    tmp_name_buf: [32]u8 = undefined,
    tmp_name_len: usize = 0,
    write_offset: u64 = 0,
    hasher: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),

    fn deinit(self: *StreamCapture, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.tmp_file) |f| {
            f.close(io);
            self.tmp_file = null;
        }
        if (self.blobs_dir) |d| {
            if (self.tmp_name_len > 0) {
                d.deleteFile(io, self.tmp_name_buf[0..self.tmp_name_len]) catch {};
                self.tmp_name_len = 0;
            }
            d.close(io);
            self.blobs_dir = null;
        }
        self.inline_buf.deinit(allocator);
    }

    fn appendChunk(
        self: *StreamCapture,
        allocator: std.mem.Allocator,
        io: std.Io,
        workspace: ?std.Io.Dir,
        chunk: []const u8,
    ) !void {
        if (chunk.len == 0) return;
        self.total_bytes += chunk.len;

        if (workspace) |ws| {
            if (!self.spilled) {
                if (self.inline_buf.items.len + chunk.len <= inline_stream_bytes) {
                    try self.inline_buf.appendSlice(allocator, chunk);
                    return;
                }
                const prev_len = self.inline_buf.items.len;
                const room = inline_stream_bytes - prev_len;
                const keep = @min(room, chunk.len);
                if (keep > 0) try self.inline_buf.appendSlice(allocator, chunk[0..keep]);
                self.truncated = true;
                try self.beginSpill(io, ws, self.inline_buf.items[0..prev_len], chunk);
                return;
            }
            self.hasher.update(chunk);
            try self.tmp_file.?.writePositionalAll(io, chunk, self.write_offset);
            self.write_offset += chunk.len;
            return;
        }

        if (self.inline_buf.items.len < max_memory_capture_bytes) {
            const room = max_memory_capture_bytes - self.inline_buf.items.len;
            const keep = @min(room, chunk.len);
            try self.inline_buf.appendSlice(allocator, chunk[0..keep]);
            if (keep < chunk.len) self.truncated = true;
        } else {
            self.truncated = true;
        }
    }

    fn beginSpill(
        self: *StreamCapture,
        io: std.Io,
        workspace: std.Io.Dir,
        prior_bytes: []const u8,
        chunk: []const u8,
    ) !void {
        var blobs = try event_log.ensureBlobDir(io, workspace);
        errdefer blobs.close(io);

        var rand_bytes: [8]u8 = undefined;
        io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const tmp_name = try std.fmt.bufPrint(&self.tmp_name_buf, ".tmp-{s}", .{&rand_hex});
        self.tmp_name_len = tmp_name.len;

        var tmp_file = try blobs.createFile(io, tmp_name, .{
            .read = false,
            .exclusive = true,
            .truncate = true,
            .permissions = .fromMode(0o600),
        });
        errdefer {
            tmp_file.close(io);
            blobs.deleteFile(io, tmp_name) catch {};
            self.tmp_name_len = 0;
        }

        self.hasher = std.crypto.hash.sha2.Sha256.init(.{});
        self.write_offset = 0;
        if (prior_bytes.len > 0) {
            self.hasher.update(prior_bytes);
            try tmp_file.writePositionalAll(io, prior_bytes, self.write_offset);
            self.write_offset += prior_bytes.len;
        }
        if (chunk.len > 0) {
            self.hasher.update(chunk);
            try tmp_file.writePositionalAll(io, chunk, self.write_offset);
            self.write_offset += chunk.len;
        }

        self.blobs_dir = blobs;
        self.tmp_file = tmp_file;
        self.spilled = true;
    }

    fn finish(self: *StreamCapture, allocator: std.mem.Allocator, io: std.Io, workspace: ?std.Io.Dir) !FinishedStream {
        if (self.spilled) {
            const blobs = self.blobs_dir.?;
            const tmp_file = self.tmp_file.?;
            try event_log.syncFile(io, tmp_file);
            tmp_file.close(io);
            self.tmp_file = null;

            var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
            self.hasher.final(&digest);
            const hex_name = std.fmt.bytesToHex(digest, .lower);
            const tmp_name = self.tmp_name_buf[0..self.tmp_name_len];
            try std.Io.Dir.rename(blobs, tmp_name, blobs, &hex_name, io);
            self.tmp_name_len = 0;
            try event_log.syncDir(io, blobs);
            blobs.close(io);
            self.blobs_dir = null;

            const blob_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ event_log.blob_path_prefix, &hex_name });
            errdefer allocator.free(blob_path);
            const trimmed = trimTrailingPartialUtf8(self.inline_buf.items);
            const safe = try event_log.sanitizeUtf8Alloc(allocator, trimmed);
            self.inline_buf.deinit(allocator);
            self.inline_buf = .empty;
            return .{
                .text = safe,
                .total_bytes = self.total_bytes,
                .blob_path = blob_path,
                .truncated = true,
            };
        }

        if (workspace) |ws| {
            if (!std.unicode.utf8ValidateSlice(self.inline_buf.items)) {
                const blob_path = try event_log.writeBlob(allocator, io, ws, self.inline_buf.items);
                errdefer allocator.free(blob_path);
                const safe = try event_log.sanitizeUtf8Alloc(allocator, self.inline_buf.items);
                self.inline_buf.deinit(allocator);
                self.inline_buf = .empty;
                return .{
                    .text = safe,
                    .total_bytes = self.total_bytes,
                    .blob_path = blob_path,
                    .truncated = false,
                };
            }
        }

        const owned = try self.inline_buf.toOwnedSlice(allocator);
        return .{
            .text = owned,
            .total_bytes = self.total_bytes,
            .blob_path = null,
            .truncated = self.truncated,
        };
    }
};

fn trimTrailingPartialUtf8(slice: []const u8) []const u8 {
    if (slice.len == 0) return slice;
    var back: usize = 0;
    while (back < 3 and back < slice.len) : (back += 1) {
        const idx = slice.len - 1 - back;
        const b = slice[idx];
        if ((b & 0xC0) != 0x80) {
            const expected = std.unicode.utf8ByteSequenceLength(b) catch return slice;
            if (idx + expected > slice.len) return slice[0..idx];
            return slice;
        }
    }
    return slice;
}

pub fn runBash(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    cancelled: *const std.atomic.Value(bool),
) !BashResult {
    return runBashWithWorkspace(allocator, io, command, cancelled, null);
}

pub fn runBashWithWorkspace(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    cancelled: *const std.atomic.Value(bool),
    workspace: ?std.Io.Dir,
) !BashResult {
    if (cancelled.load(.acquire)) return error.Cancelled;

    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/bash", "-c", command },
        .cwd = if (workspace) |ws| .{ .dir = ws } else .inherit,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    errdefer terminateProcessGroup(&child, io);

    var stdout_cap: StreamCapture = .{};
    errdefer stdout_cap.deinit(allocator, io);
    var stderr_cap: StreamCapture = .{};
    errdefer stderr_cap.deinit(allocator, io);

    var stdout_open = child.stdout != null;
    var stderr_open = child.stderr != null;

    while (stdout_open or stderr_open) {
        if (cancelled.load(.acquire)) return error.Cancelled;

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
                stdout_open = try drainPipe(allocator, io, workspace, child.stdout.?.handle, &stdout_cap);
            }
        }
        if (stderr_slot) |slot| {
            if ((poll_fds[slot].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                stderr_open = try drainPipe(allocator, io, workspace, child.stderr.?.handle, &stderr_cap);
            }
        }
    }

    if (cancelled.load(.acquire)) return error.Cancelled;

    const term = try child.wait(io);
    const exit_code: i32 = switch (term) {
        .exited => |code| @intCast(code),
        .signal => |sig| 128 + @as(i32, @intCast(@backingInt(sig))),
        else => 1,
    };

    const stdout_done = try stdout_cap.finish(allocator, io, workspace);
    errdefer {
        allocator.free(stdout_done.text);
        if (stdout_done.blob_path) |p| allocator.free(p);
    }
    const stderr_done = try stderr_cap.finish(allocator, io, workspace);
    errdefer {
        allocator.free(stderr_done.text);
        if (stderr_done.blob_path) |p| allocator.free(p);
    }

    return .{
        .exit_code = exit_code,
        .stdout = stdout_done.text,
        .stderr = stderr_done.text,
        .stdout_bytes = stdout_done.total_bytes,
        .stderr_bytes = stderr_done.total_bytes,
        .stdout_blob = stdout_done.blob_path,
        .stderr_blob = stderr_done.blob_path,
        .stdout_truncated = stdout_done.truncated,
        .stderr_truncated = stderr_done.truncated,
    };
}

fn drainPipe(
    allocator: std.mem.Allocator,
    io: std.Io,
    workspace: ?std.Io.Dir,
    fd: std.posix.fd_t,
    dest: *StreamCapture,
) !bool {
    var chunk: [4096]u8 = undefined;
    const count = std.posix.read(fd, &chunk) catch return false;
    if (count == 0) return false;
    try dest.appendChunk(allocator, io, workspace, chunk[0..count]);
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

test "lossless bash capture spills output larger than 32 KiB to content-addressed blob while keeping inline preview lean" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cancelled = std.atomic.Value(bool).init(false);

    const res = try runBashWithWorkspace(
        allocator,
        io,
        "python3 -c 'import sys; sys.stdout.write(\"A\" * 40000 + \"TAIL_MARKER_99\")'",
        &cancelled,
        tmp.dir,
    );
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(res.stdout_truncated);
    try std.testing.expectEqual(@as(u64, 40014), res.stdout_bytes);
    try std.testing.expectEqual(@as(usize, inline_stream_bytes), res.stdout.len);
    try std.testing.expect(res.stdout_blob != null);

    const full = try event_log.readBlob(allocator, io, tmp.dir, res.stdout_blob.?, null);
    defer allocator.free(full);
    try std.testing.expectEqual(@as(usize, 40014), full.len);
    try std.testing.expect(std.mem.endsWith(u8, full, "TAIL_MARKER_99"));
}

test "lossless bash capture preserves raw non-UTF-8 bytes in blob while keeping inline stdout valid UTF-8" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cancelled = std.atomic.Value(bool).init(false);

    const res = try runBashWithWorkspace(
        allocator,
        io,
        "printf 'ok\\n\\377\\376end'",
        &cancelled,
        tmp.dir,
    );
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(!res.stdout_truncated);
    try std.testing.expectEqual(@as(u64, 8), res.stdout_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(res.stdout));
    try std.testing.expect(res.stdout_blob != null);

    const exact = try event_log.readBlob(allocator, io, tmp.dir, res.stdout_blob.?, null);
    defer allocator.free(exact);
    try std.testing.expectEqualStrings("ok\n\xff\xfeend", exact);
}

test "standalone runBash captures output larger than 32 KiB without truncating" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled = std.atomic.Value(bool).init(false);

    const res = try runBash(
        allocator,
        io,
        "python3 -c 'import sys; sys.stdout.write(\"B\" * 45000 + \"END\")'",
        &cancelled,
    );
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(!res.stdout_truncated);
    try std.testing.expectEqual(@as(u64, 45003), res.stdout_bytes);
    try std.testing.expectEqual(@as(usize, 45003), res.stdout.len);
    try std.testing.expect(std.mem.endsWith(u8, res.stdout, "END"));
}
