const std = @import("std");
const bash_mod = @import("agent/bash.zig");
const config_mod = @import("config.zig");
const event_log = @import("journal/event_log.zig");
const instructions = @import("instructions.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const payload_version: u32 = 1;
pub const max_command_bytes: usize = 16 * 1024;
pub const max_write_preview_bytes: usize = 4 * 1024;
pub const max_mcp_arguments_bytes: usize = 16 * 1024;
pub const max_additional_context_bytes: usize = 4 * 1024;
pub const max_text_bytes: usize = 2048;
pub const max_title_bytes: usize = 256;
pub const max_reason_bytes: usize = 512;
pub const max_output_bytes: usize = 64 * 1024;
pub const max_pending_notifications: usize = 64;

pub const BeforeTurnInput = struct {
    prompt: []const u8,
    cwd: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    message_count: usize = 0,
    session_id: []const u8 = "",
    request_offset: ?event_log.Offset = null,
    journal: ?*event_log.SessionWriter = null,
    blob_workspace: ?Io.Dir = null,
};

pub const BeforeTurnEndInput = struct {
    prompt: []const u8 = "",
    response_text: []const u8,
    cwd: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    model_calls: usize = 0,
    continuation_count: u32 = 0,
    session_id: []const u8 = "",
    request_offset: ?event_log.Offset = null,
    journal: ?*event_log.SessionWriter = null,
    blob_workspace: ?Io.Dir = null,
};

pub const BeforeBashInput = struct {
    command: []const u8,
    argv: ?[]const []const u8 = null,
    cwd: []const u8 = "",
    background: bool = false,
    timeout_ms: ?u64 = null,
    call_id: []const u8 = "",
    session_id: []const u8 = "",
    execution_offset: ?event_log.Offset = null,
    journal: ?*event_log.SessionWriter = null,
    blob_workspace: ?Io.Dir = null,
};

pub const BeforeWriteInput = struct {
    path: []const u8,
    resolved_path: []const u8,
    content: []const u8,
    cwd: []const u8 = "",
    call_id: []const u8 = "",
    session_id: []const u8 = "",
    execution_offset: ?event_log.Offset = null,
    journal: ?*event_log.SessionWriter = null,
    blob_workspace: ?Io.Dir = null,
};

pub const BeforeMcpInput = struct {
    server: []const u8,
    tool: []const u8,
    arguments_json: []const u8 = "{}",
    cwd: []const u8 = "",
    call_id: []const u8 = "",
    session_id: []const u8 = "",
    execution_offset: ?event_log.Offset = null,
    journal: ?*event_log.SessionWriter = null,
    blob_workspace: ?Io.Dir = null,
};

pub const GateDecision = struct {
    allowed: bool,
    reason: ?[]u8 = null,
    additional_context: ?[]u8 = null,
    additional_context_blob: ?[]u8 = null,
    additional_context_truncated: bool = false,
    hook_name: ?[]u8 = null,
    cap_reached: bool = false,

    pub fn deinit(self: GateDecision, allocator: Allocator) void {
        if (self.reason) |r| allocator.free(r);
        if (self.additional_context) |ctx| allocator.free(ctx);
        if (self.additional_context_blob) |blob| allocator.free(blob);
        if (self.hook_name) |n| allocator.free(n);
    }
};

pub const BeforeBashDecision = GateDecision;

pub const TurnDoneInput = struct {
    status: event_log.TurnOutcome,
    summary: []const u8 = "",
    elapsed_ms: u64 = 0,
    model_calls: usize = 0,
    provider: []const u8 = "",
    model: []const u8 = "",
    usage: ?event_log.Usage = null,
    session_id: []const u8 = "",
    request_offset: ?event_log.Offset = null,
};

pub const DelegationInput = struct {
    job_id: []const u8,
    title: []const u8 = "",
    summary: []const u8 = "",
    recipient: []const u8 = "",
    session_id: []const u8 = "",
};

pub const NeedsYouInput = struct {
    job_id: []const u8,
    title: []const u8 = "",
    prompt: []const u8 = "",
    choices: []const []const u8 = &.{},
    session_id: []const u8 = "",
};

pub const MatchContext = struct {
    cwd: []const u8 = "",
    command: ?[]const u8 = null,
    argv: ?[]const []const u8 = null,
    path: ?[]const u8 = null,
    resolved_path: ?[]const u8 = null,
    mcp_server: ?[]const u8 = null,
    mcp_tool: ?[]const u8 = null,
    status: ?[]const u8 = null,
};

pub const RunnerOptions = struct {
    environ_map: ?*const std.process.Environ.Map = null,
    default_cwd: ?[]const u8 = null,
    journal: ?*event_log.SessionWriter = null,
    trust_store_path: ?[]const u8 = null,
};

const PendingNotification = struct {
    trigger: event_log.HookTrigger,
    payload_json: []u8,
    request_offset: ?event_log.Offset = null,
    job_id: ?[]u8 = null,
    match_status: ?[]u8 = null,

    fn deinit(self: PendingNotification, allocator: Allocator) void {
        allocator.free(self.payload_json);
        if (self.job_id) |id| allocator.free(id);
        if (self.match_status) |st| allocator.free(st);
    }
};

const ParsedGateOutput = struct {
    allowed: bool,
    reason: ?[]u8 = null,
    additional_context: ?[]u8 = null,

    fn deinit(self: ParsedGateOutput, allocator: Allocator) void {
        if (self.reason) |r| allocator.free(r);
        if (self.additional_context) |ctx| allocator.free(ctx);
    }
};

const EvaluatedGateStep = struct {
    outcome: event_log.HookOutcome,
    allowed: bool,
    reason: ?[]u8 = null,
    additional_context: ?[]u8 = null,

    fn deinit(self: EvaluatedGateStep, allocator: Allocator) void {
        if (self.reason) |r| allocator.free(r);
        if (self.additional_context) |ctx| allocator.free(ctx);
    }
};

pub const Runner = struct {
    allocator: Allocator,
    io: Io,
    hooks_arena: std.heap.ArenaAllocator,
    config: config_mod.HooksConfig,
    environ_map: ?*const std.process.Environ.Map = null,
    default_cwd: ?[]u8 = null,
    trust_store_path: ?[]u8 = null,

    journal_mutex: Io.Mutex = .init,
    journal: ?*event_log.SessionWriter = null,

    queue_mutex: Io.Mutex = .init,
    queue_cond: Io.Condition = .init,
    queue: std.ArrayList(PendingNotification) = .empty,
    in_flight: usize = 0,
    shutdown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancel_async: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker_thread: ?std.Thread = null,

    pub fn init(
        allocator: Allocator,
        io: Io,
        hooks_cfg: config_mod.HooksConfig,
        opts: RunnerOptions,
    ) error{OutOfMemory}!Runner {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const cloned_cfg = try hooks_cfg.cloneIntoArena(arena.allocator());
        const cwd_copy = if (opts.default_cwd) |cwd|
            if (cwd.len > 0) try allocator.dupe(u8, cwd) else null
        else
            null;
        errdefer if (cwd_copy) |c| allocator.free(c);
        const trust_copy = if (opts.trust_store_path) |p|
            if (p.len > 0) try allocator.dupe(u8, p) else null
        else
            null;
        return .{
            .allocator = allocator,
            .io = io,
            .hooks_arena = arena,
            .config = cloned_cfg,
            .environ_map = opts.environ_map,
            .default_cwd = cwd_copy,
            .trust_store_path = trust_copy,
            .journal = opts.journal,
        };
    }

    pub fn deinit(self: *Runner) void {
        self.shutdown.store(true, .release);
        self.cancel_async.store(true, .release);

        self.queue_mutex.lockUncancelable(self.io);
        const thread = self.worker_thread;
        self.worker_thread = null;
        self.queue_cond.broadcast(self.io);
        self.queue_mutex.unlock(self.io);

        if (thread) |t| t.join();

        self.queue_mutex.lockUncancelable(self.io);
        for (self.queue.items) |item| item.deinit(self.allocator);
        self.queue.deinit(self.allocator);
        self.queue_mutex.unlock(self.io);

        if (self.default_cwd) |cwd| self.allocator.free(cwd);
        if (self.trust_store_path) |p| self.allocator.free(p);
        self.hooks_arena.deinit();
    }

    pub fn attachJournal(self: *Runner, journal: *event_log.SessionWriter) void {
        self.journal_mutex.lockUncancelable(self.io);
        defer self.journal_mutex.unlock(self.io);
        self.journal = journal;
    }

    pub fn detachJournal(self: *Runner) void {
        self.journal_mutex.lockUncancelable(self.io);
        defer self.journal_mutex.unlock(self.io);
        self.journal = null;
    }

    pub fn hasEnabledBeforeTurn(self: *const Runner) bool {
        return hasEnabledSpecs(self.config.before_turn);
    }

    pub fn hasEnabledBeforeBash(self: *const Runner) bool {
        return hasEnabledSpecs(self.config.before_bash);
    }

    pub fn hasEnabledBeforeWrite(self: *const Runner) bool {
        return hasEnabledSpecs(self.config.before_write);
    }

    pub fn hasEnabledBeforeMcp(self: *const Runner) bool {
        return hasEnabledSpecs(self.config.before_mcp);
    }

    pub fn hasEnabledBeforeTurnEnd(self: *const Runner) bool {
        return hasEnabledSpecs(self.config.before_turn_end);
    }

    pub fn maxTurnEndRetries(self: *const Runner) u32 {
        return self.config.effectiveBeforeTurnEndMaxRetries();
    }

    pub fn waitForIdle(self: *Runner, timeout_ms: u64) bool {
        const started = Io.Clock.awake.now(self.io);
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);

        while (self.queue.items.len > 0 or self.in_flight > 0) {
            if (self.shutdown.load(.acquire)) return false;
            const elapsed = elapsedMsSince(self.io, started);
            if (elapsed >= timeout_ms) return false;
            const remaining = timeout_ms - elapsed;
            self.queue_cond.waitTimeout(self.io, &self.queue_mutex, .{
                .duration = .{
                    .clock = .awake,
                    .raw = .fromMilliseconds(@intCast(@min(remaining, 100))),
                },
            }) catch {};
        }
        return true;
    }

    pub fn checkBeforeTurn(
        self: *Runner,
        allocator: Allocator,
        input: BeforeTurnInput,
        cancelled: *const std.atomic.Value(bool),
    ) error{ OutOfMemory, Cancelled }!GateDecision {
        const effective_cwd: ?[]const u8 = if (input.cwd.len > 0) input.cwd else self.default_cwd;
        const match_ctx: MatchContext = .{
            .cwd = effective_cwd orelse "",
        };
        if (!hasMatchingSpecs(self.config.before_turn, match_ctx)) {
            return .{ .allowed = true };
        }
        if (cancelled.load(.acquire)) return error.Cancelled;

        var sid_buf: [128]u8 = undefined;
        const sid = self.resolveSessionId(input.session_id, &sid_buf);
        var payload_input = input;
        payload_input.cwd = effective_cwd orelse "";
        const payload = try encodeBeforeTurnPayload(allocator, self.io, payload_input, sid);
        defer allocator.free(payload);

        const blob_ws: ?Io.Dir = if (input.blob_workspace) |ws|
            ws
        else if (input.journal) |j|
            j.workspace
        else
            null;

        return self.runGateSpecs(
            allocator,
            .before_turn,
            self.config.before_turn,
            match_ctx,
            payload,
            effective_cwd,
            null,
            input.request_offset,
            input.journal,
            blob_ws,
            cancelled,
        );
    }

    pub fn checkBeforeTurnEnd(
        self: *Runner,
        allocator: Allocator,
        input: BeforeTurnEndInput,
        cancelled: *const std.atomic.Value(bool),
    ) error{ OutOfMemory, Cancelled }!GateDecision {
        const effective_cwd: ?[]const u8 = if (input.cwd.len > 0) input.cwd else self.default_cwd;
        const match_ctx: MatchContext = .{
            .cwd = effective_cwd orelse "",
        };
        if (!hasMatchingSpecs(self.config.before_turn_end, match_ctx)) {
            return .{ .allowed = true };
        }
        if (cancelled.load(.acquire)) return error.Cancelled;

        const max_continuations = self.config.effectiveBeforeTurnEndMaxRetries();
        var sid_buf: [128]u8 = undefined;
        const sid = self.resolveSessionId(input.session_id, &sid_buf);
        var payload_input = input;
        payload_input.cwd = effective_cwd orelse "";
        const payload = try encodeBeforeTurnEndPayload(allocator, self.io, payload_input, max_continuations, sid);
        defer allocator.free(payload);

        const blob_ws: ?Io.Dir = if (input.blob_workspace) |ws|
            ws
        else if (input.journal) |j|
            j.workspace
        else
            null;

        const decision = try self.runGateSpecs(
            allocator,
            .before_turn_end,
            self.config.before_turn_end,
            match_ctx,
            payload,
            effective_cwd,
            null,
            input.request_offset,
            input.journal,
            blob_ws,
            cancelled,
        );
        if (!decision.allowed and input.continuation_count >= max_continuations) {
            errdefer decision.deinit(allocator);
            const cap_reason = try std.fmt.allocPrint(
                allocator,
                "before_turn_end continuation cap reached ({d}/{d}); allowing turn to finish",
                .{ input.continuation_count, max_continuations },
            );
            defer allocator.free(cap_reason);
            self.recordHookEvent(input.journal, .{
                .request = input.request_offset,
                .trigger = .before_turn_end,
                .outcome = .capped,
                .name = decision.hook_name,
                .argv0 = "before_turn_end",
                .reason = cap_reason,
            });
            decision.deinit(allocator);
            return .{ .allowed = true, .cap_reached = true };
        }
        return decision;
    }

    pub fn checkBeforeBash(
        self: *Runner,
        allocator: Allocator,
        input: BeforeBashInput,
        cancelled: *const std.atomic.Value(bool),
    ) error{ OutOfMemory, Cancelled }!GateDecision {
        const effective_cwd: ?[]const u8 = if (input.cwd.len > 0) input.cwd else self.default_cwd;
        const match_ctx: MatchContext = .{
            .cwd = effective_cwd orelse "",
            .command = input.command,
            .argv = input.argv,
        };
        if (!hasMatchingSpecs(self.config.before_bash, match_ctx)) {
            return .{ .allowed = true };
        }
        if (cancelled.load(.acquire)) return error.Cancelled;

        const payload = try encodeBeforeBashPayload(allocator, self.io, input);
        defer allocator.free(payload);

        const blob_ws: ?Io.Dir = if (input.blob_workspace) |ws|
            ws
        else if (input.journal) |j|
            j.workspace
        else
            null;

        return self.runGateSpecs(
            allocator,
            .before_bash,
            self.config.before_bash,
            match_ctx,
            payload,
            effective_cwd,
            input.execution_offset,
            null,
            input.journal,
            blob_ws,
            cancelled,
        );
    }

    pub fn checkBeforeWrite(
        self: *Runner,
        allocator: Allocator,
        input: BeforeWriteInput,
        cancelled: *const std.atomic.Value(bool),
    ) error{ OutOfMemory, Cancelled }!GateDecision {
        const effective_cwd: ?[]const u8 = if (input.cwd.len > 0) input.cwd else self.default_cwd;
        const match_ctx: MatchContext = .{
            .cwd = effective_cwd orelse "",
            .path = input.path,
            .resolved_path = input.resolved_path,
        };
        if (!hasMatchingSpecs(self.config.before_write, match_ctx)) {
            return .{ .allowed = true };
        }
        if (cancelled.load(.acquire)) return error.Cancelled;

        const payload = try encodeBeforeWritePayload(allocator, self.io, input);
        defer allocator.free(payload);

        const blob_ws: ?Io.Dir = if (input.blob_workspace) |ws|
            ws
        else if (input.journal) |j|
            j.workspace
        else
            null;

        return self.runGateSpecs(
            allocator,
            .before_write,
            self.config.before_write,
            match_ctx,
            payload,
            effective_cwd,
            input.execution_offset,
            null,
            input.journal,
            blob_ws,
            cancelled,
        );
    }

    pub fn checkBeforeMcp(
        self: *Runner,
        allocator: Allocator,
        input: BeforeMcpInput,
        cancelled: *const std.atomic.Value(bool),
    ) error{ OutOfMemory, Cancelled }!GateDecision {
        const effective_cwd: ?[]const u8 = if (input.cwd.len > 0) input.cwd else self.default_cwd;
        const match_ctx: MatchContext = .{
            .cwd = effective_cwd orelse "",
            .mcp_server = input.server,
            .mcp_tool = input.tool,
        };
        if (!hasMatchingSpecs(self.config.before_mcp, match_ctx)) {
            return .{ .allowed = true };
        }
        if (cancelled.load(.acquire)) return error.Cancelled;

        const payload = try encodeBeforeMcpPayload(allocator, self.io, input);
        defer allocator.free(payload);

        const blob_ws: ?Io.Dir = if (input.blob_workspace) |ws|
            ws
        else if (input.journal) |j|
            j.workspace
        else
            null;

        return self.runGateSpecs(
            allocator,
            .before_mcp,
            self.config.before_mcp,
            match_ctx,
            payload,
            effective_cwd,
            input.execution_offset,
            null,
            input.journal,
            blob_ws,
            cancelled,
        );
    }

    fn runGateSpecs(
        self: *Runner,
        allocator: Allocator,
        trigger: event_log.HookTrigger,
        specs: []const config_mod.HookSpec,
        match_ctx: MatchContext,
        payload: []const u8,
        effective_cwd: ?[]const u8,
        execution_offset: ?event_log.Offset,
        request_offset: ?event_log.Offset,
        journal: ?*event_log.SessionWriter,
        blob_workspace: ?Io.Dir,
        cancelled: *const std.atomic.Value(bool),
    ) error{ OutOfMemory, Cancelled }!GateDecision {
        var contexts: std.ArrayList(u8) = .empty;
        defer contexts.deinit(allocator);

        for (specs) |spec| {
            if (!spec.enabled or !spec.valid()) continue;
            if (!matchesSpec(spec, match_ctx)) continue;
            if (cancelled.load(.acquire)) return error.Cancelled;

            const trust_check = try verifyRepoHookSpecAtExecution(allocator, self.io, spec, self.trust_store_path);
            if (trust_check != .ok) {
                const reason = try formatRepoHookExecRefusalReason(allocator, spec.source_path orelse "(repo hook)", trust_check);
                defer allocator.free(reason);
                self.recordHookEvent(journal, .{
                    .execution = execution_offset,
                    .request = request_offset,
                    .trigger = trigger,
                    .outcome = .failed,
                    .name = spec.name,
                    .argv0 = spec.argv[0],
                    .reason = reason,
                    .elapsed_ms = 0,
                });
                continue;
            }

            const timeout_ms: u64 = spec.effectiveTimeoutMs();
            const started = Io.Clock.awake.now(self.io);
            const maybe_res = bash_mod.runArgv(allocator, self.io, spec.argv, cancelled, .{
                .workspace_path = effective_cwd,
                .environ_map = self.environ_map,
                .stdin_data = payload,
                .timeout_ms = timeout_ms,
                .idle_timeout_ms = 0,
                .max_capture_bytes = max_output_bytes,
            }) catch |err| switch (err) {
                error.Cancelled => return error.Cancelled,
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const elapsed_ms = elapsedMsSince(self.io, started);
                    const reason = try formatGateStartError(allocator, trigger, spec, err);
                    errdefer allocator.free(reason);
                    self.recordHookEvent(journal, .{
                        .execution = execution_offset,
                        .request = request_offset,
                        .trigger = trigger,
                        .outcome = .failed,
                        .name = spec.name,
                        .argv0 = spec.argv[0],
                        .reason = reason,
                        .elapsed_ms = elapsed_ms,
                    });
                    if (spec.fail_mode == .closed) {
                        const hook_name = if (spec.name) |n| try allocator.dupe(u8, n) else null;
                        return .{ .allowed = false, .reason = reason, .hook_name = hook_name };
                    }
                    allocator.free(reason);
                    continue;
                },
            };
            defer maybe_res.deinit(allocator);

            const elapsed_ms = elapsedMsSince(self.io, started);
            const step = try evaluateGateProcessOutput(allocator, trigger, spec, maybe_res, timeout_ms);
            errdefer step.deinit(allocator);

            self.recordHookEvent(journal, .{
                .execution = execution_offset,
                .request = request_offset,
                .trigger = trigger,
                .outcome = step.outcome,
                .name = spec.name,
                .argv0 = spec.argv[0],
                .exit_code = maybe_res.exit_code,
                .reason = step.reason,
                .elapsed_ms = elapsed_ms,
            });

            if (step.additional_context) |ctx_text| {
                if (contexts.items.len > 0) try contexts.appendSlice(allocator, "\n\n");
                try contexts.appendSlice(allocator, ctx_text);
            }

            if (!step.allowed) {
                const hook_name = if (spec.name) |n| try allocator.dupe(u8, n) else null;
                errdefer if (hook_name) |n| allocator.free(n);
                const reason = step.reason orelse try defaultDenyReason(allocator, trigger, spec);
                if (step.additional_context) |ctx_text| allocator.free(ctx_text);
                var decision: GateDecision = .{
                    .allowed = false,
                    .reason = reason,
                    .hook_name = hook_name,
                };
                if (contexts.items.len > 0) {
                    const finalized = try finalizeAdditionalContext(allocator, self.io, contexts.items, blob_workspace);
                    decision.additional_context = finalized.text;
                    decision.additional_context_blob = finalized.blob;
                    decision.additional_context_truncated = finalized.truncated;
                }
                return decision;
            }

            step.deinit(allocator);
        }

        var decision: GateDecision = .{ .allowed = true };
        if (contexts.items.len > 0) {
            const finalized = try finalizeAdditionalContext(allocator, self.io, contexts.items, blob_workspace);
            decision.additional_context = finalized.text;
            decision.additional_context_blob = finalized.blob;
            decision.additional_context_truncated = finalized.truncated;
        }
        return decision;
    }

    pub fn notifyTurnDone(self: *Runner, input: TurnDoneInput) void {
        const status_name = @tagName(input.status);
        const match_ctx: MatchContext = .{
            .cwd = self.default_cwd orelse "",
            .status = status_name,
        };
        if (!hasMatchingSpecs(self.specsForTrigger(.turn_done), match_ctx)) return;
        var sid_buf: [128]u8 = undefined;
        const sid = self.resolveSessionId(input.session_id, &sid_buf);
        const payload = encodeTurnDonePayload(self.allocator, self.io, input, sid) catch return;
        const status_copy = self.allocator.dupe(u8, status_name) catch {
            self.allocator.free(payload);
            return;
        };
        self.enqueueNotification(.{
            .trigger = .turn_done,
            .payload_json = payload,
            .request_offset = input.request_offset,
            .match_status = status_copy,
        });
    }

    pub fn notifyDelegationReady(self: *Runner, input: DelegationInput) void {
        const match_ctx: MatchContext = .{
            .cwd = self.default_cwd orelse "",
            .status = "ready",
        };
        if (!hasMatchingSpecs(self.specsForTrigger(.delegation_ready), match_ctx)) return;
        var sid_buf: [128]u8 = undefined;
        const sid = self.resolveSessionId(input.session_id, &sid_buf);
        const payload = encodeDelegationPayload(self.allocator, self.io, .delegation_ready, "ready", input, sid) catch return;
        const job_id_copy = sanitizeSingleLine(self.allocator, input.job_id, 128) catch {
            self.allocator.free(payload);
            return;
        };
        const status_copy = self.allocator.dupe(u8, "ready") catch {
            self.allocator.free(payload);
            self.allocator.free(job_id_copy);
            return;
        };
        self.enqueueNotification(.{
            .trigger = .delegation_ready,
            .payload_json = payload,
            .job_id = job_id_copy,
            .match_status = status_copy,
        });
    }

    pub fn notifyDelegationFailed(self: *Runner, input: DelegationInput) void {
        const match_ctx: MatchContext = .{
            .cwd = self.default_cwd orelse "",
            .status = "failed",
        };
        if (!hasMatchingSpecs(self.specsForTrigger(.delegation_failed), match_ctx)) return;
        var sid_buf: [128]u8 = undefined;
        const sid = self.resolveSessionId(input.session_id, &sid_buf);
        const payload = encodeDelegationPayload(self.allocator, self.io, .delegation_failed, "failed", input, sid) catch return;
        const job_id_copy = sanitizeSingleLine(self.allocator, input.job_id, 128) catch {
            self.allocator.free(payload);
            return;
        };
        const status_copy = self.allocator.dupe(u8, "failed") catch {
            self.allocator.free(payload);
            self.allocator.free(job_id_copy);
            return;
        };
        self.enqueueNotification(.{
            .trigger = .delegation_failed,
            .payload_json = payload,
            .job_id = job_id_copy,
            .match_status = status_copy,
        });
    }

    pub fn notifyNeedsYou(self: *Runner, input: NeedsYouInput) void {
        const match_ctx: MatchContext = .{
            .cwd = self.default_cwd orelse "",
        };
        if (!hasMatchingSpecs(self.specsForTrigger(.needs_you), match_ctx)) return;
        var sid_buf: [128]u8 = undefined;
        const sid = self.resolveSessionId(input.session_id, &sid_buf);
        const payload = encodeNeedsYouPayload(self.allocator, self.io, input, sid) catch return;
        const job_id_copy = sanitizeSingleLine(self.allocator, input.job_id, 128) catch {
            self.allocator.free(payload);
            return;
        };
        self.enqueueNotification(.{
            .trigger = .needs_you,
            .payload_json = payload,
            .job_id = job_id_copy,
        });
    }

    fn specsForTrigger(self: *const Runner, trigger: event_log.HookTrigger) []const config_mod.HookSpec {
        return specsForTriggerInConfig(self.config, trigger);
    }

    fn resolveSessionId(self: *Runner, explicit: []const u8, buf: *[128]u8) []const u8 {
        if (explicit.len > 0) return explicit;
        self.journal_mutex.lockUncancelable(self.io);
        defer self.journal_mutex.unlock(self.io);
        if (self.journal) |j| {
            const sid = j.currentSessionId();
            const n = @min(sid.len, buf.len);
            @memcpy(buf[0..n], sid[0..n]);
            return buf[0..n];
        }
        return "";
    }

    fn enqueueNotification(self: *Runner, item: PendingNotification) void {
        if (self.shutdown.load(.acquire)) {
            item.deinit(self.allocator);
            return;
        }
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);

        if (self.shutdown.load(.acquire) or self.queue.items.len >= max_pending_notifications) {
            item.deinit(self.allocator);
            return;
        }
        if (self.worker_thread == null) {
            self.worker_thread = std.Thread.spawn(.{}, workerLoop, .{self}) catch {
                item.deinit(self.allocator);
                return;
            };
        }
        self.queue.append(self.allocator, item) catch {
            item.deinit(self.allocator);
            return;
        };
        self.queue_cond.signal(self.io);
    }

    fn workerLoop(self: *Runner) void {
        while (true) {
            self.queue_mutex.lockUncancelable(self.io);
            while (self.queue.items.len == 0 and !self.shutdown.load(.acquire)) {
                self.queue_cond.waitUncancelable(self.io, &self.queue_mutex);
            }
            if (self.shutdown.load(.acquire)) {
                self.queue_mutex.unlock(self.io);
                return;
            }
            const item = self.queue.orderedRemove(0);
            self.in_flight += 1;
            self.queue_mutex.unlock(self.io);

            defer {
                item.deinit(self.allocator);
                self.queue_mutex.lockUncancelable(self.io);
                self.in_flight -= 1;
                if (self.queue.items.len == 0 and self.in_flight == 0) {
                    self.queue_cond.broadcast(self.io);
                }
                self.queue_mutex.unlock(self.io);
            }

            self.runNotificationSpecs(item);
        }
    }

    fn runNotificationSpecs(self: *Runner, item: PendingNotification) void {
        const specs = self.specsForTrigger(item.trigger);
        const match_ctx: MatchContext = .{
            .cwd = self.default_cwd orelse "",
            .status = item.match_status,
        };
        for (specs) |spec| {
            if (self.cancel_async.load(.acquire)) return;
            if (!spec.enabled or !spec.valid()) continue;
            if (!matchesSpec(spec, match_ctx)) continue;

            const trust_check = verifyRepoHookSpecAtExecution(self.allocator, self.io, spec, self.trust_store_path) catch .untrusted;
            if (trust_check != .ok) {
                const reason = formatRepoHookExecRefusalReason(self.allocator, spec.source_path orelse "(repo hook)", trust_check) catch null;
                defer if (reason) |r| self.allocator.free(r);
                const target = if (spec.isWebhook()) formatSafeWebhookTarget(self.allocator, spec.method, spec.url.?) catch null else null;
                defer if (target) |t| self.allocator.free(t);
                const argv0 = if (spec.isWebhook())
                    (target orelse spec.method.name())
                else if (spec.argv.len > 0)
                    spec.argv[0]
                else
                    "";
                self.recordHookEvent(null, .{
                    .request = item.request_offset,
                    .trigger = item.trigger,
                    .outcome = .failed,
                    .name = spec.name,
                    .argv0 = argv0,
                    .reason = reason,
                    .job_id = item.job_id,
                    .elapsed_ms = 0,
                });
                continue;
            }

            if (spec.isWebhook()) {
                const target = formatSafeWebhookTarget(self.allocator, spec.method, spec.url.?) catch null;
                defer if (target) |t| self.allocator.free(t);
                const webhook_res = sendWebhookRequest(
                    self.allocator,
                    self.io,
                    spec,
                    item.payload_json,
                    self.environ_map,
                    &self.cancel_async,
                ) catch |err| {
                    if (err == error.Cancelled) return;
                    continue;
                };
                defer webhook_res.deinit(self.allocator);
                self.recordHookEvent(null, .{
                    .request = item.request_offset,
                    .trigger = item.trigger,
                    .outcome = webhook_res.outcome,
                    .name = spec.name,
                    .argv0 = target orelse spec.method.name(),
                    .http_status = webhook_res.http_status,
                    .reason = webhook_res.reason,
                    .job_id = item.job_id,
                    .elapsed_ms = webhook_res.elapsed_ms,
                });
                continue;
            }

            const timeout_ms: u64 = spec.effectiveTimeoutMs();
            const started = Io.Clock.awake.now(self.io);
            const maybe_res = bash_mod.runArgv(self.allocator, self.io, spec.argv, &self.cancel_async, .{
                .workspace_path = self.default_cwd,
                .environ_map = self.environ_map,
                .stdin_data = item.payload_json,
                .timeout_ms = timeout_ms,
                .idle_timeout_ms = 0,
                .max_capture_bytes = max_output_bytes,
            }) catch |err| {
                if (err == error.Cancelled) return;
                const elapsed_ms = elapsedMsSince(self.io, started);
                const reason = std.fmt.allocPrint(self.allocator, "hook failed to start ({s})", .{@errorName(err)}) catch null;
                defer if (reason) |r| self.allocator.free(r);
                self.recordHookEvent(null, .{
                    .request = item.request_offset,
                    .trigger = item.trigger,
                    .outcome = .failed,
                    .name = spec.name,
                    .argv0 = spec.argv[0],
                    .reason = reason,
                    .job_id = item.job_id,
                    .elapsed_ms = elapsed_ms,
                });
                continue;
            };
            defer maybe_res.deinit(self.allocator);

            const elapsed_ms = elapsedMsSince(self.io, started);
            if (maybe_res.timed_out) {
                const reason = std.fmt.allocPrint(self.allocator, "hook timed out after {d}ms", .{timeout_ms}) catch null;
                defer if (reason) |r| self.allocator.free(r);
                self.recordHookEvent(null, .{
                    .request = item.request_offset,
                    .trigger = item.trigger,
                    .outcome = .timed_out,
                    .name = spec.name,
                    .argv0 = spec.argv[0],
                    .exit_code = maybe_res.exit_code,
                    .reason = reason,
                    .job_id = item.job_id,
                    .elapsed_ms = elapsed_ms,
                });
                continue;
            }

            if (maybe_res.exit_code != 0) {
                const detail = sanitizeSingleLine(self.allocator, std.mem.trim(u8, maybe_res.stderr, " \t\r\n"), 200) catch null;
                defer if (detail) |d| self.allocator.free(d);
                const reason = if (detail != null and detail.?.len > 0)
                    std.fmt.allocPrint(self.allocator, "hook exited with status {d}: {s}", .{ maybe_res.exit_code, detail.? }) catch null
                else
                    std.fmt.allocPrint(self.allocator, "hook exited with status {d}", .{maybe_res.exit_code}) catch null;
                defer if (reason) |r| self.allocator.free(r);
                self.recordHookEvent(null, .{
                    .request = item.request_offset,
                    .trigger = item.trigger,
                    .outcome = .failed,
                    .name = spec.name,
                    .argv0 = spec.argv[0],
                    .exit_code = maybe_res.exit_code,
                    .reason = reason,
                    .job_id = item.job_id,
                    .elapsed_ms = elapsed_ms,
                });
                continue;
            }

            self.recordHookEvent(null, .{
                .request = item.request_offset,
                .trigger = item.trigger,
                .outcome = .notified,
                .name = spec.name,
                .argv0 = spec.argv[0],
                .exit_code = maybe_res.exit_code,
                .job_id = item.job_id,
                .elapsed_ms = elapsed_ms,
            });
        }
    }

    fn recordHookEvent(
        self: *Runner,
        explicit_journal: ?*event_log.SessionWriter,
        event: event_log.HookEvent,
    ) void {
        if (explicit_journal) |journal| {
            _ = journal.append(.{ .hook_event = event }) catch {};
            return;
        }
        self.journal_mutex.lockUncancelable(self.io);
        defer self.journal_mutex.unlock(self.io);
        if (self.journal) |journal| {
            _ = journal.append(.{ .hook_event = event }) catch {};
        }
    }
};

