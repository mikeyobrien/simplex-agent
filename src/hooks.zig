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
        return .{
            .allocator = allocator,
            .io = io,
            .hooks_arena = arena,
            .config = cloned_cfg,
            .environ_map = opts.environ_map,
            .default_cwd = cwd_copy,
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

    pub fn hasEnabledBeforeBash(self: *const Runner) bool {
        return hasEnabledSpecs(self.config.before_bash);
    }

    pub fn hasEnabledBeforeWrite(self: *const Runner) bool {
        return hasEnabledSpecs(self.config.before_write);
    }

    pub fn hasEnabledBeforeMcp(self: *const Runner) bool {
        return hasEnabledSpecs(self.config.before_mcp);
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
        .before_bash => cfg.before_bash,
        .before_write => cfg.before_write,
        .before_mcp => cfg.before_mcp,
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
    .before_bash,
    .before_write,
    .before_mcp,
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

pub fn formatHooksListText(
    allocator: Allocator,
    cfg: config_mod.HooksConfig,
    ignored_workspace_hooks: bool,
    ignored_paths: []const []const u8,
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

    if (cfg.isEmpty()) {
        w.writeAll("No hooks configured (configure under \"hooks\" in ~/.simplex/config.json).\n") catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    w.writeAll("Configured hooks (global-only):\n") catch return error.OutOfMemory;
    for (all_triggers) |trigger| {
        const inherited = trigger == .delegation_failed and !cfg.has_delegation_failed and cfg.delegation_ready.len > 0;
        const specs = specsForTriggerInConfig(cfg, trigger);
        if (specs.len == 0) continue;

        if (inherited) {
            w.print("  {s} (inherited from delegation_ready):\n", .{@tagName(trigger)}) catch return error.OutOfMemory;
        } else {
            w.print("  {s} ({d}):\n", .{ @tagName(trigger), specs.len }) catch return error.OutOfMemory;
        }
        for (specs, 0..) |spec, idx| {
            const label = spec.name orelse "(unnamed)";
            const state = if (spec.enabled) "enabled" else "disabled";
            w.print("    [{d}] {s} ({s}, timeout={d}ms, fail_mode={s})\n", .{
                idx,
                label,
                state,
                spec.effectiveTimeoutMs(),
                spec.fail_mode.name(),
            }) catch return error.OutOfMemory;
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

    return out.toOwnedSlice();
}

pub fn formatHooksListJson(
    allocator: Allocator,
    cfg: config_mod.HooksConfig,
    ignored_workspace_hooks: bool,
    ignored_paths: []const []const u8,
) error{OutOfMemory}![]u8 {
    const Payload = struct {
        hooks: config_mod.HooksConfig,
        ignored_workspace_hooks: bool,
        ignored_workspace_hooks_paths: []const []const u8,
    };
    return std.json.Stringify.valueAlloc(allocator, Payload{
        .hooks = cfg,
        .ignored_workspace_hooks = ignored_workspace_hooks,
        .ignored_workspace_hooks_paths = ignored_paths,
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
    choices: []const []const u8 = &.{ "Approve", "Reject" },
};

pub const HookTestStatus = enum {
    matched,
    skipped_disabled,
    skipped_no_match,
};

pub const HookTestEntry = struct {
    index: usize,
    name: ?[]u8 = null,
    argv0: []u8,
    status: HookTestStatus,
    exit_code: ?i32 = null,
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

    const payload = switch (input.trigger) {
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
        const argv0_copy = try allocator.dupe(u8, if (spec.argv.len > 0) spec.argv[0] else "");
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
            .matched => {
                w.print("  [{d}] {s}: matched", .{ entry.index, label }) catch return error.OutOfMemory;
                if (entry.outcome) |oc| {
                    w.print(" -> {s}", .{@tagName(oc)}) catch return error.OutOfMemory;
                }
                if (entry.exit_code) |code| {
                    w.print(" (exit={d}, {d}ms)", .{ code, entry.elapsed_ms }) catch return error.OutOfMemory;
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
            .notified => {},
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
