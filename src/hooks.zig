const std = @import("std");
const bash_mod = @import("agent/bash.zig");
const config_mod = @import("config.zig");
const event_log = @import("journal/event_log.zig");
const instructions = @import("instructions.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const payload_version: u32 = 1;
pub const max_command_bytes: usize = 16 * 1024;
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
};

pub const BeforeBashDecision = struct {
    allowed: bool,
    reason: ?[]u8 = null,

    pub fn deinit(self: BeforeBashDecision, allocator: Allocator) void {
        if (self.reason) |r| allocator.free(r);
    }
};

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

    fn deinit(self: PendingNotification, allocator: Allocator) void {
        allocator.free(self.payload_json);
        if (self.job_id) |id| allocator.free(id);
    }
};

const ParsedBeforeBashDecision = struct {
    allowed: bool,
    reason: ?[]u8 = null,

    fn deinit(self: ParsedBeforeBashDecision, allocator: Allocator) void {
        if (self.reason) |r| allocator.free(r);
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
    ) error{ OutOfMemory, Cancelled }!BeforeBashDecision {
        if (!hasEnabledSpecs(self.config.before_bash)) {
            return .{ .allowed = true };
        }
        if (cancelled.load(.acquire)) return error.Cancelled;

        const payload = try encodeBeforeBashPayload(allocator, self.io, input);
        defer allocator.free(payload);

        const effective_cwd: ?[]const u8 = if (input.cwd.len > 0) input.cwd else self.default_cwd;

        for (self.config.before_bash) |spec| {
            if (!spec.enabled or !spec.valid()) continue;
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
                    const reason = try std.fmt.allocPrint(allocator, "before_bash hook failed to start ({s})", .{@errorName(err)});
                    errdefer allocator.free(reason);
                    self.recordHookEvent(input.journal, .{
                        .execution = input.execution_offset,
                        .trigger = .before_bash,
                        .outcome = .failed,
                        .argv0 = spec.argv[0],
                        .reason = reason,
                        .elapsed_ms = elapsed_ms,
                    });
                    if (spec.fail_mode == .closed) {
                        return .{ .allowed = false, .reason = reason };
                    }
                    allocator.free(reason);
                    continue;
                },
            };
            defer maybe_res.deinit(allocator);

            const elapsed_ms = elapsedMsSince(self.io, started);
            if (maybe_res.timed_out) {
                const reason = try std.fmt.allocPrint(allocator, "before_bash hook timed out after {d}ms", .{timeout_ms});
                errdefer allocator.free(reason);
                self.recordHookEvent(input.journal, .{
                    .execution = input.execution_offset,
                    .trigger = .before_bash,
                    .outcome = .timed_out,
                    .argv0 = spec.argv[0],
                    .exit_code = maybe_res.exit_code,
                    .reason = reason,
                    .elapsed_ms = elapsed_ms,
                });
                if (spec.fail_mode == .closed) {
                    return .{ .allowed = false, .reason = reason };
                }
                allocator.free(reason);
                continue;
            }

            if (maybe_res.exit_code != 0) {
                const detail = try sanitizeSingleLine(allocator, std.mem.trim(u8, maybe_res.stderr, " \t\r\n"), 200);
                defer allocator.free(detail);
                const reason = if (detail.len > 0)
                    try std.fmt.allocPrint(allocator, "before_bash hook exited with status {d}: {s}", .{ maybe_res.exit_code, detail })
                else
                    try std.fmt.allocPrint(allocator, "before_bash hook exited with status {d}", .{maybe_res.exit_code});
                errdefer allocator.free(reason);
                self.recordHookEvent(input.journal, .{
                    .execution = input.execution_offset,
                    .trigger = .before_bash,
                    .outcome = .failed,
                    .argv0 = spec.argv[0],
                    .exit_code = maybe_res.exit_code,
                    .reason = reason,
                    .elapsed_ms = elapsed_ms,
                });
                if (spec.fail_mode == .closed) {
                    return .{ .allowed = false, .reason = reason };
                }
                allocator.free(reason);
                continue;
            }

            const parsed = (try parseBeforeBashDecision(allocator, maybe_res.stdout)) orelse {
                const reason = try allocator.dupe(u8, "before_bash hook returned invalid decision JSON");
                errdefer allocator.free(reason);
                self.recordHookEvent(input.journal, .{
                    .execution = input.execution_offset,
                    .trigger = .before_bash,
                    .outcome = .failed,
                    .argv0 = spec.argv[0],
                    .exit_code = maybe_res.exit_code,
                    .reason = reason,
                    .elapsed_ms = elapsed_ms,
                });
                if (spec.fail_mode == .closed) {
                    return .{ .allowed = false, .reason = reason };
                }
                allocator.free(reason);
                continue;
            };

            if (!parsed.allowed) {
                const reason = parsed.reason orelse try allocator.dupe(u8, "denied by before_bash hook");
                errdefer allocator.free(reason);
                self.recordHookEvent(input.journal, .{
                    .execution = input.execution_offset,
                    .trigger = .before_bash,
                    .outcome = .denied,
                    .argv0 = spec.argv[0],
                    .exit_code = maybe_res.exit_code,
                    .reason = reason,
                    .elapsed_ms = elapsed_ms,
                });
                return .{ .allowed = false, .reason = reason };
            }

            defer parsed.deinit(allocator);
            self.recordHookEvent(input.journal, .{
                .execution = input.execution_offset,
                .trigger = .before_bash,
                .outcome = .allowed,
                .argv0 = spec.argv[0],
                .exit_code = maybe_res.exit_code,
                .reason = parsed.reason,
                .elapsed_ms = elapsed_ms,
            });
        }

        return .{ .allowed = true };
    }

    pub fn notifyTurnDone(self: *Runner, input: TurnDoneInput) void {
        if (!hasEnabledSpecs(self.specsForTrigger(.turn_done))) return;
        var sid_buf: [128]u8 = undefined;
        const sid = self.resolveSessionId(input.session_id, &sid_buf);
        const payload = encodeTurnDonePayload(self.allocator, self.io, input, sid) catch return;
        self.enqueueNotification(.{
            .trigger = .turn_done,
            .payload_json = payload,
            .request_offset = input.request_offset,
        });
    }

    pub fn notifyDelegationReady(self: *Runner, input: DelegationInput) void {
        if (!hasEnabledSpecs(self.specsForTrigger(.delegation_ready))) return;
        var sid_buf: [128]u8 = undefined;
        const sid = self.resolveSessionId(input.session_id, &sid_buf);
        const payload = encodeDelegationPayload(self.allocator, self.io, .delegation_ready, "ready", input, sid) catch return;
        const job_id_copy = sanitizeSingleLine(self.allocator, input.job_id, 128) catch {
            self.allocator.free(payload);
            return;
        };
        self.enqueueNotification(.{
            .trigger = .delegation_ready,
            .payload_json = payload,
            .job_id = job_id_copy,
        });
    }

    pub fn notifyDelegationFailed(self: *Runner, input: DelegationInput) void {
        if (!hasEnabledSpecs(self.specsForTrigger(.delegation_failed))) return;
        var sid_buf: [128]u8 = undefined;
        const sid = self.resolveSessionId(input.session_id, &sid_buf);
        const payload = encodeDelegationPayload(self.allocator, self.io, .delegation_failed, "failed", input, sid) catch return;
        const job_id_copy = sanitizeSingleLine(self.allocator, input.job_id, 128) catch {
            self.allocator.free(payload);
            return;
        };
        self.enqueueNotification(.{
            .trigger = .delegation_failed,
            .payload_json = payload,
            .job_id = job_id_copy,
        });
    }

    pub fn notifyNeedsYou(self: *Runner, input: NeedsYouInput) void {
        if (!hasEnabledSpecs(self.specsForTrigger(.needs_you))) return;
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
        return switch (trigger) {
            .before_bash => self.config.before_bash,
            .turn_done => self.config.turn_done,
            .delegation_ready => self.config.delegation_ready,
            .delegation_failed => if (self.config.has_delegation_failed)
                self.config.delegation_failed
            else
                self.config.delegation_ready,
            .needs_you => self.config.needs_you,
        };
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
        for (specs) |spec| {
            if (self.cancel_async.load(.acquire)) return;
            if (!spec.enabled or !spec.valid()) continue;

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

fn hasEnabledSpecs(specs: []const config_mod.HookSpec) bool {
    for (specs) |spec| {
        if (spec.enabled and spec.valid()) return true;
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

fn parseBeforeBashDecision(allocator: Allocator, raw_stdout: []const u8) error{OutOfMemory}!?ParsedBeforeBashDecision {
    const trimmed = std.mem.trim(u8, raw_stdout, " \t\r\n");
    if (trimmed.len == 0) return null;

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return null;
    const decision_val = parsed.value.object.get("decision") orelse return null;
    if (decision_val != .string) return null;

    const allowed = if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, decision_val.string, " \t\r\n"), "allow"))
        true
    else if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, decision_val.string, " \t\r\n"), "deny"))
        false
    else
        return null;

    var reason: ?[]u8 = null;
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
    return .{ .allowed = allowed, .reason = reason };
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

    const capture_script = try writeExecutableScript(allocator, io, tmp.dir, "capture.sh",
        \\#!/bin/sh
        \\out="$1"
        \\sleep 0.08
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
    const ready_out = try std.fs.path.join(allocator, &.{ tmp_path, "delegation_ready.json" });
    defer allocator.free(ready_out);
    const failed_out = try std.fs.path.join(allocator, &.{ tmp_path, "delegation_failed.json" });
    defer allocator.free(failed_out);
    const needs_out = try std.fs.path.join(allocator, &.{ tmp_path, "needs_you.json" });
    defer allocator.free(needs_out);

    const turn_argv = [_][]const u8{ capture_script, turn_out };
    const ready_argv = [_][]const u8{ capture_script, ready_out };
    const failed_argv = [_][]const u8{ capture_script, failed_out };
    const needs_argv = [_][]const u8{ capture_script, needs_out };
    const hang_argv = [_][]const u8{hang_script};

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "stub" });
    defer journal.close();

    var runner = try Runner.init(allocator, io, .{
        .turn_done = &.{
            .{ .argv = &turn_argv, .timeout_ms = 5000 },
            .{ .argv = &hang_argv, .timeout_ms = 120 },
        },
        .delegation_ready = &.{.{ .argv = &ready_argv, .timeout_ms = 5000 }},
        .delegation_failed = &.{.{ .argv = &failed_argv, .timeout_ms = 5000 }},
        .has_delegation_failed = true,
        .needs_you = &.{.{ .argv = &needs_argv, .timeout_ms = 5000 }},
    }, .{ .default_cwd = tmp_path, .journal = &journal });
    defer runner.deinit();

    const notify_started = Io.Clock.awake.now(io);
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
    const enqueue_elapsed = elapsedMsSince(io, notify_started);
    try std.testing.expect(enqueue_elapsed < 50);

    try std.testing.expect(runner.waitForIdle(5000));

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
