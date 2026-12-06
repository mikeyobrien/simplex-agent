const std = @import("std");
const acp = @import("../acp/client.zig");
const codemode = @import("../agent/codemode.zig");
const ToolContext = @import("tool_context.zig");
const Boundary = @import("isolation.zig").Boundary;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Flag = std.atomic.Value(bool);

pub const Backend = struct {
    executable: []const u8,
    binary: []const u8 = "agy",
    args: []const []const u8 = &acp.worker_agy_args,
    ensure_profile: bool = true,
};

pub fn checkBoundary(kind: Boundary.Kind) error{AcpWorkerBoundaryUnavailable}!void {
    switch (kind) {
        .shared, .readonly, .worktree => {},
        .container, .remote => return error.AcpWorkerBoundaryUnavailable,
    }
}

pub fn preflight(backend: Backend, allocator: Allocator, io: Io, cwd: []const u8, env: ?*const std.process.Environ.Map, model: []const u8, effort: ?[]const u8) !void {
    var token: u8 = 0;
    var client = try acp.AcpClient.init(allocator, io, .{
        .binary = backend.binary,
        .extra_args = backend.args,
        .cwd = cwd,
        .host_environ = env,
        .mcp_recall_exe = backend.executable,
        .ensure_agent_profile = backend.ensure_profile,
        .worker = .{
            .bridge = .{ .ctx = &token, .onCall = rejectPreflightCall },
            .deadline_ms = Io.Clock.awake.now(io).toMilliseconds() + 30_000,
            .advisory_only = true,
        },
    });
    defer client.deinit();
    try client.pinWorkerSelection(model, effort);
    try client.connect();
}

fn rejectPreflightCall(_: *anyopaque, allocator: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
    return .{ .err = .{ .message = try allocator.dupe(u8, "Tools are unavailable during loop preflight") } };
}

pub const Attempt = struct {
    backend: Backend,
    io: Io,
    tools: *ToolContext,
    model: []const u8,
    effort: ?[]const u8,
    system_prompt: []const u8,
    prompt: []const u8,
    deadline_ms: ?i64 = null,
    heartbeat_interval_ms: i64 = 30_000,
    job_cancel: *const Flag,
    observer: codemode.HostObserver,
    delegation: codemode.DelegationBridge,
    hooks: Hooks,

    pub const Hooks = struct {
        ctx: *anyopaque,
        is_current: *const fn (*anyopaque) bool,
        report_tool: *const fn (*anyopaque, []const u8) void,
        has_outcome: *const fn (*anyopaque) bool,
        take_soft_warning: *const fn (*anyopaque, Allocator) Allocator.Error!?[]u8,
        heartbeat: ?*const fn (*anyopaque) void = null,
    };

    pub fn run(self: Attempt, allocator: Allocator) !acp.PromptOutcome {
        try checkBoundary(self.tools.boundary.kind);
        var directory_buf: [std.fs.max_path_bytes]u8 = undefined;
        const directory = self.tools.subdir orelse self.tools.checkout orelse self.tools.backend.workspace orelse Io.Dir.cwd();
        const path_len = try directory.realPath(self.io, &directory_buf);

        var bridge = Bridge{ .attempt = self };
        const watchdog = try std.Thread.spawn(.{}, Bridge.watch, .{&bridge});
        defer {
            bridge.done.store(true, .release);
            watchdog.join();
        }
        var client = try acp.AcpClient.init(allocator, self.io, .{
            .binary = self.backend.binary,
            .extra_args = self.backend.args,
            .cwd = directory_buf[0..path_len],
            .host_environ = self.tools.backend.environ_map,
            .mcp_recall_exe = self.backend.executable,
            .ensure_agent_profile = self.backend.ensure_profile,
            .system_prompt_append = self.system_prompt,
            .worker = .{
                .bridge = .{ .ctx = &bridge, .onCall = Bridge.call },
                .deadline_ms = self.deadline_ms,
            },
        });
        defer client.deinit();
        defer bridge.cancelled.store(true, .release);
        try client.pinWorkerSelection(self.model, self.effort);
        if (!bridge.isActive()) return if (bridge.expired()) error.Timeout else error.Cancelled;
        const outcome = client.prompt(allocator, self.prompt, &bridge.cancelled, .{
            .ctx = &bridge,
            .onPromptSent = Bridge.openTools,
        }) catch |err| {
            return if (bridge.expired()) error.Timeout else err;
        };
        return outcome;
    }
};

