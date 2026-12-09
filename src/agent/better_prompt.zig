const std = @import("std");
const acp_client = @import("../acp/client.zig");
const acp_turn = @import("../acp/turn.zig");
const chat_mod = @import("chat.zig");
const codemode_mod = @import("codemode.zig");
const provider_mod = @import("../providers/provider.zig");
const tools_mod = @import("tools.zig");
const turn_policy = @import("turn_policy.zig");
const WakePipe = @import("../tui/wake_pipe.zig").WakePipe;

const ChatProvider = provider_mod.ChatProvider;
const GuardAction = turn_policy.GuardAction;
const LoopGuard = turn_policy.LoopGuard;
const OwnedMessage = chat_mod.OwnedMessage;
const Session = chat_mod.Session;
const StepSig = turn_policy.StepSig;
const ToolCall = provider_mod.ToolCall;
const ToolDefinition = provider_mod.ToolDefinition;

pub const open_tag = "<improved-prompt>";
pub const close_tag = "</improved-prompt>";
pub const max_deepen_steps: usize = 16;
pub const default_provider_timeout_ms: i64 = 90_000;

pub const helper_instructions =
    \\First, without asking me anything, find and read the code, files, docs and logs this touches, so your answers rest on them. I want a deeper version of this task/plan request, not a bigger one. Before rewriting it: (1) say what a top professional in this field would do here that I'm not asking for; (2) name the rawest material they would start from instead of what has already been digested for me; (3) name the specific methods and tools they would use; (4) say what, other than you or me, would show the result is right. Then rewrite my prompt to ask for exactly that.
    \\
    \\## How to work
    \\
    \\1. Gather the raw material. Don't rely on summaries in the conversation when the source is reachable.
    \\   Keep every command quick; I'm waiting until you finish. Search the project and the paths the request names, not whole home, session-log or cache directories. Give any command that might be slow a timeout of 30 seconds or less, and when one times out, narrow it instead of retrying it.
    \\2. Answer (1) to (4) in a few lines each, using concrete facts from what you found: file names, counts, real names of components, commands and tools that exist here.
    \\3. Rewrite the prompt so it asks for exactly that: the deeper version, not a bigger one. Keep my goal and voice, put the concrete facts in, and say what proves the result is right. Write it as my own request, ready to send as is.
    \\
    \\Never carry the prompt out. Don't edit files, write files, start work, or launch anything; you only read and rewrite.
;

const return_instructions =
    \\## Return
    \\
    \\Give answers (1) to (4) in your reply, each starting a new line with its number, like "(1)". Then end it with the rewritten prompt, complete, between these two lines and nothing after them:
    \\
    \\<improved-prompt>
    \\the rewritten prompt
    \\</improved-prompt>
;

pub fn buildHelperTask(allocator: std.mem.Allocator, draft: []const u8) error{OutOfMemory}![]u8 {
    const trimmed = std.mem.trim(u8, draft, " \t\r\n");
    return std.fmt.allocPrint(
        allocator,
        "{s}\n\n## Prompt to deepen\n\n{s}\n\n{s}",
        .{ helper_instructions, trimmed, return_instructions },
    );
}

pub fn parseMarkedPrompt(reply: []const u8) ?[]const u8 {
    const end = std.mem.lastIndexOf(u8, reply, close_tag) orelse return null;
    const before = reply[0..end];

    var found_content_start: ?usize = null;
    var line_start: usize = 0;
    while (line_start <= before.len) {
        const nl_rel = std.mem.indexOfScalar(u8, before[line_start..], '\n');
        const line_end = if (nl_rel) |rel| line_start + rel else before.len;
        const line = std.mem.trimEnd(u8, before[line_start..line_end], "\r");
        if (std.mem.eql(u8, line, open_tag)) {
            found_content_start = if (nl_rel != null) line_end + 1 else before.len;
        }
        if (nl_rel == null) break;
        line_start = line_end + 1;
    }

    const content_start = found_content_start orelse return null;
    if (content_start > before.len) return null;
    const extracted = std.mem.trim(u8, before[content_start..], " \t\r\n");
    if (extracted.len == 0) return null;
    return extracted;
}

pub const Progress = struct {
    tool_count: usize = 0,
    activity: ?[]u8 = null,

    pub fn deinit(self: Progress, allocator: std.mem.Allocator) void {
        if (self.activity) |label| allocator.free(label);
    }
};

pub const Outcome = union(enum) {
    improved: struct {
        prompt: []u8,
        original_draft: []u8,
    },
    failed: struct {
        message: []u8,
        original_draft: []u8,
    },
    cancelled: struct {
        original_draft: []u8,
    },

    pub fn deinit(self: Outcome, allocator: std.mem.Allocator) void {
        switch (self) {
            .improved => |v| {
                allocator.free(v.prompt);
                allocator.free(v.original_draft);
            },
            .failed => |v| {
                allocator.free(v.message);
                allocator.free(v.original_draft);
            },
            .cancelled => |v| allocator.free(v.original_draft),
        }
    }
};

pub const PollResult = struct {
    progress_changed: bool = false,
    progress: Progress = .{},
    outcome: ?Outcome = null,

    pub fn deinit(self: PollResult, allocator: std.mem.Allocator) void {
        self.progress.deinit(allocator);
        if (self.outcome) |out| out.deinit(allocator);
    }
};

