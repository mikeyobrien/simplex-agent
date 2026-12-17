const bash_mod = @import("bash.zig");
const std = @import("std");
const event_log = @import("../journal/event_log.zig");
const hooks_mod = @import("../hooks.zig");
const Boundary = @import("../assistant/isolation.zig").Boundary;
const mcp_manager = @import("../mcp/manager.zig");
const recall_mod = @import("../journal/recall.zig");
const tool_card_mod = @import("../tui/tool_card.zig");
const tools_mod = @import("tools.zig");
const worker_guard = @import("worker_guard.zig");

const c = struct {
    pub const SimplexQjsCallOut = extern struct {
        json_ptr: ?[*]const u8 = null,
        json_len: usize = 0,
        error_ptr: ?[*]const u8 = null,
        error_len: usize = 0,
        is_type_error: bool = false,
        fatal_error: i32 = 0,
    };

    pub const SimplexQjsHost = extern struct {
        ctx: ?*anyopaque,
        is_cancelled: *const fn (?*anyopaque) callconv(.c) bool,
        on_call: *const fn (?*anyopaque, [*]const u8, usize, [*]const u8, usize, *SimplexQjsCallOut) callconv(.c) void,
        on_call_start: *const fn (?*anyopaque, [*]const u8, usize, [*]const u8, usize, *u64, *SimplexQjsCallOut) callconv(.c) bool,
        on_call_poll: *const fn (?*anyopaque, u32, *u64, *SimplexQjsCallOut) callconv(.c) bool,
        on_abort_pending: *const fn (?*anyopaque) callconv(.c) void,
        on_call_free: *const fn (?*anyopaque, *SimplexQjsCallOut) callconv(.c) void,
    };

    pub const SimplexQjsExecResult = extern struct {
        value_ptr: ?[*]u8 = null,
        value_len: usize = 0,
        failed: bool = false,
        fatal_error: i32 = 0,
    };

    pub extern "c" fn simplex_qjs_exec(
        code_ptr: [*]const u8,
        code_len: usize,
        host: *const SimplexQjsHost,
        out: *SimplexQjsExecResult,
    ) void;

    pub extern "c" fn simplex_qjs_free_result(res: *SimplexQjsExecResult) void;
};

const fatal_none: i32 = 0;
const fatal_cancelled: i32 = 1;
const fatal_log_write: i32 = 2;
const fatal_bash_unknown: i32 = 3;
const fatal_oom: i32 = 4;

pub const Error = error{
    Cancelled,
    OutOfMemory,
} || event_log.WriteError || tools_mod.BashError;

pub const ExecutionResult = struct {
    value: []u8,
    failed: bool,
    invoked_recall: bool,
    bash_calls: usize,
    elapsed_ms: u64,
    additional_context: ?[]u8 = null,

    pub fn deinit(self: ExecutionResult, allocator: std.mem.Allocator) void {
        allocator.free(self.value);
        if (self.additional_context) |ctx| allocator.free(ctx);
    }
};

pub const DelegationQueued = @import("../assistant/queued.zig").Queued;

pub const HostObserver = struct {
    ctx: *anyopaque,
    onToolStarted: *const fn (ctx: *anyopaque, card: tools_mod.ToolCard) void,
    onToolFinished: *const fn (ctx: *anyopaque, card: tools_mod.ToolCard) void,
    onDelegationQueued: ?*const fn (ctx: *anyopaque, queued: DelegationQueued) void = null,
};

pub const DelegationCallResult = union(enum) {
    json: []u8,
    started: struct { json: []u8, queued: DelegationQueued },
    err: struct {
        message: []u8,
        is_type_error: bool = false,
    },
};

pub const DelegationBridge = struct {
    ctx: *anyopaque,
    onCall: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        method: []const u8,
        args: []const std.json.Value,
    ) error{OutOfMemory}!DelegationCallResult,
};

const config_mod = @import("../config.zig");
const ModelRef = config_mod.ModelRef;

pub fn parseDelegationModel(value: std.json.Value) ?ModelRef {
    return parseDelegationModelWithProfiles(value, &.{});
}

pub fn parseDelegationModelWithProfiles(
    value: std.json.Value,
    profiles: []const config_mod.ProviderProfile,
) ?ModelRef {
    if (value != .string) return null;
    const text = value.string;
    if (!std.mem.eql(u8, text, std.mem.trim(u8, text, " \t\r\n"))) return null;
    for (text) |ch| if (std.ascii.isControl(ch)) return null;
    const ref = ModelRef.parseWithProfiles(text, profiles) orelse return null;
    const prefix = ref.providerName();
    if (!std.mem.startsWith(u8, text, prefix) or text.len <= prefix.len or text[prefix.len] != '/') return null;
    return ref;
}

pub fn parseDelegationModelFilter(args: []const std.json.Value) error{InvalidProviderFilter}!?[]const u8 {
    return parseDelegationModelFilterWithProfiles(args, &.{});
}

pub fn parseDelegationModelFilterWithProfiles(
    args: []const std.json.Value,
    profiles: []const config_mod.ProviderProfile,
) error{InvalidProviderFilter}!?[]const u8 {
    if (args.len == 0) return null;
    if (args.len != 1 or args[0] != .object) return error.InvalidProviderFilter;
    const object = args[0].object;
    if (object.count() == 0) return null;
    if (object.count() != 1) return error.InvalidProviderFilter;
    const provider = object.get("provider") orelse return error.InvalidProviderFilter;
    if (provider != .string) return error.InvalidProviderFilter;
    if (ModelRef.Provider.parse(provider.string)) |builtin| return builtin.name();
    if (config_mod.findProviderProfileInSlice(profiles, provider.string)) |profile| return profile.alias;
    return error.InvalidProviderFilter;
}

pub fn parseDelegationIsolation(value: std.json.Value) error{InvalidIsolation}!Boundary.Spec {
    const spec: Boundary.Spec = switch (value) {
        .string => |shorthand| .{ .kind = Boundary.Kind.parse(shorthand) orelse return error.InvalidIsolation },
        .object => |object| blk: {
            const name = object.get("kind") orelse return error.InvalidIsolation;
            if (name != .string) return error.InvalidIsolation;
            const kind = std.meta.stringToEnum(Boundary.Kind, name.string) orelse return error.InvalidIsolation;
            if (object.get("profile")) |profile| {
                if (object.count() != 2 or profile != .string) return error.InvalidIsolation;
                break :blk .{ .kind = kind, .profile = profile.string };
            }
            if (object.count() != 1) return error.InvalidIsolation;
            break :blk .{ .kind = kind };
        },
        else => return error.InvalidIsolation,
    };
    if (!spec.valid()) return error.InvalidIsolation;
    return spec;
}

pub const HostOptions = struct {
    readonly: bool = false,
    inspection_only: bool = false,
    disable_recall: bool = false,
    protect_assistant_files: bool = false,
    assistant_state_dir: ?std.Io.Dir = null,
    workspace: ?std.Io.Dir = null,
    recall_workspace: ?std.Io.Dir = null,
    blob_workspace: ?std.Io.Dir = null,
    environ_map: ?*const std.process.Environ.Map = null,
    journal: ?*event_log.SessionWriter = null,
    jobs: ?*bash_mod.JobScope = null,
    job_bridge: ?DelegationBridge = null,
    execution_offset: ?event_log.Offset = null,
    call_id: []const u8 = "",
    cancelled: *const std.atomic.Value(bool),
    observer: ?HostObserver = null,
    mcp: ?*mcp_manager.Manager = null,
    delegation: ?DelegationBridge = null,
    hooks: ?*hooks_mod.Runner = null,
};

pub const ArgumentsProblem = enum {
    invalid_json,
    not_an_object,
    unknown_key,
    missing_code,
    code_not_string,
    blank_code,
    reasoning_not_string,

    pub fn describe(self: ArgumentsProblem) []const u8 {
        return switch (self) {
            .invalid_json => "the arguments are not valid JSON",
            .not_an_object => "the arguments are not a JSON object",
            .unknown_key => "the arguments have a key other than \"code\" and \"reasoning\"",
            .missing_code => "the arguments have no \"code\" field",
            .code_not_string => "\"code\" is not a string",
            .blank_code => "\"code\" is blank",
            .reasoning_not_string => "\"reasoning\" is not a string",
        };
    }

    pub fn hint(self: ArgumentsProblem) []const u8 {
        return switch (self) {
            .invalid_json => "A call that carries a large file or script is often cut off or badly escaped; write the content in smaller pieces across several calls.",
            .not_an_object, .missing_code, .code_not_string, .blank_code => "Send the JavaScript as a non-blank string in \"code\".",
            .unknown_key, .reasoning_not_string => "Send only \"code\", optionally with a \"reasoning\" string, and put everything else inside the code.",
        };
    }
};

pub const ParsedArguments = union(enum) {
    code: []u8,
    problem: ArgumentsProblem,
};

pub fn parseCodemodeArguments(allocator: std.mem.Allocator, arguments_json: []const u8) error{OutOfMemory}!ParsedArguments {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .problem = .invalid_json },
    };
    defer parsed.deinit();

    if (parsed.value != .object) return .{ .problem = .not_an_object };
    const obj = parsed.value.object;
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, "code") and !std.mem.eql(u8, entry.key_ptr.*, "reasoning")) {
            return .{ .problem = .unknown_key };
        }
    }
    if (obj.get("reasoning")) |reason_val| {
        if (reason_val != .string) return .{ .problem = .reasoning_not_string };
    }
    const code_val = obj.get("code") orelse return .{ .problem = .missing_code };
    if (code_val != .string) return .{ .problem = .code_not_string };
    if (std.mem.trim(u8, code_val.string, " \t\r\n").len == 0) return .{ .problem = .blank_code };
    return .{ .code = try allocator.dupe(u8, code_val.string) };
}

pub fn extractCodemodeCode(allocator: std.mem.Allocator, arguments_json: []const u8) error{OutOfMemory}!?[]u8 {
    return switch (try parseCodemodeArguments(allocator, arguments_json)) {
        .code => |code| code,
        .problem => null,
    };
}

fn stringArg(args: []const std.json.Value, index: usize) ?[]const u8 {
    if (index >= args.len or args[index] != .string) return null;
    return args[index].string;
}

fn nonEmptyStringArg(args: []const std.json.Value, index: usize) ?[]const u8 {
    const value = stringArg(args, index) orelse return null;
    return if (value.len > 0) value else null;
}

fn parseNonNegativeMs(val: std.json.Value) ?u64 {
    return switch (val) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .float => |f| if (f >= 0 and f < 0x1p64) @intFromFloat(f) else null,
        else => null,
    };
}

fn parsePositiveLimit(val: std.json.Value) ?usize {
    return switch (val) {
        .integer => |n| if (n > 0) @intCast(n) else 0,
        .float => |f| if (f > 0) @intFromFloat(f) else 0,
        else => null,
    };
}

fn parseOptionalMsField(obj: std.json.ObjectMap, field_name: []const u8) error{Invalid}!?u64 {
    const value = obj.get(field_name) orelse return null;
    if (value == .null) return null;
    return parseNonNegativeMs(value) orelse error.Invalid;
}

fn isMutatingHostCall(name: []const u8) bool {
    return std.mem.eql(u8, name, "bash") or
        std.mem.eql(u8, name, "writeFile") or
        std.mem.startsWith(u8, name, "jobs.") or
        std.mem.startsWith(u8, name, "mcp.");
}

fn isInspectionForbiddenCall(name: []const u8) bool {
    return std.mem.eql(u8, name, "writeFile") or
        std.mem.startsWith(u8, name, "jobs.") or
        std.mem.startsWith(u8, name, "mcp.") or
        std.mem.startsWith(u8, name, "delegate.");
}

const BashTarget = union(enum) {
    shell: []const u8,
    argv: [][]const u8,
};

const BashCall = struct {
    target: BashTarget,
    reasoning: []const u8 = "",
    stdin_data: ?[]const u8 = null,
    timeout_ms: ?u64 = null,
    idle_timeout_ms: ?u64 = null,
    wait_ms: ?u64 = null,

    fn deinit(self: BashCall, allocator: std.mem.Allocator) void {
        switch (self.target) {
            .shell => {},
            .argv => |argv| allocator.free(argv),
        }
    }
};

const ParsedBashCall = union(enum) {
    request: BashCall,
    invalid: []const u8,
};

fn parseBashCall(allocator: std.mem.Allocator, args: []const std.json.Value) error{OutOfMemory}!ParsedBashCall {
    if (args.len == 0) {
        return .{ .invalid = "bash(commandOrArgv, opts?) requires a string command or non-empty string[] argv" };
    }
    var shell_command: ?[]const u8 = null;
    var raw_argv_items: ?[]const std.json.Value = null;
    switch (args[0]) {
        .string => |command| {
            if (std.mem.indexOfScalar(u8, command, 0) != null) {
                return .{ .invalid = "bash command must not contain NUL bytes" };
            }
            shell_command = command;
        },
        .array => |arr| {
            if (arr.items.len == 0) {
                return .{ .invalid = "bash(argv, opts?) requires a non-empty string array" };
            }
            for (arr.items) |item| {
                if (item != .string) {
                    return .{ .invalid = "bash(argv, opts?) requires every argv element to be a string" };
                }
                if (std.mem.indexOfScalar(u8, item.string, 0) != null) {
                    return .{ .invalid = "bash argv elements must not contain NUL bytes" };
                }
            }
            if (arr.items[0].string.len == 0) {
                return .{ .invalid = "bash(argv, opts?) requires a non-empty executable in argv[0]" };
            }
            raw_argv_items = arr.items;
        },
        else => return .{ .invalid = "bash(commandOrArgv, opts?) requires a string command or non-empty string[] argv" },
    }

    var reasoning: []const u8 = "";
    var stdin_data: ?[]const u8 = null;
    var timeout_ms: ?u64 = null;
    var idle_timeout_ms: ?u64 = null;
    var wait_ms: ?u64 = null;

    if (args.len >= 2) {
        switch (args[1]) {
            .string => |reason_str| reasoning = reason_str,
            .null => {},
            .object => |obj| {
                if (obj.get("reasoning")) |value| {
                    if (value == .string) reasoning = value.string;
                }
                var background = false;
                if (obj.get("background")) |value| {
                    if (value != .bool) return .{ .invalid = "bash opts.background must be boolean" };
                    background = value.bool;
                }
                wait_ms = parseOptionalMsField(obj, "waitMs") catch
                    return .{ .invalid = "bash opts.waitMs must be a non-negative number" };
                if (obj.get("stdin")) |value| {
                    switch (value) {
                        .string => |stdin| stdin_data = stdin,
                        .null => {},
                        else => return .{ .invalid = "bash opts.stdin must be a string" },
                    }
                }
                timeout_ms = parseOptionalMsField(obj, "timeoutMs") catch
                    return .{ .invalid = "bash opts.timeoutMs must be a non-negative number" };
                idle_timeout_ms = parseOptionalMsField(obj, "idleTimeoutMs") catch
                    return .{ .invalid = "bash opts.idleTimeoutMs must be a non-negative number" };
                if (background) wait_ms = 0;
            },
            else => return .{ .invalid = "bash second argument must be an options object or string" },
        }
    }

    const target: BashTarget = if (raw_argv_items) |items| blk: {
        const argv = try allocator.alloc([]const u8, items.len);
        for (items, 0..) |item, i| argv[i] = item.string;
        break :blk .{ .argv = argv };
    } else .{ .shell = shell_command.? };

    return .{ .request = .{
        .target = target,
        .reasoning = std.mem.trim(u8, reasoning, " \t\r\n"),
        .stdin_data = stdin_data,
        .timeout_ms = timeout_ms,
        .idle_timeout_ms = idle_timeout_ms,
        .wait_ms = wait_ms,
    } };
}

fn argvSpawnExitCode(err: anyerror) ?i32 {
    return switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.NameTooLong,
        error.SymLinkLoop,
        error.BadPathName,
        => 127,
        error.AccessDenied,
        error.PermissionDenied,
        error.IsDir,
        error.InvalidExe,
        => 126,
        else => null,
    };
}

fn makeSpawnFailureResult(allocator: std.mem.Allocator, exe: []const u8, err: anyerror, exit_code: i32) error{OutOfMemory}!bash_mod.BashResult {
    const stdout = try allocator.dupe(u8, "");
    errdefer allocator.free(stdout);
    const stderr = try std.fmt.allocPrint(allocator, "{s}: {s}\n", .{ exe, @errorName(err) });
    return .{
        .exit_code = exit_code,
        .stdout = stdout,
        .stderr = stderr,
        .stderr_bytes = stderr.len,
        .output_hash = @splat(0),
    };
}

const RecallCall = struct {
    query: []const u8,
    limit: usize = 5,
    lineage_root_id: ?[]const u8 = null,
};

fn parseRecallCall(args: []const std.json.Value) union(enum) { request: RecallCall, invalid: []const u8 } {
    var request: RecallCall = .{
        .query = stringArg(args, 0) orelse return .{ .invalid = "recall(query, limit) requires a string query" },
    };
    if (args.len >= 2) {
        if (parsePositiveLimit(args[1])) |limit| {
            request.limit = limit;
        } else switch (args[1]) {
            .string, .null => {},
            else => return .{ .invalid = "recall limit must be a number" },
        }
    }
    if (args.len >= 3 and args[2] != .null) {
        if (args[2] != .object) return .{ .invalid = "recall options must be an object" };
        if (args[2].object.get("lineage_root_id")) |root_id| {
            if (root_id != .string or root_id.string.len == 0) {
                return .{ .invalid = "recall lineage_root_id must be a non-empty string" };
            }
            request.lineage_root_id = root_id.string;
        }
    }
    return .{ .request = request };
}