pub fn specsForTriggerInConfig(cfg: config_mod.HooksConfig, trigger: event_log.HookTrigger) []const config_mod.HookSpec {
    return switch (trigger) {
        .before_turn => cfg.before_turn,
        .before_bash => cfg.before_bash,
        .before_write => cfg.before_write,
        .before_mcp => cfg.before_mcp,
        .before_turn_end => cfg.before_turn_end,
        .turn_done => cfg.turn_done,
        .delegation_ready => cfg.delegation_ready,
        .delegation_failed => if (cfg.has_delegation_failed)
            cfg.delegation_failed
        else
            cfg.delegation_ready,
        .needs_you => cfg.needs_you,
    };
}

fn hasEnabledSpecs(specs: []const config_mod.HookSpec) bool {
    for (specs) |spec| {
        if (spec.enabled and spec.valid()) return true;
    }
    return false;
}

fn hasMatchingSpecs(specs: []const config_mod.HookSpec, ctx: MatchContext) bool {
    for (specs) |spec| {
        if (spec.enabled and spec.valid() and matchesSpec(spec, ctx)) return true;
    }
    return false;
}

pub fn matchesSpec(spec: config_mod.HookSpec, ctx: MatchContext) bool {
    const m = spec.match;
    if (m.isEmpty()) return true;

    if (m.cwd_prefix) |prefix| {
        if (!cwdPrefixMatch(prefix, ctx.cwd)) return false;
    }
    if (m.command_prefix.len > 0) {
        if (!commandPrefixMatch(m.command_prefix, ctx.command, ctx.argv)) return false;
    }
    if (m.command_glob) |pattern| {
        const cmd = ctx.command orelse return false;
        if (!globMatch(pattern, cmd)) return false;
    }
    if (m.command_contains) |needle| {
        const cmd = ctx.command orelse return false;
        if (std.mem.indexOf(u8, cmd, needle) == null) return false;
    }
    if (m.path_glob) |pattern| {
        const matched_rel = if (ctx.path) |p| pathGlobMatch(pattern, p) else false;
        const matched_res = if (ctx.resolved_path) |rp| pathGlobMatch(pattern, rp) else false;
        if (!matched_rel and !matched_res) return false;
    }
    if (m.mcp_server) |pattern| {
        const server = ctx.mcp_server orelse return false;
        if (!globMatch(pattern, server)) return false;
    }
    if (m.mcp_tool) |pattern| {
        const tool = ctx.mcp_tool orelse return false;
        if (!globMatch(pattern, tool)) return false;
    }
    if (m.status.len > 0) {
        const st = ctx.status orelse return false;
        var matched_status = false;
        for (m.status) |wanted| {
            if (std.ascii.eqlIgnoreCase(wanted, st)) {
                matched_status = true;
                break;
            }
        }
        if (!matched_status) return false;
    }
    return true;
}

pub fn cwdPrefixMatch(raw_prefix: []const u8, raw_cwd: []const u8) bool {
    if (raw_prefix.len == 0 or raw_cwd.len == 0) return false;
    const prefix = trimTrailingSlashes(raw_prefix);
    const cwd = trimTrailingSlashes(raw_cwd);
    if (std.mem.eql(u8, prefix, "/")) return std.mem.startsWith(u8, cwd, "/");
    if (std.mem.eql(u8, cwd, prefix)) return true;
    return cwd.len > prefix.len and std.mem.startsWith(u8, cwd, prefix) and cwd[prefix.len] == '/';
}

fn trimTrailingSlashes(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') : (end -= 1) {}
    return path[0..end];
}

pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star_p = p;
            p += 1;
            star_t = t;
        } else if (star_p) |sp| {
            p = sp + 1;
            star_t += 1;
            t = star_t;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
    return p == pattern.len;
}

fn stripLeadingDotSlash(path: []const u8) []const u8 {
    var s = path;
    while (std.mem.startsWith(u8, s, "./")) {
        s = s[2..];
    }
    return s;
}

fn splitPathSegments(path: []const u8, out: [][]const u8) usize {
    const clean = stripLeadingDotSlash(path);
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, clean, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 and count > 0) continue;
        if (std.mem.eql(u8, seg, ".") and count > 0) continue;
        if (count >= out.len) break;
        out[count] = seg;
        count += 1;
    }
    return count;
}

pub fn pathGlobMatch(pattern: []const u8, path: []const u8) bool {
    if (pattern.len == 0 or path.len == 0) return false;
    var pat_buf: [64][]const u8 = undefined;
    var path_buf: [64][]const u8 = undefined;
    const pat_segs = pat_buf[0..splitPathSegments(pattern, &pat_buf)];
    const path_segs = path_buf[0..splitPathSegments(path, &path_buf)];

    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < path_segs.len) {
        if (p < pat_segs.len and std.mem.eql(u8, pat_segs[p], "**")) {
            star_p = p;
            p += 1;
            star_t = t;
        } else if (p < pat_segs.len and globMatch(pat_segs[p], path_segs[t])) {
            p += 1;
            t += 1;
        } else if (star_p) |sp| {
            p = sp + 1;
            star_t += 1;
            t = star_t;
        } else {
            return false;
        }
    }
    while (p < pat_segs.len and std.mem.eql(u8, pat_segs[p], "**")) : (p += 1) {}
    return p == pat_segs.len;
}

fn isEnvAssignmentToken(token: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, token, '=') orelse return false;
    if (eq == 0) return false;
    if (!std.ascii.isAlphabetic(token[0]) and token[0] != '_') return false;
    for (token[1..eq]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

fn isSegmentSeparator(cmd: []const u8, idx: usize) usize {
    const b = cmd[idx];
    if (b == ';' or b == '\n') return 1;
    if (b == '&' and idx + 1 < cmd.len and cmd[idx + 1] == '&') return 2;
    if (b == '|') {
        return if (idx + 1 < cmd.len and cmd[idx + 1] == '|') 2 else 1;
    }
    return 0;
}

fn skipToNextSegment(cmd: []const u8, start: usize) usize {
    var i = start;
    var in_single = false;
    var in_double = false;
    while (i < cmd.len) {
        const b = cmd[i];
        if (in_single) {
            if (b == '\'') in_single = false;
            i += 1;
            continue;
        }
        if (in_double) {
            if (b == '\\' and i + 1 < cmd.len) {
                i += 2;
                continue;
            }
            if (b == '"') in_double = false;
            i += 1;
            continue;
        }
        if (b == '\\' and i + 1 < cmd.len) {
            i += 2;
            continue;
        }
        if (b == '\'') {
            in_single = true;
            i += 1;
            continue;
        }
        if (b == '"') {
            in_double = true;
            i += 1;
            continue;
        }
        const sep = isSegmentSeparator(cmd, i);
        if (sep > 0) return i + sep;
        i += 1;
    }
    return cmd.len;
}

fn nextShellWordInSegment(cmd: []const u8, pos: *usize, word_buf: []u8) ?[]const u8 {
    var i = pos.*;
    while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t' or cmd[i] == '\r')) : (i += 1) {}
    if (i >= cmd.len or isSegmentSeparator(cmd, i) > 0) {
        pos.* = i;
        return null;
    }

    var len: usize = 0;
    var in_single = false;
    var in_double = false;
    while (i < cmd.len) {
        const b = cmd[i];
        if (in_single) {
            if (b == '\'') {
                in_single = false;
                i += 1;
                continue;
            }
            if (len < word_buf.len) word_buf[len] = b;
            len += 1;
            i += 1;
            continue;
        }
        if (in_double) {
            if (b == '\\' and i + 1 < cmd.len) {
                i += 1;
                if (len < word_buf.len) word_buf[len] = cmd[i];
                len += 1;
                i += 1;
                continue;
            }
            if (b == '"') {
                in_double = false;
                i += 1;
                continue;
            }
            if (len < word_buf.len) word_buf[len] = b;
            len += 1;
            i += 1;
            continue;
        }
        if (b == ' ' or b == '\t' or b == '\r' or isSegmentSeparator(cmd, i) > 0) break;
        if (b == '\'') {
            in_single = true;
            i += 1;
            continue;
        }
        if (b == '"') {
            in_double = true;
            i += 1;
            continue;
        }
        if (b == '\\' and i + 1 < cmd.len) {
            i += 1;
            if (len < word_buf.len) word_buf[len] = cmd[i];
            len += 1;
            i += 1;
            continue;
        }
        if (len < word_buf.len) word_buf[len] = b;
        len += 1;
        i += 1;
    }
    pos.* = i;
    return word_buf[0..@min(len, word_buf.len)];
}

pub fn commandPrefixMatch(prefix: []const []const u8, command: ?[]const u8, argv: ?[]const []const u8) bool {
    if (prefix.len == 0) return true;
    if (argv) |args| {
        if (args.len < prefix.len) return false;
        for (prefix, 0..) |want, idx| {
            if (!std.mem.eql(u8, args[idx], want)) return false;
        }
        return true;
    }
    const cmd = command orelse return false;
    const skip_env = std.mem.indexOfScalar(u8, prefix[0], '=') == null;
    var pos: usize = 0;
    var word_buf: [512]u8 = undefined;

    while (pos < cmd.len) {
        var matched: usize = 0;
        var failed = false;
        var saw_non_env = false;
        while (matched < prefix.len) {
            const word = nextShellWordInSegment(cmd, &pos, &word_buf) orelse {
                failed = true;
                break;
            };
            if (!saw_non_env and skip_env and isEnvAssignmentToken(word)) {
                continue;
            }
            saw_non_env = true;
            if (!std.mem.eql(u8, word, prefix[matched])) {
                failed = true;
                break;
            }
            matched += 1;
        }
        if (!failed and matched == prefix.len) return true;
        pos = skipToNextSegment(cmd, pos);
    }
    return false;
}

fn elapsedMsSince(io: Io, started: Io.Timestamp) u64 {
    const signed = started.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    return if (signed > 0) @intCast(signed) else 0;
}

fn nowMs(io: Io) i64 {
    return Io.Clock.real.now(io).toMilliseconds();
}

fn formatGateStartError(
    allocator: Allocator,
    trigger: event_log.HookTrigger,
    spec: config_mod.HookSpec,
    err: anyerror,
) error{OutOfMemory}![]u8 {
    if (spec.name) |n| {
        return std.fmt.allocPrint(allocator, "{s} hook '{s}' failed to start ({s})", .{ @tagName(trigger), n, @errorName(err) });
    }
    return std.fmt.allocPrint(allocator, "{s} hook failed to start ({s})", .{ @tagName(trigger), @errorName(err) });
}

fn defaultDenyReason(allocator: Allocator, trigger: event_log.HookTrigger, spec: config_mod.HookSpec) error{OutOfMemory}![]u8 {
    if (spec.name) |n| {
        return std.fmt.allocPrint(allocator, "denied by {s} hook '{s}'", .{ @tagName(trigger), n });
    }
    return std.fmt.allocPrint(allocator, "denied by {s} hook", .{@tagName(trigger)});
}

fn evaluateGateProcessOutput(
    allocator: Allocator,
    trigger: event_log.HookTrigger,
    spec: config_mod.HookSpec,
    res: bash_mod.BashResult,
    timeout_ms: u64,
) error{OutOfMemory}!EvaluatedGateStep {
    if (res.timed_out) {
        const reason = if (spec.name) |n|
            try std.fmt.allocPrint(allocator, "{s} hook '{s}' timed out after {d}ms", .{ @tagName(trigger), n, timeout_ms })
        else
            try std.fmt.allocPrint(allocator, "{s} hook timed out after {d}ms", .{ @tagName(trigger), timeout_ms });
        return .{
            .outcome = .timed_out,
            .allowed = spec.fail_mode == .open,
            .reason = reason,
        };
    }

    if (res.exit_code == 2) {
        const stdout_reason = try tryExtractJsonReason(allocator, res.stdout);
        const reason = if (stdout_reason) |r|
            r
        else blk: {
            const stderr_clean = try sanitizeSingleLine(allocator, std.mem.trim(u8, res.stderr, " \t\r\n"), max_reason_bytes);
            if (stderr_clean.len > 0) break :blk stderr_clean;
            allocator.free(stderr_clean);
            break :blk try defaultDenyReason(allocator, trigger, spec);
        };
        return .{
            .outcome = .denied,
            .allowed = false,
            .reason = reason,
        };
    }

    if (res.exit_code != 0) {
        const detail = try sanitizeSingleLine(allocator, std.mem.trim(u8, res.stderr, " \t\r\n"), 200);
        defer allocator.free(detail);
        const reason = if (detail.len > 0) blk: {
            if (spec.name) |n| {
                break :blk try std.fmt.allocPrint(allocator, "{s} hook '{s}' exited with status {d}: {s}", .{ @tagName(trigger), n, res.exit_code, detail });
            }
            break :blk try std.fmt.allocPrint(allocator, "{s} hook exited with status {d}: {s}", .{ @tagName(trigger), res.exit_code, detail });
        } else blk: {
            if (spec.name) |n| {
                break :blk try std.fmt.allocPrint(allocator, "{s} hook '{s}' exited with status {d}", .{ @tagName(trigger), n, res.exit_code });
            }
            break :blk try std.fmt.allocPrint(allocator, "{s} hook exited with status {d}", .{ @tagName(trigger), res.exit_code });
        };
        return .{
            .outcome = .failed,
            .allowed = spec.fail_mode == .open,
            .reason = reason,
        };
    }

    const parsed = (try parseGateStdout(allocator, res.stdout)) orelse {
        const reason = if (spec.name) |n|
            try std.fmt.allocPrint(allocator, "{s} hook '{s}' returned invalid decision JSON", .{ @tagName(trigger), n })
        else
            try std.fmt.allocPrint(allocator, "{s} hook returned invalid decision JSON", .{@tagName(trigger)});
        return .{
            .outcome = .failed,
            .allowed = spec.fail_mode == .open,
            .reason = reason,
        };
    };

    if (!parsed.allowed) {
        const reason = parsed.reason orelse try defaultDenyReason(allocator, trigger, spec);
        return .{
            .outcome = .denied,
            .allowed = false,
            .reason = reason,
            .additional_context = parsed.additional_context,
        };
    }

    return .{
        .outcome = .allowed,
        .allowed = true,
        .reason = parsed.reason,
        .additional_context = parsed.additional_context,
    };
}

fn tryExtractJsonReason(allocator: Allocator, raw_stdout: []const u8) error{OutOfMemory}!?[]u8 {
    const trimmed = std.mem.trim(u8, raw_stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const reason_val = parsed.value.object.get("reason") orelse return null;
    if (reason_val != .string) return null;
    const clean = try sanitizeSingleLine(allocator, reason_val.string, max_reason_bytes);
    if (clean.len > 0) return clean;
    allocator.free(clean);
    return null;
}

fn parseGateStdout(allocator: Allocator, raw_stdout: []const u8) error{OutOfMemory}!?ParsedGateOutput {
    const trimmed = std.mem.trim(u8, raw_stdout, " \t\r\n");
    if (trimmed.len == 0) return .{ .allowed = true };

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return null;

    var allowed = true;
    if (parsed.value.object.get("decision")) |decision_val| {
        if (decision_val != .null) {
            if (decision_val != .string) return null;
            const d = std.mem.trim(u8, decision_val.string, " \t\r\n");
            if (std.ascii.eqlIgnoreCase(d, "allow")) {
                allowed = true;
            } else if (std.ascii.eqlIgnoreCase(d, "deny")) {
                allowed = false;
            } else {
                return null;
            }
        }
    }

    var reason: ?[]u8 = null;
    errdefer if (reason) |r| allocator.free(r);
    if (parsed.value.object.get("reason")) |reason_val| {
        if (reason_val != .null) {
            if (reason_val != .string) return null;
            const clean = try sanitizeSingleLine(allocator, reason_val.string, max_reason_bytes);
            if (clean.len > 0) {
                reason = clean;
            } else {
                allocator.free(clean);
            }
        }
    }

    var additional_context: ?[]u8 = null;
    errdefer if (additional_context) |ctx| allocator.free(ctx);
    if (parsed.value.object.get("additional_context")) |ctx_val| {
        if (ctx_val != .null) {
            if (ctx_val != .string) return null;
            const clean = try sanitizeMultiline(allocator, ctx_val.string, max_output_bytes);
            if (clean.len > 0) {
                additional_context = clean;
            } else {
                allocator.free(clean);
            }
        }
    }

    return .{
        .allowed = allowed,
        .reason = reason,
        .additional_context = additional_context,
    };
}

const FinalizedContext = struct {
    text: []u8,
    blob: ?[]u8 = null,
    truncated: bool = false,
};

fn finalizeAdditionalContext(
    allocator: Allocator,
    io: Io,
    raw_text: []const u8,
    blob_workspace: ?Io.Dir,
) error{OutOfMemory}!FinalizedContext {
    if (raw_text.len <= max_additional_context_bytes) {
        return .{ .text = try allocator.dupe(u8, raw_text) };
    }

    var blob_path: ?[]u8 = null;
    errdefer if (blob_path) |b| allocator.free(b);
    if (blob_workspace) |ws| {
        blob_path = event_log.writeBlob(allocator, io, ws, raw_text) catch null;
    }

    const marker = if (blob_path) |bp|
        try std.fmt.allocPrint(allocator, "\n... [truncated {d} bytes; full context in {s}] ...\n", .{ raw_text.len, bp })
    else
        try std.fmt.allocPrint(allocator, "\n... [truncated {d} bytes] ...\n", .{raw_text.len});
    defer allocator.free(marker);

    const budget = max_additional_context_bytes -| marker.len;
    const head_budget = budget / 2;
    const tail_budget = budget - head_budget;
    const head = instructions.truncateUtf8(raw_text, head_budget);
    const tail = tailUtf8(raw_text, tail_budget);

    const combined = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ head, marker, tail });
    return .{
        .text = combined,
        .blob = blob_path,
        .truncated = true,
    };
}

fn tailUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var start = text.len - max_bytes;
    while (start < text.len and (text[start] & 0b1100_0000) == 0b1000_0000) {
        start += 1;
    }
    return text[start..];
}

fn encodeBeforeTurnPayload(allocator: Allocator, io: Io, input: BeforeTurnInput, session_id: []const u8) error{OutOfMemory}![]u8 {
    const clean_prompt = try sanitizeMultiline(allocator, input.prompt, max_command_bytes + 1);
    defer allocator.free(clean_prompt);
    const prompt_truncated = clean_prompt.len > max_command_bytes;
    const bounded_prompt = if (prompt_truncated)
        instructions.truncateUtf8(clean_prompt, max_command_bytes)
    else
        clean_prompt;

    const clean_cwd = try sanitizeSingleLine(allocator, input.cwd, 1024);
    defer allocator.free(clean_cwd);
    const clean_provider = try sanitizeSingleLine(allocator, input.provider, 128);
    defer allocator.free(clean_provider);
    const clean_model = try sanitizeSingleLine(allocator, input.model, 256);
    defer allocator.free(clean_model);
    const clean_sid = try sanitizeSingleLine(allocator, session_id, 128);
    defer allocator.free(clean_sid);

    const Payload = struct {
        version: u32,
        event: []const u8,
        timestamp_ms: i64,
        session_id: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        provider: ?[]const u8 = null,
        model: ?[]const u8 = null,
        message_count: usize,
        prompt: []const u8,
        prompt_truncated: bool = false,
    };

    return std.json.Stringify.valueAlloc(allocator, Payload{
        .version = payload_version,
        .event = "before_turn",
        .timestamp_ms = nowMs(io),
        .session_id = if (clean_sid.len > 0) clean_sid else null,
        .cwd = if (clean_cwd.len > 0) clean_cwd else null,
        .provider = if (clean_provider.len > 0) clean_provider else null,
        .model = if (clean_model.len > 0) clean_model else null,
        .message_count = input.message_count,
        .prompt = bounded_prompt,
        .prompt_truncated = prompt_truncated,
    }, .{ .emit_null_optional_fields = false });
}

