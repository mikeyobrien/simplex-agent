const std = @import("std");
const acp = @import("../acp/client.zig");
const codex_appserver = @import("../codex_appserver/client.zig");
const codemode = @import("../agent/codemode.zig");
const turn_policy = @import("../agent/turn_policy.zig");
const ToolContext = @import("tool_context.zig");
const Boundary = @import("isolation.zig").Boundary;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Flag = std.atomic.Value(bool);

pub const AcpBackend = acp.Backend;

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

pub fn checkOptional(backend: AcpBackend, kind: Boundary.Kind, env: ?*const std.process.Environ.Map, effort: bool) !void {
    if (kind != .readonly) return error.OptionalAcpWorkerBoundaryUnavailable;
    if (backend == .claude_sdk and effort) return error.OptionalAcpEffortUnavailable;
    const host = env orelse return error.OptionalAcpNotConfigured;
    var args: [1][]const u8 = undefined;
    const launch = acp.backend_mod.launch(backend, host, &args);
    if (!launch.configured()) return error.OptionalAcpNotConfigured;
    if (std.mem.trim(u8, host.get(backend.apiKeyName()) orelse "", " \t\r\n").len == 0) return error.OptionalAcpAuthUnavailable;
}

pub fn checkCodex(allocator: Allocator, io: Io, kind: Boundary.Kind, env: ?*const std.process.Environ.Map) !void {
    try checkBoundary(kind);
    const bin = codex_appserver.resolveBinaryAlloc(allocator, io, null, env) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound => return error.CodexAppServerNotFound,
    };
    allocator.free(bin);
}

pub const PreflightOptions = struct {
    require_advertised_model: bool = false,
    timeout_ms: i64 = 30_000,
};

pub fn preflight(backend: Backend, allocator: Allocator, io: Io, cwd: []const u8, env: ?*const std.process.Environ.Map, model: []const u8, effort: ?[]const u8, options: PreflightOptions) !void {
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
            .deadline_ms = Io.Clock.awake.now(io).toMilliseconds() + options.timeout_ms,
            .advisory_only = true,
        },
    });
    defer client.deinit();
    try client.pinWorkerSelection(model, effort);
    try client.connect();
    if (options.require_advertised_model) {
        if (client.available_models.len == 0) return error.WorkerCatalogUnavailable;
        for (client.available_models) |id| {
            if (std.mem.eql(u8, model, id)) return;
        }
        return error.WorkerModelNotAdvertised;
    }
}

fn rejectPreflightCall(_: *anyopaque, allocator: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
    return .{ .err = .{ .message = try allocator.dupe(u8, "Tools are unavailable during worker selection") } };
}

