const std = @import("std");
const codemode_mod = @import("../agent/codemode.zig");
const instructions = @import("../instructions.zig");
const mcp_config = @import("../mcp/config.zig");
const mcp_manager = @import("../mcp/manager.zig");
const provider_mod = @import("../providers/provider.zig");
const store_mod = @import("store.zig");
const tools_mod = @import("../agent/tools.zig");
const wake_pipe_mod = @import("../tui/wake_pipe.zig");

const Allocator = std.mem.Allocator;
const ChatProvider = provider_mod.ChatProvider;
const ChildSpec = store_mod.ChildSpec;
const DelegationBridge = codemode_mod.DelegationBridge;
const DelegationCallResult = codemode_mod.DelegationCallResult;
const Io = std.Io;
const Message = provider_mod.Message;
const RecipientKind = store_mod.RecipientKind;
const StepOutcome = store_mod.StepOutcome;
const Store = store_mod.Store;
const WakePipe = wake_pipe_mod.WakePipe;
const WorkSnapshot = store_mod.WorkSnapshot;

pub const default_max_workers: usize = 4;
pub const default_foreground_budget_ms: u64 = 15_000;
pub const default_max_transient_retries: usize = 3;
pub const default_transient_retry_base_ms: u64 = 1_000;
pub const default_provider_request_timeout_ms: i64 = 8 * 60 * 1000;
pub const default_stale_contact_ms: i64 = 10 * 60 * 1000;

pub const foreground_system_prompt =
    "You are Simplex Assistant. This foreground chat owns the conversation; delegations own background work. " ++
    "Answer short, predictable questions inline (treat 15 seconds as a ceiling for foreground work, not a delay before handing off). " ++
    "For investigations, multi-step delegations, or uncertain work, call codemode with delegate.start({ title, goal, cwd, recipient, nextAction, isolation }) " ++
    "and immediately acknowledge the handoff using the returned [[delegation:<id>]] reference token so control returns to the composer. " ++
    "Omit recipient or use 'main_thread' (alias 'main') to report in this conversation. Use 'user' for direct user review, or an existing delegation ID to send evidence to that delegation. " ++
    "You can also use recipient: 'delegation' (alias 'job') with recipientDelegationId set to that ID. " ++
    "Use cwd to target a different directory (absolute or relative to the launch directory); omit it to work in the launch directory. " ++
    "Use isolation: 'worktree' for parallel code-editing delegations so workers get managed git worktrees instead of colliding in the shared checkout, and isolation: 'read-only' for audits. " ++
    "Use delegate.list(), delegate.open(id), delegate.steer(id, instruction), delegate.done(id) (for contact_lost, failed, or paused delegations), delegate.cancel(id), and delegate.status() directly inside codemode. " ++
    "Report delegation_ready results in your final response with their exact [[delegation:id]] reference. Ready delegations clear only after that report is displayed. Use delegate.steer(id, instruction) for rework. Report delegation_failed without hiding it. Worker questions appear directly for the user; never infer or submit approval. " ++
    "Cite delegations in prose using exact [[delegation:<id>]] tokens (never inside code spans when linking, never fabricate IDs). " ++
    "If a user steer is ambiguous across multiple active delegations, ask which delegation they mean instead of guessing. " ++
    "Reading or steering never resolves a pending approval; only an explicit user decision answers a needs_you blocker.";

pub const worker_system_prompt =
    "You are a Simplex background delegation worker. Work strictly within the authorized goal and any steering instructions. " ++
    "Use codemode (bash, readFile, writeFile, recall, mcp) to gather real evidence when needed. " ++
    "Inside codemode you may call delegate.progress(message) to report concise milestones, delegate.split(tasks) when can_split is true to fan out independent subtasks, delegate.question(prompt) if user approval or a missing decision blocks progress, or delegate.finish(summary) when done. " ++
    "Without codemode, respond directly with a concise public outcome and evidence, or prefix with NEEDS_YOU: when user authorization is required. " ++
    "Never output private reasoning, raw provider payloads, or unfiltered terminal escapes; do not perform unauthorized edits.";

pub const RunnerOptions = struct {
    provider: ChatProvider,
    model_name: []const u8 = "",
    workspace: ?std.Io.Dir = null,
    default_cwd: ?[]const u8 = null,
    assistant_dir: ?std.Io.Dir = null,
    environ_map: ?*const std.process.Environ.Map = null,
    mcp: ?*mcp_manager.Manager = null,
    reasoning_effort: ?provider_mod.ReasoningEffort = null,
    max_workers: usize = default_max_workers,
    foreground_budget_ms: u64 = default_foreground_budget_ms,
    max_transient_retries: usize = default_max_transient_retries,
    transient_retry_base_ms: u64 = default_transient_retry_base_ms,
    stale_contact_ms: i64 = default_stale_contact_ms,
    provider_request_timeout_ms: i64 = default_provider_request_timeout_ms,
};

const ActiveJobSlot = struct {
    job_id: []const u8,
    cancel_flag: *std.atomic.Value(bool),
};

const default_proactive_compact_bytes: usize = 900 * 1024;
const worker_tool_trim_threshold_bytes: usize = 512;
const worker_tool_trim_preview_bytes: usize = 240;
const max_worker_overflow_compactions: usize = 4;

const WorkerStepSig = struct {
    call_hash: u64,
    outcome_hash: u64,

    fn eql(a: WorkerStepSig, b: WorkerStepSig) bool {
        return a.call_hash == b.call_hash and a.outcome_hash == b.outcome_hash;
    }
};

const WorkerGuardAction = enum {
    none,
    nudge_repeat,
    abort_repeat,
    nudge_oscillation,
    abort_oscillation,
    nudge_js_error,
    abort_js_error,
};

const WorkerLoopGuard = struct {
    const window_size: usize = 8;
    const repeat_nudge_threshold: usize = 3;
    const repeat_abort_threshold: usize = 6;
    const oscillation_nudge_len: usize = 4;
    const oscillation_abort_len: usize = 8;
    const js_error_nudge_step: usize = 3;
    const js_error_abort_threshold: usize = 8;

    ring: [window_size]WorkerStepSig = undefined,
    len: usize = 0,
    consecutive_js_errors: usize = 0,

    fn hashCall(tool_name: []const u8, arguments: []const u8) u64 {
        var h = std.hash.Wyhash.init(0x51a7_c0de_2009_0001);
        h.update(tool_name);
        h.update(&.{0});
        const trimmed = std.mem.trim(u8, arguments, " \t\r\n");
        for (trimmed) |b| {
            if (b != '\r') h.update(&.{b});
        }
        return h.final();
    }

    fn hashOutcome(failed: bool, output: []const u8) u64 {
        var h = std.hash.Wyhash.init(0x51a7_c0de_2009_0002);
        h.update(&.{@intFromBool(failed)});
        h.update(output);
        return h.final();
    }

    fn push(self: *WorkerLoopGuard, sig: WorkerStepSig) void {
        if (self.len < window_size) {
            self.ring[self.len] = sig;
            self.len += 1;
            return;
        }
        for (0..window_size - 1) |i| self.ring[i] = self.ring[i + 1];
        self.ring[window_size - 1] = sig;
    }

    fn trailingRepeatCount(self: *const WorkerLoopGuard) usize {
        if (self.len == 0) return 0;
        const latest = self.ring[self.len - 1];
        var count: usize = 1;
        var idx = self.len - 1;
        while (idx > 0) {
            idx -= 1;
            if (!self.ring[idx].eql(latest)) break;
            count += 1;
        }
        return count;
    }

    fn hasTwoCycleOfLen(self: *const WorkerLoopGuard, check_len: usize) bool {
        if (self.len < check_len or check_len < 4) return false;
        const start = self.len - check_len;
        const a = self.ring[start];
        const b = self.ring[start + 1];
        if (a.eql(b)) return false;
        var offset: usize = 2;
        while (offset < check_len) : (offset += 1) {
            const expected = if (offset % 2 == 0) a else b;
            if (!self.ring[start + offset].eql(expected)) return false;
        }
        return true;
    }

    fn recordStep(self: *WorkerLoopGuard, sig: WorkerStepSig, is_js_error: bool) WorkerGuardAction {
        if (is_js_error) {
            self.consecutive_js_errors += 1;
            if (self.consecutive_js_errors >= js_error_abort_threshold) return .abort_js_error;
        } else {
            self.consecutive_js_errors = 0;
        }
        self.push(sig);
        const repeats = self.trailingRepeatCount();
        if (repeats >= repeat_abort_threshold) return .abort_repeat;
        if (self.hasTwoCycleOfLen(oscillation_abort_len)) return .abort_oscillation;
        if (is_js_error and self.consecutive_js_errors > 0 and self.consecutive_js_errors % js_error_nudge_step == 0) {
            return .nudge_js_error;
        }
        if (repeats == repeat_nudge_threshold) return .nudge_repeat;
        if (self.hasTwoCycleOfLen(oscillation_nudge_len)) return .nudge_oscillation;
        return .none;
    }
};

fn totalWorkerBytes(messages: []const OwnedWorkerMessage) usize {
    var total: usize = 0;
    for (messages) |msg| {
        total += msg.content.len;
        for (msg.tool_calls) |tc| total += tc.name.len + tc.arguments.len;
    }
    return total;
}

fn utf8SafePrefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) : (end -= 1) {}
    return text[0..end];
}

fn compactWorkerMessages(allocator: Allocator, messages: *std.ArrayList(OwnedWorkerMessage)) Allocator.Error!bool {
    if (messages.items.len <= 2) return false;
    const trim_end = messages.items.len - 2;
    var compacted = false;
    for (0..trim_end) |idx| {
        const msg = &messages.items[idx];
        if (msg.role != .tool) continue;
        if (msg.content.len <= worker_tool_trim_threshold_bytes) continue;
        const preview = utf8SafePrefix(msg.content, worker_tool_trim_preview_bytes);
        const replacement = try std.fmt.allocPrint(
            allocator,
            "{s}\n... [compacted {d} bytes of earlier tool output to stay within context window]",
            .{ preview, msg.content.len },
        );
        allocator.free(msg.content);
        msg.content = replacement;
        compacted = true;
    }
    return compacted;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn looksLikeContextOverflow(detail: []const u8) bool {
    const needles = [_][]const u8{
        "context length",
        "context_length",
        "maximum context",
        "too many tokens",
        "max_model_len",
        "prompt is too long",
        "token limit",
        "exceeds the context",
    };
    for (needles) |needle| {
        if (containsAsciiIgnoreCase(detail, needle)) return true;
    }
    return false;
}

fn extractCodemodeReasoning(allocator: Allocator, arguments_json: []const u8) Allocator.Error!?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const val = parsed.value.object.get("reasoning") orelse return null;
    if (val != .string) return null;
    const trimmed = std.mem.trim(u8, val.string, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, utf8SafePrefix(trimmed, 180));
}

fn formatToolSummary(allocator: Allocator, card: tools_mod.ToolCard, finished: bool) Allocator.Error![]u8 {
    const glyph: []const u8 = if (std.mem.eql(u8, card.tool_name, "bash"))
        "$"
    else if (std.mem.eql(u8, card.tool_name, "recall"))
        "?"
    else if (std.mem.eql(u8, card.tool_name, "mcp"))
        "◇"
    else
        "λ";
    const body = if (card.command.len > 0) card.command else card.reasoning;
    const clipped = utf8SafePrefix(std.mem.trim(u8, body, " \t\r\n"), 140);
    if (!finished) {
        return std.fmt.allocPrint(allocator, "{s} {s}", .{ glyph, clipped });
    }
    if (card.exit_code) |rc| {
        return std.fmt.allocPrint(allocator, "{s} {s} (exit {d} · {d}ms)", .{ glyph, clipped, rc, card.elapsed_ms });
    }
    const status = if (card.state == .failed) "failed" else "ok";
    return std.fmt.allocPrint(allocator, "{s} {s} ({s} · {d}ms)", .{ glyph, clipped, status, card.elapsed_ms });
}

const WorkerHostObserver = struct {
    allocator: Allocator,
    orchestrator: *Orchestrator,
    job_id: []const u8,

    fn observer(self: *WorkerHostObserver) codemode_mod.HostObserver {
        return .{
            .ctx = self,
            .onToolStarted = onStart,
            .onToolFinished = onFinish,
        };
    }

    fn onStart(raw_ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self: *WorkerHostObserver = @ptrCast(@alignCast(raw_ctx));
        defer card.deinit(self.allocator);
        const summary = formatToolSummary(self.allocator, card, false) catch return;
        defer self.allocator.free(summary);
        _ = self.orchestrator.store.heartbeat(self.job_id, summary) catch {};
        self.orchestrator.signalWake();
    }

    fn onFinish(raw_ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self: *WorkerHostObserver = @ptrCast(@alignCast(raw_ctx));
        defer card.deinit(self.allocator);
        const summary = formatToolSummary(self.allocator, card, true) catch return;
        defer self.allocator.free(summary);
        _ = self.orchestrator.store.appendEvent(self.job_id, .progress, summary) catch {};
        self.orchestrator.signalWake();
    }
};