fn encodeBeforeTurnEndPayload(
    allocator: Allocator,
    io: Io,
    input: BeforeTurnEndInput,
    max_continuations: u32,
    session_id: []const u8,
) error{OutOfMemory}![]u8 {
    const clean_prompt = try sanitizeMultiline(allocator, input.prompt, max_text_bytes);
    defer allocator.free(clean_prompt);
    const clean_response = try sanitizeMultiline(allocator, input.response_text, max_write_preview_bytes + 1);
    defer allocator.free(clean_response);
    const response_truncated = clean_response.len > max_write_preview_bytes;
    const bounded_response = if (response_truncated)
        instructions.truncateUtf8(clean_response, max_write_preview_bytes)
    else
        clean_response;

    const clean_cwd = try sanitizeSingleLine(allocator, input.cwd, 1024);
    defer allocator.free(clean_cwd);
    const clean_provider = try sanitizeSingleLine(allocator, input.provider, 128);
    defer allocator.free(clean_provider);
    const clean_model = try sanitizeSingleLine(allocator, input.model, 256);
    defer allocator.free(clean_model);
    const clean_sid = try sanitizeSingleLine(allocator, session_id, 128);
    defer allocator.free(clean_sid);

    const Payload = struct {
        version: u32,
        event: []const u8,
        timestamp_ms: i64,
        session_id: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        provider: ?[]const u8 = null,
        model: ?[]const u8 = null,
        model_calls: usize,
        continuation_count: u32,
        max_continuations: u32,
        prompt: []const u8,
        response: []const u8,
        response_truncated: bool = false,
    };

    return std.json.Stringify.valueAlloc(allocator, Payload{
        .version = payload_version,
        .event = "before_turn_end",
        .timestamp_ms = nowMs(io),
        .session_id = if (clean_sid.len > 0) clean_sid else null,
        .cwd = if (clean_cwd.len > 0) clean_cwd else null,
        .provider = if (clean_provider.len > 0) clean_provider else null,
        .model = if (clean_model.len > 0) clean_model else null,
        .model_calls = input.model_calls,
        .continuation_count = input.continuation_count,
        .max_continuations = max_continuations,
        .prompt = clean_prompt,
        .response = bounded_response,
        .response_truncated = response_truncated,
    }, .{ .emit_null_optional_fields = false });
}

pub fn formatSafeWebhookUrl(allocator: Allocator, raw_url: []const u8) error{OutOfMemory}![]u8 {
    if (std.mem.indexOfScalar(u8, raw_url, '?')) |q_idx| {
        return std.fmt.allocPrint(allocator, "{s}?...", .{raw_url[0..q_idx]});
    }
    return allocator.dupe(u8, raw_url);
}

pub fn formatSafeWebhookTarget(allocator: Allocator, method: config_mod.HookHttpMethod, raw_url: []const u8) error{OutOfMemory}![]u8 {
    const safe_url = try formatSafeWebhookUrl(allocator, raw_url);
    defer allocator.free(safe_url);
    return std.fmt.allocPrint(allocator, "{s} {s}", .{ method.name(), safe_url });
}

pub fn formatMaskedHeaderValue(allocator: Allocator, raw_template: []const u8) error{OutOfMemory}![]u8 {
    var env_vars: std.ArrayList([]const u8) = .empty;
    defer env_vars.deinit(allocator);

    var i: usize = 0;
    while (i < raw_template.len) {
        if (i + 2 < raw_template.len and raw_template[i] == '$' and raw_template[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, raw_template, i + 2, '}')) |close| {
                const var_name = raw_template[i + 2 .. close];
                if (var_name.len > 0) {
                    var seen = false;
                    for (env_vars.items) |existing| {
                        if (std.mem.eql(u8, existing, var_name)) {
                            seen = true;
                            break;
                        }
                    }
                    if (!seen) try env_vars.append(allocator, var_name);
                    i = close + 1;
                    continue;
                }
            }
        }
        i += 1;
    }

    if (env_vars.items.len == 0) {
        return allocator.dupe(u8, "(redacted)");
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll("(redacted; env: ") catch return error.OutOfMemory;
    for (env_vars.items, 0..) |name, idx| {
        if (idx > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.writeAll("$" ++ "{") catch return error.OutOfMemory;
        w.writeAll(name) catch return error.OutOfMemory;
        w.writeByte('}') catch return error.OutOfMemory;
    }
    w.writeByte(')') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const WebhookResult = struct {
    outcome: event_log.HookOutcome,
    http_status: ?u16 = null,
    timed_out: bool = false,
    elapsed_ms: u64 = 0,
    reason: ?[]u8 = null,

    fn deinit(self: WebhookResult, allocator: Allocator) void {
        if (self.reason) |r| allocator.free(r);
    }
};

fn sendWebhookRequest(
    allocator: Allocator,
    io: Io,
    spec: config_mod.HookSpec,
    payload_json: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    cancelled: *const std.atomic.Value(bool),
) error{ OutOfMemory, Cancelled }!WebhookResult {
    if (cancelled.load(.acquire)) return error.Cancelled;

    const raw_url = spec.url orelse {
        return .{
            .outcome = .failed,
            .reason = try allocator.dupe(u8, "webhook missing URL"),
        };
    };
    const uri = std.Uri.parse(raw_url) catch {
        return .{
            .outcome = .failed,
            .reason = try allocator.dupe(u8, "webhook has invalid URL"),
        };
    };

    var ephemeral = std.heap.ArenaAllocator.init(allocator);
    defer ephemeral.deinit();
    const arena = ephemeral.allocator();

    var content_type: []const u8 = "application/json";
    var extra_headers: std.ArrayList(std.http.Header) = .empty;
    for (spec.headers) |entry| {
        const expanded = try config_mod.expandEnvTemplate(arena, entry.value, environ_map);
        if (!config_mod.isValidHookHeaderValue(expanded)) {
            return .{
                .outcome = .failed,
                .reason = try std.fmt.allocPrint(allocator, "webhook header '{s}' invalid after env expansion", .{entry.name}),
            };
        }
        if (std.ascii.eqlIgnoreCase(entry.name, "content-type")) {
            if (expanded.len > 0) content_type = expanded;
            continue;
        }
        try extra_headers.append(arena, .{ .name = entry.name, .value = expanded });
    }

    const body = try arena.dupe(u8, payload_json);
    const timeout_ms: u64 = spec.effectiveTimeoutMs();
    const started = Io.Clock.awake.now(io);

    const SelectResult = union(enum) {
        response: anyerror!u16,
        watchdog: error{ Cancelled, Timeout },
    };
    var results: [2]SelectResult = undefined;
    var select = Io.Select(SelectResult).init(io, &results);
    defer while (select.cancel()) |_| {};

    select.concurrent(.watchdog, watchWebhook, .{ io, @as(i64, @intCast(timeout_ms)), cancelled }) catch {
        const elapsed_ms = elapsedMsSince(io, started);
        return .{
            .outcome = .failed,
            .elapsed_ms = elapsed_ms,
            .reason = try allocator.dupe(u8, "webhook scheduler unavailable"),
        };
    };
    select.concurrent(.response, executeWebhookHttp, .{
        allocator,
        io,
        spec.method.toStdMethod(),
        uri,
        body,
        content_type,
        extra_headers.items,
    }) catch {
        const elapsed_ms = elapsedMsSince(io, started);
        return .{
            .outcome = .failed,
            .elapsed_ms = elapsed_ms,
            .reason = try allocator.dupe(u8, "webhook scheduler unavailable"),
        };
    };

    const awaited = select.await() catch return error.Cancelled;
    const elapsed_ms = elapsedMsSince(io, started);

    switch (awaited) {
        .watchdog => |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            error.Timeout => return .{
                .outcome = .timed_out,
                .timed_out = true,
                .elapsed_ms = elapsed_ms,
                .reason = try std.fmt.allocPrint(allocator, "webhook timed out after {d}ms", .{timeout_ms}),
            },
        },
        .response => |resp| {
            if (resp) |status_code| {
                if (status_code >= 200 and status_code < 300) {
                    return .{
                        .outcome = .notified,
                        .http_status = status_code,
                        .elapsed_ms = elapsed_ms,
                    };
                }
                return .{
                    .outcome = .failed,
                    .http_status = status_code,
                    .elapsed_ms = elapsed_ms,
                    .reason = try std.fmt.allocPrint(allocator, "webhook returned HTTP {d}", .{status_code}),
                };
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (cancelled.load(.acquire)) return error.Cancelled;
                return .{
                    .outcome = .failed,
                    .elapsed_ms = elapsed_ms,
                    .reason = try std.fmt.allocPrint(allocator, "webhook request failed ({s})", .{@errorName(err)}),
                };
            }
        },
    }
}

fn watchWebhook(io: Io, timeout_ms: i64, cancelled: *const std.atomic.Value(bool)) error{ Cancelled, Timeout } {
    const started = Io.Clock.awake.now(io).toMilliseconds();
    const limit = @max(timeout_ms, 1);
    while (!cancelled.load(.acquire)) {
        const elapsed = Io.Clock.awake.now(io).toMilliseconds() - started;
        const remaining = limit - elapsed;
        if (remaining <= 0) return error.Timeout;
        io.sleep(.fromMilliseconds(@min(remaining, 25)), .awake) catch return error.Cancelled;
    }
    return error.Cancelled;
}

fn executeWebhookHttp(
    allocator: Allocator,
    io: Io,
    method: std.http.Method,
    uri: std.Uri,
    body: []u8,
    content_type: []const u8,
    extra_headers: []const std.http.Header,
) anyerror!u16 {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var request = try client.request(method, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = content_type },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = extra_headers,
    });
    defer request.deinit();
    if (request.connection) |conn| conn.closing = true;
    try request.sendBodyComplete(body);
    const response = try request.receiveHead(&.{});
    return @backingInt(response.head.status);
}

fn encodeBeforeBashPayload(allocator: Allocator, io: Io, input: BeforeBashInput) error{OutOfMemory}![]u8 {
    const utf8_cmd = try event_log.sanitizeUtf8Alloc(allocator, input.command);
    defer allocator.free(utf8_cmd);
    const cleaned_cmd = try stripNulBytes(allocator, utf8_cmd);
    defer allocator.free(cleaned_cmd);
    const bounded_cmd = instructions.truncateUtf8(cleaned_cmd, max_command_bytes);
    var truncated = bounded_cmd.len < cleaned_cmd.len;

    var owned_argv: ?[][]u8 = null;
    var owned_argv_count: usize = 0;
    var argv_view: ?[][]const u8 = null;
    defer {
        if (owned_argv) |items| {
            for (items[0..owned_argv_count]) |item| allocator.free(item);
            allocator.free(items);
        }
        if (argv_view) |view| allocator.free(view);
    }
    if (input.argv) |raw_argv| {
        const owned = try allocator.alloc([]u8, raw_argv.len);
        owned_argv = owned;
        const view = try allocator.alloc([]const u8, raw_argv.len);
        argv_view = view;
        var remaining_bytes: usize = max_command_bytes;
        for (raw_argv, 0..) |raw_arg, idx| {
            const utf8_arg = try event_log.sanitizeUtf8Alloc(allocator, raw_arg);
            defer allocator.free(utf8_arg);
            const cleaned_arg = try stripNulBytes(allocator, utf8_arg);
            defer allocator.free(cleaned_arg);
            const bounded_arg = instructions.truncateUtf8(cleaned_arg, remaining_bytes);
            if (bounded_arg.len < cleaned_arg.len) truncated = true;
            remaining_bytes -= bounded_arg.len;
            const copy = try allocator.dupe(u8, bounded_arg);
            owned[idx] = copy;
            view[idx] = copy;
            owned_argv_count = idx + 1;
        }
    }

    const clean_cwd = try sanitizeSingleLine(allocator, input.cwd, 1024);
    defer allocator.free(clean_cwd);
    const clean_call_id = try sanitizeSingleLine(allocator, input.call_id, 128);
    defer allocator.free(clean_call_id);
    const clean_sid = try sanitizeSingleLine(allocator, input.session_id, 128);
    defer allocator.free(clean_sid);

    const Payload = struct {
        version: u32,
        event: []const u8,
        timestamp_ms: i64,
        session_id: ?[]const u8 = null,
        command: []const u8,
        argv: ?[]const []const u8 = null,
        command_truncated: bool = false,
        cwd: []const u8,
        background: bool,
        timeout_ms: ?u64 = null,
        call_id: ?[]const u8 = null,
    };

    return std.json.Stringify.valueAlloc(allocator, Payload{
        .version = payload_version,
        .event = "before_bash",
        .timestamp_ms = nowMs(io),
        .session_id = if (clean_sid.len > 0) clean_sid else null,
        .command = bounded_cmd,
        .argv = if (argv_view) |view| view else null,
        .command_truncated = truncated,
        .cwd = clean_cwd,
        .background = input.background,
        .timeout_ms = input.timeout_ms,
        .call_id = if (clean_call_id.len > 0) clean_call_id else null,
    }, .{ .emit_null_optional_fields = false });
}

fn encodeBeforeWritePayload(allocator: Allocator, io: Io, input: BeforeWriteInput) error{OutOfMemory}![]u8 {
    const clean_cwd = try sanitizeSingleLine(allocator, input.cwd, 1024);
    defer allocator.free(clean_cwd);
    const clean_path = try sanitizeSingleLine(allocator, input.path, 1024);
    defer allocator.free(clean_path);
    const clean_resolved = try sanitizeSingleLine(allocator, input.resolved_path, 2048);
    defer allocator.free(clean_resolved);
    const clean_call_id = try sanitizeSingleLine(allocator, input.call_id, 128);
    defer allocator.free(clean_call_id);
    const clean_sid = try sanitizeSingleLine(allocator, input.session_id, 128);
    defer allocator.free(clean_sid);

    const raw_prefix_len = @min(input.content.len, max_write_preview_bytes + 4);
    const utf8_preview = try event_log.sanitizeUtf8Alloc(allocator, input.content[0..raw_prefix_len]);
    defer allocator.free(utf8_preview);
    const cleaned_preview = try stripNulBytes(allocator, utf8_preview);
    defer allocator.free(cleaned_preview);
    const bounded_preview = instructions.truncateUtf8(cleaned_preview, max_write_preview_bytes);
    const preview_truncated = raw_prefix_len < input.content.len or bounded_preview.len < cleaned_preview.len;

    const Payload = struct {
        version: u32,
        event: []const u8,
        timestamp_ms: i64,
        session_id: ?[]const u8 = null,
        call_id: ?[]const u8 = null,
        cwd: []const u8,
        path: []const u8,
        resolved_path: []const u8,
        bytes: usize,
        preview: []const u8,
        preview_truncated: bool,
    };

    return std.json.Stringify.valueAlloc(allocator, Payload{
        .version = payload_version,
        .event = "before_write",
        .timestamp_ms = nowMs(io),
        .session_id = if (clean_sid.len > 0) clean_sid else null,
        .call_id = if (clean_call_id.len > 0) clean_call_id else null,
        .cwd = clean_cwd,
        .path = clean_path,
        .resolved_path = clean_resolved,
        .bytes = input.content.len,
        .preview = bounded_preview,
        .preview_truncated = preview_truncated,
    }, .{ .emit_null_optional_fields = false });
}

fn encodeBeforeMcpPayload(allocator: Allocator, io: Io, input: BeforeMcpInput) error{OutOfMemory}![]u8 {
    const clean_cwd = try sanitizeSingleLine(allocator, input.cwd, 1024);
    defer allocator.free(clean_cwd);
    const clean_server = try sanitizeSingleLine(allocator, input.server, 256);
    defer allocator.free(clean_server);
    const clean_tool = try sanitizeSingleLine(allocator, input.tool, 256);
    defer allocator.free(clean_tool);
    const clean_call_id = try sanitizeSingleLine(allocator, input.call_id, 128);
    defer allocator.free(clean_call_id);
    const clean_sid = try sanitizeSingleLine(allocator, input.session_id, 128);
    defer allocator.free(clean_sid);

    const raw_prefix_len = @min(input.arguments_json.len, max_mcp_arguments_bytes + 4);
    const utf8_args = try event_log.sanitizeUtf8Alloc(allocator, input.arguments_json[0..raw_prefix_len]);
    defer allocator.free(utf8_args);
    const cleaned_args = try stripNulBytes(allocator, utf8_args);
    defer allocator.free(cleaned_args);
    const bounded_args = instructions.truncateUtf8(cleaned_args, max_mcp_arguments_bytes);
    const args_truncated = raw_prefix_len < input.arguments_json.len or bounded_args.len < cleaned_args.len;

    const Payload = struct {
        version: u32,
        event: []const u8,
        timestamp_ms: i64,
        session_id: ?[]const u8 = null,
        call_id: ?[]const u8 = null,
        cwd: []const u8,
        server: []const u8,
        tool: []const u8,
        arguments_json: []const u8,
        arguments_truncated: bool,
    };

    return std.json.Stringify.valueAlloc(allocator, Payload{
        .version = payload_version,
        .event = "before_mcp",
        .timestamp_ms = nowMs(io),
        .session_id = if (clean_sid.len > 0) clean_sid else null,
        .call_id = if (clean_call_id.len > 0) clean_call_id else null,
        .cwd = clean_cwd,
        .server = clean_server,
        .tool = clean_tool,
        .arguments_json = bounded_args,
        .arguments_truncated = args_truncated,
    }, .{ .emit_null_optional_fields = false });
}

fn encodeTurnDonePayload(allocator: Allocator, io: Io, input: TurnDoneInput, session_id: []const u8) error{OutOfMemory}![]u8 {
    const clean_summary = try sanitizeMultiline(allocator, input.summary, max_text_bytes);
    defer allocator.free(clean_summary);
    const clean_provider = try sanitizeSingleLine(allocator, input.provider, 128);
    defer allocator.free(clean_provider);
    const clean_model = try sanitizeSingleLine(allocator, input.model, 256);
    defer allocator.free(clean_model);
    const clean_sid = try sanitizeSingleLine(allocator, session_id, 128);
    defer allocator.free(clean_sid);

    const maybe_usage: ?event_log.Usage = if (input.usage) |u|
        if (u.prompt_tokens != null or u.completion_tokens != null or u.reasoning_tokens != null or u.cached_tokens != null) u else null
    else
        null;

    const Payload = struct {
        version: u32,
        event: []const u8,
        timestamp_ms: i64,
        session_id: ?[]const u8 = null,
        status: []const u8,
        summary: []const u8,
        elapsed_ms: u64,
        model_calls: usize,
        provider: ?[]const u8 = null,
        model: ?[]const u8 = null,
        usage: ?event_log.Usage = null,
    };

    return std.json.Stringify.valueAlloc(allocator, Payload{
        .version = payload_version,
        .event = "turn_done",
        .timestamp_ms = nowMs(io),
        .session_id = if (clean_sid.len > 0) clean_sid else null,
        .status = @tagName(input.status),
        .summary = clean_summary,
        .elapsed_ms = input.elapsed_ms,
        .model_calls = input.model_calls,
        .provider = if (clean_provider.len > 0) clean_provider else null,
        .model = if (clean_model.len > 0) clean_model else null,
        .usage = maybe_usage,
    }, .{ .emit_null_optional_fields = false });
}

fn encodeDelegationPayload(
    allocator: Allocator,
    io: Io,
    trigger: event_log.HookTrigger,
    status: []const u8,
    input: DelegationInput,
    session_id: []const u8,
) error{OutOfMemory}![]u8 {
    const clean_job_id = try sanitizeSingleLine(allocator, input.job_id, 128);
    defer allocator.free(clean_job_id);
    const clean_title = try sanitizeSingleLine(allocator, input.title, max_title_bytes);
    defer allocator.free(clean_title);
    const clean_summary = try sanitizeMultiline(allocator, input.summary, max_text_bytes);
    defer allocator.free(clean_summary);
    const clean_recipient = try sanitizeSingleLine(allocator, input.recipient, 128);
    defer allocator.free(clean_recipient);
    const clean_sid = try sanitizeSingleLine(allocator, session_id, 128);
    defer allocator.free(clean_sid);

    const Payload = struct {
        version: u32,
        event: []const u8,
        timestamp_ms: i64,
        session_id: ?[]const u8 = null,
        job_id: []const u8,
        title: []const u8,
        status: []const u8,
        summary: []const u8,
        recipient: ?[]const u8 = null,
    };

    return std.json.Stringify.valueAlloc(allocator, Payload{
        .version = payload_version,
        .event = @tagName(trigger),
        .timestamp_ms = nowMs(io),
        .session_id = if (clean_sid.len > 0) clean_sid else null,
        .job_id = clean_job_id,
        .title = clean_title,
        .status = status,
        .summary = clean_summary,
        .recipient = if (clean_recipient.len > 0) clean_recipient else null,
    }, .{ .emit_null_optional_fields = false });
}

fn encodeNeedsYouPayload(allocator: Allocator, io: Io, input: NeedsYouInput, session_id: []const u8) error{OutOfMemory}![]u8 {
    const clean_job_id = try sanitizeSingleLine(allocator, input.job_id, 128);
    defer allocator.free(clean_job_id);
    const clean_title = try sanitizeSingleLine(allocator, input.title, max_title_bytes);
    defer allocator.free(clean_title);
    const clean_prompt = try sanitizeMultiline(allocator, input.prompt, max_text_bytes);
    defer allocator.free(clean_prompt);
    const clean_sid = try sanitizeSingleLine(allocator, session_id, 128);
    defer allocator.free(clean_sid);

    var clean_choices: std.ArrayList([]u8) = .empty;
    defer {
        for (clean_choices.items) |choice| allocator.free(choice);
        clean_choices.deinit(allocator);
    }
    for (input.choices) |choice| {
        if (clean_choices.items.len >= 16) break;
        const clean = try sanitizeSingleLine(allocator, choice, 256);
        if (clean.len > 0) {
            try clean_choices.append(allocator, clean);
        } else {
            allocator.free(clean);
        }
    }

    const Payload = struct {
        version: u32,
        event: []const u8,
        timestamp_ms: i64,
        session_id: ?[]const u8 = null,
        job_id: []const u8,
        title: []const u8,
        prompt: []const u8,
        choices: []const []const u8,
    };

    return std.json.Stringify.valueAlloc(allocator, Payload{
        .version = payload_version,
        .event = "needs_you",
        .timestamp_ms = nowMs(io),
        .session_id = if (clean_sid.len > 0) clean_sid else null,
        .job_id = clean_job_id,
        .title = clean_title,
        .prompt = clean_prompt,
        .choices = clean_choices.items,
    }, .{ .emit_null_optional_fields = false });
}

pub const all_triggers = [_]event_log.HookTrigger{
    .before_turn,
    .before_bash,
    .before_write,
    .before_mcp,
    .before_turn_end,
    .turn_done,
    .delegation_ready,
    .delegation_failed,
    .needs_you,
};

fn writeMatchSummary(writer: *std.Io.Writer, match: config_mod.HookMatch) !void {
    if (match.isEmpty()) {
        try writer.writeAll("(all)");
        return;
    }
    var first = true;
    if (match.cwd_prefix) |v| {
        try writer.print("cwd_prefix={s}", .{v});
        first = false;
    }
    if (match.command_prefix.len > 0) {
        if (!first) try writer.writeAll(" ");
        try writer.writeAll("command_prefix=[");
        for (match.command_prefix, 0..) |w, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.writeAll(w);
        }
        try writer.writeAll("]");
        first = false;
    }
    if (match.command_glob) |v| {
        if (!first) try writer.writeAll(" ");
        try writer.print("command_glob={s}", .{v});
        first = false;
    }
    if (match.command_contains) |v| {
        if (!first) try writer.writeAll(" ");
        try writer.print("command_contains={s}", .{v});
        first = false;
    }
    if (match.path_glob) |v| {
        if (!first) try writer.writeAll(" ");
        try writer.print("path_glob={s}", .{v});
        first = false;
    }
    if (match.mcp_server) |v| {
        if (!first) try writer.writeAll(" ");
        try writer.print("mcp_server={s}", .{v});
        first = false;
    }
    if (match.mcp_tool) |v| {
        if (!first) try writer.writeAll(" ");
        try writer.print("mcp_tool={s}", .{v});
        first = false;
    }
    if (match.status.len > 0) {
        if (!first) try writer.writeAll(" ");
        try writer.writeAll("status=[");
        for (match.status, 0..) |s, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.writeAll(s);
        }
        try writer.writeAll("]");
    }
}

pub fn formatUntrustedRepoHooksNotice(
    allocator: Allocator,
    repo_statuses: []const config_mod.RepoHookStatus,
) error{OutOfMemory}!?[]u8 {
    var count: usize = 0;
    for (repo_statuses) |st| {
        if (st.state != .trusted) count += 1;
    }
    if (count == 0) return null;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    var idx: usize = 0;
    for (repo_statuses) |st| {
        if (st.state == .trusted) continue;
        if (idx > 0) w.writeByte('\n') catch return error.OutOfMemory;
        switch (st.state) {
            .untrusted => {
                w.print("Warning: untrusted repo hooks not executed: {s} (sha256={s}). Approve with: simplex-agent hooks trust {s}", .{
                    st.path,
                    st.sha256[0..12],
                    st.path,
                }) catch return error.OutOfMemory;
            },
            .modified => {
                w.print("Warning: modified repo hooks not executed (SHA-256 mismatch): {s}. Re-approve after review with: simplex-agent hooks trust {s}", .{
                    st.path,
                    st.path,
                }) catch return error.OutOfMemory;
            },
            .invalid => {
                w.print("Warning: trusted repo hooks file could not be parsed: {s}", .{st.path}) catch return error.OutOfMemory;
            },
            .trusted => unreachable,
        }
        idx += 1;
    }
    return try out.toOwnedSlice();
}

pub fn formatHooksListText(
    allocator: Allocator,
    cfg: config_mod.HooksConfig,
    ignored_workspace_hooks: bool,
    ignored_paths: []const []const u8,
) error{OutOfMemory}![]u8 {
    return formatHooksListTextWithRepoStatus(allocator, cfg, ignored_workspace_hooks, ignored_paths, &.{});
}