const McpSearchCall = struct {
    query: []const u8,
    server_filter: ?[]const u8 = null,
    limit: usize = 8,
};

fn parseMcpSearchCall(args: []const std.json.Value) union(enum) { request: McpSearchCall, invalid: []const u8 } {
    var request: McpSearchCall = .{
        .query = stringArg(args, 0) orelse return .{ .invalid = "mcp.search(query, opts?) requires a string query" },
    };
    if (args.len >= 2) {
        if (parsePositiveLimit(args[1])) |limit| {
            request.limit = limit;
        } else if (args[1] == .object) {
            const obj = args[1].object;
            if (obj.get("server")) |v| {
                if (v == .string and v.string.len > 0) request.server_filter = v.string;
            }
            if (obj.get("limit")) |v| {
                if (v == .integer) request.limit = if (v.integer > 0) @intCast(v.integer) else 0;
            }
        }
    }
    if (request.limit == 0) request.limit = 8;
    return .{ .request = request };
}

const CompletedCall = struct {
    id: u64,
    out: c.SimplexQjsCallOut,
};

const AsyncCallWorker = struct {
    id: u64,
    host: *HostContext,
    name: []u8,
    args_json: []u8,
    thread: ?std.Thread = null,

    fn run(self: *AsyncCallWorker) void {
        var out: c.SimplexQjsCallOut = .{};
        self.host.dispatchCall(self.name, self.args_json, &out);
        self.host.async_mutex.lockUncancelable(self.host.io);
        self.host.completed.appendAssumeCapacity(.{ .id = self.id, .out = out });
        self.host.async_cond.signal(self.host.io);
        self.host.async_mutex.unlock(self.host.io);
    }
};

const HostContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: HostOptions,
    local_cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    bash_calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    invoked_recall: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    journal_mutex: std.Io.Mutex = .init,
    observer_mutex: std.Io.Mutex = .init,
    hook_context_mutex: std.Io.Mutex = .init,
    hook_contexts: std.ArrayList(u8) = .empty,
    async_mutex: std.Io.Mutex = .init,
    async_cond: std.Io.Condition = .init,
    next_call_id: u64 = 1,
    workers: std.ArrayList(*AsyncCallWorker) = .empty,
    completed: std.ArrayList(CompletedCall) = .empty,

    fn deinit(self: *HostContext) void {
        self.cleanupAsync();
        self.workers.deinit(self.allocator);
        self.completed.deinit(self.allocator);
        self.hook_contexts.deinit(self.allocator);
    }

    fn resolveHookCwd(self: *const HostContext, buf: *[std.fs.max_path_bytes]u8) []const u8 {
        if (self.opts.journal) |j| return j.cwd;
        if (self.effectiveWorkspace()) |ws| {
            if (ws.realPath(self.io, buf)) |n| return buf[0..n] else |_| {}
        }
        return "";
    }

    fn effectiveBlobWorkspace(self: *const HostContext) ?std.Io.Dir {
        if (self.opts.journal) |journal| return journal.workspace;
        return self.opts.blob_workspace orelse self.effectiveWorkspace();
    }

    fn recordHookContext(self: *HostContext, decision: hooks_mod.GateDecision) void {
        const text = decision.additional_context orelse return;
        if (text.len == 0) return;
        self.hook_context_mutex.lockUncancelable(self.io);
        defer self.hook_context_mutex.unlock(self.io);
        if (self.hook_contexts.items.len > 0) {
            self.hook_contexts.appendSlice(self.allocator, "\n\n") catch return;
        }
        self.hook_contexts.appendSlice(self.allocator, text) catch {};
    }

    fn isCancelled(self: *HostContext) bool {
        if (self.local_cancelled.load(.acquire)) return true;
        if (self.opts.cancelled.load(.acquire)) {
            self.local_cancelled.store(true, .release);
            return true;
        }
        return false;
    }

    fn effectiveWorkspace(self: *const HostContext) ?std.Io.Dir {
        if (self.opts.workspace) |ws| return ws;
        if (self.opts.journal) |j| return j.execution_workspace;
        return null;
    }

    fn appendJournal(self: *HostContext, event: event_log.Event) event_log.WriteError!?event_log.Offset {
        const writer = self.opts.journal orelse return null;
        self.journal_mutex.lockUncancelable(self.io);
        defer self.journal_mutex.unlock(self.io);
        return try writer.append(event);
    }

    fn requireExecutionOffset(self: *HostContext, out: *c.SimplexQjsCallOut) error{Fatal}!?event_log.Offset {
        if (self.opts.journal == null) return null;
        return self.opts.execution_offset orelse {
            out.*.fatal_error = fatal_log_write;
            return error.Fatal;
        };
    }

    fn appendJournalOrFatal(self: *HostContext, event: event_log.Event, out: *c.SimplexQjsCallOut) error{Fatal}!?event_log.Offset {
        return self.appendJournal(event) catch {
            out.*.fatal_error = fatal_log_write;
            return error.Fatal;
        };
    }

    fn isCancelledCb(raw_ctx: ?*anyopaque) callconv(.c) bool {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        return self.isCancelled();
    }

    const NestedCardSpec = struct {
        tool_name: []const u8,
        reasoning: []const u8 = "",
        command: []const u8 = "",
        output: []const u8 = "",
        owned_reasoning: ?[]u8 = null,
        owned_output: ?[]u8 = null,
        state: tool_card_mod.ToolState,
        exit_code: ?i32 = null,
        started_at_ms: i64 = 0,
        elapsed_ms: u64 = 0,
    };

    fn buildNestedCard(self: *HostContext, spec: NestedCardSpec) error{OutOfMemory}!tools_mod.ToolCard {
        const tool_name = try self.allocator.dupe(u8, spec.tool_name);
        errdefer self.allocator.free(tool_name);
        const reasoning = spec.owned_reasoning orelse try self.allocator.dupe(u8, spec.reasoning);
        errdefer if (spec.owned_reasoning == null) self.allocator.free(reasoning);
        const command = try self.allocator.dupe(u8, spec.command);
        errdefer self.allocator.free(command);
        const output = spec.owned_output orelse try self.allocator.dupe(u8, spec.output);
        return .{
            .tool_name = tool_name,
            .reasoning = reasoning,
            .command = command,
            .output = output,
            .state = spec.state,
            .exit_code = spec.exit_code,
            .started_at_ms = spec.started_at_ms,
            .elapsed_ms = spec.elapsed_ms,
            .depth = 1,
        };
    }

    fn emitNestedCard(self: *HostContext, comptime phase: enum { started, finished }, spec: NestedCardSpec) void {
        const obs = self.opts.observer orelse {
            if (spec.owned_reasoning) |buf| self.allocator.free(buf);
            if (spec.owned_output) |buf| self.allocator.free(buf);
            return;
        };
        const card = self.buildNestedCard(spec) catch {
            if (spec.owned_reasoning) |buf| self.allocator.free(buf);
            if (spec.owned_output) |buf| self.allocator.free(buf);
            return;
        };
        self.observer_mutex.lockUncancelable(self.io);
        defer self.observer_mutex.unlock(self.io);
        switch (phase) {
            .started => obs.onToolStarted(obs.ctx, card),
            .finished => obs.onToolFinished(obs.ctx, card),
        }
    }

    fn emitNestedBashStart(self: *HostContext, command: []const u8, now_ms: i64) void {
        self.emitNestedCard(.started, .{
            .tool_name = "bash",
            .command = command,
            .state = .running,
            .started_at_ms = now_ms,
        });
    }

    fn emitNestedBashFinish(
        self: *HostContext,
        command: []const u8,
        bash_result: tools_mod.BashResult,
        elapsed_ms: u64,
    ) void {
        if (self.opts.observer == null) return;
        const out_copy = formatBashPreview(self.allocator, bash_result.stdout, bash_result.stderr) catch return;
        self.emitNestedCard(.finished, .{
            .tool_name = "bash",
            .command = command,
            .owned_output = out_copy,
            .state = if (bash_result.exit_code == 0) .success else .failed,
            .exit_code = bash_result.exit_code,
            .elapsed_ms = elapsed_ms,
        });
    }

    fn emitNestedRecallFinish(
        self: *HostContext,
        query: []const u8,
        hits: []const recall_mod.Hit,
        elapsed_ms: u64,
    ) void {
        if (self.opts.observer == null) return;
        const noun = if (hits.len == 1) "match" else "matches";
        const reason_copy = std.fmt.allocPrint(self.allocator, "recall \"{s}\" ({d} {s})", .{ query, hits.len, noun }) catch return;
        const out_copy = formatRecallPreview(self.allocator, query, hits) catch {
            self.allocator.free(reason_copy);
            return;
        };
        self.emitNestedCard(.finished, .{
            .tool_name = "recall",
            .owned_reasoning = reason_copy,
            .owned_output = out_copy,
            .state = .success,
            .elapsed_ms = elapsed_ms,
        });
    }

    fn freeCallOut(self: *HostContext, out: *c.SimplexQjsCallOut) void {
        if (out.json_ptr) |ptr| {
            self.allocator.free(ptr[0..out.json_len]);
            out.json_ptr = null;
            out.json_len = 0;
        }
        if (out.error_ptr) |ptr| {
            self.allocator.free(ptr[0..out.error_len]);
            out.error_ptr = null;
            out.error_len = 0;
        }
    }

    fn setCallError(self: *HostContext, out: *c.SimplexQjsCallOut, msg: []const u8, is_type_error: bool) void {
        const copy = self.allocator.dupe(u8, msg) catch {
            out.*.fatal_error = fatal_oom;
            return;
        };
        self.freeCallOut(out);
        out.*.error_ptr = copy.ptr;
        out.*.error_len = copy.len;
        out.*.is_type_error = is_type_error;
        out.*.fatal_error = fatal_none;
    }

    fn setCallErrorFmt(
        self: *HostContext,
        out: *c.SimplexQjsCallOut,
        comptime fmt: []const u8,
        args: anytype,
        fallback: []const u8,
    ) void {
        var msg_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, fmt, args) catch fallback;
        self.setCallError(out, msg, false);
    }

    fn setCallJson(self: *HostContext, out: *c.SimplexQjsCallOut, result: error{OutOfMemory}![]u8) void {
        const json = result catch {
            out.fatal_error = fatal_oom;
            return;
        };
        self.freeCallOut(out);
        out.*.json_ptr = json.ptr;
        out.*.json_len = json.len;
        out.*.fatal_error = fatal_none;
    }

    fn onCallFreeCb(raw_ctx: ?*anyopaque, out: *c.SimplexQjsCallOut) callconv(.c) void {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        self.freeCallOut(out);
    }

    fn dispatchCall(self: *HostContext, name: []const u8, args_json: []const u8, out: *c.SimplexQjsCallOut) void {
        if (self.isCancelled()) {
            out.*.fatal_error = fatal_cancelled;
            return;
        }

        if (self.opts.readonly and isMutatingHostCall(name)) {
            self.setCallError(out, "Readonly hats cannot run shell commands or mutate the workspace", false);
            return;
        }
        if (self.opts.inspection_only and isInspectionForbiddenCall(name)) {
            self.setCallError(out, "Prompt deepening is inspection-only: writeFile, jobs, MCP, and delegation tools are disabled", false);
            return;
        }
        if (self.opts.disable_recall and std.mem.eql(u8, name, "recall")) {
            self.setCallError(out, "recall() is disabled for evidence-only review workers", false);
            return;
        }

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, args_json, .{}) catch |err| {
            if (err == error.OutOfMemory) {
                out.*.fatal_error = fatal_oom;
            } else {
                self.setCallError(out, "invalid host call arguments", true);
            }
            return;
        };
        defer parsed.deinit();
        const args: []const std.json.Value = if (parsed.value == .array) parsed.value.array.items else &.{};

        if (std.mem.eql(u8, name, "bash")) {
            self.handleBash(args, out);
        } else if (std.mem.startsWith(u8, name, "jobs.")) {
            self.handleJobs(name["jobs.".len..], args, out);
        } else if (std.mem.eql(u8, name, "readFile")) {
            self.handleReadFile(args, out);
        } else if (std.mem.eql(u8, name, "writeFile")) {
            self.handleWriteFile(args, out);
        } else if (std.mem.eql(u8, name, "recall")) {
            self.handleRecall(args, out);
        } else if (std.mem.eql(u8, name, "mcp.servers")) {
            self.handleMcpServers(out);
        } else if (std.mem.eql(u8, name, "mcp.search")) {
            self.handleMcpSearch(args, out);
        } else if (std.mem.eql(u8, name, "mcp.describe")) {
            self.handleMcpDescribe(args, out);
        } else if (std.mem.eql(u8, name, "mcp.call")) {
            self.handleMcpCall(args, out);
        } else if (std.mem.eql(u8, name, "mcp.resources")) {
            self.handleMcpResourceOperation(args, out, false);
        } else if (std.mem.eql(u8, name, "mcp.readResource")) {
            self.handleMcpResourceOperation(args, out, true);
        } else if (std.mem.startsWith(u8, name, "delegate.")) {
            self.handleDelegate(name["delegate.".len..], args, out);
        } else {
            self.setCallError(out, "unknown host function", false);
        }
    }

    fn onCallCb(
        raw_ctx: ?*anyopaque,
        name_ptr: [*]const u8,
        name_len: usize,
        args_ptr: [*]const u8,
        args_len: usize,
        out: *c.SimplexQjsCallOut,
    ) callconv(.c) void {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        self.dispatchCall(name_ptr[0..name_len], args_ptr[0..args_len], out);
    }

    fn onCallStartCb(
        raw_ctx: ?*anyopaque,
        name_ptr: [*]const u8,
        name_len: usize,
        args_ptr: [*]const u8,
        args_len: usize,
        call_id_out: *u64,
        sync_err_out: *c.SimplexQjsCallOut,
    ) callconv(.c) bool {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        if (self.isCancelled()) {
            sync_err_out.*.fatal_error = fatal_cancelled;
            return false;
        }

        call_id_out.* = self.startAsyncCall(name_ptr[0..name_len], args_ptr[0..args_len]) catch |err| {
            switch (err) {
                error.OutOfMemory => sync_err_out.*.fatal_error = fatal_oom,
                error.WorkerSpawnFailed => self.setCallError(sync_err_out, "failed to spawn host worker thread", false),
            }
            return false;
        };
        return true;
    }

    fn startAsyncCall(self: *HostContext, name: []const u8, args_json: []const u8) error{ OutOfMemory, WorkerSpawnFailed }!u64 {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const args_copy = try self.allocator.dupe(u8, args_json);
        errdefer self.allocator.free(args_copy);
        const worker = try self.allocator.create(AsyncCallWorker);
        errdefer self.allocator.destroy(worker);

        {
            self.async_mutex.lockUncancelable(self.io);
            defer self.async_mutex.unlock(self.io);
            const max_worker_completions = self.workers.items.len + 1;
            try self.completed.ensureUnusedCapacity(self.allocator, max_worker_completions);
        }
        try self.workers.ensureUnusedCapacity(self.allocator, 1);

        const id = self.next_call_id;
        self.next_call_id += 1;
        worker.* = .{
            .id = id,
            .host = self,
            .name = name_copy,
            .args_json = args_copy,
        };
        worker.thread = std.Thread.spawn(.{}, AsyncCallWorker.run, .{worker}) catch return error.WorkerSpawnFailed;
        self.workers.appendAssumeCapacity(worker);
        return id;
    }

    fn onCallPollCb(
        raw_ctx: ?*anyopaque,
        timeout_ms: u32,
        call_id_out: *u64,
        out: *c.SimplexQjsCallOut,
    ) callconv(.c) bool {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        _ = self.isCancelled();
        self.async_mutex.lockUncancelable(self.io);
        defer self.async_mutex.unlock(self.io);
        if (self.completed.items.len == 0 and !self.isCancelled()) {
            self.async_cond.waitTimeout(self.io, &self.async_mutex, .{
                .duration = .{
                    .raw = .fromMilliseconds(@intCast(timeout_ms)),
                    .clock = .awake,
                },
            }) catch {};
            _ = self.isCancelled();
        }
        if (self.completed.items.len == 0) return false;
        const item = self.completed.orderedRemove(0);
        call_id_out.* = item.id;
        out.* = item.out;
        return true;
    }

    fn cleanupAsync(self: *HostContext) void {
        self.local_cancelled.store(true, .release);
        for (self.workers.items) |worker| {
            if (worker.thread) |thread| {
                thread.join();
                worker.thread = null;
            }
            self.allocator.free(worker.name);
            self.allocator.free(worker.args_json);
            self.allocator.destroy(worker);
        }
        self.workers.clearRetainingCapacity();

        self.async_mutex.lockUncancelable(self.io);
        for (self.completed.items) |*item| {
            self.freeCallOut(&item.out);
        }
        self.completed.clearRetainingCapacity();
        self.async_mutex.unlock(self.io);
    }

    fn onAbortPendingCb(raw_ctx: ?*anyopaque) callconv(.c) void {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        self.cleanupAsync();
    }

    fn handleBash(self: *HostContext, args: []const std.json.Value, out: *c.SimplexQjsCallOut) void {
        const parsed = parseBashCall(self.allocator, args) catch {
            out.*.fatal_error = fatal_oom;
            return;
        };
        const request = switch (parsed) {
            .request => |request| request,
            .invalid => |message| return self.setCallError(out, message, true),
        };
        defer request.deinit(self.allocator);

        const owned_preview: ?[]u8 = switch (request.target) {
            .shell => null,
            .argv => |argv| bash_mod.formatArgvPreview(self.allocator, argv) catch {
                out.*.fatal_error = fatal_oom;
                return;
            },
        };
        defer if (owned_preview) |preview| self.allocator.free(preview);

        const command: []const u8 = owned_preview orelse request.target.shell;
        const argv_opt: ?[]const []const u8 = switch (request.target) {
            .shell => null,
            .argv => |argv| argv,
        };
        const reasoning = request.reasoning;
        const started = std.Io.Clock.awake.now(self.io);

        if (self.opts.inspection_only and request.wait_ms != null) {
            self.setCallError(out, "Background bash jobs are disabled during prompt deepening", false);
            return;
        }
        const effective_timeout_ms: ?u64 = if (self.opts.inspection_only)
            @min(request.timeout_ms orelse 30_000, 30_000)
        else
            request.timeout_ms;

        if (self.opts.protect_assistant_files) {
            const protected = worker_guard.checkBashCommand(.{
                .allocator = self.allocator,
                .io = self.io,
                .workspace = self.effectiveWorkspace(),
                .assistant_state_dir = self.opts.assistant_state_dir orelse self.opts.blob_workspace,
                .environ_map = self.opts.environ_map,
            }, command, argv_opt) catch {
                out.*.fatal_error = fatal_oom;
                return;
            };
            if (protected) |match| {
                defer match.deinit(self.allocator);
                self.setCallErrorFmt(
                    out,
                    "Background workers cannot modify protected assistant/auth file '{s}'",
                    .{match.label},
                    "Background workers cannot modify protected assistant/auth files",
                );
                return;
            }
        }

        const exec_offset: ?event_log.Offset = self.requireExecutionOffset(out) catch return;

        var hook_decision: ?hooks_mod.GateDecision = null;
        defer if (hook_decision) |d| d.deinit(self.allocator);
        if (self.opts.hooks) |hooks_runner| {
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            const hook_cwd = self.resolveHookCwd(&cwd_buf);
            const decision = hooks_runner.checkBeforeBash(self.allocator, .{
                .command = command,
                .argv = argv_opt,
                .cwd = hook_cwd,
                .background = request.wait_ms != null and request.wait_ms.? == 0,
                .timeout_ms = effective_timeout_ms,
                .call_id = self.opts.call_id,
                .session_id = if (self.opts.journal) |j| j.currentSessionId() else "",
                .execution_offset = exec_offset,
                .journal = self.opts.journal,
                .blob_workspace = self.effectiveBlobWorkspace(),
            }, &self.local_cancelled) catch |err| switch (err) {
                error.Cancelled => {
                    out.*.fatal_error = fatal_cancelled;
                    return;
                },
                error.OutOfMemory => {
                    out.*.fatal_error = fatal_oom;
                    return;
                },
            };
            hook_decision = decision;
            self.recordHookContext(decision);
            if (!decision.allowed) {
                if (decision.reason) |reason| {
                    self.setCallErrorFmt(
                        out,
                        "before_bash hook denied command: {s}",
                        .{reason},
                        "before_bash hook denied command",
                    );
                } else {
                    self.setCallError(out, "before_bash hook denied command", false);
                }
                return;
            }
        }
        const hook_note: ?HookContextNote = if (hook_decision) |d| HookContextNote.fromDecision(d) else null;

        const call_offset: ?event_log.Offset = if (exec_offset) |exec_off|
            (self.appendJournalOrFatal(.{ .bash_call = .{
                .execution = exec_off,
                .command = command,
                .call_id = self.opts.call_id,
                .reasoning = if (reasoning.len > 0) reasoning else null,
                .cwd = self.opts.journal.?.cwd,
            } }, out) catch return).?
        else
            null;
        const opts: bash_mod.BashOptions = .{
            .workspace = self.effectiveWorkspace(),
            .blob_workspace = if (self.opts.journal) |journal| journal.workspace else self.opts.blob_workspace,
            .environ_map = self.opts.environ_map,
            .stdin_data = request.stdin_data,
            .timeout_ms = effective_timeout_ms,
            .idle_timeout_ms = request.idle_timeout_ms,
        };
        if (request.wait_ms) |wait_ms| {
            self.handleManagedBash(command, argv_opt, opts, call_offset, wait_ms, hook_note, out);
            return;
        }

        self.runForegroundBash(command, argv_opt, opts, call_offset, started, hook_note, out);
    }

    fn runForegroundBash(
        self: *HostContext,
        command: []const u8,
        argv_opt: ?[]const []const u8,
        opts: bash_mod.BashOptions,
        call_offset: ?event_log.Offset,
        started: std.Io.Timestamp,
        hook_note: ?HookContextNote,
        out: *c.SimplexQjsCallOut,
    ) void {
        self.emitNestedBashStart(command, started.toMilliseconds());
        const bash_result = blk: {
            if (argv_opt) |argv| {
                break :blk bash_mod.runArgv(
                    self.allocator,
                    self.io,
                    argv,
                    &self.local_cancelled,
                    opts,
                ) catch |err| switch (err) {
                    error.Cancelled => {
                        out.*.fatal_error = fatal_cancelled;
                        return;
                    },
                    error.OutOfMemory => {
                        out.*.fatal_error = fatal_oom;
                        return;
                    },
                    else => {
                        if (argvSpawnExitCode(err)) |exit_code| {
                            break :blk makeSpawnFailureResult(self.allocator, argv[0], err, exit_code) catch {
                                out.*.fatal_error = fatal_oom;
                                return;
                            };
                        }
                        out.*.fatal_error = fatal_bash_unknown;
                        return;
                    },
                };
            }
            break :blk tools_mod.runBashWithOptions(
                self.allocator,
                self.io,
                command,
                &self.local_cancelled,
                opts,
            ) catch |err| switch (err) {
                error.Cancelled => {
                    out.*.fatal_error = fatal_cancelled;
                    return;
                },
                error.OutOfMemory => {
                    out.*.fatal_error = fatal_oom;
                    return;
                },
                else => {
                    out.*.fatal_error = fatal_bash_unknown;
                    return;
                },
            };
        };
        defer bash_result.deinit(self.allocator);

        const elapsed_ms = elapsedSince(self.io, started);
        if (call_offset) |offset| {
            _ = self.appendJournalOrFatal(.{ .bash_result = .{
                .call = offset,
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
            } }, out) catch return;
        }

        self.emitNestedBashFinish(command, bash_result, elapsed_ms);
        _ = self.bash_calls.fetchAdd(1, .acq_rel);

        self.setCallJson(out, encodeBashResultJson(self.allocator, bash_result, hook_note));
    }

    fn handleManagedBash(
        self: *HostContext,
        command: []const u8,
        argv_opt: ?[]const []const u8,
        opts: bash_mod.BashOptions,
        call_offset: ?event_log.Offset,
        wait_ms: u64,
        hook_note: ?HookContextNote,
        out: *c.SimplexQjsCallOut,
    ) void {
        if (self.opts.job_bridge != null) {
            self.handleRemoteBash(command, argv_opt, opts, wait_ms, out);
            return;
        }
        const scope = self.opts.jobs.?;
        const started = std.Io.Clock.awake.now(self.io);
        const job = (if (argv_opt) |argv|
            scope.startArgv(command, argv, opts, call_offset)
        else
            scope.start(command, opts, call_offset)) catch |err| {
            self.setJobError(out, err);
            return;
        };
        defer job.markYielded(false);
        _ = self.bash_calls.fetchAdd(1, .acq_rel);
        while (wait_ms > 0) {
            if (self.isCancelled()) {
                job.stop.store(true, .release);
                out.*.fatal_error = fatal_cancelled;
                return;
            }
            if (job.info().state != .running) {
                const result = job.completedResult() orelse {
                    self.setCallError(out, "managed shell job failed", false);
                    return;
                };
                self.setCallJson(out, encodeBashResultJson(self.allocator, result, hook_note));
                return;
            }
            const elapsed = elapsedSince(self.io, started);
            if (elapsed >= wait_ms) break;
            self.io.sleep(.fromMilliseconds(@intCast(@min(10, wait_ms - elapsed))), .awake) catch {};
        }
        job.markYielded(true);
        self.setCallJson(out, std.json.Stringify.valueAlloc(self.allocator, job.info(), .{}));
    }

    fn handleRemoteBash(
        self: *HostContext,
        command: []const u8,
        argv_opt: ?[]const []const u8,
        opts: bash_mod.BashOptions,
        wait_ms: u64,
        out: *c.SimplexQjsCallOut,
    ) void {
        const request = std.json.Stringify.valueAlloc(self.allocator, JobStartRequest{
            .command = command,
            .argv = argv_opt,
            .stdin = opts.stdin_data,
            .timeout_ms = opts.timeout_ms,
            .idle_timeout_ms = opts.idle_timeout_ms,
            .background = wait_ms == 0,
        }, .{ .emit_null_optional_fields = false }) catch {
            out.fatal_error = fatal_oom;
            return;
        };
        defer self.allocator.free(request);
        const started = std.Io.Clock.awake.now(self.io);
        const reply = self.callJob("start", &.{.{ .string = request }}) catch |err| {
            self.setJobError(out, err);
            return;
        };
        _ = self.bash_calls.fetchAdd(1, .acq_rel);
        if (wait_ms == 0) {
            self.setCallJson(out, reply);
            return;
        }
        defer self.allocator.free(reply);
        const id = std.fmt.parseInt(u32, reply, 10) catch {
            self.setJobError(out, error.InvalidJobResponse);
            return;
        };
        self.waitForRemoteJob(id, started, wait_ms, out);
    }

    fn waitForRemoteJob(self: *HostContext, id: u32, started: std.Io.Timestamp, wait_ms: u64, out: *c.SimplexQjsCallOut) void {
        const args = [_]std.json.Value{.{ .integer = id }};
        var resolved = false;
        defer if (!resolved) {
            if (self.callJob("abortPending", &args)) |response| self.allocator.free(response) else |_| {}
        };
        while (true) {
            if (self.isCancelled()) {
                out.fatal_error = fatal_cancelled;
                return;
            }
            const response = self.callJob("result", &args) catch |err| {
                self.setJobError(out, err);
                return;
            };
            if (!std.mem.eql(u8, response, "null")) {
                resolved = true;
                self.setCallJson(out, response);
                return;
            }
            self.allocator.free(response);
            const elapsed = elapsedSince(self.io, started);
            if (elapsed >= wait_ms) break;
            self.io.sleep(.fromMilliseconds(@intCast(@min(15, wait_ms - elapsed))), .awake) catch {};
        }
        const response = self.callJob("yield", &args) catch |err| {
            self.setJobError(out, err);
            return;
        };
        resolved = true;
        self.setCallJson(out, response);
    }

    fn setJobError(self: *HostContext, out: *c.SimplexQjsCallOut, err: anyerror) void {
        switch (err) {
            error.OutOfMemory => out.fatal_error = fatal_oom,
            error.Cancelled => out.fatal_error = fatal_cancelled,
            else => self.setCallError(out, @errorName(err), false),
        }
    }

    fn handleJobs(self: *HostContext, method: []const u8, args: []const std.json.Value, out: *c.SimplexQjsCallOut) void {
        if (self.opts.job_bridge) |bridge| {
            const reply = bridge.onCall(bridge.ctx, self.allocator, method, args) catch {
                out.fatal_error = fatal_oom;
                return;
            };
            switch (reply) {
                .json => |json| self.setCallJson(out, json),
                .err => |err| {
                    defer self.allocator.free(err.message);
                    self.setCallError(out, err.message, err.is_type_error);
                },
                .started => unreachable,
            }
            return;
        }
        const json = jobOperation(self.allocator, self.opts.jobs.?, method, args) catch |err| {
            self.setJobError(out, err);
            return;
        };
        self.setCallJson(out, json);
    }

    fn callJob(self: *HostContext, method: []const u8, args: []const std.json.Value) ![]u8 {
        if (self.opts.job_bridge) |bridge| {
            const result = try bridge.onCall(bridge.ctx, self.allocator, method, args);
            return switch (result) {
                .json => |json| json,
                .err => |err| {
                    defer self.allocator.free(err.message);
                    return error.JobBridgeFailed;
                },
                .started => unreachable,
            };
        }
        unreachable;
    }

    fn handleReadFile(self: *HostContext, args: []const std.json.Value, out: *c.SimplexQjsCallOut) void {
        const path = nonEmptyStringArg(args, 0) orelse
            return self.setCallError(out, "readFile(path) requires a non-empty string path", true);
        const blob_workspace = if (self.opts.journal) |journal| journal.workspace else self.opts.blob_workspace;
        const base_dir = (if (event_log.isValidBlobPath(path)) blob_workspace else null) orelse self.effectiveWorkspace() orelse std.Io.Dir.cwd();
        const file = (if (std.fs.path.isAbsolute(path))
            std.Io.Dir.openFileAbsolute(self.io, path, .{})
        else
            base_dir.openFile(self.io, path, .{})) catch |err| {
            self.setCallErrorFmt(out, "readFile failed for {s}: {s}", .{ path, @errorName(err) }, "readFile failed");
            return;
        };
        defer file.close(self.io);

        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(self.allocator);
        var read_buf: [8192]u8 = undefined;
        var reader = file.reader(self.io, &read_buf);
        while (content.items.len < tools_mod.max_memory_capture_bytes) {
            const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => {
                    self.setCallError(out, "readFile read error", false);
                    return;
                },
            };
            const room = tools_mod.max_memory_capture_bytes - content.items.len;
            const take = @min(chunk.len, room);
            content.appendSlice(self.allocator, chunk[0..take]) catch {
                out.*.fatal_error = fatal_oom;
                return;
            };
            reader.interface.toss(take);
            if (take < chunk.len) break;
        }

        const safe = event_log.sanitizeUtf8Alloc(self.allocator, content.items) catch {
            out.*.fatal_error = fatal_oom;
            return;
        };
        defer self.allocator.free(safe);

        self.setCallJson(out, std.json.Stringify.valueAlloc(self.allocator, safe, .{}));
    }

    fn handleWriteFile(self: *HostContext, args: []const std.json.Value, out: *c.SimplexQjsCallOut) void {
        const message = "writeFile(path, content) requires string path and content";
        const path = nonEmptyStringArg(args, 0) orelse return self.setCallError(out, message, true);
        const content = stringArg(args, 1) orelse return self.setCallError(out, message, true);
        const base_dir = self.effectiveWorkspace() orelse std.Io.Dir.cwd();
        const is_abs = std.fs.path.isAbsolute(path);

        if (self.opts.protect_assistant_files) {
            const protected = worker_guard.checkWritePath(.{
                .allocator = self.allocator,
                .io = self.io,
                .workspace = self.effectiveWorkspace(),
                .assistant_state_dir = self.opts.assistant_state_dir orelse self.opts.blob_workspace,
                .environ_map = self.opts.environ_map,
            }, path) catch {
                out.*.fatal_error = fatal_oom;
                return;
            };
            if (protected) |match| {
                defer match.deinit(self.allocator);
                self.setCallErrorFmt(
                    out,
                    "Background workers cannot modify protected assistant/auth file '{s}'",
                    .{match.label},
                    "Background workers cannot modify protected assistant/auth files",
                );
                return;
            }
        }

        var hook_decision: ?hooks_mod.GateDecision = null;
        defer if (hook_decision) |d| d.deinit(self.allocator);
        if (self.opts.hooks) |hooks_runner| {
            const exec_offset: ?event_log.Offset = self.requireExecutionOffset(out) catch return;
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            const hook_cwd = self.resolveHookCwd(&cwd_buf);
            var resolved_owned: ?[]u8 = null;
            defer if (resolved_owned) |rp| self.allocator.free(rp);
            const resolved_path: []const u8 = blk: {
                if (is_abs) {
                    resolved_owned = std.fs.path.resolve(self.allocator, &.{path}) catch null;
                } else if (hook_cwd.len > 0) {
                    resolved_owned = std.fs.path.resolve(self.allocator, &.{ hook_cwd, path }) catch null;
                } else {
                    resolved_owned = std.fs.path.resolve(self.allocator, &.{path}) catch null;
                }
                break :blk resolved_owned orelse path;
            };

            const decision = hooks_runner.checkBeforeWrite(self.allocator, .{
                .path = path,
                .resolved_path = resolved_path,
                .content = content,
                .cwd = hook_cwd,
                .call_id = self.opts.call_id,
                .session_id = if (self.opts.journal) |j| j.currentSessionId() else "",
                .execution_offset = exec_offset,
                .journal = self.opts.journal,
                .blob_workspace = self.effectiveBlobWorkspace(),
            }, &self.local_cancelled) catch |err| switch (err) {
                error.Cancelled => {
                    out.*.fatal_error = fatal_cancelled;
                    return;
                },
                error.OutOfMemory => {
                    out.*.fatal_error = fatal_oom;
                    return;
                },
            };
            hook_decision = decision;
            self.recordHookContext(decision);
            if (!decision.allowed) {
                if (decision.reason) |reason| {
                    self.setCallErrorFmt(
                        out,
                        "before_write hook denied write: {s}",
                        .{reason},
                        "before_write hook denied write",
                    );
                } else {
                    self.setCallError(out, "before_write hook denied write", false);
                }
                return;
            }
        }
        const hook_note: ?HookContextNote = if (hook_decision) |d| HookContextNote.fromDecision(d) else null;

        if (std.fs.path.dirname(path)) |parent| {
            if (parent.len > 0) {
                const mkdir_dir = if (is_abs) std.Io.Dir.cwd() else base_dir;
                mkdir_dir.createDirPath(self.io, parent) catch |err| {
                    self.setCallErrorFmt(out, "writeFile mkdir failed for {s}: {s}", .{ parent, @errorName(err) }, "writeFile mkdir failed");
                    return;
                };
            }
        }

        const file = (if (is_abs)
            std.Io.Dir.createFileAbsolute(self.io, path, .{ .truncate = true })
        else
            base_dir.createFile(self.io, path, .{ .truncate = true })) catch |err| {
            self.setCallErrorFmt(out, "writeFile failed for {s}: {s}", .{ path, @errorName(err) }, "writeFile failed");
            return;
        };
        defer file.close(self.io);

        var write_buf: [4096]u8 = undefined;
        var writer = file.writer(self.io, &write_buf);
        writer.interface.writeAll(content) catch {
            self.setCallError(out, "writeFile write error", false);
            return;
        };
        writer.interface.flush() catch {
            self.setCallError(out, "writeFile flush error", false);
            return;
        };

        self.setCallJson(out, encodeWriteFileJson(self.allocator, content.len, hook_note));
    }

    fn handleRecall(self: *HostContext, args: []const std.json.Value, out: *c.SimplexQjsCallOut) void {
        const request = switch (parseRecallCall(args)) {
            .request => |request| request,
            .invalid => |message| return self.setCallError(out, message, true),
        };
        const started = std.Io.Clock.awake.now(self.io);

        const recall_workspace = if (self.opts.journal) |journal| journal.workspace else self.effectiveWorkspace();
        const ws = self.opts.recall_workspace orelse recall_workspace orelse {
            self.setCallError(out, "recall workspace is unavailable", false);
            return;
        };

        const call_offset: ?event_log.Offset = if (self.requireExecutionOffset(out) catch return) |exec_off|
            (self.appendJournalOrFatal(.{ .recall_call = .{
                .execution = exec_off,
                .query = request.query,
                .limit = request.limit,
                .lineage_root_id = request.lineage_root_id,
            } }, out) catch return).?
        else
            null;

        const hits = recall_mod.search(self.allocator, self.io, ws, .{
            .query = request.query,
            .limit = request.limit,
            .lineage_root_id = request.lineage_root_id,
        }) catch |err| {
            if (err == error.OutOfMemory) {
                out.*.fatal_error = fatal_oom;
                return;
            }
            self.setCallErrorFmt(out, "recall failed: {s}", .{@errorName(err)}, "recall failed");
            return;
        };
        defer {
            for (hits) |h| h.deinit(self.allocator);
            self.allocator.free(hits);
        }

        const elapsed_ms = elapsedSince(self.io, started);
        if (call_offset) |offset| {
            const hit_offsets = self.allocator.alloc(event_log.Offset, hits.len) catch {
                out.*.fatal_error = fatal_oom;
                return;
            };
            defer self.allocator.free(hit_offsets);
            for (hits, 0..) |h, idx| hit_offsets[idx] = h.offset;
            _ = self.appendJournalOrFatal(.{ .recall_result = .{
                .call = offset,
                .mode = .lexical,
                .hit_offsets = hit_offsets,
                .elapsed_ms = elapsed_ms,
            } }, out) catch return;
        }

        const encoded = encodeRecallHitsJson(self.allocator, hits) catch {
            out.*.fatal_error = fatal_oom;
            return;
        };
        self.emitNestedRecallFinish(request.query, hits, elapsed_ms);
        self.invoked_recall.store(true, .release);
        self.setCallJson(out, encoded);
    }

    fn emitNestedMcpStart(self: *HostContext, server: []const u8, tool: []const u8, args_json: []const u8, now_ms: i64) void {
        if (self.opts.observer == null) return;
        const cmd = formatMcpCommandLabel(self.allocator, server, tool, args_json) catch return;
        defer self.allocator.free(cmd);
        self.emitNestedCard(.started, .{
            .tool_name = "mcp",
            .command = cmd,
            .state = .running,
            .started_at_ms = now_ms,
        });
    }

    fn emitNestedMcpFinish(self: *HostContext, server: []const u8, tool: []const u8, args_json: []const u8, ok: bool, text: []const u8, elapsed_ms: u64) void {
        if (self.opts.observer == null) return;
        const cmd = formatMcpCommandLabel(self.allocator, server, tool, args_json) catch return;
        defer self.allocator.free(cmd);
        const out_copy = self.allocator.dupe(u8, std.mem.trimEnd(u8, text, "\r\n")) catch return;
        self.emitNestedCard(.finished, .{
            .tool_name = "mcp",
            .command = cmd,
            .owned_output = out_copy,
            .state = if (ok) .success else .failed,
            .elapsed_ms = elapsed_ms,
        });
    }

    fn emitForegroundDelegateCard(self: *HostContext, method: []const u8, args: []const std.json.Value, ok: bool, detail: []const u8) void {
        const obs = self.opts.observer orelse return;
        if (obs.onDelegationQueued == null) return;
        const show = std.mem.eql(u8, method, "steer") or
            std.mem.eql(u8, method, "answer") or
            std.mem.eql(u8, method, "done") or
            std.mem.eql(u8, method, "cancel") or
            std.mem.eql(u8, method, "wakeNow") or
            std.mem.eql(u8, method, "snooze");
        if (!show) return;
        const target = stringArg(args, 0) orelse "";
        const cmd = if (target.len > 0)
            std.fmt.allocPrint(self.allocator, "delegate.{s} {s}", .{ method, target }) catch return
        else
            std.fmt.allocPrint(self.allocator, "delegate.{s}", .{method}) catch return;
        defer self.allocator.free(cmd);
        const clipped_detail = detail[0..@min(detail.len, 240)];
        const out_copy = self.allocator.dupe(u8, clipped_detail) catch return;
        self.emitNestedCard(.finished, .{
            .tool_name = "delegate",
            .command = cmd,
            .owned_output = out_copy,
            .state = if (ok) .success else .failed,
            .elapsed_ms = 0,
        });
    }

    fn handleDelegate(self: *HostContext, method: []const u8, args: []const std.json.Value, out: *c.SimplexQjsCallOut) void {
        const bridge = self.opts.delegation orelse {
            self.setCallError(out, "Assistant mode is not enabled", false);
            return;
        };
        const result = bridge.onCall(bridge.ctx, self.allocator, method, args) catch {
            out.*.fatal_error = fatal_oom;
            return;
        };
        switch (result) {
            .json => |buf| {
                self.emitForegroundDelegateCard(method, args, true, buf);
                self.setCallJson(out, buf);
            },
            .started => |started| {
                defer started.queued.deinit(self.allocator);
                if (self.opts.observer) |obs| {
                    if (obs.onDelegationQueued) |notify| {
                        if (self.opts.journal != null) {
                            if (self.opts.execution_offset) |exec_off| {
                                _ = self.appendJournalOrFatal(.{ .delegation_queued = .{
                                    .execution = exec_off,
                                    .queued = started.queued,
                                    .lineage = .{ .delegation_id = started.queued.id, .lineage_root_id = started.queued.id },
                                } }, out) catch {
                                    self.allocator.free(started.json);
                                    return;
                                };
                            }
                        }
                        self.observer_mutex.lockUncancelable(self.io);
                        defer self.observer_mutex.unlock(self.io);
                        notify(obs.ctx, started.queued);
                    }
                }
                self.setCallJson(out, started.json);
            },
            .err => |e| {
                defer self.allocator.free(e.message);
                self.emitForegroundDelegateCard(method, args, false, e.message);
                self.setCallError(out, e.message, e.is_type_error);
            },
        }
    }

    fn handleMcpServers(self: *HostContext, out: *c.SimplexQjsCallOut) void {
        const mgr = self.opts.mcp orelse {
            self.setCallJson(out, self.allocator.dupe(u8, "[]"));
            return;
        };
        const list = mgr.serversSummary(self.allocator) catch {
            out.*.fatal_error = fatal_oom;
            return;
        };
        defer {
            for (list) |s| s.deinit(self.allocator);
            self.allocator.free(list);
        }
        self.setCallJson(out, encodeMcpServersJson(self.allocator, list));
    }

    fn handleMcpSearch(self: *HostContext, args: []const std.json.Value, out: *c.SimplexQjsCallOut) void {
        const request = switch (parseMcpSearchCall(args)) {
            .request => |request| request,
            .invalid => |message| return self.setCallError(out, message, true),
        };
        const mgr = self.opts.mcp orelse {
            self.setCallJson(out, self.allocator.dupe(u8, "[]"));
            return;
        };
        const hits = mgr.search(self.allocator, request.query, request.server_filter, request.limit) catch {
            out.*.fatal_error = fatal_oom;
            return;
        };
        defer {
            for (hits) |h| h.deinit(self.allocator);
            self.allocator.free(hits);
        }
        self.setCallJson(out, encodeMcpSearchJson(self.allocator, hits));
    }

    fn handleMcpDescribe(self: *HostContext, args: []const std.json.Value, out: *c.SimplexQjsCallOut) void {
        const message = "mcp.describe(server, tool) requires string server and tool names";
        const server = stringArg(args, 0) orelse return self.setCallError(out, message, true);
        const tool = stringArg(args, 1) orelse return self.setCallError(out, message, true);
        const mgr = self.opts.mcp orelse {
            self.setCallError(out, "No MCP servers configured", false);
            return;
        };
        const desc = mgr.describe(self.allocator, server, tool, &self.local_cancelled) catch |err| switch (err) {
            error.Cancelled => {
                out.*.fatal_error = fatal_cancelled;
                return;
            },
            error.OutOfMemory => {
                out.*.fatal_error = fatal_oom;
                return;
            },
            else => {
                self.setCallErrorFmt(out, "mcp.describe({s}.{s}) failed: {s}", .{ server, tool, @errorName(err) }, "mcp.describe failed");
                return;
            },
        };
        defer desc.deinit(self.allocator);
        self.setCallJson(out, encodeMcpDescribeJson(self.allocator, desc));
    }

    fn handleMcpCall(self: *HostContext, args: []const std.json.Value, out: *c.SimplexQjsCallOut) void {
        const message = "mcp.call(server, tool, args?) requires string server and tool names";
        const server = stringArg(args, 0) orelse return self.setCallError(out, message, true);
        const tool = stringArg(args, 1) orelse return self.setCallError(out, message, true);
        var owned_args: ?[]u8 = null;
        defer if (owned_args) |buf| self.allocator.free(buf);
        const args_json: []const u8 = if (args.len >= 3 and args[2] != .null) blk: {
            if (args[2] == .string) break :blk args[2].string;
            owned_args = std.json.Stringify.valueAlloc(self.allocator, args[2], .{}) catch {
                out.*.fatal_error = fatal_oom;
                return;
            };
            break :blk owned_args.?;
        } else "{}";

        var hook_decision: ?hooks_mod.GateDecision = null;
        defer if (hook_decision) |d| d.deinit(self.allocator);
        if (self.opts.hooks) |hooks_runner| {
            const exec_offset: ?event_log.Offset = self.requireExecutionOffset(out) catch return;
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            const hook_cwd = self.resolveHookCwd(&cwd_buf);
            const decision = hooks_runner.checkBeforeMcp(self.allocator, .{
                .server = server,
                .tool = tool,
                .arguments_json = args_json,
                .cwd = hook_cwd,
                .call_id = self.opts.call_id,
                .session_id = if (self.opts.journal) |j| j.currentSessionId() else "",
                .execution_offset = exec_offset,
                .journal = self.opts.journal,
                .blob_workspace = self.effectiveBlobWorkspace(),
            }, &self.local_cancelled) catch |err| switch (err) {
                error.Cancelled => {
                    out.*.fatal_error = fatal_cancelled;
                    return;
                },
                error.OutOfMemory => {
                    out.*.fatal_error = fatal_oom;
                    return;
                },
            };
            hook_decision = decision;
            self.recordHookContext(decision);
            if (!decision.allowed) {
                if (decision.reason) |reason| {
                    self.setCallErrorFmt(
                        out,
                        "before_mcp hook denied call: {s}",
                        .{reason},
                        "before_mcp hook denied call",
                    );
                } else {
                    self.setCallError(out, "before_mcp hook denied call", false);
                }
                return;
            }
        }
        const hook_note: ?HookContextNote = if (hook_decision) |d| HookContextNote.fromDecision(d) else null;

        self.runMcpOperation(server, .{ .tool = .{ .name = tool, .arguments_json = args_json } }, hook_note, out);
    }

    fn handleMcpResourceOperation(self: *HostContext, args: []const std.json.Value, out: *c.SimplexQjsCallOut, read: bool) void {
        const message = if (read)
            "mcp.readResource(server, uri) requires non-empty server and URI strings"
        else
            "mcp.resources(server?) requires a non-empty server string when specified";
        const expected_args: usize = if (read) 2 else 1;
        if (args.len != expected_args) return self.setCallError(out, message, true);
        const server = nonEmptyStringArg(args, 0) orelse return self.setCallError(out, message, true);

        if (read) {
            const uri = nonEmptyStringArg(args, 1) orelse return self.setCallError(out, message, true);
            self.runMcpOperation(server, .{ .read_resource = uri }, null, out);
        } else {
            self.runMcpOperation(server, .list_resources, null, out);
        }
    }

    fn runMcpOperation(self: *HostContext, server: []const u8, operation: mcp_manager.Operation, hook_note: ?HookContextNote, out: *c.SimplexQjsCallOut) void {
        const mgr = self.opts.mcp orelse {
            self.setCallError(out, "No MCP servers configured", false);
            return;
        };
        const label = operation.label();
        const args_json = if (operation == .tool) operation.tool.arguments_json else "{}";
        const started = std.Io.Clock.awake.now(self.io);
        const call_offset: ?event_log.Offset = if (self.requireExecutionOffset(out) catch return) |exec_off|
            (self.appendJournalOrFatal(.{ .mcp_call = .{
                .execution = exec_off,
                .server = server,
                .tool = label,
                .arguments_json = args_json,
                .call_id = self.opts.call_id,
            } }, out) catch return).?
        else
            null;

        self.emitNestedMcpStart(server, label, args_json, started.toMilliseconds());

        const outcome = mgr.runOperation(self.allocator, server, operation, &self.local_cancelled) catch |err| switch (err) {
            error.Cancelled => {
                out.*.fatal_error = fatal_cancelled;
                return;
            },
            error.OutOfMemory => {
                out.*.fatal_error = fatal_oom;
                return;
            },
            else => {
                var buf: [192]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "MCP {s}.{s} failed: {s}", .{ server, label, @errorName(err) }) catch @errorName(err);
                const elapsed_ms = elapsedSince(self.io, started);
                if (call_offset) |offset| {
                    _ = self.appendJournalOrFatal(.{ .mcp_result = .{
                        .call = offset,
                        .ok = false,
                        .is_error = true,
                        .text = msg,
                        .text_bytes = msg.len,
                        .elapsed_ms = elapsed_ms,
                        .failure_kind = mcp_manager.failureKind(err),
                    } }, out) catch return;
                }
                self.emitNestedMcpFinish(server, label, args_json, false, msg, elapsed_ms);
                self.setCallError(out, msg, false);
                return;
            },
        };
        defer outcome.deinit(self.allocator);

        if (call_offset) |offset| {
            _ = self.appendJournalOrFatal(.{ .mcp_result = .{
                .call = offset,
                .ok = outcome.ok,
                .is_error = outcome.is_error,
                .failure_kind = outcome.failure_kind,
                .text = outcome.text,
                .text_bytes = outcome.text_bytes,
                .text_blob = outcome.text_blob,
                .text_truncated = outcome.text_truncated,
                .elapsed_ms = outcome.elapsed_ms,
            } }, out) catch return;
        }

        self.emitNestedMcpFinish(server, label, args_json, outcome.ok, outcome.text, outcome.elapsed_ms);

        if (operation == .list_resources) {
            if (!outcome.ok) {
                self.setCallError(out, outcome.text, false);
                return;
            }
            self.setCallJson(out, self.allocator.dupe(u8, outcome.content_json));
            return;
        }

        self.setCallJson(out, encodeMcpCallJson(self.allocator, outcome, operation == .read_resource, hook_note));
    }
};