const OwnedWorkerMessage = struct {
    role: provider_mod.Role,
    content: []u8,
    tool_calls: []provider_mod.ToolCall = &.{},
    tool_call_id: ?[]u8 = null,
    tool_name: ?[]u8 = null,

    fn deinit(self: OwnedWorkerMessage, allocator: Allocator) void {
        allocator.free(self.content);
        provider_mod.freeToolCalls(allocator, self.tool_calls);
        if (self.tool_call_id) |id| allocator.free(id);
        if (self.tool_name) |name| allocator.free(name);
    }

    fn asWire(self: OwnedWorkerMessage) Message {
        return .{
            .role = self.role,
            .content = self.content,
            .tool_calls = self.tool_calls,
            .tool_call_id = self.tool_call_id,
            .tool_name = self.tool_name,
        };
    }
};

const WorkerActionState = struct {
    allocator: Allocator,
    orchestrator: *Orchestrator,
    job_id: []const u8,
    captured_rev: u64,
    can_split: bool,
    terminal_outcome: ?OwnedStepOutcome = null,

    const OwnedStepOutcome = union(enum) {
        finish: []u8,
        question: []u8,
        split: []OwnedChildSpec,

        fn deinit(self: OwnedStepOutcome, allocator: Allocator) void {
            switch (self) {
                .finish => |s| allocator.free(s),
                .question => |s| allocator.free(s),
                .split => |list| {
                    for (list) |item| item.deinit(allocator);
                    allocator.free(list);
                },
            }
        }
    };

    const OwnedChildSpec = struct {
        title: ?[]u8 = null,
        goal: []u8,
        next_action: []u8,

        fn deinit(self: OwnedChildSpec, allocator: Allocator) void {
            if (self.title) |t| allocator.free(t);
            allocator.free(self.goal);
            allocator.free(self.next_action);
        }
    };

    fn deinit(self: *WorkerActionState) void {
        if (self.terminal_outcome) |o| o.deinit(self.allocator);
        self.terminal_outcome = null;
    }

    fn bridge(self: *WorkerActionState) DelegationBridge {
        return .{
            .ctx = self,
            .onCall = onWorkerDelegateCall,
        };
    }

    fn onWorkerDelegateCall(
        raw_ctx: *anyopaque,
        allocator: Allocator,
        method: []const u8,
        args: []const std.json.Value,
    ) error{OutOfMemory}!DelegationCallResult {
        const self: *WorkerActionState = @ptrCast(@alignCast(raw_ctx));
        if (std.mem.eql(u8, method, "progress")) {
            if (args.len < 1 or args[0] != .string) {
                return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.progress(text) requires a string"), .is_type_error = true } };
            }
            _ = self.orchestrator.store.appendEvent(self.job_id, .progress, args[0].string) catch {
                return .{ .err = .{ .message = try allocator.dupe(u8, "failed to record progress") } };
            };
            self.orchestrator.signalWake();
            return .{ .json = try allocator.dupe(u8, "{\"ok\":true}") };
        }
        if (std.mem.eql(u8, method, "finish")) {
            if (args.len < 1 or args[0] != .string or std.mem.trim(u8, args[0].string, " \t\r\n").len == 0) {
                return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.finish(summary) requires a non-empty string"), .is_type_error = true } };
            }
            if (self.terminal_outcome) |prev| prev.deinit(self.allocator);
            self.terminal_outcome = .{ .finish = try self.allocator.dupe(u8, args[0].string) };
            return .{ .json = try allocator.dupe(u8, "{\"ok\":true,\"action\":\"finish\"}") };
        }
        if (std.mem.eql(u8, method, "question")) {
            if (args.len < 1 or args[0] != .string or std.mem.trim(u8, args[0].string, " \t\r\n").len == 0) {
                return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.question(prompt) requires a non-empty string"), .is_type_error = true } };
            }
            if (self.terminal_outcome) |prev| prev.deinit(self.allocator);
            self.terminal_outcome = .{ .question = try self.allocator.dupe(u8, args[0].string) };
            return .{ .json = try allocator.dupe(u8, "{\"ok\":true,\"action\":\"question\"}") };
        }
        if (std.mem.eql(u8, method, "split")) {
            if (!self.can_split) {
                return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.split is only allowed once on a top-level delegation") } };
            }
            if (args.len < 1 or args[0] != .array) {
                return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.split(tasks) requires an array of tasks"), .is_type_error = true } };
            }
            const items = args[0].array.items;
            if (items.len == 0 or items.len > store_mod.max_children_per_split) {
                return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.split requires 1..200 tasks"), .is_type_error = true } };
            }
            var specs = try self.allocator.alloc(OwnedChildSpec, items.len);
            var built: usize = 0;
            errdefer {
                for (specs[0..built]) |s| s.deinit(self.allocator);
                self.allocator.free(specs);
            }
            for (items) |item| {
                switch (item) {
                    .string => |s| {
                        specs[built] = .{
                            .goal = try self.allocator.dupe(u8, s),
                            .next_action = try self.allocator.dupe(u8, "Deliver evidence to parent request"),
                        };
                        built += 1;
                    },
                    .object => |obj| {
                        const goal_val = obj.get("goal") orelse {
                            return .{ .err = .{ .message = try allocator.dupe(u8, "each split task object requires a string goal"), .is_type_error = true } };
                        };
                        if (goal_val != .string) {
                            return .{ .err = .{ .message = try allocator.dupe(u8, "each split task goal must be a string"), .is_type_error = true } };
                        }
                        const title_copy = if (obj.get("title")) |tv|
                            if (tv == .string) try self.allocator.dupe(u8, tv.string) else null
                        else
                            null;
                        errdefer if (title_copy) |t| self.allocator.free(t);
                        const next_src = if (obj.get("nextAction")) |nv|
                            if (nv == .string) nv.string else "Deliver evidence to parent request"
                        else
                            "Deliver evidence to parent request";
                        specs[built] = .{
                            .title = title_copy,
                            .goal = try self.allocator.dupe(u8, goal_val.string),
                            .next_action = try self.allocator.dupe(u8, next_src),
                        };
                        built += 1;
                    },
                    else => {
                        return .{ .err = .{ .message = try allocator.dupe(u8, "split task items must be strings or objects"), .is_type_error = true } };
                    },
                }
            }
            if (self.terminal_outcome) |prev| prev.deinit(self.allocator);
            self.terminal_outcome = .{ .split = specs };
            return .{ .json = try std.fmt.allocPrint(allocator, "{{\"ok\":true,\"action\":\"split\",\"count\":{d}}}", .{built}) };
        }
        return self.orchestrator.handleForegroundDelegateCall(allocator, method, args);
    }
};