pub fn formatHooksListTextWithRepoStatus(
    allocator: Allocator,
    cfg: config_mod.HooksConfig,
    ignored_workspace_hooks: bool,
    ignored_paths: []const []const u8,
    repo_statuses: []const config_mod.RepoHookStatus,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    if (ignored_workspace_hooks) {
        w.writeAll("Warning: workspace-local hooks were ignored (hooks are global-only in ~/.simplex/config.json)") catch return error.OutOfMemory;
        if (ignored_paths.len > 0) {
            w.writeAll(": ") catch return error.OutOfMemory;
            for (ignored_paths, 0..) |p, idx| {
                if (idx > 0) w.writeAll(", ") catch return error.OutOfMemory;
                w.writeAll(p) catch return error.OutOfMemory;
            }
        }
        w.writeAll("\n\n") catch return error.OutOfMemory;
    }

    var has_trusted_repo = false;
    var has_untrusted_repo = false;
    for (repo_statuses) |st| {
        if (st.state == .trusted) has_trusted_repo = true else has_untrusted_repo = true;
    }

    if (has_untrusted_repo) {
        for (repo_statuses) |st| {
            switch (st.state) {
                .untrusted => {
                    w.print("Warning: untrusted repo hooks were NOT executed: {s}\n", .{st.path}) catch return error.OutOfMemory;
                    w.print("  sha256: {s}\n", .{st.sha256[0..]}) catch return error.OutOfMemory;
                    w.print("  Approve with: simplex-agent hooks trust {s}\n", .{st.path}) catch return error.OutOfMemory;
                },
                .modified => {
                    w.print("Warning: modified repo hooks were NOT executed (SHA-256 mismatch): {s}\n", .{st.path}) catch return error.OutOfMemory;
                    w.print("  actual sha256:   {s}\n", .{st.sha256[0..]}) catch return error.OutOfMemory;
                    if (st.expected_sha256) |exp| {
                        w.print("  approved sha256: {s}\n", .{exp[0..]}) catch return error.OutOfMemory;
                    }
                    w.print("  Re-approve after review with: simplex-agent hooks trust {s}\n", .{st.path}) catch return error.OutOfMemory;
                },
                .invalid => {
                    w.print("Warning: trusted repo hooks file could not be parsed: {s} (sha256={s})\n", .{
                        st.path,
                        st.sha256[0..],
                    }) catch return error.OutOfMemory;
                },
                .trusted => {},
            }
        }
        w.writeByte('\n') catch return error.OutOfMemory;
    }

    if (has_trusted_repo) {
        w.writeAll("Trusted repo hooks:\n") catch return error.OutOfMemory;
        for (repo_statuses) |st| {
            if (st.state != .trusted) continue;
            w.print("  {s} ({d} hook(s), sha256={s})\n", .{
                st.path,
                st.hook_count,
                st.sha256[0..12],
            }) catch return error.OutOfMemory;
        }
        w.writeByte('\n') catch return error.OutOfMemory;
    }

    if (cfg.isEmpty()) {
        w.writeAll("No hooks configured (configure under \"hooks\" in ~/.simplex/config.json).\n") catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    if (has_trusted_repo) {
        w.writeAll("Configured hooks (global + trusted repo hooks):\n") catch return error.OutOfMemory;
    } else {
        w.writeAll("Configured hooks (global-only):\n") catch return error.OutOfMemory;
    }
    for (all_triggers) |trigger| {
        const inherited = trigger == .delegation_failed and !cfg.has_delegation_failed and cfg.delegation_ready.len > 0;
        const specs = specsForTriggerInConfig(cfg, trigger);
        if (specs.len == 0) continue;

        if (inherited) {
            w.print("  {s} (inherited from delegation_ready):\n", .{@tagName(trigger)}) catch return error.OutOfMemory;
        } else if (trigger == .before_turn_end) {
            w.print("  {s} ({d}, max_retries={d}):\n", .{ @tagName(trigger), specs.len, cfg.effectiveBeforeTurnEndMaxRetries() }) catch return error.OutOfMemory;
        } else {
            w.print("  {s} ({d}):\n", .{ @tagName(trigger), specs.len }) catch return error.OutOfMemory;
        }
        for (specs, 0..) |spec, idx| {
            const label = spec.name orelse "(unnamed)";
            const state = if (spec.enabled) "enabled" else "disabled";
            if (spec.isWebhook()) {
                w.print("    [{d}] {s} ({s}, webhook, timeout={d}ms)\n", .{
                    idx,
                    label,
                    state,
                    spec.effectiveTimeoutMs(),
                }) catch return error.OutOfMemory;
                if (spec.source_path) |src_path| {
                    w.print("        source: repo ({s})\n", .{src_path}) catch return error.OutOfMemory;
                }
                if (!spec.match.isEmpty()) {
                    w.writeAll("        match: ") catch return error.OutOfMemory;
                    writeMatchSummary(w, spec.match) catch return error.OutOfMemory;
                    w.writeByte('\n') catch return error.OutOfMemory;
                }
                const target = try formatSafeWebhookTarget(allocator, spec.method, spec.url.?);
                defer allocator.free(target);
                w.print("        target: {s}\n", .{target}) catch return error.OutOfMemory;
                if (spec.headers.len > 0) {
                    w.writeAll("        headers: ") catch return error.OutOfMemory;
                    for (spec.headers, 0..) |header, hidx| {
                        if (hidx > 0) w.writeAll(", ") catch return error.OutOfMemory;
                        const masked = try formatMaskedHeaderValue(allocator, header.value);
                        defer allocator.free(masked);
                        w.print("{s}={s}", .{ header.name, masked }) catch return error.OutOfMemory;
                    }
                    w.writeByte('\n') catch return error.OutOfMemory;
                }
            } else {
                w.print("    [{d}] {s} ({s}, timeout={d}ms, fail_mode={s})\n", .{
                    idx,
                    label,
                    state,
                    spec.effectiveTimeoutMs(),
                    spec.fail_mode.name(),
                }) catch return error.OutOfMemory;
                if (spec.source_path) |src_path| {
                    w.print("        source: repo ({s})\n", .{src_path}) catch return error.OutOfMemory;
                }
                if (!spec.match.isEmpty()) {
                    w.writeAll("        match: ") catch return error.OutOfMemory;
                    writeMatchSummary(w, spec.match) catch return error.OutOfMemory;
                    w.writeByte('\n') catch return error.OutOfMemory;
                }
                w.writeAll("        argv: ") catch return error.OutOfMemory;
                for (spec.argv, 0..) |arg, aidx| {
                    if (aidx > 0) w.writeByte(' ') catch return error.OutOfMemory;
                    w.writeAll(arg) catch return error.OutOfMemory;
                }
                w.writeByte('\n') catch return error.OutOfMemory;
            }
        }
    }

    return out.toOwnedSlice();
}

fn cloneRedactedSpecSlice(arena: Allocator, specs: []const config_mod.HookSpec) error{OutOfMemory}![]const config_mod.HookSpec {
    if (specs.len == 0) return &.{};
    const copied = try arena.alloc(config_mod.HookSpec, specs.len);
    for (specs, 0..) |spec, idx| {
        var redacted_headers: []const config_mod.HeaderEntry = &.{};
        if (spec.headers.len > 0) {
            const headers = try arena.alloc(config_mod.HeaderEntry, spec.headers.len);
            for (spec.headers, 0..) |h, hidx| {
                headers[hidx] = .{
                    .name = try arena.dupe(u8, h.name),
                    .value = try formatMaskedHeaderValue(arena, h.value),
                };
            }
            redacted_headers = headers;
        }
        copied[idx] = .{
            .name = spec.name,
            .argv = spec.argv,
            .url = if (spec.url) |u| try formatSafeWebhookUrl(arena, u) else null,
            .method = spec.method,
            .headers = redacted_headers,
            .match = spec.match,
            .timeout_ms = spec.timeout_ms,
            .enabled = spec.enabled,
            .fail_mode = spec.fail_mode,
            .source_path = spec.source_path,
            .source_sha256 = spec.source_sha256,
        };
    }
    return copied;
}

pub fn formatHooksListJson(
    allocator: Allocator,
    cfg: config_mod.HooksConfig,
    ignored_workspace_hooks: bool,
    ignored_paths: []const []const u8,
) error{OutOfMemory}![]u8 {
    return formatHooksListJsonWithRepoStatus(allocator, cfg, ignored_workspace_hooks, ignored_paths, &.{});
}

pub fn formatHooksListJsonWithRepoStatus(
    allocator: Allocator,
    cfg: config_mod.HooksConfig,
    ignored_workspace_hooks: bool,
    ignored_paths: []const []const u8,
    repo_statuses: []const config_mod.RepoHookStatus,
) error{OutOfMemory}![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const redacted_cfg: config_mod.HooksConfig = .{
        .before_turn = cfg.before_turn,
        .before_bash = cfg.before_bash,
        .before_write = cfg.before_write,
        .before_mcp = cfg.before_mcp,
        .before_turn_end = cfg.before_turn_end,
        .before_turn_end_max_retries = cfg.effectiveBeforeTurnEndMaxRetries(),
        .turn_done = try cloneRedactedSpecSlice(arena, cfg.turn_done),
        .delegation_ready = try cloneRedactedSpecSlice(arena, cfg.delegation_ready),
        .delegation_failed = try cloneRedactedSpecSlice(arena, cfg.delegation_failed),
        .has_delegation_failed = cfg.has_delegation_failed,
        .needs_you = try cloneRedactedSpecSlice(arena, cfg.needs_you),
    };

    const JsonRepoHookStatus = struct {
        path: []const u8,
        status: []const u8,
        sha256: []const u8,
        expected_sha256: ?[]const u8 = null,
        approved_at_ms: ?i64 = null,
        hook_count: usize,
    };
    const repo_items = try allocator.alloc(JsonRepoHookStatus, repo_statuses.len);
    defer allocator.free(repo_items);
    for (repo_statuses, 0..) |st, i| {
        repo_items[i] = .{
            .path = st.path,
            .status = st.state.name(),
            .sha256 = st.sha256[0..],
            .expected_sha256 = if (st.expected_sha256) |*exp| exp[0..] else null,
            .approved_at_ms = st.approved_at_ms,
            .hook_count = st.hook_count,
        };
    }
    const Payload = struct {
        hooks: config_mod.HooksConfig,
        ignored_workspace_hooks: bool,
        ignored_workspace_hooks_paths: []const []const u8,
        repo_hooks: []const JsonRepoHookStatus,
    };
    return std.json.Stringify.valueAlloc(allocator, Payload{
        .hooks = redacted_cfg,
        .ignored_workspace_hooks = ignored_workspace_hooks,
        .ignored_workspace_hooks_paths = ignored_paths,
        .repo_hooks = repo_items,
    }, .{ .whitespace = .indent_2 });
}

pub const HookTestInput = struct {
    trigger: event_log.HookTrigger,
    cwd: []const u8 = "",
    command: []const u8 = "echo hello",
    path: []const u8 = "example.txt",
    content: []const u8 = "sample content\n",
    server: []const u8 = "demo",
    tool: []const u8 = "ping",
    arguments_json: []const u8 = "{}",
    status: event_log.TurnOutcome = .completed,
    summary: []const u8 = "Synthetic hook test",
    job_id: []const u8 = "dlg_test",
    title: []const u8 = "Synthetic delegation",
    prompt: []const u8 = "Approve synthetic action?",
    user_prompt: []const u8 = "Summarize workspace status",
    response_text: []const u8 = "Synthetic assistant response.",
    continuation_count: u32 = 0,
    choices: []const []const u8 = &.{ "Approve", "Reject" },
    trust_store_path: ?[]const u8 = null,
};

pub const HookTestStatus = enum {
    matched,
    skipped_disabled,
    skipped_no_match,
    skipped_untrusted,
};

pub const HookTestEntry = struct {
    index: usize,
    name: ?[]u8 = null,
    argv0: []u8,
    status: HookTestStatus,
    exit_code: ?i32 = null,
    http_status: ?u16 = null,
    timed_out: bool = false,
    elapsed_ms: u64 = 0,
    outcome: ?event_log.HookOutcome = null,
    allowed: ?bool = null,
    reason: ?[]u8 = null,
    additional_context: ?[]u8 = null,
    stderr: ?[]u8 = null,

    pub fn deinit(self: HookTestEntry, allocator: Allocator) void {
        if (self.name) |n| allocator.free(n);
        allocator.free(self.argv0);
        if (self.reason) |r| allocator.free(r);
        if (self.additional_context) |c| allocator.free(c);
        if (self.stderr) |s| allocator.free(s);
    }
};

pub const HookTestReport = struct {
    trigger: event_log.HookTrigger,
    allowed: bool,
    payload_json: []u8,
    entries: []HookTestEntry,

    pub fn deinit(self: HookTestReport, allocator: Allocator) void {
        allocator.free(self.payload_json);
        for (self.entries) |entry| entry.deinit(allocator);
        allocator.free(self.entries);
    }
};

pub fn runHooksTest(
    allocator: Allocator,
    io: Io,
    cfg: config_mod.HooksConfig,
    input: HookTestInput,
    environ_map: ?*const std.process.Environ.Map,
) error{OutOfMemory}!HookTestReport {
    var resolved_buf: ?[]u8 = null;
    defer if (resolved_buf) |b| allocator.free(b);
    const resolved_path: []const u8 = if (input.trigger == .before_write) blk: {
        if (std.fs.path.isAbsolute(input.path)) {
            resolved_buf = std.fs.path.resolve(allocator, &.{input.path}) catch null;
        } else if (input.cwd.len > 0) {
            resolved_buf = std.fs.path.resolve(allocator, &.{ input.cwd, input.path }) catch null;
        } else {
            resolved_buf = std.fs.path.resolve(allocator, &.{input.path}) catch null;
        }
        break :blk resolved_buf orelse input.path;
    } else "";

    const max_continuations = cfg.effectiveBeforeTurnEndMaxRetries();
    const payload = switch (input.trigger) {
        .before_turn => try encodeBeforeTurnPayload(allocator, io, .{
            .prompt = input.user_prompt,
            .cwd = input.cwd,
            .message_count = 1,
            .session_id = "test_session",
        }, "test_session"),
        .before_turn_end => try encodeBeforeTurnEndPayload(allocator, io, .{
            .prompt = input.user_prompt,
            .response_text = input.response_text,
            .cwd = input.cwd,
            .model_calls = 1,
            .continuation_count = input.continuation_count,
            .session_id = "test_session",
        }, max_continuations, "test_session"),
        .before_bash => try encodeBeforeBashPayload(allocator, io, .{
            .command = input.command,
            .cwd = input.cwd,
            .call_id = "test_call",
            .session_id = "test_session",
        }),
        .before_write => try encodeBeforeWritePayload(allocator, io, .{
            .path = input.path,
            .resolved_path = resolved_path,
            .content = input.content,
            .cwd = input.cwd,
            .call_id = "test_call",
            .session_id = "test_session",
        }),
        .before_mcp => try encodeBeforeMcpPayload(allocator, io, .{
            .server = input.server,
            .tool = input.tool,
            .arguments_json = input.arguments_json,
            .cwd = input.cwd,
            .call_id = "test_call",
            .session_id = "test_session",
        }),
        .turn_done => try encodeTurnDonePayload(allocator, io, .{
            .status = input.status,
            .summary = input.summary,
            .elapsed_ms = 120,
            .model_calls = 1,
            .session_id = "test_session",
        }, "test_session"),
        .delegation_ready => try encodeDelegationPayload(allocator, io, .delegation_ready, "ready", .{
            .job_id = input.job_id,
            .title = input.title,
            .summary = input.summary,
            .recipient = "Main thread",
            .session_id = "test_session",
        }, "test_session"),
        .delegation_failed => try encodeDelegationPayload(allocator, io, .delegation_failed, "failed", .{
            .job_id = input.job_id,
            .title = input.title,
            .summary = input.summary,
            .recipient = "Main thread",
            .session_id = "test_session",
        }, "test_session"),
        .needs_you => try encodeNeedsYouPayload(allocator, io, .{
            .job_id = input.job_id,
            .title = input.title,
            .prompt = input.prompt,
            .choices = input.choices,
            .session_id = "test_session",
        }, "test_session"),
    };
    errdefer allocator.free(payload);

    const match_ctx: MatchContext = switch (input.trigger) {
        .before_turn, .before_turn_end => .{ .cwd = input.cwd },
        .before_bash => .{ .cwd = input.cwd, .command = input.command },
        .before_write => .{ .cwd = input.cwd, .path = input.path, .resolved_path = resolved_path },
        .before_mcp => .{ .cwd = input.cwd, .mcp_server = input.server, .mcp_tool = input.tool },
        .turn_done => .{ .cwd = input.cwd, .status = @tagName(input.status) },
        .delegation_ready => .{ .cwd = input.cwd, .status = "ready" },
        .delegation_failed => .{ .cwd = input.cwd, .status = "failed" },
        .needs_you => .{ .cwd = input.cwd },
    };

    const specs = specsForTriggerInConfig(cfg, input.trigger);
    var entries: std.ArrayList(HookTestEntry) = .empty;
    errdefer {
        for (entries.items) |entry| entry.deinit(allocator);
        entries.deinit(allocator);
    }

    var cancelled = std.atomic.Value(bool).init(false);
    var overall_allowed = true;

    for (specs, 0..) |spec, idx| {
        const name_copy = if (spec.name) |n| try allocator.dupe(u8, n) else null;
        errdefer if (name_copy) |n| allocator.free(n);
        const argv0_copy = if (spec.isWebhook())
            try formatSafeWebhookTarget(allocator, spec.method, spec.url.?)
        else
            try allocator.dupe(u8, if (spec.argv.len > 0) spec.argv[0] else "");
        errdefer allocator.free(argv0_copy);

        if (!spec.enabled or !spec.valid()) {
            try entries.append(allocator, .{
                .index = idx,
                .name = name_copy,
                .argv0 = argv0_copy,
                .status = .skipped_disabled,
            });
            continue;
        }
        if (!matchesSpec(spec, match_ctx)) {
            try entries.append(allocator, .{
                .index = idx,
                .name = name_copy,
                .argv0 = argv0_copy,
                .status = .skipped_no_match,
            });
            continue;
        }

        const trust_check = try verifyRepoHookSpecAtExecution(allocator, io, spec, input.trust_store_path);
        if (trust_check != .ok) {
            const reason = try formatRepoHookExecRefusalReason(allocator, spec.source_path orelse "(repo hook)", trust_check);
            try entries.append(allocator, .{
                .index = idx,
                .name = name_copy,
                .argv0 = argv0_copy,
                .status = .skipped_untrusted,
                .outcome = .failed,
                .reason = reason,
            });
            continue;
        }

        if (spec.isWebhook()) {
            const webhook_res = sendWebhookRequest(
                allocator,
                io,
                spec,
                payload,
                environ_map,
                &cancelled,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Cancelled => unreachable,
            };
            try entries.append(allocator, .{
                .index = idx,
                .name = name_copy,
                .argv0 = argv0_copy,
                .status = .matched,
                .http_status = webhook_res.http_status,
                .timed_out = webhook_res.timed_out,
                .elapsed_ms = webhook_res.elapsed_ms,
                .outcome = webhook_res.outcome,
                .reason = webhook_res.reason,
            });
            continue;
        }

        const timeout_ms: u64 = spec.effectiveTimeoutMs();
        const started = Io.Clock.awake.now(io);
        const effective_cwd: ?[]const u8 = if (input.cwd.len > 0) input.cwd else null;
        const maybe_res = bash_mod.runArgv(allocator, io, spec.argv, &cancelled, .{
            .workspace_path = effective_cwd,
            .environ_map = environ_map,
            .stdin_data = payload,
            .timeout_ms = timeout_ms,
            .idle_timeout_ms = 0,
            .max_capture_bytes = max_output_bytes,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const elapsed_ms = elapsedMsSince(io, started);
                const reason = try formatGateStartError(allocator, input.trigger, spec, err);
                const allowed = !input.trigger.isGate() or spec.fail_mode == .open;
                if (!allowed) overall_allowed = false;
                try entries.append(allocator, .{
                    .index = idx,
                    .name = name_copy,
                    .argv0 = argv0_copy,
                    .status = .matched,
                    .elapsed_ms = elapsed_ms,
                    .outcome = .failed,
                    .allowed = if (input.trigger.isGate()) allowed else null,
                    .reason = reason,
                });
                continue;
            },
        };
        defer maybe_res.deinit(allocator);

        const elapsed_ms = elapsedMsSince(io, started);
        const clean_stderr = try sanitizeMultiline(allocator, std.mem.trim(u8, maybe_res.stderr, " \t\r\n"), max_text_bytes);
        const stderr_opt: ?[]u8 = if (clean_stderr.len > 0) clean_stderr else blk: {
            allocator.free(clean_stderr);
            break :blk null;
        };
        errdefer if (stderr_opt) |s| allocator.free(s);

        if (input.trigger.isGate()) {
            const step = try evaluateGateProcessOutput(allocator, input.trigger, spec, maybe_res, timeout_ms);
            if (input.trigger == .before_turn_end and !step.allowed and input.continuation_count >= max_continuations) {
                if (step.reason) |r| allocator.free(r);
                const cap_reason = try std.fmt.allocPrint(
                    allocator,
                    "before_turn_end continuation cap reached ({d}/{d}); allowing turn to finish",
                    .{ input.continuation_count, max_continuations },
                );
                try entries.append(allocator, .{
                    .index = idx,
                    .name = name_copy,
                    .argv0 = argv0_copy,
                    .status = .matched,
                    .exit_code = maybe_res.exit_code,
                    .timed_out = maybe_res.timed_out,
                    .elapsed_ms = elapsed_ms,
                    .outcome = .capped,
                    .allowed = true,
                    .reason = cap_reason,
                    .additional_context = step.additional_context,
                    .stderr = stderr_opt,
                });
            } else {
                if (!step.allowed) overall_allowed = false;
                try entries.append(allocator, .{
                    .index = idx,
                    .name = name_copy,
                    .argv0 = argv0_copy,
                    .status = .matched,
                    .exit_code = maybe_res.exit_code,
                    .timed_out = maybe_res.timed_out,
                    .elapsed_ms = elapsed_ms,
                    .outcome = step.outcome,
                    .allowed = step.allowed,
                    .reason = step.reason,
                    .additional_context = step.additional_context,
                    .stderr = stderr_opt,
                });
            }
        } else {
            const outcome: event_log.HookOutcome = if (maybe_res.timed_out)
                .timed_out
            else if (maybe_res.exit_code != 0)
                .failed
            else
                .notified;
            try entries.append(allocator, .{
                .index = idx,
                .name = name_copy,
                .argv0 = argv0_copy,
                .status = .matched,
                .exit_code = maybe_res.exit_code,
                .timed_out = maybe_res.timed_out,
                .elapsed_ms = elapsed_ms,
                .outcome = outcome,
                .stderr = stderr_opt,
            });
        }
    }

    return .{
        .trigger = input.trigger,
        .allowed = overall_allowed,
        .payload_json = payload,
        .entries = try entries.toOwnedSlice(allocator),
    };
}

pub fn formatHooksTestText(allocator: Allocator, report: HookTestReport) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    w.print("Hook test for {s} ({d} configured):\n", .{ @tagName(report.trigger), report.entries.len }) catch return error.OutOfMemory;
    if (report.entries.len == 0) {
        w.writeAll("  (no hooks configured for this event)\n") catch return error.OutOfMemory;
    }
    for (report.entries) |entry| {
        const label = entry.name orelse entry.argv0;
        switch (entry.status) {
            .skipped_disabled => {
                w.print("  [{d}] {s}: skipped (disabled)\n", .{ entry.index, label }) catch return error.OutOfMemory;
            },
            .skipped_no_match => {
                w.print("  [{d}] {s}: skipped (matcher did not match)\n", .{ entry.index, label }) catch return error.OutOfMemory;
            },
            .skipped_untrusted => {
                w.print("  [{d}] {s}: refused (untrusted repo hook)\n", .{ entry.index, label }) catch return error.OutOfMemory;
                if (entry.reason) |r| {
                    w.print("      reason: {s}\n", .{r}) catch return error.OutOfMemory;
                }
            },
            .matched => {
                w.print("  [{d}] {s}: matched", .{ entry.index, label }) catch return error.OutOfMemory;
                if (entry.outcome) |oc| {
                    w.print(" -> {s}", .{@tagName(oc)}) catch return error.OutOfMemory;
                }
                if (entry.exit_code) |code| {
                    w.print(" (exit={d}, {d}ms)", .{ code, entry.elapsed_ms }) catch return error.OutOfMemory;
                } else if (entry.http_status) |status_code| {
                    w.print(" (http={d}, {d}ms)", .{ status_code, entry.elapsed_ms }) catch return error.OutOfMemory;
                } else {
                    w.print(" ({d}ms)", .{entry.elapsed_ms}) catch return error.OutOfMemory;
                }
                w.writeByte('\n') catch return error.OutOfMemory;
                if (entry.reason) |r| {
                    w.print("      reason: {s}\n", .{r}) catch return error.OutOfMemory;
                }
                if (entry.additional_context) |ctx| {
                    w.print("      additional_context: {s}\n", .{ctx}) catch return error.OutOfMemory;
                }
                if (entry.stderr) |se| {
                    w.print("      stderr: {s}\n", .{se}) catch return error.OutOfMemory;
                }
            },
        }
    }
    if (report.trigger.isGate()) {
        w.print("Overall decision: {s}\n", .{if (report.allowed) "allow" else "deny"}) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

pub fn formatHooksTestJson(allocator: Allocator, report: HookTestReport) error{OutOfMemory}![]u8 {
    const JsonEntry = struct {
        index: usize,
        name: ?[]const u8 = null,
        argv0: []const u8,
        status: []const u8,
        exit_code: ?i32 = null,
        http_status: ?u16 = null,
        timed_out: bool = false,
        elapsed_ms: u64 = 0,
        outcome: ?[]const u8 = null,
        decision: ?[]const u8 = null,
        reason: ?[]const u8 = null,
        additional_context: ?[]const u8 = null,
        stderr: ?[]const u8 = null,
    };
    const items = try allocator.alloc(JsonEntry, report.entries.len);
    defer allocator.free(items);
    for (report.entries, 0..) |e, i| {
        items[i] = .{
            .index = e.index,
            .name = e.name,
            .argv0 = e.argv0,
            .status = @tagName(e.status),
            .exit_code = e.exit_code,
            .http_status = e.http_status,
            .timed_out = e.timed_out,
            .elapsed_ms = e.elapsed_ms,
            .outcome = if (e.outcome) |o| @tagName(o) else null,
            .decision = if (e.allowed) |a| (if (a) "allow" else "deny") else null,
            .reason = e.reason,
            .additional_context = e.additional_context,
            .stderr = e.stderr,
        };
    }
    const Payload = struct {
        event: []const u8,
        allowed: bool,
        hooks: []const JsonEntry,
    };
    return std.json.Stringify.valueAlloc(allocator, Payload{
        .event = @tagName(report.trigger),
        .allowed = report.allowed,
        .hooks = items,
    }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
}

pub const HookLogEntry = struct {
    session_id: []u8,
    timestamp_ms: i64,
    seq: u64,
    trigger: event_log.HookTrigger,
    outcome: event_log.HookOutcome,
    name: ?[]u8 = null,
    argv0: []u8,
    exit_code: ?i32 = null,
    http_status: ?u16 = null,
    reason: ?[]u8 = null,
    job_id: ?[]u8 = null,
    elapsed_ms: u64,

    pub fn deinit(self: HookLogEntry, allocator: Allocator) void {
        allocator.free(self.session_id);
        if (self.name) |n| allocator.free(n);
        allocator.free(self.argv0);
        if (self.reason) |r| allocator.free(r);
        if (self.job_id) |j| allocator.free(j);
    }
};

pub fn freeHookLogEntries(allocator: Allocator, entries: []HookLogEntry) void {
    for (entries) |entry| entry.deinit(allocator);
    allocator.free(entries);
}

pub fn collectHooksLog(
    allocator: Allocator,
    io: Io,
    workspace: Io.Dir,
    session_filter: ?[]const u8,
    limit: usize,
) ![]HookLogEntry {
    const session_ids = try event_log.listSessionIds(allocator, io, workspace);
    defer event_log.freeSessionIds(allocator, session_ids);
    if (session_ids.len == 0) return allocator.alloc(HookLogEntry, 0);

    const sessions_dir = event_log.Log.openSessionsDirReadOnly(io, workspace) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc(HookLogEntry, 0),
        else => return err,
    };
    defer sessions_dir.close(io);

    const Collector = struct {
        allocator: Allocator,
        session_id: []const u8 = "",
        items: std.ArrayList(HookLogEntry) = .empty,

        fn onRecord(self: *@This(), _: event_log.Offset, rec: event_log.Record) anyerror!void {
            if (rec.event != .hook_event) return;
            const ev = rec.event.hook_event;
            const sid_copy = try self.allocator.dupe(u8, self.session_id);
            errdefer self.allocator.free(sid_copy);
            const argv0_copy = try self.allocator.dupe(u8, ev.argv0);
            errdefer self.allocator.free(argv0_copy);
            const name_copy = if (ev.name) |n| try self.allocator.dupe(u8, n) else null;
            errdefer if (name_copy) |n| self.allocator.free(n);
            const reason_copy = if (ev.reason) |r| try self.allocator.dupe(u8, r) else null;
            errdefer if (reason_copy) |r| self.allocator.free(r);
            const job_copy = if (ev.job_id) |j| try self.allocator.dupe(u8, j) else null;
            errdefer if (job_copy) |j| self.allocator.free(j);

            try self.items.append(self.allocator, .{
                .session_id = sid_copy,
                .timestamp_ms = rec.timestamp_ms,
                .seq = rec.seq,
                .trigger = ev.trigger,
                .outcome = ev.outcome,
                .name = name_copy,
                .argv0 = argv0_copy,
                .exit_code = ev.exit_code,
                .http_status = ev.http_status,
                .reason = reason_copy,
                .job_id = job_copy,
                .elapsed_ms = ev.elapsed_ms,
            });
        }
    };

    var collector: Collector = .{ .allocator = allocator };
    errdefer {
        for (collector.items.items) |entry| entry.deinit(allocator);
        collector.items.deinit(allocator);
    }

    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(allocator);
    var line_arena = std.heap.ArenaAllocator.init(allocator);
    defer line_arena.deinit();

    for (session_ids) |sid| {
        if (session_filter) |filter| {
            if (!std.mem.eql(u8, sid, filter)) continue;
        }
        collector.session_id = sid;
        event_log.Log.scanSessionFile(allocator, io, sessions_dir, sid, &read_buf, &line_arena, &collector, Collector.onRecord) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }

    std.mem.sort(HookLogEntry, collector.items.items, {}, struct {
        fn newerFirst(_: void, a: HookLogEntry, b: HookLogEntry) bool {
            if (a.timestamp_ms != b.timestamp_ms) return a.timestamp_ms > b.timestamp_ms;
            return a.seq > b.seq;
        }
    }.newerFirst);

    const effective_limit = if (limit == 0) 20 else limit;
    if (collector.items.items.len > effective_limit) {
        for (collector.items.items[effective_limit..]) |entry| entry.deinit(allocator);
        collector.items.shrinkRetainingCapacity(effective_limit);
    }

    return collector.items.toOwnedSlice(allocator);
}

pub fn formatHooksLogText(allocator: Allocator, entries: []const HookLogEntry) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    if (entries.len == 0) {
        w.writeAll("No hook events recorded in this workspace.\n") catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    w.print("Recent hook events ({d}):\n", .{entries.len}) catch return error.OutOfMemory;
    for (entries) |entry| {
        const label = entry.name orelse entry.argv0;
        w.print("  {s}  {s}  {s}  {d}ms", .{
            @tagName(entry.trigger),
            @tagName(entry.outcome),
            label,
            entry.elapsed_ms,
        }) catch return error.OutOfMemory;
        if (entry.exit_code) |code| {
            w.print("  exit={d}", .{code}) catch return error.OutOfMemory;
        }
        if (entry.http_status) |status_code| {
            w.print("  http={d}", .{status_code}) catch return error.OutOfMemory;
        }
        w.print("  session={s}", .{entry.session_id}) catch return error.OutOfMemory;
        if (entry.reason) |r| {
            w.print("  reason={s}", .{r}) catch return error.OutOfMemory;
        }
        w.writeByte('\n') catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

pub fn formatHooksLogJson(allocator: Allocator, entries: []const HookLogEntry) error{OutOfMemory}![]u8 {
    const JsonEntry = struct {
        session_id: []const u8,
        timestamp_ms: i64,
        trigger: []const u8,
        outcome: []const u8,
        name: ?[]const u8 = null,
        argv0: []const u8,
        exit_code: ?i32 = null,
        http_status: ?u16 = null,
        reason: ?[]const u8 = null,
        job_id: ?[]const u8 = null,
        elapsed_ms: u64,
    };
    const items = try allocator.alloc(JsonEntry, entries.len);
    defer allocator.free(items);
    for (entries, 0..) |e, i| {
        items[i] = .{
            .session_id = e.session_id,
            .timestamp_ms = e.timestamp_ms,
            .trigger = @tagName(e.trigger),
            .outcome = @tagName(e.outcome),
            .name = e.name,
            .argv0 = e.argv0,
            .exit_code = e.exit_code,
            .http_status = e.http_status,
            .reason = e.reason,
            .job_id = e.job_id,
            .elapsed_ms = e.elapsed_ms,
        };
    }
    return std.json.Stringify.valueAlloc(allocator, .{ .events = items }, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    });
}

fn stripNulBytes(allocator: Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len);
    for (text) |byte| {
        if (byte != 0) out.appendAssumeCapacity(byte);
    }
    return out.toOwnedSlice(allocator);
}

pub const RepoHookExecVerifyResult = enum {
    ok,
    missing_or_unreadable,
    modified,
    untrusted,
};

fn readAbsoluteFileAll(allocator: Allocator, io: Io, path: []const u8) error{OutOfMemory}!?[]u8 {
    const file = Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    const stat = file.stat(io) catch return null;
    if (stat.kind != .file) return null;

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = reader.interface.streamRemaining(&out.writer) catch return null;
    return try out.toOwnedSlice();
}

pub fn verifyRepoHookSpecAtExecution(
    allocator: Allocator,
    io: Io,
    spec: config_mod.HookSpec,
    trust_store_path: ?[]const u8,
) error{OutOfMemory}!RepoHookExecVerifyResult {
    const src_path = spec.source_path orelse return .ok;
    const pinned_digest = spec.source_sha256 orelse return .untrusted;

    const bytes = (try readAbsoluteFileAll(allocator, io, src_path)) orelse return .missing_or_unreadable;
    defer allocator.free(bytes);

    const actual_digest = config_mod.computeSha256(bytes);
    if (!config_mod.sha256EqlConstantTime(actual_digest, pinned_digest)) {
        return .modified;
    }

    if (trust_store_path) |store_path| {
        const store = try config_mod.loadHookTrustStore(allocator, io, store_path);
        defer store.deinit(allocator);
        const entry = store.find(src_path) orelse return .untrusted;
        const store_digest = config_mod.parseSha256Hex(entry.sha256[0..]) orelse return .modified;
        if (!config_mod.sha256EqlConstantTime(actual_digest, store_digest)) {
            return .modified;
        }
    }

    return .ok;
}

fn formatRepoHookExecRefusalReason(
    allocator: Allocator,
    src_path: []const u8,
    status: RepoHookExecVerifyResult,
) error{OutOfMemory}![]u8 {
    return switch (status) {
        .ok => allocator.dupe(u8, ""),
        .missing_or_unreadable => std.fmt.allocPrint(
            allocator,
            "untrusted repo hook refused: {s} (file missing or unreadable)",
            .{src_path},
        ),
        .modified => std.fmt.allocPrint(
            allocator,
            "untrusted repo hook refused: {s} (modified since trust approval; re-run simplex-agent hooks trust)",
            .{src_path},
        ),
        .untrusted => std.fmt.allocPrint(
            allocator,
            "untrusted repo hook refused: {s} (not approved in global trust store)",
            .{src_path},
        ),
    };
}

pub fn formatTrustResultText(allocator: Allocator, res: config_mod.RepoHookTrustResult) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "Trusted repo hooks file:\n  path:   {s}\n  sha256: {s}\n  hooks:  {d}\n  store:  {s}\n",
        .{ res.path, res.sha256[0..], res.hook_count, res.trust_store_path },
    );
}