const JobStartRequest = struct {
    command: []const u8,
    argv: ?[]const []const u8 = null,
    stdin: ?[]const u8 = null,
    timeout_ms: ?u64 = null,
    idle_timeout_ms: ?u64 = null,
    background: bool,
};

pub fn startJobRpc(allocator: std.mem.Allocator, scope: *bash_mod.JobScope, base_opts: bash_mod.BashOptions, args: []const std.json.Value) ![]u8 {
    if (args.len != 1 or args[0] != .string) return error.InvalidJobArguments;
    const request = try std.json.parseFromSlice(JobStartRequest, allocator, args[0].string, .{});
    defer request.deinit();
    var opts = base_opts;
    opts.stdin_data = request.value.stdin;
    opts.timeout_ms = request.value.timeout_ms;
    opts.idle_timeout_ms = request.value.idle_timeout_ms;
    const job = if (request.value.argv) |argv| blk: {
        if (argv.len == 0 or argv[0].len == 0) return error.InvalidJobArguments;
        for (argv) |arg| {
            if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidJobArguments;
        }
        break :blk try scope.startArgv(request.value.command, argv, opts, null);
    } else try scope.start(request.value.command, opts, null);
    errdefer {
        job.stop.store(true, .release);
        job.markYielded(false);
    }
    if (request.value.background) {
        job.markYielded(true);
        return std.json.Stringify.valueAlloc(allocator, job.info(), .{});
    }
    return std.json.Stringify.valueAlloc(allocator, job.id, .{});
}