pub const Attempt = struct {
    backend: Backend,
    optional_backend: ?AcpBackend = null,
    io: Io,
    tools: *ToolContext,
    model: []const u8,
    effort: ?[]const u8,
    system_prompt: []const u8,
    prompt: []const u8,
    deadline_ms: ?i64 = null,
    heartbeat_interval_ms: i64 = 30_000,
    outcome_drain_grace_ms: i64 = 500,
    job_cancel: *const Flag,
    observer: codemode.HostObserver,
    delegation: codemode.DelegationBridge,
    hooks: Hooks,

    pub const Hooks = struct {
        ctx: *anyopaque,
        is_current: *const fn (*anyopaque) bool,
        report_tool: *const fn (*anyopaque, []const u8) void,
        has_outcome: *const fn (*anyopaque) bool,
        heartbeat: ?*const fn (*anyopaque) void = null,
    };

    pub fn run(self: Attempt, allocator: Allocator) !acp.PromptOutcome {
        var detail: ?[]u8 = null;
        defer if (detail) |msg| allocator.free(msg);
        return self.runWithDetail(allocator, &detail);
    }

    pub fn runWithDetail(self: Attempt, allocator: Allocator, detail: *?[]u8) !acp.PromptOutcome {
        if (self.optional_backend) |backend| {
            if (backend == .codex) {
                try checkCodex(allocator, self.io, self.tools.boundary.kind, self.tools.backend.environ_map);
            } else {
                try checkOptional(backend, self.tools.boundary.kind, self.tools.backend.environ_map, self.effort != null);
            }
        } else try checkBoundary(self.tools.boundary.kind);
        var directory_buf: [std.fs.max_path_bytes]u8 = undefined;
        const directory = self.tools.subdir orelse self.tools.checkout orelse self.tools.backend.workspace orelse Io.Dir.cwd();
        const path_len = try directory.realPath(self.io, &directory_buf);

        var bridge = Bridge{ .attempt = self };
        const watchdog = try std.Thread.spawn(.{}, Bridge.watch, .{&bridge});
        defer {
            bridge.finish();
            watchdog.join();
        }
        const worker: acp.Worker = .{
            .bridge = .{ .ctx = &bridge, .onCall = Bridge.call },
            .deadline_ms = self.deadline_ms,
            .disable_recall = self.tools.disable_recall,
            .allow_default_model = (self.optional_backend == .codex_acp or self.optional_backend == .codex) and std.mem.eql(u8, self.model, "default"),
        };
        const is_codex = self.optional_backend == .codex;
        const codex_mcp_exe: ?[]const u8 = if (self.backend.executable.len > 0) self.backend.executable else null;
        var client = if (is_codex) try acp.AcpClient.initCodexAppServer(allocator, self.io, .{
            .cwd = directory_buf[0..path_len],
            .host_environ = self.tools.backend.environ_map,
            .mcp_recall_exe = codex_mcp_exe,
            .system_prompt_append = if (self.system_prompt.len > 0) self.system_prompt else null,
            .sandbox = if (self.tools.boundary.kind == .readonly or self.tools.readonly_hat) .read_only else .workspace_write,
            .approval_policy = .never,
            .worker = if (codex_mcp_exe != null) worker else null,
        }) else if (self.optional_backend) |backend| try acp.AcpClient.initOptional(
            allocator,
            self.io,
            backend,
            directory_buf[0..path_len],
            self.tools.backend.environ_map.?,
            worker,
        ) else try acp.AcpClient.init(allocator, self.io, .{
            .binary = self.backend.binary,
            .extra_args = self.backend.args,
            .cwd = directory_buf[0..path_len],
            .host_environ = self.tools.backend.environ_map,
            .mcp_recall_exe = self.backend.executable,
            .ensure_agent_profile = self.backend.ensure_profile,
            .system_prompt_append = self.system_prompt,
            .worker = worker,
        });
        defer client.deinit();
        defer bridge.finish();
        if (!worker.allow_default_model) {
            try client.pinWorkerSelection(self.model, self.effort);
        } else if (self.effort) |effort| {
            try client.setEffort(effort);
        }
        if (!bridge.isActive()) return if (bridge.expired()) error.Timeout else error.Cancelled;
        const outcome = client.prompt(allocator, self.prompt, &bridge.client_cancel, .{
            .ctx = &bridge,
            .onPromptSent = if (self.optional_backend == null or is_codex) Bridge.openTools else null,
            .onToolUpdate = if (self.optional_backend != null) Bridge.reportExternalTool else null,
        }) catch |err| {
            if (classifyPromptError(err, bridge.expired())) |mapped| return mapped;
            if (self.optional_backend != null) if (client.lastErrorMessage()) |message| {
                detail.* = try allocator.dupe(u8, message);
            };
            return err;
        };
        return outcome;
    }
};

const WorkerPhase = enum(u8) {
    starting,
    prompted,
    in_tool_call,
    outcome_recorded,
    cancelled,
    finished,

    fn isLive(self: WorkerPhase) bool {
        return switch (self) {
            .starting, .prompted, .in_tool_call => true,
            .outcome_recorded, .cancelled, .finished => false,
        };
    }
};