const Bridge = struct {
    attempt: Attempt,
    cancelled: Flag = .init(false),
    done: Flag = .init(false),
    outcome_ready: Flag = .init(false),
    prompted: Flag = .init(false),
    accepting_actions: bool = false,
    calls: usize = 0,

    fn openTools(raw: *anyopaque) void {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        self.prompted.store(true, .release);
    }

    fn expired(self: *const Bridge) bool {
        const deadline_ms = self.attempt.deadline_ms orelse return false;
        return Io.Clock.awake.now(self.attempt.io).toMilliseconds() >= deadline_ms;
    }

    fn isActive(self: *const Bridge) bool {
        const attempt = self.attempt;
        return !self.cancelled.load(.acquire) and !attempt.job_cancel.load(.acquire) and
            !self.expired() and attempt.hooks.is_current(attempt.hooks.ctx);
    }

    fn watch(self: *Bridge) void {
        var last_heartbeat_ms = Io.Clock.awake.now(self.attempt.io).toMilliseconds();
        while (!self.done.load(.acquire)) {
            if (!self.isActive() or self.outcome_ready.load(.acquire)) {
                self.cancelled.store(true, .release);
                return;
            }
            if (self.attempt.hooks.heartbeat) |send_heartbeat| {
                const now_ms = Io.Clock.awake.now(self.attempt.io).toMilliseconds();
                if (self.attempt.heartbeat_interval_ms > 0 and now_ms - last_heartbeat_ms >= self.attempt.heartbeat_interval_ms) {
                    send_heartbeat(self.attempt.hooks.ctx);
                    last_heartbeat_ms = now_ms;
                }
            }
            self.attempt.io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
    }

    fn failure(allocator: Allocator, message: []const u8) Allocator.Error!codemode.DelegationCallResult {
        return .{ .err = .{ .message = try allocator.dupe(u8, message) } };
    }

    fn call(raw: *anyopaque, allocator: Allocator, method: []const u8, args: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        if (!self.isActive()) return failure(allocator, "The delegation attempt ended or its revision changed");
        if (!self.prompted.load(.acquire)) return failure(allocator, "The delegation prompt has not been sent");
        if (!std.mem.eql(u8, method, "codemode") or args.len != 2 or args[0] != .string or args[1] != .string) {
            return failure(allocator, "Expected the job-scoped codemode tool");
        }
        const attempt = self.attempt;
        if (attempt.hooks.has_outcome(attempt.hooks.ctx)) return failure(allocator, "The delegation already has an outcome");

        self.calls += 1;
        var call_buf: [64]u8 = undefined;
        const call_id = std.fmt.bufPrint(&call_buf, "acp-worker-{d}", .{self.calls}) catch unreachable;
        attempt.hooks.report_tool(attempt.hooks.ctx, args[1].string);
        self.accepting_actions = true;
        defer {
            self.accepting_actions = false;
            if (attempt.hooks.has_outcome(attempt.hooks.ctx)) self.outcome_ready.store(true, .release);
        }
        const result = attempt.tools.execute(args[0].string, .{
            .call_id = call_id,
            .cancelled = &self.cancelled,
            .observer = attempt.observer,
            .delegation = .{ .ctx = self, .onCall = delegate },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failure(allocator, @errorName(err)),
        };
        defer result.deinit(attempt.tools.backend.allocator);
        if (!self.isActive()) return failure(allocator, "The delegation attempt ended or its revision changed");
        if (!attempt.hooks.has_outcome(attempt.hooks.ctx)) {
            if (try attempt.hooks.take_soft_warning(attempt.hooks.ctx, allocator)) |warning| {
                defer allocator.free(warning);
                const text = try std.json.Stringify.valueAlloc(allocator, .{ .tool_output = result.value, .soft_budget_warning = warning }, .{});
                return if (result.failed) .{ .err = .{ .message = text } } else .{ .json = text };
            }
        }
        if (result.failed) return failure(allocator, result.value);
        return .{ .json = try allocator.dupe(u8, result.value) };
    }

    fn delegate(raw: *anyopaque, allocator: Allocator, method: []const u8, args: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        const attempt = self.attempt;
        if (!self.accepting_actions or !self.isActive()) return failure(allocator, "The delegation attempt ended or its revision changed");
        if (attempt.hooks.has_outcome(attempt.hooks.ctx)) return failure(allocator, "The delegation already has an outcome");
        for ([_][]const u8{ "progress", "question", "split", "finish", "emit", "wake", "handoff", "wakeNow", "snooze" }) |allowed| {
            if (std.mem.eql(u8, method, allowed)) return attempt.delegation.onCall(attempt.delegation.ctx, allocator, method, args);
        }
        return failure(allocator, "This delegation cannot call foreground delegation tools");
    }
};