const RunResult = union(enum) {
    improved: []u8,
    failed: []u8,
    cancelled,

    fn deinit(self: RunResult, allocator: std.mem.Allocator) void {
        switch (self) {
            .improved => |text| allocator.free(text),
            .failed => |msg| allocator.free(msg),
            .cancelled => {},
        }
    }
};

const DeepenRun = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: ChatProvider,
    acp: ?*acp_client.AcpClient = null,
    system_prompt: ?[]u8 = null,
    tools: []const ToolDefinition = &.{},
    reasoning_effort: ?provider_mod.ReasoningEffort = null,
    environ_map: ?*const std.process.Environ.Map = null,
    workspace: ?std.Io.Dir = null,
    recall_workspace: ?std.Io.Dir = null,
    blob_workspace: ?std.Io.Dir = null,
    messages: []OwnedMessage = &.{},
    helper_task: []u8,
    notify_write_fd: std.posix.fd_t = -1,
    provider_timeout_ms: i64 = default_provider_timeout_ms,
    cancelled: std.atomic.Value(bool) = .init(false),
    completed: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    tool_count: usize = 0,
    latest_activity: ?[]u8 = null,
    progress_dirty: bool = false,
    last_error_detail: provider_mod.ErrorDetail = .{},
    result: ?RunResult = null,
    thread: std.Thread = undefined,

    fn deinit(self: *DeepenRun) void {
        if (self.system_prompt) |prompt| self.allocator.free(prompt);
        chat_mod.freeOwnedMessages(self.allocator, self.messages);
        self.allocator.free(self.helper_task);
        if (self.latest_activity) |label| self.allocator.free(label);
        if (self.result) |res| res.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn noteActivity(self: *DeepenRun, label: []const u8, increment_count: bool) void {
        const compact = compactActivityLabel(self.allocator, label) catch return;
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            if (increment_count) self.tool_count += 1;
            if (self.latest_activity) |old| self.allocator.free(old);
            self.latest_activity = compact;
            self.progress_dirty = true;
        }
        WakePipe.notifyFd(self.notify_write_fd);
    }

    fn onNestedToolStarted(ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self: *DeepenRun = @ptrCast(@alignCast(ctx));
        defer card.deinit(self.allocator);
        const label = if (card.command.len > 0) card.command else card.tool_name;
        self.noteActivity(label, true);
    }

    fn onNestedToolFinished(ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self: *DeepenRun = @ptrCast(@alignCast(ctx));
        card.deinit(self.allocator);
    }

    fn run(self: *DeepenRun) void {
        defer {
            self.completed.store(true, .release);
            WakePipe.notifyFd(self.notify_write_fd);
        }

        const outcome = if (self.acp) |acp|
            self.runAcpFork(acp)
        else
            self.runNativeFork();

        if (outcome) |improved| {
            self.result = .{ .improved = improved };
        } else |err| {
            if (err == error.Cancelled or self.cancelled.load(.acquire)) {
                self.result = .cancelled;
            } else {
                self.result = .{ .failed = self.formatFailureMessage(err) };
            }
        }
    }

    fn formatFailureMessage(self: *const DeepenRun, err: anyerror) []u8 {
        const detail = self.last_error_detail.slice();
        if (detail.len > 0) {
            return std.fmt.allocPrint(self.allocator, "Deepen failed: {s}", .{detail}) catch
                self.allocator.dupe(u8, "Deepen failed.") catch &.{};
        }
        const text: []const u8 = switch (err) {
            error.MissingMarkedPrompt => "Deepen failed: model reply did not include an <improved-prompt> block.",
            error.WorkerCapabilityUnavailable => "Prompt deepening in ACP mode requires the simplex-agent worker bridge; switch to a native provider or run from an installed simplex-agent binary.",
            error.Timeout => "Deepen timed out waiting for the model provider.",
            error.ConcurrencyUnavailable => "Deepen failed: bounded background execution is unavailable.",
            error.InvalidModel => "Deepen failed: ACP worker could not select the active model.",
            error.InvalidEffort => "Deepen failed: ACP worker could not select the active reasoning effort.",
            error.SpawnFailed => "Deepen failed: could not start the ACP worker process.",
            error.ServerExited => "Deepen failed: ACP worker exited before completing the rewrite.",
            error.StepLimitReached => "Deepen stopped after reaching the inspection step limit without returning a prompt.",
            error.Unauthorized => "Deepen failed: model provider authentication required.",
            error.RateLimited => "Deepen failed: model provider rate limited the request.",
            error.Unavailable => "Deepen failed: model provider unavailable.",
            error.InvalidResponse => "Deepen failed: invalid response from model provider.",
            error.OutOfMemory => "Deepen failed: out of memory.",
            else => "Deepen failed before completing the rewrite.",
        };
        return self.allocator.dupe(u8, text) catch &.{};
    }

    fn runNativeFork(self: *DeepenRun) ![]u8 {
        var working: std.ArrayList(OwnedMessage) = .empty;
        defer {
            for (working.items) |msg| msg.deinit(self.allocator);
            working.deinit(self.allocator);
        }

        try working.ensureTotalCapacity(self.allocator, self.messages.len + 1);
        for (self.messages) |msg| {
            try working.append(self.allocator, try msg.clone(self.allocator));
        }
        try working.append(
            self.allocator,
            try OwnedMessage.create(self.allocator, .user, try self.allocator.dupe(u8, self.helper_task), &.{}, null, null),
        );

        var used_ids: std.StringHashMapUnmanaged(void) = .empty;
        defer chat_mod.freeUsedCallIds(self.allocator, &used_ids);
        var loop_guard: LoopGuard = .{};
        var steps: usize = 0;

        while (true) {
            if (self.cancelled.load(.acquire)) return error.Cancelled;

            const wire = try chat_mod.toWireMessages(self.allocator, self.system_prompt, working.items);
            defer self.allocator.free(wire);

            self.last_error_detail.clear();
            var response = try self.completeProviderBounded(.{
                .messages = wire,
                .tools = self.tools,
                .reasoning_effort = self.reasoning_effort,
                .include_reasoning_summary = true,
                .error_detail = &self.last_error_detail,
            });
            defer response.deinit(self.allocator);

            if (self.cancelled.load(.acquire)) return error.Cancelled;

            if (response.tool_calls.len == 0) {
                const extracted = parseMarkedPrompt(response.text) orelse return error.MissingMarkedPrompt;
                return try self.allocator.dupe(u8, extracted);
            }

            if (steps >= max_deepen_steps) return error.StepLimitReached;
            steps += 1;

            try chat_mod.validateAndRecordCallIds(self.allocator, &used_ids, response.tool_calls);

            const calls_copy = try provider_mod.cloneToolCalls(self.allocator, response.tool_calls);
            errdefer provider_mod.freeToolCalls(self.allocator, calls_copy);
            const reasoning_copy = if (response.reasoning) |r| try self.allocator.dupe(u8, r) else null;
            errdefer if (reasoning_copy) |r| self.allocator.free(r);
            const assistant_msg = try OwnedMessage.createWithReasoning(
                self.allocator,
                .assistant,
                try self.allocator.dupe(u8, response.text),
                reasoning_copy,
                calls_copy,
                null,
                null,
            );
            try working.append(self.allocator, assistant_msg);

            const action = try self.dispatchForkToolCalls(&working, response.tool_calls, &loop_guard);
            if (action.abortMessage() != null) return error.StepLimitReached;
        }
    }

    fn dispatchForkToolCalls(
        self: *DeepenRun,
        working: *std.ArrayList(OwnedMessage),
        calls: []const ToolCall,
        loop_guard: *LoopGuard,
    ) !GuardAction {
        const first_call = calls[0];
        if (try chat_mod.codemodeValidationError(self.allocator, calls)) |err_json| {
            defer self.allocator.free(err_json);
            const sig = StepSig{
                .call_hash = LoopGuard.hashCall(first_call.name, first_call.arguments),
                .outcome_hash = LoopGuard.hashOutcome(true, err_json),
            };
            const action = loop_guard.recordStep(sig, true);
            try self.appendToolResult(working, first_call, err_json, action.nudgeText());
            for (calls[1..]) |call| {
                try self.appendToolResult(working, call, err_json, null);
            }
            return action;
        }

        if (std.mem.eql(u8, first_call.name, "park")) {
            const err_json = "{\"error\":\"park is unavailable while deepening a prompt; only inspect files and return the rewritten prompt\"}";
            try self.appendToolResult(working, first_call, err_json, null);
            return .none;
        }

        const code = (try codemode_mod.extractCodemodeCode(self.allocator, first_call.arguments)).?;
        defer self.allocator.free(code);

        self.noteActivity("inspecting workspace", false);

        const exec_res = try codemode_mod.execute(self.allocator, self.io, code, .{
            .inspection_only = true,
            .workspace = self.workspace,
            .recall_workspace = self.recall_workspace,
            .blob_workspace = self.blob_workspace,
            .environ_map = self.environ_map,
            .journal = null,
            .mcp = null,
            .delegation = null,
            .call_id = first_call.id,
            .cancelled = &self.cancelled,
            .observer = .{
                .ctx = self,
                .onToolStarted = DeepenRun.onNestedToolStarted,
                .onToolFinished = DeepenRun.onNestedToolFinished,
            },
        });
        defer exec_res.deinit(self.allocator);

        const output_json = try chat_mod.formatCodemodeToolOutput(self.allocator, exec_res);
        defer self.allocator.free(output_json);

        const sig = StepSig{
            .call_hash = LoopGuard.hashCall(first_call.name, code),
            .outcome_hash = LoopGuard.hashOutcome(exec_res.failed, output_json),
        };
        const action = loop_guard.recordStep(sig, exec_res.failed);
        try self.appendToolResult(working, first_call, output_json, action.nudgeText());
        return action;
    }

    fn appendToolResult(
        self: *DeepenRun,
        working: *std.ArrayList(OwnedMessage),
        call: ToolCall,
        output_json: []const u8,
        maybe_nudge: ?[]const u8,
    ) error{OutOfMemory}!void {
        const content = if (maybe_nudge) |nudge|
            try std.fmt.allocPrint(self.allocator, "{s}\n\n{s}", .{ output_json, nudge })
        else
            try self.allocator.dupe(u8, output_json);
        errdefer self.allocator.free(content);
        const call_id = try self.allocator.dupe(u8, call.id);
        errdefer self.allocator.free(call_id);
        const call_name = try self.allocator.dupe(u8, call.name);
        errdefer self.allocator.free(call_name);
        const msg = try OwnedMessage.create(self.allocator, .tool, content, &.{}, call_id, call_name);
        try working.append(self.allocator, msg);
    }

    fn completeProviderBounded(
        self: *DeepenRun,
        request: provider_mod.ChatRequest,
    ) (provider_mod.ChatProvider.Error || error{ Timeout, ConcurrencyUnavailable })!provider_mod.ChatResponse {
        const deadline_ms = std.Io.Clock.awake.now(self.io).toMilliseconds() + @max(self.provider_timeout_ms, 50);
        var done: std.Io.Event = .unset;
        var future = try self.io.concurrent(completeProviderTask, .{ self, request, &done });
        var joined = false;
        defer if (!joined) {
            if (future.cancel(self.io)) |resp| resp.deinit(self.allocator) else |_| {}
        };

        while (true) {
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            if (done.isSet()) break;
            const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (now_ms >= deadline_ms) return error.Timeout;
            const wait_ms = @min(deadline_ms - now_ms, 25);
            done.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(wait_ms) } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return error.Cancelled,
            };
        }
        joined = true;
        return future.await(self.io);
    }

    fn completeProviderTask(
        self: *DeepenRun,
        request: provider_mod.ChatRequest,
        done: *std.Io.Event,
    ) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
        defer done.set(self.io);
        return self.provider.complete(self.allocator, self.io, request);
    }

    fn runAcpFork(self: *DeepenRun, live_acp: *acp_client.AcpClient) ![]u8 {
        var ephemeral = try live_acp.initDeepenClient(.{
            .ctx = self,
            .onCall = DeepenRun.handleAcpCodemodeBridge,
        }, self.provider_timeout_ms);
        defer ephemeral.deinit();

        const full_prompt = try acp_turn.buildAcpPromptText(
            self.allocator,
            self.messages,
            0,
            self.helper_task,
            true,
        );
        defer self.allocator.free(full_prompt);

        const outcome = ephemeral.prompt(self.allocator, full_prompt, &self.cancelled, null) catch |err| {
            if (ephemeral.lastErrorMessage()) |detail| {
                self.last_error_detail.set(detail);
            }
            return switch (err) {
                error.Cancelled => error.Cancelled,
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidResponse => error.InvalidResponse,
                error.WorkerCapabilityUnavailable => error.WorkerCapabilityUnavailable,
                error.Timeout => error.Timeout,
                error.InvalidModel => error.InvalidModel,
                error.InvalidEffort => error.InvalidEffort,
                error.SpawnFailed => error.SpawnFailed,
                error.ServerExited => error.ServerExited,
                else => error.Unavailable,
            };
        };
        defer outcome.deinit(self.allocator);

        if (self.cancelled.load(.acquire) or std.mem.eql(u8, outcome.stop_reason, "cancelled")) {
            return error.Cancelled;
        }
        const extracted = parseMarkedPrompt(outcome.text) orelse return error.MissingMarkedPrompt;
        return try self.allocator.dupe(u8, extracted);
    }

    fn handleAcpCodemodeBridge(
        raw_ctx: *anyopaque,
        allocator: std.mem.Allocator,
        method: []const u8,
        args: []const std.json.Value,
    ) std.mem.Allocator.Error!codemode_mod.DelegationCallResult {
        const self: *DeepenRun = @ptrCast(@alignCast(raw_ctx));
        if (!std.mem.eql(u8, method, "codemode")) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "Only codemode inspection is available while deepening a prompt.") } };
        }
        const code = if (args.len > 0 and args[0] == .string) args[0].string else "";
        if (std.mem.trim(u8, code, " \t\r\n").len == 0) {
            return .{ .err = .{ .message = try allocator.dupe(u8, "Expected non-empty codemode script.") } };
        }
        self.noteActivity("inspecting workspace", false);
        const exec_res = codemode_mod.execute(allocator, self.io, code, .{
            .inspection_only = true,
            .workspace = self.workspace,
            .recall_workspace = self.recall_workspace,
            .blob_workspace = self.blob_workspace,
            .environ_map = self.environ_map,
            .journal = null,
            .mcp = null,
            .delegation = null,
            .cancelled = &self.cancelled,
            .observer = .{
                .ctx = self,
                .onToolStarted = DeepenRun.onNestedToolStarted,
                .onToolFinished = DeepenRun.onNestedToolFinished,
            },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cancelled => return .{ .err = .{ .message = try allocator.dupe(u8, "Prompt deepening cancelled.") } },
            else => return .{ .err = .{ .message = try allocator.dupe(u8, "Inspection failed.") } },
        };
        defer exec_res.deinit(allocator);
        if (exec_res.failed) {
            return .{ .err = .{ .message = try allocator.dupe(u8, exec_res.value) } };
        }
        return .{ .json = try allocator.dupe(u8, exec_res.value) };
    }
};