pub fn formatTrustResultJson(allocator: Allocator, res: config_mod.RepoHookTrustResult) error{OutOfMemory}![]u8 {
    const Payload = struct {
        trusted: bool,
        path: []const u8,
        sha256: []const u8,
        approved_at_ms: i64,
        hook_count: usize,
        trust_store_path: []const u8,
    };
    return std.json.Stringify.valueAlloc(allocator, Payload{
        .trusted = true,
        .path = res.path,
        .sha256 = res.sha256[0..],
        .approved_at_ms = res.approved_at_ms,
        .hook_count = res.hook_count,
        .trust_store_path = res.trust_store_path,
    }, .{ .whitespace = .indent_2 });
}

pub fn formatUntrustResultText(allocator: Allocator, res: config_mod.RepoHookUntrustResult) error{OutOfMemory}![]u8 {
    if (res.removed) {
        return std.fmt.allocPrint(
            allocator,
            "Removed repo hooks trust:\n  path:  {s}\n  store: {s}\n",
            .{ res.path, res.trust_store_path },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "No trust entry found for:\n  path:  {s}\n  store: {s}\n",
        .{ res.path, res.trust_store_path },
    );
}

pub fn formatUntrustResultJson(allocator: Allocator, res: config_mod.RepoHookUntrustResult) error{OutOfMemory}![]u8 {
    const Payload = struct {
        removed: bool,
        path: []const u8,
        trust_store_path: []const u8,
    };
    return std.json.Stringify.valueAlloc(allocator, Payload{
        .removed = res.removed,
        .path = res.path,
        .trust_store_path = res.trust_store_path,
    }, .{ .whitespace = .indent_2 });
}

pub const ImportedClaudeHook = struct {
    trigger: event_log.HookTrigger,
    spec: config_mod.HookSpec,
    source_event: []const u8,
    source_matcher: ?[]const u8 = null,
    note: ?[]const u8 = null,
};

pub const SkippedClaudeHook = struct {
    source_event: []const u8,
    source_matcher: ?[]const u8 = null,
    command: ?[]const u8 = null,
    reason: []const u8,
};

pub const ClaudeImportReport = struct {
    arena: std.heap.ArenaAllocator,
    source_path: []const u8,
    target_config_path: ?[]const u8 = null,
    applied: bool = false,
    imported: []const ImportedClaudeHook = &.{},
    skipped: []const SkippedClaudeHook = &.{},
    added_count: usize = 0,
    already_present_count: usize = 0,
    skipped_capacity_count: usize = 0,

    pub fn deinit(self: *ClaudeImportReport) void {
        self.arena.deinit();
    }

    pub fn toHooksConfig(self: *const ClaudeImportReport, allocator: Allocator) error{OutOfMemory}!struct {
        arena: std.heap.ArenaAllocator,
        hooks: config_mod.HooksConfig,
    } {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var before_turn: std.ArrayList(config_mod.HookSpec) = .empty;
        var before_bash: std.ArrayList(config_mod.HookSpec) = .empty;
        var before_write: std.ArrayList(config_mod.HookSpec) = .empty;
        var before_mcp: std.ArrayList(config_mod.HookSpec) = .empty;
        var before_turn_end: std.ArrayList(config_mod.HookSpec) = .empty;
        var turn_done: std.ArrayList(config_mod.HookSpec) = .empty;
        var delegation_ready: std.ArrayList(config_mod.HookSpec) = .empty;
        var delegation_failed: std.ArrayList(config_mod.HookSpec) = .empty;
        var needs_you: std.ArrayList(config_mod.HookSpec) = .empty;

        for (self.imported) |item| {
            const list = switch (item.trigger) {
                .before_turn => &before_turn,
                .before_bash => &before_bash,
                .before_write => &before_write,
                .before_mcp => &before_mcp,
                .before_turn_end => &before_turn_end,
                .turn_done => &turn_done,
                .delegation_ready => &delegation_ready,
                .delegation_failed => &delegation_failed,
                .needs_you => &needs_you,
            };
            const argv_copy = try aa.alloc([]const u8, item.spec.argv.len);
            for (item.spec.argv, 0..) |arg, i| argv_copy[i] = try aa.dupe(u8, arg);
            try list.ensureUnusedCapacity(aa, 1);
            list.appendAssumeCapacity(.{
                .name = if (item.spec.name) |n| try aa.dupe(u8, n) else null,
                .argv = argv_copy,
                .match = try item.spec.match.cloneIntoArena(aa),
                .timeout_ms = item.spec.timeout_ms,
                .enabled = item.spec.enabled,
                .fail_mode = item.spec.fail_mode,
            });
        }

        return .{
            .arena = arena,
            .hooks = .{
                .before_turn = try before_turn.toOwnedSlice(aa),
                .before_bash = try before_bash.toOwnedSlice(aa),
                .before_write = try before_write.toOwnedSlice(aa),
                .before_mcp = try before_mcp.toOwnedSlice(aa),
                .before_turn_end = try before_turn_end.toOwnedSlice(aa),
                .turn_done = try turn_done.toOwnedSlice(aa),
                .delegation_ready = try delegation_ready.toOwnedSlice(aa),
                .delegation_failed = try delegation_failed.toOwnedSlice(aa),
                .has_delegation_failed = delegation_failed.items.len > 0,
                .needs_you = try needs_you.toOwnedSlice(aa),
            },
        };
    }
};

const TranslatedTarget = struct {
    trigger: event_log.HookTrigger,
    match: config_mod.HookMatch = .{},
    label: []const u8,
    note: ?[]const u8 = null,
};

fn hasRegexMeta(text: []const u8) bool {
    for (text) |c| {
        switch (c) {
            '^', '$', '(', ')', '[', ']', '{', '}', '+', '?', '\\', '|', '.' => return true,
            else => {},
        }
    }
    return false;
}

fn hasShellMeta(cmd: []const u8) bool {
    for (cmd) |c| {
        switch (c) {
            '|', '&', ';', '<', '>', '$', 0x60, '\n', '\r', '(', ')', '{', '}', '*', '?', '[', ']', '~', '#', '=' => return true,
            else => {},
        }
    }
    return false;
}

fn parseCommandToArgv(arena: Allocator, raw_command: []const u8) error{OutOfMemory}!?[]const []const u8 {
    const trimmed = std.mem.trim(u8, raw_command, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.mem.indexOfScalar(u8, trimmed, 0) != null) return null;

    if (!hasShellMeta(trimmed)) {
        if (try splitSimpleShellWords(arena, trimmed)) |words| {
            if (words.len > 0 and words.len <= config_mod.max_hook_argv) {
                return words;
            }
        }
    }

    const argv = try arena.alloc([]const u8, 3);
    argv[0] = try arena.dupe(u8, "/bin/sh");
    argv[1] = try arena.dupe(u8, "-c");
    argv[2] = try arena.dupe(u8, trimmed);
    return argv;
}

fn splitSimpleShellWords(arena: Allocator, input: []const u8) error{OutOfMemory}!?[]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        while (i < input.len and (input[i] == ' ' or input[i] == '\t')) : (i += 1) {}
        if (i >= input.len) break;

        var buf: std.ArrayList(u8) = .empty;
        while (i < input.len and input[i] != ' ' and input[i] != '\t') {
            const c = input[i];
            if (c == '\'' or c == '"') {
                const quote = c;
                i += 1;
                var closed = false;
                while (i < input.len) : (i += 1) {
                    if (input[i] == '\\' and quote == '"' and i + 1 < input.len) {
                        i += 1;
                        try buf.append(arena, input[i]);
                        continue;
                    }
                    if (input[i] == quote) {
                        i += 1;
                        closed = true;
                        break;
                    }
                    try buf.append(arena, input[i]);
                }
                if (!closed) return null;
            } else if (c == '\\') {
                if (i + 1 >= input.len) return null;
                i += 1;
                try buf.append(arena, input[i]);
                i += 1;
            } else {
                try buf.append(arena, c);
                i += 1;
            }
        }
        try words.ensureUnusedCapacity(arena, 1);
        words.appendAssumeCapacity(try buf.toOwnedSlice(arena));
    }
    return try words.toOwnedSlice(arena);
}

fn stripRegexAnchorsAndParens(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len > 0 and s[0] == '^') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '$') s = s[0 .. s.len - 1];
    while (s.len >= 2 and s[0] == '(' and s[s.len - 1] == ')') {
        var depth: usize = 0;
        var wraps_all = true;
        for (s, 0..) |c, idx| {
            if (c == '(') depth += 1 else if (c == ')') {
                depth -= 1;
                if (depth == 0 and idx + 1 < s.len) {
                    wraps_all = false;
                    break;
                }
            }
        }
        if (!wraps_all or depth != 0) break;
        s = std.mem.trim(u8, s[1 .. s.len - 1], " \t\r\n");
    }
    return s;
}

fn splitTopLevelAlternation(arena: Allocator, expr: []const u8) error{OutOfMemory}![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    for (expr, 0..) |c, idx| {
        if (c == '(') {
            depth += 1;
        } else if (c == ')' and depth > 0) {
            depth -= 1;
        } else if (c == '|' and depth == 0) {
            const seg = std.mem.trim(u8, expr[start..idx], " \t\r\n");
            if (seg.len > 0) try parts.append(arena, seg);
            start = idx + 1;
        }
    }
    const tail = std.mem.trim(u8, expr[start..], " \t\r\n");
    if (tail.len > 0) try parts.append(arena, tail);
    return try parts.toOwnedSlice(arena);
}

fn parseBashMatcherArg(arena: Allocator, inner_raw: []const u8) error{OutOfMemory}!config_mod.HookMatch {
    const inner = std.mem.trim(u8, inner_raw, " \t\r\n");
    if (inner.len == 0 or std.mem.eql(u8, inner, "*") or std.mem.eql(u8, inner, ".*")) return .{};

    if (std.mem.endsWith(u8, inner, ":*")) {
        const prefix_part = std.mem.trim(u8, inner[0 .. inner.len - 2], " \t\r\n");
        if (prefix_part.len > 0 and std.mem.indexOfAny(u8, prefix_part, "*?") == null) {
            var words: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, prefix_part, " \t");
            while (it.next()) |w| {
                try words.ensureUnusedCapacity(arena, 1);
                words.appendAssumeCapacity(try arena.dupe(u8, w));
            }
            if (words.items.len > 0 and words.items.len <= config_mod.max_hook_match_items) {
                return .{ .command_prefix = try words.toOwnedSlice(arena) };
            }
        }
        return .{ .command_glob = try std.fmt.allocPrint(arena, "{s}*", .{prefix_part}) };
    }

    if (std.mem.indexOfAny(u8, inner, "*?") != null) {
        return .{ .command_glob = try arena.dupe(u8, inner) };
    }

    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, inner, " \t");
    while (it.next()) |w| {
        try words.ensureUnusedCapacity(arena, 1);
        words.appendAssumeCapacity(try arena.dupe(u8, w));
    }
    if (words.items.len > 0 and words.items.len <= config_mod.max_hook_match_items) {
        return .{ .command_prefix = try words.toOwnedSlice(arena) };
    }
    return .{ .command_contains = try arena.dupe(u8, inner) };
}

fn targetAlreadyInList(list: []const TranslatedTarget, candidate: TranslatedTarget) bool {
    for (list) |item| {
        if (item.trigger != candidate.trigger) continue;
        if (item.match.command_prefix.len != candidate.match.command_prefix.len) continue;
        var same_prefix = true;
        for (item.match.command_prefix, candidate.match.command_prefix) |a, b| {
            if (!std.mem.eql(u8, a, b)) {
                same_prefix = false;
                break;
            }
        }
        if (!same_prefix) continue;
        const opt_eq = struct {
            fn f(a: ?[]const u8, b: ?[]const u8) bool {
                if (a == null and b == null) return true;
                if (a == null or b == null) return false;
                return std.mem.eql(u8, a.?, b.?);
            }
        }.f;
        if (opt_eq(item.match.command_glob, candidate.match.command_glob) and
            opt_eq(item.match.command_contains, candidate.match.command_contains) and
            opt_eq(item.match.path_glob, candidate.match.path_glob) and
            opt_eq(item.match.mcp_server, candidate.match.mcp_server) and
            opt_eq(item.match.mcp_tool, candidate.match.mcp_tool))
        {
            return true;
        }
    }
    return false;
}

fn translatePreToolUseMatcher(
    arena: Allocator,
    raw_matcher: ?[]const u8,
    targets: *std.ArrayList(TranslatedTarget),
    unsupported_tokens: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    const trimmed = std.mem.trim(u8, raw_matcher orelse "", " \t\r\n");
    if (trimmed.len == 0 or
        std.mem.eql(u8, trimmed, "*") or
        std.mem.eql(u8, trimmed, ".*") or
        std.mem.eql(u8, trimmed, ".+"))
    {
        const note = "wildcard PreToolUse matcher expanded to before_bash, before_write, and before_mcp (read-only tools have no Simplex gate)";
        try targets.append(arena, .{ .trigger = .before_bash, .label = "Bash", .note = note });
        try targets.append(arena, .{ .trigger = .before_write, .label = "Write", .note = note });
        try targets.append(arena, .{ .trigger = .before_mcp, .label = "MCP", .note = note });
        return;
    }

    const stripped = stripRegexAnchorsAndParens(trimmed);
    const tokens = try splitTopLevelAlternation(arena, stripped);
    for (tokens) |raw_tok| {
        const tok = stripRegexAnchorsAndParens(raw_tok);
        if (tok.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(tok, "Bash")) {
            const t: TranslatedTarget = .{ .trigger = .before_bash, .label = "Bash" };
            if (!targetAlreadyInList(targets.items, t)) try targets.append(arena, t);
            continue;
        }

        if (tok.len > 6 and std.ascii.eqlIgnoreCase(tok[0..5], "Bash(") and tok[tok.len - 1] == ')') {
            const inner = tok[5 .. tok.len - 1];
            const m = try parseBashMatcherArg(arena, inner);
            const t: TranslatedTarget = .{ .trigger = .before_bash, .match = m, .label = tok };
            if (!targetAlreadyInList(targets.items, t)) try targets.append(arena, t);
            continue;
        }

        if (std.ascii.eqlIgnoreCase(tok, "Write") or
            std.ascii.eqlIgnoreCase(tok, "Edit") or
            std.ascii.eqlIgnoreCase(tok, "MultiEdit") or
            std.ascii.eqlIgnoreCase(tok, "NotebookEdit"))
        {
            const t: TranslatedTarget = .{ .trigger = .before_write, .label = "Write" };
            if (!targetAlreadyInList(targets.items, t)) try targets.append(arena, t);
            continue;
        }

        const write_prefixes = [_][]const u8{ "Write(", "Edit(", "MultiEdit(", "NotebookEdit(" };
        var matched_write_arg = false;
        for (write_prefixes) |wp| {
            if (tok.len > wp.len + 1 and std.ascii.eqlIgnoreCase(tok[0..wp.len], wp) and tok[tok.len - 1] == ')') {
                const inner = std.mem.trim(u8, tok[wp.len .. tok.len - 1], " \t\r\n");
                const m: config_mod.HookMatch = if (inner.len > 0 and !std.mem.eql(u8, inner, "*") and !std.mem.eql(u8, inner, ".*"))
                    .{ .path_glob = try arena.dupe(u8, inner) }
                else
                    .{};
                const t: TranslatedTarget = .{ .trigger = .before_write, .match = m, .label = tok };
                if (!targetAlreadyInList(targets.items, t)) try targets.append(arena, t);
                matched_write_arg = true;
                break;
            }
        }
        if (matched_write_arg) continue;

        if (std.ascii.eqlIgnoreCase(tok, "MCP") or
            std.mem.eql(u8, tok, "mcp__*") or
            std.mem.eql(u8, tok, "mcp__.*") or
            std.mem.eql(u8, tok, "mcp__.+"))
        {
            const t: TranslatedTarget = .{ .trigger = .before_mcp, .label = "MCP" };
            if (!targetAlreadyInList(targets.items, t)) try targets.append(arena, t);
            continue;
        }

        if (std.mem.startsWith(u8, tok, "mcp__")) {
            const rest = tok["mcp__".len..];
            if (std.mem.indexOf(u8, rest, "__")) |sep| {
                const server = rest[0..sep];
                const tool = rest[sep + 2 ..];
                if (server.len > 0 and !hasRegexMeta(server) and !std.mem.eql(u8, server, "*")) {
                    if (tool.len == 0 or std.mem.eql(u8, tool, "*") or std.mem.eql(u8, tool, ".*") or std.mem.eql(u8, tool, ".+")) {
                        const t: TranslatedTarget = .{
                            .trigger = .before_mcp,
                            .match = .{ .mcp_server = try arena.dupe(u8, server) },
                            .label = tok,
                        };
                        if (!targetAlreadyInList(targets.items, t)) try targets.append(arena, t);
                        continue;
                    } else if (!hasRegexMeta(tool) and std.mem.indexOfScalar(u8, tool, '*') == null) {
                        const t: TranslatedTarget = .{
                            .trigger = .before_mcp,
                            .match = .{
                                .mcp_server = try arena.dupe(u8, server),
                                .mcp_tool = try arena.dupe(u8, tool),
                            },
                            .label = tok,
                        };
                        if (!targetAlreadyInList(targets.items, t)) try targets.append(arena, t);
                        continue;
                    }
                }
            } else {
                var server = rest;
                if (std.mem.endsWith(u8, server, ".*")) server = server[0 .. server.len - 2] else if (std.mem.endsWith(u8, server, "*")) server = server[0 .. server.len - 1];
                server = std.mem.trimEnd(u8, server, "_");
                if (server.len > 0 and !hasRegexMeta(server)) {
                    const t: TranslatedTarget = .{
                        .trigger = .before_mcp,
                        .match = .{ .mcp_server = try arena.dupe(u8, server) },
                        .label = tok,
                    };
                    if (!targetAlreadyInList(targets.items, t)) try targets.append(arena, t);
                    continue;
                }
            }
        }

        try unsupported_tokens.ensureUnusedCapacity(arena, 1);
        unsupported_tokens.appendAssumeCapacity(try arena.dupe(u8, tok));
    }
}

fn parseClaudeTimeoutMs(obj: std.json.ObjectMap) u32 {
    if (obj.get("timeout_ms")) |v| {
        if (v == .integer and v.integer >= 1) {
            return if (v.integer > config_mod.max_hook_timeout_ms)
                config_mod.max_hook_timeout_ms
            else
                @intCast(v.integer);
        }
    }
    if (obj.get("timeout")) |v| {
        switch (v) {
            .integer => |secs| {
                if (secs >= 1) {
                    const ms: i128 = @as(i128, secs) * 1000;
                    return if (ms > config_mod.max_hook_timeout_ms)
                        config_mod.max_hook_timeout_ms
                    else
                        @intCast(ms);
                }
            },
            .float => |secs_f| {
                if (secs_f > 0) {
                    const ms_f = secs_f * 1000.0;
                    if (ms_f >= @as(f64, @floatFromInt(config_mod.max_hook_timeout_ms))) {
                        return config_mod.max_hook_timeout_ms;
                    }
                    const ms: u32 = @intFromFloat(@max(1.0, ms_f));
                    return ms;
                }
            },
            else => {},
        }
    }
    return config_mod.default_hook_timeout_ms;
}