pub const Orchestrator = struct {
    allocator: Allocator,
    io: Io,
    store: Store,
    opts: RunnerOptions,
    wake_pipe: WakePipe,
    shutdown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    workers_started: bool = false,
    threads: std.ArrayList(std.Thread) = .empty,
    running_threads: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    active_jobs_mutex: Io.Mutex = .init,
    active_jobs: std.ArrayList(ActiveJobSlot) = .empty,
    provider_mutex: Io.Mutex = .init,
    model_name_owned: ?[]u8 = null,
    serialize_provider_calls: bool = false,

    pub fn init(allocator: Allocator, io: Io, assistant_dir: std.Io.Dir, options: RunnerOptions) !Orchestrator {
        var opts = options;
        opts.assistant_dir = assistant_dir;
        return initWithStore(allocator, io, try Store.open(allocator, io, assistant_dir), opts);
    }

    pub fn initInMemory(allocator: Allocator, io: Io, opts: RunnerOptions) Orchestrator {
        return initWithStore(allocator, io, Store.initInMemory(allocator, io), opts);
    }

    pub fn initWithStore(allocator: Allocator, io: Io, store: Store, opts: RunnerOptions) Orchestrator {
        return .{
            .allocator = allocator,
            .io = io,
            .store = store,
            .opts = opts,
            .wake_pipe = WakePipe.init(),
        };
    }

    pub fn deinit(self: *Orchestrator) void {
        self.stopWorkers();
        self.store.closeCleanly();
        self.store.deinit();
        self.wake_pipe.deinit();
        if (self.model_name_owned) |m| self.allocator.free(m);
        self.active_jobs.deinit(self.allocator);
        self.threads.deinit(self.allocator);
    }

    pub fn isSchedulerOwner(self: *const Orchestrator) bool {
        return self.store.is_scheduler_owner;
    }

    fn registerActiveJob(self: *Orchestrator, job_id: []const u8, cancel_flag: *std.atomic.Value(bool)) error{OutOfMemory}!void {
        self.active_jobs_mutex.lockUncancelable(self.io);
        defer self.active_jobs_mutex.unlock(self.io);
        try self.active_jobs.append(self.allocator, .{
            .job_id = job_id,
            .cancel_flag = cancel_flag,
        });
    }

    fn unregisterActiveJob(self: *Orchestrator, cancel_flag: *std.atomic.Value(bool)) void {
        self.active_jobs_mutex.lockUncancelable(self.io);
        defer self.active_jobs_mutex.unlock(self.io);
        for (self.active_jobs.items, 0..) |slot, idx| {
            if (slot.cancel_flag == cancel_flag) {
                _ = self.active_jobs.swapRemove(idx);
                return;
            }
        }
    }

    pub fn cancelActiveJob(self: *Orchestrator, job_id: []const u8) void {
        self.active_jobs_mutex.lockUncancelable(self.io);
        defer self.active_jobs_mutex.unlock(self.io);
        for (self.active_jobs.items) |slot| {
            if (std.mem.eql(u8, slot.job_id, job_id)) {
                slot.cancel_flag.store(true, .release);
            }
        }
    }

    fn cancelAllActiveJobs(self: *Orchestrator) void {
        self.active_jobs_mutex.lockUncancelable(self.io);
        defer self.active_jobs_mutex.unlock(self.io);
        for (self.active_jobs.items) |slot| {
            slot.cancel_flag.store(true, .release);
        }
    }

    pub fn cancelJob(self: *Orchestrator, id_or_handle: []const u8) ![]u8 {
        const job_id = try self.store.cancelJob(id_or_handle);
        self.cancelActiveJob(job_id);
        self.signalWake();
        return job_id;
    }

    pub fn sweepStaleJobs(self: *Orchestrator) !usize {
        if (!self.store.is_scheduler_owner) return 0;
        const stale_ids = try self.store.markStaleRunningJobs(self.opts.stale_contact_ms);
        defer {
            for (stale_ids) |id| self.allocator.free(id);
            self.allocator.free(stale_ids);
        }
        for (stale_ids) |id| {
            self.cancelActiveJob(id);
        }
        if (stale_ids.len > 0) self.signalWake();
        return stale_ids.len;
    }

    pub fn setProvider(self: *Orchestrator, provider: ChatProvider) void {
        self.provider_mutex.lockUncancelable(self.io);
        defer self.provider_mutex.unlock(self.io);
        self.opts.provider = provider;
    }

    pub fn setReasoningEffort(self: *Orchestrator, effort: ?provider_mod.ReasoningEffort) void {
        self.provider_mutex.lockUncancelable(self.io);
        defer self.provider_mutex.unlock(self.io);
        self.opts.reasoning_effort = effort;
    }

    pub fn setModelName(self: *Orchestrator, name: []const u8) void {
        self.provider_mutex.lockUncancelable(self.io);
        defer self.provider_mutex.unlock(self.io);
        const dup = self.allocator.dupe(u8, name) catch return;
        if (self.model_name_owned) |old| self.allocator.free(old);
        self.model_name_owned = dup;
    }

    fn currentModelNameAlloc(self: *Orchestrator) Allocator.Error![]u8 {
        self.provider_mutex.lockUncancelable(self.io);
        defer self.provider_mutex.unlock(self.io);
        const src = self.model_name_owned orelse self.opts.model_name;
        return self.allocator.dupe(u8, src);
    }

    pub fn wakeFd(self: *const Orchestrator) ?std.posix.fd_t {
        return self.wake_pipe.readFd();
    }

    pub fn drainWake(self: *Orchestrator) void {
        self.wake_pipe.drain();
    }

    pub fn signalWake(self: *Orchestrator) void {
        self.wake_pipe.notify();
    }

    pub fn startWorkers(self: *Orchestrator) !void {
        if (self.workers_started) return;
        if (!self.store.is_scheduler_owner) return;
        self.shutdown.store(false, .release);
        const count = @max(self.opts.max_workers, 1);
        var spawned: usize = 0;
        errdefer {
            self.shutdown.store(true, .release);
            self.cancelAllActiveJobs();
            for (self.threads.items[0..spawned]) |t| t.join();
            self.threads.clearRetainingCapacity();
        }
        for (0..count) |_| {
            const thread = try std.Thread.spawn(.{}, workerLoop, .{self});
            try self.threads.append(self.allocator, thread);
            spawned += 1;
        }
        self.workers_started = true;
    }

    pub fn stopWorkers(self: *Orchestrator) void {
        if (!self.workers_started) return;
        self.shutdown.store(true, .release);
        self.cancelAllActiveJobs();
        for (self.threads.items) |t| t.join();
        self.threads.clearRetainingCapacity();
        self.workers_started = false;
    }

    pub fn shutdownForExit(self: *Orchestrator, timeout_ms: u64) bool {
        if (!self.workers_started) return false;
        self.shutdown.store(true, .release);
        self.cancelAllActiveJobs();
        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + @as(i64, @intCast(timeout_ms));
        while (self.running_threads.load(.acquire) > 0) {
            if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= deadline) {
                for (self.threads.items) |t| t.detach();
                self.threads.clearRetainingCapacity();
                self.workers_started = false;
                return true;
            }
            self.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        for (self.threads.items) |t| t.join();
        self.threads.clearRetainingCapacity();
        self.workers_started = false;
        return false;
    }

    fn workerLoop(self: *Orchestrator) void {
        _ = self.running_threads.fetchAdd(1, .release);
        defer _ = self.running_threads.fetchSub(1, .release);
        var idle_ticks: usize = 0;
        while (!self.shutdown.load(.acquire)) {
            const did_work = self.stepOnce() catch false;
            if (!did_work) {
                idle_ticks += 1;
                if (idle_ticks >= 50) {
                    idle_ticks = 0;
                    _ = self.sweepStaleJobs() catch {};
                }
                self.io.sleep(.fromMilliseconds(40), .awake) catch {};
            } else {
                idle_ticks = 0;
            }
        }
    }

    pub fn foregroundBridge(self: *Orchestrator) DelegationBridge {
        return .{
            .ctx = self,
            .onCall = onForegroundDelegateCall,
        };
    }

    fn onForegroundDelegateCall(
        raw_ctx: *anyopaque,
        allocator: Allocator,
        method: []const u8,
        args: []const std.json.Value,
    ) error{OutOfMemory}!DelegationCallResult {
        const self: *Orchestrator = @ptrCast(@alignCast(raw_ctx));
        return self.handleForegroundDelegateCall(allocator, method, args);
    }

    pub fn handleForegroundDelegateCall(
        self: *Orchestrator,
        allocator: Allocator,
        method: []const u8,
        args: []const std.json.Value,
    ) error{OutOfMemory}!DelegationCallResult {
        _ = self.store.refreshObserver() catch {};
        if (std.mem.eql(u8, method, "start")) {
            return self.handleDelegateStart(allocator, args);
        }
        if (std.mem.eql(u8, method, "list")) {
            return self.handleDelegateList(allocator);
        }
        if (std.mem.eql(u8, method, "status")) {
            return self.handleDelegateStatus(allocator);
        }
        if (std.mem.eql(u8, method, "open")) {
            return self.handleDelegateOpen(allocator, args);
        }
        if (std.mem.eql(u8, method, "steer")) {
            return self.handleDelegateSteer(allocator, args);
        }
        if (std.mem.eql(u8, method, "answer")) {
            return self.handleDelegateAnswer(allocator, args);
        }
        if (std.mem.eql(u8, method, "done")) {
            return self.handleDelegateDone(allocator, args);
        }
        if (std.mem.eql(u8, method, "cancel")) {
            return self.handleDelegateCancel(allocator, args);
        }
        return .{ .err = .{ .message = try allocator.dupe(u8, "unknown delegate method") } };
    }

    fn handleDelegateStart(self: *Orchestrator, allocator: Allocator, args: []const std.json.Value) error{OutOfMemory}!DelegationCallResult {
        if (args.len < 1) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.start(optsOrGoal) requires a goal string or options object"), .is_type_error = true } };
        }
        var opts: store_mod.CreateJobOptions = .{ .goal = "" };
        switch (args[0]) {
            .string => |s| opts.goal = s,
            .object => |obj| {
                const gv = obj.get("goal") orelse {
                    return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.start options requires a string goal"), .is_type_error = true } };
                };
                if (gv != .string) {
                    return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.start goal must be a string"), .is_type_error = true } };
                }
                opts.goal = gv.string;
                if (obj.get("title")) |tv| {
                    if (tv == .string) opts.title = tv.string;
                }
                if (obj.get("parentId")) |pv| {
                    if (pv == .string) opts.parent_id = pv.string;
                }
                if (obj.get("nextAction")) |nv| {
                    if (nv == .string) opts.next_action = nv.string;
                }
                if (obj.get("cwd")) |cv| {
                    if (cv != .string or std.mem.trim(u8, cv.string, " \t\r\n").len == 0 or std.mem.indexOfScalar(u8, cv.string, 0) != null) {
                        return delegateStartTypeError(allocator, "cwd must be a non-empty directory path string");
                    }
                    opts.cwd = cv.string;
                }
                const recipient = obj.get("recipient");
                if (recipient) |rv| {
                    if (rv != .string) return delegateStartTypeError(allocator, "recipient must be a string");
                    if (RecipientKind.parse(rv.string)) |kind| {
                        opts.recipient_kind = kind;
                    } else {
                        opts.recipient_kind = .delegation;
                        opts.recipient_job_id = rv.string;
                    }
                }
                const recipient_id = obj.get("recipientDelegationId");
                const legacy_recipient_id = obj.get("recipientJobId");
                if (recipient_id != null and legacy_recipient_id != null) {
                    return delegateStartTypeError(allocator, "specify only one of recipientDelegationId and recipientJobId");
                }
                if (recipient_id orelse legacy_recipient_id) |rjv| {
                    if (rjv != .string) return delegateStartTypeError(allocator, "recipientDelegationId must be a delegation ID string");
                    if (recipient != null and (opts.recipient_kind != .delegation or opts.recipient_job_id != null)) {
                        return delegateStartTypeError(allocator, "use recipientDelegationId alone or with recipient: 'delegation' (alias 'job')");
                    }
                    opts.recipient_kind = .delegation;
                    opts.recipient_job_id = rjv.string;
                }
                if (obj.get("isolation")) |iv| {
                    if (iv == .string) {
                        opts.isolation = store_mod.IsolationMode.parse(iv.string) orelse {
                            return .{ .err = .{ .message = try allocator.dupe(u8, "isolation must be 'shared', 'read-only', or 'worktree'"), .is_type_error = true } };
                        };
                    }
                }
            },
            else => {
                return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.start requires a string or object"), .is_type_error = true } };
            },
        }
        if (std.mem.trim(u8, opts.goal, " \t\r\n").len == 0) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.start goal must not be empty"), .is_type_error = true } };
        }
        const created = self.createForegroundJob(opts) catch |err| switch (err) {
            error.DelegationTargetUnavailable => return delegateStartTypeError(allocator, "cwd must name an accessible directory"),
            error.DelegationTargetUnresolved => return delegateStartTypeError(allocator, "could not resolve cwd to an absolute path"),
            error.OutOfMemory => return error.OutOfMemory,
            error.OrchestratorReadOnly => return .{ .err = .{ .message = try allocator.dupe(u8, "The active Assistant session owns this state directory; this session is read-only for delegations.") } },
            error.MissingRecipientDelegationId => return delegateStartTypeError(allocator, "recipient 'delegation' (alias 'job') requires recipientDelegationId"),
            error.UnknownRecipientDelegation => return .{ .err = .{
                .message = try std.fmt.allocPrint(allocator, "unknown recipient '{s}': use 'main_thread', 'user', or an existing delegation ID", .{opts.recipient_job_id.?}),
                .is_type_error = true,
            } },
            else => return .{ .err = .{ .message = try std.fmt.allocPrint(allocator, "delegate.start failed: {s}", .{@errorName(err)}) } },
        };
        defer created.deinit(self.allocator);

        const handle = try std.fmt.allocPrint(allocator, "#{d}", .{created.numeric_id});
        defer allocator.free(handle);
        const token = try std.fmt.allocPrint(allocator, "[[delegation:{s}]]", .{created.id});
        defer allocator.free(token);
        const json = try std.json.Stringify.valueAlloc(allocator, .{
            .id = created.id,
            .handle = handle,
            .reference = token,
            .title = created.title,
            .state = @tagName(created.state),
        }, .{});
        errdefer allocator.free(json);
        const queued: codemode_mod.DelegationQueued = .{
            .id = created.id,
            .numeric_id = created.numeric_id,
            .title = created.title,
        };
        return .{ .started = .{ .json = json, .queued = try queued.clone(allocator) } };
    }

    fn delegateStartTypeError(allocator: Allocator, message: []const u8) error{OutOfMemory}!DelegationCallResult {
        return .{ .err = .{ .message = try allocator.dupe(u8, message), .is_type_error = true } };
    }

    fn handleDelegateStatus(self: *Orchestrator, allocator: Allocator) error{OutOfMemory}!DelegationCallResult {
        const snap = try self.store.summarySnapshot();
        defer snap.deinit(allocator);
        const json = try std.json.Stringify.valueAlloc(allocator, .{
            .outstanding = snap.counts.totalOutstanding(),
            .needsYou = snap.counts.needs_you,
            .ready = snap.counts.ready,
            .running = snap.counts.running,
            .waiting = snap.counts.waiting,
            .queued = snap.counts.queued,
            .paused = snap.counts.paused,
            .contactLost = snap.counts.contact_lost,
            .failed = snap.counts.failed,
        }, .{});
        return .{ .json = json };
    }

    fn handleDelegateList(self: *Orchestrator, allocator: Allocator) error{OutOfMemory}!DelegationCallResult {
        const snap = try self.store.summarySnapshot();
        defer snap.deinit(allocator);

        const Item = struct {
            id: []const u8,
            handle: []u8,
            reference: []u8,
            title: []const u8,
            cwd: ?[]const u8,
            state: []const u8,
            model: []const u8,
            thinking: []const u8,
            recipient: []const u8,
            nextAction: []const u8,
            progress: []const u8,
            blocker: []const u8,
            childrenTotal: usize,
            childrenDone: usize,
            childrenNeedsYou: usize,
            seen: bool,
        };
        const items = try allocator.alloc(Item, snap.requests.len);
        var built: usize = 0;
        defer {
            for (items[0..built]) |it| {
                allocator.free(it.handle);
                allocator.free(it.reference);
            }
            allocator.free(items);
        }
        for (snap.requests) |req| {
            items[built] = .{
                .id = req.id,
                .handle = try std.fmt.allocPrint(allocator, "#{d}", .{req.numeric_id}),
                .reference = try std.fmt.allocPrint(allocator, "[[delegation:{s}]]", .{req.id}),
                .title = req.title,
                .cwd = req.cwd,
                .state = req.effective_state.shortLabel(),
                .model = req.model_name,
                .thinking = req.reasoning_effort,
                .recipient = req.recipient,
                .nextAction = req.next_action,
                .progress = if (req.waiting_reason.len > 0) req.waiting_reason else req.last_progress,
                .blocker = req.blocker_text,
                .childrenTotal = req.children_total,
                .childrenDone = req.children_done,
                .childrenNeedsYou = req.children_needs_you,
                .seen = req.seen,
            };
            built += 1;
        }
        return .{ .json = try std.json.Stringify.valueAlloc(allocator, items, .{}) };
    }

    fn handleDelegateOpen(self: *Orchestrator, allocator: Allocator, args: []const std.json.Value) error{OutOfMemory}!DelegationCallResult {
        if (args.len < 1 or args[0] != .string) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.open(idOrHandle) requires a string"), .is_type_error = true } };
        }
        const tr = (try self.store.snapshotTranscript(args[0].string)) orelse {
            return .{ .err = .{ .message = try allocator.dupe(u8, "delegation unavailable") } };
        };
        defer tr.deinit(allocator);
        _ = self.store.markSeen(tr.id) catch {};

        const Ev = struct {
            kind: []const u8,
            rev: u64,
            text: []const u8,
        };
        const evs = try allocator.alloc(Ev, tr.events.len);
        defer allocator.free(evs);
        for (tr.events, 0..) |ev, i| {
            evs[i] = .{ .kind = ev.kind.label(), .rev = ev.rev, .text = ev.text };
        }
        const handle = try std.fmt.allocPrint(allocator, "#{d}", .{tr.numeric_id});
        defer allocator.free(handle);
        const json = try std.json.Stringify.valueAlloc(allocator, .{
            .id = tr.id,
            .handle = handle,
            .title = tr.title,
            .state = tr.state.shortLabel(),
            .model = tr.model_name,
            .thinking = tr.reasoning_effort,
            .recipient = tr.recipient,
            .nextAction = tr.next_action,
            .isolation = @tagName(tr.isolation),
            .cwd = tr.cwd,
            .worktreePath = tr.worktree_path,
            .branchName = tr.branch_name,
            .rev = tr.rev,
            .ackRev = tr.ack_rev,
            .outcome = tr.outcome,
            .blocker = tr.blocker_text,
            .events = evs,
        }, .{});
        return .{ .json = json };
    }

    fn handleDelegateSteer(self: *Orchestrator, allocator: Allocator, args: []const std.json.Value) error{OutOfMemory}!DelegationCallResult {
        if (args.len < 2 or args[0] != .string or args[1] != .string) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.steer(idOrHandle, instruction) requires two strings"), .is_type_error = true } };
        }
        const receipt = self.store.steer(args[0].string, args[1].string) catch |err| {
            return .{ .err = .{ .message = try std.fmt.allocPrint(allocator, "steer failed: {s}", .{@errorName(err)}) } };
        };
        defer receipt.deinit(allocator);
        self.cancelActiveJob(receipt.id);
        self.signalWake();
        const text = try receipt.formatAlloc(allocator);
        defer allocator.free(text);
        return .{ .json = try std.json.Stringify.valueAlloc(allocator, .{
            .id = receipt.id,
            .rev = receipt.rev,
            .ackRev = receipt.ack_rev,
            .receipt = text,
        }, .{}) };
    }

    fn handleDelegateAnswer(self: *Orchestrator, allocator: Allocator, args: []const std.json.Value) error{OutOfMemory}!DelegationCallResult {
        if (args.len < 2 or args[0] != .string or args[1] != .string) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.answer(idOrHandle, response) requires two strings"), .is_type_error = true } };
        }
        _ = self;
        return .{ .err = .{ .message = try allocator.dupe(u8, "Only the user can answer a pending worker question. Ask them to use /answer in the composer.") } };
    }

    fn handleDelegateDone(self: *Orchestrator, allocator: Allocator, args: []const std.json.Value) error{OutOfMemory}!DelegationCallResult {
        if (args.len < 1 or args[0] != .string) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.done(idOrHandle) requires a string"), .is_type_error = true } };
        }
        const handled_id = self.store.markHandledByAgent(args[0].string) catch |err| {
            if (err == error.ReportRequired) {
                return .{ .err = .{ .message = try allocator.dupe(u8, "Report the result in your final response with its exact [[delegation:id]] reference; the Work bar updates after the report.") } };
            }
            return .{ .err = .{ .message = try std.fmt.allocPrint(allocator, "done failed: {s}", .{@errorName(err)}) } };
        };
        defer self.allocator.free(handled_id);
        self.signalWake();
        return .{ .json = try std.json.Stringify.valueAlloc(allocator, .{
            .ok = true,
            .id = handled_id,
            .state = "handled",
        }, .{}) };
    }

    fn handleDelegateCancel(self: *Orchestrator, allocator: Allocator, args: []const std.json.Value) error{OutOfMemory}!DelegationCallResult {
        if (args.len < 1 or args[0] != .string) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "delegate.cancel(idOrHandle) requires a string"), .is_type_error = true } };
        }
        const cancelled_id = self.cancelJob(args[0].string) catch |err| {
            return .{ .err = .{ .message = try std.fmt.allocPrint(allocator, "cancel failed: {s}", .{@errorName(err)}) } };
        };
        defer self.allocator.free(cancelled_id);
        return .{ .json = try std.json.Stringify.valueAlloc(allocator, .{
            .ok = true,
            .id = cancelled_id,
            .state = "failed",
        }, .{}) };
    }

    pub fn stepOnce(self: *Orchestrator) !bool {
        const snap = (try self.store.claimNextQueued()) orelse return false;
        defer snap.deinit(self.allocator);
        self.signalWake();

        self.runWorkSnapshot(snap) catch |err| {
            if (self.shutdown.load(.acquire)) return false;
            const msg = try std.fmt.allocPrint(self.allocator, "Worker failed ({s}).", .{@errorName(err)});
            defer self.allocator.free(msg);
            _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = msg });
        };
        self.signalWake();
        return true;
    }

    const PreparedWorktree = struct {
        dir: std.Io.Dir,
        path: []u8,
        branch: []u8,

        fn deinit(self: *PreparedWorktree, allocator: Allocator, io: Io) void {
            self.dir.close(io);
            allocator.free(self.path);
            allocator.free(self.branch);
        }
    };

    pub fn createForegroundJob(self: *Orchestrator, options: store_mod.CreateJobOptions) !store_mod.AuthorizedRef {
        var opts = options;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = opts.cwd orelse self.opts.default_cwd orelse ".";
        const launch_dir = self.opts.workspace orelse std.Io.Dir.cwd();
        const dir = launch_dir.openDir(self.io, cwd, .{}) catch {
            return error.DelegationTargetUnavailable;
        };
        defer dir.close(self.io);
        const path_len = dir.realPath(self.io, &path_buf) catch {
            return error.DelegationTargetUnresolved;
        };
        opts.cwd = path_buf[0..path_len];
        const project_dirs = try instructions.collectProjectDirs(self.allocator, self.io, opts.cwd.?);
        defer {
            for (project_dirs) |path| self.allocator.free(path);
            self.allocator.free(project_dirs);
        }
        var target = try store_mod.isolation.Target.fromPaths(project_dirs[0], opts.cwd.?);
        const git_marker = try std.fs.path.join(self.allocator, &.{ target.repo, ".git" });
        defer self.allocator.free(git_marker);
        const has_git = if (std.Io.Dir.cwd().access(self.io, git_marker, .{})) true else |err| switch (err) {
            error.FileNotFound => false,
            else => return err,
        };
        const head = if (has_git) try std.process.run(self.allocator, self.io, .{
            .argv = &.{ "git", "rev-parse", "--verify", "HEAD^{commit}" },
            .cwd = .{ .dir = dir },
            .environ_map = self.opts.environ_map,
        }) else null;
        defer if (head) |result| {
            self.allocator.free(result.stdout);
            self.allocator.free(result.stderr);
        };
        if (head) |result| {
            if (result.term == .exited and result.term.exited == 0) target.baseCommit = std.mem.trim(u8, result.stdout, "\r\n");
        }
        opts.target = target;
        const created = try self.store.createJob(opts);
        self.signalWake();
        return created;
    }

    fn prepareJobWorktree(self: *Orchestrator, snap: WorkSnapshot, target: ?std.Io.Dir) !?PreparedWorktree {
        switch (snap.isolation) {
            .shared, .readonly => return null,
            .container, .remote => return error.BoundaryUnavailable,
            .worktree => {},
        }
        const ws = target orelse return error.WorkspaceRequiredForWorktree;
        const state_dir = self.opts.assistant_dir orelse return error.AssistantDirectoryRequiredForWorktree;

        if (snap.worktree_path.len > 0) {
            const dir = try state_dir.openDir(self.io, snap.worktree_path, .{});
            errdefer dir.close(self.io);
            const path = try self.allocator.dupe(u8, snap.worktree_path);
            errdefer self.allocator.free(path);
            return .{
                .dir = dir,
                .path = path,
                .branch = try self.allocator.dupe(u8, snap.branch_name),
            };
        }

        const base_commit = if (snap.target) |value| value.baseCommit orelse return error.WorktreeBaseUnavailable else "HEAD";
        const generation = try self.store.beginBoundaryPrepare(snap.id, snap.rev);
        const worktrees = try state_dir.createDirPathOpen(self.io, "worktrees", .{ .permissions = .fromMode(0o700) });
        defer worktrees.close(self.io);
        var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
        const parent_len = try worktrees.realPath(self.io, &parent_buf);
        const path = try std.fs.path.join(self.allocator, &.{ parent_buf[0..parent_len], snap.id });
        errdefer self.allocator.free(path);
        const spawn_cwd: std.process.Child.Cwd = if (ws.handle != std.Io.Dir.cwd().handle) .{ .dir = ws } else .inherit;
        const branch = try self.chooseWorktreeBranch(spawn_cwd, snap.id);
        errdefer self.allocator.free(branch);

        const missing_path = if (worktrees.access(self.io, snap.id, .{})) false else |err| switch (err) {
            error.FileNotFound => true,
            else => return err,
        };
        var child = try std.process.spawn(self.io, .{
            .argv = if (missing_path and !std.mem.eql(u8, branch["simplex/".len..], snap.id))
                &.{ "git", "worktree", "add", "--force", "-b", branch, path, base_commit }
            else
                &.{ "git", "worktree", "add", "-b", branch, path, base_commit },
            .cwd = spawn_cwd,
            .environ_map = self.opts.environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(self.io);
        const term = try child.wait(self.io);
        if (term != .exited or term.exited != 0) return error.WorktreeCreateFailed;

        try self.store.setJobWorktree(snap.id, generation, path, branch);
        return .{
            .dir = try worktrees.openDir(self.io, snap.id, .{}),
            .path = path,
            .branch = branch,
        };
    }

    fn chooseWorktreeBranch(self: *Orchestrator, cwd: std.process.Child.Cwd, id: []const u8) ![]u8 {
        var suffix: usize = 1;
        while (true) : (suffix += 1) {
            const branch = if (suffix == 1)
                try std.fmt.allocPrint(self.allocator, "simplex/{s}", .{id})
            else
                try std.fmt.allocPrint(self.allocator, "simplex/{s}-{d}", .{ id, suffix });
            errdefer self.allocator.free(branch);
            const ref = try std.fmt.allocPrint(self.allocator, "refs/heads/{s}", .{branch});
            defer self.allocator.free(ref);
            var child = try std.process.spawn(self.io, .{
                .argv = &.{ "git", "show-ref", "--verify", "--quiet", ref },
                .cwd = cwd,
                .environ_map = self.opts.environ_map,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            });
            defer child.kill(self.io);
            const term = try child.wait(self.io);
            if (term != .exited) return error.WorktreeCreateFailed;
            switch (term.exited) {
                0 => self.allocator.free(branch),
                1 => return branch,
                else => return error.WorktreeCreateFailed,
            }
        }
    }

    fn sleepInterruptible(self: *Orchestrator, total_ms: u64, job_cancel: *std.atomic.Value(bool), job_id: []const u8, rev: u64) bool {
        var remaining = total_ms;
        while (remaining > 0) {
            if (self.shutdown.load(.acquire) or job_cancel.load(.acquire)) return false;
            if (!self.store.isRevCurrent(job_id, rev)) return false;
            const step: u64 = @min(remaining, 25);
            self.io.sleep(.fromMilliseconds(@intCast(step)), .awake) catch {};
            remaining -= step;
        }
        return !self.shutdown.load(.acquire) and !job_cancel.load(.acquire) and self.store.isRevCurrent(job_id, rev);
    }

    fn runWorkSnapshot(self: *Orchestrator, snap: WorkSnapshot) !void {
        var job_cancel = std.atomic.Value(bool).init(false);
        try self.registerActiveJob(snap.id, &job_cancel);
        defer self.unregisterActiveJob(&job_cancel);

        const target_dir = if (snap.cwd) |path| std.Io.Dir.cwd().openDir(self.io, path, .{}) catch {
            _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "The delegation's target directory is no longer accessible." });
            return;
        } else null;
        defer if (target_dir) |dir| dir.close(self.io);
        const target = target_dir orelse self.opts.workspace;
        const repo_dir = if (snap.repo_root) |root| std.Io.Dir.cwd().openDir(self.io, root, .{}) catch {
            _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "The delegation's repository is no longer accessible." });
            return;
        } else null;
        defer if (repo_dir) |dir| dir.close(self.io);

        var maybe_wt = self.prepareJobWorktree(snap, target) catch |err| {
            const msg = try std.fmt.allocPrint(self.allocator, "Worktree isolation setup failed ({s}).", .{@errorName(err)});
            defer self.allocator.free(msg);
            _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = msg });
            return;
        };
        defer if (maybe_wt) |*wt| wt.deinit(self.allocator, self.io);

        const worktree_subdir = if (maybe_wt != null and snap.repo_root != null and snap.cwd != null and snap.cwd.?.len > snap.repo_root.?.len)
            maybe_wt.?.dir.openDir(self.io, std.mem.trimStart(u8, snap.cwd.?[snap.repo_root.?.len..], "/"), .{}) catch {
                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "The target subdirectory does not exist in the managed worktree." });
                return;
            }
        else
            null;
        defer if (worktree_subdir) |dir| dir.close(self.io);
        const worker_workspace: ?std.Io.Dir = if (worktree_subdir) |dir| dir else if (maybe_wt) |wt| wt.dir else target;
        const effective_wt_path = if (maybe_wt) |wt| wt.path else snap.worktree_path;
        const effective_branch = if (maybe_wt) |wt| wt.branch else snap.branch_name;

        var messages: std.ArrayList(OwnedWorkerMessage) = .empty;
        defer {
            for (messages.items) |m| m.deinit(self.allocator);
            messages.deinit(self.allocator);
        }

        const global_dir = if (self.opts.environ_map) |env| try instructions.resolveGlobalDir(self.allocator, env) else null;
        defer if (global_dir) |path| self.allocator.free(path);
        var worker_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const worker_path = if (worker_workspace) |dir|
            worker_path_buf[0..try dir.realPath(self.io, &worker_path_buf)]
        else
            snap.cwd;
        const loaded = try instructions.loadForWorker(
            self.allocator,
            self.io,
            worker_system_prompt,
            worker_path,
            global_dir,
            self.opts.assistant_dir,
            self.opts.environ_map,
        );
        defer loaded.deinit(self.allocator);

        var job_mcp = if (snap.cwd) |cwd| try mcp_manager.Manager.init(
            self.allocator,
            self.io,
            try mcp_config.load(self.allocator, self.io, global_dir, snap.repo_root orelse cwd),
            null,
            self.opts.environ_map,
            worker_workspace,
        ) else null;
        defer if (job_mcp) |*mgr| mgr.deinit();
        if (job_mcp) |*m| m.blob_workspace = self.opts.assistant_dir;
        const mgr = if (job_mcp) |*m| m else self.opts.mcp;
        const inventory = if (mgr) |m| try m.formatPromptInventory(self.allocator) else null;
        defer if (inventory) |inv| self.allocator.free(inv);
        const prompt = loaded.system_prompt;
        try messages.append(self.allocator, .{
            .role = .system,
            .content = if (inventory) |inv| try std.fmt.allocPrint(self.allocator, "{s}\n\n{s}", .{ prompt, inv }) else try self.allocator.dupe(u8, prompt),
        });
        try messages.append(self.allocator, .{
            .role = .user,
            .content = try formatWorkerContext(self.allocator, snap, effective_wt_path, effective_branch),
        });

        var loop_guard = WorkerLoopGuard{};
        var overflow_compactions: usize = 0;
        var transient_retries: usize = 0;

        while (true) {
            if (self.shutdown.load(.acquire)) return;
            if (job_cancel.load(.acquire)) {
                if (self.store.isJobCancelledOrClosed(snap.id)) return;
                if (!self.store.isRevCurrent(snap.id, snap.rev)) {
                    _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .progress = "reconsidering" });
                }
                return;
            }
            if (!self.store.isRevCurrent(snap.id, snap.rev)) {
                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .progress = "reconsidering" });
                return;
            }

            if (totalWorkerBytes(messages.items) > default_proactive_compact_bytes) {
                _ = try compactWorkerMessages(self.allocator, &messages);
            }

            const wire = try self.allocator.alloc(Message, messages.items.len);
            defer self.allocator.free(wire);
            for (messages.items, 0..) |m, i| wire[i] = m.asWire();

            const step_effort = self.currentReasoningEffort();
            const effort_name: []const u8 = if (step_effort) |e| e.name() else "";
            const configured_model = try self.currentModelNameAlloc();
            defer self.allocator.free(configured_model);
            if (configured_model.len > 0 or effort_name.len > 0) {
                _ = self.store.setJobModel(snap.id, configured_model, effort_name) catch {};
            }
            const thinking_note = if (configured_model.len > 0 and effort_name.len > 0)
                try std.fmt.allocPrint(self.allocator, "Thinking ({s} · {s})…", .{ configured_model, effort_name })
            else if (configured_model.len > 0)
                try std.fmt.allocPrint(self.allocator, "Thinking ({s})…", .{configured_model})
            else if (effort_name.len > 0)
                try std.fmt.allocPrint(self.allocator, "Thinking ({s})…", .{effort_name})
            else
                try self.allocator.dupe(u8, "Thinking…");
            defer self.allocator.free(thinking_note);
            _ = self.store.heartbeat(snap.id, thinking_note) catch {};
            self.signalWake();

            var err_detail = provider_mod.ErrorDetail{};
            const resp = self.completeProviderBounded(snap, &job_cancel, .{
                .messages = wire,
                .tools = tools_mod.toolsForMode(.compact),
                .reasoning_effort = step_effort,
                .error_detail = &err_detail,
            }) catch |err| {
                if (self.shutdown.load(.acquire) or self.store.isJobCancelledOrClosed(snap.id)) return;
                if (!self.store.isRevCurrent(snap.id, snap.rev)) {
                    _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .progress = "reconsidering" });
                    return;
                }
                if (err == error.WorkerInterrupted) return;
                if (err == error.WorkerProviderTimeout) {
                    _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "Provider request timed out." });
                    return;
                }
                if ((err == error.Unavailable or err == error.RateLimited) and transient_retries < self.opts.max_transient_retries) {
                    transient_retries += 1;
                    const note = try std.fmt.allocPrint(
                        self.allocator,
                        "Transient provider error ({s}); retrying ({d}/{d})...",
                        .{ @errorName(err), transient_retries, self.opts.max_transient_retries },
                    );
                    defer self.allocator.free(note);
                    _ = self.store.appendEvent(snap.id, .status, note) catch {};
                    self.signalWake();
                    const shift: u6 = @intCast(@min(transient_retries - 1, 5));
                    const backoff_ms = self.opts.transient_retry_base_ms << shift;
                    if (!self.sleepInterruptible(backoff_ms, &job_cancel, snap.id, snap.rev)) {
                        if (self.shutdown.load(.acquire) or self.store.isJobCancelledOrClosed(snap.id)) return;
                        _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .progress = "reconsidering" });
                        return;
                    }
                    continue;
                }
                if (err == error.InvalidResponse and
                    overflow_compactions < max_worker_overflow_compactions and
                    looksLikeContextOverflow(err_detail.slice()) and
                    try compactWorkerMessages(self.allocator, &messages))
                {
                    overflow_compactions += 1;
                    _ = self.store.appendEvent(snap.id, .status, "Compacted earlier tool output after hitting context limit; continuing.") catch {};
                    self.signalWake();
                    continue;
                }
                const msg = if (err_detail.slice().len > 0)
                    try std.fmt.allocPrint(self.allocator, "Provider error ({s}): {s}", .{ @errorName(err), err_detail.slice() })
                else
                    try std.fmt.allocPrint(self.allocator, "Provider error: {s}", .{@errorName(err)});
                defer self.allocator.free(msg);
                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = msg });
                return;
            };
            defer resp.deinit(self.allocator);
            if (self.shutdown.load(.acquire) or self.store.isJobCancelledOrClosed(snap.id)) return;
            if (!self.store.isRevCurrent(snap.id, snap.rev)) {
                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .progress = "reconsidering" });
                return;
            }
            transient_retries = 0;
            if (resp.model.len > 0) {
                _ = self.store.setJobModel(snap.id, resp.model, effort_name) catch {};
            }

            if (resp.tool_calls.len == 0) {
                try self.applyPlainReply(snap, resp.text);
                return;
            }

            const trimmed_prose = std.mem.trim(u8, resp.text, " \t\r\n");
            if (trimmed_prose.len > 0) {
                _ = self.store.appendEvent(snap.id, .progress, utf8SafePrefix(trimmed_prose, 220)) catch {};
                self.signalWake();
            }

            const cloned_calls = try provider_mod.cloneToolCalls(self.allocator, resp.tool_calls);
            try messages.append(self.allocator, .{
                .role = .assistant,
                .content = try self.allocator.dupe(u8, resp.text),
                .tool_calls = cloned_calls,
            });

            var action_state = WorkerActionState{
                .allocator = self.allocator,
                .orchestrator = self,
                .job_id = snap.id,
                .captured_rev = snap.rev,
                .can_split = snap.can_split,
            };
            defer action_state.deinit();

            var host_obs = WorkerHostObserver{
                .allocator = self.allocator,
                .orchestrator = self,
                .job_id = snap.id,
            };

            for (resp.tool_calls) |tc| {
                if (!std.mem.eql(u8, tc.name, "codemode")) {
                    const err_out = "Only the codemode tool is available in background workers.";
                    const action = loop_guard.recordStep(.{
                        .call_hash = WorkerLoopGuard.hashCall(tc.name, tc.arguments),
                        .outcome_hash = WorkerLoopGuard.hashOutcome(true, err_out),
                    }, true);
                    if (action == .abort_js_error or action == .abort_repeat or action == .abort_oscillation) {
                        _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "Stopped after repeated invalid worker tool calls." });
                        return;
                    }
                    try messages.append(self.allocator, .{
                        .role = .tool,
                        .content = try self.allocator.dupe(u8, err_out),
                        .tool_call_id = try self.allocator.dupe(u8, tc.id),
                        .tool_name = try self.allocator.dupe(u8, tc.name),
                    });
                    continue;
                }
                const maybe_code = try codemode_mod.extractCodemodeCode(self.allocator, tc.arguments);
                if (maybe_code == null) {
                    const err_out = "Invalid codemode arguments: expected {\"code\": \"...\"}.";
                    const action = loop_guard.recordStep(.{
                        .call_hash = WorkerLoopGuard.hashCall(tc.name, tc.arguments),
                        .outcome_hash = WorkerLoopGuard.hashOutcome(true, err_out),
                    }, true);
                    if (action == .abort_js_error or action == .abort_repeat or action == .abort_oscillation) {
                        _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "Stopped after consecutive invalid codemode calls." });
                        return;
                    }
                    try messages.append(self.allocator, .{
                        .role = .tool,
                        .content = try self.allocator.dupe(u8, err_out),
                        .tool_call_id = try self.allocator.dupe(u8, tc.id),
                        .tool_name = try self.allocator.dupe(u8, tc.name),
                    });
                    continue;
                }
                const code = maybe_code.?;
                defer self.allocator.free(code);

                if (try extractCodemodeReasoning(self.allocator, tc.arguments)) |reason| {
                    defer self.allocator.free(reason);
                    const step_note = try std.fmt.allocPrint(self.allocator, "λ {s}", .{reason});
                    defer self.allocator.free(step_note);
                    _ = self.store.appendEvent(snap.id, .progress, step_note) catch {};
                    self.signalWake();
                } else {
                    _ = self.store.heartbeat(snap.id, null) catch {};
                }

                const exec_res = codemode_mod.execute(self.allocator, self.io, code, .{
                    .workspace = worker_workspace,
                    .recall_workspace = repo_dir orelse target,
                    .blob_workspace = self.opts.assistant_dir,
                    .environ_map = self.opts.environ_map,
                    .call_id = tc.id,
                    .cancelled = &job_cancel,
                    .observer = host_obs.observer(),
                    .mcp = mgr,
                    .delegation = action_state.bridge(),
                }) catch |err| {
                    if (self.shutdown.load(.acquire) or self.store.isJobCancelledOrClosed(snap.id)) return;
                    if (job_cancel.load(.acquire) and !self.store.isRevCurrent(snap.id, snap.rev)) {
                        _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .progress = "reconsidering" });
                        return;
                    }
                    const err_msg = try std.fmt.allocPrint(self.allocator, "codemode failed: {s}", .{@errorName(err)});
                    defer self.allocator.free(err_msg);
                    _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = err_msg });
                    return;
                };
                defer exec_res.deinit(self.allocator);

                if (self.shutdown.load(.acquire) or self.store.isJobCancelledOrClosed(snap.id)) return;
                if (job_cancel.load(.acquire)) {
                    if (!self.store.isRevCurrent(snap.id, snap.rev)) {
                        _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .progress = "reconsidering" });
                    }
                    return;
                }

                if (action_state.terminal_outcome) |term| {
                    try self.applyOwnedWorkerOutcome(snap, term);
                    return;
                }

                const guard_action = loop_guard.recordStep(.{
                    .call_hash = WorkerLoopGuard.hashCall(tc.name, tc.arguments),
                    .outcome_hash = WorkerLoopGuard.hashOutcome(exec_res.failed, exec_res.value),
                }, exec_res.failed);
                switch (guard_action) {
                    .abort_repeat => {
                        _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "Stopped after repeating the exact same tool call 6 times with identical results." });
                        return;
                    },
                    .abort_oscillation => {
                        _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "Stopped after oscillating between the same two tool calls without progress." });
                        return;
                    },
                    .abort_js_error => {
                        _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "Stopped after 8 consecutive codemode JavaScript errors without progress." });
                        return;
                    },
                    .nudge_repeat, .nudge_oscillation, .nudge_js_error => {
                        const nudge = switch (guard_action) {
                            .nudge_repeat => "\n[loop-guard] Exact same call repeated 3 times with identical output. Change approach or report what is blocking you.",
                            .nudge_oscillation => "\n[loop-guard] Alternating between the same two calls with identical output. Change strategy or report what is blocking you.",
                            .nudge_js_error => "\n[loop-guard] Consecutive JavaScript errors. Remember bash(), recall(), and mcp.*() return Promises (use await or Promise.all), readFile()/writeFile() are synchronous, and bash supports { stdin }.",
                            else => "",
                        };
                        try messages.append(self.allocator, .{
                            .role = .tool,
                            .content = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ exec_res.value, nudge }),
                            .tool_call_id = try self.allocator.dupe(u8, tc.id),
                            .tool_name = try self.allocator.dupe(u8, tc.name),
                        });
                    },
                    .none => {
                        try messages.append(self.allocator, .{
                            .role = .tool,
                            .content = try self.allocator.dupe(u8, exec_res.value),
                            .tool_call_id = try self.allocator.dupe(u8, tc.id),
                            .tool_name = try self.allocator.dupe(u8, tc.name),
                        });
                    },
                }
            }
        }
    }

    fn completeProviderBounded(
        self: *Orchestrator,
        snap: WorkSnapshot,
        job_cancel: *const std.atomic.Value(bool),
        request: provider_mod.ChatRequest,
    ) (provider_mod.ChatProvider.Error || error{ WorkerInterrupted, WorkerProviderTimeout, ConcurrencyUnavailable })!provider_mod.ChatResponse {
        const deadline = Io.Clock.awake.now(self.io).toMilliseconds() + self.opts.provider_request_timeout_ms;
        var done: Io.Event = .unset;
        var future = try self.io.concurrent(completeProvider, .{ self, request, &done });
        errdefer if (future.cancel(self.io)) |resp| resp.deinit(self.allocator) else |_| {};
        while (true) {
            if (self.shutdown.load(.acquire) or job_cancel.load(.acquire) or !self.store.isRevCurrent(snap.id, snap.rev)) {
                return error.WorkerInterrupted;
            }
            const left_ms = deadline - Io.Clock.awake.now(self.io).toMilliseconds();
            if (left_ms <= 0) return error.WorkerProviderTimeout;
            done.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@min(left_ms, 25)) } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return error.WorkerInterrupted,
            };
            return future.await(self.io);
        }
    }

    fn completeProvider(self: *Orchestrator, request: provider_mod.ChatRequest, done: *Io.Event) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
        defer done.set(self.io);
        if (self.serialize_provider_calls) {
            self.provider_mutex.lock(self.io) catch return error.Cancelled;
            defer self.provider_mutex.unlock(self.io);
            return self.opts.provider.complete(self.allocator, self.io, request);
        }
        self.provider_mutex.lockUncancelable(self.io);
        const provider = self.opts.provider;
        self.provider_mutex.unlock(self.io);
        return provider.complete(self.allocator, self.io, request);
    }

    fn currentReasoningEffort(self: *Orchestrator) ?provider_mod.ReasoningEffort {
        self.provider_mutex.lockUncancelable(self.io);
        defer self.provider_mutex.unlock(self.io);
        return self.opts.reasoning_effort;
    }

    fn applyOwnedWorkerOutcome(self: *Orchestrator, snap: WorkSnapshot, outcome: WorkerActionState.OwnedStepOutcome) !void {
        switch (outcome) {
            .finish => |text| {
                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .finish = text });
            },
            .question => |text| {
                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .question = text });
            },
            .split => |owned_specs| {
                const specs = try self.allocator.alloc(ChildSpec, owned_specs.len);
                defer self.allocator.free(specs);
                for (owned_specs, 0..) |os, i| {
                    specs[i] = .{
                        .title = os.title,
                        .goal = os.goal,
                        .next_action = os.next_action,
                    };
                }
                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .split = specs });
            },
        }
    }

    fn applyPlainReply(self: *Orchestrator, snap: WorkSnapshot, raw_text: []const u8) !void {
        const trimmed = std.mem.trim(u8, raw_text, " \t\r\n");
        if (trimmed.len == 0) {
            _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .failed = "Empty worker reply" });
            return;
        }

        if (std.mem.startsWith(u8, trimmed, "NEEDS_YOU:")) {
            const prompt = std.mem.trim(u8, trimmed["NEEDS_YOU:".len..], " \t\r\n");
            _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{
                .question = if (prompt.len > 0) prompt else trimmed,
            });
            return;
        }

        if (trimmed[0] == '{') {
            if (std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    const obj = parsed.value.object;
                    if (obj.get("action")) |act_val| {
                        if (act_val == .string) {
                            const act = act_val.string;
                            if (std.mem.eql(u8, act, "finish")) {
                                const text = if (obj.get("text")) |tv| if (tv == .string) tv.string else "" else "";
                                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .finish = if (text.len > 0) text else trimmed });
                                return;
                            }
                            if (std.mem.eql(u8, act, "question")) {
                                const text = if (obj.get("text")) |tv| if (tv == .string) tv.string else "" else "";
                                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .question = if (text.len > 0) text else trimmed });
                                return;
                            }
                            if (std.mem.eql(u8, act, "progress")) {
                                const text = if (obj.get("text")) |tv| if (tv == .string) tv.string else "" else "";
                                _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .progress = if (text.len > 0) text else trimmed });
                                return;
                            }
                            if (std.mem.eql(u8, act, "split") and snap.can_split) {
                                if (obj.get("tasks")) |tv| {
                                    if (tv == .array and tv.array.items.len > 0 and tv.array.items.len <= store_mod.max_children_per_split) {
                                        var specs = try self.allocator.alloc(ChildSpec, tv.array.items.len);
                                        defer self.allocator.free(specs);
                                        var ok = true;
                                        for (tv.array.items, 0..) |item, i| {
                                            if (item == .string and item.string.len > 0) {
                                                specs[i] = .{ .goal = item.string };
                                            } else {
                                                ok = false;
                                                break;
                                            }
                                        }
                                        if (ok) {
                                            _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .split = specs });
                                            return;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else |_| {}
        }

        _ = try self.store.applyStepOutcome(snap.id, snap.rev, .{ .finish = trimmed });
    }
};