pub fn jobOperation(allocator: std.mem.Allocator, scope: *bash_mod.JobScope, method: []const u8, args: []const std.json.Value) ![]u8 {
    if (std.mem.eql(u8, method, "list")) return scope.listJson(allocator);
    if (args.len == 0 or args[0] != .integer or args[0].integer <= 0 or args[0].integer > std.math.maxInt(u32)) return error.InvalidJobId;
    const id: u32 = @intCast(args[0].integer);
    if (std.mem.eql(u8, method, "result")) {
        const job = try scope.getPending(id);
        const info = job.info();
        if (info.state == .running) return allocator.dupe(u8, "null");
        job.markYielded(false);
        const result = job.completedResult() orelse return error.JobFailed;
        return encodeBashResultJson(allocator, result, null);
    }
    if (std.mem.eql(u8, method, "yield")) {
        const job = try scope.getPending(id);
        job.markYielded(true);
        return std.json.Stringify.valueAlloc(allocator, job.info(), .{});
    }
    if (std.mem.eql(u8, method, "abortPending")) {
        const job = try scope.getPending(id);
        job.stop.store(true, .release);
        job.markYielded(false);
        return allocator.dupe(u8, "null");
    }
    const job = try scope.get(id);
    if (std.mem.eql(u8, method, "tail")) {
        var limit: usize = 4096;
        if (args.len > 1) {
            if (args[1] != .integer or args[1].integer < 0 or args[1].integer > 16 * 1024) return error.InvalidJobTailLimit;
            limit = @intCast(args[1].integer);
        }
        return job.tailJson(allocator, limit);
    }
    if (std.mem.eql(u8, method, "send")) {
        const data = stringArg(args, 1) orelse return error.InvalidJobInput;
        if (args.len > 2 and args[2] != .bool) return error.InvalidJobInput;
        try job.send(data, args.len > 2 and args[2].bool);
    } else if (std.mem.eql(u8, method, "kill")) {
        job.stop.store(true, .release);
        while (job.info().state == .running) {
            scope.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    } else if (!std.mem.eql(u8, method, "status")) return error.UnknownJobOperation;
    return std.json.Stringify.valueAlloc(allocator, job.info(), .{});
}

pub const job_card_prefix = "bash job #";

pub fn makeJobCompletionCard(allocator: std.mem.Allocator, info: bash_mod.JobInfo, result: ?bash_mod.BashResult, elapsed_ms: u64) !tools_mod.ToolCard {
    const name = try std.fmt.allocPrint(allocator, job_card_prefix ++ "{d}", .{info.jobId});
    errdefer allocator.free(name);
    const command = try std.fmt.allocPrint(allocator, "Job #{d} {s}: {s}", .{ info.jobId, @tagName(info.state), info.command });
    errdefer allocator.free(command);
    const output = if (result) |res| try formatBashPreview(allocator, res.stdout, res.stderr) else try allocator.dupe(u8, "");
    return .{
        .tool_name = name,
        .reasoning = "",
        .command = command,
        .output = output,
        .state = if (info.exitCode == 0) .success else .failed,
        .exit_code = info.exitCode,
        .started_at_ms = 0,
        .elapsed_ms = elapsed_ms,
    };
}

const HookContextNote = struct {
    text: []const u8,
    blob: ?[]const u8 = null,
    truncated: bool = false,

    fn fromDecision(decision: hooks_mod.GateDecision) ?HookContextNote {
        const text = decision.additional_context orelse return null;
        if (text.len == 0) return null;
        return .{
            .text = text,
            .blob = decision.additional_context_blob,
            .truncated = decision.additional_context_truncated,
        };
    }

    fn writeOptionalFields(self: HookContextNote, jw: *std.json.Stringify) error{OutOfMemory}!void {
        jw.objectField("additionalContext") catch return error.OutOfMemory;
        jw.write(self.text) catch return error.OutOfMemory;
        if (self.blob) |b| {
            jw.objectField("additionalContextBlob") catch return error.OutOfMemory;
            jw.write(b) catch return error.OutOfMemory;
        }
        if (self.truncated) {
            jw.objectField("additionalContextTruncated") catch return error.OutOfMemory;
            jw.write(true) catch return error.OutOfMemory;
        }
    }
};

fn encodeWriteFileJson(allocator: std.mem.Allocator, bytes_written: usize, hook_note: ?HookContextNote) error{OutOfMemory}![]u8 {
    if (hook_note == null) {
        return std.fmt.allocPrint(allocator, "{{\"bytesWritten\":{d}}}", .{bytes_written});
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("bytesWritten") catch return error.OutOfMemory;
    jw.write(bytes_written) catch return error.OutOfMemory;
    try hook_note.?.writeOptionalFields(&jw);
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encodeBashResultJson(allocator: std.mem.Allocator, res: tools_mod.BashResult, hook_note: ?HookContextNote) error{OutOfMemory}![]u8 {
    const clean_out = try event_log.sanitizeUtf8Alloc(allocator, res.stdout);
    defer allocator.free(clean_out);
    const clean_err = try event_log.sanitizeUtf8Alloc(allocator, res.stderr);
    defer allocator.free(clean_err);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("exitCode") catch return error.OutOfMemory;
    jw.write(res.exit_code) catch return error.OutOfMemory;
    jw.objectField("timedOut") catch return error.OutOfMemory;
    jw.write(res.timed_out) catch return error.OutOfMemory;
    jw.objectField("timeoutReason") catch return error.OutOfMemory;
    jw.write(if (res.timeout_reason) |reason| reason.name() else null) catch return error.OutOfMemory;
    jw.objectField("stdout") catch return error.OutOfMemory;
    jw.write(clean_out) catch return error.OutOfMemory;
    jw.objectField("stderr") catch return error.OutOfMemory;
    jw.write(clean_err) catch return error.OutOfMemory;
    jw.objectField("stdoutBytes") catch return error.OutOfMemory;
    jw.write(res.stdout_bytes) catch return error.OutOfMemory;
    jw.objectField("stderrBytes") catch return error.OutOfMemory;
    jw.write(res.stderr_bytes) catch return error.OutOfMemory;
    jw.objectField("stdoutTruncated") catch return error.OutOfMemory;
    jw.write(res.stdout_truncated) catch return error.OutOfMemory;
    jw.objectField("stderrTruncated") catch return error.OutOfMemory;
    jw.write(res.stderr_truncated) catch return error.OutOfMemory;
    jw.objectField("stdoutBlob") catch return error.OutOfMemory;
    jw.write(res.stdout_blob) catch return error.OutOfMemory;
    jw.objectField("stderrBlob") catch return error.OutOfMemory;
    jw.write(res.stderr_blob) catch return error.OutOfMemory;
    if (hook_note) |note| try note.writeOptionalFields(&jw);
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn formatMcpCommandLabel(allocator: std.mem.Allocator, server: []const u8, tool: []const u8, args_json: []const u8) error{OutOfMemory}![]u8 {
    const trimmed = std.mem.trim(u8, args_json, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "{}")) {
        return std.fmt.allocPrint(allocator, "{s}.{s}", .{ server, tool });
    }
    return std.fmt.allocPrint(allocator, "{s}.{s} {s}", .{ server, tool, trimmed });
}

fn encodeMcpServersJson(allocator: std.mem.Allocator, list: []const mcp_manager.ServerSummary) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginArray() catch return error.OutOfMemory;
    for (list) |s| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("name") catch return error.OutOfMemory;
        jw.write(s.name) catch return error.OutOfMemory;
        jw.objectField("status") catch return error.OutOfMemory;
        jw.write(s.status.name()) catch return error.OutOfMemory;
        jw.objectField("lifecycle") catch return error.OutOfMemory;
        jw.write(s.lifecycle.name()) catch return error.OutOfMemory;
        jw.objectField("transport") catch return error.OutOfMemory;
        jw.write(s.transport.name()) catch return error.OutOfMemory;
        jw.objectField("toolCount") catch return error.OutOfMemory;
        jw.write(s.tool_count) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encodeMcpSearchJson(allocator: std.mem.Allocator, hits: []const @import("../mcp/cache.zig").SearchHit) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginArray() catch return error.OutOfMemory;
    for (hits) |h| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("server") catch return error.OutOfMemory;
        jw.write(h.server) catch return error.OutOfMemory;
        jw.objectField("tool") catch return error.OutOfMemory;
        jw.write(h.tool) catch return error.OutOfMemory;
        jw.objectField("description") catch return error.OutOfMemory;
        jw.write(h.description) catch return error.OutOfMemory;
        jw.objectField("score") catch return error.OutOfMemory;
        jw.write(h.score) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encodeMcpDescribeJson(allocator: std.mem.Allocator, desc: mcp_manager.DescribeResult) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("server") catch return error.OutOfMemory;
    jw.write(desc.server) catch return error.OutOfMemory;
    jw.objectField("tool") catch return error.OutOfMemory;
    jw.write(desc.tool) catch return error.OutOfMemory;
    jw.objectField("description") catch return error.OutOfMemory;
    jw.write(desc.description) catch return error.OutOfMemory;
    jw.objectField("inputSchema") catch return error.OutOfMemory;
    jw.beginWriteRaw() catch return error.OutOfMemory;
    out.writer.writeAll(desc.input_schema_json) catch return error.OutOfMemory;
    jw.endWriteRaw();
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encodeMcpCallJson(allocator: std.mem.Allocator, outcome: mcp_manager.CallOutcome, resource_read: bool, hook_note: ?HookContextNote) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("ok") catch return error.OutOfMemory;
    jw.write(outcome.ok) catch return error.OutOfMemory;
    jw.objectField("isError") catch return error.OutOfMemory;
    jw.write(outcome.is_error) catch return error.OutOfMemory;
    jw.objectField("text") catch return error.OutOfMemory;
    jw.write(outcome.text) catch return error.OutOfMemory;
    if (!resource_read) {
        jw.objectField("structuredContent") catch return error.OutOfMemory;
        if (outcome.structured_json) |sc| {
            jw.beginWriteRaw() catch return error.OutOfMemory;
            out.writer.writeAll(sc) catch return error.OutOfMemory;
            jw.endWriteRaw();
        } else {
            jw.write(null) catch return error.OutOfMemory;
        }
    }
    jw.objectField(if (resource_read) "contents" else "content") catch return error.OutOfMemory;
    jw.beginWriteRaw() catch return error.OutOfMemory;
    out.writer.writeAll(outcome.content_json) catch return error.OutOfMemory;
    jw.endWriteRaw();
    jw.objectField("textBytes") catch return error.OutOfMemory;
    jw.write(outcome.text_bytes) catch return error.OutOfMemory;
    jw.objectField("textTruncated") catch return error.OutOfMemory;
    jw.write(outcome.text_truncated) catch return error.OutOfMemory;
    jw.objectField("textBlob") catch return error.OutOfMemory;
    jw.write(outcome.text_blob) catch return error.OutOfMemory;
    jw.objectField("elapsedMs") catch return error.OutOfMemory;
    jw.write(outcome.elapsed_ms) catch return error.OutOfMemory;
    if (hook_note) |note| try note.writeOptionalFields(&jw);
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn formatBashPreview(allocator: std.mem.Allocator, stdout: []const u8, stderr: []const u8) error{OutOfMemory}![]u8 {
    const out_trim = std.mem.trimEnd(u8, stdout, "\r\n");
    const err_trim = std.mem.trimEnd(u8, stderr, "\r\n");
    if (out_trim.len > 0 and err_trim.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}\nstderr:\n{s}", .{ out_trim, err_trim });
    }
    if (out_trim.len > 0) return allocator.dupe(u8, out_trim);
    if (err_trim.len > 0) return allocator.dupe(u8, err_trim);
    return allocator.dupe(u8, "");
}

fn formatRecallPreview(
    allocator: std.mem.Allocator,
    query: []const u8,
    hits: []const recall_mod.Hit,
) error{OutOfMemory}![]u8 {
    if (hits.len == 0) {
        return std.fmt.allocPrint(allocator, "No recall matches for \"{s}\".", .{query});
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (hits, 0..) |h, idx| {
        if (idx > 0) try out.appendSlice(allocator, "\n\n");
        const clean = std.mem.trim(u8, h.snippet, " \t\r\n");
        const preview = if (clean.len > 120) clean[0..120] else clean;
        try out.print(allocator, "{d}. {s}\n   {s}", .{ idx + 1, @tagName(h.kind), preview });
    }
    return out.toOwnedSlice(allocator);
}

fn encodeRecallHitsJson(allocator: std.mem.Allocator, hits: []const recall_mod.Hit) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginArray() catch return error.OutOfMemory;
    for (hits) |h| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("sessionId") catch return error.OutOfMemory;
        jw.write(h.session_id) catch return error.OutOfMemory;
        jw.objectField("offset") catch return error.OutOfMemory;
        jw.write(h.offset) catch return error.OutOfMemory;
        jw.objectField("seq") catch return error.OutOfMemory;
        jw.write(h.seq) catch return error.OutOfMemory;
        jw.objectField("turnId") catch return error.OutOfMemory;
        jw.write(h.turn_id) catch return error.OutOfMemory;
        jw.objectField("timestampMs") catch return error.OutOfMemory;
        jw.write(h.timestamp_ms) catch return error.OutOfMemory;
        jw.objectField("kind") catch return error.OutOfMemory;
        jw.write(@tagName(h.kind)) catch return error.OutOfMemory;
        jw.objectField("score") catch return error.OutOfMemory;
        jw.write(h.score) catch return error.OutOfMemory;
        jw.objectField("text") catch return error.OutOfMemory;
        jw.write(h.snippet) catch return error.OutOfMemory;
        if (h.stdout_blob) |b| {
            jw.objectField("stdoutBlob") catch return error.OutOfMemory;
            jw.write(b) catch return error.OutOfMemory;
        }
        if (h.stderr_blob) |b| {
            jw.objectField("stderrBlob") catch return error.OutOfMemory;
            jw.write(b) catch return error.OutOfMemory;
        }
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn elapsedSince(io: std.Io, started: std.Io.Timestamp) u64 {
    const signed = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    return if (signed > 0) @intCast(signed) else 0;
}

pub fn execute(
    allocator: std.mem.Allocator,
    io: std.Io,
    code: []const u8,
    host_opts: HostOptions,
) Error!ExecutionResult {
    var opts = host_opts;
    var local_jobs: bash_mod.JobScope = .{ .allocator = allocator, .io = io, .cancelled = opts.cancelled };
    defer local_jobs.deinit();
    if (opts.jobs == null) opts.jobs = &local_jobs;
    if (opts.cancelled.load(.acquire)) return error.Cancelled;

    const started = std.Io.Clock.awake.now(io);
    var host_ctx: HostContext = .{
        .allocator = allocator,
        .io = io,
        .opts = opts,
    };
    defer host_ctx.deinit();

    const host: c.SimplexQjsHost = .{
        .ctx = &host_ctx,
        .is_cancelled = HostContext.isCancelledCb,
        .on_call = HostContext.onCallCb,
        .on_call_start = HostContext.onCallStartCb,
        .on_call_poll = HostContext.onCallPollCb,
        .on_abort_pending = HostContext.onAbortPendingCb,
        .on_call_free = HostContext.onCallFreeCb,
    };

    var raw_res: c.SimplexQjsExecResult = undefined;
    c.simplex_qjs_exec(code.ptr, code.len, &host, &raw_res);
    defer c.simplex_qjs_free_result(&raw_res);

    switch (raw_res.fatal_error) {
        fatal_none => {},
        fatal_cancelled => return error.Cancelled,
        fatal_log_write => return error.EventLogWriteFailed,
        fatal_bash_unknown => return error.BashOutcomeUnknown,
        fatal_oom => return error.OutOfMemory,
        else => return error.BashOutcomeUnknown,
    }

    const slice = if (raw_res.value_ptr) |ptr|
        ptr[0..raw_res.value_len]
    else
        "";
    const value = try allocator.dupe(u8, slice);
    errdefer allocator.free(value);
    const additional_context: ?[]u8 = if (host_ctx.hook_contexts.items.len > 0)
        try hooks_mod.sanitizeMultiline(allocator, host_ctx.hook_contexts.items, hooks_mod.max_additional_context_bytes)
    else
        null;
    return .{
        .value = value,
        .failed = raw_res.failed,
        .invoked_recall = host_ctx.invoked_recall.load(.acquire),
        .bash_calls = host_ctx.bash_calls.load(.acquire),
        .elapsed_ms = elapsedSince(io, started),
        .additional_context = additional_context,
    };
}

test "codemode script reads fixture, edits it, branches on a failing check, and records linked Bash events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.txt", .data = "version=1\n" });

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "scripted" });
    defer writer.close();
    const sid = try allocator.dupe(u8, writer.currentSessionId());
    defer allocator.free(sid);

    const req = try writer.append(.{ .user_request = .{ .text = "bump fixture" } });
    const reply = try writer.append(.{ .model_reply = .{
        .model = "scripted",
        .kind = .codemode,
        .text = "",
        .request = req,
    } });
    const exec_off = try writer.append(.{ .execution = .{ .reply = reply } });

    var cancelled = std.atomic.Value(bool).init(false);
    const script =
        \\const before = await bash("cat fixture.txt");
        \\if (before.exitCode !== 0) return "read failed";
        \\const updated = before.stdout.trim().replace("version=1", "version=2");
        \\const writeRes = await bash("printf '%s\\n' " + JSON.stringify(updated) + " > fixture.txt");
        \\if (writeRes.exitCode !== 0) return "write failed";
        \\const check = await bash("grep -q 'version=3' fixture.txt || { echo 'expected version=3' >&2; exit 2; }");
        \\if (check.exitCode !== 0) {
        \\  return { status: "check_failed", exitCode: check.exitCode, diagnostic: check.stderr.trim() };
        \\}
        \\return { status: "ok" };
    ;

    const result = try execute(allocator, io, script, .{
        .workspace = tmp.dir,
        .journal = &writer,
        .execution_offset = exec_off,
        .call_id = "call_1",
        .cancelled = &cancelled,
    });
    defer result.deinit(allocator);

    try std.testing.expect(!result.failed);
    try std.testing.expectEqual(@as(usize, 3), result.bash_calls);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.value, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("check_failed", parsed.value.object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("exitCode").?.integer);
    try std.testing.expectEqualStrings("expected version=3", parsed.value.object.get("diagnostic").?.string);

    const fixture = try tmp.dir.readFileAlloc(io, "fixture.txt", allocator, .limited(64));
    defer allocator.free(fixture);
    try std.testing.expectEqualStrings("version=2\n", fixture);

    _ = try writer.append(.{ .execution_result = .{
        .execution = exec_off,
        .value = result.value,
        .failed = result.failed,
        .invoked_recall = result.invoked_recall,
    } });

    var ro = try event_log.Log.openReadOnly(allocator, io, tmp.dir, sid);
    defer ro.close();
    const entries = try ro.entriesSnapshot(allocator);
    defer allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 11), entries.len);
    try std.testing.expectEqual(.bash_call, entries[4].kind);
    try std.testing.expectEqual(.bash_result, entries[5].kind);
    try std.testing.expectEqual(.execution_result, entries[10].kind);
}