fn buildClaudeHookName(arena: Allocator, event_name: []const u8, label: ?[]const u8) error{OutOfMemory}![]const u8 {
    const raw = if (label) |l|
        if (l.len > 0)
            try std.fmt.allocPrint(arena, "claude:{s}:{s}", .{ event_name, l })
        else
            try std.fmt.allocPrint(arena, "claude:{s}", .{event_name})
    else
        try std.fmt.allocPrint(arena, "claude:{s}", .{event_name});

    var clean: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        if (clean.items.len >= config_mod.max_hook_name_bytes) break;
        if (c < 0x20 or c == 0x7f) {
            try clean.append(arena, '_');
        } else {
            try clean.append(arena, c);
        }
    }
    return try clean.toOwnedSlice(arena);
}

pub fn parseClaudeHooksJson(
    allocator: Allocator,
    source_path: []const u8,
    json_bytes: []const u8,
) error{ OutOfMemory, InvalidClaudeSettings }!ClaudeImportReport {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();

    const owned_source = try aa.dupe(u8, source_path);

    const parsed_value = std.json.parseFromSliceLeaky(std.json.Value, aa, json_bytes, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidClaudeSettings,
    };
    if (parsed_value != .object) return error.InvalidClaudeSettings;

    const hooks_val = parsed_value.object.get("hooks") orelse {
        return .{
            .arena = arena,
            .source_path = owned_source,
        };
    };
    if (hooks_val == .null) {
        return .{
            .arena = arena,
            .source_path = owned_source,
        };
    }
    if (hooks_val != .object) return error.InvalidClaudeSettings;

    var imported: std.ArrayList(ImportedClaudeHook) = .empty;
    var skipped: std.ArrayList(SkippedClaudeHook) = .empty;

    var ev_it = hooks_val.object.iterator();
    while (ev_it.next()) |ev_kv| {
        const event_name = try aa.dupe(u8, ev_kv.key_ptr.*);
        const event_val = ev_kv.value_ptr.*;

        if (event_val != .array) {
            try skipped.append(aa, .{
                .source_event = event_name,
                .reason = "expected array of hook rule objects",
            });
            continue;
        }

        const is_pre_tool_use = std.mem.eql(u8, event_name, "PreToolUse");
        const is_stop = std.mem.eql(u8, event_name, "Stop");
        const is_notification = std.mem.eql(u8, event_name, "Notification");

        if (!is_pre_tool_use and !is_stop and !is_notification) {
            if (event_val.array.items.len == 0) {
                try skipped.append(aa, .{
                    .source_event = event_name,
                    .reason = "unsupported Claude Code hook event (no Simplex equivalent)",
                });
                continue;
            }
            for (event_val.array.items) |rule_val| {
                const matcher_str: ?[]const u8 = if (rule_val == .object)
                    if (rule_val.object.get("matcher")) |mv|
                        if (mv == .string and mv.string.len > 0) try aa.dupe(u8, mv.string) else null
                    else
                        null
                else
                    null;

                var reported_child = false;
                if (rule_val == .object) {
                    if (rule_val.object.get("hooks")) |hv| {
                        if (hv == .array) {
                            for (hv.array.items) |hval| {
                                const cmd_str: ?[]const u8 = if (hval == .object)
                                    if (hval.object.get("command")) |cv|
                                        if (cv == .string) try aa.dupe(u8, cv.string) else null
                                    else
                                        null
                                else
                                    null;
                                try skipped.append(aa, .{
                                    .source_event = event_name,
                                    .source_matcher = matcher_str,
                                    .command = cmd_str,
                                    .reason = "unsupported Claude Code hook event (no Simplex equivalent)",
                                });
                                reported_child = true;
                            }
                        }
                    }
                }
                if (!reported_child) {
                    try skipped.append(aa, .{
                        .source_event = event_name,
                        .source_matcher = matcher_str,
                        .reason = "unsupported Claude Code hook event (no Simplex equivalent)",
                    });
                }
            }
            continue;
        }

        for (event_val.array.items) |rule_val| {
            if (rule_val != .object) {
                try skipped.append(aa, .{
                    .source_event = event_name,
                    .reason = "malformed hook rule (expected object)",
                });
                continue;
            }
            const rule_obj = rule_val.object;
            const matcher_opt: ?[]const u8 = if (rule_obj.get("matcher")) |mv| switch (mv) {
                .string => if (mv.string.len > 0) try aa.dupe(u8, mv.string) else null,
                .null => null,
                else => null,
            } else null;

            const hooks_arr_val = rule_obj.get("hooks") orelse {
                try skipped.append(aa, .{
                    .source_event = event_name,
                    .source_matcher = matcher_opt,
                    .reason = "hook rule missing \"hooks\" array",
                });
                continue;
            };
            if (hooks_arr_val != .array) {
                try skipped.append(aa, .{
                    .source_event = event_name,
                    .source_matcher = matcher_opt,
                    .reason = "hook rule \"hooks\" field is not an array",
                });
                continue;
            }

            var targets: std.ArrayList(TranslatedTarget) = .empty;
            var unsupported_tokens: std.ArrayList([]const u8) = .empty;

            if (is_pre_tool_use) {
                try translatePreToolUseMatcher(aa, matcher_opt, &targets, &unsupported_tokens);
            } else if (is_stop) {
                const note: ?[]const u8 = if (matcher_opt != null and !std.mem.eql(u8, matcher_opt.?, "*") and !std.mem.eql(u8, matcher_opt.?, ".*"))
                    "Stop matcher ignored (Simplex turn_done runs on turn completion)"
                else
                    null;
                try targets.append(aa, .{ .trigger = .turn_done, .label = "", .note = note });
            } else if (is_notification) {
                const note: ?[]const u8 = if (matcher_opt) |m|
                    if (!std.mem.eql(u8, m, "*") and !std.mem.eql(u8, m, ".*"))
                        try std.fmt.allocPrint(aa, "Notification matcher \"{s}\" generalized to Simplex needs_you", .{m})
                    else
                        null
                else
                    null;
                try targets.append(aa, .{ .trigger = .needs_you, .label = matcher_opt orelse "", .note = note });
            }

            for (hooks_arr_val.array.items) |hook_val| {
                if (hook_val != .object) {
                    try skipped.append(aa, .{
                        .source_event = event_name,
                        .source_matcher = matcher_opt,
                        .reason = "malformed hook entry (expected object)",
                    });
                    continue;
                }
                const hobj = hook_val.object;

                const cmd_raw: ?[]const u8 = if (hobj.get("command")) |cv|
                    if (cv == .string) try aa.dupe(u8, cv.string) else null
                else
                    null;

                if (hobj.get("type")) |tv| {
                    if (tv != .string or !std.mem.eql(u8, tv.string, "command")) {
                        const type_name = if (tv == .string) tv.string else "(non-string)";
                        try skipped.ensureUnusedCapacity(aa, 1);
                        skipped.appendAssumeCapacity(.{
                            .source_event = event_name,
                            .source_matcher = matcher_opt,
                            .command = cmd_raw,
                            .reason = try std.fmt.allocPrint(aa, "unsupported hook type \"{s}\" (only \"command\" hooks can be imported)", .{type_name}),
                        });
                        continue;
                    }
                }

                const cmd = cmd_raw orelse {
                    try skipped.append(aa, .{
                        .source_event = event_name,
                        .source_matcher = matcher_opt,
                        .reason = "command hook missing non-empty \"command\" string",
                    });
                    continue;
                };

                const argv = (try parseCommandToArgv(aa, cmd)) orelse {
                    try skipped.append(aa, .{
                        .source_event = event_name,
                        .source_matcher = matcher_opt,
                        .command = cmd,
                        .reason = "command string is empty or contains invalid characters",
                    });
                    continue;
                };

                const timeout_ms = parseClaudeTimeoutMs(hobj);

                for (unsupported_tokens.items) |bad_tok| {
                    try skipped.append(aa, .{
                        .source_event = event_name,
                        .source_matcher = bad_tok,
                        .command = cmd,
                        .reason = "unsupported PreToolUse matcher (Simplex gates before_bash, before_write, before_mcp)",
                    });
                }

                for (targets.items) |target| {
                    const name = try buildClaudeHookName(aa, event_name, if (target.label.len > 0) target.label else null);
                    const spec: config_mod.HookSpec = .{
                        .name = name,
                        .argv = argv,
                        .match = try target.match.cloneIntoArena(aa),
                        .timeout_ms = timeout_ms,
                        .enabled = true,
                        .fail_mode = .closed,
                    };
                    if (!spec.valid()) {
                        try skipped.append(aa, .{
                            .source_event = event_name,
                            .source_matcher = matcher_opt,
                            .command = cmd,
                            .reason = "translated hook spec failed Simplex validation",
                        });
                        continue;
                    }
                    try imported.append(aa, .{
                        .trigger = target.trigger,
                        .spec = spec,
                        .source_event = event_name,
                        .source_matcher = matcher_opt,
                        .note = target.note,
                    });
                }
            }
        }
    }

    return .{
        .arena = arena,
        .source_path = owned_source,
        .imported = try imported.toOwnedSlice(aa),
        .skipped = try skipped.toOwnedSlice(aa),
    };
}

pub fn importClaudeHooksFromFile(
    allocator: Allocator,
    io: Io,
    source_path: []const u8,
    target_config_path: ?[]const u8,
    apply: bool,
) !ClaudeImportReport {
    const file = try Io.Dir.openFileAbsolute(io, source_path, .{});
    const content = blk: {
        defer file.close(io);
        var read_buf: [4096]u8 = undefined;
        var reader = file.reader(io, &read_buf);
        var out: Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        _ = try reader.interface.streamRemaining(&out.writer);
        break :blk try out.toOwnedSlice();
    };
    defer allocator.free(content);

    var report = try parseClaudeHooksJson(allocator, source_path, content);
    errdefer report.deinit();

    if (target_config_path) |tp| {
        report.target_config_path = try report.arena.allocator().dupe(u8, tp);
    }

    if (apply) {
        const dest = target_config_path orelse return error.MissingHomeDirectory;
        var converted = try report.toHooksConfig(allocator);
        defer converted.arena.deinit();
        const merge_res = try config_mod.mergeHooksIntoConfigFile(allocator, io, dest, converted.hooks);
        report.applied = true;
        report.added_count = merge_res.added;
        report.already_present_count = merge_res.already_present;
        report.skipped_capacity_count = merge_res.skipped_capacity;
    }

    return report;
}

pub fn formatClaudeImportText(allocator: Allocator, report: ClaudeImportReport) error{OutOfMemory}![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    w.print("Claude Code hook import ({s}):\n", .{if (report.applied) "applied" else "dry-run preview"}) catch return error.OutOfMemory;
    w.print("  source: {s}\n", .{report.source_path}) catch return error.OutOfMemory;
    if (report.target_config_path) |tp| {
        w.print("  target: {s}\n", .{tp}) catch return error.OutOfMemory;
    }

    w.print("\nTranslated hooks ({d}):\n", .{report.imported.len}) catch return error.OutOfMemory;
    if (report.imported.len == 0) {
        w.writeAll("  (none)\n") catch return error.OutOfMemory;
    }
    for (report.imported, 0..) |item, idx| {
        const label = item.spec.name orelse "(unnamed)";
        w.print("  [{d}] {s} -> {s} ({s}, timeout={d}ms)\n", .{
            idx,
            item.source_event,
            @tagName(item.trigger),
            label,
            item.spec.effectiveTimeoutMs(),
        }) catch return error.OutOfMemory;
        if (!item.spec.match.isEmpty()) {
            w.writeAll("      match: ") catch return error.OutOfMemory;
            writeMatchSummary(w, item.spec.match) catch return error.OutOfMemory;
            w.writeByte('\n') catch return error.OutOfMemory;
        }
        w.writeAll("      argv: ") catch return error.OutOfMemory;
        for (item.spec.argv, 0..) |arg, aidx| {
            if (aidx > 0) w.writeByte(' ') catch return error.OutOfMemory;
            w.writeAll(arg) catch return error.OutOfMemory;
        }
        w.writeByte('\n') catch return error.OutOfMemory;
        if (item.note) |note| {
            w.print("      note: {s}\n", .{note}) catch return error.OutOfMemory;
        }
    }

    w.print("\nSkipped / unsupported entries ({d}):\n", .{report.skipped.len}) catch return error.OutOfMemory;
    if (report.skipped.len == 0) {
        w.writeAll("  (none)\n") catch return error.OutOfMemory;
    }
    for (report.skipped, 0..) |item, idx| {
        w.print("  [{d}] {s}", .{ idx, item.source_event }) catch return error.OutOfMemory;
        if (item.source_matcher) |m| {
            w.print(" (matcher=\"{s}\")", .{m}) catch return error.OutOfMemory;
        }
        w.print(": {s}\n", .{item.reason}) catch return error.OutOfMemory;
        if (item.command) |cmd| {
            w.print("      command: {s}\n", .{cmd}) catch return error.OutOfMemory;
        }
    }

    if (report.applied) {
        w.print("\nApplied to {s}: {d} added, {d} already present", .{
            report.target_config_path orelse "~/.simplex/config.json",
            report.added_count,
            report.already_present_count,
        }) catch return error.OutOfMemory;
        if (report.skipped_capacity_count > 0) {
            w.print(", {d} skipped (per-event cap reached)", .{report.skipped_capacity_count}) catch return error.OutOfMemory;
        }
        w.writeByte('\n') catch return error.OutOfMemory;
    } else {
        w.print("\nDry run only; no files modified. Re-run with --apply to write to {s}.\n", .{
            report.target_config_path orelse "~/.simplex/config.json",
        }) catch return error.OutOfMemory;
    }

    return out.toOwnedSlice();
}

pub fn formatClaudeImportJson(allocator: Allocator, report: ClaudeImportReport) error{OutOfMemory}![]u8 {
    const JsonImported = struct {
        trigger: []const u8,
        source_event: []const u8,
        source_matcher: ?[]const u8 = null,
        name: ?[]const u8 = null,
        argv: []const []const u8,
        match: config_mod.HookMatch,
        timeout_ms: u32,
        note: ?[]const u8 = null,
    };
    const JsonSkipped = struct {
        source_event: []const u8,
        source_matcher: ?[]const u8 = null,
        command: ?[]const u8 = null,
        reason: []const u8,
    };
    const imp_items = try allocator.alloc(JsonImported, report.imported.len);
    defer allocator.free(imp_items);
    for (report.imported, 0..) |item, i| {
        imp_items[i] = .{
            .trigger = @tagName(item.trigger),
            .source_event = item.source_event,
            .source_matcher = item.source_matcher,
            .name = item.spec.name,
            .argv = item.spec.argv,
            .match = item.spec.match,
            .timeout_ms = item.spec.effectiveTimeoutMs(),
            .note = item.note,
        };
    }
    const skip_items = try allocator.alloc(JsonSkipped, report.skipped.len);
    defer allocator.free(skip_items);
    for (report.skipped, 0..) |item, i| {
        skip_items[i] = .{
            .source_event = item.source_event,
            .source_matcher = item.source_matcher,
            .command = item.command,
            .reason = item.reason,
        };
    }
    const Payload = struct {
        source_path: []const u8,
        target_config_path: ?[]const u8 = null,
        applied: bool,
        imported: []const JsonImported,
        skipped: []const JsonSkipped,
        added_count: usize,
        already_present_count: usize,
        skipped_capacity_count: usize,
    };
    return std.json.Stringify.valueAlloc(allocator, Payload{
        .source_path = report.source_path,
        .target_config_path = report.target_config_path,
        .applied = report.applied,
        .imported = imp_items,
        .skipped = skip_items,
        .added_count = report.added_count,
        .already_present_count = report.already_present_count,
        .skipped_capacity_count = report.skipped_capacity_count,
    }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
}

pub fn sanitizeMultiline(allocator: Allocator, raw: []const u8, max_bytes: usize) error{OutOfMemory}![]u8 {
    return sanitizeText(allocator, raw, max_bytes, true);
}

pub fn sanitizeSingleLine(allocator: Allocator, raw: []const u8, max_bytes: usize) error{OutOfMemory}![]u8 {
    return sanitizeText(allocator, raw, max_bytes, false);
}

fn sanitizeText(allocator: Allocator, raw: []const u8, max_bytes: usize, preserve_newlines: bool) error{OutOfMemory}![]u8 {
    if (raw.len == 0 or max_bytes == 0) return allocator.dupe(u8, "");
    const valid_utf8 = try event_log.sanitizeUtf8Alloc(allocator, raw);
    defer allocator.free(valid_utf8);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, @min(valid_utf8.len, max_bytes));

    var i: usize = 0;
    while (i < valid_utf8.len) {
        const b = valid_utf8[i];
        if (b == 0x1b) {
            i = skipEscapeSequence(valid_utf8, i);
            continue;
        }
        if (b < 0x20 or b == 0x7f) {
            if (preserve_newlines) {
                if (b == '\n' or b == '\t') {
                    try out.append(allocator, b);
                }
            } else if (b == '\n' or b == '\r' or b == '\t') {
                if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                    try out.append(allocator, ' ');
                }
            }
            i += 1;
            continue;
        }
        try out.append(allocator, b);
        i += 1;
    }

    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    const bounded = instructions.truncateUtf8(trimmed, max_bytes);
    return allocator.dupe(u8, bounded);
}

fn skipEscapeSequence(bytes: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= bytes.len) return i;
    if (bytes[i] == '[') {
        i += 1;
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] >= 0x40 and bytes[i] <= 0x7e) return i + 1;
        }
        return bytes.len;
    }
    if (bytes[i] == ']') {
        i += 1;
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == 0x07) return i + 1;
            if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\') return i + 2;
        }
        return bytes.len;
    }
    return i + 1;
}

fn writeExecutableScript(allocator: Allocator, io: Io, dir: Io.Dir, name: []const u8, body: []const u8) ![]u8 {
    try dir.writeFile(io, .{ .sub_path = name, .data = body });
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    try file.setPermissions(io, .fromMode(0o755));
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try dir.realPath(io, &dir_buf)];
    return std.fs.path.join(allocator, &.{ dir_path, name });
}

test "before_bash hook denies blocked commands, allows safe commands, executes literal argv without shell interpolation, and enforces fail-closed and fail-open modes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    const policy_script = try writeExecutableScript(allocator, io, tmp.dir, "policy.sh",
        \\#!/bin/sh
        \\input=$(cat)
        \\case "$input" in
        \\  *"rm -rf"*)
        \\    printf '{"decision":"deny","reason":"blocked destructive command"}\n'
        \\    ;;
        \\  *)
        \\    printf '{"decision":"allow","reason":"safe"}\n'
        \\    ;;
        \\esac
        \\
    );
    defer allocator.free(policy_script);

    const literal_marker = try std.fs.path.join(allocator, &.{ tmp_path, "interpolated.txt" });
    defer allocator.free(literal_marker);
    const meta_arg = try std.fmt.allocPrint(allocator, "$(touch {s})", .{literal_marker});
    defer allocator.free(meta_arg);

    const fail_script = try writeExecutableScript(allocator, io, tmp.dir, "fail.sh",
        \\#!/bin/sh
        \\echo "policy crash" >&2
        \\exit 7
        \\
    );
    defer allocator.free(fail_script);

    const slow_script = try writeExecutableScript(allocator, io, tmp.dir, "slow.sh",
        \\#!/bin/sh
        \\sleep 5
        \\printf '{"decision":"allow"}\n'
        \\
    );
    defer allocator.free(slow_script);

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "stub" });
    defer journal.close();

    var cancelled = std.atomic.Value(bool).init(false);

    {
        const argv = [_][]const u8{ policy_script, meta_arg };
        const hooks_cfg: config_mod.HooksConfig = .{
            .before_bash = &.{.{ .argv = &argv, .timeout_ms = 5000 }},
        };
        var runner = try Runner.init(allocator, io, hooks_cfg, .{ .default_cwd = tmp_path, .journal = &journal });
        defer runner.deinit();

        const denied = try runner.checkBeforeBash(allocator, .{
            .command = "rm -rf /tmp/something",
            .cwd = tmp_path,
            .journal = &journal,
        }, &cancelled);
        defer denied.deinit(allocator);
        try std.testing.expect(!denied.allowed);
        try std.testing.expectEqualStrings("blocked destructive command", denied.reason.?);

        const allowed = try runner.checkBeforeBash(allocator, .{
            .command = "echo hello",
            .cwd = tmp_path,
            .journal = &journal,
        }, &cancelled);
        defer allowed.deinit(allocator);
        try std.testing.expect(allowed.allowed);

        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "interpolated.txt", .{}));
    }

    {
        const argv = [_][]const u8{fail_script};
        var closed_runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{ .argv = &argv, .timeout_ms = 5000, .fail_mode = .closed }},
        }, .{ .default_cwd = tmp_path, .journal = &journal });
        defer closed_runner.deinit();

        const closed_res = try closed_runner.checkBeforeBash(allocator, .{
            .command = "echo hi",
            .cwd = tmp_path,
            .journal = &journal,
        }, &cancelled);
        defer closed_res.deinit(allocator);
        try std.testing.expect(!closed_res.allowed);
        try std.testing.expect(std.mem.indexOf(u8, closed_res.reason.?, "status 7") != null);

        var open_runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{ .argv = &argv, .timeout_ms = 5000, .fail_mode = .open }},
        }, .{ .default_cwd = tmp_path, .journal = &journal });
        defer open_runner.deinit();

        const open_res = try open_runner.checkBeforeBash(allocator, .{
            .command = "echo hi",
            .cwd = tmp_path,
            .journal = &journal,
        }, &cancelled);
        defer open_res.deinit(allocator);
        try std.testing.expect(open_res.allowed);
    }

    {
        const argv = [_][]const u8{slow_script};
        var timeout_runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{ .argv = &argv, .timeout_ms = 120, .fail_mode = .closed }},
        }, .{ .default_cwd = tmp_path, .journal = &journal });
        defer timeout_runner.deinit();

        const started = Io.Clock.awake.now(io);
        const timed = try timeout_runner.checkBeforeBash(allocator, .{
            .command = "echo hi",
            .cwd = tmp_path,
            .journal = &journal,
        }, &cancelled);
        defer timed.deinit(allocator);
        const elapsed = elapsedMsSince(io, started);
        try std.testing.expect(!timed.allowed);
        try std.testing.expect(std.mem.indexOf(u8, timed.reason.?, "timed out") != null);
        try std.testing.expect(elapsed < 2500);
    }

    var reopened = try event_log.Log.openReadOnly(allocator, io, tmp.dir, journal.currentSessionId());
    defer reopened.close();
    var saw_denied: usize = 0;
    var saw_allowed: usize = 0;
    var saw_failed: usize = 0;
    var saw_timed_out: usize = 0;
    for (reopened.entries.items) |entry| {
        if (entry.kind != .hook_event) continue;
        const parsed = try reopened.read(allocator, entry.offset);
        defer parsed.deinit();
        switch (parsed.value.event.hook_event.outcome) {
            .denied => saw_denied += 1,
            .allowed => saw_allowed += 1,
            .failed => saw_failed += 1,
            .timed_out => saw_timed_out += 1,
            .notified, .capped => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), saw_denied);
    try std.testing.expectEqual(@as(usize, 1), saw_allowed);
    try std.testing.expectEqual(@as(usize, 2), saw_failed);
    try std.testing.expectEqual(@as(usize, 1), saw_timed_out);
}