fn formatWorkerContext(allocator: Allocator, snap: WorkSnapshot, worktree_path: []const u8, branch_name: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.print(allocator, "Delegation #{d} ({s}): {s}\n", .{ snap.numeric_id, snap.id, snap.title });
    try out.print(allocator, "Goal: {s}\n", .{snap.goal});
    try out.print(allocator, "Recipient: {s}", .{snap.recipient_kind.label()});
    if (snap.recipient_job_id) |rid| try out.print(allocator, " ({s})", .{rid});
    try out.print(allocator, "\nNext action: {s}\n", .{snap.next_action});
    if (snap.cwd) |cwd| try out.print(allocator, "Target directory: {s}\n", .{cwd});
    try out.print(allocator, "Isolation: {s}\n", .{@tagName(snap.isolation)});
    if (snap.isolation == .readonly) {
        try out.appendSlice(allocator, "Readonly isolation is advisory: do not modify repository files.\n");
    } else if (worktree_path.len > 0) {
        try out.print(allocator, "Managed worktree: {s} (branch {s}) — your cwd is already inside this isolated worktree.\n", .{ worktree_path, branch_name });
    }
    try out.print(allocator, "Revision: {d} · can_split={s}\n", .{ snap.rev, if (snap.can_split) "true" else "false" });

    if (snap.events.len > 0) {
        try out.appendSlice(allocator, "\nPublic event history:\n");
        const start = snap.events.len -| 24;
        for (snap.events[start..]) |ev| {
            try out.print(allocator, "- [{s}] {s}\n", .{ ev.kind.label(), ev.text });
        }
    }
    if (snap.child_outcomes.len > 0) {
        try out.appendSlice(allocator, "\nDelivered child results:\n");
        for (snap.child_outcomes) |co| {
            try out.print(allocator, "- {s}\n", .{co});
        }
    }
    return out.toOwnedSlice(allocator);
}