fn classifyPromptError(err: acp.ClientError, is_expired: bool) ?acp.ClientError {
    if (is_expired and (err == error.Cancelled or err == error.Timeout)) {
        return error.Timeout;
    }
    return null;
}

const Bridge = struct {
    attempt: Attempt,
    phase: std.atomic.Value(WorkerPhase) = .init(.starting),
    client_cancel: Flag = .init(false),
    outcome_recorded_ms: std.atomic.Value(i64) = .init(0),
    calls: std.atomic.Value(usize) = .init(0),

    fn reportExternalTool(raw: *anyopaque, _: bool, event: @import("../acp/protocol.zig").ToolEvent) void {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        if (self.isActive() and event.status.isTerminal()) self.attempt.hooks.report_tool(self.attempt.hooks.ctx, event.title);
    }

    fn openTools(raw: *anyopaque) void {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        _ = self.phase.cmpxchgStrong(.starting, .prompted, .acq_rel, .acquire);
    }

    fn finish(self: *Bridge) void {
        self.client_cancel.store(true, .release);
        var cur = self.phase.load(.acquire);
        while (cur != .finished) {
            if (self.phase.cmpxchgWeak(cur, .finished, .acq_rel, .acquire)) |observed| {
                cur = observed;
            } else break;
        }
    }

    fn tryCancel(self: *Bridge) bool {
        var cur = self.phase.load(.acquire);
        while (cur.isLive()) {
            if (self.phase.cmpxchgWeak(cur, .cancelled, .acq_rel, .acquire)) |observed| {
                cur = observed;
            } else {
                self.client_cancel.store(true, .release);
                return true;
            }
        }
        if (cur == .cancelled) {
            self.client_cancel.store(true, .release);
            return true;
        }
        return false;
    }

    fn expired(self: *const Bridge) bool {
        const deadline_ms = self.attempt.deadline_ms orelse return false;
        return Io.Clock.awake.now(self.attempt.io).toMilliseconds() >= deadline_ms;
    }

    fn isExternallyActive(self: *const Bridge) bool {
        const attempt = self.attempt;
        return !attempt.job_cancel.load(.acquire) and
            !self.expired() and
            attempt.hooks.is_current(attempt.hooks.ctx);
    }

    fn isActive(self: *const Bridge) bool {
        const cur = self.phase.load(.acquire);
        return cur.isLive() and self.isExternallyActive();
    }

    fn watch(self: *Bridge) void {
        var last_heartbeat_ms = Io.Clock.awake.now(self.attempt.io).toMilliseconds();
        while (true) {
            const cur = self.phase.load(.acquire);
            if (cur == .finished or cur == .cancelled) {
                if (cur == .cancelled) self.client_cancel.store(true, .release);
                return;
            }
            if (cur == .outcome_recorded) {
                const now_ms = Io.Clock.awake.now(self.attempt.io).toMilliseconds();
                const recorded_ms = self.outcome_recorded_ms.load(.acquire);
                const grace = @max(self.attempt.outcome_drain_grace_ms, 0);
                if (!self.isExternallyActive() or (recorded_ms > 0 and now_ms - recorded_ms >= grace)) {
                    self.client_cancel.store(true, .release);
                    return;
                }
                self.attempt.io.sleep(.fromMilliseconds(25), .awake) catch {};
                continue;
            }
            if (!self.isExternallyActive()) {
                _ = self.tryCancel();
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
        if (!self.isExternallyActive()) return failure(allocator, "The delegation attempt ended or its revision changed");
        const initial_phase = self.phase.load(.acquire);
        if (initial_phase == .starting) return failure(allocator, "The delegation prompt has not been sent");
        if (initial_phase == .outcome_recorded) return failure(allocator, "The delegation already has an outcome");
        if (!initial_phase.isLive()) return failure(allocator, "The delegation attempt ended or its revision changed");
        if (!std.mem.eql(u8, method, "codemode") or args.len != 2 or args[0] != .string or args[1] != .string) {
            return failure(allocator, "Expected the job-scoped codemode tool");
        }
        const attempt = self.attempt;
        if (attempt.hooks.has_outcome(attempt.hooks.ctx)) return failure(allocator, "The delegation already has an outcome");

        if (self.phase.cmpxchgStrong(.prompted, .in_tool_call, .acq_rel, .acquire)) |observed| {
            if (observed == .outcome_recorded) return failure(allocator, "The delegation already has an outcome");
            return failure(allocator, "The delegation attempt ended or its revision changed");
        }

        const call_num = self.calls.fetchAdd(1, .acq_rel) + 1;
        var call_buf: [64]u8 = undefined;
        const call_id = std.fmt.bufPrint(&call_buf, "acp-worker-{d}", .{call_num}) catch unreachable;
        attempt.hooks.report_tool(attempt.hooks.ctx, args[1].string);
        defer {
            if (attempt.hooks.has_outcome(attempt.hooks.ctx)) {
                self.outcome_recorded_ms.store(Io.Clock.awake.now(attempt.io).toMilliseconds(), .release);
                _ = self.phase.cmpxchgStrong(.in_tool_call, .outcome_recorded, .acq_rel, .acquire);
            } else {
                _ = self.phase.cmpxchgStrong(.in_tool_call, .prompted, .acq_rel, .acquire);
            }
        }
        const result = attempt.tools.execute(args[0].string, .{
            .call_id = call_id,
            .cancelled = &self.client_cancel,
            .observer = attempt.observer,
            .delegation = .{ .ctx = self, .onCall = delegate },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failure(allocator, @errorName(err)),
        };
        defer result.deinit(attempt.tools.backend.allocator);
        if (self.phase.load(.acquire) != .in_tool_call or !self.isExternallyActive()) {
            return failure(allocator, "The delegation attempt ended or its revision changed");
        }
        const clean_value = try turn_policy.stripChatTemplateTokens(allocator, result.value);
        if (result.failed) {
            defer allocator.free(clean_value);
            return failure(allocator, clean_value);
        }
        return .{ .json = clean_value };
    }

    fn delegate(raw: *anyopaque, allocator: Allocator, method: []const u8, args: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        const attempt = self.attempt;
        if (self.phase.load(.acquire) != .in_tool_call or !self.isExternallyActive()) {
            return failure(allocator, "The delegation attempt ended or its revision changed");
        }
        if (attempt.hooks.has_outcome(attempt.hooks.ctx)) return failure(allocator, "The delegation already has an outcome");
        for ([_][]const u8{ "progress", "question", "split", "finish", "emit", "wake", "handoff", "wakeNow", "snooze" }) |allowed| {
            if (std.mem.eql(u8, method, allowed)) return attempt.delegation.onCall(attempt.delegation.ctx, allocator, method, args);
        }
        return failure(allocator, "This delegation cannot call foreground delegation tools");
    }
};

test "acp_worker with disable_recall propagates disable-recall env, omits recall_* MCP tools, and blocks codemode recall()" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const event_bus = @import("../acp/event_bus.zig");
    const journal = @import("../journal/event_log.zig");
    const recall_server = @import("../mcp/recall_server.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try journal.SessionWriter.open(allocator, io, tmp.dir);
    defer writer.close();
    _ = try writer.append(.{ .user_request = .{ .text = "ACP_RECALL_SECRET_TOKEN_99" } });

    try tmp.dir.writeFile(io, .{
        .sub_path = "peer.py",
        .data =
        \\import json, os, socket, sys
        \\def send(obj):
        \\    sys.stdout.write(json.dumps(obj) + chr(10))
        \\    sys.stdout.flush()
        \\def result(mid, res): send(dict(jsonrpc='2.0', id=mid, result=res))
        \\def config():
        \\    return [
        \\        dict(id='model', type='select', currentValue='fixed-model', options=[dict(value='fixed-model', name='fixed-model')]),
        \\        dict(id='thought_level', type='select', currentValue='low', options=[dict(value='low', name='low')]),
        \\    ]
        \\for line in sys.stdin:
        \\    msg = json.loads(line)
        \\    mid, method, params = msg.get('id'), msg.get('method'), msg.get('params', {})
        \\    if method == 'initialize':
        \\        result(mid, dict(protocolVersion=1, agentCapabilities=dict(_meta=dict(antigravity=dict(systemPrompt=dict(append=True))))))
        \\    elif method == 'session/new':
        \\        mcp_env = {e['name']: e['value'] for e in params['mcpServers'][0]['env']}
        \\        assert 'SIMPLEX_ACP_WORKER_SOCKET' in mcp_env
        \\        assert mcp_env.get('SIMPLEX_ACP_WORKER_DISABLE_RECALL') == '1'
        \\        assert os.environ.get('SIMPLEX_ACP_WORKER_DISABLE_RECALL') == '1'
        \\        assert 'recall' not in params['_meta']['antigravity']['systemPrompt']['append'].lower()
        \\        result(mid, dict(sessionId='s-evidence-only', configOptions=config()))
        \\    elif method == 'session/prompt':
        \\        with socket.socket(socket.AF_UNIX) as bridge:
        \\            bridge.connect(os.environ['SIMPLEX_ACP_WORKER_SOCKET'])
        \\            bridge.sendall((json.dumps(dict(method='codemode', args=["return await recall('ACP_RECALL_SECRET_TOKEN_99', 5);", 'Try recall'])) + chr(10)).encode())
        \\            blocked = json.loads(bridge.makefile().readline())
        \\            assert blocked['kind'] == 'err' and 'disabled' in blocked['message'], blocked
        \\        with socket.socket(socket.AF_UNIX) as bridge:
        \\            bridge.connect(os.environ['SIMPLEX_ACP_WORKER_SOCKET'])
        \\            bridge.sendall((json.dumps(dict(method='codemode', args=["delegate.finish('reviewed without recall'); return 'done';", 'Finish'])) + chr(10)).encode())
        \\            ok = json.loads(bridge.makefile().readline())
        \\            assert ok['kind'] == 'json', ok
        \\    elif method == 'session/cancel':
        \\        assert params['sessionId'] == 's-evidence-only'
        \\        break
        \\    else:
        \\        raise AssertionError(method)
        ,
    });

    const backend: ToolContext.Backend = .{
        .allocator = allocator,
        .io = io,
        .state_dir = tmp.dir,
        .workspace = tmp.dir,
        .environ_map = null,
        .mcp = null,
    };
    var prepared = try backend.prepare(null, .{ .kind = .shared }, null);
    defer prepared.deinit(allocator);
    var tools = try backend.attach(null, prepared);
    defer _ = tools.teardown();
    tools.disable_recall = true;

    const State = struct {
        finished: std.atomic.Value(bool) = .init(false),
        fn isCurrent(_: *anyopaque) bool {
            return true;
        }
        fn reportTool(_: *anyopaque, _: []const u8) void {}
        fn hasOutcome(raw: *anyopaque) bool {
            const s: *@This() = @ptrCast(@alignCast(raw));
            return s.finished.load(.acquire);
        }
        fn onDelegate(raw: *anyopaque, alloc: Allocator, method: []const u8, _: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
            const s: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, method, "finish")) s.finished.store(true, .release);
            return .{ .json = try alloc.dupe(u8, "{\"ok\":true}") };
        }
        fn onTool(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
            card.deinit(std.testing.allocator);
        }
    };
    var state = State{};
    const cancel = Flag.init(false);
    const peer_args = [_][]const u8{"peer.py"};
    const attempt: Attempt = .{
        .backend = .{ .executable = "/simplex-test", .binary = "python3", .args = &peer_args, .ensure_profile = false },
        .io = io,
        .tools = &tools,
        .model = "fixed-model",
        .effort = "low",
        .system_prompt = "Evidence-only reviewer prompt without prior log lookup.",
        .prompt = "Review commit abcdef1",
        .deadline_ms = Io.Clock.awake.now(io).toMilliseconds() + 10_000,
        .job_cancel = &cancel,
        .observer = .{ .ctx = &state, .onToolStarted = State.onTool, .onToolFinished = State.onTool },
        .delegation = .{ .ctx = &state, .onCall = State.onDelegate },
        .hooks = .{
            .ctx = &state,
            .is_current = State.isCurrent,
            .report_tool = State.reportTool,
            .has_outcome = State.hasOutcome,
        },
    };
    try std.testing.expectError(error.Cancelled, attempt.run(allocator));
    try std.testing.expect(state.finished.load(.acquire));

    try std.testing.expectEqualStrings("SIMPLEX_ACP_WORKER_DISABLE_RECALL", event_bus.worker_disable_recall_env_var_name);
    const list_reply = (try recall_server.handleRequestLineWithContext(allocator, io, .{
        .workspace = tmp.dir,
        .worker = .{ .ctx = &state, .onCall = State.onDelegate },
        .disable_recall = true,
    }, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    defer allocator.free(list_reply);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall_search") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall_read_event") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall_read_turn") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall") == null);
}