fn compactActivityLabel(allocator: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_space = true;
    for (raw) |byte| {
        if (out.items.len >= 48) break;
        if (byte == '\n' or byte == '\r' or byte == '\t' or byte == ' ') {
            if (!prev_space) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
        } else if (byte >= 32 and byte <= 126) {
            try out.append(allocator, byte);
            prev_space = false;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return out.toOwnedSlice(allocator);
}

pub const DeepenWorker = struct {
    active: ?*DeepenRun = null,
    original_draft: ?[]u8 = null,
    retired: std.ArrayList(*DeepenRun) = .empty,
    provider_timeout_ms: i64 = default_provider_timeout_ms,

    pub fn deinit(self: *DeepenWorker, allocator: std.mem.Allocator) void {
        if (self.active) |run| {
            run.cancelled.store(true, .release);
            run.thread.join();
            run.deinit();
            self.active = null;
        }
        if (self.original_draft) |draft| {
            allocator.free(draft);
            self.original_draft = null;
        }
        for (self.retired.items) |run| {
            run.cancelled.store(true, .release);
            run.thread.join();
            run.deinit();
        }
        self.retired.deinit(allocator);
    }

    pub fn isBusy(self: *const DeepenWorker) bool {
        return self.active != null;
    }

    pub fn hasOutstandingRuns(self: *const DeepenWorker) bool {
        return self.active != null or self.retired.items.len != 0;
    }

    pub fn start(
        self: *DeepenWorker,
        allocator: std.mem.Allocator,
        io: std.Io,
        session: *const Session,
        provider: ChatProvider,
        draft: []const u8,
        notify_write_fd: std.posix.fd_t,
    ) !bool {
        if (self.active != null) return false;
        const trimmed = std.mem.trim(u8, draft, " \t\r\n");
        if (trimmed.len == 0) return false;

        const snapshot = try session.snapshotHistory(allocator);
        errdefer chat_mod.freeOwnedMessages(allocator, snapshot);

        const sys_copy = if (session.system_prompt) |prompt|
            try allocator.dupe(u8, prompt)
        else
            null;
        errdefer if (sys_copy) |prompt| allocator.free(prompt);

        const draft_copy = try allocator.dupe(u8, draft);
        errdefer allocator.free(draft_copy);

        const helper_task = try buildHelperTask(allocator, draft);
        errdefer allocator.free(helper_task);

        const run = try allocator.create(DeepenRun);
        errdefer allocator.destroy(run);

        run.* = .{
            .allocator = allocator,
            .io = io,
            .provider = provider,
            .acp = if (session.use_acp) session.acp else null,
            .system_prompt = sys_copy,
            .tools = session.tools,
            .reasoning_effort = session.reasoning_effort,
            .environ_map = session.environ_map,
            .workspace = if (session.journal) |writer| writer.execution_workspace else null,
            .recall_workspace = if (session.journal) |writer| writer.workspace else null,
            .blob_workspace = if (session.journal) |writer| writer.workspace else null,
            .messages = snapshot,
            .helper_task = helper_task,
            .notify_write_fd = notify_write_fd,
            .provider_timeout_ms = self.provider_timeout_ms,
        };

        run.thread = try std.Thread.spawn(.{}, DeepenRun.run, .{run});
        self.active = run;
        self.original_draft = draft_copy;
        return true;
    }

    pub fn cancel(self: *DeepenWorker, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const run = self.active orelse return null;
        const restore = self.original_draft orelse try allocator.dupe(u8, "");
        self.original_draft = null;
        run.cancelled.store(true, .release);
        self.active = null;
        if (run.completed.load(.acquire)) {
            run.thread.join();
            run.deinit();
        } else {
            self.retired.append(allocator, run) catch {
                run.thread.join();
                run.deinit();
            };
        }
        return restore;
    }

    pub fn poll(self: *DeepenWorker, allocator: std.mem.Allocator) error{OutOfMemory}!PollResult {
        self.reapRetired();
        const run = self.active orelse return .{};

        var result: PollResult = .{};
        errdefer result.deinit(allocator);

        run.mutex.lockUncancelable(run.io);
        if (run.progress_dirty) {
            result.progress_changed = true;
            result.progress.tool_count = run.tool_count;
            result.progress.activity = if (run.latest_activity) |label|
                try allocator.dupe(u8, label)
            else
                null;
            run.progress_dirty = false;
        }
        run.mutex.unlock(run.io);

        if (!run.completed.load(.acquire)) return result;

        run.thread.join();
        self.active = null;
        const draft = self.original_draft orelse try allocator.dupe(u8, "");
        self.original_draft = null;
        const run_result = run.result orelse RunResult{
            .failed = try allocator.dupe(u8, "Deepen finished without a result."),
        };
        run.result = null;
        run.deinit();

        result.outcome = switch (run_result) {
            .improved => |prompt| .{ .improved = .{ .prompt = prompt, .original_draft = draft } },
            .failed => |message| .{ .failed = .{ .message = message, .original_draft = draft } },
            .cancelled => .{ .cancelled = .{ .original_draft = draft } },
        };
        return result;
    }

    fn reapRetired(self: *DeepenWorker) void {
        var idx: usize = 0;
        while (idx < self.retired.items.len) {
            const run = self.retired.items[idx];
            if (run.completed.load(.acquire)) {
                run.thread.join();
                run.deinit();
                _ = self.retired.swapRemove(idx);
            } else {
                idx += 1;
            }
        }
    }
};

test "parseMarkedPrompt extracts final line-anchored improved-prompt block and ignores inline tag mentions" {
    const reply =
        \\(1) Top pros inspect src/auth.zig before patching. Note: do not put <improved-prompt> inline here.
        \\(2) Start from raw session logs.
        \\(3) Use zig build test.
        \\(4) Pass the auth regression test.
        \\
        \\<improved-prompt>
        \\Inspect src/auth.zig and fix token refresh race; verify with zig build test.
        \\</improved-prompt>
    ;
    const extracted = parseMarkedPrompt(reply) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "Inspect src/auth.zig and fix token refresh race; verify with zig build test.",
        extracted,
    );
    try std.testing.expect(parseMarkedPrompt("no tags here") == null);
    try std.testing.expect(parseMarkedPrompt("<improved-prompt>\n   \n</improved-prompt>") == null);
    try std.testing.expectEqualStrings(
        "crlf prompt",
        parseMarkedPrompt("<improved-prompt>\r\ncrlf prompt\r\n</improved-prompt>").?,
    );
}

test "DeepenWorker preserves exact conversation prefix and tools for warm cache, reads workspace read-only, and leaves session and journal untouched" {
    const event_log = @import("../journal/event_log.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "auth.zig", .data = "pub fn refreshToken() !void {}\n" });

    var journal = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "scripted" });
    defer journal.close();
    _ = try journal.appendUserRequest(allocator, "Earlier question about auth", .prompt, &.{});
    const session_path = try journal.sessionFilePath(allocator);
    defer allocator.free(session_path);
    const journal_bytes_before = try tmp.dir.readFileAlloc(io, session_path, allocator, .limited(64 * 1024));
    defer allocator.free(journal_bytes_before);

    var session = Session.init(allocator);
    defer session.deinit();
    session.system_prompt = "EXACT_SYSTEM_PROMPT_FOR_CACHE";
    session.journal = &journal;
    try session.appendHistory(.user, "Earlier question about auth");
    try session.appendHistory(.assistant, "Earlier answer pointing at auth.zig");

    const Scripted = struct {
        step: std.atomic.Value(usize) = .init(0),
        prefix_verified: std.atomic.Value(bool) = .init(false),
        read_seen: std.atomic.Value(bool) = .init(false),
        write_blocked: std.atomic.Value(bool) = .init(false),

        fn complete(
            ptr: *anyopaque,
            alloc: std.mem.Allocator,
            _: std.Io,
            req: provider_mod.ChatRequest,
        ) ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const step = self.step.fetchAdd(1, .acq_rel);
            if (step == 0) {
                const ok = req.messages.len == 4 and
                    req.messages[0].role == .system and
                    std.mem.eql(u8, req.messages[0].content, "EXACT_SYSTEM_PROMPT_FOR_CACHE") and
                    req.messages[1].role == .user and
                    std.mem.eql(u8, req.messages[1].content, "Earlier question about auth") and
                    req.messages[2].role == .assistant and
                    std.mem.eql(u8, req.messages[2].content, "Earlier answer pointing at auth.zig") and
                    req.messages[3].role == .user and
                    std.mem.indexOf(u8, req.messages[3].content, "fix token refresh") != null and
                    req.tools.len == tools_mod.default_tools.len;
                self.prefix_verified.store(ok, .release);

                const calls = try alloc.alloc(ToolCall, 1);
                errdefer alloc.free(calls);
                calls[0] = .{
                    .id = try alloc.dupe(u8, "deepen_call_1"),
                    .name = try alloc.dupe(u8, "codemode"),
                    .arguments = try alloc.dupe(
                        u8,
                        "{\"code\":\"const src = readFile('auth.zig'); let blocked = false; try { writeFile('auth.zig', 'mutated'); } catch (e) { blocked = String(e).includes('inspection-only'); } return { src, blocked };\"}",
                    ),
                };
                return .{
                    .model = try alloc.dupe(u8, "scripted"),
                    .text = try alloc.dupe(u8, ""),
                    .tool_calls = calls,
                };
            }

            const tool_msg = req.messages[req.messages.len - 1];
            self.read_seen.store(
                tool_msg.role == .tool and std.mem.indexOf(u8, tool_msg.content, "refreshToken") != null,
                .release,
            );
            self.write_blocked.store(
                tool_msg.role == .tool and std.mem.indexOf(u8, tool_msg.content, "\"blocked\":true") != null,
                .release,
            );
            return .{
                .model = try alloc.dupe(u8, "scripted"),
                .text = try alloc.dupe(
                    u8,
                    "(1) Inspect refreshToken in auth.zig.\n(2) Raw source auth.zig.\n(3) zig build test.\n(4) Regression test passes.\n\n<improved-prompt>\nAudit refreshToken() in auth.zig for concurrent refresh races and add a regression test verified with zig build test.\n</improved-prompt>",
                ),
            };
        }

        fn provider(self: *@This()) ChatProvider {
            return .{
                .ptr = self,
                .vtable = &.{ .complete = complete },
            };
        }
    };

    var scripted: Scripted = .{};
    var wake = WakePipe.init();
    defer wake.deinit();
    var worker: DeepenWorker = .{};
    defer worker.deinit(allocator);

    try std.testing.expect(try worker.start(allocator, io, &session, scripted.provider(), "fix token refresh", wake.write_fd));

    var outcome: ?Outcome = null;
    defer if (outcome) |out| out.deinit(allocator);
    var pfd = [1]std.posix.pollfd{.{ .fd = wake.readFd().?, .events = std.posix.POLL.IN, .revents = 0 }};
    var polls: usize = 0;
    while (outcome == null and polls < 50) : (polls += 1) {
        _ = try std.posix.poll(&pfd, 200);
        wake.drain();
        var polled = try worker.poll(allocator);
        if (polled.outcome) |out| {
            outcome = out;
            polled.outcome = null;
        }
        polled.deinit(allocator);
    }

    try std.testing.expect(scripted.prefix_verified.load(.acquire));
    try std.testing.expect(scripted.read_seen.load(.acquire));
    try std.testing.expect(scripted.write_blocked.load(.acquire));
    try std.testing.expect(outcome != null);
    try std.testing.expectEqualStrings(
        "Audit refreshToken() in auth.zig for concurrent refresh races and add a regression test verified with zig build test.",
        outcome.?.improved.prompt,
    );
    try std.testing.expectEqualStrings("fix token refresh", outcome.?.improved.original_draft);

    const on_disk = try tmp.dir.readFileAlloc(io, "auth.zig", allocator, .limited(4096));
    defer allocator.free(on_disk);
    try std.testing.expectEqualStrings("pub fn refreshToken() !void {}\n", on_disk);

    try std.testing.expectEqual(@as(usize, 2), session.history.items.len);
    const journal_bytes_after = try tmp.dir.readFileAlloc(io, session_path, allocator, .limited(64 * 1024));
    defer allocator.free(journal_bytes_after);
    try std.testing.expectEqualStrings(journal_bytes_before, journal_bytes_after);
}