test "runner executes real codemode bash/readFile in background worker and wakes TUI pipe" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "trace.txt", .data = "cold_init_ms=860\nwarm_init_ms=42\n" });

    const code_args = "{\"code\":\"const txt = readFile('trace.txt'); delegate.progress('Parsed trace'); delegate.finish('Evidence: ' + txt.trim());\"}";
    const calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{
        .id = "call_1",
        .name = "codemode",
        .arguments = code_args,
    }};
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .tool_calls = &calls } },
    };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var orch = Orchestrator.initInMemory(allocator, io, .{
        .provider = scripted.chatProvider(),
        .workspace = tmp.dir,
    });
    defer orch.deinit();

    const job_ref = try orch.store.createJob(.{
        .title = "Diagnose cold starts",
        .goal = "Read trace.txt and summarize cold vs warm init",
    });
    defer job_ref.deinit(allocator);

    try std.testing.expect(try orch.stepOnce());

    const tr = (try orch.store.snapshotTranscript(job_ref.id)).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.ready, tr.state);
    try std.testing.expect(std.mem.indexOf(u8, tr.outcome, "cold_init_ms=860") != null);
    try std.testing.expect(std.mem.indexOf(u8, tr.outcome, "warm_init_ms=42") != null);

    var saw_progress = false;
    for (tr.events) |ev| {
        if (ev.kind == .progress and std.mem.indexOf(u8, ev.text, "Parsed trace") != null) saw_progress = true;
    }
    try std.testing.expect(saw_progress);
}