test "injected Bash call-record failure aborts codemode script before touching the fixture" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Fault = struct {
        fn write(ctx: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            for (data) |bytes| {
                if (std.mem.indexOf(u8, bytes, "\"bash_call\":") != null) return error.NoSpaceLeft;
            }
            return std.testing.io.vtable.fileWritePositional(ctx, file, header, data, splat, offset);
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.txt", .data = "untouched\n" });

    var vtable = io.vtable.*;
    vtable.fileWritePositional = Fault.write;
    const fault_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };

    var writer = try event_log.SessionWriter.open(allocator, fault_io, tmp.dir);
    defer writer.close();
    const req = try writer.append(.{ .user_request = .{ .text = "mutate" } });
    const reply = try writer.append(.{ .model_reply = .{ .model = "s", .kind = .codemode, .text = "", .request = req } });
    const exec_off = try writer.append(.{ .execution = .{ .reply = reply } });

    var cancelled = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.EventLogWriteFailed, execute(allocator, io, "await bash('echo dirty > fixture.txt'); return 'done';", .{
        .workspace = tmp.dir,
        .journal = &writer,
        .execution_offset = exec_off,
        .cancelled = &cancelled,
    }));

    const fixture = try tmp.dir.readFileAlloc(io, "fixture.txt", allocator, .limited(64));
    defer allocator.free(fixture);
    try std.testing.expectEqualStrings("untouched\n", fixture);
}

test "parseCodemodeArguments names why each rejected argument shape cannot run" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { arguments: []const u8, problem: ArgumentsProblem }{
        .{ .arguments = "{\"code\":\"await writeFile('report.md', 'first half of a long rep", .problem = .invalid_json },
        .{ .arguments = "[\"return 1;\"]", .problem = .not_an_object },
        .{ .arguments = "{\"code\":\"return 1;\",\"path\":\"out.md\"}", .problem = .unknown_key },
        .{ .arguments = "{\"reasoning\":\"write the report\"}", .problem = .missing_code },
        .{ .arguments = "{}", .problem = .missing_code },
        .{ .arguments = "{\"code\":[\"return 1;\"]}", .problem = .code_not_string },
        .{ .arguments = "{\"code\":\" \\n \"}", .problem = .blank_code },
        .{ .arguments = "{\"code\":\"return 1;\",\"reasoning\":7}", .problem = .reasoning_not_string },
    };
    for (cases) |case| {
        switch (try parseCodemodeArguments(allocator, case.arguments)) {
            .code => |code| {
                allocator.free(code);
                return error.TestUnexpectedResult;
            },
            .problem => |problem| try std.testing.expectEqual(case.problem, problem),
        }
    }

    const valid = try parseCodemodeArguments(allocator, "{\"code\":\"return 42;\",\"reasoning\":\"check\"}");
    defer allocator.free(valid.code);
    try std.testing.expectEqualStrings("return 42;", valid.code);
}

test "codemode enforces sandbox isolation, supports recall(), validates arguments, and cancels infinite JS loops" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expect(try extractCodemodeCode(allocator, "{\"code\":\"return 1;\",\"extra\":true}") == null);
    try std.testing.expect(try extractCodemodeCode(allocator, "{\"code\":\"   \"}") == null);
    try std.testing.expect(try extractCodemodeCode(allocator, "{}") == null);
    const valid = (try extractCodemodeCode(allocator, "{\"code\":\"return 42;\"}")).?;
    defer allocator.free(valid);
    try std.testing.expectEqualStrings("return 42;", valid);

    var writer = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer writer.close();
    const req = try writer.append(.{ .user_request = .{ .text = "Remember UNIQUE_RECALL_NEEDLE_77" } });
    const reply = try writer.append(.{ .model_reply = .{ .model = "s", .kind = .codemode, .text = "", .request = req } });
    const exec_off = try writer.append(.{ .execution = .{ .reply = reply } });

    var prior = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .lineage = .{ .delegation_id = "dlg_1", .lineage_root_id = "dlg_1" },
    });
    defer prior.close();
    _ = try prior.appendUserRequest(allocator, "Prior handoff fact: UNIQUE_RECALL_NEEDLE_77", .scheduled_wake, &.{});

    var never_cancelled = std.atomic.Value(bool).init(false);
    const res = try execute(
        allocator,
        io,
        "const hits = await recall('UNIQUE_RECALL_NEEDLE_77', 3, {lineage_root_id: 'dlg_1'}); return { count: hits.length, text: hits[0].text, hasRequire: typeof require !== 'undefined', hasFetch: typeof fetch !== 'undefined' };",
        .{
            .workspace = tmp.dir,
            .journal = &writer,
            .execution_offset = exec_off,
            .cancelled = &never_cancelled,
        },
    );
    defer res.deinit(allocator);
    try std.testing.expect(!res.failed);
    try std.testing.expect(res.invoked_recall);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.value, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("count").?.integer);
    try std.testing.expectEqualStrings("Prior handoff fact: UNIQUE_RECALL_NEEDLE_77", parsed.value.object.get("text").?.string);
    try std.testing.expect(!parsed.value.object.get("hasRequire").?.bool);
    try std.testing.expect(!parsed.value.object.get("hasFetch").?.bool);

    var cancelled = std.atomic.Value(bool).init(false);
    const Canceller = struct {
        io: std.Io,
        flag: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.io.sleep(.fromMilliseconds(40), .awake) catch {};
            self.flag.store(true, .release);
        }
    };
    const t = try std.Thread.spawn(.{}, Canceller.run, .{Canceller{ .io = io, .flag = &cancelled }});
    defer t.join();

    try std.testing.expectError(error.Cancelled, execute(allocator, io, "while (true) {}", .{
        .workspace = tmp.dir,
        .cancelled = &cancelled,
    }));
}

test "codemode script discovers tools and paginated resources, reads text and blobs, and journals linked MCP outcomes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const mcp_config = @import("../mcp/config.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "fake_mcp.py", .data = mcp_manager.fake_stdio_server_py });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_mcp.py" });
    defer allocator.free(script_path);
    const cache_path = try std.fs.path.join(allocator, &.{ dir_path, "mcp-cache.json" });
    defer allocator.free(cache_path);

    const cfg_json = try std.fmt.allocPrint(
        allocator,
        "{{\"mcpServers\":{{\"demo\":{{\"command\":\"python3\",\"args\":[\"{s}\"],\"lifecycle\":\"lazy\"}}}}}}",
        .{script_path},
    );
    defer allocator.free(cfg_json);
    try tmp.dir.createDirPath(io, ".simplex");
    try tmp.dir.writeFile(io, .{ .sub_path = ".simplex/mcp.json", .data = cfg_json });

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const loaded = try mcp_config.load(allocator, io, null, dir_path);
    var mgr = try mcp_manager.Manager.init(allocator, io, loaded, cache_path, &host_env, tmp.dir);
    defer mgr.deinit();

    var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer journal.close();
    const req = try journal.append(.{ .user_request = .{ .text = "call mcp" } });
    const rep = try journal.append(.{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "mcp", .request = req } });
    const exec_off = try journal.append(.{ .execution = .{ .reply = rep } });

    var never_cancel = std.atomic.Value(bool).init(false);
    const js =
        \\const srvs = await mcp.servers();
        \\const listed = await mcp.resources();
        \\const filtered = await mcp.resources("demo");
        \\const read = await mcp.readResource(listed[0].server, listed[0].uri);
        \\const binary = await mcp.readResource(listed[1].server, listed[1].uri);
        \\const missing = await mcp.readResource("demo", "demo://private-uri");
        \\const spec = await mcp.describe("demo", "echo");
        \\const found = await mcp.search("echo", { server: "demo" });
        \\const res = await mcp.call("demo", found[0].tool, { msg: "from_js" });
        \\return {
        \\  servers: srvs.map(s => s.name),
        \\  required: spec.inputSchema.required,
        \\  echoed: res.structuredContent.echoed,
        \\  ok: res.ok,
        \\  resources: listed.map(({server, name}) => [server, name]),
        \\  filtered: filtered[1].mimeType,
        \\  text: read.ok && read.text,
        \\  textUri: read.contents[0].uri,
        \\  base64: binary.ok && binary.contents[0].blob,
        \\  missing: missing.isError && !missing.ok && missing.text
        \\};
    ;

    const result = try execute(allocator, io, js, .{
        .workspace = tmp.dir,
        .journal = &journal,
        .execution_offset = exec_off,
        .call_id = "call_mcp_1",
        .cancelled = &never_cancel,
        .mcp = &mgr,
    });
    defer result.deinit(allocator);

    try std.testing.expect(!result.failed);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.value, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("demo", parsed.value.object.get("servers").?.array.items[0].string);
    try std.testing.expectEqualStrings("msg", parsed.value.object.get("required").?.array.items[0].string);
    try std.testing.expectEqualStrings("ok:from_js", parsed.value.object.get("echoed").?.string);
    try std.testing.expect(parsed.value.object.get("ok").?.bool);

    const value = parsed.value.object;
    const resources = value.get("resources").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), resources.len);
    try std.testing.expectEqualStrings("demo", resources[0].array.items[0].string);
    try std.testing.expectEqualStrings("Guide", resources[0].array.items[1].string);
    try std.testing.expectEqualStrings("Logo", resources[1].array.items[1].string);
    try std.testing.expectEqualStrings("image/png", value.get("filtered").?.string);
    try std.testing.expectEqualStrings("Fixture documentation", value.get("text").?.string);
    try std.testing.expectEqualStrings("demo://guide", value.get("textUri").?.string);
    try std.testing.expectEqualStrings("AAEC", value.get("base64").?.string);
    try std.testing.expectEqualStrings("RpcError", value.get("missing").?.string);

    const entries = try journal.entriesSnapshot(allocator);
    defer allocator.free(entries);
    var tools: usize = 0;
    var listings: usize = 0;
    var reads: usize = 0;
    var errors: usize = 0;
    for (entries) |entry| {
        if (entry.kind != .mcp_call) continue;
        const call = try journal.readRecord(allocator, entry.offset);
        defer call.deinit();
        const label = call.value.event.mcp_call.tool;
        const result_record = try journal.readRecord(allocator, entry.result orelse return error.MissingMcpResult);
        defer result_record.deinit();
        const outcome = result_record.value.event.mcp_result;
        try std.testing.expectEqual(entry.offset, outcome.call);
        if (std.mem.eql(u8, label, "resources/list")) {
            listings += 1;
            try std.testing.expect(outcome.ok);
            try std.testing.expectEqualStrings("{}", call.value.event.mcp_call.arguments_json);
        } else if (std.mem.eql(u8, label, "resources/read")) {
            reads += 1;
            try std.testing.expectEqualStrings("{}", call.value.event.mcp_call.arguments_json);
            if (!outcome.ok) {
                errors += 1;
                try std.testing.expectEqual(event_log.McpFailureKind.rpc_error, outcome.failure_kind.?);
                try std.testing.expectEqualStrings("RpcError", outcome.text);
            }
        } else if (std.mem.eql(u8, label, "echo")) {
            tools += 1;
            try std.testing.expect(outcome.ok);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), tools);
    try std.testing.expectEqual(@as(usize, 2), listings);
    try std.testing.expectEqual(@as(usize, 3), reads);
    try std.testing.expectEqual(@as(usize, 1), errors);
}

test "codemode returns completion values for expression, trailing identifier, IIFE, and bare host call scripts without explicit return" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var never_cancel = std.atomic.Value(bool).init(false);
    const opts = HostOptions{
        .workspace = tmp.dir,
        .cancelled = &never_cancel,
    };

    const expr_res = try execute(allocator, io, "return { root: await bash('printf expr_ok') };", opts);
    defer expr_res.deinit(allocator);
    try std.testing.expect(!expr_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, expr_res.value, "expr_ok") != null);

    const trail_res = try execute(allocator, io, "const ls = bash('printf trail_ok'); ls", opts);
    defer trail_res.deinit(allocator);
    try std.testing.expect(!trail_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, trail_res.value, "trail_ok") != null);

    const iife_res = try execute(allocator, io, "(async function(){ var r = await bash('printf iife_ok'); return { out: r.stdout }; })()", opts);
    defer iife_res.deinit(allocator);
    try std.testing.expect(!iife_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, iife_res.value, "iife_ok") != null);

    const bare_decl_res = try execute(allocator, io, "const r = await bash('printf bare_ok');", opts);
    defer bare_decl_res.deinit(allocator);
    try std.testing.expect(!bare_decl_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, bare_decl_res.value, "bare_ok") != null);

    const explicit_ret = try execute(allocator, io, "const r = await bash('printf ret_ok'); return r.stdout;", opts);
    defer explicit_ret.deinit(allocator);
    try std.testing.expect(!explicit_ret.failed);
    try std.testing.expectEqualStrings("ret_ok", explicit_ret.value);

    const pure_undef = try execute(allocator, io, "const x = 1;", opts);
    defer pure_undef.deinit(allocator);
    try std.testing.expect(!pure_undef.failed);
    try std.testing.expectEqualStrings("undefined", pure_undef.value);
}

test "codemode writeFile, readFile, and bash stdin handle quotes, backslashes, and backticks without escaping" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var never_cancel = std.atomic.Value(bool).init(false);
    const opts = HostOptions{
        .workspace = tmp.dir,
        .cancelled = &never_cancel,
    };

    const script =
        \\const py = [
        \\  'msg = "single \' and double \\" and \\\\ and `tick`"',
        \\  'print(msg)'
        \\].join('\n') + '\n';
        \\const w = writeFile('nested/demo.py', py);
        \\const back = readFile('nested/demo.py');
        \\const run = await bash('python3 nested/demo.py');
        \\const piped = await bash('python3 -', { stdin: 'print("stdin_ok:" + repr("a\'b\\"c\\\\`"))' });
        \\return { bytesWritten: w.bytesWritten, same: back === py, runOut: run.stdout.trim(), pipeOut: piped.stdout.trim(), timedOut: piped.timedOut };
    ;
    const res = try execute(allocator, io, script, opts);
    defer res.deinit(allocator);
    try std.testing.expect(!res.failed);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.value, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(obj.get("same").?.bool);
    try std.testing.expect(obj.get("bytesWritten").?.integer > 0);
    try std.testing.expect(!obj.get("timedOut").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, obj.get("runOut").?.string, "`tick`") != null);
    try std.testing.expect(std.mem.startsWith(u8, obj.get("pipeOut").?.string, "stdin_ok:"));
}