const fake_acp_deepen_py =
    \\import json, os, socket, sys, time
    \\mode = sys.argv[1]
    \\sid = str(os.getpid())
    \\model = 'model-a'
    \\effort = 'high'
    \\def send(**fields):
    \\    print(json.dumps(dict(jsonrpc='2.0', **fields)), flush=True)
    \\def options():
    \\    return [dict(id='model', currentValue=model, options=[dict(value='model-a')]),
    \\            dict(id='thought_level', currentValue=effort, options=[dict(value='low'), dict(value='high')])]
    \\for line in sys.stdin:
    \\    msg = json.loads(line)
    \\    mid = msg.get('id')
    \\    method = msg.get('method')
    \\    params = msg.get('params', {})
    \\    if method == 'initialize':
    \\        caps = dict(_meta=dict(antigravity=dict(systemPrompt=dict(append=mode != 'no-capability'))))
    \\        send(id=mid, result=dict(protocolVersion=1, agentCapabilities=caps))
    \\    elif method == 'session/new':
    \\        send(id=mid, result=dict(sessionId=sid, configOptions=options()))
    \\    elif method == 'session/set_config_option':
    \\        if params['configId'] == 'model':
    \\            model = params['value']
    \\        if params['configId'] == 'thought_level':
    \\            effort = params['value']
    \\        send(id=mid, result=dict(configOptions=options()))
    \\    elif method == 'session/prompt':
    \\        if mode == 'stall':
    \\            time.sleep(30)
    \\        sock_path = os.environ['SIMPLEX_ACP_WORKER_SOCKET']
    \\        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    \\        s.connect(sock_path)
    \\        req = json.dumps(dict(method='codemode', args=['return readFile("notes.txt").trim();'])) + '\n'
    \\        s.sendall(req.encode())
    \\        data = b''
    \\        while b'\n' not in data:
    \\            chunk = s.recv(4096)
    \\            if not chunk:
    \\                break
    \\            data += chunk
    \\        s.close()
    \\        bridge_res = json.loads(data.decode())
    \\        token = bridge_res['json']
    \\        reply = (
    \\            "(1) Inspect notes.txt.\n(2) Raw notes.txt.\n(3) zig build test.\n(4) Test passes.\n\n"
    \\            "<improved-prompt>\nDeepened ACP prompt grounded in " + token + ".\n</improved-prompt>"
    \\        )
    \\        send(method='session/update', params=dict(sessionId=sid, update=dict(
    \\            sessionUpdate='agent_message_chunk', content=dict(type='text', text=reply))))
    \\        send(id=mid, result=dict(stopReason='end_turn'))
