const std = @import("std");
const bash = @import("../agent/bash.zig");
const codemode = @import("../agent/codemode.zig");
const journal = @import("../journal/event_log.zig");
const tools = @import("../agent/tools.zig");
const Container = @import("container_boundary.zig");

const Allocator = std.mem.Allocator;
const Cancel = std.atomic.Value(bool);

const CallOut = extern struct {
    json_ptr: ?[*]const u8 = null,
    json_len: usize = 0,
    error_ptr: ?[*]const u8 = null,
    error_len: usize = 0,
    is_type_error: bool = false,
    fatal_error: i32 = 0,
};

const Host = extern struct {
    ctx: *anyopaque,
    is_cancelled: *const fn (*anyopaque) callconv(.c) bool,
    on_call: *const fn (*anyopaque, [*]const u8, usize, [*]const u8, usize, *CallOut) callconv(.c) void,
    on_call_start: ?*const fn (*anyopaque, [*]const u8, usize, [*]const u8, usize, *u64, *CallOut) callconv(.c) bool = null,
    on_call_poll: ?*const fn (*anyopaque, u32, *u64, *CallOut) callconv(.c) bool = null,
    on_abort_pending: ?*const fn (*anyopaque) callconv(.c) void = null,
    on_call_free: *const fn (*anyopaque, *CallOut) callconv(.c) void,
};

const RawResult = extern struct {
    value_ptr: ?[*]u8,
    value_len: usize,
    failed: bool,
    fatal_error: i32,
};

extern "c" fn simplex_qjs_exec([*]const u8, usize, *const Host, *RawResult) void;
extern "c" fn simplex_qjs_free_result(*RawResult) void;

pub const Execution = struct {
    readonly: bool = false,
    call_id: []const u8,
    cancelled: *const Cancel,
    observer: codemode.HostObserver,
    delegation: codemode.DelegationBridge,
};

pub fn execute(container: Container, code: []const u8, execution: Execution) codemode.Error!codemode.ExecutionResult {
    var context: Context = .{ .container = container, .execution = execution };
    const host: Host = .{ .ctx = &context, .is_cancelled = Context.isCancelled, .on_call = Context.onCall, .on_call_free = Context.freeCall };
    const io = container.host.io;
    const started = std.Io.Clock.awake.now(io);
    if (execution.cancelled.load(.acquire)) return error.Cancelled;
    var raw: RawResult = undefined;
    simplex_qjs_exec(code.ptr, code.len, &host, &raw);
    defer simplex_qjs_free_result(&raw);
    if (execution.cancelled.load(.acquire) or raw.fatal_error == 1) return error.Cancelled;
    if (raw.fatal_error == 4) return error.OutOfMemory;
    if (raw.fatal_error != 0) return error.BashOutcomeUnknown;
    return .{
        .value = try container.host.allocator.dupe(u8, if (raw.value_ptr) |ptr| ptr[0..raw.value_len] else ""),
        .failed = raw.failed,
        .invoked_recall = false,
        .bash_calls = context.bash_calls,
        .elapsed_ms = @intCast(@max(0, started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds())),
    };
}

pub fn runCommand(container: Container, command: []const u8, cancelled: *const Cancel, timeout_ms: u64) !bash.BashResult {
    const blobs = container.host.state_dir orelse return error.ArtifactStoreUnavailable;
    return runAttached(container, &.{ "/bin/bash", "-c", command }, cancelled, null, timeout_ms, 0, blobs);
}

fn runAttached(container: Container, argv: []const []const u8, cancelled: *const Cancel, stdin: ?[]const u8, timeout_ms: u64, idle_timeout_ms: u64, blobs: ?std.Io.Dir) !bash.BashResult {
    if (cancelled.load(.acquire)) return error.Cancelled;
    const result = container.execWithCapture(container.cwd, argv, cancelled, stdin, timeout_ms, idle_timeout_ms, blobs) catch |err| {
        if (err == error.Cancelled) {
            if (!container.stop()) return error.BashOutcomeUnknown;
            return error.Cancelled;
        }
        if (err == error.OutOfMemory) return err;
        return error.BashOutcomeUnknown;
    };
    errdefer result.deinit(container.host.allocator);
    if (result.timed_out) {
        if (!container.stop()) return error.BashOutcomeUnknown;
        if (cancelled.load(.acquire)) return error.Cancelled;
        container.restart() catch return error.BashOutcomeUnknown;
    } else if (result.exit_code == 125) {
        return error.BashOutcomeUnknown;
    }
    return result;
}