test "async notification hooks deliver sanitized JSON for turn_done, delegation_ready, delegation_failed, and needs_you off the caller thread and enforce timeouts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    const PosixFifo = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    const release_fifo_path = try std.fs.path.joinZ(allocator, &.{ tmp_path, "release.fifo" });
    defer allocator.free(release_fifo_path);
    try std.testing.expectEqual(@as(c_int, 0), PosixFifo.mkfifo(release_fifo_path.ptr, 0o600));

    const release_fifo = try tmp.dir.openFile(io, "release.fifo", .{ .mode = .read_write });
    defer release_fifo.close(io);

    const gated_capture_script = try writeExecutableScript(allocator, io, tmp.dir, "gated_capture.sh",
        \\#!/bin/sh
        \\out="$1"
        \\started="$2"
        \\fifo="$3"
        \\cat > "$out"
        \\: > "$started"
        \\read _ < "$fifo" || true
        \\
    );
    defer allocator.free(gated_capture_script);

    const capture_script = try writeExecutableScript(allocator, io, tmp.dir, "capture.sh",
        \\#!/bin/sh
        \\out="$1"
        \\cat > "$out"
        \\
    );
    defer allocator.free(capture_script);

    const hang_script = try writeExecutableScript(allocator, io, tmp.dir, "hang.sh",
        \\#!/bin/sh
        \\cat >/dev/null
        \\sleep 5
        \\
    );
    defer allocator.free(hang_script);

    const turn_out = try std.fs.path.join(allocator, &.{ tmp_path, "turn_done.json" });
    defer allocator.free(turn_out);
    const turn_started = try std.fs.path.join(allocator, &.{ tmp_path, "turn_started" });
    defer allocator.free(turn_started);
    const ready_out = try std.fs.path.join(allocator, &.{ tmp_path, "delegation_ready.json" });
    defer allocator.free(ready_out);
    const failed_out = try std.fs.path.join(allocator, &.{ tmp_path, "delegation_failed.json" });
    defer allocator.free(failed_out);
    const needs_out = try std.fs.path.join(allocator, &.{ tmp_path, "needs_you.json" });
    defer allocator.free(needs_out);

    const turn_argv = [_][]const u8{ gated_capture_script, turn_out, turn_started, release_fifo_path };
    const ready_argv = [_][]const u8{ capture_script, ready_out };
    const failed_argv = [_][]const u8{ capture_script, failed_out };
    const needs_argv = [_][]const u8{ capture_script, needs_out };
    const hang_argv = [_][]const u8{hang_script};

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "stub" });
    defer journal.close();

    var runner = try Runner.init(allocator, io, .{
        .turn_done = &.{
            .{ .argv = &turn_argv, .timeout_ms = 10_000 },
            .{ .argv = &hang_argv, .timeout_ms = 120 },
        },
        .delegation_ready = &.{.{ .argv = &ready_argv, .timeout_ms = 10_000 }},
        .delegation_failed = &.{.{ .argv = &failed_argv, .timeout_ms = 10_000 }},
        .has_delegation_failed = true,
        .needs_you = &.{.{ .argv = &needs_argv, .timeout_ms = 10_000 }},
    }, .{ .default_cwd = tmp_path, .journal = &journal });
    defer runner.deinit();

    var release_sent = false;
    defer if (!release_sent) release_fifo.writeStreamingAll(io, "go\n") catch {};

    runner.notifyTurnDone(.{
        .status = .completed,
        .summary = "\x1b[31mBuild green\x1b[0m\nAll checks passed",
        .elapsed_ms = 420,
        .model_calls = 2,
        .provider = "openai",
        .model = "gpt-5",
        .usage = .{ .prompt_tokens = 100, .completion_tokens = 25 },
    });
    runner.notifyDelegationReady(.{
        .job_id = "dlg_10",
        .title = "\x1b[1mAudit\x1b[0m",
        .summary = "Found 0 issues",
        .recipient = "main_thread",
    });
    runner.notifyDelegationFailed(.{
        .job_id = "dlg_11",
        .title = "Deploy",
        .summary = "Container exited 1",
        .recipient = "main_thread",
    });
    runner.notifyNeedsYou(.{
        .job_id = "dlg_12",
        .title = "Release \x1b[33mGate\x1b[0m",
        .prompt = "Proceed with \x1b[31mproduction\x1b[0m deploy?",
        .choices = &.{ "Approve", "Abort" },
    });

    const wait_started = Io.Clock.awake.now(io);
    var child_running = false;
    while (elapsedMsSince(io, wait_started) < 10_000) {
        if (tmp.dir.access(io, "turn_started", .{})) |_| {
            child_running = true;
            break;
        } else |_| {
            io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }
    try std.testing.expect(child_running);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "delegation_ready.json", .{}));

    try release_fifo.writeStreamingAll(io, "go\n");
    release_sent = true;

    try std.testing.expect(runner.waitForIdle(10_000));

    const turn_bytes = try tmp.dir.readFileAlloc(io, "turn_done.json", allocator, .limited(64 * 1024));
    defer allocator.free(turn_bytes);
    const turn_json = try std.json.parseFromSlice(std.json.Value, allocator, turn_bytes, .{});
    defer turn_json.deinit();
    try std.testing.expectEqualStrings("turn_done", turn_json.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("completed", turn_json.value.object.get("status").?.string);
    try std.testing.expectEqualStrings("Build green\nAll checks passed", turn_json.value.object.get("summary").?.string);
    try std.testing.expectEqual(@as(i64, 100), turn_json.value.object.get("usage").?.object.get("prompt_tokens").?.integer);

    const ready_bytes = try tmp.dir.readFileAlloc(io, "delegation_ready.json", allocator, .limited(64 * 1024));
    defer allocator.free(ready_bytes);
    const ready_json = try std.json.parseFromSlice(std.json.Value, allocator, ready_bytes, .{});
    defer ready_json.deinit();
    try std.testing.expectEqualStrings("delegation_ready", ready_json.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("ready", ready_json.value.object.get("status").?.string);
    try std.testing.expectEqualStrings("dlg_10", ready_json.value.object.get("job_id").?.string);
    try std.testing.expectEqualStrings("Audit", ready_json.value.object.get("title").?.string);

    const failed_bytes = try tmp.dir.readFileAlloc(io, "delegation_failed.json", allocator, .limited(64 * 1024));
    defer allocator.free(failed_bytes);
    const failed_json = try std.json.parseFromSlice(std.json.Value, allocator, failed_bytes, .{});
    defer failed_json.deinit();
    try std.testing.expectEqualStrings("delegation_failed", failed_json.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("failed", failed_json.value.object.get("status").?.string);
    try std.testing.expectEqualStrings("dlg_11", failed_json.value.object.get("job_id").?.string);

    const needs_bytes = try tmp.dir.readFileAlloc(io, "needs_you.json", allocator, .limited(64 * 1024));
    defer allocator.free(needs_bytes);
    const needs_json = try std.json.parseFromSlice(std.json.Value, allocator, needs_bytes, .{});
    defer needs_json.deinit();
    try std.testing.expectEqualStrings("needs_you", needs_json.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("dlg_12", needs_json.value.object.get("job_id").?.string);
    try std.testing.expectEqualStrings("Release Gate", needs_json.value.object.get("title").?.string);
    try std.testing.expectEqualStrings("Proceed with production deploy?", needs_json.value.object.get("prompt").?.string);
    const choices = needs_json.value.object.get("choices").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), choices.len);
    try std.testing.expectEqualStrings("Approve", choices[0].string);
    try std.testing.expectEqualStrings("Abort", choices[1].string);

    var reopened = try event_log.Log.openReadOnly(allocator, io, tmp.dir, journal.currentSessionId());
    defer reopened.close();
    var notified_count: usize = 0;
    var timed_out_count: usize = 0;
    for (reopened.entries.items) |entry| {
        if (entry.kind != .hook_event) continue;
        const parsed = try reopened.read(allocator, entry.offset);
        defer parsed.deinit();
        switch (parsed.value.event.hook_event.outcome) {
            .notified => notified_count += 1,
            .timed_out => timed_out_count += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 4), notified_count);
    try std.testing.expectEqual(@as(usize, 1), timed_out_count);
}

test "delegation_failed falls back to delegation_ready hooks when delegation_failed key is not separately configured" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    const capture_script = try writeExecutableScript(allocator, io, tmp.dir, "capture_fallback.sh",
        \\#!/bin/sh
        \\cat > "$1"
        \\
    );
    defer allocator.free(capture_script);

    const out_path = try std.fs.path.join(allocator, &.{ tmp_path, "fallback_failed.json" });
    defer allocator.free(out_path);
    const argv = [_][]const u8{ capture_script, out_path };

    var runner = try Runner.init(allocator, io, .{
        .delegation_ready = &.{.{ .argv = &argv, .timeout_ms = 5000 }},
    }, .{ .default_cwd = tmp_path });
    defer runner.deinit();

    runner.notifyDelegationFailed(.{
        .job_id = "dlg_99",
        .title = "Nightly check",
        .summary = "Timed out",
        .recipient = "main_thread",
    });
    try std.testing.expect(runner.waitForIdle(5000));

    const bytes = try tmp.dir.readFileAlloc(io, "fallback_failed.json", allocator, .limited(64 * 1024));
    defer allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("delegation_failed", parsed.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("failed", parsed.value.object.get("status").?.string);
    try std.testing.expectEqualStrings("dlg_99", parsed.value.object.get("job_id").?.string);
}

test "zero-fork match predicates skip non-matching hooks without executing script and fire on matching command, path, mcp, cwd, and status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    const touch_and_deny = try writeExecutableScript(allocator, io, tmp.dir, "touch_deny.sh",
        \\#!/bin/sh
        \\touch "$1"
        \\echo "matched policy denial" >&2
        \\exit 2
        \\
    );
    defer allocator.free(touch_and_deny);

    const marker_path = try std.fs.path.join(allocator, &.{ tmp_path, "forked.marker" });
    defer allocator.free(marker_path);
    const argv = [_][]const u8{ touch_and_deny, marker_path };

    var cancelled = std.atomic.Value(bool).init(false);

    {
        const prefix = [_][]const u8{ "git", "push" };
        var runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{
                .name = "guard-push",
                .argv = &argv,
                .match = .{
                    .cwd_prefix = tmp_path,
                    .command_prefix = &prefix,
                },
            }},
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        const skip_cmd = try runner.checkBeforeBash(allocator, .{
            .command = "echo 'git push' && git status",
            .cwd = tmp_path,
        }, &cancelled);
        defer skip_cmd.deinit(allocator);
        try std.testing.expect(skip_cmd.allowed);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "forked.marker", .{}));

        const sibling_cwd = try std.fmt.allocPrint(allocator, "{s}-evil", .{tmp_path});
        defer allocator.free(sibling_cwd);
        const skip_cwd = try runner.checkBeforeBash(allocator, .{
            .command = "git push origin main",
            .cwd = sibling_cwd,
        }, &cancelled);
        defer skip_cwd.deinit(allocator);
        try std.testing.expect(skip_cwd.allowed);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "forked.marker", .{}));

        const hit_chain = try runner.checkBeforeBash(allocator, .{
            .command = "echo ok && GIT_SSH=custom git push origin main",
            .cwd = tmp_path,
        }, &cancelled);
        defer hit_chain.deinit(allocator);
        try std.testing.expect(!hit_chain.allowed);
        try std.testing.expectEqualStrings("matched policy denial", hit_chain.reason.?);
        try tmp.dir.access(io, "forked.marker", .{});
        try tmp.dir.deleteFile(io, "forked.marker");

        const direct_argv = [_][]const u8{ "git", "push", "--force" };
        const hit_argv = try runner.checkBeforeBash(allocator, .{
            .command = "git push --force",
            .argv = &direct_argv,
            .cwd = tmp_path,
        }, &cancelled);
        defer hit_argv.deinit(allocator);
        try std.testing.expect(!hit_argv.allowed);
        try tmp.dir.deleteFile(io, "forked.marker");
    }

    {
        var runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{
                .name = "guard-force",
                .argv = &argv,
                .match = .{
                    .command_glob = "*git push*--force*",
                    .command_contains = "--force",
                },
            }},
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        const skip = try runner.checkBeforeBash(allocator, .{ .command = "git push origin main", .cwd = tmp_path }, &cancelled);
        defer skip.deinit(allocator);
        try std.testing.expect(skip.allowed);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "forked.marker", .{}));

        const hit = try runner.checkBeforeBash(allocator, .{ .command = "git push origin main --force", .cwd = tmp_path }, &cancelled);
        defer hit.deinit(allocator);
        try std.testing.expect(!hit.allowed);
        try tmp.dir.deleteFile(io, "forked.marker");
    }

    {
        var runner = try Runner.init(allocator, io, .{
            .before_write = &.{
                .{
                    .name = "protect-env",
                    .argv = &argv,
                    .match = .{ .path_glob = "**/.env*" },
                },
                .{
                    .name = "protect-workflows",
                    .argv = &argv,
                    .match = .{ .path_glob = ".github/workflows/**" },
                },
            },
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        const skip = try runner.checkBeforeWrite(allocator, .{
            .path = "src/main.zig",
            .resolved_path = "/tmp/ws/src/main.zig",
            .content = "const x = 1;",
            .cwd = tmp_path,
        }, &cancelled);
        defer skip.deinit(allocator);
        try std.testing.expect(skip.allowed);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "forked.marker", .{}));

        const hit_root_env = try runner.checkBeforeWrite(allocator, .{
            .path = ".env",
            .resolved_path = "/tmp/ws/.env",
            .content = "KEY=1",
            .cwd = tmp_path,
        }, &cancelled);
        defer hit_root_env.deinit(allocator);
        try std.testing.expect(!hit_root_env.allowed);
        try tmp.dir.deleteFile(io, "forked.marker");

        const hit_nested_env = try runner.checkBeforeWrite(allocator, .{
            .path = "services/api/.env.local",
            .resolved_path = "/tmp/ws/services/api/.env.local",
            .content = "KEY=1",
            .cwd = tmp_path,
        }, &cancelled);
        defer hit_nested_env.deinit(allocator);
        try std.testing.expect(!hit_nested_env.allowed);
        try tmp.dir.deleteFile(io, "forked.marker");

        const hit_wf = try runner.checkBeforeWrite(allocator, .{
            .path = ".github/workflows/ci.yml",
            .resolved_path = "/tmp/ws/.github/workflows/ci.yml",
            .content = "name: CI",
            .cwd = tmp_path,
        }, &cancelled);
        defer hit_wf.deinit(allocator);
        try std.testing.expect(!hit_wf.allowed);
        try tmp.dir.deleteFile(io, "forked.marker");
    }

    {
        var runner = try Runner.init(allocator, io, .{
            .before_mcp = &.{.{
                .name = "gate-prod-mcp",
                .argv = &argv,
                .match = .{ .mcp_server = "prod-*", .mcp_tool = "delete_*" },
            }},
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        const skip_srv = try runner.checkBeforeMcp(allocator, .{
            .server = "staging-db",
            .tool = "delete_row",
            .cwd = tmp_path,
        }, &cancelled);
        defer skip_srv.deinit(allocator);
        try std.testing.expect(skip_srv.allowed);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "forked.marker", .{}));

        const skip_tool = try runner.checkBeforeMcp(allocator, .{
            .server = "prod-db",
            .tool = "read_row",
            .cwd = tmp_path,
        }, &cancelled);
        defer skip_tool.deinit(allocator);
        try std.testing.expect(skip_tool.allowed);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "forked.marker", .{}));

        const hit = try runner.checkBeforeMcp(allocator, .{
            .server = "prod-db",
            .tool = "delete_row",
            .cwd = tmp_path,
        }, &cancelled);
        defer hit.deinit(allocator);
        try std.testing.expect(!hit.allowed);
        try tmp.dir.deleteFile(io, "forked.marker");
    }

    {
        const wanted_status = [_][]const u8{"failed"};
        var runner = try Runner.init(allocator, io, .{
            .turn_done = &.{.{
                .name = "on-failure",
                .argv = &argv,
                .match = .{ .status = &wanted_status },
            }},
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        runner.notifyTurnDone(.{ .status = .completed, .summary = "all good" });
        try std.testing.expect(runner.waitForIdle(2000));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "forked.marker", .{}));

        runner.notifyTurnDone(.{ .status = .failed, .summary = "boom" });
        try std.testing.expect(runner.waitForIdle(5000));
        try tmp.dir.access(io, "forked.marker", .{});
    }
}

test "gate protocol v1.1 supports empty exit-0 allow, exit-2 stderr/stdout denial, default-allow additional_context, and >4KiB blob spill" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    const empty_ok = try writeExecutableScript(allocator, io, tmp.dir, "empty_ok.sh",
        \\#!/bin/sh
        \\printf '   \n'
        \\exit 0
        \\
    );
    defer allocator.free(empty_ok);

    const exit2_stderr = try writeExecutableScript(allocator, io, tmp.dir, "exit2_stderr.sh",
        \\#!/bin/sh
        \\printf '\033[31mpolicy blocked via stderr\033[0m\n' >&2
        \\exit 2
        \\
    );
    defer allocator.free(exit2_stderr);

    const exit2_stdout = try writeExecutableScript(allocator, io, tmp.dir, "exit2_stdout.sh",
        \\#!/bin/sh
        \\printf '{"reason":"preferred stdout reason"}\n'
        \\printf 'fallback stderr\n' >&2
        \\exit 2
        \\
    );
    defer allocator.free(exit2_stdout);

    const ctx_script = try writeExecutableScript(allocator, io, tmp.dir, "ctx.sh",
        \\#!/bin/sh
        \\printf '{"additional_context":"Use staging credentials only."}\n'
        \\
    );
    defer allocator.free(ctx_script);

    const big_ctx_script = try writeExecutableScript(allocator, io, tmp.dir, "big_ctx.sh",
        \\#!/bin/sh
        \\python3 -c 'import json; print(json.dumps({"additional_context": "HEAD-" + ("x" * 6000) + "-TAIL"}))'
        \\
    );
    defer allocator.free(big_ctx_script);

    var cancelled = std.atomic.Value(bool).init(false);

    {
        const argv = [_][]const u8{empty_ok};
        var runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{ .name = "empty-allow", .argv = &argv }},
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        const res = try runner.checkBeforeBash(allocator, .{ .command = "echo ok", .cwd = tmp_path }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(res.allowed);
    }

    {
        const argv = [_][]const u8{exit2_stderr};
        var runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{ .name = "deny-exit2", .argv = &argv, .fail_mode = .open }},
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        const res = try runner.checkBeforeBash(allocator, .{ .command = "echo bad", .cwd = tmp_path }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(!res.allowed);
        try std.testing.expectEqualStrings("policy blocked via stderr", res.reason.?);
        try std.testing.expectEqualStrings("deny-exit2", res.hook_name.?);
    }

    {
        const argv = [_][]const u8{exit2_stdout};
        var runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{ .argv = &argv }},
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        const res = try runner.checkBeforeBash(allocator, .{ .command = "echo bad", .cwd = tmp_path }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(!res.allowed);
        try std.testing.expectEqualStrings("preferred stdout reason", res.reason.?);
    }

    {
        const argv = [_][]const u8{ctx_script};
        var runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{ .name = "inject-ctx", .argv = &argv }},
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        const res = try runner.checkBeforeBash(allocator, .{ .command = "echo hi", .cwd = tmp_path }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(res.allowed);
        try std.testing.expectEqualStrings("Use staging credentials only.", res.additional_context.?);
        try std.testing.expect(!res.additional_context_truncated);
    }

    {
        const argv = [_][]const u8{big_ctx_script};
        var runner = try Runner.init(allocator, io, .{
            .before_bash = &.{.{ .name = "big-ctx", .argv = &argv }},
        }, .{ .default_cwd = tmp_path });
        defer runner.deinit();

        const res = try runner.checkBeforeBash(allocator, .{
            .command = "echo hi",
            .cwd = tmp_path,
            .blob_workspace = tmp.dir,
        }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(res.allowed);
        try std.testing.expect(res.additional_context_truncated);
        try std.testing.expect(res.additional_context.?.len <= max_additional_context_bytes);
        try std.testing.expect(std.mem.startsWith(u8, res.additional_context.?, "HEAD-"));
        try std.testing.expect(std.mem.endsWith(u8, res.additional_context.?, "-TAIL"));
        try std.testing.expect(res.additional_context_blob != null);

        const blob_data = try event_log.readBlob(allocator, io, tmp.dir, res.additional_context_blob.?, null);
        defer allocator.free(blob_data);
        try std.testing.expect(blob_data.len > 6000);
        try std.testing.expect(std.mem.startsWith(u8, blob_data, "HEAD-"));
        try std.testing.expect(std.mem.endsWith(u8, blob_data, "-TAIL"));
    }
}

test "before_turn hook injects additional_context with >4KiB blob spill, honors cwd_prefix matcher, and can block turns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const capture_path = try std.fs.path.join(allocator, &.{ root_path, "before_turn_payload.json" });
    defer allocator.free(capture_path);

    const enrich_script = try writeExecutableScript(
        allocator,
        io,
        tmp.dir,
        "enrich_turn.sh",
        \\#!/bin/sh
        \\cat > "$1"
        \\printf '{"additional_context":"Active branch: main"}\n'
        \\
        ,
    );
    defer allocator.free(enrich_script);

    const big_script = try writeExecutableScript(
        allocator,
        io,
        tmp.dir,
        "big_turn_ctx.sh",
        \\#!/bin/sh
        \\cat >/dev/null
        \\python3 -c 'import json; print(json.dumps({"additional_context": "START-" + ("z" * 6000) + "-END"}))'
        \\
        ,
    );
    defer allocator.free(big_script);

    const block_script = try writeExecutableScript(
        allocator,
        io,
        tmp.dir,
        "block_turn.sh",
        \\#!/bin/sh
        \\cat >/dev/null
        \\printf '{"decision":"deny","reason":"maintenance window active"}\n'
        \\
        ,
    );
    defer allocator.free(block_script);

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "test-model" });
    defer journal.close();
    const req_off = try journal.append(.{ .user_request = .{ .text = "deploy release" } });

    var cancelled = std.atomic.Value(bool).init(false);
    {
        const enrich_argv = [_][]const u8{ enrich_script, capture_path };
        var runner = try Runner.init(allocator, io, .{
            .before_turn = &.{.{
                .name = "prod-enrich",
                .argv = &enrich_argv,
                .match = .{ .cwd_prefix = "/nonexistent/other/workspace" },
                .timeout_ms = 5000,
            }},
        }, .{ .default_cwd = root_path, .journal = &journal });
        defer runner.deinit();

        const res = try runner.checkBeforeTurn(allocator, .{
            .prompt = "deploy release",
            .cwd = root_path,
            .provider = "stub",
            .model = "test-model",
            .message_count = 1,
            .request_offset = req_off,
            .journal = &journal,
        }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(res.allowed);
        try std.testing.expect(res.additional_context == null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "before_turn_payload.json", .{}));
    }
    {
        const enrich_argv = [_][]const u8{ enrich_script, capture_path };
        var runner = try Runner.init(allocator, io, .{
            .before_turn = &.{.{
                .name = "repo-enrich",
                .argv = &enrich_argv,
                .match = .{ .cwd_prefix = root_path },
                .timeout_ms = 5000,
            }},
        }, .{ .default_cwd = root_path, .journal = &journal });
        defer runner.deinit();

        const res = try runner.checkBeforeTurn(allocator, .{
            .prompt = "deploy release",
            .cwd = root_path,
            .provider = "stub",
            .model = "test-model",
            .message_count = 3,
            .request_offset = req_off,
            .journal = &journal,
        }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(res.allowed);
        try std.testing.expectEqualStrings("Active branch: main", res.additional_context.?);
        try std.testing.expect(!res.additional_context_truncated);

        const raw_payload = try tmp.dir.readFileAlloc(io, "before_turn_payload.json", allocator, .limited(64 * 1024));
        defer allocator.free(raw_payload);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw_payload, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("before_turn", parsed.value.object.get("event").?.string);
        try std.testing.expectEqualStrings("deploy release", parsed.value.object.get("prompt").?.string);
        try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("message_count").?.integer);
    }
    {
        const big_argv = [_][]const u8{big_script};
        var runner = try Runner.init(allocator, io, .{
            .before_turn = &.{.{ .name = "big-ctx", .argv = &big_argv, .timeout_ms = 5000 }},
        }, .{ .default_cwd = root_path, .journal = &journal });
        defer runner.deinit();

        const res = try runner.checkBeforeTurn(allocator, .{
            .prompt = "need lots of context",
            .cwd = root_path,
            .request_offset = req_off,
            .journal = &journal,
        }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(res.allowed);
        try std.testing.expect(res.additional_context_truncated);
        try std.testing.expect(res.additional_context.?.len <= max_additional_context_bytes);
        try std.testing.expect(std.mem.startsWith(u8, res.additional_context.?, "START-"));
        try std.testing.expect(std.mem.endsWith(u8, res.additional_context.?, "-END"));
        try std.testing.expect(res.additional_context_blob != null);
        const blob_data = try event_log.readBlob(allocator, io, tmp.dir, res.additional_context_blob.?, null);
        defer allocator.free(blob_data);
        try std.testing.expectEqual(@as(usize, 6010), blob_data.len);
    }
    {
        const block_argv = [_][]const u8{block_script};
        var runner = try Runner.init(allocator, io, .{
            .before_turn = &.{.{ .name = "freeze-gate", .argv = &block_argv, .timeout_ms = 5000 }},
        }, .{ .default_cwd = root_path, .journal = &journal });
        defer runner.deinit();

        const res = try runner.checkBeforeTurn(allocator, .{
            .prompt = "deploy now",
            .cwd = root_path,
            .request_offset = req_off,
            .journal = &journal,
        }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(!res.allowed);
        try std.testing.expectEqualStrings("maintenance window active", res.reason.?);
    }
}

test "before_turn_end hook enforces continuation retry cap and records capped outcome cleanly in journal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const payload_path = try std.fs.path.join(allocator, &.{ root_path, "turn_end_payload.json" });
    defer allocator.free(payload_path);

    const deny_script = try writeExecutableScript(
        allocator,
        io,
        tmp.dir,
        "always_deny_end.sh",
        \\#!/bin/sh
        \\cat > "$1"
        \\printf '{"decision":"deny","reason":"unit tests still failing","additional_context":"Run zig build test"}\n'
        \\
        ,
    );
    defer allocator.free(deny_script);

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "test-model" });
    defer journal.close();
    const req_off = try journal.append(.{ .user_request = .{ .text = "fix tests" } });

    const deny_argv = [_][]const u8{ deny_script, payload_path };
    var runner = try Runner.init(allocator, io, .{
        .before_turn_end = &.{.{ .name = "test-gate", .argv = &deny_argv, .timeout_ms = 5000 }},
        .before_turn_end_max_retries = 2,
    }, .{ .default_cwd = root_path, .journal = &journal });
    defer runner.deinit();

    var cancelled = std.atomic.Value(bool).init(false);
    {
        const d0 = try runner.checkBeforeTurnEnd(allocator, .{
            .prompt = "fix tests",
            .response_text = "draft 1",
            .model_calls = 1,
            .continuation_count = 0,
            .request_offset = req_off,
            .journal = &journal,
        }, &cancelled);
        defer d0.deinit(allocator);
        try std.testing.expect(!d0.allowed);
        try std.testing.expect(!d0.cap_reached);
        try std.testing.expectEqualStrings("unit tests still failing", d0.reason.?);
        try std.testing.expectEqualStrings("Run zig build test", d0.additional_context.?);
    }
    {
        const d1 = try runner.checkBeforeTurnEnd(allocator, .{
            .prompt = "fix tests",
            .response_text = "draft 2",
            .model_calls = 2,
            .continuation_count = 1,
            .request_offset = req_off,
            .journal = &journal,
        }, &cancelled);
        defer d1.deinit(allocator);
        try std.testing.expect(!d1.allowed);
        try std.testing.expect(!d1.cap_reached);
    }
    {
        const d2 = try runner.checkBeforeTurnEnd(allocator, .{
            .prompt = "fix tests",
            .response_text = "draft 3",
            .model_calls = 3,
            .continuation_count = 2,
            .request_offset = req_off,
            .journal = &journal,
        }, &cancelled);
        defer d2.deinit(allocator);
        try std.testing.expect(d2.allowed);
        try std.testing.expect(d2.cap_reached);

        const raw_payload = try tmp.dir.readFileAlloc(io, "turn_end_payload.json", allocator, .limited(64 * 1024));
        defer allocator.free(raw_payload);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw_payload, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("before_turn_end", parsed.value.object.get("event").?.string);
        try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("continuation_count").?.integer);
        try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("max_continuations").?.integer);
        try std.testing.expectEqualStrings("draft 3", parsed.value.object.get("response").?.string);
    }

    const log_entries = try collectHooksLog(allocator, io, tmp.dir, null, 20);
    defer freeHookLogEntries(allocator, log_entries);
    var saw_denied: usize = 0;
    var saw_capped: usize = 0;
    for (log_entries) |entry| {
        if (entry.trigger != .before_turn_end) continue;
        if (entry.outcome == .denied) saw_denied += 1;
        if (entry.outcome == .capped) saw_capped += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), saw_denied);
    try std.testing.expectEqual(@as(usize, 1), saw_capped);
}

