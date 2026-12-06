const std = @import("std");
const bash_mod = @import("bash.zig");
const event_log = @import("../journal/event_log.zig");
const provider_mod = @import("../providers/provider.zig");
const tool_card_mod = @import("../tui/tool_card.zig");

pub const ToolCard = tool_card_mod.ToolCard;
pub const inline_stream_bytes = bash_mod.inline_stream_bytes;
pub const max_stream_bytes = bash_mod.max_stream_bytes;
pub const max_memory_capture_bytes = bash_mod.max_memory_capture_bytes;
pub const BashError = bash_mod.BashError;
pub const BashOptions = bash_mod.BashOptions;
pub const BashResult = bash_mod.BashResult;
pub const TimeoutReason = bash_mod.TimeoutReason;
pub const runBash = bash_mod.runBash;
pub const runBashWithWorkspace = bash_mod.runBashWithWorkspace;
pub const runBashWithOptions = bash_mod.runBashWithOptions;
pub const max_command_display_cols: usize = 72;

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
        "\"},\"code\":{\"type\":\"string\",\"description\":\"Async JavaScript function body (supports top-level await, Promise.all, Promise.allSettled) executed in a sandboxed QuickJS context with async bash(command, {stdin?, timeoutMs?, idleTimeoutMs?, waitMs?, background?}?), recall(query, limit, {lineage_root_id}?), and mcp.*() host functions plus synchronous readFile(path) and writeFile(path, content). Return a value to send back as the tool result.\"}},\"required\":[\"code\"],\"additionalProperties\":false}";
}

const codemode_description =
    "Run an async JavaScript function body in a fresh QuickJS sandbox (supports top-level `await`, `Promise.all`, and `Promise.allSettled` for concurrent calls). Provide clear Markdown `reasoning` on the `codemode` call stating the action and, when useful, its purpose or the decision it informs. Async host functions (return Promises; use `await` or `Promise.all`): bash(command, opts?) where opts = {stdin?, timeoutMs?, idleTimeoutMs?, waitMs?, background?} -> Promise<{exitCode, timedOut, timeoutReason, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob, stderrBlob}>; recall(query, limit = 5, {lineage_root_id}?) -> Promise<[{sessionId, offset, seq, turnId, timestampMs, kind, score, text, stdoutBlob, stderrBlob}]>; and mcp.{servers(), search(query, opts?), describe(server, tool), call(server, tool, args?), resources(server?), readResource(server, uri)}. Synchronous helpers: readFile(path) -> string; writeFile(path, content) -> {bytesWritten}. Nested commands display automatically as compact single-line rows under the script reasoning. Return a value to pass back as the tool result. IMPORTANT JS rule: single/double quotes ('...', \"...\") CANNOT contain raw newlines—ALWAYS use backtick template literals (`...`) for multiline commands, `writeFile(path, `...`)`, or `await bash(cmd, {stdin: `...`})`, and prefer `writeFile` over `cat <<EOF` heredocs. Call codemode at most once per reply.";

const park_description =
    "Manage the turn's parking lot for follow-up user messages. When a new user message arrives mid-turn (or a secondary request should wait), either address it right away or park it with action=\"add\". Clear each parked item with action=\"clear\" once addressed.";

pub const codemode_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "codemode",
        .description = codemode_description,
        .parameters_json = codemode_parameters_json,
    },
    .{
        .name = "park",
        .description = park_description,
        .parameters_json = park_parameters_json,
    },
};

pub const codemode_codeshape_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "codemode",
        .description = codemode_description,
        .parameters_json = codemode_codeshape_parameters_json,
    },
    .{
        .name = "park",
        .description = park_description,
        .parameters_json = park_codeshape_parameters_json,
    },
};

pub const worker_tools = codemode_tools[0..1];

pub const default_tools = codemode_tools;

pub const codeshape_tools = codemode_codeshape_tools;

pub fn toolsForMode(mode: tool_card_mod.ToolReasoningMode) []const provider_mod.ToolDefinition {
    return switch (mode) {
        .compact => default_tools[0..],
        .codeshape => codeshape_tools[0..],
    };
}

pub const default_system_prompt = "You are simplex, a terminal coding agent. " ++ codemode_system_prompt;