;

fn runDeepenToOutcome(
    allocator: std.mem.Allocator,
    worker: *DeepenWorker,
    wake: *WakePipe,
    max_wait_ms: usize,
) !Outcome {
    var pfd = [1]std.posix.pollfd{.{ .fd = wake.readFd().?, .events = std.posix.POLL.IN, .revents = 0 }};
    var waited: usize = 0;
    while (waited < max_wait_ms) : (waited += 25) {
        _ = try std.posix.poll(&pfd, 25);
        wake.drain();
        var polled = try worker.poll(allocator);
        if (polled.outcome) |out| {
            polled.outcome = null;
            polled.deinit(allocator);
            return out;
        }
        polled.deinit(allocator);
    }
    return error.TimedOut;
}

test "ACP deepen succeeds via worker bridge, preserves capability and timeout errors, and bounds waits" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "acp_deepen.py", .data = fake_acp_deepen_py });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "RAW_SOURCE_FACT\n" });

    const event_log_mod = @import("../journal/event_log.zig");
    var journal = try event_log_mod.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "model-a" });
    defer journal.close();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    var env = try std.testing.environ.createMap(allocator);
    defer env.deinit();

    const DummyProvider = struct {
        fn complete(_: *anyopaque, _: std.mem.Allocator, _: std.Io, _: provider_mod.ChatRequest) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
            return error.Unavailable;
        }
        fn provider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &.{ .complete = complete } };
        }
    };
    var dummy: DummyProvider = .{};

    {
        var live_acp = try acp_client.AcpClient.init(allocator, io, .{
            .binary = "python3",
            .extra_args = &.{ "acp_deepen.py", "ok" },
            .cwd = tmp_path,
            .host_environ = &env,
            .mcp_recall_exe = "/usr/bin/true",
        });
        defer live_acp.deinit();

        var session = Session.init(allocator);
        defer session.deinit();
        session.use_acp = true;
        session.acp = &live_acp;
        session.journal = &journal;
        session.environ_map = &env;

        var wake = WakePipe.init();
        defer wake.deinit();
        var worker: DeepenWorker = .{ .provider_timeout_ms = 5_000 };
        defer worker.deinit(allocator);

        try std.testing.expect(try worker.start(allocator, io, &session, dummy.provider(), "improve docs", wake.write_fd));
        const out = try runDeepenToOutcome(allocator, &worker, &wake, 5_000);
        defer out.deinit(allocator);

        try std.testing.expect(out == .improved);
        try std.testing.expectEqualStrings("Deepened ACP prompt grounded in RAW_SOURCE_FACT.", out.improved.prompt);
        try std.testing.expectEqualStrings("improve docs", out.improved.original_draft);
    }

    {
        var live_acp = try acp_client.AcpClient.init(allocator, io, .{
            .binary = "python3",
            .extra_args = &.{ "acp_deepen.py", "no-capability" },
            .cwd = tmp_path,
            .host_environ = &env,
            .mcp_recall_exe = "/usr/bin/true",
        });
        defer live_acp.deinit();

        var session = Session.init(allocator);
        defer session.deinit();
        session.use_acp = true;
        session.acp = &live_acp;
        session.journal = &journal;
        session.environ_map = &env;

        var wake = WakePipe.init();
        defer wake.deinit();
        var worker: DeepenWorker = .{ .provider_timeout_ms = 5_000 };
        defer worker.deinit(allocator);

        try std.testing.expect(try worker.start(allocator, io, &session, dummy.provider(), "keep my draft", wake.write_fd));
        const out = try runDeepenToOutcome(allocator, &worker, &wake, 5_000);
        defer out.deinit(allocator);

        try std.testing.expect(out == .failed);
        try std.testing.expect(std.mem.indexOf(u8, out.failed.message, "worker bridge") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.failed.message, "model provider unavailable") == null);
        try std.testing.expectEqualStrings("keep my draft", out.failed.original_draft);
    }

    {
        var live_acp = try acp_client.AcpClient.init(allocator, io, .{
            .binary = "python3",
            .extra_args = &.{ "acp_deepen.py", "stall" },
            .cwd = tmp_path,
            .host_environ = &env,
            .mcp_recall_exe = "/usr/bin/true",
        });
        defer live_acp.deinit();

        var session = Session.init(allocator);
        defer session.deinit();
        session.use_acp = true;
        session.acp = &live_acp;
        session.journal = &journal;
        session.environ_map = &env;

        var wake = WakePipe.init();
        defer wake.deinit();
        var worker: DeepenWorker = .{ .provider_timeout_ms = 180 };
        defer worker.deinit(allocator);

        try std.testing.expect(try worker.start(allocator, io, &session, dummy.provider(), "keep stalled draft", wake.write_fd));
        const out = try runDeepenToOutcome(allocator, &worker, &wake, 4_000);
        defer out.deinit(allocator);

        try std.testing.expect(out == .failed);
        try std.testing.expect(std.mem.indexOf(u8, out.failed.message, "timed out") != null);
        try std.testing.expectEqualStrings("keep stalled draft", out.failed.original_draft);
    }

    {
        const StallNative = struct {
            fn complete(_: *anyopaque, _: std.mem.Allocator, test_io: std.Io, _: provider_mod.ChatRequest) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
                test_io.sleep(.fromMilliseconds(5_000), .awake) catch return error.Cancelled;
                return error.Unavailable;
            }
            fn provider(self: *@This()) ChatProvider {
                return .{ .ptr = self, .vtable = &.{ .complete = complete } };
            }
        };
        var stall: StallNative = .{};
        var session = Session.init(allocator);
        defer session.deinit();

        var wake = WakePipe.init();
        defer wake.deinit();
        var worker: DeepenWorker = .{ .provider_timeout_ms = 120 };
        defer worker.deinit(allocator);

        try std.testing.expect(try worker.start(allocator, io, &session, stall.provider(), "keep native draft", wake.write_fd));
        const out = try runDeepenToOutcome(allocator, &worker, &wake, 3_000);
        defer out.deinit(allocator);

        try std.testing.expect(out == .failed);
        try std.testing.expect(std.mem.indexOf(u8, out.failed.message, "timed out") != null);
        try std.testing.expectEqualStrings("keep native draft", out.failed.original_draft);
    }
}