test "optional worker checks separate a missing adapter path from a missing API key" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try std.testing.expectError(error.OptionalAcpNotConfigured, checkOptional(.claude_sdk, .readonly, null, false));
    try std.testing.expectError(error.OptionalAcpNotConfigured, checkOptional(.codex_acp, .readonly, &env, false));
    try env.put("SIMPLEX_CLAUDE_SDK_NODE", "node");
    try env.put("SIMPLEX_CLAUDE_SDK_BRIDGE", "bridge.mjs");
    try env.put("ANTHROPIC_API_KEY", "fixture-key");
    try std.testing.expectError(error.OptionalAcpNotConfigured, checkOptional(.claude_sdk, .readonly, &env, false));
    try env.put("SIMPLEX_CLAUDE_SDK_NODE", "/nonexistent/node");
    try env.put("SIMPLEX_CLAUDE_SDK_BRIDGE", "/nonexistent/bridge.mjs");
    try env.put("ANTHROPIC_API_KEY", " \t");
    try std.testing.expectError(error.OptionalAcpAuthUnavailable, checkOptional(.claude_sdk, .readonly, &env, false));
    try env.put("ANTHROPIC_API_KEY", "fixture-key");
    try checkOptional(.claude_sdk, .readonly, &env, false);
    try std.testing.expectError(error.OptionalAcpEffortUnavailable, checkOptional(.claude_sdk, .readonly, &env, true));
    try std.testing.expectError(error.OptionalAcpWorkerBoundaryUnavailable, checkOptional(.claude_sdk, .shared, &env, false));
    try env.put("SIMPLEX_CODEX_ACP_BIN", "/nonexistent/codex-acp");
    try std.testing.expectError(error.OptionalAcpAuthUnavailable, checkOptional(.codex_acp, .readonly, &env, false));
    try env.put("SIMPLEX_CODEX_ACP_API_KEY", "fixture-key");
    try checkOptional(.codex_acp, .readonly, &env, true);
}

