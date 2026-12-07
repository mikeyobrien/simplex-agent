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

pub const codemode_parameters_json =
    \\{"type":"object","properties":{"reasoning":{"type":"string","description":"Concise Markdown summary of the action and purpose (e.g. Check git status before editing src/main.zig)."},"code":{"type":"string","description":"Async JavaScript function body to execute in the QuickJS sandbox. Return a value to pass back as the tool result."}},"required":["code"],"additionalProperties":false}
;

const codemode_description =
    "Run an async JavaScript function body in a fresh QuickJS sandbox (top-level `await`, `Promise.all`, `Promise.allSettled`). " ++
    "Async host functions: " ++
    "`await bash(command, {stdin?, timeoutMs?, idleTimeoutMs?, waitMs?, background?}?)` -> `{exitCode, timedOut, timeoutReason, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob, stderrBlob}` " ++
    "(large or binary output spills to `.simplex/blobs/`; `background: true` or `waitMs` yields a turn-owned `jobId` managed via `jobs.{list(), status(id), tail(id, bytes?), send(id, text, close?), kill(id)}`); " ++
    "`await recall(query, limit = 5, {lineage_root_id}?)` -> `[{sessionId, offset, seq, turnId, timestampMs, kind, score, text, stdoutBlob, stderrBlob}]` (searches workspace `.simplex/sessions/*.jsonl`); " ++
    "`await mcp.{servers(), search(query, opts?), describe(server, tool), call(server, tool, args?), resources(server?), readResource(server, uri)}`. " ++
    "Sync helpers: `readFile(path)` -> string, `writeFile(path, content)` -> `{bytesWritten}` (creates parent dirs). " ++
    "Use template literals (`` `...` ``) for multiline strings and prefer `writeFile` over shell heredocs. Call `codemode` at most once per reply.";

const assistant_codemode_description =
    "Run an async JavaScript function body in a fresh QuickJS sandbox (top-level `await`, `Promise.all`, `Promise.allSettled`). " ++
    "Primary Assistant API (keep the foreground chat unblocked — delegate edits, builds, tests, git ops, external fetches, and multi-step work): " ++
    "`delegate.{start({ title?, goal, place?, cwd?, recipient?, nextAction?, isolation?, model?, thinking? }), list(), open(id), steer(id, instruction), done(id), cancel(id), status(), models({ provider? }?), wake({ goal, inMs?, at?, after?, when? }), wakeNow(id), snooze(id, inMs), handoff({ goal, refs?, stopCondition?, stateFile? })}`. " ++
    "Quick inline helpers (<15s read-only lookups or explicit `USER.md` edits only): " ++
    "`await bash(command, {stdin?, timeoutMs?, idleTimeoutMs?}?) ` -> `{exitCode, timedOut, stdout, stderr, stdoutBlob, stderrBlob}`; " ++
    "`await recall(query, limit = 5, {lineage_root_id}?)`; " ++
    "`await mcp.{servers(), search(query, opts?), describe(server, tool), call(server, tool, args?), resources(server?), readResource(server, uri)}`; " ++
    "sync `readFile(path)` -> string, `writeFile(path, content)` -> `{bytesWritten}`. " ++
    "Use template literals (`` `...` ``) for multiline strings. Call `codemode` at most once per reply.";

pub const codemode_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "codemode",
        .description = codemode_description,
        .parameters_json = codemode_parameters_json,
    },
};

pub const assistant_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "codemode",
        .description = assistant_codemode_description,
        .parameters_json = codemode_parameters_json,
    },
};

pub const worker_tools = codemode_tools[0..];

pub const default_tools = codemode_tools;

pub const default_system_prompt = "You are simplex, a terminal coding agent. " ++ codemode_system_prompt;

pub const codemode_system_prompt =
    "Use `codemode` for shell commands, file inspection/edits, session `recall`, and `mcp` calls; bundle independent calls with `Promise.all` and reach for `recall` early when prior session context may help.\n" ++
    "Include a concise `reasoning` summary on each `codemode` call. Only structured `codemode` tool calls execute; assistant prose and fenced code blocks are never executed. Keep final answers clear and grounded in observed tool output.";

pub const assistant_codemode_system_prompt =
    "In Assistant mode, use `codemode` primarily for `delegate.*` (`start`, `list`, `open`, `steer`, `done`, `cancel`, `status`, `models`, `wake`, `handoff`) and only for fast read-only lookups (<15s), `recall`, or explicit `USER.md` edits — delegate edits, builds, tests, git writes, and multi-step work immediately so the composer stays unblocked.\n" ++
    "Include a concise `reasoning` summary on each `codemode` call. Only structured `codemode` tool calls execute; assistant prose and fenced code blocks are never executed. Keep final answers clear and grounded in observed tool output.";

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

pub const ToolJournal = struct {
    writer: *event_log.SessionWriter,
    execution: event_log.Offset,
};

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

test "default and worker tool schemas expose only codemode without duplicated prompt bloat" {
    try std.testing.expectEqual(@as(usize, 1), default_tools.len);
    try std.testing.expectEqualStrings("codemode", default_tools[0].name);
    try std.testing.expectEqual(@as(usize, 1), worker_tools.len);
    try std.testing.expectEqualStrings("codemode", worker_tools[0].name);
    try std.testing.expect(std.mem.indexOf(u8, default_system_prompt, "park") == null);
    try std.testing.expect(std.mem.indexOf(u8, default_system_prompt, "AGENTS.md") == null);
    try std.testing.expect(std.mem.indexOf(u8, default_system_prompt, "bash(command") == null);
    try std.testing.expect(std.mem.indexOf(u8, default_tools[0].description, "bash(command") != null);
}