test "delegation worker finishes after more than sixteen model steps" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Scripted = provider_mod.ScriptedChatProvider;
    const progress_steps = 17;
    const outcome = "Finished all 17 checks.";

    var calls: [progress_steps][1]Scripted.ScriptedToolCall = undefined;
    var steps: [progress_steps + 1]Scripted.Step = undefined;
    inline for (0..progress_steps) |i| {
        calls[i] = .{.{
            .id = std.fmt.comptimePrint("call_{d}", .{i + 1}),
            .name = "codemode",
            .arguments = std.fmt.comptimePrint("{{\"code\":\"delegate.progress('Checked item {d}')\"}}", .{i + 1}),
        }};
        steps[i] = .{ .tool_calls = .{ .tool_calls = &calls[i] } };
    }
    steps[progress_steps] = .{ .reply = outcome };
    var scripted = Scripted.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var orch = Orchestrator.initInMemory(allocator, io, .{ .provider = scripted.chatProvider() });
    defer orch.deinit();
    const job = try orch.store.createJob(.{ .goal = "Check 17 items" });
    defer job.deinit(allocator);

    try std.testing.expect(try orch.stepOnce());

    const tr = (try orch.store.snapshotTranscript(job.id)).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqualStrings(outcome, tr.outcome);
    try std.testing.expectEqual(store_mod.JobState.ready, tr.state);
    try std.testing.expectEqual(@as(usize, 18), scripted.recordedCount());
}

test "delegate.start rejects invalid recipients and main-thread results queue foreground follow-ons" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &.{});
    defer scripted.deinit();
    var orch = Orchestrator.initInMemory(allocator, io, .{ .provider = scripted.chatProvider() });
    defer orch.deinit();

    var cancelled = std.atomic.Value(bool).init(false);
    const started = try codemode_mod.execute(allocator, io,
        \\for (const [options, expected] of [
        \\  [{ recipient: 'you' }, "unknown recipient 'you'"],
        \\  [{ recipient: 'Main thread' }, "unknown recipient 'Main thread'"],
        \\  [{ recipient: 'dlg_999' }, "unknown recipient 'dlg_999'"],
        \\  [{ recipient: 'job' }, 'requires recipientDelegationId'],
        \\  [{ recipientDelegationId: 'dlg_999' }, "unknown recipient 'dlg_999'"],
        \\  [{ recipient: 'main_thread', recipientDelegationId: 'dlg_999' }, 'use recipientDelegationId alone'],
        \\  [{ recipient: 42 }, 'recipient must be a string'],
        \\  [{ recipientDelegationId: null }, 'recipientDelegationId must be a delegation ID string'],
        \\]) {
        \\  try {
        \\    delegate.start({ goal: 'Must not be queued', ...options });
        \\    throw new Error('recipient unexpectedly accepted: ' + JSON.stringify(options));
        \\  } catch (e) {
        \\    if (!(e instanceof TypeError) || !e.message.includes(expected)) throw e;
        \\  }
        \\}
        \\if (delegate.list().length !== 0) throw new Error('invalid starts created delegations');
        \\const ready = delegate.start({ goal: 'Finish one', recipient: 'main_thread' });
        \\const recipient = delegate.list()[0].recipient;
        \\if (recipient !== 'main_thread' || delegate.open(ready.id).recipient !== recipient) {
        \\  throw new Error('delegate.list/open must expose the canonical recipient');
        \\}
        \\const failed = delegate.start({ goal: 'Fail another', recipient });
        \\return { ready: ready.id, failed: failed.id };
    , .{ .cancelled = &cancelled, .delegation = orch.foregroundBridge() });
    defer started.deinit(allocator);
    if (started.failed) std.debug.print("{s}\n", .{started.value});
    try std.testing.expect(!started.failed);
    const ids = try std.json.parseFromSlice(struct { ready: []const u8, failed: []const u8 }, allocator, started.value, .{});
    defer ids.deinit();

    const cases = [_]struct { id: []const u8, outcome: StepOutcome, state: store_mod.JobState, summary: []const u8 }{
        .{ .id = ids.value.ready, .outcome = .{ .finish = "Work complete" }, .state = .ready, .summary = "Work complete" },
        .{ .id = ids.value.failed, .outcome = .{ .failed = "Work failed" }, .state = .failed, .summary = "Work failed" },
    };
    for (cases) |case| {
        const work = (try orch.store.claimNextQueued()).?;
        defer work.deinit(allocator);
        try std.testing.expectEqualStrings(case.id, work.id);
        try std.testing.expectEqual(store_mod.StepApplyResult.applied, try orch.store.applyStepOutcome(work.id, work.rev, case.outcome));
    }
    const follow_ons = try orch.store.takePendingMainFollowOns();
    defer {
        for (follow_ons) |follow_on| follow_on.deinit(allocator);
        allocator.free(follow_ons);
    }
    try std.testing.expectEqual(cases.len, follow_ons.len);
    for (cases, follow_ons) |case, follow_on| {
        try std.testing.expectEqualStrings(case.id, follow_on.id);
        try std.testing.expectEqual(case.state, follow_on.state);
        try std.testing.expectEqualStrings(case.summary, follow_on.summary_text);
    }
}