test "declarative HTTP/webhook notifications deliver structured JSON off-thread with env header expansion and zero secret leakage" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const CapturedReq = struct {
        method: std.http.Method,
        target: []u8,
        authorization: ?[]u8 = null,
        custom_header: ?[]u8 = null,
        content_type: ?[]u8 = null,
        body: []u8,

        fn deinit(self: @This(), alloc: Allocator) void {
            alloc.free(self.target);
            if (self.authorization) |v| alloc.free(v);
            if (self.custom_header) |v| alloc.free(v);
            if (self.content_type) |v| alloc.free(v);
            alloc.free(self.body);
        }
    };

    const ServerState = struct {
        allocator: Allocator,
        io: Io,
        listener: *Io.net.Server,
        expected_requests: usize,
        mutex: Io.Mutex = .init,
        captured: std.ArrayList(CapturedReq) = .empty,

        fn deinit(self: *@This()) void {
            for (self.captured.items) |req| req.deinit(self.allocator);
            self.captured.deinit(self.allocator);
        }

        fn serve(self: *@This()) anyerror!void {
            var count: usize = 0;
            while (count < self.expected_requests) : (count += 1) {
                const stream = try self.listener.accept(self.io);
                defer stream.close(self.io);

                var read_buf: [4096]u8 = undefined;
                var write_buf: [4096]u8 = undefined;
                var input = stream.reader(self.io, &read_buf);
                var output = stream.writer(self.io, &write_buf);
                var server = std.http.Server.init(&input.interface, &output.interface);

                var request = try server.receiveHead();
                const target = try self.allocator.dupe(u8, request.head.target);
                errdefer self.allocator.free(target);
                const content_type = if (request.head.content_type) |ct| try self.allocator.dupe(u8, ct) else null;
                errdefer if (content_type) |ct| self.allocator.free(ct);

                var authorization: ?[]u8 = null;
                errdefer if (authorization) |a| self.allocator.free(a);
                var custom_header: ?[]u8 = null;
                errdefer if (custom_header) |c| self.allocator.free(c);

                var it = request.iterateHeaders();
                while (it.next()) |hdr| {
                    if (std.ascii.eqlIgnoreCase(hdr.name, "authorization")) {
                        authorization = try self.allocator.dupe(u8, hdr.value);
                    } else if (std.ascii.eqlIgnoreCase(hdr.name, "x-static-secret")) {
                        custom_header = try self.allocator.dupe(u8, hdr.value);
                    }
                }

                var body_buf: [4096]u8 = undefined;
                const body_reader = request.readerExpectNone(&body_buf);
                const body = try body_reader.allocRemaining(self.allocator, .limited(64 * 1024));
                errdefer self.allocator.free(body);

                self.mutex.lockUncancelable(self.io);
                try self.captured.append(self.allocator, .{
                    .method = request.head.method,
                    .target = target,
                    .authorization = authorization,
                    .custom_header = custom_header,
                    .content_type = content_type,
                    .body = body,
                });
                self.mutex.unlock(self.io);

                if (std.mem.startsWith(u8, target, "/slow")) {
                    self.io.sleep(.fromMilliseconds(400), .awake) catch {};
                    request.respond("late", .{ .status = .ok, .keep_alive = false }) catch {};
                } else if (std.mem.startsWith(u8, target, "/fail")) {
                    try request.respond("server error", .{ .status = .internal_server_error, .keep_alive = false });
                } else {
                    try request.respond("ok", .{ .status = .ok, .keep_alive = false });
                }
            }
        }
    };

    var listener = try (try Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var state: ServerState = .{
        .allocator = allocator,
        .io = io,
        .listener = &listener,
        .expected_requests = 5,
    };
    defer state.deinit();

    var server_task = try io.concurrent(ServerState.serve, .{&state});
    defer server_task.cancel(io) catch {};

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "test-model" });
    defer journal.close();

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("WEBHOOK_SECRET", "super-secret-token-xyz-999");

    const ok_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/notify?token=query-secret-777", .{port});
    defer allocator.free(ok_url);
    const fail_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/fail", .{port});
    defer allocator.free(fail_url);
    const ready_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/delegation", .{port});
    defer allocator.free(ready_url);
    const slow_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/slow", .{port});
    defer allocator.free(slow_url);

    const headers = [_]config_mod.HeaderEntry{
        .{ .name = "Authorization", .value = "Bearer " ++ "$" ++ "{WEBHOOK_SECRET}" },
        .{ .name = "X-Static-Secret", .value = "literal-secret-abc-123" },
    };

    const hooks_cfg: config_mod.HooksConfig = .{
        .turn_done = &.{
            .{
                .name = "primary-webhook",
                .url = ok_url,
                .method = .POST,
                .headers = &headers,
                .timeout_ms = 5000,
            },
            .{
                .name = "failing-webhook",
                .url = fail_url,
                .method = .POST,
                .timeout_ms = 5000,
            },
        },
        .delegation_ready = &.{.{
            .name = "ready-webhook",
            .url = ready_url,
            .method = .PUT,
            .headers = &headers,
            .timeout_ms = 5000,
        }},
        .needs_you = &.{.{
            .name = "slow-webhook",
            .url = slow_url,
            .method = .POST,
            .timeout_ms = 120,
        }},
    };

    var runner = try Runner.init(allocator, io, hooks_cfg, .{
        .environ_map = &env,
        .journal = &journal,
    });
    defer runner.deinit();
    runner.notifyTurnDone(.{
        .status = .completed,
        .summary = "All checks passed",
        .elapsed_ms = 42,
        .model_calls = 1,
        .provider = "stub",
        .model = "test-model",
    });
    runner.notifyDelegationReady(.{
        .job_id = "dlg_42",
        .title = "Build release",
        .summary = "Build green",
        .recipient = "Main thread",
    });
    runner.notifyNeedsYou(.{
        .job_id = "dlg_43",
        .title = "Approve deploy",
        .prompt = "Ship to prod?",
        .choices = &.{ "Approve", "Cancel" },
    });

    try std.testing.expect(runner.waitForIdle(5000));
    const test_cfg: config_mod.HooksConfig = .{
        .turn_done = hooks_cfg.turn_done[0..1],
    };
    const test_report = try runHooksTest(allocator, io, test_cfg, .{
        .trigger = .turn_done,
        .summary = "CLI webhook test",
    }, &env);
    defer test_report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), test_report.entries.len);
    try std.testing.expectEqual(event_log.HookOutcome.notified, test_report.entries[0].outcome.?);
    try std.testing.expectEqual(@as(u16, 200), test_report.entries[0].http_status.?);

    try server_task.await(io);
    try std.testing.expectEqual(@as(usize, 5), state.captured.items.len);
    const first = state.captured.items[0];
    try std.testing.expectEqual(std.http.Method.POST, first.method);
    try std.testing.expectEqualStrings("application/json", first.content_type.?);
    try std.testing.expectEqualStrings("Bearer super-secret-token-xyz-999", first.authorization.?);
    try std.testing.expectEqualStrings("literal-secret-abc-123", first.custom_header.?);
    const first_json = try std.json.parseFromSlice(std.json.Value, allocator, first.body, .{});
    defer first_json.deinit();
    try std.testing.expectEqualStrings("turn_done", first_json.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("All checks passed", first_json.value.object.get("summary").?.string);

    const ready_req = state.captured.items[2];
    try std.testing.expectEqual(std.http.Method.PUT, ready_req.method);
    try std.testing.expectEqualStrings("Bearer super-secret-token-xyz-999", ready_req.authorization.?);
    const ready_json = try std.json.parseFromSlice(std.json.Value, allocator, ready_req.body, .{});
    defer ready_json.deinit();
    try std.testing.expectEqualStrings("delegation_ready", ready_json.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("dlg_42", ready_json.value.object.get("job_id").?.string);
    const log_entries = try collectHooksLog(allocator, io, tmp.dir, null, 20);
    defer freeHookLogEntries(allocator, log_entries);
    var saw_notified: usize = 0;
    var saw_http_500: usize = 0;
    var saw_timed_out: usize = 0;
    for (log_entries) |entry| {
        if (entry.outcome == .notified and entry.http_status == 200) saw_notified += 1;
        if (entry.outcome == .failed and entry.http_status == 500) saw_http_500 += 1;
        if (entry.outcome == .timed_out) saw_timed_out += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), saw_notified);
    try std.testing.expectEqual(@as(usize, 1), saw_http_500);
    try std.testing.expectEqual(@as(usize, 1), saw_timed_out);
    const list_text = try formatHooksListText(allocator, hooks_cfg, false, &.{});
    defer allocator.free(list_text);
    const list_json = try formatHooksListJson(allocator, hooks_cfg, false, &.{});
    defer allocator.free(list_json);
    const test_text = try formatHooksTestText(allocator, test_report);
    defer allocator.free(test_text);
    const test_json = try formatHooksTestJson(allocator, test_report);
    defer allocator.free(test_json);
    const log_text = try formatHooksLogText(allocator, log_entries);
    defer allocator.free(log_text);
    const log_json = try formatHooksLogJson(allocator, log_entries);
    defer allocator.free(log_json);

    const secrets = [_][]const u8{
        "super-secret-token-xyz-999",
        "literal-secret-abc-123",
        "query-secret-777",
    };
    const outputs = [_][]const u8{ list_text, list_json, test_text, test_json, log_text, log_json };
    for (outputs) |out| {
        for (secrets) |secret| {
            try std.testing.expect(std.mem.indexOf(u8, out, secret) == null);
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, list_text, "(redacted; env: " ++ "$" ++ "{WEBHOOK_SECRET})") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "X-Static-Secret=(redacted)") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "/notify?...") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_json, "(redacted; env: " ++ "$" ++ "{WEBHOOK_SECRET})") != null);
    try std.testing.expect(std.mem.indexOf(u8, test_text, "http=200") != null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "http=200") != null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "http=500") != null);
}

test "unapproved, approved, 1-byte-modified, and untrusted repo hooks enforce SHA-256 pinning at load and execution time" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const global_dir = try std.fs.path.join(allocator, &.{ root_path, "global" });
    defer allocator.free(global_dir);
    const repo_dir = try std.fs.path.join(allocator, &.{ root_path, "repo" });
    defer allocator.free(repo_dir);
    const marker_path = try std.fs.path.join(allocator, &.{ root_path, "repo_hook_ran.marker" });
    defer allocator.free(marker_path);

    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.createDirPath(io, "repo/.simplex");

    const script_body = try std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\printf 'ran' > "{s}"
        \\input=$(cat)
        \\case "$input" in
        \\  *"--forbidden"*)
        \\    echo "blocked by repo hook" >&2
        \\    exit 2
        \\    ;;
        \\  *)
        \\    printf '{{"additional_context":"repo hook verified"}}\n'
        \\    ;;
        \\esac
        \\
    , .{marker_path});
    defer allocator.free(script_body);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/hook.sh", .data = script_body });
    {
        const f = try tmp.dir.openFile(io, "repo/hook.sh", .{});
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o755));
    }
    const script_path = try std.fs.path.join(allocator, &.{ repo_dir, "hook.sh" });
    defer allocator.free(script_path);

    const repo_hooks_json = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "before_bash": [
        \\    {{
        \\      "name": "repo-guard",
        \\      "argv": ["{s}"]
        \\    }}
        \\  ]
        \\}}
        \\
    , .{script_path});
    defer allocator.free(repo_hooks_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.simplex/hooks.json", .data = repo_hooks_json });

    var cancelled = std.atomic.Value(bool).init(false);

    {
        const loaded = try config_mod.load(allocator, io, .{
            .cwd = repo_dir,
            .global_dir = global_dir,
        });
        defer loaded.deinit(allocator);

        try std.testing.expectEqual(@as(usize, 0), loaded.hooks.before_bash.len);
        try std.testing.expectEqual(@as(usize, 1), loaded.repo_hook_statuses.len);
        try std.testing.expectEqual(config_mod.RepoHookTrustState.untrusted, loaded.repo_hook_statuses[0].state);
        try std.testing.expect(loaded.hasUntrustedOrModifiedRepoHooks());

        const notice = (try formatUntrustedRepoHooksNotice(allocator, loaded.repo_hook_statuses)).?;
        defer allocator.free(notice);
        try std.testing.expect(std.mem.indexOf(u8, notice, "untrusted repo hooks not executed") != null);
        try std.testing.expect(std.mem.indexOf(u8, notice, "simplex-agent hooks trust") != null);

        var runner = try Runner.init(allocator, io, loaded.hooks, .{
            .default_cwd = repo_dir,
            .trust_store_path = loaded.hooks_trust_store_path,
        });
        defer runner.deinit();

        const res = try runner.checkBeforeBash(allocator, .{
            .command = "echo --forbidden",
            .cwd = repo_dir,
        }, &cancelled);
        defer res.deinit(allocator);
        try std.testing.expect(res.allowed);
        try std.testing.expectError(error.FileNotFound, Io.Dir.openFileAbsolute(io, marker_path, .{}));
    }

    const trust_res = try config_mod.trustRepoHooksFile(allocator, io, global_dir, repo_dir, null);
    defer trust_res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), trust_res.hook_count);
    {
        const tf = try Io.Dir.openFileAbsolute(io, trust_res.trust_store_path, .{});
        defer tf.close(io);
        const st = try tf.stat(io);
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode())) & 0o777);
    }

    const trusted_loaded = try config_mod.load(allocator, io, .{
        .cwd = repo_dir,
        .global_dir = global_dir,
    });
    defer trusted_loaded.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), trusted_loaded.repo_hook_statuses.len);
    try std.testing.expectEqual(config_mod.RepoHookTrustState.trusted, trusted_loaded.repo_hook_statuses[0].state);
    try std.testing.expect(!trusted_loaded.hasUntrustedOrModifiedRepoHooks());
    try std.testing.expect(try formatUntrustedRepoHooksNotice(allocator, trusted_loaded.repo_hook_statuses) == null);
    try std.testing.expectEqual(@as(usize, 1), trusted_loaded.hooks.before_bash.len);

    var live_runner = try Runner.init(allocator, io, trusted_loaded.hooks, .{
        .default_cwd = repo_dir,
        .trust_store_path = trusted_loaded.hooks_trust_store_path,
    });
    defer live_runner.deinit();

    {
        const allow_res = try live_runner.checkBeforeBash(allocator, .{
            .command = "echo safe",
            .cwd = repo_dir,
        }, &cancelled);
        defer allow_res.deinit(allocator);
        try std.testing.expect(allow_res.allowed);
        try std.testing.expectEqualStrings("repo hook verified", allow_res.additional_context.?);

        const mf = try Io.Dir.openFileAbsolute(io, marker_path, .{});
        mf.close(io);
        try tmp.dir.deleteFile(io, "repo_hook_ran.marker");

        const deny_res = try live_runner.checkBeforeBash(allocator, .{
            .command = "echo --forbidden",
            .cwd = repo_dir,
        }, &cancelled);
        defer deny_res.deinit(allocator);
        try std.testing.expect(!deny_res.allowed);
        try std.testing.expectEqualStrings("blocked by repo hook", deny_res.reason.?);
        try tmp.dir.deleteFile(io, "repo_hook_ran.marker");
    }

    const tampered_json = try std.fmt.allocPrint(allocator, "{s} ", .{repo_hooks_json});
    defer allocator.free(tampered_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.simplex/hooks.json", .data = tampered_json });

    {
        const tampered_res = try live_runner.checkBeforeBash(allocator, .{
            .command = "echo --forbidden",
            .cwd = repo_dir,
        }, &cancelled);
        defer tampered_res.deinit(allocator);
        try std.testing.expect(tampered_res.allowed);
        try std.testing.expectError(error.FileNotFound, Io.Dir.openFileAbsolute(io, marker_path, .{}));
    }

    {
        const reloaded = try config_mod.load(allocator, io, .{
            .cwd = repo_dir,
            .global_dir = global_dir,
        });
        defer reloaded.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), reloaded.hooks.before_bash.len);
        try std.testing.expectEqual(@as(usize, 1), reloaded.repo_hook_statuses.len);
        try std.testing.expectEqual(config_mod.RepoHookTrustState.modified, reloaded.repo_hook_statuses[0].state);

        const notice = (try formatUntrustedRepoHooksNotice(allocator, reloaded.repo_hook_statuses)).?;
        defer allocator.free(notice);
        try std.testing.expect(std.mem.indexOf(u8, notice, "SHA-256 mismatch") != null);
    }

    const retrusted = try config_mod.trustRepoHooksFile(allocator, io, global_dir, repo_dir, null);
    defer retrusted.deinit(allocator);
    try tmp.dir.deleteFile(io, "repo/.simplex/hooks.json");

    const untrusted = try config_mod.untrustRepoHooksFile(allocator, io, global_dir, repo_dir, null);
    defer untrusted.deinit(allocator);
    try std.testing.expect(untrusted.removed);
}

test "Claude Code hook importer translates supported PreToolUse, Stop, and Notification hooks, reports unsupported entries, and preserves existing global config keys with 0600 permissions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const global_dir = try std.fs.path.join(allocator, &.{ root_path, "global" });
    defer allocator.free(global_dir);
    const global_cfg_path = try std.fs.path.join(allocator, &.{ global_dir, "config.json" });
    defer allocator.free(global_cfg_path);
    const claude_settings_path = try std.fs.path.join(allocator, &.{ root_path, "claude-settings.json" });
    defer allocator.free(claude_settings_path);

    try tmp.dir.createDirPath(io, "global");

    const initial_global_cfg =
        \\{
        \\  "model": "openai/gpt-5",
        \\  "layout": "calm",
        \\  "providers": {
        \\    "local": {
        \\      "dialect": "openai",
        \\      "base_url": "http://127.0.0.1:8080/v1"
        \\    }
        \\  },
        \\  "hooks": {
        \\    "before_bash": [
        \\      {
        \\        "name": "existing-guard",
        \\        "argv": ["/usr/bin/true"]
        \\      }
        \\    ]
        \\  }
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "global/config.json", .data = initial_global_cfg });

    const claude_settings =
        \\{
        \\  "permissions": { "allow": ["Read"] },
        \\  "hooks": {
        \\    "PreToolUse": [
        \\      {
        \\        "matcher": "Bash(git push:*)",
        \\        "hooks": [
        \\          { "type": "command", "command": "/usr/local/bin/check-push.sh", "timeout": 5 }
        \\        ]
        \\      },
        \\      {
        \\        "matcher": "Write(*.env)|Edit(*.env)",
        \\        "hooks": [
        \\          { "type": "command", "command": "/usr/local/bin/protect-env.sh" }
        \\        ]
        \\      },
        \\      {
        \\        "matcher": "mcp__github__create_issue",
        \\        "hooks": [
        \\          { "type": "command", "command": "/usr/local/bin/check-mcp.sh" }
        \\        ]
        \\      },
        \\      {
        \\        "matcher": "Read|Bash",
        \\        "hooks": [
        \\          { "type": "command", "command": "echo $CLAUDE_PROJECT_DIR" }
        \\        ]
        \\      },
        \\      {
        \\        "matcher": "Bash",
        \\        "hooks": [
        \\          { "type": "prompt", "prompt": "Is this safe?" }
        \\        ]
        \\      }
        \\    ],
        \\    "PostToolUse": [
        \\      {
        \\        "matcher": "Write",
        \\        "hooks": [
        \\          { "type": "command", "command": "prettier --write" }
        \\        ]
        \\      }
        \\    ],
        \\    "Stop": [
        \\      {
        \\        "hooks": [
        \\          { "type": "command", "command": "/usr/local/bin/on-stop.sh" }
        \\        ]
        \\      }
        \\    ],
        \\    "Notification": [
        \\      {
        \\        "matcher": "permission_prompt",
        \\        "hooks": [
        \\          { "type": "command", "command": "/usr/local/bin/notify.sh --urgent" }
        \\        ]
        \\      }
        \\    ]
        \\  }
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "claude-settings.json", .data = claude_settings });

    {
        var dry_report = try importClaudeHooksFromFile(allocator, io, claude_settings_path, global_cfg_path, false);
        defer dry_report.deinit();

        try std.testing.expect(!dry_report.applied);
        try std.testing.expectEqual(@as(usize, 6), dry_report.imported.len);
        try std.testing.expectEqual(@as(usize, 3), dry_report.skipped.len);

        const text = try formatClaudeImportText(allocator, dry_report);
        defer allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "dry-run preview") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "PostToolUse") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "unsupported hook type") != null);

        const unchanged = (try readAbsoluteFileAll(allocator, io, global_cfg_path)).?;
        defer allocator.free(unchanged);
        try std.testing.expectEqualStrings(initial_global_cfg, unchanged);
    }

    {
        var apply_report = try importClaudeHooksFromFile(allocator, io, claude_settings_path, global_cfg_path, true);
        defer apply_report.deinit();

        try std.testing.expect(apply_report.applied);
        try std.testing.expectEqual(@as(usize, 6), apply_report.added_count);
        try std.testing.expectEqual(@as(usize, 0), apply_report.already_present_count);

        const cf = try Io.Dir.openFileAbsolute(io, global_cfg_path, .{});
        defer cf.close(io);
        const st = try cf.stat(io);
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode())) & 0o777);
    }

    {
        const loaded = try config_mod.load(allocator, io, .{
            .global_dir = global_dir,
        });
        defer loaded.deinit(allocator);

        try std.testing.expectEqualStrings("openai/gpt-5", loaded.model.?);
        try std.testing.expectEqualStrings("calm", @tagName(loaded.layout.?));
        try std.testing.expect(loaded.findProviderProfile("local") != null);

        try std.testing.expectEqual(@as(usize, 3), loaded.hooks.before_bash.len);
        try std.testing.expectEqualStrings("existing-guard", loaded.hooks.before_bash[0].name.?);
        try std.testing.expectEqual(@as(usize, 2), loaded.hooks.before_bash[1].match.command_prefix.len);
        try std.testing.expectEqualStrings("git", loaded.hooks.before_bash[1].match.command_prefix[0]);
        try std.testing.expectEqualStrings("push", loaded.hooks.before_bash[1].match.command_prefix[1]);
        try std.testing.expectEqual(@as(u32, 5000), loaded.hooks.before_bash[1].timeout_ms);
        try std.testing.expectEqualStrings("/bin/sh", loaded.hooks.before_bash[2].argv[0]);
        try std.testing.expectEqualStrings("-c", loaded.hooks.before_bash[2].argv[1]);

        try std.testing.expectEqual(@as(usize, 1), loaded.hooks.before_write.len);
        try std.testing.expectEqualStrings("*.env", loaded.hooks.before_write[0].match.path_glob.?);

        try std.testing.expectEqual(@as(usize, 1), loaded.hooks.before_mcp.len);
        try std.testing.expectEqualStrings("github", loaded.hooks.before_mcp[0].match.mcp_server.?);
        try std.testing.expectEqualStrings("create_issue", loaded.hooks.before_mcp[0].match.mcp_tool.?);

        try std.testing.expectEqual(@as(usize, 1), loaded.hooks.turn_done.len);
        try std.testing.expectEqualStrings("/usr/local/bin/on-stop.sh", loaded.hooks.turn_done[0].argv[0]);

        try std.testing.expectEqual(@as(usize, 1), loaded.hooks.needs_you.len);
        try std.testing.expectEqualStrings("/usr/local/bin/notify.sh", loaded.hooks.needs_you[0].argv[0]);
        try std.testing.expectEqualStrings("--urgent", loaded.hooks.needs_you[0].argv[1]);
    }

    {
        var second_apply = try importClaudeHooksFromFile(allocator, io, claude_settings_path, global_cfg_path, true);
        defer second_apply.deinit();
        try std.testing.expectEqual(@as(usize, 0), second_apply.added_count);
        try std.testing.expectEqual(@as(usize, 6), second_apply.already_present_count);
    }
}

test "security hooks example config parses cleanly and destructive-guard hook enforces before_bash and before_write" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const example_raw = try Io.Dir.cwd().readFileAlloc(io, "docs/security-hooks.example.json", allocator, .limited(64 * 1024));
    defer allocator.free(example_raw);

    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.writeFile(io, .{ .sub_path = "global/config.json", .data = example_raw });

    var global_dir = try tmp.dir.openDir(io, "global", .{});
    defer global_dir.close(io);
    var global_buf: [std.fs.max_path_bytes]u8 = undefined;
    const global_path = global_buf[0..try global_dir.realPath(io, &global_buf)];

    const loaded = try config_mod.load(allocator, io, .{ .global_dir = global_path });
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), loaded.hooks.before_bash.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.hooks.before_write.len);
    try std.testing.expectEqualStrings("destructive-guard", loaded.hooks.before_bash[0].name.?);
    try std.testing.expectEqual(config_mod.HookFailMode.closed, loaded.hooks.before_bash[0].fail_mode);
    try std.testing.expectEqual(config_mod.HookFailMode.closed, loaded.hooks.before_write[0].fail_mode);

    var guard_buf: [std.fs.max_path_bytes]u8 = undefined;
    const guard_path = guard_buf[0..try Io.Dir.cwd().realPathFile(io, "scripts/hooks/destructive-guard.mjs", &guard_buf)];
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = tmp_buf[0..try tmp.dir.realPath(io, &tmp_buf)];

    const argv = [_][]const u8{ "node", guard_path };
    var runner = try Runner.init(allocator, io, .{
        .before_bash = &.{.{ .name = "destructive-guard", .argv = &argv, .timeout_ms = 5000, .fail_mode = .closed }},
        .before_write = &.{.{ .name = "destructive-guard", .argv = &argv, .timeout_ms = 5000, .fail_mode = .closed }},
    }, .{ .default_cwd = tmp_path });
    defer runner.deinit();

    var cancelled = std.atomic.Value(bool).init(false);

    const allow_bash = try runner.checkBeforeBash(allocator, .{
        .command = "zig build test",
        .cwd = tmp_path,
    }, &cancelled);
    defer allow_bash.deinit(allocator);
    try std.testing.expect(allow_bash.allowed);

    const allow_rm = try runner.checkBeforeBash(allocator, .{
        .command = "rm -rf zig-cache",
        .cwd = tmp_path,
    }, &cancelled);
    defer allow_rm.deinit(allocator);
    try std.testing.expect(allow_rm.allowed);

    const deny_sudo = try runner.checkBeforeBash(allocator, .{
        .command = "sudo id",
        .cwd = tmp_path,
    }, &cancelled);
    defer deny_sudo.deinit(allocator);
    try std.testing.expect(!deny_sudo.allowed);
    try std.testing.expect(deny_sudo.reason != null);

    const deny_rm_root = try runner.checkBeforeBash(allocator, .{
        .command = "rm -rf /",
        .cwd = tmp_path,
    }, &cancelled);
    defer deny_rm_root.deinit(allocator);
    try std.testing.expect(!deny_rm_root.allowed);

    const deny_force_push = try runner.checkBeforeBash(allocator, .{
        .command = "git push --force origin main",
        .cwd = tmp_path,
    }, &cancelled);
    defer deny_force_push.deinit(allocator);
    try std.testing.expect(!deny_force_push.allowed);

    const deny_token_read = try runner.checkBeforeBash(allocator, .{
        .command = "cat ~/.simplex/assistant/web.token",
        .cwd = tmp_path,
    }, &cancelled);
    defer deny_token_read.deinit(allocator);
    try std.testing.expect(!deny_token_read.allowed);

    const deny_ssh_write = try runner.checkBeforeWrite(allocator, .{
        .path = "~/.ssh/authorized_keys",
        .resolved_path = "/home/agent/.ssh/authorized_keys",
        .content = "ssh-ed25519 AAAA",
        .cwd = tmp_path,
    }, &cancelled);
    defer deny_ssh_write.deinit(allocator);
    try std.testing.expect(!deny_ssh_write.allowed);
    try std.testing.expect(deny_ssh_write.reason != null);

    const allow_write = try runner.checkBeforeWrite(allocator, .{
        .path = "notes.txt",
        .resolved_path = tmp_path,
        .content = "hello",
        .cwd = tmp_path,
    }, &cancelled);
    defer allow_write.deinit(allocator);
    try std.testing.expect(allow_write.allowed);
}