test "WorkerPhase CAS state machine prevents Bridge.watch from cancelling within 25ms after delegate.finish and preserves non-timeout errors" {
    try std.testing.expectEqual(@as(?acp.ClientError, error.Timeout), classifyPromptError(error.Cancelled, true));
    try std.testing.expectEqual(@as(?acp.ClientError, error.Timeout), classifyPromptError(error.Timeout, true));
    try std.testing.expectEqual(@as(?acp.ClientError, null), classifyPromptError(error.OutOfMemory, true));
    try std.testing.expectEqual(@as(?acp.ClientError, null), classifyPromptError(error.WorkerCapabilityUnavailable, true));
    try std.testing.expectEqual(@as(?acp.ClientError, null), classifyPromptError(error.InvalidModel, true));
    try std.testing.expectEqual(@as(?acp.ClientError, null), classifyPromptError(error.Cancelled, false));

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const backend: ToolContext.Backend = .{
        .allocator = allocator,
        .io = io,
        .state_dir = tmp.dir,
        .workspace = tmp.dir,
        .environ_map = null,
        .mcp = null,
    };
    var prepared = try backend.prepare(null, .{ .kind = .shared }, null);
    defer prepared.deinit(allocator);
    var tools = try backend.attach(null, prepared);
    defer _ = tools.teardown();

    const HookState = struct {
        current: bool = true,
        outcome: std.atomic.Value(bool) = .init(false),
        fn isCurrent(raw: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(raw))).current;
        }
        fn reportTool(_: *anyopaque, _: []const u8) void {}
        fn hasOutcome(raw: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(raw))).outcome.load(.acquire);
        }
        fn onDlg(raw: *anyopaque, a: Allocator, method: []const u8, _: []const std.json.Value) Allocator.Error!codemode.DelegationCallResult {
            const st: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, method, "finish")) st.outcome.store(true, .release);
            return .{ .json = try a.dupe(u8, "{\"ok\":true}") };
        }
        fn onTool(_: *anyopaque, card: @import("../agent/tools.zig").ToolCard) void {
            card.deinit(std.testing.allocator);
        }
    };

    var hooks_state = HookState{};
    var job_cancel = Flag.init(false);
    var bridge = Bridge{
        .attempt = .{
            .backend = .{ .executable = "" },
            .io = io,
            .tools = &tools,
            .model = "m1",
            .effort = null,
            .system_prompt = "",
            .prompt = "test",
            .outcome_drain_grace_ms = 250,
            .job_cancel = &job_cancel,
            .observer = .{ .ctx = &hooks_state, .onToolStarted = HookState.onTool, .onToolFinished = HookState.onTool },
            .delegation = .{ .ctx = &hooks_state, .onCall = HookState.onDlg },
            .hooks = .{
                .ctx = &hooks_state,
                .is_current = HookState.isCurrent,
                .report_tool = HookState.reportTool,
                .has_outcome = HookState.hasOutcome,
            },
        },
    };

    const pre_prompt = try Bridge.call(&bridge, allocator, "codemode", &.{ .{ .string = "return 1;" }, .{ .string = "t" } });
    defer switch (pre_prompt) {
        .json => |j| allocator.free(j),
        .err => |e| allocator.free(e.message),
        .started => unreachable,
    };
    try std.testing.expect(pre_prompt == .err);

    Bridge.openTools(&bridge);
    try std.testing.expectEqual(WorkerPhase.prompted, bridge.phase.load(.acquire));

    const watchdog = try std.Thread.spawn(.{}, Bridge.watch, .{&bridge});
    defer {
        bridge.finish();
        watchdog.join();
    }

    const res = try Bridge.call(&bridge, allocator, "codemode", &.{
        .{ .string = "delegate.finish('done'); return 'ok';" },
        .{ .string = "finish-call" },
    });
    defer switch (res) {
        .json => |j| allocator.free(j),
        .err => |e| allocator.free(e.message),
        .started => unreachable,
    };
    try std.testing.expect(res == .json);
    try std.testing.expectEqual(WorkerPhase.outcome_recorded, bridge.phase.load(.acquire));

    try io.sleep(.fromMilliseconds(60), .awake);
    try std.testing.expect(!bridge.client_cancel.load(.acquire));
    try std.testing.expectEqual(WorkerPhase.outcome_recorded, bridge.phase.load(.acquire));

    const second = try Bridge.call(&bridge, allocator, "codemode", &.{ .{ .string = "return 2;" }, .{ .string = "t2" } });
    defer switch (second) {
        .json => |j| allocator.free(j),
        .err => |e| allocator.free(e.message),
        .started => unreachable,
    };
    try std.testing.expect(second == .err);
}