test "delegate.start routes to existing recipient IDs and list returns reusable recipient values" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &.{});
    defer scripted.deinit();
    var orch = Orchestrator.initInMemory(allocator, io, .{ .provider = scripted.chatProvider() });
    defer orch.deinit();

    var cancelled = std.atomic.Value(bool).init(false);
    const result = try codemode_mod.execute(allocator, io,
        \\const target = delegate.start({ goal: 'Target', recipient: 'main' });
        \\for (const [options, expected] of [
        \\  [{ recipient: target.id }, target.id],
        \\  [{ recipientDelegationId: target.id }, target.id],
        \\  [{ recipient: 'delegation', recipientDelegationId: target.id }, target.id],
        \\  [{ recipient: 'job', recipientJobId: target.id }, target.id],
        \\  [{ recipient: 'user' }, 'user'],
        \\]) {
        \\  const job = delegate.start({ goal: 'Produce evidence', ...options });
        \\  const entry = delegate.list().find((entry) => entry.id === job.id);
        \\  if (entry.recipient !== expected) throw new Error('wrong recipient: ' + entry.recipient);
        \\}
        \\return delegate.open(target.id).recipient;
    , .{ .cancelled = &cancelled, .delegation = orch.foregroundBridge() });
    defer result.deinit(allocator);
    if (result.failed) std.debug.print("{s}\n", .{result.value});
    try std.testing.expect(!result.failed);
    try std.testing.expectEqualStrings("main_thread", result.value);
}

test "runner executes 100-child fan-out, routes sibling evidence silently, and foreground codemode uses delegate.*" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var split_buf: std.ArrayList(u8) = .empty;
    defer split_buf.deinit(allocator);
    try split_buf.appendSlice(allocator, "{\"action\":\"split\",\"tasks\":[");
    for (0..100) |i| {
        if (i > 0) try split_buf.append(allocator, ',');
        try split_buf.print(allocator, "\"pkg-{d}\"", .{i + 1});
    }
    try split_buf.appendSlice(allocator, "]}");

    var steps: [102]provider_mod.ScriptedChatProvider.Step = undefined;
    steps[0] = .{ .reply = split_buf.items };
    for (1..101) |i| steps[i] = .{ .reply = "clean" };
    steps[101] = .{ .reply = "All 100 packages passed checks." };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var orch = Orchestrator.initInMemory(allocator, io, .{
        .provider = scripted.chatProvider(),
    });
    defer orch.deinit();

    var cancelled = std.atomic.Value(bool).init(false);
    const start_res = try codemode_mod.execute(allocator, io, "return delegate.start({ title: 'Package checks', goal: 'Check 100 packages' });", .{
        .cancelled = &cancelled,
        .delegation = orch.foregroundBridge(),
    });
    defer start_res.deinit(allocator);
    try std.testing.expect(!start_res.failed);
    try std.testing.expect(std.mem.indexOf(u8, start_res.value, "dlg_1") != null);

    while (try orch.stepOnce()) {}

    const snap = try orch.store.summarySnapshot();
    defer snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), snap.requests.len);
    try std.testing.expectEqual(@as(usize, 100), snap.requests[0].children_total);
    try std.testing.expectEqual(@as(usize, 100), snap.requests[0].children_done);
    try std.testing.expectEqual(store_mod.JobState.ready, snap.requests[0].effective_state);
    try std.testing.expect(std.mem.indexOf(u8, snap.requests[0].outcome, "All 100 packages passed") != null);

    const follow_ons = try orch.store.takePendingMainFollowOns();
    defer {
        for (follow_ons) |f| f.deinit(allocator);
        allocator.free(follow_ons);
    }
    try std.testing.expectEqual(@as(usize, 1), follow_ons.len);
    try std.testing.expectEqualStrings("dlg_1", follow_ons[0].id);
}

test "runner discards stale pre-steer work in real background thread and delivers revised scope after acknowledgement" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const SlowThenFast = struct {
        io: Io,
        started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        call_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn complete(
            ptr: *anyopaque,
            alloc: Allocator,
            call_io: Io,
            request: provider_mod.ChatRequest,
        ) ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const n = self.call_count.fetchAdd(1, .acq_rel);
            if (n == 0) {
                self.started.store(true, .release);
                while (!self.release.load(.acquire)) {
                    call_io.sleep(.fromMilliseconds(10), .awake) catch {};
                }
                return .{
                    .model = try alloc.dupe(u8, "test"),
                    .text = try alloc.dupe(u8, "stale macOS+Linux result"),
                };
            }
            var saw_linux_only = false;
            for (request.messages) |m| {
                if (std.mem.indexOf(u8, m.content, "Linux only") != null) saw_linux_only = true;
            }
            return .{
                .model = try alloc.dupe(u8, "test"),
                .text = try alloc.dupe(u8, if (saw_linux_only) "Revised Linux-only trace ready" else "wrong scope"),
            };
        }

        const vtable = ChatProvider.VTable{ .complete = complete };

        fn chatProvider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var prov = SlowThenFast{ .io = io };
    var orch = Orchestrator.initInMemory(allocator, io, .{
        .provider = prov.chatProvider(),
        .max_workers = 1,
    });
    defer orch.deinit();

    const ref = try orch.store.createJob(.{
        .title = "Investigate cold starts",
        .goal = "Investigate cold starts across platforms",
    });
    defer ref.deinit(allocator);

    try orch.startWorkers();

    const wait_start = std.Io.Clock.awake.now(io).toMilliseconds();
    while (!prov.started.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() - wait_start > 5000) return error.TimedOut;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    const receipt = try orch.store.steer(ref.id, "Linux only");
    defer receipt.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), receipt.rev);
    try std.testing.expectEqual(@as(u64, 0), receipt.ack_rev);

    prov.release.store(true, .release);

    const wait_done = std.Io.Clock.awake.now(io).toMilliseconds();
    while (true) {
        const tr = (try orch.store.snapshotTranscript(ref.id)).?;
        defer tr.deinit(allocator);
        if (tr.state == .ready) {
            try std.testing.expectEqual(@as(u64, 1), tr.ack_rev);
            try std.testing.expectEqualStrings("Revised Linux-only trace ready", tr.outcome);
            try std.testing.expect(std.mem.indexOf(u8, tr.outcome, "stale") == null);
            break;
        }
        if (std.Io.Clock.awake.now(io).toMilliseconds() - wait_done > 5000) return error.TimedOut;
        io.sleep(.fromMilliseconds(15), .awake) catch {};
    }

    orch.stopWorkers();
}

test "runner records live bash and reasoning progress events via HostObserver during worker execution" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{
        .id = "c1",
        .name = "codemode",
        .arguments = "{\"reasoning\":\"Check current workspace\",\"code\":\"const r = await bash('echo hello-worker'); return r.stdout.trim();\"}",
    }};
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .tool_calls = &calls } },
        .{ .reply = "Checked workspace cleanly." },
    };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var orch = Orchestrator.initInMemory(allocator, io, .{
        .provider = scripted.chatProvider(),
        .workspace = tmp.dir,
    });
    defer orch.deinit();

    const ref = try orch.store.createJob(.{
        .title = "Check workspace",
        .goal = "Run echo in workspace",
    });
    defer ref.deinit(allocator);

    try std.testing.expect(try orch.stepOnce());

    const tr = (try orch.store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);
    var saw_reason = false;
    var saw_bash = false;
    for (tr.events) |ev| {
        if (ev.kind == .progress and std.mem.indexOf(u8, ev.text, "λ Check current workspace") != null) saw_reason = true;
        if (ev.kind == .progress and std.mem.indexOf(u8, ev.text, "$ echo hello-worker") != null) saw_bash = true;
    }
    try std.testing.expect(saw_reason);
    try std.testing.expect(saw_bash);
}

test "runner WorkerLoopGuard nudges at 3 repeats and aborts a stuck 6-repeat worker cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const repeat_call = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{
        .id = "c_rep",
        .name = "codemode",
        .arguments = "{\"code\":\"return 'same-result';\"}",
    }};
    var steps: [6]provider_mod.ScriptedChatProvider.Step = undefined;
    for (0..6) |i| steps[i] = .{ .tool_calls = .{ .tool_calls = &repeat_call } };

    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var orch = Orchestrator.initInMemory(allocator, io, .{
        .provider = scripted.chatProvider(),
    });
    defer orch.deinit();

    const ref = try orch.store.createJob(.{ .title = "Stuck task", .goal = "Loop forever" });
    defer ref.deinit(allocator);
    try std.testing.expect(try orch.stepOnce());

    const tr = (try orch.store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.failed, tr.state);
    try std.testing.expect(std.mem.indexOf(u8, tr.outcome, "6 times") != null);
}

test "runner compacts large earlier tool outputs after context-overflow error and completes cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const OverflowProvider = struct {
        calls: usize = 0,

        fn complete(
            ptr: *anyopaque,
            alloc: Allocator,
            _: Io,
            request: provider_mod.ChatRequest,
        ) ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            if (self.calls == 1) {
                const args = "{\"code\":\"return 'x'.repeat(2048);\"}";
                const tcs = try alloc.alloc(provider_mod.ToolCall, 1);
                tcs[0] = .{
                    .id = try alloc.dupe(u8, "c1"),
                    .name = try alloc.dupe(u8, "codemode"),
                    .arguments = try alloc.dupe(u8, args),
                };
                return .{
                    .model = try alloc.dupe(u8, "ov"),
                    .text = try alloc.dupe(u8, ""),
                    .tool_calls = tcs,
                };
            }
            if (self.calls == 2) {
                const args = "{\"code\":\"return 'step2';\"}";
                const tcs = try alloc.alloc(provider_mod.ToolCall, 1);
                tcs[0] = .{
                    .id = try alloc.dupe(u8, "c2"),
                    .name = try alloc.dupe(u8, "codemode"),
                    .arguments = try alloc.dupe(u8, args),
                };
                return .{
                    .model = try alloc.dupe(u8, "ov"),
                    .text = try alloc.dupe(u8, ""),
                    .tool_calls = tcs,
                };
            }
            if (self.calls == 3) {
                if (request.error_detail) |ed| ed.set("maximum context length exceeded");
                return error.InvalidResponse;
            }
            var saw_compacted = false;
            for (request.messages) |m| {
                if (std.mem.indexOf(u8, m.content, "[compacted ") != null) saw_compacted = true;
            }
            return .{
                .model = try alloc.dupe(u8, "ov"),
                .text = try alloc.dupe(u8, if (saw_compacted) "Recovered after compaction" else "not compacted"),
            };
        }

        const vtable = ChatProvider.VTable{ .complete = complete };
        fn chatProvider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var prov = OverflowProvider{};
    var orch = Orchestrator.initInMemory(allocator, io, .{
        .provider = prov.chatProvider(),
    });
    defer orch.deinit();

    const ref = try orch.store.createJob(.{ .title = "Long task", .goal = "Large output" });
    defer ref.deinit(allocator);
    try std.testing.expect(try orch.stepOnce());

    const tr = (try orch.store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.ready, tr.state);
    try std.testing.expectEqualStrings("Recovered after compaction", tr.outcome);
}

test "worker retries transient Unavailable and RateLimited provider errors before succeeding" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .err = error.Unavailable },
        .{ .err = error.RateLimited },
        .{ .reply = "Recovered after transient provider errors." },
    };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var orch = Orchestrator.initInMemory(allocator, io, .{
        .provider = scripted.chatProvider(),
        .max_transient_retries = 3,
        .transient_retry_base_ms = 1,
    });
    defer orch.deinit();

    const ref = try orch.store.createJob(.{ .title = "Transient retry", .goal = "Survive hiccups" });
    defer ref.deinit(allocator);

    try std.testing.expect(try orch.stepOnce());
    const tr = (try orch.store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.ready, tr.state);
    try std.testing.expectEqualStrings("Recovered after transient provider errors.", tr.outcome);

    var retry_notes: usize = 0;
    for (tr.events) |ev| {
        if (ev.kind == .status and std.mem.indexOf(u8, ev.text, "retrying") != null) retry_notes += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), retry_notes);
}