test "codemode bash timeoutMs and idleTimeoutMs return timedOut metadata and partial stdout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var never_cancel = std.atomic.Value(bool).init(false);
    const res = try execute(allocator, io, "return bash('echo partial_cm; sleep 30', { idleTimeoutMs: 150, timeoutMs: 3000 });", .{
        .workspace = tmp.dir,
        .cancelled = &never_cancel,
    });
    defer res.deinit(allocator);
    try std.testing.expect(!res.failed);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.value, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 124), obj.get("exitCode").?.integer);
    try std.testing.expect(obj.get("timedOut").?.bool);
    try std.testing.expectEqualStrings("idle", obj.get("timeoutReason").?.string);
    try std.testing.expect(std.mem.indexOf(u8, obj.get("stdout").?.string, "partial_cm") != null);
}

test "codemode supports console.log, console.error, and print output capture" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var never_cancel = std.atomic.Value(bool).init(false);
    const opts = HostOptions{ .cancelled = &never_cancel };

    const log_only = try execute(allocator, io, "console.log('hello', { a: 1 }); print('line2');", opts);
    defer log_only.deinit(allocator);
    try std.testing.expect(!log_only.failed);
    try std.testing.expectEqualStrings("hello {\"a\":1}\nline2", log_only.value);

    const with_ret = try execute(allocator, io, "console.warn('note'); return 'ok';", opts);
    defer with_ret.deinit(allocator);
    try std.testing.expect(!with_ret.failed);
    try std.testing.expectEqualStrings("note\nok", with_ret.value);
}

test "async codemode runs Promise.all across bash and mcp.call concurrently with synchronized journal writes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];

    try tmp.dir.writeFile(io, .{ .sub_path = "fake_mcp.py", .data = mcp_manager.fake_stdio_server_py });
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_mcp.py" });
    defer allocator.free(script_path);

    const cfg_json = try std.fmt.allocPrint(
        allocator,
        "{{\"mcpServers\":{{\"demo\":{{\"command\":\"python3\",\"args\":[\"{s}\"]}}}}}}",
        .{script_path},
    );
    defer allocator.free(cfg_json);
    try tmp.dir.createDirPath(io, ".simplex");
    try tmp.dir.writeFile(io, .{ .sub_path = ".simplex/mcp.json", .data = cfg_json });

    const mcp_config = @import("../mcp/config.zig");
    const cache_path = try std.fs.path.join(allocator, &.{ dir_path, "mcp-cache.json" });
    defer allocator.free(cache_path);
    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const loaded = try mcp_config.load(allocator, io, null, dir_path);
    var mgr = try mcp_manager.Manager.init(allocator, io, loaded, cache_path, &host_env, tmp.dir);
    defer mgr.deinit();

    var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer journal.close();
    const req = try journal.append(.{ .user_request = .{ .text = "parallel test" } });
    const rep = try journal.append(.{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "par", .request = req } });
    const exec_off = try journal.append(.{ .execution = .{ .reply = rep } });

    var never_cancel = std.atomic.Value(bool).init(false);
    const js =
        \\const [a, b, m] = await Promise.all([
        \\  bash("sleep 0.35 && printf a_done"),
        \\  bash("sleep 0.35 && printf b_done"),
        \\  mcp.call("demo", "echo", { msg: "par_mcp" }),
        \\]);
        \\const settled = await Promise.allSettled([
        \\  bash("printf ok"),
        \\  bash(123),
        \\]);
        \\return {
        \\  a: a.stdout,
        \\  b: b.stdout,
        \\  echoed: m.structuredContent.echoed,
        \\  s0: settled[0].status,
        \\  s1: settled[1].status,
        \\};
    ;

    const started = std.Io.Clock.awake.now(io);
    const result = try execute(allocator, io, js, .{
        .workspace = tmp.dir,
        .journal = &journal,
        .execution_offset = exec_off,
        .call_id = "call_par_1",
        .cancelled = &never_cancel,
        .mcp = &mgr,
    });
    defer result.deinit(allocator);
    const wall_ms = elapsedSince(io, started);

    try std.testing.expect(!result.failed);
    try std.testing.expectEqual(@as(usize, 3), result.bash_calls);
    try std.testing.expect(wall_ms < 650);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.value, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("a_done", obj.get("a").?.string);
    try std.testing.expectEqualStrings("b_done", obj.get("b").?.string);
    try std.testing.expectEqualStrings("ok:par_mcp", obj.get("echoed").?.string);
    try std.testing.expectEqualStrings("fulfilled", obj.get("s0").?.string);
    try std.testing.expectEqualStrings("rejected", obj.get("s1").?.string);

    const entries = try journal.entriesSnapshot(allocator);
    defer allocator.free(entries);
    var bash_calls_logged: usize = 0;
    var bash_results_logged: usize = 0;
    var mcp_calls_logged: usize = 0;
    var mcp_results_logged: usize = 0;
    for (entries) |e| {
        switch (e.kind) {
            .bash_call => bash_calls_logged += 1,
            .bash_result => bash_results_logged += 1,
            .mcp_call => mcp_calls_logged += 1,
            .mcp_result => mcp_results_logged += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 3), bash_calls_logged);
    try std.testing.expectEqual(@as(usize, 3), bash_results_logged);
    try std.testing.expectEqual(@as(usize, 1), mcp_calls_logged);
    try std.testing.expectEqual(@as(usize, 1), mcp_results_logged);
}

test "async codemode detects stalled Promises and cancels all in-flight child calls promptly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var never_cancel = std.atomic.Value(bool).init(false);
    const stalled = try execute(allocator, io, "await new Promise(() => {});", .{
        .workspace = tmp.dir,
        .cancelled = &never_cancel,
    });
    defer stalled.deinit(allocator);
    try std.testing.expect(stalled.failed);
    try std.testing.expect(std.mem.indexOf(u8, stalled.value, "never settled") != null);

    var cancelled = std.atomic.Value(bool).init(false);
    const CancelThread = struct {
        flag: *std.atomic.Value(bool),
        io: std.Io,

        fn run(self: @This()) void {
            self.io.sleep(.fromMilliseconds(120), .awake) catch {};
            self.flag.store(true, .release);
        }
    };
    const t = try std.Thread.spawn(.{}, CancelThread.run, .{CancelThread{ .flag = &cancelled, .io = io }});
    defer t.join();

    const started = std.Io.Clock.awake.now(io);
    const err = execute(allocator, io, "await Promise.all([bash('sleep 30'), bash('sleep 30')]);", .{
        .workspace = tmp.dir,
        .cancelled = &cancelled,
    });
    try std.testing.expectError(error.Cancelled, err);
    try std.testing.expect(elapsedSince(io, started) < 2000);
}

test "background Bash rejects an invalid wait even when background takes precedence" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cancelled: std.atomic.Value(bool) = .init(false);
    var jobs: bash_mod.JobScope = .{ .allocator = allocator, .io = io, .cancelled = &cancelled };
    defer jobs.deinit();

    const result = try execute(allocator, io,
        \\ try {
        \\   await bash('printf unexpected', {background: true, waitMs: -1, stdin: false});
        \\ } catch (error) {
        \\   return [error.name, error.message, jobs.list().length];
        \\ }
        \\ return ['unexpected success'];
    , .{ .cancelled = &cancelled, .jobs = &jobs });
    defer result.deinit(allocator);
    try std.testing.expect(!result.failed);
    try std.testing.expectEqualStrings("[\"TypeError\",\"bash opts.waitMs must be a non-negative number\",0]", result.value);
}

test "background Bash survives codemode calls, tails live output, and completes after stdin EOF" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Notice = struct {
        completed: std.atomic.Value(bool) = .init(false),
        fn finish(ctx: *anyopaque, info: bash_mod.JobInfo, result: ?bash_mod.BashResult, _: ?event_log.Offset, _: u64, yielded: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (yielded and info.state == .exited and std.mem.eql(u8, result.?.stdout, "ready\nhello\n")) self.completed.store(true, .release);
        }
    };
    var notice: Notice = .{};
    var cancelled: std.atomic.Value(bool) = .init(false);
    var scope: bash_mod.JobScope = .{ .allocator = allocator, .io = io, .cancelled = &cancelled, .completion = .{ .ctx = &notice, .onFinish = Notice.finish } };
    defer scope.deinit();
    const opts: HostOptions = .{ .cancelled = &cancelled, .jobs = &scope };
    const start = try execute(allocator, io, "return await bash('echo ready; cat; echo diagnostics >&2', { waitMs: 30 });", opts);
    defer start.deinit(allocator);
    try std.testing.expect(!start.failed);
    const started = try std.json.parseFromSlice(std.json.Value, allocator, start.value, .{});
    defer started.deinit();
    try std.testing.expectEqualStrings("running", started.value.object.get("state").?.string);

    const input = try execute(allocator, io,
        \\ const [job] = jobs.list();
        \\ for (let i = 0; i < 50 && !jobs.tail(job.jobId).stdout.includes('ready'); i++) await bash('sleep 0.02');
        \\ const before = jobs.tail(job.jobId, 6);
        \\ jobs.send(job.jobId, 'hello\n', true);
        \\ return before;
    , opts);
    defer input.deinit(allocator);
    try std.testing.expect(!input.failed);
    try std.testing.expect(std.mem.indexOf(u8, input.value, "\"stdout\":\"ready\\n\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, input.value, "\"state\":\"running\"") != null);

    const start_wait = std.Io.Clock.awake.now(io);
    while (!notice.completed.load(.acquire) and elapsedSince(io, start_wait) < 2000) try io.sleep(.fromMilliseconds(10), .awake);
    try std.testing.expect(notice.completed.load(.acquire));
    const done = try execute(allocator, io, "const id = jobs.list()[0].jobId; return { status: jobs.status(id), tail: jobs.tail(id) };", opts);
    defer done.deinit(allocator);
    try std.testing.expect(!done.failed);
    try std.testing.expect(std.mem.indexOf(u8, done.value, "\"exitCode\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, done.value, "diagnostics\\n") != null);
    const fast = try execute(allocator, io, "return await bash('printf fast', {waitMs: 1000});", opts);
    defer fast.deinit(allocator);
    try std.testing.expect(!fast.failed);
    try std.testing.expect(std.mem.indexOf(u8, fast.value, "\"stdout\":\"fast\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fast.value, "jobId") == null);
}

test "background Bash process groups are gone after kill, turn exit, or cancel even with stdio closed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const shell = "trap 'wait \"$kid\"; exit' TERM; sleep 30 </dev/null >/dev/null 2>&1 & kid=$!; echo $$ $kid; exec >/dev/null 2>&1; wait \"$kid\"";
    const encoded = try std.json.Stringify.valueAlloc(allocator, shell, .{});
    defer allocator.free(encoded);
    const code = try std.fmt.allocPrint(allocator, "return await bash({s}, {{background: true, timeoutMs: 0, idleTimeoutMs: 0}});", .{encoded});
    defer allocator.free(code);
    for ([_]enum { kill, exit, cancel }{ .kill, .exit, .cancel }) |action| {
        var cancelled: std.atomic.Value(bool) = .init(false);
        var scope: bash_mod.JobScope = .{ .allocator = allocator, .io = io, .cancelled = &cancelled };
        var closed = false;
        defer if (!closed) scope.deinit();
        const opts: HostOptions = .{ .cancelled = &cancelled, .jobs = &scope };
        const started = try execute(allocator, io, code, opts);
        defer started.deinit(allocator);
        try std.testing.expect(!started.failed);
        const pids = try execute(allocator, io,
            \\ const {jobId} = jobs.list()[0];
            \\ for (let i = 0; i < 50 && !jobs.tail(jobId).stdout.endsWith('\n'); i++) await bash('sleep 0.02');
            \\ return jobs.tail(jobId).stdout.trim();
        , opts);
        defer pids.deinit(allocator);
        try std.testing.expect(!pids.failed);
        var ids = std.mem.tokenizeScalar(u8, std.mem.trim(u8, pids.value, "\""), ' ');
        const leader = try std.fmt.parseInt(std.posix.pid_t, ids.next() orelse return error.NoLeader, 10);
        const child = try std.fmt.parseInt(std.posix.pid_t, ids.next() orelse return error.NoChild, 10);
        try std.posix.kill(leader, @fromBackingInt(@intCast(0)));
        try std.posix.kill(child, @fromBackingInt(@intCast(0)));
        if (action == .kill) {
            const killed = try execute(allocator, io, "return jobs.kill(jobs.list()[0].jobId);", opts);
            defer killed.deinit(allocator);
            try std.testing.expect(!killed.failed);
            try std.testing.expect(std.mem.indexOf(u8, killed.value, "\"state\":\"killed\"") != null);
        } else if (action == .cancel) {
            cancelled.store(true, .release);
            const job = try scope.get(scope.first_id.?);
            const wait_started = std.Io.Clock.awake.now(io);
            while (job.info().state == .running and elapsedSince(io, wait_started) < 2000) try io.sleep(.fromMilliseconds(10), .awake);
            try std.testing.expectEqual(bash_mod.JobState.killed, job.info().state);
        }
        if (action != .exit) {
            try std.testing.expectError(error.ProcessNotFound, std.posix.kill(leader, @fromBackingInt(@intCast(0))));
            try std.testing.expectError(error.ProcessNotFound, std.posix.kill(child, @fromBackingInt(@intCast(0))));
        }
        scope.deinit();
        closed = true;
        try std.testing.expectError(error.ProcessNotFound, std.posix.kill(leader, @fromBackingInt(@intCast(0))));
        try std.testing.expectError(error.ProcessNotFound, std.posix.kill(child, @fromBackingInt(@intCast(0))));
    }
}

test "codemode before_bash hook denies blocked shell commands without side effects and allows permitted commands" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "guard.sh",
        .data =
        \\#!/bin/sh
        \\payload=$(cat)
        \\case "$payload" in
        \\  *"blocked_marker"*)
        \\    printf '{"decision":"deny","reason":"blocked"}\n'
        \\    ;;
        \\  *)
        \\    printf '{"decision":"allow"}\n'
        \\    ;;
        \\esac
        \\
        ,
    });
    {
        const script_file = try tmp.dir.openFile(io, "guard.sh", .{});
        defer script_file.close(io);
        try script_file.setPermissions(io, .fromMode(0o755));
    }

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ root_path, "guard.sh" });
    defer allocator.free(script_path);

    const argv = [_][]const u8{script_path};
    var hooks_runner = try hooks_mod.Runner.init(allocator, io, .{
        .before_bash = &.{.{ .argv = &argv, .timeout_ms = 5000 }},
    }, .{ .default_cwd = root_path });
    defer hooks_runner.deinit();

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "stub" });
    defer journal.close();
    const req_off = try journal.append(.{ .user_request = .{ .text = "test hooks" } });
    const reply_off = try journal.append(.{ .model_reply = .{
        .model = "stub",
        .kind = .codemode,
        .text = "",
        .request = req_off,
    } });
    const exec_off = try journal.append(.{ .execution = .{ .reply = reply_off } });

    const cancelled = std.atomic.Value(bool).init(false);
    const denied_res = try execute(allocator, io, "await bash('touch blocked_marker.txt'); return 'ran';", .{
        .workspace = tmp.dir,
        .journal = &journal,
        .execution_offset = exec_off,
        .cancelled = &cancelled,
        .hooks = &hooks_runner,
    });
    defer denied_res.deinit(allocator);

    try std.testing.expect(denied_res.failed);
    try std.testing.expectEqual(@as(usize, 0), denied_res.bash_calls);
    try std.testing.expect(std.mem.indexOf(u8, denied_res.value, "before_bash hook denied command: blocked") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "blocked_marker.txt", .{}));

    const allowed_res = try execute(allocator, io, "const r = await bash('printf permitted > allowed_marker.txt'); return r.exitCode;", .{
        .workspace = tmp.dir,
        .journal = &journal,
        .execution_offset = exec_off,
        .cancelled = &cancelled,
        .hooks = &hooks_runner,
    });
    defer allowed_res.deinit(allocator);

    try std.testing.expect(!allowed_res.failed);
    try std.testing.expectEqual(@as(usize, 1), allowed_res.bash_calls);
    const marker = try tmp.dir.readFileAlloc(io, "allowed_marker.txt", allocator, .limited(64));
    defer allocator.free(marker);
    try std.testing.expectEqualStrings("permitted", marker);

    var reopened = try event_log.Log.openReadOnly(allocator, io, tmp.dir, journal.currentSessionId());
    defer reopened.close();
    var denied_events: usize = 0;
    var allowed_events: usize = 0;
    var bash_calls: usize = 0;
    for (reopened.entries.items) |entry| {
        if (entry.kind == .bash_call) bash_calls += 1;
        if (entry.kind != .hook_event) continue;
        const parsed = try reopened.read(allocator, entry.offset);
        defer parsed.deinit();
        const ev = parsed.value.event.hook_event;
        try std.testing.expectEqual(event_log.HookTrigger.before_bash, ev.trigger);
        if (ev.outcome == .denied) denied_events += 1;
        if (ev.outcome == .allowed) allowed_events += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), denied_events);
    try std.testing.expectEqual(@as(usize, 1), allowed_events);
    try std.testing.expectEqual(@as(usize, 1), bash_calls);
}