const Context = struct {
    container: Container,
    execution: Execution,
    bash_calls: usize = 0,
    contact_lost: bool = false,

    fn isCancelled(raw: *anyopaque) callconv(.c) bool {
        const self: *Context = @ptrCast(@alignCast(raw));
        return self.execution.cancelled.load(.acquire);
    }

    fn onCall(raw: *anyopaque, name_ptr: [*]const u8, name_len: usize, json_ptr: [*]const u8, json_len: usize, out: *CallOut) callconv(.c) void {
        const self: *Context = @ptrCast(@alignCast(raw));
        const allocator = self.container.host.allocator;
        if (self.contact_lost) {
            out.fatal_error = 3;
            return;
        }
        if (self.execution.cancelled.load(.acquire)) {
            out.fatal_error = 1;
            return;
        }
        const parsed = std.json.parseFromSlice([]std.json.Value, allocator, json_ptr[0..json_len], .{}) catch |err| {
            if (err == error.OutOfMemory) out.fatal_error = 4 else self.setError(out, "Invalid tool arguments", true);
            return;
        };
        defer parsed.deinit();
        const name = name_ptr[0..name_len];
        const args = parsed.value;
        if (std.mem.startsWith(u8, name, "delegate.")) {
            const method = name["delegate.".len..];
            if (std.meta.stringToEnum(enum { progress, split, question, finish, emit }, method) == null) {
                self.setError(out, "Only worker-scoped delegation actions are available in container isolation", false);
                return;
            }
            const bridge = self.execution.delegation;
            const result = bridge.onCall(bridge.ctx, allocator, name["delegate.".len..], args) catch {
                out.fatal_error = 4;
                return;
            };
            switch (result) {
                .json => |json| setJson(out, json),
                .err => |err| {
                    out.error_ptr = err.message.ptr;
                    out.error_len = err.message.len;
                    out.is_type_error = err.is_type_error;
                },
                .started => |started| {
                    defer started.queued.deinit(allocator);
                    if (self.execution.observer.onDelegationQueued) |notify| notify(self.execution.observer.ctx, started.queued);
                    setJson(out, started.json);
                },
            }
            return;
        }
        const json = self.dispatch(name, args) catch |err| {
            switch (err) {
                error.Cancelled => out.fatal_error = 1,
                error.OutOfMemory => out.fatal_error = 4,
                error.BashOutcomeUnknown => {
                    self.contact_lost = true;
                    out.fatal_error = 3;
                },
                error.InvalidArguments => self.setError(out, "Invalid container tool arguments", true),
                error.UnsupportedOption => self.setError(out, "Background jobs and waitMs are unavailable in container isolation", false),
                error.UnsupportedTool => self.setError(out, "Tool unavailable in container isolation; host fallback is disabled", false),
                else => self.setError(out, @errorName(err), false),
            }
            return;
        };
        setJson(out, json);
    }

    fn setJson(out: *CallOut, json: []u8) void {
        out.json_ptr = json.ptr;
        out.json_len = json.len;
    }

    fn setError(self: *Context, out: *CallOut, message: []const u8, type_error: bool) void {
        const copy = self.container.host.allocator.dupe(u8, message) catch {
            out.fatal_error = 4;
            return;
        };
        out.error_ptr = copy.ptr;
        out.error_len = copy.len;
        out.is_type_error = type_error;
    }

    fn freeCall(raw: *anyopaque, out: *CallOut) callconv(.c) void {
        const self: *Context = @ptrCast(@alignCast(raw));
        const allocator = self.container.host.allocator;
        if (out.json_ptr) |ptr| allocator.free(ptr[0..out.json_len]);
        if (out.error_ptr) |ptr| allocator.free(ptr[0..out.error_len]);
    }

    fn dispatch(self: *Context, name: []const u8, args: []const std.json.Value) ![]u8 {
        if (self.execution.readonly and !std.mem.eql(u8, name, "readFile")) return error.UnsupportedTool;
        if (std.mem.eql(u8, name, "bash")) return self.runBash(args);
        const read = std.mem.eql(u8, name, "readFile");
        const write = std.mem.eql(u8, name, "writeFile");
        if (!read and !write) return error.UnsupportedTool;
        if (args.len == 0 or args[0] != .string or args[0].string.len == 0 or hasNul(args[0].string)) return error.InvalidArguments;
        const path = args[0].string;
        const allocator = self.container.host.allocator;
        if (read) {
            const result = try self.run(&.{ "/bin/bash", "-ec", "test -f \"$1\"; head -c 16777216 -- \"$1\"", "readFile", path }, null, 15_000, 0);
            defer result.deinit(allocator);
            if (result.exit_code != 0) return error.ContainerReadFailed;
            const text = try journal.sanitizeUtf8Alloc(allocator, result.stdout);
            defer allocator.free(text);
            return std.json.Stringify.valueAlloc(allocator, text, .{});
        }
        if (args.len < 2 or args[1] != .string) return error.InvalidArguments;
        const content = args[1].string;
        const result = try self.run(&.{ "/bin/bash", "-ec", "parent=$(dirname -- \"$1\"); mkdir -p -- \"$parent\"; cat > \"$1\"", "writeFile", path }, content, 15_000, 0);
        defer result.deinit(allocator);
        if (result.exit_code != 0) return error.ContainerWriteFailed;
        return std.json.Stringify.valueAlloc(allocator, .{ .bytesWritten = content.len }, .{});
    }

    fn run(self: *Context, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u64, idle_timeout_ms: u64) !bash.BashResult {
        return runAttached(self.container, argv, self.execution.cancelled, stdin, timeout_ms, idle_timeout_ms, null);
    }

    fn runBash(self: *Context, args: []const std.json.Value) ![]u8 {
        if (args.len == 0) return error.InvalidArguments;
        var shell_command: ?[]const u8 = null;
        var raw_argv: ?[]const std.json.Value = null;
        switch (args[0]) {
            .string => |cmd| {
                if (hasNul(cmd)) return error.InvalidArguments;
                shell_command = cmd;
            },
            .array => |arr| {
                if (arr.items.len == 0) return error.InvalidArguments;
                for (arr.items) |item| {
                    if (item != .string or hasNul(item.string)) return error.InvalidArguments;
                }
                if (arr.items[0].string.len == 0) return error.InvalidArguments;
                raw_argv = arr.items;
            },
            else => return error.InvalidArguments,
        }
        var stdin: ?[]const u8 = null;
        var wall = bash.default_timeout_ms;
        var idle = bash.default_idle_timeout_ms;
        if (args.len > 1) switch (args[1]) {
            .string, .null => {},
            .object => |opts| {
                if (opts.get("background")) |background| {
                    if (background != .bool) return error.InvalidArguments;
                    if (background.bool) return error.UnsupportedOption;
                }
                if (opts.contains("waitMs")) return error.UnsupportedOption;
                if (opts.get("stdin")) |arg| stdin = switch (arg) {
                    .string => arg.string,
                    .null => null,
                    else => return error.InvalidArguments,
                };
                if (opts.get("timeoutMs")) |arg| wall = try timeoutArg(arg);
                if (opts.get("idleTimeoutMs")) |arg| idle = try timeoutArg(arg);
            },
            else => return error.InvalidArguments,
        };
        const allocator = self.container.host.allocator;
        var owned_argv: ?[][]const u8 = null;
        defer if (owned_argv) |argv| allocator.free(argv);
        var owned_preview: ?[]u8 = null;
        defer if (owned_preview) |preview| allocator.free(preview);
        if (raw_argv) |items| {
            const argv = try allocator.alloc([]const u8, items.len);
            for (items, 0..) |item, idx| argv[idx] = item.string;
            owned_argv = argv;
            owned_preview = try bash.formatArgvPreview(allocator, argv);
        }
        const command = owned_preview orelse shell_command.?;
        self.bash_calls += 1;
        const started = std.Io.Clock.awake.now(self.container.host.io);
        self.emit(command, null, started, "");
        const result = if (owned_argv) |argv|
            try self.run(argv, stdin, wall, idle)
        else
            try self.run(&.{ "/bin/bash", "-c", command }, stdin, wall, idle);
        defer result.deinit(allocator);
        const stdout = try journal.sanitizeUtf8Alloc(allocator, result.stdout);
        defer allocator.free(stdout);
        const stderr = try journal.sanitizeUtf8Alloc(allocator, result.stderr);
        defer allocator.free(stderr);
        self.emit(command, result.exit_code, started, if (stdout.len != 0) stdout else stderr);
        return std.json.Stringify.valueAlloc(allocator, .{
            .exitCode = result.exit_code,
            .timedOut = result.timed_out,
            .timeoutReason = if (result.timeout_reason) |reason| reason.name() else null,
            .stdout = stdout,
            .stderr = stderr,
            .stdoutBytes = result.stdout_bytes,
            .stderrBytes = result.stderr_bytes,
            .stdoutTruncated = result.stdout_truncated,
            .stderrTruncated = result.stderr_truncated,
            .stdoutBlob = result.stdout_blob,
            .stderrBlob = result.stderr_blob,
        }, .{});
    }

    fn emit(self: *Context, command: []const u8, exit_code: ?i32, started: std.Io.Timestamp, output: []const u8) void {
        const allocator = self.container.host.allocator;
        const tool_name = allocator.dupe(u8, "bash") catch return;
        const owned_command = allocator.dupe(u8, command) catch {
            allocator.free(tool_name);
            return;
        };
        const owned_output = allocator.dupe(u8, output[0..@min(output.len, 1024)]) catch {
            allocator.free(owned_command);
            allocator.free(tool_name);
            return;
        };
        const card: tools.ToolCard = .{
            .tool_name = tool_name,
            .reasoning = &.{},
            .command = owned_command,
            .output = owned_output,
            .state = if (exit_code) |code| (if (code == 0) .success else .failed) else .running,
            .exit_code = exit_code,
            .started_at_ms = started.toMilliseconds(),
            .elapsed_ms = @intCast(@max(0, started.durationTo(std.Io.Clock.awake.now(self.container.host.io)).toMilliseconds())),
        };
        const observer = self.execution.observer;
        if (exit_code == null) observer.onToolStarted(observer.ctx, card) else observer.onToolFinished(observer.ctx, card);
    }
};

fn hasNul(value: []const u8) bool {
    return std.mem.indexOfScalar(u8, value, 0) != null;
}

fn timeoutArg(value: std.json.Value) !u64 {
    if (value != .integer or value.integer < 0) return error.InvalidArguments;
    return @intCast(value.integer);
}
