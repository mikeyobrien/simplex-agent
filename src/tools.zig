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

pub const default_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "bash",
        .description = "Run a bash command in the workspace and return exit_code, stdout, and stderr. Use it to read files, edit code, run builds and tests, and inspect git diffs.",
        .parameters_json = bash_parameters_json,
    },
};

pub const codeshape_tools = [_]provider_mod.ToolDefinition{
    .{
        .name = "bash",
        .description = "Run a bash command in the workspace and return exit_code, stdout, and stderr. Use it to read files, edit code, run builds and tests, and inspect git diffs.",
        .parameters_json = bash_codeshape_parameters_json,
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
    "Check AGENTS.md before making repository changes if it exists. " ++
    "Keep final answers clear and grounded in observed tool output.";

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
    const started_at = std.Io.Clock.awake.now(io);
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