test "silent provider stream reports a timeout and frees the worker before contact goes stale" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const chatgpt_mod = @import("../providers/chatgpt_provider.zig");

    const Backend = struct {
        saw_request: std.atomic.Value(bool) = .init(false),
        saw_eof: std.atomic.Value(bool) = .init(false),

        fn serve(self: *@This(), server: *Io.net.Server, io_: Io) Io.Cancelable!void {
            const stream = server.accept(io_) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
            defer stream.close(io_);
            var read_buf: [4096]u8 = undefined;
            var write_buf: [256]u8 = undefined;
            var reader = stream.reader(io_, &read_buf);
            var writer = stream.writer(io_, &write_buf);
            var http = std.http.Server.init(&reader.interface, &writer.interface);
            var request = http.receiveHead() catch return;
            var body_buf: [1024]u8 = undefined;
            _ = request.readerExpectNone(&body_buf).discardRemaining() catch return;

            writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n") catch return;
            writer.interface.flush() catch return;
            self.saw_request.store(true, .release);
            if (reader.interface.takeByte()) |_| {} else |err| {
                if (err == error.EndOfStream) self.saw_eof.store(true, .release);
            }
        }
    };
    var server = try (try Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
    defer server.deinit(io);
    var backend = Backend{};

    var endpoint_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "http://127.0.0.1:{d}/responses", .{server.socket.address.getPort()});
    var provider = chatgpt_mod.ChatGptProvider.init(allocator, .{
        .endpoint = endpoint,
        .model = "test",
    }, .{
        .access_token = try allocator.dupe(u8, "test-token"),
        .refresh_token = try allocator.dupe(u8, "test-refresh"),
        .expires_at_ms = Io.Clock.real.now(io).toMilliseconds() + 3_600_000,
        .account_id = null,
    });
    defer provider.deinit();

    const replies = [_]provider_mod.ScriptedChatProvider.Step{.{ .reply = "Next job succeeded." }};
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "test", &replies);
    defer scripted.deinit();
    var orch = Orchestrator.initInMemory(allocator, io, .{
        .provider = provider.chatProvider(),
        .max_workers = 1,
        .stale_contact_ms = 3000,
        .provider_request_timeout_ms = 750,
    });
    defer orch.deinit();
    var serving = try io.concurrent(Backend.serve, .{ &backend, &server, io });
    defer serving.cancel(io) catch {};
    const first = try orch.store.createJob(.{ .title = "Stalled", .goal = "Wait for provider" });
    defer first.deinit(allocator);
    try orch.startWorkers();

    const deadline = Io.Clock.awake.now(io).toMilliseconds() + 5000;
    while (true) {
        _ = try orch.sweepStaleJobs();
        const tr = (try orch.store.snapshotTranscript(first.id)).?;
        defer tr.deinit(allocator);
        if (tr.state != .running and tr.state != .queued) {
            try std.testing.expect(backend.saw_request.load(.acquire));
            try std.testing.expectEqual(store_mod.JobState.failed, tr.state);
            try std.testing.expectEqualStrings("Provider request timed out.", tr.outcome);
            break;
        }
        if (Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.TimedOut;
        try io.sleep(.fromMilliseconds(10), .awake);
    }

    while (!backend.saw_eof.load(.acquire)) {
        if (Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.TimedOut;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    orch.setProvider(scripted.chatProvider());
    const next = try orch.store.createJob(.{ .title = "Next job", .goal = "Use same worker" });
    defer next.deinit(allocator);
    const next_deadline = Io.Clock.awake.now(io).toMilliseconds() + 5000;
    while (true) {
        const tr = (try orch.store.snapshotTranscript(next.id)).?;
        defer tr.deinit(allocator);
        if (tr.state == .ready) {
            try std.testing.expectEqualStrings("Next job succeeded.", tr.outcome);
            break;
        }
        if (Io.Clock.awake.now(io).toMilliseconds() >= next_deadline) return error.TimedOut;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "per-job cancelJob aborts an in-flight bash command promptly without hanging" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{
        .id = "sleep_call",
        .name = "codemode",
        .arguments = "{\"code\":\"await bash('touch started.flag && sleep 30'); return 'finished';\"}",
    }};
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .tool_calls = &calls } },
        .{ .reply = "Should never reach here" },
    };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var orch = Orchestrator.initInMemory(allocator, io, .{
        .provider = scripted.chatProvider(),
        .workspace = tmp.dir,
        .max_workers = 1,
    });
    defer orch.deinit();

    const ref = try orch.store.createJob(.{ .title = "Long bash", .goal = "Sleep 30s" });
    defer ref.deinit(allocator);

    try orch.startWorkers();
    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    while (true) {
        if (tmp.dir.openFile(io, "started.flag", .{})) |f| {
            f.close(io);
            break;
        } else |_| {}
        if (std.Io.Clock.awake.now(io).toMilliseconds() - t0 > 5000) return error.TimedOut;
        try io.sleep(.fromMilliseconds(15), .awake);
    }

    const cancelled_id = try orch.cancelJob("#1");
    defer allocator.free(cancelled_id);
    try std.testing.expectEqualStrings(ref.id, cancelled_id);

    const cancel_t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    orch.stopWorkers();
    const cancel_elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - cancel_t0;
    try std.testing.expect(cancel_elapsed < 5000);

    const tr = (try orch.store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.failed, tr.state);
    try std.testing.expectEqualStrings("Cancelled.", tr.outcome);
}

test "worktree isolation runs worker inside a dedicated git worktree without polluting parent checkout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const init_cmds = [_][]const []const u8{
        &.{ "git", "init" },
        &.{ "git", "config", "user.email", "test@simplex.local" },
        &.{ "git", "config", "user.name", "Simplex Test" },
    };
    for (init_cmds) |argv| {
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .dir = tmp.dir },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const term = try child.wait(io);
        try std.testing.expect(term == .exited and term.exited == 0);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "base\n" });
    const commit_cmds = [_][]const []const u8{
        &.{ "git", "add", "README.md" },
        &.{ "git", "commit", "-m", "initial" },
    };
    for (commit_cmds) |argv| {
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .dir = tmp.dir },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const term = try child.wait(io);
        try std.testing.expect(term == .exited and term.exited == 0);
    }

    const calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{
        .id = "wt_call",
        .name = "codemode",
        .arguments = "{\"code\":\"writeFile('wt_only.txt', 'isolated'); delegate.finish('branch=' + (await bash('git rev-parse --abbrev-ref HEAD')).stdout.trim());\"}",
    }};
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .tool_calls = &calls } },
    };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    const state = try tmp.dir.createDirPathOpen(io, "assistant", .{});
    defer state.close(io);
    var orch = Orchestrator.initInMemory(allocator, io, .{
        .assistant_dir = state,
        .provider = scripted.chatProvider(),
        .workspace = tmp.dir,
    });
    defer orch.deinit();

    const ref = try orch.createForegroundJob(.{
        .title = "Isolated edit",
        .goal = "Write wt_only.txt in worktree",
        .isolation = .worktree,
    });
    defer ref.deinit(allocator);

    const newer = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "rm", "README.md" },
        .cwd = .{ .dir = tmp.dir },
    });
    defer allocator.free(newer.stdout);
    defer allocator.free(newer.stderr);
    try std.testing.expect(newer.term == .exited and newer.term.exited == 0);
    const commit = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "commit", "-m", "Remove README" },
        .cwd = .{ .dir = tmp.dir },
    });
    defer allocator.free(commit.stdout);
    defer allocator.free(commit.stderr);
    try std.testing.expect(commit.term == .exited and commit.term.exited == 0);

    try std.testing.expect(try orch.stepOnce());
    const tr = (try orch.store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.ready, tr.state);
    try std.testing.expectEqualStrings("simplex/dlg_1", tr.branch_name);
    try std.testing.expect(std.mem.endsWith(u8, tr.worktree_path, "/assistant/worktrees/dlg_1"));
    try std.testing.expectEqualStrings("branch=simplex/dlg_1", tr.outcome);

    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, "wt_only.txt", .{}));
    const isolated_data = try tmp.dir.readFileAlloc(io, "assistant/worktrees/dlg_1/wt_only.txt", allocator, .limited(64));
    defer allocator.free(isolated_data);
    try std.testing.expectEqualStrings("isolated", isolated_data);
    const original_readme = try tmp.dir.readFileAlloc(io, "assistant/worktrees/dlg_1/README.md", allocator, .limited(64));
    defer allocator.free(original_readme);
    try std.testing.expectEqualStrings("base\n", original_readme);
}

test "worktree setup after a state reset skips occupied branch names without moving old refs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.createDirPathOpen(io, "repo", .{});
    defer repo.close(io);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const old_path = try std.fs.path.join(allocator, &.{ root, "state", "worktrees", "dlg_1" });
    defer allocator.free(old_path);

    const Git = struct {
        fn run(dir: std.Io.Dir, argv: []const []const u8) ![]u8 {
            const output = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
            defer std.testing.allocator.free(output.stderr);
            errdefer std.testing.allocator.free(output.stdout);
            try std.testing.expect(output.term == .exited and output.term.exited == 0);
            return output.stdout;
        }
    };
    const init_commands = [_][]const []const u8{
        &.{ "git", "init" },
        &.{ "git", "-c", "user.name=Simplex Test", "-c", "user.email=test@simplex.local", "commit", "--allow-empty", "-m", "old" },
        &.{ "git", "worktree", "add", "-b", "simplex/dlg_1", old_path },
        &.{ "git", "branch", "simplex/dlg_1-2" },
        &.{ "git", "-c", "user.name=Simplex Test", "-c", "user.email=test@simplex.local", "commit", "--allow-empty", "-m", "new" },
    };
    for (init_commands) |argv| allocator.free(try Git.run(repo, argv));
    const old_oid = try Git.run(repo, &.{ "git", "rev-parse", "refs/heads/simplex/dlg_1" });
    defer allocator.free(old_oid);
    try tmp.dir.deleteTree(io, "state");

    const state = try tmp.dir.createDirPathOpen(io, "state", .{});
    defer state.close(io);
    const steps = [_]provider_mod.ScriptedChatProvider.Step{.{ .reply = "Finished after reset." }};
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker", &steps);
    defer scripted.deinit();
    var orch = Orchestrator.initInMemory(allocator, io, .{ .assistant_dir = state, .provider = scripted.chatProvider(), .workspace = repo });
    defer orch.deinit();
    const ref = try orch.store.createJob(.{ .goal = "Resume work after reset", .isolation = .worktree });
    defer ref.deinit(allocator);
    try std.testing.expect(try orch.stepOnce());
    const transcript = (try orch.store.snapshotTranscript(ref.id)).?;
    defer transcript.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.ready, transcript.state);
    try std.testing.expectEqualStrings(old_path, transcript.worktree_path);
    try std.testing.expectEqualStrings("simplex/dlg_1-3", transcript.branch_name);
    const preserved = try Git.run(repo, &.{ "git", "rev-parse", "refs/heads/simplex/dlg_1" });
    defer allocator.free(preserved);
    try std.testing.expectEqualStrings(old_oid, preserved);
    const checkout = try state.openDir(io, "worktrees/dlg_1", .{});
    defer checkout.close(io);
    const checkout_branch = try Git.run(checkout, &.{ "git", "symbolic-ref", "HEAD" });
    defer allocator.free(checkout_branch);
    try std.testing.expectEqualStrings("refs/heads/simplex/dlg_1-3\n", checkout_branch);
}

test "delegate.done clears contact_lost jobs while still refusing ready jobs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const steps = [_]provider_mod.ScriptedChatProvider.Step{.{ .reply = "Finished cleanly." }};
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var orch = Orchestrator.initInMemory(allocator, io, .{ .provider = scripted.chatProvider() });
    defer orch.deinit();

    const lost_ref = try orch.store.createJob(.{ .title = "Lost worker", .goal = "Stall" });
    defer lost_ref.deinit(allocator);
    const claimed = (try orch.store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    try io.sleep(.fromMilliseconds(2), .awake);
    const stale = try orch.store.markStaleRunningJobs(1);
    defer {
        for (stale) |id| allocator.free(id);
        allocator.free(stale);
    }
    try std.testing.expectEqual(@as(usize, 1), stale.len);

    const ready_ref = try orch.store.createJob(.{ .title = "Finished worker", .goal = "Finish" });
    defer ready_ref.deinit(allocator);
    try std.testing.expect(try orch.stepOnce());

    const bridge = orch.foregroundBridge();

    const done_lost_args = [_]std.json.Value{.{ .string = "#1" }};
    const done_lost = try bridge.onCall(bridge.ctx, allocator, "done", &done_lost_args);
    switch (done_lost) {
        .json => |buf| {
            defer allocator.free(buf);
            try std.testing.expect(std.mem.indexOf(u8, buf, "\"state\":\"handled\"") != null);
        },
        else => return error.TestUnexpectedResult,
    }

    const done_ready_args = [_]std.json.Value{.{ .string = "#2" }};
    const done_ready = try bridge.onCall(bridge.ctx, allocator, "done", &done_ready_args);
    switch (done_ready) {
        .err => |err_res| {
            defer allocator.free(err_res.message);
            try std.testing.expect(std.mem.indexOf(u8, err_res.message, "Report the result") != null);
        },
        else => return error.TestUnexpectedResult,
    }

    const snap = try orch.store.summarySnapshot();
    defer snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), snap.counts.contact_lost);
    try std.testing.expectEqual(@as(usize, 1), snap.counts.ready);
}