test "codemode bash argv array executes verbatim without shell interpolation, supports opts, blobs, background, and journals calls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "stub" });
    defer writer.close();
    const req = try writer.append(.{ .user_request = .{ .text = "test bash argv" } });
    const reply = try writer.append(.{ .model_reply = .{
        .model = "stub",
        .kind = .codemode,
        .text = "",
        .request = req,
    } });
    const exec_off = try writer.append(.{ .execution = .{ .reply = reply } });

    const cancelled = std.atomic.Value(bool).init(false);
    var scope: bash_mod.JobScope = .{ .allocator = allocator, .io = io, .cancelled = &cancelled };
    defer scope.deinit();

    const script =
        \\const payload = "line1\n\nline2 $(echo nope) `id` 'quoted' \"double\"";
        \\const direct = await bash(["/bin/sh", "-c", "printf %s \"$1\"", "_", payload]);
        \\const piped = await bash(["cat"], { stdin: "stdin\n$(echo nope)" });
        \\const big = await bash(["/bin/sh", "-c", "head -c 33000 /dev/zero; printf argv-tail"]);
        \\const missing = await bash(["/nonexistent-simplex-argv-exe-xyz", "arg"]);
        \\const bg = await bash(["/bin/sh", "-c", "printf %s \"$1\"", "_", "bg\n$(echo nope)"], { background: true });
        \\let bgStatus = jobs.status(bg.jobId);
        \\for (let i = 0; i < 200 && bgStatus.state === "running"; i++) {
        \\  await bash(["/bin/sh", "-c", "sleep 0.01"]);
        \\  bgStatus = jobs.status(bg.jobId);
        \\}
        \\const bgTail = jobs.tail(bg.jobId, 4096);
        \\return {
        \\  directExit: direct.exitCode,
        \\  directOut: direct.stdout,
        \\  pipedOut: piped.stdout,
        \\  bigExit: big.exitCode,
        \\  bigTruncated: big.stdoutTruncated,
        \\  bigBlob: big.stdoutBlob,
        \\  missingExit: missing.exitCode,
        \\  missingErr: missing.stderr,
        \\  bgState: bgStatus.state,
        \\  bgOut: bgTail.stdout,
        \\};
    ;

    const res = try execute(allocator, io, script, .{
        .workspace = tmp.dir,
        .journal = &writer,
        .execution_offset = exec_off,
        .cancelled = &cancelled,
        .jobs = &scope,
    });
    defer res.deinit(allocator);
    try std.testing.expect(!res.failed);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.value, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const expected_payload = "line1\n\nline2 $(echo nope) `id` 'quoted' \"double\"";
    try std.testing.expectEqual(@as(i64, 0), obj.get("directExit").?.integer);
    try std.testing.expectEqualStrings(expected_payload, obj.get("directOut").?.string);
    try std.testing.expectEqualStrings("stdin\n$(echo nope)", obj.get("pipedOut").?.string);
    try std.testing.expectEqual(@as(i64, 0), obj.get("bigExit").?.integer);
    try std.testing.expect(obj.get("bigTruncated").?.bool);
    const blob = try event_log.readBlob(allocator, io, tmp.dir, obj.get("bigBlob").?.string, null);
    defer allocator.free(blob);
    try std.testing.expectEqual(@as(usize, 33009), blob.len);
    try std.testing.expectEqualStrings("argv-tail", blob[33000..]);
    try std.testing.expectEqual(@as(i64, 127), obj.get("missingExit").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, obj.get("missingErr").?.string, "FileNotFound") != null);
    try std.testing.expectEqualStrings("exited", obj.get("bgState").?.string);
    try std.testing.expectEqualStrings("bg\n$(echo nope)", obj.get("bgOut").?.string);

    var reopened = try event_log.Log.openReadOnly(allocator, io, tmp.dir, writer.currentSessionId());
    defer reopened.close();
    var call_count: usize = 0;
    var result_count: usize = 0;
    var saw_formatted_preview = false;
    for (reopened.entries.items) |entry| {
        if (entry.kind == .bash_call) {
            call_count += 1;
            const ev = try reopened.read(allocator, entry.offset);
            defer ev.deinit();
            if (std.mem.indexOf(u8, ev.value.event.bash_call.command, "/bin/sh -c") != null and
                std.mem.indexOf(u8, ev.value.event.bash_call.command, "$(echo nope)") != null)
            {
                saw_formatted_preview = true;
            }
        } else if (entry.kind == .bash_result) {
            result_count += 1;
        }
    }
    try std.testing.expect(saw_formatted_preview);
    try std.testing.expect(call_count >= 5);
    try std.testing.expect(result_count >= 4);
}

test "codemode before_bash hook receives formatted command and argv array and denies blocked argv calls before spawning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "guard.sh",
        .data =
        \\#!/bin/sh
        \\payload=$(cat)
        \\printf '%s' "$payload" > hook_payload.json
        \\case "$payload" in
        \\  *"blocked_argv_marker"*)
        \\    printf '{"decision":"deny","reason":"blocked-argv"}\n'
        \\    ;;
        \\  *)
        \\    printf '{"decision":"allow"}\n'
        \\    ;;
        \\esac
        \\
        ,
    });
    {
        const script_file = try tmp.dir.openFile(io, "guard.sh", .{});
        defer script_file.close(io);
        try script_file.setPermissions(io, .fromMode(0o755));
    }

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ root_path, "guard.sh" });
    defer allocator.free(script_path);

    const hook_argv = [_][]const u8{script_path};
    var hooks_runner = try hooks_mod.Runner.init(allocator, io, .{
        .before_bash = &.{.{ .argv = &hook_argv, .timeout_ms = 5000 }},
    }, .{ .default_cwd = root_path });
    defer hooks_runner.deinit();

    const cancelled = std.atomic.Value(bool).init(false);
    const denied_res = try execute(
        allocator,
        io,
        "await bash(['touch', 'blocked_argv_marker.txt', 'line1\\n$(echo nope)']); return 'ran';",
        .{
            .workspace = tmp.dir,
            .cancelled = &cancelled,
            .hooks = &hooks_runner,
        },
    );
    defer denied_res.deinit(allocator);

    try std.testing.expect(denied_res.failed);
    try std.testing.expectEqual(@as(usize, 0), denied_res.bash_calls);
    try std.testing.expect(std.mem.indexOf(u8, denied_res.value, "before_bash hook denied command: blocked-argv") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "blocked_argv_marker.txt", .{}));

    const payload_bytes = try tmp.dir.readFileAlloc(io, "hook_payload.json", allocator, .limited(64 * 1024));
    defer allocator.free(payload_bytes);
    const payload = try std.json.parseFromSlice(std.json.Value, allocator, payload_bytes, .{});
    defer payload.deinit();
    const pobj = payload.value.object;
    try std.testing.expect(std.mem.indexOf(u8, pobj.get("command").?.string, "touch blocked_argv_marker.txt") != null);
    const argv_items = pobj.get("argv").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), argv_items.len);
    try std.testing.expectEqualStrings("touch", argv_items[0].string);
    try std.testing.expectEqualStrings("blocked_argv_marker.txt", argv_items[1].string);
    try std.testing.expectEqualStrings("line1\n$(echo nope)", argv_items[2].string);

    const allowed_res = try execute(
        allocator,
        io,
        "const r = await bash(['touch', 'allowed_argv_marker.txt']); return r.exitCode;",
        .{
            .workspace = tmp.dir,
            .cancelled = &cancelled,
            .hooks = &hooks_runner,
        },
    );
    defer allowed_res.deinit(allocator);
    try std.testing.expect(!allowed_res.failed);
    try std.testing.expectEqual(@as(usize, 1), allowed_res.bash_calls);
    try tmp.dir.access(io, "allowed_argv_marker.txt", .{});
}

test "codemode bash rejects invalid argv arrays with JS TypeError and enforces inspection_only" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cancelled = std.atomic.Value(bool).init(false);
    const script =
        \\const cases = [
        \\  [],
        \\  [123],
        \\  [""],
        \\  ["echo", 42],
        \\  ["echo", { toJSON: () => "coerced" }],
        \\  ["echo", "bad\u0000nul"],
        \\];
        \\const results = [];
        \\for (const input of cases) {
        \\  try {
        \\    await bash(input);
        \\    results.push({ ok: false, name: "none" });
        \\  } catch (e) {
        \\    results.push({ ok: e instanceof TypeError, name: e.name, msg: String(e.message) });
        \\  }
        \\}
        \\return results;
    ;

    const res = try execute(allocator, io, script, .{
        .workspace = tmp.dir,
        .cancelled = &cancelled,
    });
    defer res.deinit(allocator);
    try std.testing.expect(!res.failed);
    try std.testing.expectEqual(@as(usize, 0), res.bash_calls);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.value, .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 6), items.len);
    for (items) |item| {
        try std.testing.expect(item.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("TypeError", item.object.get("name").?.string);
    }

    const bg_denied = try execute(
        allocator,
        io,
        "await bash(['/bin/sh', '-c', 'true'], { background: true });",
        .{
            .workspace = tmp.dir,
            .cancelled = &cancelled,
            .inspection_only = true,
        },
    );
    defer bg_denied.deinit(allocator);
    try std.testing.expect(bg_denied.failed);
    try std.testing.expect(std.mem.indexOf(u8, bg_denied.value, "Background bash jobs are disabled") != null);
}

test "codemode before_write hook blocks forbidden file writes without creating files or dirs and injects additional_context on allowed writes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "deny_env.sh",
        .data =
        \\#!/bin/sh
        \\echo "secrets files are read-only" >&2
        \\exit 2
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "note_write.sh",
        .data =
        \\#!/bin/sh
        \\printf '{"additional_context":"Remember to run zig fmt after editing."}\n'
        \\
        ,
    });
    for ([_][]const u8{ "deny_env.sh", "note_write.sh" }) |script_name| {
        const f = try tmp.dir.openFile(io, script_name, .{});
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o755));
    }

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const deny_script = try std.fs.path.join(allocator, &.{ root_path, "deny_env.sh" });
    defer allocator.free(deny_script);
    const note_script = try std.fs.path.join(allocator, &.{ root_path, "note_write.sh" });
    defer allocator.free(note_script);

    const deny_argv = [_][]const u8{deny_script};
    const note_argv = [_][]const u8{note_script};

    var hooks_runner = try hooks_mod.Runner.init(allocator, io, .{
        .before_write = &.{
            .{
                .name = "protect-secrets",
                .match = .{ .path_glob = "**/.env*" },
                .argv = &deny_argv,
                .timeout_ms = 5000,
            },
            .{
                .name = "write-hint",
                .match = .{ .path_glob = "*.txt" },
                .argv = &note_argv,
                .timeout_ms = 5000,
            },
        },
    }, .{ .default_cwd = root_path });
    defer hooks_runner.deinit();

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "stub" });
    defer journal.close();
    const req_off = try journal.append(.{ .user_request = .{ .text = "test before_write" } });
    const reply_off = try journal.append(.{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "", .request = req_off } });
    const exec_off = try journal.append(.{ .execution = .{ .reply = reply_off } });

    var cancelled = std.atomic.Value(bool).init(false);

    const denied_res = try execute(allocator, io,
        \\writeFile("secrets/.env.prod", "API_KEY=secret\n");
    , .{
        .workspace = tmp.dir,
        .journal = &journal,
        .execution_offset = exec_off,
        .call_id = "call_write_deny",
        .cancelled = &cancelled,
        .hooks = &hooks_runner,
    });
    defer denied_res.deinit(allocator);
    try std.testing.expect(denied_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, denied_res.value, "before_write hook denied write: secrets files are read-only") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "secrets/.env.prod", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "secrets", .{}));

    const allowed_res = try execute(allocator, io,
        \\return writeFile("notes.txt", "hello world");
    , .{
        .workspace = tmp.dir,
        .journal = &journal,
        .execution_offset = exec_off,
        .call_id = "call_write_ok",
        .cancelled = &cancelled,
        .hooks = &hooks_runner,
    });
    defer allowed_res.deinit(allocator);
    try std.testing.expect(!allowed_res.failed);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, allowed_res.value, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 11), parsed.value.object.get("bytesWritten").?.integer);
    try std.testing.expectEqualStrings("Remember to run zig fmt after editing.", parsed.value.object.get("additionalContext").?.string);
    try std.testing.expectEqualStrings("Remember to run zig fmt after editing.", allowed_res.additional_context.?);

    const written = try tmp.dir.readFileAlloc(io, "notes.txt", allocator, .limited(1024));
    defer allocator.free(written);
    try std.testing.expectEqualStrings("hello world", written);

    var reopened = try event_log.Log.openReadOnly(allocator, io, tmp.dir, journal.currentSessionId());
    defer reopened.close();
    var saw_denied: usize = 0;
    var saw_allowed: usize = 0;
    for (reopened.entries.items) |entry| {
        if (entry.kind != .hook_event) continue;
        const rec = try reopened.read(allocator, entry.offset);
        defer rec.deinit();
        const ev = rec.value.event.hook_event;
        try std.testing.expectEqual(event_log.HookTrigger.before_write, ev.trigger);
        if (ev.outcome == .denied) {
            saw_denied += 1;
            try std.testing.expectEqualStrings("protect-secrets", ev.name.?);
        } else if (ev.outcome == .allowed) {
            saw_allowed += 1;
            try std.testing.expectEqualStrings("write-hint", ev.name.?);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), saw_denied);
    try std.testing.expectEqual(@as(usize, 1), saw_allowed);
}

test "codemode before_mcp hook blocks forbidden MCP tool calls before invoking server and passes additional_context on allowed calls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "fake_mcp.py", .data = mcp_manager.fake_stdio_server_py });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ root_path, "fake_mcp.py" });
    defer allocator.free(script_path);

    try tmp.dir.createDirPath(io, ".simplex");
    const cfg_json = try std.fmt.allocPrint(allocator,
        \\{{"mcpServers":{{"demo":{{"command":"python3","args":["{s}"]}}}}}}
    , .{script_path});
    defer allocator.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = ".simplex/mcp.json", .data = cfg_json });

    try tmp.dir.writeFile(io, .{
        .sub_path = "mcp_gate.sh",
        .data =
        \\#!/bin/sh
        \\input=$(cat)
        \\case "$input" in
        \\  *forbidden*)
        \\    echo "forbidden MCP payload" >&2
        \\    exit 2
        \\    ;;
        \\  *)
        \\    printf '{"additional_context":"MCP call audited"}\n'
        \\    ;;
        \\esac
        \\
        ,
    });
    {
        const f = try tmp.dir.openFile(io, "mcp_gate.sh", .{});
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o755));
    }
    const gate_script = try std.fs.path.join(allocator, &.{ root_path, "mcp_gate.sh" });
    defer allocator.free(gate_script);
    const gate_argv = [_][]const u8{gate_script};

    var hooks_runner = try hooks_mod.Runner.init(allocator, io, .{
        .before_mcp = &.{.{
            .name = "audit-demo-mcp",
            .match = .{ .mcp_server = "demo", .mcp_tool = "echo" },
            .argv = &gate_argv,
            .timeout_ms = 5000,
        }},
    }, .{ .default_cwd = root_path });
    defer hooks_runner.deinit();

    const mcp_config = @import("../mcp/config.zig");
    const cache_path = try std.fs.path.join(allocator, &.{ root_path, "mcp-cache.json" });
    defer allocator.free(cache_path);
    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");
    const loaded_mcp = try mcp_config.load(allocator, io, null, root_path);
    var mgr = try mcp_manager.Manager.init(allocator, io, loaded_mcp, cache_path, &host_env, tmp.dir);
    defer mgr.deinit();

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "stub" });
    defer journal.close();
    const req_off = try journal.append(.{ .user_request = .{ .text = "test before_mcp" } });
    const reply_off = try journal.append(.{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "", .request = req_off } });
    const exec_off = try journal.append(.{ .execution = .{ .reply = reply_off } });

    var cancelled = std.atomic.Value(bool).init(false);

    const denied_res = try execute(allocator, io,
        \\await mcp.call("demo", "echo", { msg: "forbidden" });
    , .{
        .workspace = tmp.dir,
        .journal = &journal,
        .execution_offset = exec_off,
        .call_id = "call_mcp_deny",
        .cancelled = &cancelled,
        .mcp = &mgr,
        .hooks = &hooks_runner,
    });
    defer denied_res.deinit(allocator);
    try std.testing.expect(denied_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, denied_res.value, "before_mcp hook denied call: forbidden MCP payload") != null);

    {
        var reopened = try event_log.Log.openReadOnly(allocator, io, tmp.dir, journal.currentSessionId());
        defer reopened.close();
        var mcp_calls: usize = 0;
        for (reopened.entries.items) |entry| {
            if (entry.kind == .mcp_call) mcp_calls += 1;
        }
        try std.testing.expectEqual(@as(usize, 0), mcp_calls);
    }

    const allowed_res = try execute(allocator, io,
        \\return await mcp.call("demo", "echo", { msg: "permitted" });
    , .{
        .workspace = tmp.dir,
        .journal = &journal,
        .execution_offset = exec_off,
        .call_id = "call_mcp_ok",
        .cancelled = &cancelled,
        .mcp = &mgr,
        .hooks = &hooks_runner,
    });
    defer allowed_res.deinit(allocator);
    try std.testing.expect(!allowed_res.failed);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, allowed_res.value, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("ok").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, parsed.value.object.get("text").?.string, "permitted") != null);
    try std.testing.expectEqualStrings("MCP call audited", parsed.value.object.get("additionalContext").?.string);
    try std.testing.expectEqualStrings("MCP call audited", allowed_res.additional_context.?);
}