pub const codemode_system_prompt =
    "Your primary execution tool is `codemode`, which runs an async JavaScript function body `{ \"reasoning\": \"...\", \"code\": \"...\" }` in a fresh QuickJS sandbox (supporting top-level `await`, `Promise.all`, and `Promise.allSettled` for concurrent calls) with host functions:\n" ++
    "- `await bash(command, opts?)` runs a shell command concurrently in the workspace (`opts`: `{ stdin?, timeoutMs?, idleTimeoutMs?, waitMs?, background? }`) and resolves to `{ exitCode, timedOut, timeoutReason, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob, stderrBlob }`. Large or binary outputs are saved losslessly to `stdoutBlob`/`stderrBlob` under `.simplex/blobs/`.\n" ++
    "- Set `background: true` to return `{ jobId, state, ... }` immediately, or set `waitMs` to wait briefly and yield a job only if it is still running. Use `jobs.list()`, `jobs.status(jobId)`, `jobs.tail(jobId, bytes?)`, `jobs.send(jobId, text, close?)` and `jobs.kill(jobId)`. Jobs survive codemode calls in the same turn and are cleaned up when the turn ends or is cancelled.\n" ++
    "- `readFile(path)` and `writeFile(path, content)` read and write files synchronously (returning a plain string / `{ bytesWritten }`, creating parent directories automatically) without shell escaping. In JS, `'...'` and `\"...\"` CANNOT contain literal newlines—ALWAYS use backticks (`` `...` ``) for multiline text, `writeFile(path, `...`)`, or `await bash('python3 -', { stdin: `...` })` instead of `cat <<EOF` heredocs or nested shell quotes.\n" ++
    "- `await recall(query, limit = 5, {lineage_root_id}?)` searches earlier workspace session logs under `.simplex/sessions/*.jsonl` and resolves to matching events. Pass a lineage_root_id to restrict results to linked handoff turns. It is fast and local—reach for it early and often (bundled with `Promise.all` alongside file/shell inspection) whenever prior decisions, preferences, bugs, commands, or unfinished work might exist, then verify against current files.\n" ++
    "- `mcp` exposes configured MCP servers lazily with async `await mcp.servers()`, `await mcp.search(query, { server?, limit? })`, `await mcp.describe(server, tool)`, `await mcp.call(server, tool, args?)`, `await mcp.resources(server?)` (lists {server, uri, name, ...}), and `await mcp.readResource(server, uri)` (returns {ok, contents, text, ...}).\n\n" ++
    "Always include concise, imperative Markdown `reasoning` on every `codemode` call—start directly with an action verb (never `I'll`, `I will`, `Let me`, or `We'll`), wrap key commands/files in backticks like `git diff` or `src/config.zig`, and use **bold** sparingly. State the action; for routine calls that is enough. When the purpose is not obvious, explain it or name the decision the result will inform. Do not merely repeat the nested command rows. Use 'and' for independent steps, 'then' for ordered steps, and 'in parallel' only for concurrent work. Nested `bash()` and `recall()` calls render automatically as compact single-line rows under the script reasoning.\n" ++
    "When working in a repository, read `AGENTS.md` via `readFile(\"AGENTS.md\")` or `await bash(\"cat AGENTS.md\")` inside a `codemode` script before making changes, inspect relevant files, run build/test/lint checks, and inspect `git diff`.\n" ++
    "You also have `park` (`action`: `add` | `clear` | `list`) to defer mid-turn follow-up user messages until you finish the current task; address and clear every parked item before ending your turn.\n" ++
    "Only structured `codemode` and `park` tool calls execute; assistant prose, tags, and fenced code blocks are never executed. Call at most one tool per reply and return a concise result from the script. Keep final answers clear and grounded in observed tool output.";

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
    return executeParkToolCall(allocator, io, call, cancelled, parking_lot, null) catch |err| switch (err) {
        error.EventLogWriteFailed => unreachable,
        else => |tool_err| return tool_err,
    };
}

pub const ToolJournal = struct {
    writer: *event_log.SessionWriter,
    execution: event_log.Offset,
};

pub fn executeParkToolCall(
    allocator: std.mem.Allocator,
    io: std.Io,
    call: provider_mod.ToolCall,
    cancelled: *const std.atomic.Value(bool),
    parking_lot: ?*ParkingLot,
    journal: ?ToolJournal,
) (error{ Cancelled, OutOfMemory } || event_log.WriteError)!ToolExecution {
    const started_at = std.Io.Clock.awake.now(io);
    if (cancelled.load(.acquire)) return error.Cancelled;
    if (std.mem.eql(u8, call.name, "park")) {
        return executeParkTool(allocator, io, call.arguments, parking_lot, started_at, journal);
    }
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

fn executeParkTool(
    allocator: std.mem.Allocator,
    io: std.Io,
    arguments_json: []const u8,
    maybe_lot: ?*ParkingLot,
    started_at: std.Io.Timestamp,
    journal: ?ToolJournal,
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
        const preview = try std.fmt.allocPrint(allocator, "parked #{d}: {s}", .{ id, message });
        errdefer allocator.free(preview);
        return finishParkAction(allocator, io, lot, started_at, journal, .add, id, null, message, preview);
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
            const preview = try std.fmt.allocPrint(allocator, "cleared #{d} ({d} remaining)", .{ id, lot.count() });
            errdefer allocator.free(preview);
            return finishParkAction(allocator, io, lot, started_at, journal, .clear, id, 1, null, preview);
        }
        const cleared = lot.clearAll(allocator);
        const preview = try std.fmt.allocPrint(allocator, "cleared {d} parked item(s)", .{cleared});
        errdefer allocator.free(preview);
        return finishParkAction(allocator, io, lot, started_at, journal, .clear, null, cleared, null, preview);
    }

    if (std.ascii.eqlIgnoreCase(parsed.action, "list")) {
        const preview = try lot.formatPreview(allocator);
        errdefer allocator.free(preview);
        return finishParkAction(allocator, io, lot, started_at, journal, .list, null, null, null, preview);
    }

    return makeToolError(allocator, io, started_at, "unknown park action; expected add, clear, or list");
}

fn finishParkAction(
    allocator: std.mem.Allocator,
    io: std.Io,
    lot: *const ParkingLot,
    started_at: std.Io.Timestamp,
    journal: ?ToolJournal,
    action: event_log.ParkAction,
    item_id: ?usize,
    cleared: ?usize,
    message: ?[]const u8,
    preview: []u8,
) (error{OutOfMemory} || event_log.WriteError)!ToolExecution {
    if (journal) |j| {
        _ = try j.writer.append(.{ .park_event = .{
            .execution = j.execution,
            .action = action,
            .item_id = item_id,
            .message = message,
            .remaining_count = lot.count(),
        } });
    }
    const payload = try encodeParkingLotState(allocator, @tagName(action), item_id, cleared, lot);
    return .{
        .output_json = payload,
        .output_preview = preview,
        .ok = true,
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