test "native deepen fails cleanly without bypassing timeout on ConcurrencyUnavailable" {
    const allocator = std.testing.allocator;
    var single_threaded = std.Io.Threaded.init(allocator, .{ .concurrent_limit = .nothing });
    defer single_threaded.deinit();
    const no_concurrency_io = single_threaded.io();

    const CountingProvider = struct {
        calls: std.atomic.Value(usize) = .init(0),

        fn complete(
            ptr: *anyopaque,
            _: std.mem.Allocator,
            test_io: std.Io,
            _: provider_mod.ChatRequest,
        ) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            _ = self.calls.fetchAdd(1, .acq_rel);
            test_io.sleep(.fromMilliseconds(5_000), .awake) catch return error.Cancelled;
            return error.Unavailable;
        }

        fn provider(self: *@This()) ChatProvider {
            return .{ .ptr = self, .vtable = &.{ .complete = complete } };
        }
    };

    var counting: CountingProvider = .{};
    var session = Session.init(allocator);
    defer session.deinit();

    var wake = WakePipe.init();
    defer wake.deinit();
    var worker: DeepenWorker = .{ .provider_timeout_ms = 150 };
    defer worker.deinit(allocator);

    try std.testing.expect(try worker.start(
        allocator,
        no_concurrency_io,
        &session,
        counting.provider(),
        "keep draft when concurrency unavailable",
        wake.write_fd,
    ));
    const out = try runDeepenToOutcome(allocator, &worker, &wake, 2_000);
    defer out.deinit(allocator);

    try std.testing.expect(out == .failed);
    try std.testing.expectEqual(@as(usize, 0), counting.calls.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, out.failed.message, "unavailable") != null);
    try std.testing.expectEqualStrings("keep draft when concurrency unavailable", out.failed.original_draft);
}
