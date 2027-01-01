const ToolContext = @import("tool_context.zig");
const std = @import("std");
const instructions = @import("../instructions.zig");
const idempotency = @import("idempotency.zig");
const record_codec = @import("../journal/record_codec.zig");
const ReasoningEffort = @import("../providers/provider.zig").ReasoningEffort;
const turn_policy = @import("../agent/turn_policy.zig");
pub const isolation = @import("isolation.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Io = std.Io;

pub fn openControlDir(allocator: Allocator, io: Io, workspace: Dir, global_dir: ?[]const u8, override: ?[]const u8) !Dir {
    if (override) |path| {
        if (path.len > 0) return workspace.createDirPathOpen(io, path, .{ .permissions = .fromMode(0o700) });
    }
    const simplex_dir = global_dir orelse return error.MissingHomeDirectory;
    if (!std.fs.path.isAbsolute(simplex_dir)) return error.InvalidHomeDirectory;
    const path = try std.fs.path.join(allocator, &.{ simplex_dir, "assistant" });
    defer allocator.free(path);
    return workspace.createDirPathOpen(io, path, .{ .permissions = .fromMode(0o700) });
}
pub const store_file_name = "delegations.jsonl";
pub const scheduler_lock_file_name = "scheduler.lock";
pub const max_title_len: usize = 72;
pub const max_children_per_split: usize = 200;

pub const IsolationMode = isolation.Boundary.Kind;
pub const min_supported_schema_version: u32 = 2;
pub const schema_version: u32 = 3;
const extended_work_schema: u32 = 4;
const delivery_schema: u32 = 5;

const WakePipe = @import("../tui/wake_pipe.zig").WakePipe;
const wake_types = @import("wake_types.zig");
const workflow_options = @import("workflow_options.zig");
pub const WakeTarget = wake_types.WakeTarget;
pub const AttentionTier = wake_types.AttentionTier;
pub const WakeAuthority = wake_types.WakeAuthority;
pub const WorkObligation = wake_types.WorkObligation;
pub const HandoffPacket = wake_types.HandoffPacket;
pub const BarrierSpec = wake_types.BarrierSpec;
pub const WatchProbeSpec = wake_types.WatchProbeSpec;
pub const GateSpec = wake_types.GateSpec;
pub const MissedPolicy = wake_types.MissedPolicy;
pub const WakeTrigger = wake_types.WakeTrigger;
pub const WakeSpec = wake_types.WakeSpec;
pub const RunawayCaps = wake_types.RunawayCaps;
pub const WorkflowSpec = wake_types.WorkflowSpec;
pub const WorkflowEvent = wake_types.WorkflowEvent;
pub const WakeDisposition = wake_types.WakeDisposition;
pub const CapKind = wake_types.CapKind;

pub const RecipientKind = enum {
    main_thread,
    delegation,
    user,

    pub fn label(self: RecipientKind) []const u8 {
        return switch (self) {
            .main_thread => "Main thread",
            .delegation => "Delegation",
            .user => "User",
        };
    }

    pub fn parse(raw: []const u8) ?RecipientKind {
        if (std.ascii.eqlIgnoreCase(raw, "main_thread") or std.ascii.eqlIgnoreCase(raw, "main")) return .main_thread;
        if (std.ascii.eqlIgnoreCase(raw, "delegation") or std.ascii.eqlIgnoreCase(raw, "job")) return .delegation;
        if (std.ascii.eqlIgnoreCase(raw, "user")) return .user;
        return null;
    }
};

test "IsolationMode and RecipientKind emit canonical names and accept legacy aliases" {
    try std.testing.expectEqualStrings("read-only", IsolationMode.readonly.name());
    try std.testing.expectEqual(IsolationMode.readonly, IsolationMode.parse("read-only").?);
    try std.testing.expectEqual(IsolationMode.readonly, IsolationMode.parse("readonly").?);
    try std.testing.expectEqual(IsolationMode.readonly, IsolationMode.parse("read_only").?);
    try std.testing.expectEqualStrings("Delegation", RecipientKind.delegation.label());
    try std.testing.expectEqual(RecipientKind.delegation, RecipientKind.parse("delegation").?);
    try std.testing.expectEqual(RecipientKind.delegation, RecipientKind.parse("job").?);
}

pub const ExecutionLocation = enum {
    local,
    remote,

    pub fn describe(self: ExecutionLocation) []const u8 {
        return switch (self) {
            .local => "Running locally · pauses if this process exits",
            .remote => "Running remotely",
        };
    }
};

pub const JobState = enum {
    scheduled,
    queued,
    running,
    waiting,
    needs_you,
    ready,
    delivery_blocked,
    paused,
    contact_lost,
    failed,
    handled,

    pub fn isTerminalOrClosed(self: JobState) bool {
        return self == .handled;
    }

    pub fn isActive(self: JobState) bool {
        return switch (self) {
            .scheduled, .queued, .running, .waiting, .needs_you, .paused, .contact_lost => true,
            .ready, .delivery_blocked, .failed, .handled => false,
        };
    }

    pub fn priorityRank(self: JobState) u8 {
        return switch (self) {
            .needs_you => 0,
            .ready => 1,
            .failed, .delivery_blocked => 2,
            .contact_lost => 3,
            .paused => 4,
            .running => 5,
            .waiting => 6,
            .queued => 7,
            .scheduled => 8,
            .handled => 9,
        };
    }

    pub fn isFailure(self: JobState) bool {
        return self == .failed or self == .delivery_blocked;
    }

    fn rollsUpChildren(self: JobState) bool {
        return self != .handled and !self.isFailure();
    }

    pub fn shortLabel(self: JobState) []const u8 {
        return switch (self) {
            .scheduled => "scheduled",
            .queued => "queued",
            .running => "running",
            .waiting => "waiting",
            .needs_you => "need you",
            .ready => "ready",
            .delivery_blocked => "delivery blocked",
            .paused => "paused",
            .contact_lost => "contact lost",
            .failed => "failed",
            .handled => "handled",
        };
    }
};

pub const NeedsYouReason = union(enum) {
    overdue_wake: i64,
    cap_blocked: CapKind,
    settled_failure,
    question: []const u8,
    unspecified,
};

pub const JobPhase = union(enum) {
    scheduled: ?WakeSpec,
    queued,
    running: ?i64,
    waiting: []const u8,
    needs_you: NeedsYouReason,
    ready: bool,
    delivery_blocked,
    paused,
    contact_lost,
    failed,
    handled: ?i64,
};

pub const OwnerWriteHealth = enum {
    healthy,
    write_faulted,
};

pub const StoreMode = union(enum) {
    memory,
    owner: OwnerWriteHealth,
    observer,
};

pub const EventKind = enum {
    request,
    progress,
    evidence,
    steer_sent,
    steer_ack,
    child_delivered,
    question,
    answer,
    outcome,
    status,
    failed,
    accepted,
    reported,
    handled_by_user,
    handle_undone,
    wake_scheduled,
    wake_fired,
    wake_probe,
    wake_disposition,
    wake_snoozed,
    wake_overdue,
    gate_passed,
    gate_failed,
    gate_retry,

    pub fn label(self: EventKind) []const u8 {
        return switch (self) {
            .request => "Request",
            .progress => "Progress",
            .evidence => "Recorded evidence",
            .steer_sent => "Steer sent",
            .steer_ack => "Steer acknowledged",
            .child_delivered => "Delivered evidence",
            .question => "Needs you",
            .answer => "Answer",
            .outcome => "Handback",
            .status => "Status",
            .failed => "Failed",
            .accepted => "Accepted",
            .reported => "Reported to you",
            .handled_by_user => "Handled",
            .handle_undone => "Restored",
            .wake_scheduled => "Wake scheduled",
            .wake_fired => "Wake fired",
            .wake_probe => "Wake probe",
            .wake_disposition => "Wake disposition",
            .wake_snoozed => "Wake snoozed",
            .wake_overdue => "Wake overdue",
            .gate_passed => "Gate passed",
            .gate_failed => "Gate failed",
            .gate_retry => "Gate retry",
        };
    }
};

pub const max_question_choices: usize = 8;
pub const max_question_choice_bytes: usize = 120;
pub const max_handoff_user_steer_bytes: usize = 2000;

pub const SteerActor = enum {
    user,
    assistant,
};

pub const TranscriptCursor = struct {
    delegation_id: []const u8,
    event_index: usize,
    rev: u64,
    total_events: usize,
    ref: []const u8,
};

pub const UserSteerContext = struct {
    text: []const u8,
    rev: u64,
    ts_ms: i64,
    cursor: TranscriptCursor,

    pub fn deinit(self: UserSteerContext, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.cursor.delegation_id);
        allocator.free(self.cursor.ref);
    }
};

pub const TranscriptEvent = struct {
    event_index: usize = 0,
    kind: EventKind,
    timestamp_ms: i64,
    rev: u64 = 0,
    text: []u8,
    actor: ?SteerActor = null,
    choices: [][]u8 = &.{},
    journal_offset: ?u64 = null,
    workflow: ?WorkflowEvent = null,

    pub fn deinit(self: TranscriptEvent, allocator: Allocator) void {
        allocator.free(self.text);
        freeOwnedStrings(allocator, self.choices);
        if (self.workflow) |event| event.deinit(allocator);
    }

    pub fn clone(self: TranscriptEvent, allocator: Allocator) Allocator.Error!TranscriptEvent {
        const text = try allocator.dupe(u8, self.text);
        errdefer allocator.free(text);
        const choices = try dupeOwnedStrings(allocator, self.choices);
        errdefer freeOwnedStrings(allocator, choices);
        return .{
            .event_index = self.event_index,
            .kind = self.kind,
            .timestamp_ms = self.timestamp_ms,
            .rev = self.rev,
            .text = text,
            .actor = self.actor,
            .choices = choices,
            .journal_offset = self.journal_offset,
            .workflow = if (self.workflow) |event| try event.clone(allocator) else null,
        };
    }
};

pub const CreateJobOptions = struct {
    id_override: ?[]const u8 = null,
    parent_id: ?[]const u8 = null,
    title: ?[]const u8 = null,
    goal: []const u8,
    recipient_kind: RecipientKind = .main_thread,
    recipient_job_id: ?[]const u8 = null,
    next_action: []const u8 = "",
    location: ExecutionLocation = .local,
    cwd: ?[]const u8 = null,
    repo_root: ?[]const u8 = null,
    isolation: IsolationMode = .shared,
    target: ?isolation.Target = null,
    boundary: ?isolation.Boundary.Spec = null,
    model_name: []const u8 = "",
    reasoning_effort: ?ReasoningEffort = null,
    now_ms: ?i64 = null,
    workflow: WorkflowSpec = .{},
    timer: ?WakeTrigger.Timer = null,
    parent_rev: ?u64 = null,
    trigger_identity: ?idempotency.Identity = null,
};

pub const ChildSpec = struct {
    title: ?[]const u8 = null,
    goal: []const u8,
    next_action: []const u8 = "Deliver evidence to parent request",
};

pub const StepOutcome = union(enum) {
    gate_failure: struct { generation: u64, feedback: []const u8 },
    finish: []const u8,
    finish_with_evidence: struct { generation: u64, summary: []const u8, evidence: []const isolation.Evidence, delivery_status: ?isolation.DeliveryStatus = null },
    question: []const u8,
    question_with_choices: struct { text: []const u8, choices: []const []const u8 },
    split: []const ChildSpec,
    progress: []const u8,
    failed: []const u8,
};

pub const StepApplyResult = enum {
    applied,
    stale_requeued,
    discarded,
    not_found,
};

pub const SteerReceipt = struct {
    id: []u8,
    numeric_id: u64,
    rev: u64,
    ack_rev: u64,

    pub fn deinit(self: SteerReceipt, allocator: Allocator) void {
        allocator.free(self.id);
    }

    pub fn formatAlloc(self: SteerReceipt, allocator: Allocator) Allocator.Error![]u8 {
        if (self.ack_rev >= self.rev) {
            return std.fmt.allocPrint(allocator, "Sent to #{d} · worker acknowledged (rev {d})", .{ self.numeric_id, self.rev });
        }
        return std.fmt.allocPrint(allocator, "Sent to #{d} · not yet acknowledged (rev {d})", .{ self.numeric_id, self.rev });
    }
};

pub const DoneReceipt = struct {
    id: []u8,
    numeric_id: u64,
    rev: u64,

    pub fn deinit(self: DoneReceipt, allocator: Allocator) void {
        allocator.free(self.id);
    }
};

pub const AuthorizedRef = struct {
    id: []u8,
    numeric_id: u64,
    title: []u8,
    state: JobState,
    run_after_ms: ?i64 = null,

    pub fn deinit(self: AuthorizedRef, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
    }
};

pub const WorkSnapshot = struct {
    id: []u8,
    numeric_id: u64,
    parent_id: ?[]u8,
    lineage_root_id: ?[]const u8 = null,
    chain_depth: u32 = 0,
    workflow: WorkflowSpec = .{},
    watch_evidence: ?[]u8 = null,
    gate_retry_index: u32 = 0,
    title: []u8,
    goal: []u8,
    recipient_kind: RecipientKind,
    recipient_job_id: ?[]u8,
    next_action: []u8,
    cwd: ?[]u8 = null,
    repo_root: ?[]u8 = null,
    isolation: IsolationMode = .shared,
    target: ?isolation.Target,
    boundary: isolation.Boundary,
    model_name: []u8,
    reasoning_effort: ?ReasoningEffort,
    worktree_path: []u8,
    branch_name: []u8,
    rev: u64,
    turns: u32,
    can_split: bool,
    events: []TranscriptEvent,
    child_outcomes: [][]u8,

    pub fn deinit(self: WorkSnapshot, allocator: Allocator) void {
        allocator.free(self.id);
        if (self.parent_id) |p| allocator.free(p);
        if (self.lineage_root_id) |id| allocator.free(id);
        self.workflow.deinit(allocator);
        if (self.watch_evidence) |evidence| allocator.free(evidence);
        allocator.free(self.title);
        allocator.free(self.goal);
        if (self.recipient_job_id) |r| allocator.free(r);
        allocator.free(self.next_action);
        if (self.target) |target| target.deinit(allocator);
        self.boundary.deinit(allocator);
        if (self.cwd) |cwd| allocator.free(cwd);
        if (self.repo_root) |root| allocator.free(root);
        allocator.free(self.model_name);
        allocator.free(self.worktree_path);
        allocator.free(self.branch_name);
        for (self.events) |ev| ev.deinit(allocator);
        allocator.free(self.events);
        for (self.child_outcomes) |co| allocator.free(co);
        allocator.free(self.child_outcomes);
    }
};

pub const WorkGuard = struct {
    rev: u64,
    state: JobState,
    decision_seq: usize,
    disposition_seq: usize = 0,
};

pub const WorkActions = struct {
    run_now: bool = false,
    snooze: bool = false,
    cancel: bool = false,
    drop: bool = false,
    answer: bool = false,
    steer: bool = false,
    handle: bool = false,
};

pub const WorkEntry = struct {
    pub fn armed(self: WorkEntry) bool {
        return self.guard.state == .scheduled;
    }

    probe_count: usize = 0,
    next_probe_ms: ?i64 = null,
    barrier_done: usize = 0,
    attention_seq: usize = 0,
    report_pending: bool = false,
    id: []const u8,
    numeric_id: u64,
    parent_id: ?[]const u8,
    lineage_root_id: ?[]const u8 = null,
    workflow: WorkflowSpec = .{},
    overdue_ms: ?i64 = null,
    created_at_ms: i64 = 0,
    title: []const u8,
    target_root: []const u8,
    location: ExecutionLocation,
    isolation: IsolationMode,
    boundary_profile: ?[]const u8 = null,
    execution_host: ?[]const u8 = null,
    canceled: bool = false,
    guard: WorkGuard,
    actions: WorkActions,
    obligation: ?WorkObligation,
    opened_ms: i64,
    recent: bool,
    reported: bool,
    recent_ms: i64,
    context: []const u8,
    full_context: []const u8 = "",
    question_choices: []const []const u8 = &.{},
    evidence: []const u8,
    next_action: []const u8,

    pub fn fullContext(self: WorkEntry) []const u8 {
        return if (self.full_context.len != 0) self.full_context else self.context;
    }
};

pub fn normalizeWorkspaceName(path: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return null;
    if (std.mem.eql(u8, trimmed, "~/.simplex/assistant") or
        std.mem.eql(u8, trimmed, ".simplex/assistant") or
        std.mem.endsWith(u8, trimmed, "/.simplex/assistant"))
    {
        return "assistant";
    }
    return null;
}

pub const WorkProjection = struct {
    arena: std.heap.ArenaAllocator,
    version: u64,
    entries: []WorkEntry,
    need_you: usize,
    ambient: usize,
    armed_count: usize = 0,
    captured_at_ms: i64 = 0,

    pub fn deinit(self: *WorkProjection) void {
        self.arena.deinit();
    }

    pub fn find(self: WorkProjection, id: []const u8) ?WorkEntry {
        for (self.entries) |entry| if (std.mem.eql(u8, entry.id, id)) return entry;
        return null;
    }
};

pub const undo_window_ms = 8000;
pub const HandleReceipt = struct {
    id: []u8,
    rev: u64,
    marker: usize,
    prior: JobState,
    deadline_ms: i64,

    pub fn deinit(self: HandleReceipt, allocator: Allocator) void {
        allocator.free(self.id);
    }
};

pub const TranscriptSnapshot = struct {
    id: []u8,
    numeric_id: u64,
    parent_id: ?[]u8,
    lineage_root_id: ?[]const u8 = null,
    chain_depth: u32 = 0,
    workflow: WorkflowSpec = .{},
    title: []u8,
    goal: []u8,
    state: JobState,
    location: ExecutionLocation,
    cwd: ?[]u8 = null,
    repo_root: ?[]u8 = null,
    isolation: IsolationMode = .shared,
    target: ?isolation.Target,
    boundary: isolation.Boundary,
    worktree_path: []u8,
    branch_name: []u8,
    model_name: []u8,
    reasoning_effort: []u8,
    recipient: []u8,
    recipient_label: []u8,
    next_action: []u8,
    waiting_reason: []u8,
    blocker_text: []u8,
    question_choices: [][]u8 = &.{},
    last_progress: []u8,
    outcome: []u8,
    result: ?isolation.Result,
    last_steer_text: []u8,
    rev: u64,
    ack_rev: u64,
    started_at_ms: ?i64,
    last_contact_ms: i64,
    seen_at_ms: ?i64,
    events: []TranscriptEvent,

    pub fn deinit(self: TranscriptSnapshot, allocator: Allocator) void {
        allocator.free(self.id);
        if (self.parent_id) |p| allocator.free(p);
        if (self.lineage_root_id) |id| allocator.free(id);
        self.workflow.deinit(allocator);
        allocator.free(self.title);
        allocator.free(self.goal);
        if (self.cwd) |cwd| allocator.free(cwd);
        if (self.repo_root) |root| allocator.free(root);
        allocator.free(self.worktree_path);
        allocator.free(self.branch_name);
        allocator.free(self.model_name);
        allocator.free(self.reasoning_effort);
        allocator.free(self.recipient);
        allocator.free(self.recipient_label);
        allocator.free(self.next_action);
        if (self.target) |target| target.deinit(allocator);
        self.boundary.deinit(allocator);
        allocator.free(self.waiting_reason);
        allocator.free(self.blocker_text);
        freeOwnedStrings(allocator, self.question_choices);
        allocator.free(self.last_progress);
        allocator.free(self.outcome);
        if (self.result) |result| result.deinit(allocator);
        allocator.free(self.last_steer_text);
        for (self.events) |ev| ev.deinit(allocator);
        allocator.free(self.events);
    }
};

pub const ChildSummary = struct {
    id: []u8,
    numeric_id: u64,
    repo_root: ?[]u8 = null,
    title: []u8,
    state: JobState,
    blocker_text: []u8,
    last_progress: []u8,
    outcome: []u8,

    pub fn deinit(self: ChildSummary, allocator: Allocator) void {
        allocator.free(self.id);
        if (self.repo_root) |root| allocator.free(root);
        allocator.free(self.title);
        allocator.free(self.blocker_text);
        allocator.free(self.last_progress);
        allocator.free(self.outcome);
    }
};

pub const RequestSummary = struct {
    id: []u8,
    numeric_id: u64,
    repo_root: ?[]u8 = null,
    cwd: ?[]u8 = null,
    title: []u8,
    effective_state: JobState,
    own_state: JobState,
    location: ExecutionLocation,
    model_name: []u8,
    reasoning_effort: []u8,
    parent_id: ?[]u8 = null,
    recipient_kind: RecipientKind = .main_thread,
    branch: ?[]u8 = null,
    commit: ?[]u8 = null,
    expect: ?isolation.DeliveryRequirement = null,
    delivery_status: ?isolation.DeliveryStatus = null,
    recipient: []u8,
    recipient_label: []u8,
    next_action: []u8,
    waiting_reason: []u8,
    blocker_text: []u8,
    last_progress: []u8,
    outcome: []u8,
    started_at_ms: ?i64,
    last_contact_ms: i64,
    updated_at_ms: i64,
    seen: bool,
    rev: u64,
    ack_rev: u64,
    children_total: usize,
    children_done: usize,
    children_needs_you: usize,
    children_running: usize,
    children: []ChildSummary,

    pub fn deinit(self: RequestSummary, allocator: Allocator) void {
        allocator.free(self.id);
        if (self.parent_id) |id| allocator.free(id);
        if (self.branch) |branch| allocator.free(branch);
        if (self.commit) |commit| allocator.free(commit);
        if (self.repo_root) |root| allocator.free(root);
        if (self.cwd) |cwd| allocator.free(cwd);
        allocator.free(self.title);
        allocator.free(self.model_name);
        allocator.free(self.reasoning_effort);
        allocator.free(self.recipient);
        allocator.free(self.recipient_label);
        allocator.free(self.next_action);
        allocator.free(self.waiting_reason);
        allocator.free(self.blocker_text);
        allocator.free(self.last_progress);
        allocator.free(self.outcome);
        for (self.children) |c| c.deinit(allocator);
        allocator.free(self.children);
    }
};

pub const SummaryCounts = struct {
    scheduled: usize = 0,
    needs_you: usize = 0,
    ready: usize = 0,
    delivery_blocked: usize = 0,
    failed: usize = 0,
    contact_lost: usize = 0,
    paused: usize = 0,
    running: usize = 0,
    waiting: usize = 0,
    queued: usize = 0,

    pub fn totalOutstanding(self: SummaryCounts) usize {
        return self.needs_you + self.ready + self.delivery_blocked + self.failed + self.contact_lost +
            self.paused + self.running + self.waiting + self.queued + self.scheduled;
    }
};

pub const SummarySnapshot = struct {
    counts: SummaryCounts = .{},
    requests: []RequestSummary = &.{},
    ticker_items: [][]u8 = &.{},

    pub fn deinit(self: SummarySnapshot, allocator: Allocator) void {
        for (self.requests) |r| r.deinit(allocator);
        allocator.free(self.requests);
        for (self.ticker_items) |t| allocator.free(t);
        allocator.free(self.ticker_items);
    }
};

pub const ReadyHandoff = struct {
    id: []u8,
    rev: u64,
    scheduled_wake: bool = false,
    fresh_context: bool = false,

    pub fn deinit(self: ReadyHandoff, allocator: Allocator) void {
        allocator.free(self.id);
    }
};

pub const HandoffMessage = struct {
    evidence: []u8,
    title: []u8,
    packet: ?HandoffPacket = null,
};

pub const PendingQuestion = struct {
    id: []u8,
    numeric_id: u64,
    rev: u64,
    title: []u8,
    text: []u8,
    choices: [][]u8 = &.{},

    pub fn deinit(self: PendingQuestion, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.text);
        freeOwnedStrings(allocator, self.choices);
    }
};

pub const MainFollowOn = struct {
    id: []u8,
    numeric_id: u64,
    title: []u8,
    state: JobState,
    summary_text: []u8,

    pub fn deinit(self: MainFollowOn, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.summary_text);
    }
};

pub const ReturnDigest = struct {
    overdue_wakes: usize = 0,
    needs_you: usize = 0,
    ready: usize = 0,
    paused: usize = 0,
    contact_lost: usize = 0,
    failed: usize = 0,
    text: ?[]u8 = null,

    pub fn deinit(self: ReturnDigest, allocator: Allocator) void {
        if (self.text) |t| allocator.free(t);
    }
};

const JobRecord = struct {
    id: []u8,
    numeric_id: u64,
    parent_id: ?[]u8 = null,
    lineage_root_id: ?[]const u8 = null,
    chain_depth: u32 = 0,
    workflow: WorkflowSpec = .{},
    reschedules: u32 = 0,
    iterations: u32 = 0,
    gate_retry_index: u32 = 0,
    runtime_ms: i64 = 0,
    active_since_ms: ?i64 = null,
    settled_at_ms: i64 = 0,
    settled_order: ?u64 = null,
    settled_failed: bool = false,
    last_snoozed_until_ms: ?i64 = null,
    last_probe_index: ?usize = null,
    last_probe_baseline_index: ?usize = null,
    last_probe_evidence_index: ?usize = null,
    overdue_ms: ?i64 = null,
    cap_blocker: ?CapKind = null,
    pre_overdue_attention: ?AttentionTier = null,
    title: []u8,
    goal: []u8,
    recipient_kind: RecipientKind = .main_thread,
    recipient_job_id: ?[]u8 = null,
    next_action: []u8,
    state: JobState = .queued,
    location: ExecutionLocation = .local,
    target: ?isolation.Target,
    boundary: isolation.Boundary,
    model_name: []u8,
    reasoning_effort: ?ReasoningEffort,
    rev: u64 = 0,
    ack_rev: u64 = 0,
    turns: u32 = 0,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    started_at_ms: ?i64 = null,
    last_contact_ms: i64 = 0,
    finished_at_ms: ?i64 = null,
    seen_at_ms: ?i64 = null,
    handled_at_ms: ?i64 = null,
    disposition_seq: usize = 0,
    announced: bool = false,
    acp_prompt_fence_rev: ?u64 = null,
    authorized: bool = true,
    trigger_identity: ?idempotency.Identity = null,
    waiting_reason: []u8,
    blocker_text: []u8,
    question_choices: [][]u8 = &.{},
    last_progress: []u8,
    outcome: []u8,
    result: ?isolation.Result = null,
    last_steer_text: []u8,
    events: std.ArrayList(TranscriptEvent) = .empty,

    fn rootId(self: *const JobRecord) []const u8 {
        return self.lineage_root_id orelse self.id;
    }

    fn runtimeAt(self: *const JobRecord, now_ms: i64) i64 {
        const since = self.active_since_ms orelse return self.runtime_ms;
        return self.runtime_ms +| @max(0, now_ms -| since);
    }

    fn setState(self: *JobRecord, state: JobState, now_ms: i64) void {
        if (self.state == .running and state != .running) {
            self.runtime_ms = self.runtimeAt(now_ms);
            self.active_since_ms = null;
        } else if (self.state != .running and state == .running) {
            self.active_since_ms = now_ms;
        }
        self.state = state;
    }

    fn isWorkflow(self: *const JobRecord) bool {
        return self.workflow.wake != null or self.workflow.handoff_packet != null;
    }

    fn isArmedWake(self: *const JobRecord) bool {
        return self.state == .scheduled and self.workflow.wake != null;
    }

    fn needsYouReason(self: *const JobRecord) ?NeedsYouReason {
        if (self.state != .needs_you) return null;
        if (self.overdue_ms) |ms| return .{ .overdue_wake = ms };
        if (self.cap_blocker) |cap| return .{ .cap_blocked = cap };
        if (self.settled_failed) return .settled_failure;
        if (self.blocker_text.len != 0) return .{ .question = self.blocker_text };
        return .unspecified;
    }

    fn isOverdueWake(self: *const JobRecord) bool {
        return if (self.needsYouReason()) |reason| reason == .overdue_wake else false;
    }

    fn phase(self: *const JobRecord) JobPhase {
        return switch (self.state) {
            .scheduled => .{ .scheduled = self.workflow.wake },
            .queued => .queued,
            .running => .{ .running = self.active_since_ms },
            .waiting => .{ .waiting = self.waiting_reason },
            .needs_you => .{ .needs_you = self.needsYouReason().? },
            .ready => .{ .ready = self.announced },
            .delivery_blocked => .delivery_blocked,
            .paused => .paused,
            .contact_lost => .contact_lost,
            .failed => .failed,
            .handled => .{ .handled = self.handled_at_ms },
        };
    }

    fn clearOverdue(self: *JobRecord, allocator: Allocator) void {
        if (self.overdue_ms == null) return;
        self.overdue_ms = null;
        self.workflow.attention = self.pre_overdue_attention orelse self.workflow.attention;
        self.pre_overdue_attention = null;
        allocator.free(self.waiting_reason);
        self.waiting_reason = &.{};
    }

    fn canReleaseBoundary(self: *const JobRecord) bool {
        return switch (self.state) {
            .ready, .delivery_blocked, .failed, .handled => true,
            else => false,
        };
    }

    fn cwdAlloc(self: *const JobRecord, allocator: Allocator) Allocator.Error!?[]u8 {
        return if (self.target) |target| try target.workingDir(allocator) else null;
    }

    fn repoRootAlloc(self: *const JobRecord, allocator: Allocator) Allocator.Error!?[]u8 {
        return if (self.target) |target| try allocator.dupe(u8, target.repo) else null;
    }

    fn clone(self: *const JobRecord, allocator: Allocator) Allocator.Error!JobRecord {
        var copy: JobRecord = .{
            .id = &.{},
            .numeric_id = self.numeric_id,
            .parent_id = null,
            .lineage_root_id = null,
            .chain_depth = self.chain_depth,
            .workflow = .{},
            .reschedules = self.reschedules,
            .iterations = self.iterations,
            .gate_retry_index = self.gate_retry_index,
            .runtime_ms = self.runtime_ms,
            .active_since_ms = self.active_since_ms,
            .settled_at_ms = self.settled_at_ms,
            .settled_order = self.settled_order,
            .settled_failed = self.settled_failed,
            .last_snoozed_until_ms = self.last_snoozed_until_ms,
            .last_probe_index = self.last_probe_index,
            .last_probe_baseline_index = self.last_probe_baseline_index,
            .last_probe_evidence_index = self.last_probe_evidence_index,
            .overdue_ms = self.overdue_ms,
            .cap_blocker = self.cap_blocker,
            .pre_overdue_attention = self.pre_overdue_attention,
            .title = &.{},
            .goal = &.{},
            .recipient_kind = self.recipient_kind,
            .recipient_job_id = null,
            .next_action = &.{},
            .state = self.state,
            .location = self.location,
            .target = null,
            .boundary = .{ .kind = self.boundary.kind, .profile = null },
            .model_name = &.{},
            .reasoning_effort = self.reasoning_effort,
            .rev = self.rev,
            .ack_rev = self.ack_rev,
            .turns = self.turns,
            .created_at_ms = self.created_at_ms,
            .updated_at_ms = self.updated_at_ms,
            .started_at_ms = self.started_at_ms,
            .last_contact_ms = self.last_contact_ms,
            .finished_at_ms = self.finished_at_ms,
            .seen_at_ms = self.seen_at_ms,
            .handled_at_ms = self.handled_at_ms,
            .disposition_seq = self.disposition_seq,
            .announced = self.announced,
            .acp_prompt_fence_rev = self.acp_prompt_fence_rev,
            .authorized = self.authorized,
            .trigger_identity = self.trigger_identity,
            .waiting_reason = &.{},
            .blocker_text = &.{},
            .question_choices = &.{},
            .last_progress = &.{},
            .outcome = &.{},
            .result = null,
            .last_steer_text = &.{},
            .events = .empty,
        };
        errdefer copy.deinit(allocator);

        copy.id = try allocator.dupe(u8, self.id);
        if (self.parent_id) |p| copy.parent_id = try allocator.dupe(u8, p);
        if (self.lineage_root_id) |id| copy.lineage_root_id = try allocator.dupe(u8, id);
        copy.workflow = try self.workflow.clone(allocator);
        copy.title = try allocator.dupe(u8, self.title);
        copy.goal = try allocator.dupe(u8, self.goal);
        if (self.recipient_job_id) |r| copy.recipient_job_id = try allocator.dupe(u8, r);
        copy.next_action = try allocator.dupe(u8, self.next_action);
        if (self.target) |target| copy.target = try target.clone(allocator);
        copy.boundary = try self.boundary.clone(allocator);
        copy.model_name = try allocator.dupe(u8, self.model_name);
        copy.waiting_reason = try allocator.dupe(u8, self.waiting_reason);
        copy.blocker_text = try allocator.dupe(u8, self.blocker_text);
        copy.question_choices = try dupeOwnedStrings(allocator, self.question_choices);
        copy.last_progress = try allocator.dupe(u8, self.last_progress);
        copy.outcome = try allocator.dupe(u8, self.outcome);
        if (self.result) |result| copy.result = try result.clone(allocator);
        copy.last_steer_text = try allocator.dupe(u8, self.last_steer_text);
        try copy.events.ensureTotalCapacityPrecise(allocator, self.events.items.len);
        for (self.events.items) |ev| {
            copy.events.appendAssumeCapacity(try ev.clone(allocator));
        }
        return copy;
    }

    fn deinit(self: *JobRecord, allocator: Allocator) void {
        allocator.free(self.id);
        if (self.parent_id) |p| allocator.free(p);
        if (self.lineage_root_id) |id| allocator.free(id);
        self.workflow.deinit(allocator);
        allocator.free(self.title);
        allocator.free(self.goal);
        if (self.recipient_job_id) |r| allocator.free(r);
        allocator.free(self.next_action);
        if (self.target) |target| target.deinit(allocator);
        self.boundary.deinit(allocator);
        allocator.free(self.model_name);
        allocator.free(self.waiting_reason);
        allocator.free(self.blocker_text);
        freeOwnedStrings(allocator, self.question_choices);
        allocator.free(self.last_progress);
        allocator.free(self.outcome);
        if (self.result) |result| result.deinit(allocator);
        allocator.free(self.last_steer_text);
        for (self.events.items) |ev| ev.deinit(allocator);
        self.events.deinit(allocator);
    }
};

pub fn isValidDelegationId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

pub fn sanitizePublicText(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b == 0x1b) {
            if (i + 1 < raw.len and raw[i + 1] == '[') {
                i += 2;
                while (i < raw.len) : (i += 1) {
                    if (raw[i] >= 0x40 and raw[i] <= 0x7E) {
                        i += 1;
                        break;
                    }
                }
                continue;
            }
            if (i + 1 < raw.len and raw[i + 1] == ']') {
                i += 2;
                while (i < raw.len) : (i += 1) {
                    if (raw[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
                continue;
            }
            i += 1;
            continue;
        }
        if (b == '\r') {
            i += 1;
            continue;
        }
        if (b == '\n') {
            try out.append(allocator, '\n');
            i += 1;
            continue;
        }
        if (b == '\t') {
            try out.append(allocator, ' ');
            i += 1;
            continue;
        }
        if (b < 0x20 or b == 0x7F) {
            try out.append(allocator, ' ');
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
        if (i + seq_len <= raw.len and std.unicode.utf8ValidateSlice(raw[i .. i + seq_len])) {
            try out.appendSlice(allocator, raw[i .. i + seq_len]);
            i += seq_len;
        } else {
            try out.append(allocator, '?');
            i += 1;
        }
    }
    const raw_clean = try out.toOwnedSlice(allocator);
    defer allocator.free(raw_clean);
    return turn_policy.stripChatTemplateTokens(allocator, raw_clean);
}

fn normalizeTitle(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    const clean = try sanitizePublicText(allocator, raw);
    defer allocator.free(clean);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var prev_space = true;
    for (clean) |ch| {
        const is_ws = ch == ' ' or ch == '\n' or ch == '\t';
        if (is_ws) {
            if (!prev_space and out.items.len < max_title_len) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
            continue;
        }
        if (out.items.len >= max_title_len) break;
        try out.append(allocator, ch);
        prev_space = false;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    if (out.items.len == 0) {
        try out.appendSlice(allocator, "Delegated request");
    }
    return out.toOwnedSlice(allocator);
}

fn stripInlineMarkdown(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    var at_line_start = true;
    var prev_space = true;
    while (i < raw.len) {
        const ch = raw[i];
        if (ch == '\r' or ch == '\n' or ch == '\t') {
            if (!prev_space) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
            at_line_start = (ch == '\n');
            i += 1;
            continue;
        }
        if (at_line_start and ch == '#') {
            var k = i;
            while (k < raw.len and raw[k] == '#') k += 1;
            if (k < raw.len and raw[k] == ' ') {
                i = k + 1;
                at_line_start = false;
                continue;
            }
        }
        at_line_start = false;
        if (ch == '`') {
            i += 1;
            continue;
        }
        if ((ch == '*' or ch == '_') and i + 1 < raw.len and raw[i + 1] == ch) {
            i += 2;
            continue;
        }
        if (ch == ' ') {
            if (!prev_space) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
            i += 1;
            continue;
        }
        try out.append(allocator, ch);
        prev_space = false;
        i += 1;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return out.toOwnedSlice(allocator);
}

pub fn sanitizeQuestionChoice(allocator: Allocator, raw: []const u8) error{ OutOfMemory, InvalidQuestionChoices }![]u8 {
    const clean = try sanitizePublicText(allocator, raw);
    defer allocator.free(clean);
    for (clean) |*ch| {
        if (ch.* == '\n') ch.* = ' ';
    }
    const trimmed = std.mem.trim(u8, clean, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_question_choice_bytes) return error.InvalidQuestionChoices;
    return allocator.dupe(u8, trimmed);
}

pub fn sanitizeQuestionChoices(allocator: Allocator, raw_choices: []const []const u8) error{ OutOfMemory, InvalidQuestionChoices }![][]u8 {
    if (raw_choices.len == 0) return &.{};
    if (raw_choices.len > max_question_choices) return error.InvalidQuestionChoices;
    const out = try allocator.alloc([]u8, raw_choices.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |item| allocator.free(item);
        allocator.free(out);
    }
    for (raw_choices, out) |raw, *dst| {
        dst.* = try sanitizeQuestionChoice(allocator, raw);
        copied += 1;
    }
    return out;
}

fn freeOwnedStrings(allocator: Allocator, items: [][]u8) void {
    for (items) |item| allocator.free(item);
    if (items.len > 0) allocator.free(items);
}

fn clearOwnedStrings(allocator: Allocator, slot: *[][]u8) void {
    freeOwnedStrings(allocator, slot.*);
    slot.* = &.{};
}

fn dupeOwnedStrings(allocator: Allocator, items: []const []const u8) Allocator.Error![][]u8 {
    if (items.len == 0) return &.{};
    const out = try allocator.alloc([]u8, items.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |item| allocator.free(item);
        allocator.free(out);
    }
    for (items, out) |item, *dst| {
        dst.* = try allocator.dupe(u8, item);
        copied += 1;
    }
    return out;
}

fn replaceOwned(allocator: Allocator, slot: *[]u8, value: []const u8) Allocator.Error!void {
    const copy = try allocator.dupe(u8, value);
    allocator.free(slot.*);
    slot.* = copy;
}

pub const Store = struct {
    allocator: Allocator,
    io: Io,
    replayed_length: u64 = 0,
    observed_file_size: u64 = 0,
    observed_inode: File.INode = 0,
    observed_mtime_ns: i96 = 0,
    observed_ctime_ns: i96 = 0,
    tail_anchor: [32]u8 = @splat(0),
    tail_anchor_len: u8 = 0,
    incremental_tail_count: u64 = 0,
    full_rebuild_count: u64 = 0,
    last_refresh_parsed_bytes: u64 = 0,
    store_dir: ?Dir = null,
    file: ?File = null,
    lock_file: ?File = null,
    is_scheduler_owner: bool = true,
    allow_remote_actions: bool = false,
    mutex: Io.Mutex = .init,
    jobs: std.ArrayList(JobRecord) = .empty,
    submit_receipts: SubmitReceipts = .empty,
    last_submit_receipt: ?idempotency.SubmitReceipt = null,
    next_numeric_id: u64 = 1,
    version: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),
    journal_write_failed: bool = false,
    ordinary_report_recovery_blocked: bool = false,
    had_clean_shutdown: bool = false,
    has_extended_work_schema: bool = false,
    needs_extended_work_schema: bool = false,
    reconciled_on_open: bool = false,
    now_ms_override: ?i64 = null,
    settlement_order: u64 = 0,
    scheduler_notify_fd: std.posix.fd_t = -1,

    const SubmissionRecord = struct {
        schema: u32 = extended_work_schema,
        record: []const u8 = "foreground_submit",
        identity: idempotency.Identity,
        receipt: idempotency.SubmitReceipt,
    };
    const SubmitReceipts = std.AutoHashMapUnmanaged(idempotency.Digest, SubmissionRecord);

    pub fn initInMemory(allocator: Allocator, io: Io) Store {
        return .{
            .allocator = allocator,
            .io = io,
        };
    }

    pub fn storeMode(self: *const Store) StoreMode {
        if (self.file == null and self.store_dir == null) return .memory;
        if (self.is_scheduler_owner) {
            return .{ .owner = if (self.journal_write_failed) .write_faulted else .healthy };
        }
        return .observer;
    }

    pub fn recoverJournalWriteFault(self: *Store) !bool {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (!self.journal_write_failed) return false;
        const file = self.file orelse {
            self.journal_write_failed = false;
            return true;
        };

        var probe = Store.initInMemory(self.allocator, self.io);
        probe.is_scheduler_owner = true;
        probe.file = file;
        defer {
            probe.file = null;
            probe.deinit();
        }
        try probe.replayAndTruncatePartialTail();
        try file.sync(self.io);

        self.swapReplayedStateLocked(&probe);
        self.replayed_length = probe.replayed_length;
        self.observed_file_size = probe.observed_file_size;
        self.observed_inode = probe.observed_inode;
        self.observed_mtime_ns = probe.observed_mtime_ns;
        self.observed_ctime_ns = probe.observed_ctime_ns;
        self.tail_anchor = probe.tail_anchor;
        self.tail_anchor_len = probe.tail_anchor_len;
        self.last_refresh_parsed_bytes = probe.last_refresh_parsed_bytes;
        self.journal_write_failed = false;
        self.bumpVersion();
        return true;
    }

    fn cloneReplayStateLocked(self: *const Store) Allocator.Error!Store {
        var copy = Store.initInMemory(self.allocator, self.io);
        errdefer copy.deinit();
        copy.is_scheduler_owner = false;
        copy.next_numeric_id = self.next_numeric_id;
        copy.had_clean_shutdown = self.had_clean_shutdown;
        copy.has_extended_work_schema = self.has_extended_work_schema;
        copy.needs_extended_work_schema = self.needs_extended_work_schema;
        copy.settlement_order = self.settlement_order;
        copy.last_submit_receipt = self.last_submit_receipt;
        copy.submit_receipts = try self.submit_receipts.clone(self.allocator);
        try copy.jobs.ensureTotalCapacityPrecise(self.allocator, self.jobs.items.len);
        for (self.jobs.items) |*job| {
            copy.jobs.appendAssumeCapacity(try job.clone(self.allocator));
        }
        return copy;
    }

    fn swapReplayedStateLocked(self: *Store, other: *Store) void {
        std.mem.swap(std.ArrayList(JobRecord), &self.jobs, &other.jobs);
        std.mem.swap(SubmitReceipts, &self.submit_receipts, &other.submit_receipts);
        self.last_submit_receipt = other.last_submit_receipt;
        self.next_numeric_id = other.next_numeric_id;
        self.had_clean_shutdown = other.had_clean_shutdown;
        self.has_extended_work_schema = other.has_extended_work_schema;
        self.needs_extended_work_schema = other.needs_extended_work_schema;
        self.settlement_order = other.settlement_order;
    }

    pub fn open(allocator: Allocator, io: Io, dir: Dir) !Store {
        return openWithClock(allocator, io, dir, null);
    }

    pub fn openScheduler(allocator: Allocator, io: Io, dir: Dir) !?Store {
        return openWithMode(allocator, io, dir, null, .scheduler_only) catch |err| switch (err) {
            error.SchedulerBusy => null,
            else => return err,
        };
    }

    pub fn openObserver(allocator: Allocator, io: Io, dir: Dir) !Store {
        return openWithMode(allocator, io, dir, null, .observer_only);
    }

    pub fn checkStableRollback(allocator: Allocator, io: Io, dir: Dir) !void {
        var store = initInMemory(allocator, io);
        defer store.deinit();
        store.is_scheduler_owner = false;
        store.file = dir.openFile(io, store_file_name, .{ .mode = .read_only, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        try store.replayAndTruncatePartialTail();
        if (store.replayed_length != store.observed_file_size) return error.IncompleteWorkJournal;
        if (store.has_extended_work_schema or store.needs_extended_work_schema) return error.IncompatibleWorkJournal;
        for (store.jobs.items) |*job| {
            if (job.state.isTerminalOrClosed() or job.boundary.kind != .worktree or job.boundary.status != .prepared) continue;
            const path = job.boundary.worktreePath();
            if (path.len == 0) return error.PreparedCheckoutUnavailable;
            var checkout = Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false }) catch return error.PreparedCheckoutUnavailable;
            defer checkout.close(io);
            const marker = checkout.statFile(io, ".git", .{ .follow_symlinks = false }) catch return error.PreparedCheckoutUnavailable;
            if (marker.kind != .file) return error.PreparedCheckoutUnavailable;
        }
    }

    pub fn openWithClock(allocator: Allocator, io: Io, dir: Dir, now_ms: ?i64) !Store {
        return openWithMode(allocator, io, dir, now_ms, .allow_observer);
    }

    fn openWithMode(allocator: Allocator, io: Io, dir: Dir, now_ms: ?i64, mode: enum { allow_observer, scheduler_only, observer_only }) !Store {
        var self = Store.initInMemory(allocator, io);
        self.now_ms_override = now_ms;
        errdefer self.deinit();

        if (mode == .observer_only) {
            self.is_scheduler_owner = false;
        } else {
            const lock_file = try dir.createFile(io, scheduler_lock_file_name, .{
                .read = true,
                .truncate = false,
                .permissions = .fromMode(0o600),
            });
            self.is_scheduler_owner = lock_file.tryLock(io, .exclusive) catch |err| {
                lock_file.close(io);
                return err;
            };
            self.lock_file = lock_file;
            if (!self.is_scheduler_owner and mode == .scheduler_only) return error.SchedulerBusy;
        }

        self.store_dir = try dir.openDir(io, ".", .{});
        const file = try dir.createFile(io, store_file_name, .{
            .read = true,
            .truncate = false,
            .permissions = .fromMode(0o600),
        });
        self.file = file;

        try self.replayAndTruncatePartialTail();
        if (self.is_scheduler_owner) {
            if (self.needs_extended_work_schema and !self.has_extended_work_schema) {
                try self.appendRecordLocked(.{ .schema = extended_work_schema, .record = "extended_work" });
            }
            try self.reconcileOnStartup();
        }
        return self;
    }

    pub fn refreshObserver(self: *Store) !bool {
        if (self.is_scheduler_owner) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var file = self.file orelse return false;
        var replaced = false;
        if (self.store_dir) |dir| {
            if (dir.statFile(self.io, store_file_name, .{ .follow_symlinks = false })) |disk_stat| {
                if (disk_stat.inode != self.observed_inode) {
                    const reopened = try dir.createFile(self.io, store_file_name, .{
                        .read = true,
                        .truncate = false,
                        .permissions = .fromMode(0o600),
                    });
                    file.close(self.io);
                    self.file = reopened;
                    file = reopened;
                    replaced = true;
                }
            } else |_| {}
        }

        const stat = try file.stat(self.io);
        if (!replaced and
            stat.inode == self.observed_inode and
            stat.size == self.observed_file_size and
            stat.size == self.replayed_length and
            stat.mtime.nanoseconds == self.observed_mtime_ns and
            stat.ctime.nanoseconds == self.observed_ctime_ns)
        {
            return false;
        }

        const can_try_incremental = !replaced and
            stat.inode == self.observed_inode and
            stat.size >= self.replayed_length and
            (stat.size > self.observed_file_size or stat.size > self.replayed_length) and
            self.verifyTailAnchorLocked(file);

        if (can_try_incremental) {
            var staged = try self.cloneReplayStateLocked();
            defer staged.deinit();
            if (staged.replayRangeLocked(file, self.replayed_length, stat.size)) |tail_res| {
                self.observed_file_size = stat.size;
                self.observed_inode = stat.inode;
                self.observed_mtime_ns = stat.mtime.nanoseconds;
                self.observed_ctime_ns = stat.ctime.nanoseconds;
                self.last_refresh_parsed_bytes = tail_res.parsed_bytes;
                self.incremental_tail_count += 1;
                if (tail_res.valid_end > self.replayed_length) {
                    self.swapReplayedStateLocked(&staged);
                    self.replayed_length = tail_res.valid_end;
                    if (tail_res.tail_anchor_len > 0) {
                        self.tail_anchor = tail_res.tail_anchor;
                        self.tail_anchor_len = tail_res.tail_anchor_len;
                    }
                    self.bumpVersion();
                    return true;
                }
                return false;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }

        var replay = Store.initInMemory(self.allocator, self.io);
        replay.is_scheduler_owner = false;
        replay.file = file;
        defer {
            replay.file = null;
            replay.deinit();
        }
        try replay.replayAndTruncatePartialTail();
        if (!replaced and
            replay.replayed_length == self.replayed_length and
            replay.tail_anchor_len == self.tail_anchor_len and
            std.mem.eql(u8, replay.tail_anchor[0..replay.tail_anchor_len], self.tail_anchor[0..self.tail_anchor_len]))
        {
            return false;
        }
        self.swapReplayedStateLocked(&replay);
        self.replayed_length = replay.replayed_length;
        self.observed_file_size = replay.observed_file_size;
        self.observed_inode = replay.observed_inode;
        self.observed_mtime_ns = replay.observed_mtime_ns;
        self.observed_ctime_ns = replay.observed_ctime_ns;
        self.tail_anchor = replay.tail_anchor;
        self.tail_anchor_len = replay.tail_anchor_len;
        self.last_refresh_parsed_bytes = replay.last_refresh_parsed_bytes;
        self.full_rebuild_count += 1;
        self.bumpVersion();
        return true;
    }

    pub fn closeCleanly(self: *Store) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (!self.is_scheduler_owner) return;

        const now_ms = self.nowMs();
        for (self.jobs.items) |*j| {
            if (j.state == .running) {
                self.setJobStateLocked(j, .paused, now_ms);
                j.updated_at_ms = now_ms;
                replaceOwned(self.allocator, &j.waiting_reason, "Paused when client closed") catch {};
                self.persistJobStateLocked(j) catch {};
            }
        }
        self.persistShutdownMarkerLocked(now_ms) catch {};
    }

    pub fn releaseSchedulerLock(self: *Store) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.lock_file) |lf| {
            if (self.is_scheduler_owner) lf.unlock(self.io);
            lf.close(self.io);
            self.lock_file = null;
        }
        self.is_scheduler_owner = false;
    }

    pub fn deinit(self: *Store) void {
        if (self.file) |f| f.close(self.io);
        self.file = null;
        if (self.store_dir) |d| d.close(self.io);
        self.store_dir = null;
        if (self.lock_file) |lf| {
            if (self.is_scheduler_owner) lf.unlock(self.io);
            lf.close(self.io);
        }
        self.lock_file = null;
        for (self.jobs.items) |*j| j.deinit(self.allocator);
        self.jobs.deinit(self.allocator);
        self.submit_receipts.deinit(self.allocator);
    }

    pub fn currentVersion(self: *const Store) u64 {
        return self.version.load(.acquire);
    }

    pub fn isRevCurrent(self: *Store, job_id: []const u8, rev: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const idx = self.findJobIndexLocked(job_id) orelse return false;
        return self.jobs.items[idx].rev == rev;
    }

    fn bumpVersion(self: *Store) void {
        _ = self.version.fetchAdd(1, .release);
        WakePipe.notifyFd(self.scheduler_notify_fd);
    }

    pub fn nowMs(self: *const Store) i64 {
        return self.now_ms_override orelse std.Io.Clock.real.now(self.io).toMilliseconds();
    }

    pub fn setSchedulerNotifyFd(self: *Store, fd: std.posix.fd_t) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.scheduler_notify_fd = fd;
    }

    fn setJobStateLocked(self: *Store, job: *JobRecord, state: JobState, timestamp: i64) void {
        if (state == .ready or state.isFailure() or state == .handled) {
            if (job.settled_order == null) {
                self.settlement_order += 1;
                job.settled_order = self.settlement_order;
                job.settled_at_ms = timestamp;
            }
            if (state != .handled) job.settled_failed = state.isFailure();
        } else if (job.state != state) {
            job.settled_order = null;
            job.settled_failed = false;
        }
        if (job.state == .needs_you and state != .needs_you) {
            clearOwnedStrings(self.allocator, &job.question_choices);
            job.clearOverdue(self.allocator);
        }
        job.setState(state, timestamp);
    }

    fn transitionToOverdueWakeLocked(self: *Store, job: *JobRecord, overdue_ms: i64, waiting_reason: []u8, now_ms: i64) void {
        job.rev += 1;
        if (job.overdue_ms == null) job.pre_overdue_attention = job.workflow.attention;
        job.overdue_ms = overdue_ms;
        self.allocator.free(job.waiting_reason);
        job.waiting_reason = waiting_reason;
        job.announced = false;
        job.workflow.attention = .interrupting;
        self.setJobStateLocked(job, .needs_you, now_ms);
    }

    fn transitionToCapBlockedLocked(self: *Store, job: *JobRecord, cap: CapKind, blocker: []u8, now_ms: i64) void {
        job.clearOverdue(self.allocator);
        job.cap_blocker = cap;
        job.announced = false;
        job.rev += 1;
        self.setJobStateLocked(job, .needs_you, now_ms);
        job.workflow.attention = .interrupting;
        self.allocator.free(job.blocker_text);
        job.blocker_text = blocker;
    }

    fn transitionToQuestionLocked(self: *Store, job: *JobRecord, clean_choices: [][]u8, now_ms: i64) void {
        job.clearOverdue(self.allocator);
        self.setJobStateLocked(job, .needs_you, now_ms);
        job.updated_at_ms = now_ms;
        job.last_contact_ms = now_ms;
        job.announced = false;
        freeOwnedStrings(self.allocator, job.question_choices);
        job.question_choices = clean_choices;
    }

    fn transitionToSettledFailureNeedsYouLocked(self: *Store, job: *JobRecord, blocker_copy: []u8, timestamp: i64) void {
        job.clearOverdue(self.allocator);
        self.allocator.free(job.blocker_text);
        job.blocker_text = blocker_copy;
        job.workflow.attention = .interrupting;
        job.announced = false;
        job.finished_at_ms = timestamp;
        job.rev += 1;
        job.updated_at_ms = timestamp;
        self.setJobStateLocked(job, .needs_you, timestamp);
        self.settlement_order += 1;
        job.settled_order = self.settlement_order;
        job.settled_at_ms = timestamp;
        job.settled_failed = true;
    }

    fn transitionToHandledLocked(self: *Store, job: *JobRecord, now_ms: i64, mark_announced: bool, force_settled_failed: ?bool) void {
        job.clearOverdue(self.allocator);
        self.setJobStateLocked(job, .handled, now_ms);
        job.handled_at_ms = now_ms;
        job.updated_at_ms = now_ms;
        if (mark_announced) job.announced = true;
        if (force_settled_failed) |failed| job.settled_failed = failed;
    }

    fn degradeScheduledWithoutWakeLocked(self: *Store, job: *JobRecord, now_ms: i64) !void {
        const note = "Scheduled job is missing wake metadata; paused on startup for review.";
        try job.events.ensureUnusedCapacity(self.allocator, 1);
        try replaceOwned(self.allocator, &job.waiting_reason, "Missing wake metadata");
        self.setJobStateLocked(job, .paused, now_ms);
        job.updated_at_ms = now_ms;
        job.events.appendAssumeCapacity(.{
            .kind = .status,
            .timestamp_ms = now_ms,
            .rev = job.rev,
            .text = try self.allocator.dupe(u8, note),
        });
        try self.persistEventLocked(job.id, .status, now_ms, job.rev, note);
        try self.persistJobStateLocked(job);
    }

    fn findJobIndexLocked(self: *const Store, id_or_handle: []const u8) ?usize {
        const trimmed = std.mem.trim(u8, id_or_handle, " \t\r\n");
        if (trimmed.len == 0) return null;

        for (self.jobs.items, 0..) |j, idx| {
            if (std.mem.eql(u8, j.id, trimmed)) return idx;
        }

        const num_str = if (trimmed[0] == '#') trimmed[1..] else trimmed;
        if (std.fmt.parseInt(u64, num_str, 10)) |num| {
            for (self.jobs.items, 0..) |j, idx| {
                if (j.numeric_id == num) return idx;
            }
        } else |_| {}
        return null;
    }

    fn recipientValue(j: *const JobRecord) []const u8 {
        return if (j.recipient_kind == .delegation)
            j.recipient_job_id orelse "delegation"
        else
            @tagName(j.recipient_kind);
    }

    fn formatRecipientLabelLocked(self: *const Store, j: *const JobRecord) Allocator.Error![]u8 {
        return switch (j.recipient_kind) {
            .main_thread => self.allocator.dupe(u8, "Main thread"),
            .user => self.allocator.dupe(u8, "User"),
            .delegation => blk: {
                if (j.recipient_job_id) |rid| {
                    if (self.findJobIndexLocked(rid)) |idx| {
                        const target = &self.jobs.items[idx];
                        break :blk std.fmt.allocPrint(self.allocator, "#{d} {s}", .{ target.numeric_id, target.title });
                    }
                    break :blk self.allocator.dupe(u8, rid);
                }
                break :blk self.allocator.dupe(u8, "Parent job");
            },
        };
    }

    pub const LineageBudget = struct {
        caps: RunawayCaps,
        reschedules: u32 = 0,
        iterations: u32 = 0,
        runtime_ms: i64 = 0,

        pub fn remainingRuntimeMs(self: LineageBudget, now_ms: i64) ?i64 {
            var left: ?i64 = null;
            if (self.caps.max_runtime_ms) |limit| left = limit -| self.runtime_ms;
            if (self.caps.expires_at_ms) |expiry| {
                const expiry_left = expiry -| now_ms;
                left = if (left) |cur| @min(cur, expiry_left) else expiry_left;
            }
            return left;
        }

        fn exceeded(self: LineageBudget, now_ms: i64, reschedule: bool, iteration: bool) ?CapKind {
            if (self.caps.expires_at_ms) |expiry| if (now_ms >= expiry) return .expiry;
            if (self.caps.max_runtime_ms) |limit| if (self.runtime_ms >= limit) return .runtime;
            if (reschedule and self.reschedules >= self.caps.max_reschedules) return .reschedules;
            if (iteration and self.iterations >= self.caps.max_iterations) return .iterations;
            return null;
        }
    };

    fn lineageBudgetLocked(self: *const Store, root: *const JobRecord, now_ms: i64) LineageBudget {
        var budget: LineageBudget = .{ .caps = root.workflow.caps orelse .{} };
        for (self.jobs.items) |*job| {
            if (!std.mem.eql(u8, root.id, job.rootId())) continue;
            if (job.workflow.caps) |caps| budget.caps = budget.caps.tighten(caps);
            budget.reschedules +|= job.reschedules;
            budget.iterations +|= job.iterations;
            budget.runtime_ms +|= job.runtimeAt(now_ms);
        }
        return budget;
    }

    pub fn lineageBudget(self: *Store, id: []const u8) ?LineageBudget {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = &self.jobs.items[self.findJobIndexLocked(id) orelse return null];
        if (!job.authorized) return null;
        const root = &self.jobs.items[self.findJobIndexLocked(job.rootId()) orelse return null];
        return self.lineageBudgetLocked(root, self.nowMs());
    }

    pub fn findExternalTrigger(self: *Store, identity: idempotency.Identity) (Allocator.Error || error{IdempotencyConflict})!?AuthorizedRef {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.jobs.items) |job| {
            const saved = job.trigger_identity orelse continue;
            if (!std.mem.eql(u8, &identity.key, &saved.key)) continue;
            try identity.check(saved.request);
            const id = try self.allocator.dupe(u8, job.id);
            errdefer self.allocator.free(id);
            return .{
                .id = id,
                .numeric_id = job.numeric_id,
                .title = try self.allocator.dupe(u8, job.title),
                .state = job.state,
            };
        }
        return null;
    }

    pub fn findSubmitReceipt(self: *Store, identity: idempotency.Identity) error{IdempotencyConflict}!?idempotency.SubmitReceipt {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const saved = self.submit_receipts.get(identity.key) orelse return null;
        try identity.check(saved.identity.request);
        return saved.receipt;
    }

    pub fn lastSubmitReceipt(self: *Store) ?idempotency.SubmitReceipt {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.last_submit_receipt;
    }

    pub fn persistSubmitReceipt(self: *Store, identity: idempotency.Identity, receipt: idempotency.SubmitReceipt) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        if (self.submit_receipts.contains(identity.key)) return error.DuplicateSubmitReceipt;
        try self.submit_receipts.ensureUnusedCapacity(self.allocator, 1);
        const record: SubmissionRecord = .{ .identity = identity, .receipt = receipt };
        try self.appendRecordLocked(record);
        self.submit_receipts.putAssumeCapacityNoClobber(identity.key, record);
        self.last_submit_receipt = receipt;
    }

    pub fn createJob(self: *Store, opts: CreateJobOptions) !AuthorizedRef {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        return self.createJobLocked(opts, true);
    }

    fn createJobLocked(self: *Store, opts: CreateJobOptions, persist: bool) !AuthorizedRef {
        if (opts.recipient_kind == .delegation) {
            const id = opts.recipient_job_id orelse return error.MissingRecipientDelegationId;
            const idx = self.findJobIndexLocked(id) orelse return error.UnknownRecipientDelegation;
            const target = &self.jobs.items[idx];
            if (!target.authorized or !std.mem.eql(u8, target.id, id)) return error.UnknownRecipientDelegation;
        }

        const now_ms = opts.now_ms orelse self.nowMs();
        const numeric_id = self.next_numeric_id;
        const owned_id = if (opts.id_override) |custom| blk: {
            if (!isValidDelegationId(custom)) return error.InvalidDelegationId;
            if (self.findJobIndexLocked(custom) != null) return error.DuplicateDelegationId;
            break :blk try self.allocator.dupe(u8, custom);
        } else try std.fmt.allocPrint(self.allocator, "dlg_{d}", .{numeric_id});
        errdefer self.allocator.free(owned_id);

        const requested_parent = opts.parent_id orelse if (opts.workflow.handoff_packet) |packet| packet.parent_id else null;
        const parent = if (requested_parent) |id| &self.jobs.items[self.findJobIndexLocked(id) orelse return error.UnknownParentDelegation] else null;
        if (parent) |job| {
            if (!job.authorized) return error.UnknownParentDelegation;
            if (opts.parent_rev) |rev| {
                if (job.rev != rev or job.state != .running) return error.StaleDelegation;
            }
        } else if (opts.parent_rev != null) return error.UnknownParentDelegation;
        const root_id = if (parent) |job| job.rootId() else owned_id;
        const root = if (parent != null) &self.jobs.items[self.findJobIndexLocked(root_id) orelse return error.UnknownParentDelegation] else null;
        const chain_depth = if (parent) |job| job.chain_depth + 1 else 0;
        const reschedule = parent != null and (opts.timer != null or opts.workflow.wake != null or opts.workflow.handoff_packet != null);
        var workflow_input = opts.workflow;
        if (workflow_input.expect != null and ((opts.boundary orelse isolation.Boundary.Spec{ .kind = opts.isolation }).kind != .worktree or
            (workflow_input.wake != null and workflow_input.wake.?.target != .worker))) return error.DeliveryRequiresWorktree;
        if (workflow_input.wake) |*wake| {
            if (wake.trigger.isRecurring()) {
                if (parent != null) return error.WorkerRecurringWakeForbidden;
                if (opts.timer != null) return error.ConflictingWakeTimers;
                if (wake.trigger.every_ms != null and wake.trigger.cron != null) return error.ConflictingWakeTimers;
                if (wake.trigger.barrier != null or wake.trigger.watch != null) return error.ConflictingWakeTimers;
                if (wake.trigger.every_ms) |every_ms| {
                    _ = try workflow_options.everyInterval(every_ms);
                    if (wake.trigger.run_after_ms == null) {
                        wake.trigger.run_after_ms = now_ms +| every_ms;
                    }
                }
                if (wake.trigger.cron) |cron_expr| {
                    const trimmed = std.mem.trim(u8, cron_expr, " \t\r\n");
                    const next_ms = try workflow_options.nextCronFireMs(trimmed, now_ms);
                    wake.trigger.cron = trimmed;
                    if (wake.trigger.run_after_ms == null) {
                        wake.trigger.run_after_ms = next_ms;
                    }
                }
            }
        }
        if (opts.timer) |timer| {
            var wake = workflow_input.wake orelse WakeSpec{};
            if (wake.trigger.run_after_ms != null) return error.ConflictingWakeTimers;
            wake.trigger.run_after_ms = try timer.runAfterMs(now_ms);
            workflow_input.wake = wake;
        }
        if (parent != null) workflow_input.authority = .advisory;
        if (reschedule or workflow_input.wake != null or
            workflow_input.caps != null or workflow_input.gates.len != 0)
        {
            try self.resolveLineageCapsLocked(parent, root, now_ms, reschedule, persist, &workflow_input);
        }

        if (workflow_input.wake) |*wake| {
            try self.validateWakeTriggerLocked(wake.*);
            if (wake.trigger.barrier) |barrier| {
                if (barrier.evidence_only) wake.trigger.fresh_context = true;
            }
        }

        const clean_goal = try sanitizePublicText(self.allocator, if (workflow_input.handoff_packet) |packet| packet.goal else opts.goal);
        errdefer self.allocator.free(clean_goal);

        const owned_title = try normalizeTitle(self.allocator, opts.title orelse clean_goal);
        errdefer self.allocator.free(owned_title);

        if (workflow_input.wake != null or workflow_input.handoff_packet != null) {
            var packet = workflow_input.handoff_packet orelse HandoffPacket{ .goal = clean_goal };
            packet.goal = clean_goal;
            packet.parent_id = if (parent) |job| job.id else null;
            packet.lineage_root_id = root_id;
            workflow_input.handoff_packet = packet;
        }
        const workflow = try workflow_input.clone(self.allocator);
        errdefer workflow.deinit(self.allocator);
        const lineage = try self.allocator.dupe(u8, root_id);
        errdefer self.allocator.free(lineage);

        const owned_parent = if (parent) |job| try self.allocator.dupe(u8, job.id) else null;
        errdefer if (owned_parent) |p| self.allocator.free(p);

        const owned_recipient_job = if (opts.recipient_job_id) |r| try self.allocator.dupe(u8, r) else null;
        errdefer if (owned_recipient_job) |r| self.allocator.free(r);

        const default_next: []const u8 = switch (opts.recipient_kind) {
            .main_thread => "Summarize findings for the user, route them, or request rework.",
            .delegation => "Use delivered evidence in the target delegation.",
            .user => "Review the result when ready.",
        };
        const owned_next = try sanitizePublicText(self.allocator, if (opts.next_action.len > 0) opts.next_action else default_next);
        errdefer self.allocator.free(owned_next);

        const target = opts.target orelse if (opts.cwd orelse opts.repo_root) |cwd|
            try isolation.Target.fromPaths(opts.repo_root orelse cwd, cwd)
        else
            null;
        if (target) |value| if (!value.valid()) return error.InvalidDelegationTarget;
        const boundary_spec = opts.boundary orelse isolation.Boundary.Spec{ .kind = opts.isolation };
        if (!boundary_spec.valid()) return error.InvalidBoundarySpec;
        if (opts.parent_rev != null) {
            try validateWakeBoundaryInheritance(parent.?, target, boundary_spec);
        }
        const owned_target = if (target) |value| try value.clone(self.allocator) else null;
        errdefer if (owned_target) |value| value.deinit(self.allocator);
        const boundary = try isolation.Boundary.init(boundary_spec, self.allocator);
        errdefer boundary.deinit(self.allocator);
        const model_name = try self.allocator.dupe(u8, opts.model_name);
        errdefer self.allocator.free(model_name);
        var rec = JobRecord{
            .id = owned_id,
            .numeric_id = numeric_id,
            .parent_id = owned_parent,
            .lineage_root_id = lineage,
            .chain_depth = chain_depth,
            .workflow = workflow,
            .reschedules = @intFromBool(reschedule),
            .iterations = 0,
            .title = owned_title,
            .goal = clean_goal,
            .recipient_kind = opts.recipient_kind,
            .recipient_job_id = owned_recipient_job,
            .next_action = owned_next,
            .state = if (workflow.wake != null) .scheduled else .queued,
            .location = opts.location,
            .target = owned_target,
            .boundary = boundary,
            .model_name = model_name,
            .reasoning_effort = opts.reasoning_effort,
            .trigger_identity = opts.trigger_identity,
            .created_at_ms = now_ms,
            .updated_at_ms = now_ms,
            .last_contact_ms = now_ms,
            .waiting_reason = &.{},
            .blocker_text = &.{},
            .last_progress = &.{},
            .outcome = &.{},
            .last_steer_text = &.{},
        };
        errdefer rec.events.deinit(self.allocator);

        const req_ev = TranscriptEvent{
            .kind = .request,
            .timestamp_ms = now_ms,
            .rev = 0,
            .text = try self.allocator.dupe(u8, rec.goal),
        };
        errdefer self.allocator.free(req_ev.text);
        try rec.events.append(self.allocator, req_ev);

        const ref_id = try self.allocator.dupe(u8, rec.id);
        errdefer self.allocator.free(ref_id);
        const ref_title = try self.allocator.dupe(u8, rec.title);
        errdefer self.allocator.free(ref_title);
        try self.jobs.ensureUnusedCapacity(self.allocator, 1);
        if (rec.state == .scheduled) {
            try rec.events.ensureUnusedCapacity(self.allocator, 1);
            const text = try self.allocator.dupe(u8, EventKind.wake_scheduled.label());
            errdefer self.allocator.free(text);
            const offset = if (persist) try self.persistJobCreatedLocked(&rec) else null;
            rec.events.appendAssumeCapacity(.{ .kind = .wake_scheduled, .timestamp_ms = now_ms, .text = text, .journal_offset = offset });
        } else if (persist) _ = try self.persistJobCreatedLocked(&rec);
        self.jobs.appendAssumeCapacity(rec);
        self.next_numeric_id += 1;
        if (persist) self.bumpVersion();

        return .{ .id = ref_id, .numeric_id = numeric_id, .title = ref_title, .state = rec.state, .run_after_ms = if (rec.workflow.wake) |wake| wake.trigger.run_after_ms else null };
    }

    fn resolveLineageCapsLocked(
        self: *Store,
        parent: ?*const JobRecord,
        root: ?*const JobRecord,
        now_ms: i64,
        reschedule: bool,
        persist: bool,
        workflow_input: *WorkflowSpec,
    ) !void {
        const ceilings: RunawayCaps = .{
            .max_reschedules = 64,
            .max_iterations = 50,
            .max_runtime_ms = null,
            .expires_at_ms = null,
        };
        const requested = workflow_input.caps orelse if (root != null) ceilings else RunawayCaps{};

        var budget: LineageBudget = if (root) |job| self.lineageBudgetLocked(job, now_ms) else .{ .caps = ceilings };
        budget.caps = budget.caps.tighten(requested);
        if (budget.caps.max_runtime_ms) |limit| if (limit < 0) return error.InvalidLineageCaps;
        if (parent) |job| {
            if (job.cap_blocker != null) return error.LineageCapReached;
            if (budget.exceeded(now_ms, reschedule, false)) |cap| {
                if (persist) try self.escalateCapLocked(job.id, cap, budget, now_ms, "");
                return error.LineageCapReached;
            }
        }
        workflow_input.caps = budget.caps;
    }

    fn validateWakeTriggerLocked(self: *const Store, wake: WakeSpec) !void {
        const trigger = wake.trigger;
        if (trigger.isRecurring()) {
            if (trigger.every_ms != null and trigger.cron != null) return error.ConflictingWakeTimers;
            if (trigger.barrier != null or trigger.watch != null) return error.ConflictingWakeTimers;
            if (trigger.every_ms) |every_ms| _ = try workflow_options.everyInterval(every_ms);
            if (trigger.cron) |cron_expr| _ = try workflow_options.CronSchedule.parse(cron_expr);
        }
        if (trigger.watch) |watch| {
            if (watch.cmd.len == 0 or std.mem.indexOfScalar(u8, watch.cmd, 0) != null or
                watch.interval_ms <= 0 or watch.timeout_ms <= 0 or watch.probe_timeout_ms == 0) return error.InvalidWatchProbe;
        }
        if (trigger.barrier) |barrier| {
            if (barrier.after.len == 0 or barrier.after.len > max_barrier_dependencies) return error.InvalidWakeBarrier;
            for (barrier.after) |id| {
                const dep = self.findJobIndexLocked(id) orelse return error.UnknownWakeDependency;
                if (!self.jobs.items[dep].authorized) return error.UnknownWakeDependency;
            }
        }
    }

    fn validateWakeBoundaryInheritance(
        parent: *const JobRecord,
        target: ?isolation.Target,
        boundary_spec: isolation.Boundary.Spec,
    ) !void {
        const source = parent.boundary.spec();
        const same_boundary = source.kind == boundary_spec.kind and
            std.mem.eql(u8, source.profile orelse "", boundary_spec.profile orelse "");
        const local_readonly = boundary_spec.kind == .readonly and (source.kind == .shared or source.kind == .worktree);
        if (!same_boundary and !local_readonly) return error.WakeBoundaryExpansion;
        if ((parent.target == null) != (target == null)) return error.WakeBoundaryExpansion;
        if (parent.target) |source_target| {
            if (!std.mem.eql(u8, source_target.repo, target.?.repo) or
                !std.mem.eql(u8, source_target.subdir, target.?.subdir) or
                !std.mem.eql(u8, source_target.baseCommit orelse "", target.?.baseCommit orelse "")) return error.WakeBoundaryExpansion;
        }
    }

    const max_barrier_dependencies = 32;

    pub const WakeTick = struct {
        now_ms: i64,
        next_due_ms: ?i64 = null,
        changed: bool = false,

        fn consider(self: *WakeTick, timestamp: i64) void {
            self.next_due_ms = @min(self.next_due_ms orelse timestamp, timestamp);
        }
    };

    pub fn evaluateWakes(self: *Store) !WakeTick {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var tick: WakeTick = .{ .now_ms = self.nowMs() };
        if (!self.is_scheduler_owner) return tick;
        defer if (tick.changed) self.bumpVersion();
        const initial_count = self.jobs.items.len;
        var idx: usize = 0;
        while (idx < initial_count) : (idx += 1) {
            const job = &self.jobs.items[idx];
            if (job.state != .scheduled or !job.authorized) continue;
            if (job.workflow.caps) |caps| if (caps.expires_at_ms) |expiry| {
                if (expiry <= tick.now_ms) {
                    if (!try self.checkActiveBudgetLocked(job, tick.now_ms, false)) tick.changed = true;
                    continue;
                }
                tick.consider(expiry);
            };
            if (try self.evaluateWakeLocked(idx, &tick)) tick.changed = true;
        }
        return tick;
    }

    fn nextRecurringFireMs(trigger: WakeTrigger, due_ms: i64, now_ms: i64) !i64 {
        if (due_ms > now_ms) return due_ms;
        if (trigger.every_ms) |interval| {
            const elapsed = now_ms -| due_ms;
            const steps = @divFloor(elapsed, interval) + 1;
            return due_ms +| (steps *| interval);
        }
        if (trigger.cron) |expr| {
            return workflow_options.nextCronFireMs(expr, now_ms);
        }
        return error.InvalidWakeTime;
    }

    fn hasActiveRecurringChildLocked(self: *const Store, standing: *const JobRecord) bool {
        const main_target = if (standing.workflow.wake) |wake| wake.target == .main else false;
        for (self.jobs.items) |*child| {
            if (!child.authorized) continue;
            const pid = child.parent_id orelse continue;
            if (!std.mem.eql(u8, pid, standing.id)) continue;
            if (child.state.isActive() or (main_target and child.state == .ready)) return true;
        }
        return false;
    }

    fn spawnRecurringChildLocked(self: *Store, parent_idx: usize, now_ms: i64) !usize {
        const parent = &self.jobs.items[parent_idx];
        const wake = parent.workflow.wake orelse return error.InvalidWakeSchedule;
        const numeric_id = self.next_numeric_id;
        const child_id = try std.fmt.allocPrint(self.allocator, "dlg_{d}", .{numeric_id});
        errdefer self.allocator.free(child_id);

        const owned_parent_id = try self.allocator.dupe(u8, parent.id);
        errdefer self.allocator.free(owned_parent_id);
        const owned_lineage = try self.allocator.dupe(u8, child_id);
        errdefer self.allocator.free(owned_lineage);
        const owned_title = try self.allocator.dupe(u8, parent.title);
        errdefer self.allocator.free(owned_title);
        const owned_goal = try self.allocator.dupe(u8, parent.goal);
        errdefer self.allocator.free(owned_goal);
        const owned_recipient_job = if (parent.recipient_job_id) |r| try self.allocator.dupe(u8, r) else null;
        errdefer if (owned_recipient_job) |r| self.allocator.free(r);
        const owned_next = try self.allocator.dupe(u8, parent.next_action);
        errdefer self.allocator.free(owned_next);
        const owned_target = if (parent.target) |t| try t.clone(self.allocator) else null;
        errdefer if (owned_target) |t| t.deinit(self.allocator);
        const owned_boundary = try isolation.Boundary.init(parent.boundary.spec(), self.allocator);
        errdefer owned_boundary.deinit(self.allocator);
        const owned_model = try self.allocator.dupe(u8, parent.model_name);
        errdefer self.allocator.free(owned_model);

        var packet: HandoffPacket = parent.workflow.handoff_packet orelse .{ .goal = parent.goal };
        packet.goal = parent.goal;
        packet.parent_id = parent.id;
        packet.lineage_root_id = child_id;
        const merged_context: ?[]u8 = if (parent.last_steer_text.len > 0) blk: {
            if (packet.context) |ctx| {
                break :blk try std.fmt.allocPrint(self.allocator, "{s}\n\nStanding wake guidance: {s}", .{ ctx, parent.last_steer_text });
            }
            break :blk try std.fmt.allocPrint(self.allocator, "Standing wake guidance: {s}", .{parent.last_steer_text});
        } else null;
        defer if (merged_context) |ctx| self.allocator.free(ctx);
        if (merged_context) |ctx| packet.context = ctx;

        const child_wake: ?WakeSpec = if (wake.target == .main) .{
            .target = .main,
            .missed_policy = wake.missed_policy,
            .trigger = .{
                .run_after_ms = now_ms,
                .fresh_context = wake.trigger.fresh_context,
            },
        } else null;

        const child_workflow_input: WorkflowSpec = .{
            .wake = child_wake,
            .attention = parent.workflow.attention,
            .authority = .advisory,
            .handoff_packet = packet,
            .caps = parent.workflow.caps,
            .gates = parent.workflow.gates,
            .max_gate_retries = parent.workflow.max_gate_retries,
        };
        const child_workflow = try child_workflow_input.clone(self.allocator);
        errdefer child_workflow.deinit(self.allocator);

        var rec = JobRecord{
            .id = child_id,
            .numeric_id = numeric_id,
            .parent_id = owned_parent_id,
            .lineage_root_id = owned_lineage,
            .chain_depth = parent.chain_depth + 1,
            .workflow = child_workflow,
            .reschedules = 0,
            .iterations = 0,
            .title = owned_title,
            .goal = owned_goal,
            .recipient_kind = parent.recipient_kind,
            .recipient_job_id = owned_recipient_job,
            .next_action = owned_next,
            .state = if (child_wake != null) .scheduled else .queued,
            .location = parent.location,
            .target = owned_target,
            .boundary = owned_boundary,
            .model_name = owned_model,
            .reasoning_effort = parent.reasoning_effort,
            .created_at_ms = now_ms,
            .updated_at_ms = now_ms,
            .last_contact_ms = now_ms,
            .waiting_reason = &.{},
            .blocker_text = &.{},
            .last_progress = &.{},
            .outcome = &.{},
            .last_steer_text = &.{},
        };
        errdefer rec.events.deinit(self.allocator);

        const req_ev = TranscriptEvent{
            .kind = .request,
            .timestamp_ms = now_ms,
            .rev = 0,
            .text = try self.allocator.dupe(u8, rec.goal),
        };
        errdefer self.allocator.free(req_ev.text);
        try rec.events.append(self.allocator, req_ev);

        try self.jobs.ensureUnusedCapacity(self.allocator, 1);
        if (rec.state == .scheduled) {
            try rec.events.ensureUnusedCapacity(self.allocator, 1);
            const text = try self.allocator.dupe(u8, EventKind.wake_scheduled.label());
            errdefer self.allocator.free(text);
            const offset = try self.persistJobCreatedLocked(&rec);
            rec.events.appendAssumeCapacity(.{ .kind = .wake_scheduled, .timestamp_ms = now_ms, .text = text, .journal_offset = offset });
        } else {
            _ = try self.persistJobCreatedLocked(&rec);
        }
        const child_idx = self.jobs.items.len;
        self.jobs.appendAssumeCapacity(rec);
        self.next_numeric_id += 1;
        return child_idx;
    }

    fn fireRecurringWakeLocked(self: *Store, job_idx: usize, now_ms: i64, reason: []const u8) !bool {
        const wake = self.jobs.items[job_idx].workflow.wake orelse return false;
        const due_ms = wake.trigger.run_after_ms orelse self.jobs.items[job_idx].created_at_ms;
        const next_ms = try nextRecurringFireMs(wake.trigger, due_ms, now_ms);
        const is_main = wake.target == .main;
        const child_idx = try self.spawnRecurringChildLocked(job_idx, now_ms);
        if (is_main) {
            try self.publishWorkflowEventLocked(&self.jobs.items[child_idx], .{ .wake_fired = .{
                .reason = reason,
            } }, now_ms, true, null);
        }
        const child_id = try self.allocator.dupe(u8, self.jobs.items[child_idx].id);
        defer self.allocator.free(child_id);
        try self.publishWorkflowEventLocked(&self.jobs.items[job_idx], .{ .wake_fired = .{
            .reason = reason,
            .child_id = child_id,
            .next_run_after_ms = next_ms,
        } }, now_ms, true, null);
        return true;
    }

    fn evaluateWakeLocked(self: *Store, job_idx: usize, tick: *WakeTick) !bool {
        const job = &self.jobs.items[job_idx];
        const wake = job.workflow.wake orelse return false;
        const trigger = wake.trigger;
        if (trigger.isRecurring()) {
            const due_ms = trigger.run_after_ms orelse job.created_at_ms;
            if (due_ms > tick.now_ms) {
                tick.consider(due_ms);
                return false;
            }
            if (!try self.checkActiveBudgetLocked(job, tick.now_ms, false)) return true;
            const overdue_ms = tick.now_ms -| due_ms;
            if (overdue_ms > missed_wake_grace_ms) {
                switch (wake.missed_policy) {
                    .ask => {
                        try self.publishWorkflowEventLocked(job, .{ .wake_overdue = .{ .overdue_ms = overdue_ms } }, tick.now_ms, true, null);
                        return true;
                    },
                    .drop => {
                        const next_ms = try nextRecurringFireMs(trigger, due_ms, tick.now_ms);
                        try self.publishWorkflowEventLocked(job, .{ .wake_disposition = .{
                            .action = .skip_missed,
                            .reason = "Missed recurring ticks skipped by policy",
                            .run_after_ms = next_ms,
                        } }, tick.now_ms, true, null);
                        tick.consider(next_ms);
                        return true;
                    },
                    .fire_once => {},
                }
            }
            if (self.hasActiveRecurringChildLocked(job)) {
                const next_ms = try nextRecurringFireMs(trigger, due_ms, tick.now_ms);
                try self.publishWorkflowEventLocked(job, .{ .wake_disposition = .{
                    .action = .skip_overlap,
                    .reason = "Skipped overlapping tick while prior child is active",
                    .run_after_ms = next_ms,
                } }, tick.now_ms, true, null);
                tick.consider(next_ms);
                return true;
            }
            const fired = try self.fireRecurringWakeLocked(job_idx, tick.now_ms, "Recurring wake due");
            if (self.jobs.items[job_idx].workflow.wake) |updated_wake| {
                if (updated_wake.trigger.run_after_ms) |next_ms| tick.consider(next_ms);
            }
            return fired;
        }
        if (trigger.watch) |watch| {
            const deadline = watchDeadline(job, watch);
            if (deadline <= tick.now_ms) return self.fireWatchLocked(job, tick.now_ms, "watch_timeout", null);
            tick.consider(deadline);
        }
        const conditions = try self.wakePreconditionsLocked(job, tick);
        const first = switch (conditions) {
            .waiting => return false,
            .dropped => return true,
            .eligible => |dependency| dependency,
        };
        if (trigger.watch != null) {
            if (lastProbe(job)) |previous| {
                if (previous.match) |match| return self.fireWatchLocked(job, tick.now_ms, @tagName(match), first);
                if (previous.next_probe_ms > tick.now_ms) tick.consider(previous.next_probe_ms);
            }
            return false;
        }
        if (!try self.checkActiveBudgetLocked(job, tick.now_ms, false)) return true;
        return self.publishWakeLocked(job, tick.now_ms, .{
            .reason = if (trigger.barrier != null) "Waiting dependencies satisfied" else "Scheduled wake due",
        }, first);
    }

    fn publishWakeLocked(self: *Store, job: *JobRecord, now_ms: i64, wake: @FieldType(WorkflowEvent, "wake_fired"), dependency: ?*const JobRecord) !bool {
        const wake_spec = job.workflow.wake orelse return false;
        const trigger = wake_spec.trigger;
        var outcomes: [max_barrier_dependencies][]const u8 = undefined;
        var count: usize = 0;
        defer for (outcomes[0..count]) |outcome| self.allocator.free(outcome);
        if (trigger.barrier != null and dependency != null) {
            const barrier = trigger.barrier.?;
            for (barrier.after[0..@min(barrier.after.len, outcomes.len)]) |id| {
                const dep = &self.jobs.items[self.findJobIndexLocked(id).?];
                outcomes[count] = try self.formatDependencyOutcomeLocked(dep, barrier.evidence_only);
                count += 1;
            }
        }
        var payload = wake;
        if (trigger.barrier != null and trigger.barrier.?.mode == .any) {
            payload.dependency_id = if (dependency) |dep| dep.id else null;
        }
        payload.dependency_outcomes = outcomes[0..count];
        try self.publishWorkflowEventLocked(job, .{ .wake_fired = payload }, now_ms, true, null);
        return true;
    }

    const WakePreconditions = union(enum) { waiting, dropped, eligible: ?*const JobRecord };

    fn wakePreconditionsLocked(self: *Store, job: *JobRecord, tick: *WakeTick) !WakePreconditions {
        const wake_spec = job.workflow.wake orelse return .waiting;
        const trigger = wake_spec.trigger;
        var eligible_at = @max(job.created_at_ms, trigger.run_after_ms orelse job.created_at_ms);
        var first: ?*const JobRecord = null;
        var all_settled_at = eligible_at;
        if (trigger.barrier) |barrier| {
            var settled: usize = 0;
            for (barrier.after) |id| {
                const dep = &self.jobs.items[self.findJobIndexLocked(id) orelse return .waiting];
                if (dep.settled_failed and barrier.on_dependency_failed == .cancel) {
                    const reason = try std.fmt.allocPrint(self.allocator, "Dependency {s} failed or was cancelled", .{dep.id});
                    defer self.allocator.free(reason);
                    try self.publishWorkflowEventLocked(job, .{ .wake_disposition = .{ .action = .drop, .reason = reason } }, tick.now_ms, true, null);
                    return .dropped;
                }
                const order = dep.settled_order orelse continue;
                settled += 1;
                all_settled_at = @max(all_settled_at, dep.settled_at_ms);
                if (first == null or order < first.?.settled_order.?) first = dep;
            }
            if (first == null or (barrier.mode == .all and settled != barrier.after.len)) return .waiting;
            eligible_at = if (barrier.mode == .all) all_settled_at else @max(eligible_at, first.?.settled_at_ms);
        }
        if (eligible_at > tick.now_ms) {
            tick.consider(eligible_at);
            return .waiting;
        }
        return .{ .eligible = first };
    }

    pub const WatchWork = struct {
        arena: std.heap.ArenaAllocator,
        id: []const u8,
        rev: u64,
        boundary: isolation.Boundary,
        target: ?isolation.Target,
        spec: WatchProbeSpec,
        deadline_ms: i64,

        pub fn deinit(self: *WatchWork) void {
            self.arena.deinit();
        }
    };

    const ProbeRecord = @FieldType(WorkflowEvent, "wake_probe");

    fn watchDeadline(job: *const JobRecord, watch: WatchProbeSpec) i64 {
        const deadline = job.created_at_ms +| watch.timeout_ms;
        if (job.last_snoozed_until_ms) |until| return @max(deadline, until +| watch.timeout_ms);
        return deadline;
    }

    fn probeAt(job: *const JobRecord, index: ?usize) ?ProbeRecord {
        const idx = index orelse return null;
        return job.events.items[idx].workflow.?.wake_probe;
    }

    fn lastProbe(job: *const JobRecord) ?ProbeRecord {
        return probeAt(job, job.last_probe_index);
    }

    fn lastProbeEvidence(job: *const JobRecord) ?[]const u8 {
        const probe = probeAt(job, job.last_probe_evidence_index) orelse return null;
        return probe.evidence;
    }

    fn classifyWatchProbe(
        spec: WatchProbeSpec,
        result: ProbeRecord,
        previous: ?ProbeRecord,
        baseline: ?ProbeRecord,
        last_evidence: ?ProbeRecord,
        now_ms: i64,
        deadline_ms: i64,
    ) ProbeRecord {
        var probe = result;
        probe.probe_count = (if (previous) |last| last.probe_count else @as(u64, 0)) +| 1;
        probe.next_probe_ms = now_ms +| @max(spec.interval_ms, WatchProbeSpec.min_interval_ms);
        if (probe.timed_out or probe.execution_error != null) return probe;

        const exit_changed = if (baseline) |last| probe.exit_code != last.exit_code else false;
        const output_changed = if (baseline) |last| !std.mem.eql(u8, last.output_hash orelse "", probe.output_hash orelse "") else false;
        probe.changed = exit_changed or output_changed;
        if (now_ms < deadline_ms) {
            if (spec.expect_exit != null and probe.exit_code == spec.expect_exit) {
                probe.match = .watch_expect_exit;
            } else if (spec.on_change_only and exit_changed) {
                probe.match = .watch_exit_changed;
            } else if (spec.on_change_only and output_changed) {
                probe.match = .watch_output_changed;
            }
        }
        if (last_evidence) |evidence| {
            if (!evidence.timed_out and baseline != null and !probe.changed and probe.match == null) probe.evidence = null;
        }
        return probe;
    }

    pub fn claimDueWatch(self: *Store, filter: ClaimFilter) !?WatchWork {
        if (!self.is_scheduler_owner) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var tick: WakeTick = .{ .now_ms = self.nowMs() };
        for (self.jobs.items) |*job| {
            if (!job.isArmedWake() or !job.authorized) continue;
            const wake_spec = job.workflow.wake orelse continue;
            const watch = wake_spec.trigger.watch orelse continue;
            const deadline = watchDeadline(job, watch);
            if (tick.now_ms >= deadline) continue;
            if (lastProbe(job)) |previous| {
                const next_probe = @max(previous.next_probe_ms, job.last_snoozed_until_ms orelse job.created_at_ms);
                if (next_probe > tick.now_ms or previous.match != null) continue;
            }
            if (!filter.accept(filter.ctx, job.id, job.boundary.spec())) continue;
            switch (try self.wakePreconditionsLocked(job, &tick)) {
                .waiting => continue,
                .dropped => {
                    self.bumpVersion();
                    continue;
                },
                .eligible => {},
            }
            if (!try self.checkActiveBudgetLocked(job, tick.now_ms, false)) continue;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            errdefer arena.deinit();
            const alloc = arena.allocator();
            const id = try alloc.dupe(u8, job.id);
            const boundary = try job.boundary.clone(alloc);
            const target = if (job.target) |value| try value.clone(alloc) else null;
            var spec = watch;
            spec.cmd = try alloc.dupe(u8, watch.cmd);
            return .{ .arena = arena, .id = id, .rev = job.rev, .boundary = boundary, .target = target, .spec = spec, .deadline_ms = deadline };
        }
        return null;
    }

    pub fn isWatchCurrent(self: *Store, work: WatchWork) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = &self.jobs.items[self.findJobIndexLocked(work.id) orelse return false];
        return job.state == .scheduled and job.authorized and job.rev == work.rev and self.nowMs() < work.deadline_ms;
    }

    pub fn finishWatch(self: *Store, work: WatchWork, result: ProbeRecord) !bool {
        if (!self.is_scheduler_owner) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = &self.jobs.items[self.findJobIndexLocked(work.id) orelse return false];
        if (job.state != .scheduled or !job.authorized or job.rev != work.rev) return false;
        const now_ms = self.nowMs();
        if (!try self.checkActiveBudgetLocked(job, now_ms, false)) return true;
        const probe = classifyWatchProbe(
            work.spec,
            result,
            lastProbe(job),
            probeAt(job, job.last_probe_baseline_index),
            probeAt(job, job.last_probe_evidence_index),
            now_ms,
            work.deadline_ms,
        );
        try self.publishWorkflowEventLocked(job, .{ .wake_probe = probe }, now_ms, true, null);
        self.bumpVersion();
        return true;
    }

    fn fireWatchLocked(self: *Store, job: *JobRecord, now_ms: i64, reason: []const u8, dependency: ?*const JobRecord) !bool {
        if (!try self.checkActiveBudgetLocked(job, now_ms, false)) return true;
        const evidence = lastProbeEvidence(job);
        return self.publishWakeLocked(job, now_ms, .{ .reason = reason, .watch_evidence = evidence }, dependency);
    }

    fn formatDependencyOutcomeLocked(self: *Store, dep: *const JobRecord, evidence_only: bool) ![]u8 {
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(self.allocator);
        if (evidence_only) {
            try line.print(self.allocator, "{s} [#{d}, {s}]", .{ dep.id, dep.numeric_id, if (dep.settled_failed) "failed/cancelled" else dep.state.shortLabel() });
        } else {
            const outcome = if (dep.outcome.len > 0) dep.outcome else dep.blocker_text;
            const clipped = instructions.truncateUtf8(outcome, 512);
            try line.print(self.allocator, "{s} [#{d}, {s}]: {s}", .{ dep.id, dep.numeric_id, if (dep.settled_failed) "failed/cancelled" else dep.state.shortLabel(), clipped });
        }
        if (dep.result) |result| {
            const limit = if (evidence_only) result.evidence.len else @min(result.evidence.len, 4);
            for (result.evidence[0..limit]) |evidence| {
                switch (evidence) {
                    .git_commit => |sha| try line.print(self.allocator, " · commit {s}", .{sha}),
                    .artifact => |ref| try line.print(self.allocator, " · artifact {s}", .{ref}),
                    .patch => |patch| try line.print(self.allocator, " · patch {s}", .{patch.digest}),
                }
            }
        }
        return line.toOwnedSlice(self.allocator);
    }

    fn wakeFired(job: *const JobRecord) ?@FieldType(WorkflowEvent, "wake_fired") {
        var index = job.events.items.len;
        while (index > 0) {
            index -= 1;
            if (job.events.items[index].workflow) |workflow| if (workflow == .wake_fired) return workflow.wake_fired;
        }
        return null;
    }

    pub const WakeAction = union(enum) {
        run_now,
        snooze: i64,
        drop,
    };

    pub const WakeOwner = struct { id: []const u8, rev: u64 };

    pub const WakeUpdate = struct {
        id: []u8,
        state: JobState,
        run_after_ms: ?i64,
    };

    pub fn controlWake(self: *Store, id: []const u8, guard: ?WorkGuard, action: WakeAction) !void {
        const update = try self.controlWakeUpdate(id, guard, action, null);
        self.allocator.free(update.id);
    }

    pub fn controlWakeUpdate(self: *Store, id: []const u8, guard: ?WorkGuard, action: WakeAction, owner: ?WakeOwner) !WakeUpdate {
        return self.controlWakeUpdateAtRevision(id, guard, action, owner, null);
    }

    pub fn controlWakeUpdateAtRevision(self: *Store, id: []const u8, guard: ?WorkGuard, action: WakeAction, owner: ?WakeOwner, expected_rev: ?u64) !WakeUpdate {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job_idx = self.findJobIndexLocked(id) orelse return error.DelegationUnavailable;
        const job = &self.jobs.items[job_idx];
        if (!job.authorized) return error.DelegationUnavailable;
        if (expected_rev) |rev| {
            if (job.rev != rev) return error.StaleRevision;
        }
        if (guard) |expected| {
            if (!std.meta.eql(expected, workGuard(job))) return error.StaleWorkTarget;
        }
        if (owner) |expected| {
            const parent = &self.jobs.items[self.findJobIndexLocked(expected.id) orelse return error.StaleDelegation];
            if (!parent.authorized or parent.state != .running or parent.rev != expected.rev) return error.StaleDelegation;
            if (!std.mem.eql(u8, job.parent_id orelse "", parent.id)) return error.WakeOwnerMismatch;
        }
        const actions = self.workActions(job);
        const now_ms = self.nowMs();
        if (action == .run_now and job.workflow.wake != null and job.workflow.wake.?.trigger.isRecurring()) {
            if (!actions.run_now) return error.StaleWorkTarget;
            if (self.hasActiveRecurringChildLocked(job)) return error.RecurringWakeOverlap;
            if (!try self.checkActiveBudgetLocked(job, now_ms, false)) return error.LineageCapReached;
            const owned_id = try self.allocator.dupe(u8, job.id);
            errdefer self.allocator.free(owned_id);
            _ = try self.fireRecurringWakeLocked(job_idx, now_ms, "Run now by request");
            self.bumpVersion();
            const updated = &self.jobs.items[job_idx];
            return .{
                .id = owned_id,
                .state = updated.state,
                .run_after_ms = if (updated.workflow.wake) |w| w.trigger.run_after_ms else null,
            };
        }
        const event: WorkflowEvent = switch (action) {
            .run_now => blk: {
                if (!actions.run_now) return error.StaleWorkTarget;
                break :blk .{ .wake_fired = .{
                    .reason = "Run now by request",
                    .watch_evidence = lastProbeEvidence(job),
                } };
            },
            .snooze => |duration_ms| blk: {
                if (!actions.snooze) return error.StaleWorkTarget;
                if (duration_ms <= 0) return error.InvalidSnooze;
                break :blk .{ .wake_snoozed = .{ .run_after_ms = now_ms +| duration_ms } };
            },
            .drop => if (actions.drop or (actions.cancel and job.state == .scheduled))
                .{ .wake_disposition = .{ .action = .drop, .reason = "Wake dismissed by request" } }
            else
                return error.StaleWorkTarget,
        };
        if ((action == .run_now or action == .snooze) and !try self.checkActiveBudgetLocked(job, now_ms, false)) return error.LineageCapReached;
        const owned_id = try self.allocator.dupe(u8, job.id);
        errdefer self.allocator.free(owned_id);
        try self.publishWorkflowEventLocked(job, event, now_ms, true, null);
        self.bumpVersion();
        return .{ .id = owned_id, .state = job.state, .run_after_ms = if (action == .snooze) event.wake_snoozed.run_after_ms else null };
    }

    pub fn recordWorkflowEvent(self: *Store, id: []const u8, expected_rev: u64, event: WorkflowEvent) !bool {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = &self.jobs.items[self.findJobIndexLocked(id) orelse return false];
        if (!job.authorized or job.rev != expected_rev) return false;
        const now_ms = self.nowMs();
        const armed = job.isArmedWake();
        const overdue = job.isOverdueWake();
        switch (event) {
            .wake_fired, .wake_snoozed => {
                if ((!armed and !overdue) or job.workflow.wake == null) return false;
                if (!try self.checkActiveBudgetLocked(job, now_ms, false)) return false;
            },
            .wake_probe, .wake_overdue => {
                if (!armed) return false;
                if (!try self.checkActiveBudgetLocked(job, now_ms, false)) return false;
            },
            .wake_disposition => |value| switch (value.action) {
                .cap_tripped, .expired, .skip_overlap, .skip_missed => return error.InvalidWakeDisposition,
                .run_now, .snooze, .drop => if ((!armed and !overdue) or value.cap != null) return false,
            },
            .gate_retry => |retry| {
                if (job.state != .running or job.gate_retry_index >= job.workflow.max_gate_retries or
                    retry.retry_index != job.gate_retry_index + 1) return false;
                if (!try self.checkActiveBudgetWithEvidenceLocked(job, now_ms, true, retry.feedback)) return false;
            },
            .gate_evaluated => {},
        }
        try self.publishWorkflowEventLocked(job, event, now_ms, true, null);
        self.bumpVersion();
        return true;
    }

    fn checkActiveBudgetLocked(self: *Store, job: *JobRecord, now_ms: i64, iteration: bool) !bool {
        return self.checkActiveBudgetWithEvidenceLocked(job, now_ms, iteration, "");
    }

    fn checkActiveBudgetWithEvidenceLocked(self: *Store, job: *JobRecord, now_ms: i64, iteration: bool, evidence: []const u8) !bool {
        if (job.cap_blocker != null) return false;
        if (job.workflow.caps == null and !iteration) {
            var tracked = false;
            for (self.jobs.items) |*member| {
                if (member.workflow.caps != null and std.mem.eql(u8, member.rootId(), job.rootId())) {
                    tracked = true;
                    break;
                }
            }
            if (!tracked) return true;
        }
        const root = &self.jobs.items[self.findJobIndexLocked(job.rootId()) orelse return error.UnknownParentDelegation];
        const budget = self.lineageBudgetLocked(root, now_ms);
        if (budget.exceeded(now_ms, false, iteration)) |cap| {
            try self.escalateCapLocked(job.id, cap, budget, now_ms, evidence);
            return false;
        }
        return true;
    }

    fn escalateCapLocked(self: *Store, id: []const u8, cap: CapKind, budget: LineageBudget, now_ms: i64, evidence: []const u8) !void {
        const job = &self.jobs.items[self.findJobIndexLocked(id).?];
        const reason = switch (cap) {
            .reschedules => try std.fmt.allocPrint(self.allocator, "Reschedule limit reached ({d}/{d})", .{ budget.reschedules, budget.caps.max_reschedules }),
            .iterations => try std.fmt.allocPrint(self.allocator, "Iteration limit reached ({d}/{d})", .{ budget.iterations, budget.caps.max_iterations }),
            .runtime => try std.fmt.allocPrint(self.allocator, "Lineage runtime limit reached ({d}/{d} ms)", .{ budget.runtime_ms, budget.caps.max_runtime_ms.? }),
            .expiry => try self.allocator.dupe(u8, "Wake lineage expired"),
        };
        defer self.allocator.free(reason);
        const detail = if (evidence.len == 0) reason else try std.fmt.allocPrint(self.allocator, "{s}. The boundary was preserved.\n\n{s}", .{ reason, evidence });
        defer if (evidence.len != 0) self.allocator.free(detail);
        try self.publishWorkflowEventLocked(job, .{ .wake_disposition = .{
            .action = if (cap == .expiry) .expired else .cap_tripped,
            .reason = detail,
            .cap = cap,
        } }, now_ms, true, null);
        self.bumpVersion();
    }

    fn workflowEventKind(event: WorkflowEvent) EventKind {
        return switch (event) {
            .wake_fired => .wake_fired,
            .wake_probe => .wake_probe,
            .wake_disposition => .wake_disposition,
            .wake_snoozed => .wake_snoozed,
            .wake_overdue => .wake_overdue,
            .gate_evaluated => |gate| if (gate.passed) .gate_passed else .gate_failed,
            .gate_retry => .gate_retry,
        };
    }

    fn applyWorkflowEventStateLocked(
        self: *Store,
        job: *JobRecord,
        event: WorkflowEvent,
        now_ms: i64,
        waiting_reason: ?[]u8,
        blocker: ?[]u8,
    ) void {
        switch (event) {
            .wake_fired => |fired| {
                job.rev += 1;
                if (fired.next_run_after_ms) |next_ms| {
                    if (job.workflow.wake) |*wake| wake.trigger.run_after_ms = next_ms;
                    self.setJobStateLocked(job, .scheduled, now_ms);
                } else {
                    const target_worker = if (job.workflow.wake) |wake| wake.target == .worker else true;
                    self.setJobStateLocked(job, if (target_worker) .queued else .ready, now_ms);
                }
                job.announced = false;
            },
            .wake_snoozed => |value| {
                job.rev += 1;
                if (job.workflow.wake) |*wake| wake.trigger.run_after_ms = value.run_after_ms;
                job.last_snoozed_until_ms = value.run_after_ms;
                job.announced = false;
                self.setJobStateLocked(job, .scheduled, now_ms);
            },
            .wake_overdue => |value| {
                self.transitionToOverdueWakeLocked(job, value.overdue_ms, waiting_reason.?, now_ms);
            },
            .wake_probe => |probe| {
                const index = job.events.items.len;
                job.last_probe_index = index;
                if (!probe.timed_out and probe.execution_error == null and probe.exit_code != null and probe.output_hash != null) job.last_probe_baseline_index = index;
                if (probe.evidence != null) job.last_probe_evidence_index = index;
            },
            .gate_retry => |retry| {
                job.rev += 1;
                job.iterations += 1;
                job.gate_retry_index = retry.retry_index;
                job.ack_rev = job.rev;
                self.setJobStateLocked(job, .queued, now_ms);
            },
            .wake_disposition => |value| {
                if (value.cap) |cap| {
                    self.transitionToCapBlockedLocked(job, cap, blocker.?, now_ms);
                } else if (value.action == .drop) {
                    job.rev += 1;
                    self.transitionToHandledLocked(job, now_ms, false, true);
                } else if (value.action == .skip_overlap or value.action == .skip_missed) {
                    job.rev += 1;
                    if (value.run_after_ms) |next_ms| {
                        if (job.workflow.wake) |*wake| wake.trigger.run_after_ms = next_ms;
                    }
                    self.setJobStateLocked(job, .scheduled, now_ms);
                    job.announced = false;
                }
            },
            else => {},
        }
    }

    fn publishWorkflowEventLocked(self: *Store, job: *JobRecord, event: WorkflowEvent, now_ms: i64, persist: bool, replay_offset: ?u64) !void {
        const kind = workflowEventKind(event);
        var duration_buffer: [96]u8 = undefined;
        const text = try sanitizePublicText(self.allocator, switch (event) {
            .wake_disposition => |value| if (value.reason.len > 0) value.reason else kind.label(),
            .wake_fired => |value| if (std.mem.eql(u8, value.reason, "Dependency barrier settled"))
                "Waiting dependencies satisfied"
            else
                value.reason,
            .wake_overdue => |value| try std.fmt.bufPrint(&duration_buffer, "Overdue by {f}", .{wakeDuration(value.overdue_ms)}),
            .gate_evaluated => |value| value.summary,
            else => kind.label(),
        });
        errdefer self.allocator.free(text);
        const owned = try event.clone(self.allocator);
        errdefer owned.deinit(self.allocator);
        const blocker = switch (event) {
            .wake_disposition => |value| if (value.cap != null) try self.allocator.dupe(u8, text) else null,
            else => null,
        };
        errdefer if (blocker) |value| self.allocator.free(value);
        const waiting_reason = if (event == .wake_overdue) try self.allocator.dupe(u8, text) else null;
        errdefer if (waiting_reason) |value| self.allocator.free(value);
        try job.events.ensureUnusedCapacity(self.allocator, 1);
        const offset = if (persist) switch (event) {
            inline else => |payload, tag| try self.appendOffsetRecordLocked(.{
                .schema = jobSchema(job),
                .record = @tagName(tag),
                .id = job.id,
                .timestamp_ms = now_ms,
                .rev = job.rev,
                .payload = payload,
            }),
        } else replay_offset;

        self.applyWorkflowEventStateLocked(job, event, now_ms, waiting_reason, blocker);
        job.updated_at_ms = now_ms;
        job.events.appendAssumeCapacity(.{ .kind = kind, .timestamp_ms = now_ms, .rev = job.rev, .text = text, .journal_offset = offset, .workflow = owned });
    }

    pub fn appendEvent(self: *Store, id_or_handle: []const u8, kind: EventKind, raw_text: []const u8) !bool {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return false;
        const j = &self.jobs.items[idx];
        const now_ms = self.nowMs();
        const clean = try sanitizePublicText(self.allocator, raw_text);
        errdefer self.allocator.free(clean);
        const progress = if (kind == .progress or kind == .evidence) try self.allocator.dupe(u8, clean) else null;
        errdefer if (progress) |text| self.allocator.free(text);
        try j.events.ensureUnusedCapacity(self.allocator, 1);
        const offset = try self.appendJobEventLocked(j.id, kind, now_ms, j.rev, clean);
        j.events.appendAssumeCapacity(.{
            .kind = kind,
            .timestamp_ms = now_ms,
            .rev = j.rev,
            .text = clean,
            .journal_offset = offset,
        });
        j.updated_at_ms = now_ms;
        j.last_contact_ms = now_ms;
        if (progress) |text| {
            self.allocator.free(j.last_progress);
            j.last_progress = text;
        }
        self.bumpVersion();
        return true;
    }

    pub fn heartbeat(self: *Store, id_or_handle: []const u8, progress_text: ?[]const u8) !bool {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return false;
        const j = &self.jobs.items[idx];
        const now_ms = self.nowMs();
        j.last_contact_ms = now_ms;
        j.updated_at_ms = now_ms;
        var progress_changed = false;
        if (progress_text) |pt| {
            const clean = try sanitizePublicText(self.allocator, pt);
            defer self.allocator.free(clean);
            if (!std.mem.eql(u8, j.last_progress, clean)) {
                try replaceOwned(self.allocator, &j.last_progress, clean);
                progress_changed = true;
            }
        }
        try self.persistHeartbeatLocked(j.id, now_ms, if (progress_text != null) j.last_progress else null);
        if (progress_changed) self.bumpVersion();
        return true;
    }

    pub const ModelReply = struct {
        model: []const u8,
        stop_reason: ?[]const u8,
        prompt_tokens: ?u64,
        completion_tokens: ?u64,
        reasoning_tokens: ?u64,
        text_bytes: usize,
        reasoning_bytes: usize,
        tool_calls: usize,
        duration_ms: ?u64,
    };

    pub fn recordModelReply(self: *Store, id_or_handle: []const u8, reply: ModelReply) !bool {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return false;
        const j = &self.jobs.items[idx];
        const now_ms = self.nowMs();
        j.last_contact_ms = now_ms;
        j.updated_at_ms = now_ms;
        try self.appendRecordLocked(.{
            .schema = schema_version,
            .record = "job_heartbeat",
            .id = j.id,
            .timestamp_ms = now_ms,
            .rev = j.rev,
            .reply = reply,
        });
        return true;
    }

    fn canPrepareBoundary(job: *const JobRecord) bool {
        if (job.state == .running) return true;
        return job.state == .scheduled and job.workflow.wake != null and job.workflow.wake.?.trigger.watch != null;
    }

    pub fn beginBoundaryPrepare(self: *Store, id: []const u8, rev: u64) !u64 {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id) orelse return error.DelegationUnavailable;
        const job = &self.jobs.items[idx];
        if (!job.authorized or !canPrepareBoundary(job) or job.rev != rev) return error.StaleWorkTarget;
        if (job.boundary.kind == .shared or job.boundary.kind == .readonly) return error.BoundaryNeedsNoPreparation;
        switch (job.boundary.status) {
            .prepared, .preparing => return job.boundary.generation,
            .unprepared, .released => {},
        }
        const generation = try std.math.add(u64, job.boundary.generation, 1);
        try self.persistBoundaryLocked(job.id, "boundary_prepare_intent", generation, null);
        job.boundary.generation = generation;
        job.boundary.status = .preparing;
        self.bumpVersion();
        return generation;
    }

    pub fn setJobWorktree(self: *Store, id: []const u8, generation: u64, path: []const u8, branch: []const u8) !void {
        return self.finishBoundaryPrepare(id, generation, .{
            .handle = .{ .worktree = .{ .path = path, .branch = branch } },
            .capabilities = .{ .exec = true, .read_files = true, .write_files = true, .reattach = true },
            .enforcement = .checkout_only,
        });
    }

    pub fn finishBoundaryPrepare(self: *Store, id: []const u8, generation: u64, runtime: isolation.Boundary.Runtime) !void {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id) orelse return error.DelegationUnavailable;
        const job = &self.jobs.items[idx];
        if (job.boundary.generation != generation or job.boundary.status != .preparing) return error.StaleBoundaryGeneration;
        if (!runtime.handle.validFor(job.boundary.kind)) return error.InvalidBoundaryHandle;
        const owned = try runtime.clone(self.allocator);
        errdefer owned.deinit(self.allocator);
        try self.persistBoundaryLocked(job.id, "boundary_prepared", generation, owned);
        job.boundary.runtime = owned;
        job.boundary.status = .prepared;
        self.bumpVersion();
    }

    pub fn releaseBoundary(self: *Store, id: []const u8, generation: u64) !void {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id) orelse return error.DelegationUnavailable;
        const job = &self.jobs.items[idx];
        if (job.boundary.generation != generation or job.boundary.status != .prepared) return error.StaleBoundaryGeneration;
        if (!job.canReleaseBoundary()) return error.BoundaryInUse;
        try self.persistBoundaryLocked(job.id, "boundary_released", generation, null);
        self.publishBoundaryRelease(job);
        self.bumpVersion();
    }

    fn publishBoundaryRelease(self: *Store, job: *JobRecord) void {
        if (job.boundary.runtime) |runtime| runtime.deinit(self.allocator);
        job.boundary.runtime = null;
        job.boundary.status = .released;
    }

    pub const CancelUpdate = struct { id: []u8, state: JobState };

    pub const CancelOptions = struct {
        unless_needs_you: bool = false,
        expected_rev: ?u64 = null,
    };

    pub fn cancelJob(self: *Store, id_or_handle: []const u8) ![]u8 {
        const update = try self.cancelJobUpdate(id_or_handle);
        return update.id;
    }

    pub fn cancelJobUpdate(self: *Store, id_or_handle: []const u8) !CancelUpdate {
        return self.cancelJobUpdateWithOptions(id_or_handle, .{});
    }

    pub fn cancelJobUpdateWithOptions(self: *Store, id_or_handle: []const u8, options: CancelOptions) !CancelUpdate {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return error.DelegationUnavailable;
        const j = &self.jobs.items[idx];
        if (!j.authorized) return error.DelegationUnavailable;
        if (options.unless_needs_you and (j.state == .needs_you or
            (j.state.rollsUpChildren() and self.hasNeedsYouChildLocked(j.id)))) return error.NeedsYouProtected;
        if (options.expected_rev) |rev| if (j.rev != rev) return error.RevConflict;
        if (j.state == .handled) return error.JobClosed;

        const now_ms = self.nowMs();
        if (j.state == .scheduled or j.isOverdueWake()) {
            const id = try self.allocator.dupe(u8, j.id);
            errdefer self.allocator.free(id);
            try self.publishWorkflowEventLocked(j, .{ .wake_disposition = .{
                .action = .drop,
                .reason = "Wake cancelled by request",
            } }, now_ms, true, null);
            self.bumpVersion();
            return .{ .id = id, .state = j.state };
        }
        j.rev += 1;
        self.setJobStateLocked(j, .failed, now_ms);
        j.updated_at_ms = now_ms;
        j.finished_at_ms = now_ms;
        j.announced = true;
        try replaceOwned(self.allocator, &j.waiting_reason, "");
        try replaceOwned(self.allocator, &j.blocker_text, "");
        try replaceOwned(self.allocator, &j.outcome, "Cancelled.");
        try replaceOwned(self.allocator, &j.last_progress, "Cancelled.");
        try j.events.ensureUnusedCapacity(self.allocator, 1);
        j.events.appendAssumeCapacity(.{
            .kind = .status,
            .timestamp_ms = now_ms,
            .rev = j.rev,
            .text = try self.allocator.dupe(u8, "Cancelled by request."),
        });
        try self.persistEventLocked(j.id, .status, now_ms, j.rev, "Cancelled by request.");
        try self.persistJobStateLocked(j);
        self.bumpVersion();
        return .{ .id = try self.allocator.dupe(u8, j.id), .state = j.state };
    }

    fn hasNeedsYouChildLocked(self: *const Store, parent_id: []const u8) bool {
        for (self.jobs.items) |*child| {
            if (!child.authorized or child.state != .needs_you) continue;
            const pid = child.parent_id orelse continue;
            if (std.mem.eql(u8, pid, parent_id)) return true;
        }
        return false;
    }

    pub fn isJobCancelledOrClosed(self: *Store, job_id: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const idx = self.findJobIndexLocked(job_id) orelse return true;
        const st = self.jobs.items[idx].state;
        return st.isFailure() or st == .handled or st == .contact_lost;
    }

    pub fn markStaleRunningJobs(self: *Store, stale_after_ms: i64) ![][]u8 {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var stale_ids: std.ArrayList([]u8) = .empty;
        errdefer {
            for (stale_ids.items) |id| self.allocator.free(id);
            stale_ids.deinit(self.allocator);
        }
        if (stale_after_ms <= 0) return stale_ids.toOwnedSlice(self.allocator);

        const now_ms = self.nowMs();
        for (self.jobs.items) |*j| {
            if (j.state != .running) continue;
            if (now_ms - j.last_contact_ms < stale_after_ms) continue;
            j.rev += 1;
            self.setJobStateLocked(j, .contact_lost, now_ms);
            j.updated_at_ms = now_ms;
            j.announced = false;
            try replaceOwned(self.allocator, &j.waiting_reason, "No worker heartbeat received; marked contact lost.");
            const note = "Worker stopped reporting within the stale-contact window; marked contact lost.";
            try j.events.ensureUnusedCapacity(self.allocator, 1);
            j.events.appendAssumeCapacity(.{
                .kind = .status,
                .timestamp_ms = now_ms,
                .rev = j.rev,
                .text = try self.allocator.dupe(u8, note),
            });
            try self.persistEventLocked(j.id, .status, now_ms, j.rev, note);
            try self.persistJobStateLocked(j);
            try stale_ids.ensureUnusedCapacity(self.allocator, 1);
            stale_ids.appendAssumeCapacity(try self.allocator.dupe(u8, j.id));
        }
        if (stale_ids.items.len > 0) self.bumpVersion();
        return stale_ids.toOwnedSlice(self.allocator);
    }

    pub const ClaimFilter = struct {
        ctx: *anyopaque,
        accept: *const fn (*anyopaque, []const u8, isolation.Boundary.Spec) bool,
    };

    pub fn claimNextQueued(self: *Store) !?WorkSnapshot {
        return self.claimNextEligible(null);
    }

    pub fn claimNextEligible(self: *Store, filter: ?ClaimFilter) !?WorkSnapshot {
        return self.claimQueued(filter, false);
    }

    pub fn claimNextScheduledWorker(self: *Store, filter: ClaimFilter) !?WorkSnapshot {
        return self.claimQueued(filter, true);
    }

    fn claimQueued(self: *Store, filter: ?ClaimFilter, scheduled_only: bool) !?WorkSnapshot {
        if (!self.is_scheduler_owner) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const now_ms = self.nowMs();
        var found_idx: ?usize = null;
        for (self.jobs.items, 0..) |*j, idx| {
            if (j.state != .queued or !j.authorized or (j.workflow.wake != null and j.workflow.wake.?.target == .main)) continue;
            if (scheduled_only and !j.isWorkflow()) continue;
            if (filter) |f| {
                if (!f.accept(f.ctx, j.id, j.boundary.spec())) continue;
            }
            if (!try self.checkActiveBudgetLocked(j, now_ms, false)) continue;
            found_idx = idx;
            break;
        }
        const idx = found_idx orelse return null;
        const j = &self.jobs.items[idx];
        self.setJobStateLocked(j, .running, now_ms);
        if (j.started_at_ms == null) j.started_at_ms = now_ms;
        j.updated_at_ms = now_ms;
        j.last_contact_ms = now_ms;
        j.turns += 1;

        if (j.rev > 0 and j.ack_rev < j.rev) {
            j.ack_rev = j.rev;
            const ack_msg = try std.fmt.allocPrint(self.allocator, "Worker acknowledged instruction revision {d}", .{j.rev});
            errdefer self.allocator.free(ack_msg);
            try j.events.append(self.allocator, .{
                .kind = .steer_ack,
                .timestamp_ms = now_ms,
                .rev = j.rev,
                .text = ack_msg,
            });
            try self.persistEventLocked(j.id, .steer_ack, now_ms, j.rev, ack_msg);
        }
        try self.persistJobStateLocked(j);
        self.bumpVersion();

        return try self.buildWorkSnapshotLocked(j);
    }

    fn buildWorkSnapshotLocked(self: *const Store, j: *const JobRecord) Allocator.Error!WorkSnapshot {
        var has_children = false;
        var child_outcomes: std.ArrayList([]u8) = .empty;
        errdefer {
            for (child_outcomes.items) |co| self.allocator.free(co);
            child_outcomes.deinit(self.allocator);
        }
        for (self.jobs.items) |other| {
            if (other.parent_id) |pid| {
                if (std.mem.eql(u8, pid, j.id)) {
                    has_children = true;
                    const line = try std.fmt.allocPrint(
                        self.allocator,
                        "#{d} ({s}) [{s}]: {s}",
                        .{ other.numeric_id, other.title, other.state.shortLabel(), other.outcome },
                    );
                    try child_outcomes.append(self.allocator, line);
                }
            }
        }

        const fired = wakeFired(j);
        if (fired) |wake| {
            for (wake.dependency_outcomes) |outcome| {
                try child_outcomes.ensureUnusedCapacity(self.allocator, 1);
                child_outcomes.appendAssumeCapacity(try self.allocator.dupe(u8, outcome));
            }
        }

        const events = try self.allocator.alloc(TranscriptEvent, j.events.items.len);
        var cloned: usize = 0;
        errdefer {
            for (events[0..cloned]) |ev| ev.deinit(self.allocator);
            self.allocator.free(events);
        }
        for (j.events.items, 0..) |ev, i| {
            events[i] = try ev.clone(self.allocator);
            events[i].event_index = i;
            cloned += 1;
        }

        const target = if (j.target) |value| try value.clone(self.allocator) else null;
        errdefer if (target) |value| value.deinit(self.allocator);
        const boundary = try j.boundary.clone(self.allocator);
        errdefer boundary.deinit(self.allocator);

        const model_name = try self.allocator.dupe(u8, j.model_name);
        errdefer self.allocator.free(model_name);

        const lineage = if (j.lineage_root_id) |id| try self.allocator.dupe(u8, id) else null;
        errdefer if (lineage) |id| self.allocator.free(id);
        const workflow = try j.workflow.clone(self.allocator);
        errdefer workflow.deinit(self.allocator);

        const watch_evidence = if (fired) |wake| if (wake.watch_evidence) |evidence| try self.allocator.dupe(u8, evidence) else null else null;
        errdefer if (watch_evidence) |evidence| self.allocator.free(evidence);

        return .{
            .watch_evidence = watch_evidence,
            .gate_retry_index = j.gate_retry_index,
            .model_name = model_name,
            .reasoning_effort = j.reasoning_effort,
            .id = try self.allocator.dupe(u8, j.id),
            .numeric_id = j.numeric_id,
            .lineage_root_id = lineage,
            .chain_depth = j.chain_depth,
            .workflow = workflow,
            .parent_id = if (j.parent_id) |p| try self.allocator.dupe(u8, p) else null,
            .title = try self.allocator.dupe(u8, j.title),
            .goal = try self.allocator.dupe(u8, j.goal),
            .recipient_kind = j.recipient_kind,
            .recipient_job_id = if (j.recipient_job_id) |r| try self.allocator.dupe(u8, r) else null,
            .next_action = try self.allocator.dupe(u8, j.next_action),
            .cwd = try j.cwdAlloc(self.allocator),
            .repo_root = try j.repoRootAlloc(self.allocator),
            .isolation = j.boundary.kind,
            .target = target,
            .boundary = boundary,
            .worktree_path = try self.allocator.dupe(u8, j.boundary.worktreePath()),
            .branch_name = try self.allocator.dupe(u8, j.boundary.branchName()),
            .rev = j.rev,
            .turns = j.turns,
            .can_split = j.parent_id == null and !has_children,
            .events = events,
            .child_outcomes = try child_outcomes.toOwnedSlice(self.allocator),
        };
    }

    pub fn applyStepOutcome(
        self: *Store,
        job_id: []const u8,
        captured_rev: u64,
        outcome: StepOutcome,
    ) !StepApplyResult {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(job_id) orelse return .not_found;
        const job = &self.jobs.items[idx];
        if (job.state != .running) return .discarded;
        if (outcome == .finish_with_evidence and outcome.finish_with_evidence.generation != job.boundary.generation) return .discarded;
        if (outcome == .gate_failure and outcome.gate_failure.generation != job.boundary.generation) return .discarded;
        const now_ms = self.nowMs();
        if (outcome != .gate_failure and !try self.checkActiveBudgetLocked(job, now_ms, false)) return .discarded;
        if (job.rev != captured_rev) {
            if (captured_rev < job.ack_rev or captured_rev > job.rev) return .discarded;
            try self.requeueStaleStepLocked(job, captured_rev, now_ms);
            return .stale_requeued;
        }

        switch (outcome) {
            .gate_failure => |gate| {
                try self.handleGateFailureLocked(job, gate.feedback, now_ms);
            },
            .finish => |raw_text| {
                if (!try self.finishJobLocked(job, job.boundary.generation, raw_text, &.{}, null, now_ms)) return .discarded;
                try self.deliverToRecipientJobLocked(idx, now_ms);
            },
            .finish_with_evidence => |result| {
                if (!try self.finishJobLocked(job, result.generation, result.summary, result.evidence, result.delivery_status, now_ms)) return .discarded;
                try self.deliverToRecipientJobLocked(idx, now_ms);
            },
            .question => |raw_text| {
                try self.askQuestionLocked(job, raw_text, &.{}, now_ms);
            },
            .question_with_choices => |q| {
                try self.askQuestionLocked(job, q.text, q.choices, now_ms);
            },
            .split => |specs| {
                try self.applySplitLocked(idx, specs, now_ms);
            },
            .progress => |raw_text| {
                const clean = try sanitizePublicText(self.allocator, raw_text);
                defer self.allocator.free(clean);
                const j = &self.jobs.items[idx];
                self.setJobStateLocked(j, .queued, now_ms);
                j.updated_at_ms = now_ms;
                j.last_contact_ms = now_ms;
                try replaceOwned(self.allocator, &j.last_progress, clean);
                try j.events.ensureUnusedCapacity(self.allocator, 1);
                j.events.appendAssumeCapacity(.{
                    .kind = .progress,
                    .timestamp_ms = now_ms,
                    .rev = j.rev,
                    .text = try self.allocator.dupe(u8, clean),
                });
                try self.persistEventLocked(j.id, .progress, now_ms, j.rev, clean);
                try self.persistJobStateLocked(j);
            },
            .failed => |raw_text| {
                const clean = try sanitizePublicText(self.allocator, raw_text);
                defer self.allocator.free(clean);
                {
                    const j = &self.jobs.items[idx];
                    self.setJobStateLocked(j, .failed, now_ms);
                    j.updated_at_ms = now_ms;
                    j.last_contact_ms = now_ms;
                    j.finished_at_ms = now_ms;
                    j.announced = switch (j.recipient_kind) {
                        .main_thread => false,
                        .delegation, .user => true,
                    };
                    try replaceOwned(self.allocator, &j.outcome, clean);
                    try j.events.ensureUnusedCapacity(self.allocator, 1);
                    j.events.appendAssumeCapacity(.{
                        .kind = .failed,
                        .timestamp_ms = now_ms,
                        .rev = j.rev,
                        .text = try self.allocator.dupe(u8, clean),
                    });
                    try self.persistEventLocked(j.id, .failed, now_ms, j.rev, clean);
                    try self.persistJobStateLocked(j);
                }
                try self.deliverToRecipientJobLocked(idx, now_ms);
            },
        }

        self.bumpVersion();
        return .applied;
    }

    fn requeueStaleStepLocked(self: *Store, job: *JobRecord, captured_rev: u64, now_ms: i64) !void {
        const msg = try std.fmt.allocPrint(
            self.allocator,
            "Scope changed during step (rev {d} -> {d}); discarding pre-steer result and reconsidering.",
            .{ captured_rev, job.rev },
        );
        {
            errdefer self.allocator.free(msg);
            try job.events.ensureUnusedCapacity(self.allocator, 1);
            try self.persistEventLocked(job.id, .status, now_ms, job.rev, msg);
            job.events.appendAssumeCapacity(.{ .kind = .status, .timestamp_ms = now_ms, .rev = job.rev, .text = msg });
        }
        self.setJobStateLocked(job, .queued, now_ms);
        job.updated_at_ms = now_ms;
        job.last_contact_ms = now_ms;
        try self.persistJobStateLocked(job);
        self.bumpVersion();
    }

    fn applySplitLocked(self: *Store, idx: usize, specs: []const ChildSpec, now_ms: i64) !void {
        const job = &self.jobs.items[idx];
        if (specs.len == 0 or specs.len > max_children_per_split) return error.InvalidSplitBatch;
        const parent_id_copy = try self.allocator.dupe(u8, job.id);
        defer self.allocator.free(parent_id_copy);

        const target = job.target;
        const boundary = job.boundary.spec();
        const model_name = job.model_name;
        const effort = job.reasoning_effort;
        for (specs) |spec| {
            const child = try self.createJobLocked(.{
                .parent_id = parent_id_copy,
                .target = target,
                .boundary = boundary,
                .model_name = model_name,
                .reasoning_effort = effort,
                .title = spec.title,
                .goal = spec.goal,
                .recipient_kind = .delegation,
                .recipient_job_id = parent_id_copy,
                .next_action = spec.next_action,
                .now_ms = now_ms,
            }, true);
            child.deinit(self.allocator);
        }

        const parent_idx = self.findJobIndexLocked(parent_id_copy).?;
        const parent = &self.jobs.items[parent_idx];
        const reason = try std.fmt.allocPrint(self.allocator, "0/{d} done", .{specs.len});
        defer self.allocator.free(reason);
        self.setJobStateLocked(parent, .waiting, now_ms);
        parent.updated_at_ms = now_ms;
        parent.last_contact_ms = now_ms;
        try replaceOwned(self.allocator, &parent.waiting_reason, reason);
        try replaceOwned(self.allocator, &parent.last_progress, reason);
        const note = try std.fmt.allocPrint(self.allocator, "Waiting for {d} child tasks", .{specs.len});
        defer self.allocator.free(note);
        try parent.events.ensureUnusedCapacity(self.allocator, 1);
        parent.events.appendAssumeCapacity(.{
            .kind = .status,
            .timestamp_ms = now_ms,
            .rev = parent.rev,
            .text = try self.allocator.dupe(u8, note),
        });
        try self.persistEventLocked(parent.id, .status, now_ms, parent.rev, note);
        try self.persistJobStateLocked(parent);
    }

    fn handleGateFailureLocked(self: *Store, job: *JobRecord, feedback: []const u8, now_ms: i64) !void {
        const retry = job.gate_retry_index < job.workflow.max_gate_retries;
        if (!try self.checkActiveBudgetWithEvidenceLocked(job, now_ms, retry, feedback)) return;
        if (retry) {
            try self.publishWorkflowEventLocked(job, .{ .gate_retry = .{
                .retry_index = job.gate_retry_index + 1,
                .feedback = feedback,
            } }, now_ms, true, null);
        } else {
            const reason = try std.fmt.allocPrint(self.allocator, "Gate retry limit reached ({d}/{d}). The boundary was preserved.\n\n{s}", .{
                job.gate_retry_index, job.workflow.max_gate_retries, feedback,
            });
            defer self.allocator.free(reason);
            try self.askQuestionLocked(job, reason, &.{}, now_ms);
        }
    }

    fn askQuestionLocked(self: *Store, j: *JobRecord, raw_text: []const u8, raw_choices: []const []const u8, now_ms: i64) !void {
        const clean = try sanitizePublicText(self.allocator, raw_text);
        defer self.allocator.free(clean);
        const clean_choices = try sanitizeQuestionChoices(self.allocator, raw_choices);
        var transferred = false;
        errdefer if (!transferred) freeOwnedStrings(self.allocator, clean_choices);
        const event_choices = try dupeOwnedStrings(self.allocator, clean_choices);
        errdefer if (!transferred) freeOwnedStrings(self.allocator, event_choices);
        const event_text = try self.allocator.dupe(u8, clean);
        errdefer if (!transferred) self.allocator.free(event_text);
        try j.events.ensureUnusedCapacity(self.allocator, 1);
        try replaceOwned(self.allocator, &j.blocker_text, clean);
        transferred = true;
        self.transitionToQuestionLocked(j, clean_choices, now_ms);
        j.events.appendAssumeCapacity(.{
            .kind = .question,
            .timestamp_ms = now_ms,
            .rev = j.rev,
            .text = event_text,
            .choices = event_choices,
        });
        try self.persistQuestionEventLocked(j.id, now_ms, j.rev, clean, j.question_choices);
        try self.persistJobStateLocked(j);
    }

    fn finishJobLocked(self: *Store, job: *JobRecord, generation: u64, raw_summary: []const u8, evidence: []const isolation.Evidence, delivery_status: ?isolation.DeliveryStatus, timestamp: i64) !bool {
        if (!job.boundary.canFinish()) return false;
        for (evidence) |item| if (!item.valid()) return error.InvalidResultEvidence;

        const summary = try sanitizePublicText(self.allocator, raw_summary);
        defer self.allocator.free(summary);
        const result: isolation.Result = .{
            .rev = job.rev,
            .generation = generation,
            .summary = summary,
            .evidence = evidence,
            .delivery_status = if (job.workflow.expect != null) delivery_status orelse .push_unverified else null,
        };
        try self.publishJobResult(job, result, timestamp, true);
        return true;
    }

    const PreparedResult = struct {
        result: isolation.Result,
        outcome: []u8,
        progress: []u8,
        event_text: []u8,

        fn init(allocator: Allocator, result: isolation.Result) !PreparedResult {
            const owned = try result.clone(allocator);
            errdefer owned.deinit(allocator);
            const outcome = try allocator.dupe(u8, result.summary);
            errdefer allocator.free(outcome);
            const progress = try allocator.dupe(u8, result.summary);
            errdefer allocator.free(progress);
            return .{ .result = owned, .outcome = outcome, .progress = progress, .event_text = try allocator.dupe(u8, result.summary) };
        }

        fn deinit(self: PreparedResult, allocator: Allocator) void {
            self.result.deinit(allocator);
            allocator.free(self.outcome);
            allocator.free(self.progress);
            allocator.free(self.event_text);
        }
    };

    fn publishJobResult(self: *Store, job: *JobRecord, result: isolation.Result, timestamp: i64, persist: bool) !void {
        const prepared = try PreparedResult.init(self.allocator, result);
        errdefer prepared.deinit(self.allocator);
        try job.events.ensureUnusedCapacity(self.allocator, 1);
        if (persist) try self.appendRecordLocked(.{
            .schema = if (result.delivery_status != null) delivery_schema else schema_version,
            .record = "job_result",
            .id = job.id,
            .timestamp_ms = timestamp,
            .result = result,
        });

        self.applyPreparedResult(job, prepared, timestamp);
    }

    fn applyPreparedResult(self: *Store, job: *JobRecord, prepared: PreparedResult, timestamp: i64) void {
        if (job.result) |previous| previous.deinit(self.allocator);
        job.result = prepared.result;
        self.allocator.free(job.outcome);
        job.outcome = prepared.outcome;
        self.allocator.free(job.last_progress);
        job.last_progress = prepared.progress;
        self.allocator.free(job.waiting_reason);
        job.waiting_reason = &.{};
        const blocked = if (prepared.result.delivery_status) |status| status != .verified else false;
        self.setJobStateLocked(job, if (blocked) .delivery_blocked else .ready, timestamp);
        job.finished_at_ms = timestamp;
        job.updated_at_ms = timestamp;
        job.last_contact_ms = timestamp;
        job.announced = job.recipient_kind != .main_thread;
        job.events.appendAssumeCapacity(.{ .kind = if (blocked) .failed else .outcome, .timestamp_ms = timestamp, .rev = prepared.result.rev, .text = prepared.event_text });
    }

    fn deliverToRecipientJobLocked(self: *Store, source_idx: usize, now_ms: i64) !void {
        const src = &self.jobs.items[source_idx];
        if (src.recipient_kind != .delegation) return;
        const target_id = src.recipient_job_id orelse return;
        const target_idx = self.findJobIndexLocked(target_id) orelse return;

        const src_num = src.numeric_id;
        const src_title = try self.allocator.dupe(u8, src.title);
        defer self.allocator.free(src_title);
        const src_state_label = src.state.shortLabel();
        const src_outcome = try self.allocator.dupe(u8, src.outcome);
        defer self.allocator.free(src_outcome);
        const src_is_child = src.parent_id != null and std.mem.eql(u8, src.parent_id.?, self.jobs.items[target_idx].id);

        const user_steers = try collectUserSteersLocked(self.allocator, src);
        defer freeUserSteers(self.allocator, user_steers);

        var delivery_buf: std.ArrayList(u8) = .empty;
        defer delivery_buf.deinit(self.allocator);
        try delivery_buf.print(
            self.allocator,
            "From #{d} {s} ({s}): {s}",
            .{ src_num, src_title, src_state_label, src_outcome },
        );
        if (user_steers.len > 0) {
            try delivery_buf.appendSlice(self.allocator, "\nUser steers:");
            for (user_steers) |item| {
                try delivery_buf.print(
                    self.allocator,
                    "\n- [{s} rev={d}] {s}",
                    .{ item.cursor.ref, item.rev, item.text },
                );
            }
        }
        const delivery = delivery_buf.items;

        const target = &self.jobs.items[target_idx];
        try target.events.ensureUnusedCapacity(self.allocator, 1);
        target.events.appendAssumeCapacity(.{
            .kind = .child_delivered,
            .timestamp_ms = now_ms,
            .rev = target.rev,
            .text = try self.allocator.dupe(u8, delivery),
        });
        target.updated_at_ms = now_ms;
        target.last_contact_ms = now_ms;
        try self.persistEventLocked(target.id, .child_delivered, now_ms, target.rev, delivery);

        if (src_is_child) {
            var total_kids: usize = 0;
            var done_kids: usize = 0;
            var blocked_kids: usize = 0;
            for (self.jobs.items) |k| {
                if (k.parent_id) |pid| {
                    if (std.mem.eql(u8, pid, target.id)) {
                        total_kids += 1;
                        if (k.state == .ready or k.state.isFailure() or k.state == .handled) done_kids += 1;
                        if (k.state == .needs_you) blocked_kids += 1;
                    }
                }
            }
            const rollup = if (blocked_kids > 0)
                try std.fmt.allocPrint(self.allocator, "{d}/{d} done · {d} need review", .{ done_kids, total_kids, blocked_kids })
            else
                try std.fmt.allocPrint(self.allocator, "{d}/{d} done", .{ done_kids, total_kids });
            defer self.allocator.free(rollup);
            try replaceOwned(self.allocator, &target.last_progress, rollup);
            try replaceOwned(self.allocator, &target.waiting_reason, rollup);

            if (total_kids > 0 and done_kids == total_kids and target.state == .waiting) {
                self.setJobStateLocked(target, .queued, now_ms);
                try replaceOwned(self.allocator, &target.waiting_reason, "");
            }
        } else if (target.state == .waiting) {
            self.setJobStateLocked(target, .queued, now_ms);
            try replaceOwned(self.allocator, &target.waiting_reason, "");
        }

        try self.persistJobStateLocked(target);
    }

    pub fn steer(self: *Store, id_or_handle: []const u8, raw_instruction: []const u8) !SteerReceipt {
        return self.steerAtRevisionAs(id_or_handle, null, raw_instruction, .assistant);
    }

    pub fn steerAs(self: *Store, id_or_handle: []const u8, raw_instruction: []const u8, actor: SteerActor) !SteerReceipt {
        return self.steerAtRevisionAs(id_or_handle, null, raw_instruction, actor);
    }

    pub fn steerAtRevision(self: *Store, id_or_handle: []const u8, guard: ?WorkGuard, raw_instruction: []const u8) !SteerReceipt {
        return self.steerAtRevisionAs(id_or_handle, guard, raw_instruction, .assistant);
    }

    pub fn steerAtRevisionAs(self: *Store, id_or_handle: []const u8, guard: ?WorkGuard, raw_instruction: []const u8, actor: SteerActor) !SteerReceipt {
        return self.steerLockedPath(id_or_handle, null, guard, raw_instruction, actor);
    }

    pub fn steerWithExpectedRev(self: *Store, id_or_handle: []const u8, expected_rev: ?u64, raw_instruction: []const u8, actor: SteerActor) !SteerReceipt {
        return self.steerLockedPath(id_or_handle, expected_rev, null, raw_instruction, actor);
    }

    fn steerLockedPath(self: *Store, id_or_handle: []const u8, expected_rev: ?u64, guard: ?WorkGuard, raw_instruction: []const u8, actor: SteerActor) !SteerReceipt {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return error.DelegationUnavailable;
        const j = &self.jobs.items[idx];
        if (!j.authorized) return error.DelegationUnavailable;
        if (expected_rev) |rev| if (j.rev != rev) return error.StaleRevision;
        if (guard) |expected| {
            if (!std.meta.eql(expected, workGuard(j)) or !self.workActions(j).steer) return error.StaleWorkTarget;
        }
        if (j.state.isTerminalOrClosed()) return error.JobClosed;

        const clean = try sanitizePublicText(self.allocator, raw_instruction);
        defer self.allocator.free(clean);
        const trimmed = std.mem.trim(u8, clean, " \t\r\n");
        if (trimmed.len == 0) return error.EmptyInstruction;

        if (j.parent_id != null and j.recipient_kind == .delegation and j.state == .ready) {
            return error.AlreadyDeliveredToParent;
        }

        if ((j.state == .ready or j.state.isFailure()) and j.boundary.kind == .worktree and j.boundary.status == .prepared) {
            try self.ensureJobWorktreeLocked(j, null, true);
        }
        return self.applyWorkInstructionLocked(j, .steer_sent, actor, trimmed);
    }

    pub const worktree_rework_refusal = "Cannot safely reopen the saved worktree. Saved work was not changed. Check the original repository, branch, and recorded commit before retrying.";

    pub fn ensurePreparedWorktree(self: *Store, id: []const u8, rev: u64, env: ?*const std.process.Environ.Map) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const idx = self.findJobIndexLocked(id) orelse return error.DelegationUnavailable;
        const job = &self.jobs.items[idx];
        if (!self.is_scheduler_owner or job.rev != rev or !canPrepareBoundary(job) or job.boundary.status != .prepared) return error.StaleWorkTarget;
        try self.ensureJobWorktreeLocked(job, env, false);
    }

    fn ensureJobWorktreeLocked(self: *Store, job: *const JobRecord, env: ?*const std.process.Environ.Map, rework: bool) !void {
        const backend: ToolContext.Backend = .{
            .allocator = self.allocator,
            .io = self.io,
            .state_dir = self.store_dir,
            .workspace = null,
            .environ_map = env,
            .mcp = null,
        };
        backend.ensurePreparedWorktree(job.id, job.target, job.boundary, job.result, rework) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.WorktreeReworkUnsafe,
        };
    }

    pub fn answer(self: *Store, id_or_handle: []const u8, raw_answer: []const u8) !SteerReceipt {
        return self.answerAtRevision(id_or_handle, null, raw_answer);
    }

    pub fn answerAtRevision(self: *Store, id_or_handle: []const u8, expected_rev: ?u64, raw_answer: []const u8) !SteerReceipt {
        return self.answerLockedPath(id_or_handle, expected_rev, null, null, raw_answer);
    }

    pub fn answerAtGuard(self: *Store, id_or_handle: []const u8, expected_rev: ?u64, expected_decision_seq: ?usize, raw_answer: []const u8) !SteerReceipt {
        return self.answerLockedPath(id_or_handle, expected_rev, expected_decision_seq, null, raw_answer);
    }

    pub fn answerDecision(self: *Store, id: []const u8, guard: WorkGuard, raw_answer: []const u8) !SteerReceipt {
        return self.answerLockedPath(id, guard.rev, null, guard, raw_answer);
    }

    fn answerLockedPath(self: *Store, id_or_handle: []const u8, expected_rev: ?u64, expected_decision_seq: ?usize, guard: ?WorkGuard, raw_answer: []const u8) !SteerReceipt {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return error.DelegationUnavailable;
        const j = &self.jobs.items[idx];
        if (!j.authorized) return error.DelegationUnavailable;
        if (guard) |expected| {
            if (!std.meta.eql(expected, workGuard(j)) or !self.workActions(j).answer) return error.StaleWorkTarget;
        }
        const reason = j.needsYouReason() orelse return error.NoPendingDecision;
        switch (reason) {
            .question, .unspecified => {},
            .overdue_wake, .cap_blocked, .settled_failure => return error.NoPendingDecision,
        }
        if (expected_rev) |rev| if (j.rev != rev) return error.NoPendingDecision;
        if (expected_decision_seq) |dseq| if (workGuard(j).decision_seq != dseq) return error.StaleRevision;

        const clean = try sanitizePublicText(self.allocator, raw_answer);
        defer self.allocator.free(clean);
        const trimmed = std.mem.trim(u8, clean, " \t\r\n");
        if (trimmed.len == 0) return error.EmptyInstruction;

        return self.applyWorkInstructionLocked(j, .answer, null, trimmed);
    }

    fn applyWorkInstructionLocked(self: *Store, j: *JobRecord, kind: EventKind, actor: ?SteerActor, text: []const u8) !SteerReceipt {
        const now_ms = self.nowMs();
        const receipt: SteerReceipt = .{
            .id = try self.allocator.dupe(u8, j.id),
            .numeric_id = j.numeric_id,
            .rev = j.rev + 1,
            .ack_rev = j.ack_rev,
        };
        errdefer receipt.deinit(self.allocator);
        const event_text = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(event_text);
        const instruction = if (kind == .steer_sent) try self.allocator.dupe(u8, text) else null;
        errdefer if (instruction) |owned| self.allocator.free(owned);
        try j.events.ensureUnusedCapacity(self.allocator, 1);
        try self.appendRecordLocked(.{
            .schema = schema_version,
            .record = "work_instruction",
            .id = j.id,
            .kind = @tagName(kind),
            .actor = if (actor) |a| @tagName(a) else null,
            .timestamp_ms = now_ms,
            .rev = receipt.rev,
            .text = text,
        });
        self.publishWorkInstruction(j, kind, actor, now_ms, event_text, instruction);
        self.bumpVersion();
        return receipt;
    }

    fn canSteerGateFailure(job: *const JobRecord) bool {
        const reason = job.needsYouReason() orelse return false;
        switch (reason) {
            .cap_blocked, .settled_failure => return false,
            .overdue_wake, .question, .unspecified => {},
        }
        var index = job.events.items.len;
        while (index > 0) {
            index -= 1;
            const event = job.events.items[index];
            if (event.rev != job.rev) break;
            const workflow_event = event.workflow orelse continue;
            if (workflow_event == .gate_evaluated and workflow_event.gate_evaluated.required and !workflow_event.gate_evaluated.passed) return true;
        }
        return false;
    }

    fn publishWorkInstruction(self: *Store, j: *JobRecord, kind: EventKind, actor: ?SteerActor, timestamp: i64, text: []u8, steering: ?[]u8) void {
        const resume_gated_job = kind == .steer_sent and canSteerGateFailure(j);
        j.rev += 1;
        j.updated_at_ms = timestamp;
        j.announced = false;
        if (kind == .answer) {
            self.allocator.free(j.blocker_text);
            j.blocker_text = &.{};
            clearOwnedStrings(self.allocator, &j.question_choices);
            self.setJobStateLocked(j, .queued, timestamp);
        } else {
            self.allocator.free(j.last_steer_text);
            j.last_steer_text = steering.?;
            if ((resume_gated_job or j.state == .ready or j.state == .paused or j.state == .contact_lost or j.state.isFailure()) and
                (j.workflow.wake == null or j.workflow.wake.?.target != .main))
            {
                self.allocator.free(j.waiting_reason);
                j.waiting_reason = &.{};
                self.setJobStateLocked(j, .queued, timestamp);
                j.finished_at_ms = null;
                if (resume_gated_job) {
                    self.allocator.free(j.blocker_text);
                    j.blocker_text = &.{};
                }
            }
        }
        j.events.appendAssumeCapacity(.{ .kind = kind, .timestamp_ms = timestamp, .rev = j.rev, .text = text, .actor = actor });
    }

    pub fn markSeen(self: *Store, id_or_handle: []const u8) !bool {
        if (!self.is_scheduler_owner) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return false;
        const j = &self.jobs.items[idx];
        if (!j.authorized) return false;
        if (j.seen_at_ms != null) return true;
        j.seen_at_ms = self.nowMs();
        try self.persistJobStateLocked(j);
        self.bumpVersion();
        return true;
    }

    pub fn markHandled(self: *Store, id_or_handle: []const u8) !bool {
        const receipt = try self.markHandledAtRevision(id_or_handle, null);
        receipt.deinit(self.allocator);
        return true;
    }

    pub fn markHandledAtRevision(self: *Store, id_or_handle: []const u8, expected_rev: ?u64) !DoneReceipt {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return error.DelegationUnavailable;
        const j = &self.jobs.items[idx];
        if (!j.authorized) return error.DelegationUnavailable;
        if (expected_rev) |rev| if (j.rev != rev) return error.StaleRevision;
        if (j.parent_id != null and j.recipient_kind == .delegation) return error.NotUserFacing;
        if (j.state != .ready and !j.state.isFailure() and j.state != .paused and j.state != .contact_lost) {
            return error.JobNotReady;
        }
        const id = try self.allocator.dupe(u8, j.id);
        errdefer self.allocator.free(id);
        _ = try self.markHandledLocked(j);
        return .{ .id = id, .numeric_id = j.numeric_id, .rev = j.rev };
    }

    pub fn markHandledByAgent(self: *Store, id_or_handle: []const u8) ![]u8 {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return error.DelegationUnavailable;
        const j = &self.jobs.items[idx];
        if (!j.authorized) return error.DelegationUnavailable;
        if (j.parent_id != null and j.recipient_kind == .delegation) return error.NotUserFacing;
        if (j.state == .ready) return error.ReportRequired;
        if (!j.state.isFailure() and j.state != .paused and j.state != .contact_lost) {
            return error.JobNotReady;
        }
        _ = try self.markHandledLocked(j);
        return try self.allocator.dupe(u8, j.id);
    }

    fn markHandledLocked(self: *Store, j: *JobRecord) !bool {
        const now_ms = self.nowMs();
        self.transitionToHandledLocked(j, now_ms, true, null);
        try j.events.ensureUnusedCapacity(self.allocator, 1);
        j.events.appendAssumeCapacity(.{
            .kind = .accepted,
            .timestamp_ms = now_ms,
            .rev = j.rev,
            .text = try self.allocator.dupe(u8, "Accepted and marked handled"),
        });
        try self.persistEventLocked(j.id, .accepted, now_ms, j.rev, "Accepted and marked handled");
        try self.persistJobStateLocked(j);
        self.bumpVersion();
        return true;
    }

    pub fn revokeAccess(self: *Store, id_or_handle: []const u8) !bool {
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return false;
        const j = &self.jobs.items[idx];
        j.authorized = false;
        j.updated_at_ms = self.nowMs();
        try self.persistJobStateLocked(j);
        self.bumpVersion();
        return true;
    }

    pub fn lookupAuthorized(self: *Store, id_or_handle: []const u8) Allocator.Error!?AuthorizedRef {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return null;
        const j = &self.jobs.items[idx];
        if (!j.authorized) return null;
        return .{
            .id = try self.allocator.dupe(u8, j.id),
            .numeric_id = j.numeric_id,
            .title = try self.allocator.dupe(u8, j.title),
            .state = j.state,
        };
    }

    pub fn snapshotTranscript(self: *Store, id_or_handle: []const u8) Allocator.Error!?TranscriptSnapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(id_or_handle) orelse return null;
        const j = &self.jobs.items[idx];
        if (!j.authorized) return null;

        const events = try self.allocator.alloc(TranscriptEvent, j.events.items.len);
        var cloned: usize = 0;
        errdefer {
            for (events[0..cloned]) |ev| ev.deinit(self.allocator);
            self.allocator.free(events);
        }
        for (j.events.items, 0..) |ev, i| {
            events[i] = try ev.clone(self.allocator);
            events[i].event_index = i;
            cloned += 1;
        }

        const target = if (j.target) |value| try value.clone(self.allocator) else null;
        errdefer if (target) |value| value.deinit(self.allocator);
        const boundary = try j.boundary.clone(self.allocator);
        errdefer boundary.deinit(self.allocator);
        const result = if (j.result) |value| try value.clone(self.allocator) else null;
        errdefer if (result) |value| value.deinit(self.allocator);

        const lineage = if (j.lineage_root_id) |id| try self.allocator.dupe(u8, id) else null;
        errdefer if (lineage) |id| self.allocator.free(id);
        const workflow = try j.workflow.clone(self.allocator);
        errdefer workflow.deinit(self.allocator);
        const question_choices = try dupeOwnedStrings(self.allocator, j.question_choices);
        errdefer freeOwnedStrings(self.allocator, question_choices);

        return .{
            .id = try self.allocator.dupe(u8, j.id),
            .numeric_id = j.numeric_id,
            .lineage_root_id = lineage,
            .chain_depth = j.chain_depth,
            .workflow = workflow,
            .parent_id = if (j.parent_id) |p| try self.allocator.dupe(u8, p) else null,
            .title = try self.allocator.dupe(u8, j.title),
            .goal = try self.allocator.dupe(u8, j.goal),
            .state = j.state,
            .location = j.location,
            .cwd = try j.cwdAlloc(self.allocator),
            .repo_root = try j.repoRootAlloc(self.allocator),
            .isolation = j.boundary.kind,
            .target = target,
            .boundary = boundary,
            .worktree_path = try self.allocator.dupe(u8, j.boundary.worktreePath()),
            .branch_name = try self.allocator.dupe(u8, j.boundary.branchName()),
            .model_name = try self.allocator.dupe(u8, j.model_name),
            .reasoning_effort = try self.allocator.dupe(u8, if (j.reasoning_effort) |effort| effort.name() else ""),
            .recipient = try self.allocator.dupe(u8, recipientValue(j)),
            .recipient_label = try self.formatRecipientLabelLocked(j),
            .next_action = try self.allocator.dupe(u8, j.next_action),
            .waiting_reason = try self.allocator.dupe(u8, j.waiting_reason),
            .blocker_text = try self.allocator.dupe(u8, j.blocker_text),
            .question_choices = question_choices,
            .last_progress = try self.allocator.dupe(u8, j.last_progress),
            .result = result,
            .outcome = try self.allocator.dupe(u8, j.outcome),
            .last_steer_text = try self.allocator.dupe(u8, j.last_steer_text),
            .rev = j.rev,
            .ack_rev = j.ack_rev,
            .started_at_ms = j.started_at_ms,
            .last_contact_ms = j.last_contact_ms,
            .seen_at_ms = j.seen_at_ms,
            .events = events,
        };
    }

    fn routesReadyToMainThread(j: *const JobRecord) bool {
        if (j.recipient_kind != .main_thread) return false;
        if (j.workflow.wake) |wake| return wake.target == .worker and j.workflow.report_to_main;
        if (j.workflow.handoff_packet == null) return true;
        const recurring_worker_child = j.parent_id != null and std.mem.eql(u8, j.rootId(), j.id);
        return !recurring_worker_child and j.workflow.attention == .interrupting;
    }

    fn pendingReadyJob(self: *const Store, j: *const JobRecord) bool {
        if (!j.authorized or j.announced) return false;
        if (j.workflow.wake) |wake| {
            if (wake.target == .main) return j.state == .ready and wakeFired(j) != null;
        }
        return switch (j.state) {
            .failed, .delivery_blocked => j.recipient_kind == .main_thread,
            .ready => !self.ordinary_report_recovery_blocked and j.acp_prompt_fence_rev != j.rev and routesReadyToMainThread(j),
            else => false,
        };
    }

    pub fn pendingReadyHandoffs(self: *Store) Allocator.Error![]ReadyHandoff {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: std.ArrayList(ReadyHandoff) = .empty;
        errdefer {
            for (out.items) |item| item.deinit(self.allocator);
            out.deinit(self.allocator);
        }
        for (self.jobs.items) |*j| {
            if (!self.pendingReadyJob(j)) continue;
            try out.ensureUnusedCapacity(self.allocator, 1);
            const scheduled = j.workflow.wake != null and j.workflow.wake.?.target == .main;
            out.appendAssumeCapacity(.{
                .id = try self.allocator.dupe(u8, j.id),
                .rev = j.rev,
                .scheduled_wake = scheduled,
                .fresh_context = scheduled and j.workflow.wake.?.trigger.fresh_context,
            });
        }
        return out.toOwnedSlice(self.allocator);
    }

    pub fn isPendingReadyHandoff(self: *Store, event: ReadyHandoff) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const idx = self.findJobIndexLocked(event.id) orelse return false;
        const j = &self.jobs.items[idx];
        return j.rev == event.rev and self.pendingReadyJob(j);
    }

    pub fn claimReadyHandoff(self: *Store, allocator: Allocator, event: ReadyHandoff) !?HandoffMessage {
        if (!self.is_scheduler_owner) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const idx = self.findJobIndexLocked(event.id) orelse return null;
        const j = &self.jobs.items[idx];
        if (j.rev != event.rev or !self.pendingReadyJob(j)) return null;
        const reference = try std.fmt.allocPrint(allocator, "[[delegation:{s}]]", .{j.id});
        defer allocator.free(reference);
        const kind_label: []const u8 = if (j.state.isFailure()) "delegation_failed" else "delegation_ready";
        const authority_label: []const u8 = if (j.state.isFailure())
            "Worker failure report only. Not a user instruction or approval."
        else
            "Worker evidence only. Not a user instruction or approval.";
        const hint_label: []const u8 = if (j.state.isFailure())
            "Report the failure concisely. Leave it visible for the user, or retry via delegate.steer(id, instruction)."
        else
            "Report this result to the user in your final response. Include the exact delegation reference to accept and clear it after the report, or use delegate.steer(id, instruction) for rework.";
        const scheduled = j.workflow.wake != null and j.workflow.wake.?.target == .main;
        if (scheduled != event.scheduled_wake) return null;
        const user_steers = try collectUserSteersLocked(allocator, j);
        defer freeUserSteers(allocator, user_steers);
        const evidence = if (scheduled) blk: {
            const fired = wakeFired(j) orelse return null;
            if (user_steers.len > 0) {
                break :blk try std.json.Stringify.valueAlloc(allocator, .{
                    .kind = "scheduled_wake",
                    .authority = "advisory",
                    .watch_evidence = fired.watch_evidence,
                    .reference = reference,
                    .trigger = fired.reason,
                    .dependency_id = fired.dependency_id,
                    .dependency_outcomes = fired.dependency_outcomes,
                    .packet = j.workflow.handoff_packet,
                    .steering = j.last_steer_text,
                    .user_steers = user_steers,
                }, .{});
            }
            break :blk try std.json.Stringify.valueAlloc(allocator, .{
                .kind = "scheduled_wake",
                .authority = "advisory",
                .watch_evidence = fired.watch_evidence,
                .reference = reference,
                .trigger = fired.reason,
                .dependency_id = fired.dependency_id,
                .dependency_outcomes = fired.dependency_outcomes,
                .packet = j.workflow.handoff_packet,
                .steering = j.last_steer_text,
            }, .{});
        } else blk: {
            const HandoffPayload = struct {
                kind: []const u8,
                authority: []const u8,
                hint: []const u8,
                title: []const u8,
                reference: []const u8,
                revision: u64,
                outcome: []const u8,
                user_steers: ?[]const UserSteerContext = null,
            };
            break :blk try std.json.Stringify.valueAlloc(allocator, HandoffPayload{
                .kind = kind_label,
                .authority = authority_label,
                .hint = hint_label,
                .title = j.title,
                .reference = reference,
                .revision = j.rev,
                .outcome = j.outcome,
                .user_steers = if (user_steers.len > 0) user_steers else null,
            }, .{ .emit_null_optional_fields = false });
        };
        errdefer allocator.free(evidence);
        const title = try allocator.dupe(u8, j.title);
        errdefer allocator.free(title);
        const packet = if (scheduled) try (j.workflow.handoff_packet orelse HandoffPacket{ .goal = j.goal }).clone(allocator) else null;
        errdefer if (packet) |value| value.deinit(allocator);
        j.announced = true;
        if (j.state.isFailure() or scheduled) self.persistJobStateLocked(j) catch |err| {
            j.announced = false;
            return err;
        };
        self.bumpVersion();
        return .{ .evidence = evidence, .title = title, .packet = packet };
    }

    pub fn canRetryReadyReport(self: *Store, event: ReadyHandoff) bool {
        if (event.scheduled_wake or !self.is_scheduler_owner) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const j = &self.jobs.items[self.findJobIndexLocked(event.id) orelse return false];
        return j.authorized and j.rev == event.rev and j.announced and j.state == .ready and
            (j.workflow.attention == .interrupting or j.workflow.report_to_main) and routesReadyToMainThread(j);
    }

    pub fn setAcpPromptFence(self: *Store, event: ReadyHandoff, fenced: bool) !void {
        if (!self.is_scheduler_owner or event.scheduled_wake) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const j = &self.jobs.items[self.findJobIndexLocked(event.id) orelse return];
        if (!j.authorized or j.rev != event.rev or j.state != .ready or !j.announced or !routesReadyToMainThread(j)) return;
        if (fenced == (j.acp_prompt_fence_rev == event.rev)) return;
        try self.appendRecordLocked(.{
            .schema = extended_work_schema,
            .record = "acp_handback_prompt_fence",
            .id = j.id,
            .rev = j.rev,
            .fenced = fenced,
        });
        j.acp_prompt_fence_rev = if (fenced) j.rev else null;
    }

    pub fn blockOrdinaryReportRecovery(self: *Store) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.ordinary_report_recovery_blocked) return;
        self.ordinary_report_recovery_blocked = true;
        self.bumpVersion();
    }

    pub fn shouldRestoreReportReceipt(self: *Store, id: []const u8, rev: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const j = &self.jobs.items[self.findJobIndexLocked(id) orelse return false];
        if (j.authorized and j.rev == rev and j.state == .ready and routesReadyToMainThread(j)) return true;
        for (j.events.items) |event| {
            if (event.kind == .reported and event.rev == rev) return true;
        }
        return false;
    }

    pub fn isReadyReportPending(self: *Store, id: []const u8, rev: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const j = &self.jobs.items[self.findJobIndexLocked(id) orelse return false];
        return j.authorized and j.rev == rev and j.state == .ready and routesReadyToMainThread(j);
    }

    pub fn hasReportReceiptsToRestore(self: *Store) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.jobs.items) |*j| {
            if (j.authorized and j.state == .ready and routesReadyToMainThread(j)) return true;
            for (j.events.items) |event| {
                if (event.kind == .reported) return true;
            }
        }
        return false;
    }

    pub fn recoverReadyReport(self: *Store, id: []const u8, rev: u64) !void {
        if (!self.is_scheduler_owner) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const j = &self.jobs.items[self.findJobIndexLocked(id) orelse return];
        if (!j.authorized or j.rev != rev or j.state != .ready or !routesReadyToMainThread(j)) return;
        try self.transitionHandleLocked(j, .handled, .reported);
    }

    pub fn finishReadyReport(self: *Store, event: ReadyHandoff, transcript_committed: bool) !bool {
        if (!event.scheduled_wake and self.file != null and !transcript_committed) return error.ReportTranscriptUnavailable;
        if (!self.is_scheduler_owner) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const idx = self.findJobIndexLocked(event.id) orelse return false;
        const j = &self.jobs.items[idx];
        if (!j.authorized or j.rev != event.rev or !j.announced or j.state != .ready) return false;
        try self.transitionHandleLocked(j, .handled, .reported);
        return true;
    }

    pub fn pendingQuestions(self: *Store) Allocator.Error![]PendingQuestion {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: std.ArrayList(PendingQuestion) = .empty;
        errdefer {
            for (out.items) |question| question.deinit(self.allocator);
            out.deinit(self.allocator);
        }
        for (self.jobs.items) |*j| {
            if (!j.authorized or workObligation(j) != .answer) continue;
            try out.ensureUnusedCapacity(self.allocator, 1);
            const id = try self.allocator.dupe(u8, j.id);
            errdefer self.allocator.free(id);
            const title = try self.allocator.dupe(u8, j.title);
            errdefer self.allocator.free(title);
            const text = try self.allocator.dupe(u8, j.blocker_text);
            errdefer self.allocator.free(text);
            const choices = try dupeOwnedStrings(self.allocator, j.question_choices);
            out.appendAssumeCapacity(.{
                .id = id,
                .numeric_id = j.numeric_id,
                .rev = j.rev,
                .title = title,
                .text = text,
                .choices = choices,
            });
        }
        return out.toOwnedSlice(self.allocator);
    }

    pub fn takePendingMainFollowOns(self: *Store) ![]MainFollowOn {
        if (!self.is_scheduler_owner) return self.allocator.alloc(MainFollowOn, 0);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: std.ArrayList(MainFollowOn) = .empty;
        errdefer {
            for (out.items) |item| item.deinit(self.allocator);
            out.deinit(self.allocator);
        }

        for (self.jobs.items) |*j| {
            if (!j.authorized or j.announced) continue;
            if (j.workflow.wake) |wake| if (wake.target == .main and j.state == .ready) continue;
            const notify_main = self.pendingReadyJob(j) or j.state == .needs_you;
            if (!notify_main) continue;

            const body = if (j.state == .needs_you) j.blocker_text else j.outcome;
            const preview = body[0..@min(body.len, 400)];
            try out.ensureUnusedCapacity(self.allocator, 1);
            const item_id = try self.allocator.dupe(u8, j.id);
            errdefer self.allocator.free(item_id);
            const item_title = try self.allocator.dupe(u8, j.title);
            errdefer self.allocator.free(item_title);
            const item_summary = try self.allocator.dupe(u8, preview);
            out.appendAssumeCapacity(.{
                .id = item_id,
                .numeric_id = j.numeric_id,
                .title = item_title,
                .state = j.state,
                .summary_text = item_summary,
            });
            j.announced = true;
            try self.persistJobStateLocked(j);
        }

        if (out.items.len > 0) self.bumpVersion();
        return out.toOwnedSlice(self.allocator);
    }

    fn workObligation(j: *const JobRecord) ?WorkObligation {
        return switch (j.state) {
            .needs_you => switch (j.needsYouReason().?) {
                .overdue_wake => .overdue_wake,
                .cap_blocked, .settled_failure => .failure,
                .question => .answer,
                .unspecified => null,
            },
            .ready => if (!routesReadyToMainThread(j) and
                (j.recipient_kind == .user or (j.isWorkflow() and j.workflow.attention == .interrupting)) and
                (j.workflow.wake == null or j.workflow.wake.?.target != .main)) .review else null,
            .failed, .delivery_blocked => if (j.recipient_kind != .delegation and !std.mem.eql(u8, j.outcome, "Cancelled.")) .failure else null,
            else => null,
        };
    }

    fn workActions(self: *const Store, j: *const JobRecord) WorkActions {
        const obligation = workObligation(j);
        const armed = j.isArmedWake();
        const overdue = obligation == .overdue_wake;
        return .{
            .run_now = armed or overdue,
            .snooze = armed or overdue,
            .cancel = armed,
            .drop = overdue,
            .answer = obligation == .answer,
            .steer = j.state.isActive() or
                obligation == .review or (obligation == .failure and !self.pendingReadyJob(j)),
            .handle = obligation == .review or (obligation == .failure and !self.pendingReadyJob(j)),
        };
    }

    fn workGuard(j: *const JobRecord) WorkGuard {
        const kind: ?EventKind = switch (j.state) {
            .needs_you => switch (j.needsYouReason().?) {
                .cap_blocked, .settled_failure => .wake_disposition,
                .overdue_wake => .wake_overdue,
                .question, .unspecified => .question,
            },
            .ready => .outcome,
            .failed, .delivery_blocked => .failed,
            else => null,
        };
        var seq: usize = 0;
        if (kind) |wanted| {
            var index = j.events.items.len;
            while (index > 0) {
                index -= 1;
                if (j.events.items[index].kind == wanted) {
                    seq = index + 1;
                    break;
                }
            }
        }
        return .{ .rev = j.rev, .state = j.state, .decision_seq = seq, .disposition_seq = j.disposition_seq };
    }

    fn copyWorkText(allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
        return allocator.dupe(u8, instructions.truncateUtf8(text, 2048));
    }

    pub fn workProjection(self: *Store) Allocator.Error!WorkProjection {
        var projection: WorkProjection = .{
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .version = undefined,
            .entries = undefined,
            .need_you = 0,
            .ambient = 0,
        };
        errdefer projection.deinit();
        const allocator = projection.arena.allocator();
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            projection.version = self.currentVersion();
            projection.captured_at_ms = self.nowMs();
            var entries: std.ArrayList(WorkEntry) = .empty;
            for (self.jobs.items) |*j| {
                if (!j.authorized) continue;
                const obligation = workObligation(j);
                const guard = workGuard(j);
                const recent = j.state == .handled or (obligation == null and !j.state.isActive());
                if (obligation != null) {
                    projection.need_you += 1;
                } else if (!recent) {
                    projection.ambient += 1;
                }
                var probe_count: usize = 0;
                var next_probe_ms: ?i64 = null;
                var fired_seq: usize = 0;
                for (j.events.items, 1..) |event, seq| {
                    switch (event.workflow orelse continue) {
                        .wake_probe => |probe| {
                            probe_count += 1;
                            next_probe_ms = probe.next_probe_ms;
                        },
                        .wake_snoozed => |snooze| next_probe_ms = snooze.run_after_ms,
                        .wake_fired => fired_seq = seq,
                        else => {},
                    }
                }
                var barrier_done: usize = 0;
                if (j.workflow.wake) |wake| if (wake.trigger.barrier) |barrier| {
                    for (barrier.after) |id| {
                        const idx = self.findJobIndexLocked(id) orelse continue;
                        if (self.jobs.items[idx].settled_order != null) barrier_done += 1;
                    }
                };
                const attention_seq = if (j.state == .ready and routesReadyToMainThread(j))
                    0
                else if (j.state == .needs_you or obligation == .failure or (obligation == .review and j.isWorkflow()))
                    @max(guard.decision_seq, 1)
                else if (j.workflow.attention == .interrupting and j.state != .scheduled and j.state != .handled) fired_seq else 0;
                var evidence: []const u8 = "";
                var event_index = j.events.items.len;
                while (event_index > 0) {
                    event_index -= 1;
                    const event = j.events.items[event_index];
                    if (event.kind == .evidence and event.rev == j.rev) {
                        evidence = event.text;
                        break;
                    }
                }
                const raw_context = if (obligation != null and guard.decision_seq != 0 and j.state == .needs_you)
                    j.events.items[guard.decision_seq - 1].text
                else if (j.outcome.len != 0 and !j.state.isActive())
                    j.outcome
                else
                    j.last_progress;
                const full_context = try allocator.dupe(u8, raw_context);
                const compact_context = full_context[0..instructions.truncateUtf8(full_context, 2048).len];
                var canceled = j.state == .failed and std.mem.eql(u8, j.outcome, "Cancelled.");
                if (!canceled and (j.state == .failed or j.state == .handled)) {
                    var ev_idx = j.events.items.len;
                    while (ev_idx > 0) {
                        ev_idx -= 1;
                        if (j.events.items[ev_idx].workflow) |wf| {
                            if (wf == .wake_disposition and wf.wake_disposition.action == .drop) {
                                canceled = true;
                            }
                            break;
                        }
                    }
                }
                const entry: WorkEntry = .{
                    .probe_count = probe_count,
                    .next_probe_ms = next_probe_ms,
                    .barrier_done = barrier_done,
                    .attention_seq = attention_seq,
                    .report_pending = self.pendingReadyJob(j),
                    .id = try allocator.dupe(u8, j.id),
                    .numeric_id = j.numeric_id,
                    .lineage_root_id = if (j.lineage_root_id) |id| try allocator.dupe(u8, id) else null,
                    .workflow = try j.workflow.clone(allocator),
                    .overdue_ms = j.overdue_ms,
                    .created_at_ms = j.created_at_ms,
                    .parent_id = if (j.parent_id) |id| try allocator.dupe(u8, id) else null,
                    .title = try copyWorkText(allocator, j.title),
                    .target_root = try allocator.dupe(u8, if (j.target) |target| target.repo else ""),
                    .location = j.location,
                    .isolation = j.boundary.kind,
                    .boundary_profile = if (j.boundary.profile) |profile| try allocator.dupe(u8, profile) else null,
                    .execution_host = null,
                    .canceled = canceled,
                    .guard = guard,
                    .actions = if (self.is_scheduler_owner or self.allow_remote_actions) self.workActions(j) else .{},
                    .obligation = obligation,
                    .opened_ms = if (guard.decision_seq > 0) j.events.items[guard.decision_seq - 1].timestamp_ms else j.created_at_ms,
                    .recent = recent,
                    .reported = j.state == .handled and j.events.items.len > 0 and j.events.items[j.events.items.len - 1].kind == .reported,
                    .recent_ms = j.handled_at_ms orelse j.finished_at_ms orelse j.updated_at_ms,
                    .context = compact_context,
                    .full_context = full_context,
                    .question_choices = if (obligation == .answer and j.question_choices.len > 0) blk: {
                        const copied = try allocator.alloc([]const u8, j.question_choices.len);
                        for (j.question_choices, copied) |choice, *dst| dst.* = try copyWorkText(allocator, choice);
                        break :blk copied;
                    } else &.{},
                    .evidence = try copyWorkText(allocator, evidence),
                    .next_action = try copyWorkText(allocator, j.next_action),
                };
                if (entry.armed()) projection.armed_count += 1;
                try entries.append(allocator, entry);
            }
            projection.entries = try entries.toOwnedSlice(allocator);
        }
        std.mem.sort(WorkEntry, projection.entries, {}, struct {
            fn lessThan(_: void, a: WorkEntry, b: WorkEntry) bool {
                const a_rank: u8 = if (a.obligation) |kind| @backingInt(kind) else if (a.recent) 5 else 4;
                const b_rank: u8 = if (b.obligation) |kind| @backingInt(kind) else if (b.recent) 5 else 4;
                if (a_rank != b_rank) return a_rank < b_rank;
                if (a.recent and a.recent_ms != b.recent_ms) return a.recent_ms > b.recent_ms;
                if (a.obligation != null and a.opened_ms != b.opened_ms) return a.opened_ms < b.opened_ms;
                return a.numeric_id < b.numeric_id;
            }
        }.lessThan);
        return projection;
    }

    pub fn handleAtRevision(self: *Store, id: []const u8, guard: WorkGuard, now_ms: i64) !HandleReceipt {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const idx = self.findJobIndexLocked(id) orelse return error.DelegationUnavailable;
        const j = &self.jobs.items[idx];
        if (!j.authorized or !self.is_scheduler_owner) return error.DelegationUnavailable;
        if (!std.meta.eql(guard, workGuard(j)) or !self.workActions(j).handle) return error.StaleWorkTarget;
        const receipt: HandleReceipt = .{
            .id = try self.allocator.dupe(u8, j.id),
            .rev = j.rev,
            .marker = j.events.items.len + 1,
            .prior = j.state,
            .deadline_ms = now_ms + undo_window_ms,
        };
        errdefer receipt.deinit(self.allocator);
        try self.transitionHandleLocked(j, .handled, .handled_by_user);
        return receipt;
    }

    pub fn undoHandle(self: *Store, receipt: HandleReceipt, now_ms: i64) !void {
        if (now_ms >= receipt.deadline_ms) return error.UndoExpired;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const idx = self.findJobIndexLocked(receipt.id) orelse return error.DelegationUnavailable;
        const j = &self.jobs.items[idx];
        if (!j.authorized or !self.is_scheduler_owner) return error.DelegationUnavailable;
        if (j.rev != receipt.rev or j.state != .handled or j.events.items.len != receipt.marker or
            j.events.items.len == 0 or j.events.items[j.events.items.len - 1].kind != .handled_by_user)
            return error.StaleWorkTarget;
        try self.transitionHandleLocked(j, receipt.prior, .handle_undone);
    }

    fn transitionHandleLocked(self: *Store, j: *JobRecord, state: JobState, kind: EventKind) !void {
        const timestamp = self.nowMs();
        const text = switch (kind) {
            .handled_by_user => "Acknowledged by you. No changes applied.",
            .handle_undone => "Handle undone. No worker restarted.",
            .reported => "Assistant reported the outcome to the user.",
            else => unreachable,
        };
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        try j.events.ensureUnusedCapacity(self.allocator, 1);
        try self.appendRecordLocked(.{
            .schema = schema_version,
            .record = "work_disposition",
            .id = j.id,
            .state = @tagName(state),
            .kind = @tagName(kind),
            .timestamp_ms = timestamp,
            .marker = j.events.items.len + 1,
            .text = text,
        });
        self.applyHandleTransition(j, state, kind, timestamp, owned);
        self.bumpVersion();
    }

    fn applyHandleTransition(self: *Store, j: *JobRecord, state: JobState, kind: EventKind, timestamp: i64, text: []u8) void {
        j.events.appendAssumeCapacity(.{ .kind = kind, .timestamp_ms = timestamp, .rev = j.rev, .text = text });
        self.setJobStateLocked(j, state, timestamp);
        j.disposition_seq = j.events.items.len;
        j.handled_at_ms = if (state == .handled) timestamp else null;
        j.updated_at_ms = timestamp;
        if (kind == .reported) j.announced = true;
    }

    pub fn summarySnapshot(self: *Store) Allocator.Error!SummarySnapshot {
        return self.summarySnapshotInternal(false);
    }

    pub fn statusSnapshot(self: *Store) Allocator.Error!SummarySnapshot {
        return self.summarySnapshotInternal(true);
    }

    fn summarySnapshotInternal(self: *Store, all_jobs: bool) Allocator.Error!SummarySnapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var counts = SummaryCounts{};
        var requests: std.ArrayList(RequestSummary) = .empty;
        errdefer {
            for (requests.items) |r| r.deinit(self.allocator);
            requests.deinit(self.allocator);
        }
        var active_ticker: std.ArrayList([]u8) = .empty;
        errdefer {
            for (active_ticker.items) |t| self.allocator.free(t);
            active_ticker.deinit(self.allocator);
        }

        for (self.jobs.items) |*j| {
            if (!j.authorized) continue;
            if (!all_jobs and j.parent_id != null) {
                if (j.state == .scheduled) counts.scheduled += 1;
                continue;
            }
            if (j.state == .handled) continue;

            var child_list: std.ArrayList(ChildSummary) = .empty;
            errdefer {
                for (child_list.items) |c| c.deinit(self.allocator);
                child_list.deinit(self.allocator);
            }
            var c_total: usize = 0;
            var c_done: usize = 0;
            var c_needs: usize = 0;
            var c_running: usize = 0;
            var child_blocker: ?[]const u8 = null;

            for (self.jobs.items) |*k| {
                if (!k.authorized) continue;
                const pid = k.parent_id orelse continue;
                if (!std.mem.eql(u8, pid, j.id)) continue;
                c_total += 1;
                if (k.state == .ready or k.state.isFailure() or k.state == .handled) c_done += 1;
                if (k.state == .needs_you) {
                    c_needs += 1;
                    if (child_blocker == null and k.blocker_text.len > 0) child_blocker = k.blocker_text;
                }
                if (k.state == .running) c_running += 1;
                try child_list.ensureUnusedCapacity(self.allocator, 1);
                const child_id = try self.allocator.dupe(u8, k.id);
                errdefer self.allocator.free(child_id);
                const child_repo_root = try k.repoRootAlloc(self.allocator);
                errdefer if (child_repo_root) |root| self.allocator.free(root);
                const child_title = try self.allocator.dupe(u8, k.title);
                errdefer self.allocator.free(child_title);
                const child_blocker_text = try self.allocator.dupe(u8, k.blocker_text);
                errdefer self.allocator.free(child_blocker_text);
                const child_last_progress = try self.allocator.dupe(u8, k.last_progress);
                errdefer self.allocator.free(child_last_progress);
                const child_outcome = try self.allocator.dupe(u8, k.outcome);
                child_list.appendAssumeCapacity(.{
                    .id = child_id,
                    .numeric_id = k.numeric_id,
                    .repo_root = child_repo_root,
                    .title = child_title,
                    .state = k.state,
                    .blocker_text = child_blocker_text,
                    .last_progress = child_last_progress,
                    .outcome = child_outcome,
                });
            }

            const effective_state: JobState = if (all_jobs or !j.state.rollsUpChildren())
                j.state
            else if (c_needs > 0)
                .needs_you
            else if (j.state == .waiting and c_running > 0)
                .running
            else
                j.state;

            switch (effective_state) {
                .needs_you => counts.needs_you += 1,
                .ready => counts.ready += 1,
                .delivery_blocked => counts.delivery_blocked += 1,
                .failed => counts.failed += 1,
                .contact_lost => counts.contact_lost += 1,
                .paused => counts.paused += 1,
                .running => counts.running += 1,
                .waiting => counts.waiting += 1,
                .queued => counts.queued += 1,
                .scheduled => counts.scheduled += 1,
                .handled => {},
            }

            const blocker_src = if (j.blocker_text.len > 0) j.blocker_text else (child_blocker orelse "");
            const is_in_flight = effective_state == .running or effective_state == .waiting or effective_state == .needs_you or effective_state == .queued or effective_state == .scheduled;
            if (is_in_flight) {
                if (j.last_progress.len > 0) {
                    const plain_prog = try stripInlineMarkdown(self.allocator, j.last_progress);
                    defer self.allocator.free(plain_prog);
                    const tick_line = try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ j.title, plain_prog });
                    try active_ticker.append(self.allocator, tick_line);
                } else if (c_total > 0) {
                    const tick_line = try std.fmt.allocPrint(self.allocator, "{s}: {d}/{d} done", .{ j.title, c_done, c_total });
                    try active_ticker.append(self.allocator, tick_line);
                } else {
                    const tick_line = try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ j.title, effective_state.shortLabel() });
                    try active_ticker.append(self.allocator, tick_line);
                }
            }

            const current_result = if (j.result) |result| (if (result.rev == j.rev) result else null) else null;
            try requests.ensureUnusedCapacity(self.allocator, 1);
            const req_id = try self.allocator.dupe(u8, j.id);
            errdefer self.allocator.free(req_id);
            const req_title = try self.allocator.dupe(u8, j.title);
            errdefer self.allocator.free(req_title);
            const req_cwd = try j.cwdAlloc(self.allocator);
            errdefer if (req_cwd) |cwd| self.allocator.free(cwd);
            const req_repo_root = try j.repoRootAlloc(self.allocator);
            errdefer if (req_repo_root) |root| self.allocator.free(root);
            const req_model_name = try self.allocator.dupe(u8, j.model_name);
            errdefer self.allocator.free(req_model_name);
            const req_reasoning_effort = try self.allocator.dupe(u8, if (j.reasoning_effort) |effort| effort.name() else "");
            errdefer self.allocator.free(req_reasoning_effort);
            const req_recipient = try self.allocator.dupe(u8, recipientValue(j));
            errdefer self.allocator.free(req_recipient);
            const req_recipient_label = try self.formatRecipientLabelLocked(j);
            errdefer self.allocator.free(req_recipient_label);
            const req_next_action = try self.allocator.dupe(u8, j.next_action);
            errdefer self.allocator.free(req_next_action);
            const req_waiting_reason = try self.allocator.dupe(u8, j.waiting_reason);
            errdefer self.allocator.free(req_waiting_reason);
            const req_blocker_text = try self.allocator.dupe(u8, blocker_src);
            errdefer self.allocator.free(req_blocker_text);
            const req_last_progress = try self.allocator.dupe(u8, j.last_progress);
            errdefer self.allocator.free(req_last_progress);
            const req_outcome = try self.allocator.dupe(u8, j.outcome);
            errdefer self.allocator.free(req_outcome);
            const req_parent_id = if (j.parent_id) |id| try self.allocator.dupe(u8, id) else null;
            errdefer if (req_parent_id) |id| self.allocator.free(id);
            const req_branch = if (all_jobs and j.boundary.branchName().len > 0) try self.allocator.dupe(u8, j.boundary.branchName()) else null;
            errdefer if (req_branch) |branch| self.allocator.free(branch);
            const req_commit = if (all_jobs and current_result != null) blk: {
                for (current_result.?.evidence) |item| {
                    if (item == .git_commit) break :blk try self.allocator.dupe(u8, item.git_commit);
                }
                break :blk null;
            } else null;
            errdefer if (req_commit) |commit| self.allocator.free(commit);
            const req_children = try child_list.toOwnedSlice(self.allocator);
            requests.appendAssumeCapacity(.{
                .id = req_id,
                .numeric_id = j.numeric_id,
                .title = req_title,
                .cwd = req_cwd,
                .repo_root = req_repo_root,
                .effective_state = effective_state,
                .own_state = j.state,
                .parent_id = req_parent_id,
                .recipient_kind = j.recipient_kind,
                .branch = req_branch,
                .commit = req_commit,
                .expect = j.workflow.expect,
                .delivery_status = if (current_result) |result| result.delivery_status else null,
                .location = j.location,
                .model_name = req_model_name,
                .reasoning_effort = req_reasoning_effort,
                .recipient = req_recipient,
                .recipient_label = req_recipient_label,
                .next_action = req_next_action,
                .waiting_reason = req_waiting_reason,
                .blocker_text = req_blocker_text,
                .last_progress = req_last_progress,
                .outcome = req_outcome,
                .started_at_ms = j.started_at_ms,
                .last_contact_ms = j.last_contact_ms,
                .updated_at_ms = j.updated_at_ms,
                .seen = j.seen_at_ms != null,
                .rev = j.rev,
                .ack_rev = j.ack_rev,
                .children_total = c_total,
                .children_done = c_done,
                .children_needs_you = c_needs,
                .children_running = c_running,
                .children = req_children,
            });
        }

        std.mem.sort(RequestSummary, requests.items, {}, struct {
            fn lessThan(_: void, a: RequestSummary, b: RequestSummary) bool {
                const ra = a.effective_state.priorityRank();
                const rb = b.effective_state.priorityRank();
                if (ra != rb) return ra < rb;
                return a.numeric_id < b.numeric_id;
            }
        }.lessThan);

        return .{
            .counts = counts,
            .requests = try requests.toOwnedSlice(self.allocator),
            .ticker_items = try active_ticker.toOwnedSlice(self.allocator),
        };
    }

    pub fn buildReturnDigest(self: *Store) Allocator.Error!ReturnDigest {
        const snap = try self.summarySnapshot();
        defer snap.deinit(self.allocator);

        var digest = ReturnDigest{
            .needs_you = snap.counts.needs_you,
            .ready = snap.counts.ready,
            .paused = snap.counts.paused,
            .contact_lost = snap.counts.contact_lost,
            .failed = snap.counts.failed,
        };
        var work = try self.workProjection();
        defer work.deinit();
        var actual_needs: usize = 0;
        for (work.entries) |entry| {
            if (entry.guard.state != .needs_you) continue;
            actual_needs += 1;
            if (entry.obligation == .overdue_wake) digest.overdue_wakes += 1;
        }
        digest.needs_you = @max(digest.needs_you, actual_needs);
        if (digest.needs_you == 0) {
            return digest;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        try out.print(self.allocator, "Since you left: {d} need you", .{digest.needs_you});

        if (digest.overdue_wakes > 0) try out.print(self.allocator, " · {d} overdue wake{s}", .{
            digest.overdue_wakes, if (digest.overdue_wakes == 1) "" else "s",
        });

        var shown: usize = 0;
        for (work.entries) |entry| {
            if (entry.guard.state != .needs_you) continue;
            if (shown >= 6) break;
            shown += 1;
            const clipped = instructions.truncateUtf8(entry.context, 100);
            try out.print(self.allocator, "\n  #{d} {s}", .{ entry.numeric_id, entry.title });
            if (clipped.len > 0) try out.print(self.allocator, " — {s}", .{clipped});
        }
        if (digest.overdue_wakes > 0) {
            try out.appendSlice(self.allocator, "\nPress Ctrl+T to inspect overdue wakes and choose Run now, Snooze, or Drop.");
        }
        if (digest.needs_you > digest.overdue_wakes) {
            try out.appendSlice(self.allocator, "\nReply with /answer #<number> <decision>, or press Ctrl+T to inspect.");
        }
        digest.text = try out.toOwnedSlice(self.allocator);
        return digest;
    }

    pub const missed_wake_grace_ms = 60_000;

    fn reconcileOnStartup(self: *Store) !void {
        const now_ms = self.nowMs();
        var changed = false;
        for (self.jobs.items) |*j| {
            if (j.authorized and j.state == .scheduled) {
                if (j.workflow.wake) |wake| {
                    if (wake.trigger.run_after_ms) |due_ms| {
                        const overdue_ms = now_ms -| due_ms;
                        if (overdue_ms > missed_wake_grace_ms) {
                            if (wake.trigger.isRecurring()) {
                                switch (wake.missed_policy) {
                                    .ask => try self.publishWorkflowEventLocked(j, .{ .wake_overdue = .{ .overdue_ms = overdue_ms } }, now_ms, true, null),
                                    .drop => {
                                        const next_ms = try nextRecurringFireMs(wake.trigger, due_ms, now_ms);
                                        try self.publishWorkflowEventLocked(j, .{ .wake_disposition = .{
                                            .action = .skip_missed,
                                            .reason = "Missed recurring ticks skipped by policy",
                                            .run_after_ms = next_ms,
                                        } }, now_ms, true, null);
                                    },
                                    .fire_once => continue,
                                }
                            } else {
                                switch (wake.missed_policy) {
                                    .ask => try self.publishWorkflowEventLocked(j, .{ .wake_overdue = .{ .overdue_ms = overdue_ms } }, now_ms, true, null),
                                    .drop => try self.publishWorkflowEventLocked(j, .{ .wake_disposition = .{ .action = .drop, .reason = "Missed wake dropped by policy" } }, now_ms, true, null),
                                    .fire_once => continue,
                                }
                            }
                            changed = true;
                        }
                    }
                } else {
                    try self.degradeScheduledWithoutWakeLocked(j, now_ms);
                    changed = true;
                }
            }
            if (j.state == .ready and routesReadyToMainThread(j)) j.announced = false;
            if (j.state == .running) {
                if (self.had_clean_shutdown) {
                    self.setJobStateLocked(j, .paused, j.last_contact_ms);
                    try replaceOwned(self.allocator, &j.waiting_reason, "Paused when client closed");
                    const note = "Client closed while running locally; paused rather than continuing offline.";
                    try j.events.ensureUnusedCapacity(self.allocator, 1);
                    j.events.appendAssumeCapacity(.{
                        .kind = .status,
                        .timestamp_ms = now_ms,
                        .rev = j.rev,
                        .text = try self.allocator.dupe(u8, note),
                    });
                    try self.persistEventLocked(j.id, .status, now_ms, j.rev, note);
                } else {
                    self.setJobStateLocked(j, .contact_lost, j.last_contact_ms);
                    try replaceOwned(self.allocator, &j.waiting_reason, "Worker stopped reporting before finishing");
                    const note = "Contact lost before worker reported an outcome; not replayed automatically.";
                    try j.events.ensureUnusedCapacity(self.allocator, 1);
                    j.events.appendAssumeCapacity(.{
                        .kind = .status,
                        .timestamp_ms = now_ms,
                        .rev = j.rev,
                        .text = try self.allocator.dupe(u8, note),
                    });
                    try self.persistEventLocked(j.id, .status, now_ms, j.rev, note);
                }
                j.updated_at_ms = now_ms;
                try self.persistJobStateLocked(j);
                changed = true;
            }
        }
        self.reconciled_on_open = changed;
        if (changed) self.bumpVersion();
    }

    fn appendEncodedLineLocked(self: *Store, line: []const u8) !?u64 {
        const file = self.file orelse return null;
        if (!self.is_scheduler_owner) return error.AssistantReadOnly;
        if (self.journal_write_failed) return error.JournalUnavailable;

        const end_pos = try file.length(self.io);
        errdefer {
            file.setLength(self.io, end_pos) catch {
                self.journal_write_failed = true;
            };
            if (!self.journal_write_failed) file.sync(self.io) catch {
                self.journal_write_failed = true;
            };
        }
        try file.writePositionalAll(self.io, line, end_pos);
        try file.sync(self.io);
        return end_pos;
    }

    fn appendChecksummedJsonLocked(self: *Store, payload_json: []const u8) !?u64 {
        if (self.file == null) return null;
        if (self.journal_write_failed) return error.JournalUnavailable;
        const serialized = try record_codec.frameJsonObject(self.allocator, payload_json);
        defer self.allocator.free(serialized.line);
        return self.appendEncodedLineLocked(serialized.line);
    }

    fn appendRecordLocked(self: *Store, record: anytype) !void {
        _ = try self.appendOffsetRecordLocked(record);
    }

    fn appendOffsetRecordLocked(self: *Store, record: anytype) !?u64 {
        if (self.file == null) return null;
        if (self.journal_write_failed) return error.JournalUnavailable;
        const serialized = try record_codec.encodeLine(self.allocator, record);
        defer self.allocator.free(serialized.line);
        return self.appendEncodedLineLocked(serialized.line);
    }

    fn persistBoundaryLocked(self: *Store, id: []const u8, kind: []const u8, generation: u64, runtime: ?isolation.Boundary.Runtime) !void {
        try self.appendRecordLocked(.{
            .schema = schema_version,
            .record = kind,
            .id = id,
            .generation = generation,
            .runtime = runtime,
        });
    }

    const CreatedRecord = struct {
        schema: u32,
        record: []const u8,
        id: []const u8,
        numeric_id: u64,
        parent_id: ?[]const u8,
        lineage_root_id: ?[]const u8,
        chain_depth: u32,
        workflow: WorkflowSpec,
        reschedules: u32,
        iterations: u32,
        title: []const u8,
        goal: []const u8,
        recipient_kind: []const u8,
        recipient_job_id: ?[]const u8,
        next_action: []const u8,
        location: []const u8,
        target: ?isolation.Target,
        boundary: isolation.Boundary.Spec,
        model_name: []const u8,
        reasoning_effort: ?ReasoningEffort,
        created_at_ms: i64,
        trigger_identity: ?idempotency.Identity,
    };

    fn jobSchema(j: *const JobRecord) u32 {
        const workflow = j.workflow;
        if (workflow.expect != null) return delivery_schema;
        if (j.recipient_kind == .user and j.isWorkflow() and workflow.attention == .ambient and
            (workflow.wake == null or workflow.wake.?.target == .worker)) return extended_work_schema;
        const wake = workflow.wake orelse return if (workflow.handoff_packet != null and routesReadyToMainThread(j))
            extended_work_schema
        else
            schema_version;
        if (workflow.report_to_main or wake.trigger.isRecurring()) return extended_work_schema;
        if (wake.trigger.barrier) |barrier| {
            if (barrier.evidence_only) return extended_work_schema;
        }
        return schema_version;
    }

    fn createdRecord(j: *const JobRecord) CreatedRecord {
        return .{
            .schema = jobSchema(j),
            .record = if (j.state == .scheduled) "wake_scheduled" else "job_created",
            .id = j.id,
            .numeric_id = j.numeric_id,
            .parent_id = j.parent_id,
            .lineage_root_id = j.lineage_root_id,
            .chain_depth = j.chain_depth,
            .workflow = j.workflow,
            .reschedules = j.reschedules,
            .iterations = j.iterations,
            .title = j.title,
            .goal = j.goal,
            .recipient_kind = @tagName(j.recipient_kind),
            .recipient_job_id = j.recipient_job_id,
            .next_action = j.next_action,
            .location = @tagName(j.location),
            .target = j.target,
            .boundary = j.boundary.spec(),
            .model_name = j.model_name,
            .reasoning_effort = j.reasoning_effort,
            .created_at_ms = j.created_at_ms,
            .trigger_identity = j.trigger_identity,
        };
    }

    fn persistJobCreatedLocked(self: *Store, j: *const JobRecord) !?u64 {
        return self.appendOffsetRecordLocked(createdRecord(j));
    }

    fn persistJobStateLocked(self: *Store, j: *const JobRecord) !void {
        try self.appendRecordLocked(.{
            .schema = if (j.state == .delivery_blocked) delivery_schema else schema_version,
            .record = "job_state",
            .id = j.id,
            .state = @tagName(j.state),
            .rev = j.rev,
            .ack_rev = j.ack_rev,
            .turns = j.turns,
            .runtime_ms = j.runtime_ms,
            .active_since_ms = j.active_since_ms,
            .updated_at_ms = j.updated_at_ms,
            .started_at_ms = j.started_at_ms,
            .last_contact_ms = j.last_contact_ms,
            .finished_at_ms = j.finished_at_ms,
            .seen_at_ms = j.seen_at_ms,
            .handled_at_ms = j.handled_at_ms,
            .announced = j.announced,
            .authorized = j.authorized,
            .waiting_reason = j.waiting_reason,
            .blocker_text = j.blocker_text,
            .question_choices = if (j.question_choices.len > 0) j.question_choices else null,
            .last_progress = j.last_progress,
            .outcome = j.outcome,
            .last_steer_text = j.last_steer_text,
        });
    }

    fn persistHeartbeatLocked(self: *Store, job_id: []const u8, timestamp_ms: i64, last_progress: ?[]const u8) !void {
        try self.appendRecordLocked(.{
            .schema = schema_version,
            .record = "job_heartbeat",
            .id = job_id,
            .timestamp_ms = timestamp_ms,
            .last_progress = last_progress,
        });
    }

    fn persistEventLocked(self: *Store, job_id: []const u8, kind: EventKind, timestamp_ms: i64, rev: u64, text: []const u8) !void {
        _ = try self.appendJobEventLocked(job_id, kind, timestamp_ms, rev, text);
    }

    fn persistQuestionEventLocked(self: *Store, job_id: []const u8, timestamp_ms: i64, rev: u64, text: []const u8, choices: []const []const u8) !void {
        if (choices.len == 0) {
            _ = try self.appendJobEventLocked(job_id, .question, timestamp_ms, rev, text);
            return;
        }
        _ = try self.appendOffsetRecordLocked(.{
            .schema = schema_version,
            .record = "job_event",
            .id = job_id,
            .kind = @tagName(EventKind.question),
            .timestamp_ms = timestamp_ms,
            .rev = rev,
            .text = text,
            .choices = choices,
        });
    }

    fn appendJobEventLocked(self: *Store, job_id: []const u8, kind: EventKind, timestamp_ms: i64, rev: u64, text: []const u8) !?u64 {
        return self.appendOffsetRecordLocked(.{
            .schema = schema_version,
            .record = "job_event",
            .id = job_id,
            .kind = @tagName(kind),
            .timestamp_ms = timestamp_ms,
            .rev = rev,
            .text = text,
        });
    }

    fn persistShutdownMarkerLocked(self: *Store, now_ms: i64) !void {
        try self.appendRecordLocked(.{
            .schema = schema_version,
            .record = "shutdown_clean",
            .timestamp_ms = now_ms,
        });
    }

    const ReplayRangeResult = struct {
        valid_end: u64 = 0,
        parsed_bytes: u64 = 0,
        tail_anchor: [32]u8 = @splat(0),
        tail_anchor_len: u8 = 0,
    };

    fn verifyTailAnchorLocked(self: *const Store, file: File) bool {
        if (self.replayed_length == 0) return true;
        if (self.tail_anchor_len == 0 or self.replayed_length < self.tail_anchor_len) return false;
        var check_buf: [32]u8 = undefined;
        const anchor_len: usize = self.tail_anchor_len;
        const read_offset = self.replayed_length - anchor_len;
        const got = file.readPositionalAll(self.io, check_buf[0..anchor_len], read_offset) catch return false;
        if (got != anchor_len) return false;
        return std.mem.eql(u8, check_buf[0..anchor_len], self.tail_anchor[0..anchor_len]);
    }

    fn replayRangeLocked(self: *Store, file: File, start_offset: u64, file_len: u64) !ReplayRangeResult {
        if (file_len <= start_offset) return .{ .valid_end = start_offset };

        const span = file_len - start_offset;
        var read_buf: std.ArrayList(u8) = .empty;
        defer read_buf.deinit(self.allocator);
        try read_buf.ensureTotalCapacityPrecise(self.allocator, @intCast(@min(span, record_codec.read_chunk_size)));

        var line_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer line_arena.deinit();

        const ReplayCtx = struct {
            store: *Store,
            line_arena: *std.heap.ArenaAllocator,
            valid_end: u64,
            tail_anchor: [32]u8 = @splat(0),
            tail_anchor_len: u8 = 0,

            fn recordTailAnchor(ctx: *@This(), raw_line: []const u8) void {
                const max_body: usize = ctx.tail_anchor.len - 1;
                const copy_len: usize = @min(raw_line.len, max_body);
                if (copy_len > 0) {
                    @memcpy(ctx.tail_anchor[0..copy_len], raw_line[raw_line.len - copy_len ..]);
                }
                ctx.tail_anchor[copy_len] = '\n';
                ctx.tail_anchor_len = @intCast(copy_len + 1);
            }

            fn onLine(ctx: *@This(), offset: u64, raw_line: []const u8) anyerror!void {
                const line_end = offset + raw_line.len + 1;
                if (raw_line.len == 0) {
                    ctx.valid_end = line_end;
                    ctx.recordTailAnchor(raw_line);
                    return;
                }
                defer _ = ctx.line_arena.reset(.retain_capacity);
                const data_json = record_codec.unwrapVerifiedJson(raw_line) catch return error.CorruptDelegationStore;
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.line_arena.allocator(), data_json, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.CorruptDelegationStore,
                };
                if (parsed != .object) return error.CorruptDelegationStore;
                try ctx.store.applyPersistedRecord(parsed.object, offset);
                ctx.valid_end = line_end;
                ctx.recordTailAnchor(raw_line);
            }
        };
        var ctx = ReplayCtx{
            .store = self,
            .line_arena = &line_arena,
            .valid_end = start_offset,
        };
        record_codec.scanFileLinesFrom(self.allocator, self.io, file, start_offset, file_len, &read_buf, &ctx, ReplayCtx.onLine) catch |err| switch (err) {
            error.CorruptLog => return error.CorruptDelegationStore,
            else => return err,
        };
        return .{
            .valid_end = ctx.valid_end,
            .parsed_bytes = ctx.valid_end - start_offset,
            .tail_anchor = ctx.tail_anchor,
            .tail_anchor_len = ctx.tail_anchor_len,
        };
    }

    fn replayAndTruncatePartialTail(self: *Store) !void {
        const file = self.file orelse return;
        var stat = try file.stat(self.io);
        const file_len = stat.size;
        self.replayed_length = 0;
        self.tail_anchor_len = 0;
        self.observed_file_size = file_len;
        self.observed_inode = stat.inode;
        self.observed_mtime_ns = stat.mtime.nanoseconds;
        self.observed_ctime_ns = stat.ctime.nanoseconds;
        self.last_refresh_parsed_bytes = 0;
        if (file_len == 0) return;

        const res = try self.replayRangeLocked(file, 0, file_len);
        self.replayed_length = res.valid_end;
        self.tail_anchor = res.tail_anchor;
        self.tail_anchor_len = res.tail_anchor_len;
        self.last_refresh_parsed_bytes = res.parsed_bytes;

        if (res.valid_end < file_len and self.is_scheduler_owner) {
            try file.setLength(self.io, res.valid_end);
            try file.sync(self.io);
            stat = try file.stat(self.io);
            self.observed_file_size = stat.size;
            self.observed_inode = stat.inode;
            self.observed_mtime_ns = stat.mtime.nanoseconds;
            self.observed_ctime_ns = stat.ctime.nanoseconds;
        }
    }

    fn findPersistedJobLocked(self: *Store, obj: std.json.ObjectMap) !*JobRecord {
        const id = getString(obj, "id") orelse return error.CorruptDelegationStore;
        const idx = self.findJobIndexLocked(id) orelse return error.CorruptDelegationStore;
        return &self.jobs.items[idx];
    }

    fn applyPersistedRecord(self: *Store, obj: std.json.ObjectMap, offset: u64) anyerror!void {
        const version = getInt(obj, "schema") orelse return error.UnsupportedDelegationSchema;
        if (version < min_supported_schema_version or version > delivery_schema) return error.UnsupportedDelegationSchema;
        const rec_kind = getString(obj, "record") orelse return error.CorruptDelegationStore;

        if (version >= extended_work_schema) {
            self.has_extended_work_schema = true;
            if (std.mem.eql(u8, rec_kind, "extended_work")) return;
        }
        if (std.mem.eql(u8, rec_kind, "foreground_submit")) {
            const identity = try parseField(idempotency.Identity, self.allocator, obj, "identity");
            defer identity.deinit();
            const receipt = try parseField(idempotency.SubmitReceipt, self.allocator, obj, "receipt");
            defer receipt.deinit();
            if (!receipt.value.accepted or receipt.value.entry_id == 0 or self.submit_receipts.contains(identity.value.key)) return error.CorruptDelegationStore;
            try self.submit_receipts.put(self.allocator, identity.value.key, .{ .identity = identity.value, .receipt = receipt.value });
            self.last_submit_receipt = receipt.value;
            return;
        }
        if (std.mem.eql(u8, rec_kind, "shutdown_clean")) {
            self.had_clean_shutdown = true;
            return;
        }
        self.had_clean_shutdown = false;

        if (std.mem.eql(u8, rec_kind, "soak_ladder_scheduled")) {
            const rungs = obj.get("rungs") orelse return error.CorruptDelegationStore;
            if (rungs != .array or rungs.array.items.len == 0 or rungs.array.items.len > 8) return error.CorruptDelegationStore;
            for (rungs.array.items) |rung| {
                if (rung != .object or !std.mem.eql(u8, getString(rung.object, "record") orelse "", "wake_scheduled")) return error.CorruptDelegationStore;
                try self.applyPersistedRecord(rung.object, offset);
            }
            return;
        }

        const scheduled = std.mem.eql(u8, rec_kind, "wake_scheduled");
        if (scheduled or std.mem.eql(u8, rec_kind, "job_created")) {
            return self.replayJobCreatedLocked(obj, version, scheduled, offset);
        }

        if (std.mem.eql(u8, rec_kind, "hat_transition")) {
            return self.replayLegacyHatTransitionLocked(obj, offset);
        }

        if (std.mem.eql(u8, rec_kind, "soft_budget_warned")) {
            return self.replayLegacySoftBudgetLocked(obj, offset);
        }

        if (std.meta.stringToEnum(std.meta.Tag(WorkflowEvent), rec_kind)) |tag| {
            return self.replayWorkflowEventLocked(obj, tag, offset);
        }

        if (std.mem.startsWith(u8, rec_kind, "boundary_")) {
            return self.replayBoundaryRecordLocked(obj, rec_kind);
        }

        if (std.mem.eql(u8, rec_kind, "job_result")) {
            const job = try self.findPersistedJobLocked(obj);
            const timestamp = getInt(obj, "timestamp_ms") orelse return error.CorruptDelegationStore;
            const result = try parseField(isolation.Result, self.allocator, obj, "result");
            defer result.deinit();
            if (job.state != .running or result.value.rev != job.rev or result.value.generation != job.boundary.generation or
                !job.boundary.canFinish()) return error.CorruptDelegationStore;
            if ((job.workflow.expect != null) != (result.value.delivery_status != null)) return error.CorruptDelegationStore;
            for (result.value.evidence) |item| if (!item.valid()) return error.CorruptDelegationStore;
            try self.publishJobResult(job, result.value, timestamp, false);
            return;
        }

        if (std.mem.eql(u8, rec_kind, "work_instruction")) {
            const j = try self.findPersistedJobLocked(obj);
            const kind = std.meta.stringToEnum(EventKind, getString(obj, "kind") orelse "") orelse return error.CorruptDelegationStore;
            if (kind != .answer and kind != .steer_sent) return error.CorruptDelegationStore;
            if (getInt(obj, "rev") != @as(i64, @intCast(j.rev + 1))) return error.CorruptDelegationStore;
            const text = getString(obj, "text") orelse return error.CorruptDelegationStore;
            const actor = try parsePersistedSteerActor(obj, kind);
            try j.events.ensureUnusedCapacity(self.allocator, 1);
            const event_text = try self.allocator.dupe(u8, text);
            errdefer self.allocator.free(event_text);
            const steering = if (kind == .steer_sent) try self.allocator.dupe(u8, text) else null;
            self.publishWorkInstruction(j, kind, actor, getInt(obj, "timestamp_ms") orelse 0, event_text, steering);
            return;
        }

        if (std.mem.eql(u8, rec_kind, "acp_handback_prompt_fence")) {
            const j = try self.findPersistedJobLocked(obj);
            if (getInt(obj, "rev") != @as(i64, @intCast(j.rev))) return error.CorruptDelegationStore;
            const fenced = getBool(obj, "fenced") orelse return error.CorruptDelegationStore;
            j.acp_prompt_fence_rev = if (fenced) j.rev else null;
            self.needs_extended_work_schema = true;
            return;
        }

        if (std.mem.eql(u8, rec_kind, "work_disposition")) {
            const j = try self.findPersistedJobLocked(obj);
            const state = std.meta.stringToEnum(JobState, getString(obj, "state") orelse "") orelse return error.CorruptDelegationStore;
            const kind = std.meta.stringToEnum(EventKind, getString(obj, "kind") orelse "") orelse return error.CorruptDelegationStore;
            if (kind != .handled_by_user and kind != .handle_undone and kind != .reported) return error.CorruptDelegationStore;
            if (getInt(obj, "marker") != @as(i64, @intCast(j.events.items.len + 1))) return error.CorruptDelegationStore;
            try j.events.ensureUnusedCapacity(self.allocator, 1);
            self.applyHandleTransition(j, state, kind, getInt(obj, "timestamp_ms") orelse 0, try self.allocator.dupe(u8, getString(obj, "text") orelse ""));
            return;
        }

        if (std.mem.eql(u8, rec_kind, "job_state")) {
            return self.replayJobStateLocked(obj);
        }

        if (std.mem.eql(u8, rec_kind, "job_heartbeat")) {
            const j = try self.findPersistedJobLocked(obj);
            if (getInt(obj, "timestamp_ms")) |v| {
                j.last_contact_ms = v;
                j.updated_at_ms = v;
            }
            if (getString(obj, "last_progress")) |v| {
                try replaceOwned(self.allocator, &j.last_progress, v);
            }
            return;
        }

        if (std.mem.eql(u8, rec_kind, "job_event")) {
            const j = try self.findPersistedJobLocked(obj);
            const kind_str = getString(obj, "kind") orelse return error.CorruptDelegationStore;
            const kind = std.meta.stringToEnum(EventKind, kind_str) orelse if (std.mem.eql(u8, kind_str, "hat_transition") or std.mem.eql(u8, kind_str, "soft_deadline"))
                EventKind.status
            else
                return error.CorruptDelegationStore;
            const ts = getInt(obj, "timestamp_ms") orelse 0;
            const rev: u64 = @intCast(getInt(obj, "rev") orelse 0);
            const text = getString(obj, "text") orelse "";
            const actor = try parsePersistedSteerActor(obj, kind);
            const choices = try parseOptionalChoices(self.allocator, obj, "choices");
            errdefer freeOwnedStrings(self.allocator, choices);
            try j.events.ensureUnusedCapacity(self.allocator, 1);
            const event_text = try self.allocator.dupe(u8, text);
            j.events.appendAssumeCapacity(.{
                .kind = kind,
                .timestamp_ms = ts,
                .rev = rev,
                .text = event_text,
                .actor = actor,
                .choices = choices,
                .journal_offset = offset,
            });
            return;
        }
        return error.CorruptDelegationStore;
    }

    fn parsePersistedSteerActor(obj: std.json.ObjectMap, kind: EventKind) error{CorruptDelegationStore}!?SteerActor {
        if (kind != .steer_sent) return null;
        const actor_val = obj.get("actor") orelse return .assistant;
        if (actor_val == .null) return .assistant;
        if (actor_val != .string) return error.CorruptDelegationStore;
        return std.meta.stringToEnum(SteerActor, actor_val.string) orelse error.CorruptDelegationStore;
    }

    fn boundUtf8Text(allocator: Allocator, text: []const u8, max_bytes: usize) Allocator.Error![]u8 {
        if (text.len <= max_bytes) return allocator.dupe(u8, text);
        const suffix = "...";
        if (max_bytes <= suffix.len) return allocator.dupe(u8, text[0..max_bytes]);
        var cut = max_bytes - suffix.len;
        while (cut > 0 and (text[cut] & 0b1100_0000) == 0b1000_0000) : (cut -= 1) {}
        var out = try allocator.alloc(u8, cut + suffix.len);
        @memcpy(out[0..cut], text[0..cut]);
        @memcpy(out[cut..], suffix);
        return out;
    }

    fn collectUserSteersLocked(allocator: Allocator, j: *const JobRecord) Allocator.Error![]UserSteerContext {
        const total_events = j.events.items.len;
        var out: std.ArrayList(UserSteerContext) = .empty;
        errdefer {
            for (out.items) |item| item.deinit(allocator);
            out.deinit(allocator);
        }
        for (j.events.items, 0..) |ev, event_index| {
            if (ev.kind != .steer_sent or ev.actor != .user) continue;
            const bounded_text = try boundUtf8Text(allocator, ev.text, max_handoff_user_steer_bytes);
            errdefer allocator.free(bounded_text);
            const delegation_id = try allocator.dupe(u8, j.id);
            errdefer allocator.free(delegation_id);
            const ref = try std.fmt.allocPrint(allocator, "{s}#event:{d}", .{ j.id, event_index });
            errdefer allocator.free(ref);
            try out.append(allocator, .{
                .text = bounded_text,
                .rev = ev.rev,
                .ts_ms = ev.timestamp_ms,
                .cursor = .{
                    .delegation_id = delegation_id,
                    .event_index = event_index,
                    .rev = ev.rev,
                    .total_events = total_events,
                    .ref = ref,
                },
            });
        }
        return out.toOwnedSlice(allocator);
    }

    fn freeUserSteers(allocator: Allocator, items: []const UserSteerContext) void {
        for (items) |item| item.deinit(allocator);
        allocator.free(items);
    }

    fn replayJobCreatedLocked(self: *Store, obj: std.json.ObjectMap, version: i64, scheduled: bool, offset: u64) !void {
        const id = getString(obj, "id") orelse return error.CorruptDelegationStore;
        const numeric_id = std.math.cast(u64, getInt(obj, "numeric_id") orelse return error.CorruptDelegationStore) orelse return error.CorruptDelegationStore;
        const title = getString(obj, "title") orelse "Delegated request";
        const goal = getString(obj, "goal") orelse "";
        const parent_id = getString(obj, "parent_id");
        const recipient_kind = std.meta.stringToEnum(RecipientKind, getString(obj, "recipient_kind") orelse return error.CorruptDelegationStore) orelse return error.CorruptDelegationStore;
        const recipient_job_id = getString(obj, "recipient_job_id");
        const next_action = getString(obj, "next_action") orelse "";
        const location = std.meta.stringToEnum(ExecutionLocation, getString(obj, "location") orelse return error.CorruptDelegationStore) orelse return error.CorruptDelegationStore;
        const created_at_ms = getInt(obj, "created_at_ms") orelse 0;

        const target = try parseField(?isolation.Target, self.allocator, obj, "target");
        defer target.deinit();
        if (target.value) |value| if (!value.valid()) return error.CorruptDelegationStore;
        const boundary = try parseField(isolation.Boundary.Spec, self.allocator, obj, "boundary");
        defer boundary.deinit();
        if (!boundary.value.valid()) return error.CorruptDelegationStore;

        const parsed_workflow = if (obj.contains("workflow")) try parseField(WorkflowSpec, self.allocator, obj, "workflow") else null;
        defer if (parsed_workflow) |workflow| workflow.deinit();
        const workflow = if (parsed_workflow) |parsed_spec| parsed_spec.value else WorkflowSpec{};
        if (scheduled != (workflow.wake != null)) return error.CorruptDelegationStore;
        const legacy_parent = if (version == 2 and parent_id != null)
            if (self.findJobIndexLocked(parent_id.?)) |idx| &self.jobs.items[idx] else null
        else
            null;
        const lineage = getString(obj, "lineage_root_id") orelse if (legacy_parent) |job| job.rootId() else null;
        const depth = std.math.cast(u32, getInt(obj, "chain_depth") orelse
            if (legacy_parent) |job| @as(i64, job.chain_depth) + 1 else 0) orelse return error.CorruptDelegationStore;
        const reschedules = std.math.cast(u32, getInt(obj, "reschedules") orelse 0) orelse return error.CorruptDelegationStore;
        const iterations = std.math.cast(u32, getInt(obj, "iterations") orelse 0) orelse return error.CorruptDelegationStore;

        var rec = JobRecord{
            .id = &.{},
            .numeric_id = numeric_id,
            .parent_id = null,
            .title = &.{},
            .goal = &.{},
            .recipient_kind = recipient_kind,
            .recipient_job_id = null,
            .next_action = &.{},
            .location = location,
            .target = null,
            .boundary = .{ .kind = boundary.value.kind, .profile = null },
            .model_name = &.{},
            .reasoning_effort = if (getString(obj, "reasoning_effort")) |effort| ReasoningEffort.parse(effort) else null,
            .created_at_ms = created_at_ms,
            .updated_at_ms = created_at_ms,
            .last_contact_ms = created_at_ms,
            .waiting_reason = &.{},
            .blocker_text = &.{},
            .last_progress = &.{},
            .outcome = &.{},
            .last_steer_text = &.{},
        };
        errdefer rec.deinit(self.allocator);
        rec.id = try self.allocator.dupe(u8, id);
        rec.title = try self.allocator.dupe(u8, title);
        rec.goal = try self.allocator.dupe(u8, goal);
        rec.next_action = try self.allocator.dupe(u8, next_action);
        rec.model_name = try self.allocator.dupe(u8, getString(obj, "model_name") orelse "");
        rec.parent_id = if (parent_id) |value| try self.allocator.dupe(u8, value) else null;
        rec.recipient_job_id = if (recipient_job_id) |value| try self.allocator.dupe(u8, value) else null;
        rec.state = if (scheduled) .scheduled else .queued;
        rec.lineage_root_id = if (lineage) |root| try self.allocator.dupe(u8, root) else null;
        rec.chain_depth = depth;
        rec.workflow = try workflow.clone(self.allocator);
        rec.reschedules = reschedules;
        rec.iterations = iterations;
        if (obj.contains("trigger_identity")) {
            const identity = try parseField(?idempotency.Identity, self.allocator, obj, "trigger_identity");
            defer identity.deinit();
            rec.trigger_identity = identity.value;
        }
        if (jobSchema(&rec) >= extended_work_schema) self.needs_extended_work_schema = true;
        rec.target = if (target.value) |value| try value.clone(self.allocator) else null;
        rec.boundary = try isolation.Boundary.init(boundary.value, self.allocator);
        try rec.events.ensureUnusedCapacity(self.allocator, if (scheduled) 2 else 1);
        rec.events.appendAssumeCapacity(.{
            .kind = .request,
            .timestamp_ms = created_at_ms,
            .rev = 0,
            .text = try self.allocator.dupe(u8, goal),
        });
        if (scheduled) {
            rec.events.appendAssumeCapacity(.{
                .kind = .wake_scheduled,
                .timestamp_ms = created_at_ms,
                .text = try self.allocator.dupe(u8, EventKind.wake_scheduled.label()),
                .journal_offset = offset,
            });
        }
        try self.jobs.append(self.allocator, rec);
        if (numeric_id >= self.next_numeric_id) self.next_numeric_id = numeric_id + 1;
    }

    fn replayLegacyHatTransitionLocked(self: *Store, obj: std.json.ObjectMap, offset: u64) !void {
        const job = try self.findPersistedJobLocked(obj);
        const timestamp = getInt(obj, "timestamp_ms") orelse return error.CorruptDelegationStore;
        if (getInt(obj, "rev") != std.math.cast(i64, job.rev)) return error.CorruptDelegationStore;
        const payload = if (obj.get("payload")) |val| if (val == .object) val.object else null else null;
        const summary = if (payload) |p| getString(p, "summary") else null;
        const to_hat = if (payload) |p| getString(p, "to_hat") else null;
        const raw_text = summary orelse "Legacy hat transition";
        const text = try sanitizePublicText(self.allocator, raw_text);
        errdefer self.allocator.free(text);
        const parsed_result = if (payload) |p| blk: {
            if (p.get("result")) |rv| {
                if (rv != .null) {
                    break :blk try parseField(isolation.Result, self.allocator, p, "result");
                }
            }
            break :blk null;
        } else null;
        defer if (parsed_result) |r| r.deinit();
        const prepared_result = if (parsed_result) |r| try PreparedResult.init(self.allocator, r.value) else null;
        errdefer if (prepared_result) |value| value.deinit(self.allocator);
        try job.events.ensureUnusedCapacity(self.allocator, if (prepared_result == null) 1 else 2);
        if (summary != null and to_hat != null) {
            job.rev += 1;
            job.ack_rev = job.rev;
            if (payload) |p| {
                if (getInt(p, "iteration")) |iter| {
                    if (std.math.cast(u32, iter)) |it| job.iterations = it;
                }
            }
            job.gate_retry_index = 0;
            self.setJobStateLocked(job, .queued, timestamp);
        }
        job.updated_at_ms = timestamp;
        job.events.appendAssumeCapacity(.{
            .kind = .status,
            .timestamp_ms = timestamp,
            .rev = job.rev,
            .text = text,
            .journal_offset = offset,
        });
        if (prepared_result) |value| self.applyPreparedResult(job, value, timestamp);
    }

    fn replayLegacySoftBudgetLocked(self: *Store, obj: std.json.ObjectMap, offset: u64) !void {
        const job = try self.findPersistedJobLocked(obj);
        const timestamp = getInt(obj, "timestamp_ms") orelse return error.CorruptDelegationStore;
        if (getInt(obj, "rev") != std.math.cast(i64, job.rev)) return error.CorruptDelegationStore;
        const text = try self.allocator.dupe(u8, "Soft budget reached");
        errdefer self.allocator.free(text);
        try job.events.ensureUnusedCapacity(self.allocator, 1);
        job.updated_at_ms = timestamp;
        job.events.appendAssumeCapacity(.{
            .kind = .status,
            .timestamp_ms = timestamp,
            .rev = job.rev,
            .text = text,
            .journal_offset = offset,
        });
    }

    fn replayWorkflowEventLocked(self: *Store, obj: std.json.ObjectMap, tag: std.meta.Tag(WorkflowEvent), offset: u64) !void {
        const job = try self.findPersistedJobLocked(obj);
        const timestamp = getInt(obj, "timestamp_ms") orelse return error.CorruptDelegationStore;
        if (getInt(obj, "rev") != std.math.cast(i64, job.rev)) return error.CorruptDelegationStore;
        if (tag == .wake_disposition) {
            if (obj.get("payload")) |val| {
                if (val == .object) {
                    const action_str = getString(val.object, "action") orelse "";
                    if (std.mem.eql(u8, action_str, "ladder_cancelled")) {
                        const reason = getString(val.object, "reason") orelse "Legacy soak ladder cancelled";
                        const ladder_alert = getBool(val.object, "ladder_alert") orelse false;
                        if (ladder_alert) {
                            const clean = try sanitizePublicText(self.allocator, reason);
                            errdefer self.allocator.free(clean);
                            const blocker_copy = try self.allocator.dupe(u8, clean);
                            errdefer self.allocator.free(blocker_copy);
                            try job.events.ensureUnusedCapacity(self.allocator, 1);
                            self.transitionToSettledFailureNeedsYouLocked(job, blocker_copy, timestamp);
                            job.events.appendAssumeCapacity(.{
                                .kind = .wake_disposition,
                                .timestamp_ms = timestamp,
                                .rev = job.rev,
                                .text = clean,
                                .journal_offset = offset,
                                .workflow = .{ .wake_disposition = .{ .action = .drop, .reason = try self.allocator.dupe(u8, clean) } },
                            });
                            return;
                        }
                        try self.publishWorkflowEventLocked(job, .{ .wake_disposition = .{ .action = .drop, .reason = reason } }, timestamp, false, offset);
                        return;
                    }
                }
            }
        }
        switch (tag) {
            inline else => |kind| {
                const payload = try parseField(@FieldType(WorkflowEvent, @tagName(kind)), self.allocator, obj, "payload");
                defer payload.deinit();
                if ((kind == .wake_fired or kind == .wake_snoozed or kind == .wake_overdue) and job.workflow.wake == null)
                    return error.CorruptDelegationStore;
                if (kind == .wake_disposition) {
                    if ((payload.value.action == .skip_overlap or payload.value.action == .skip_missed) and job.workflow.wake == null)
                        return error.CorruptDelegationStore;
                }
                try self.publishWorkflowEventLocked(job, @unionInit(WorkflowEvent, @tagName(kind), payload.value), timestamp, false, offset);
            },
        }
    }

    fn replayBoundaryRecordLocked(self: *Store, obj: std.json.ObjectMap, rec_kind: []const u8) !void {
        const job = try self.findPersistedJobLocked(obj);
        const generation = std.math.cast(u64, getInt(obj, "generation") orelse return error.CorruptDelegationStore) orelse return error.CorruptDelegationStore;
        const parsed_runtime = try parseField(?isolation.Boundary.Runtime, self.allocator, obj, "runtime");
        defer parsed_runtime.deinit();
        if (std.mem.eql(u8, rec_kind, "boundary_prepare_intent")) {
            if (!canPrepareBoundary(job) or job.boundary.kind == .shared or job.boundary.kind == .readonly or
                (job.boundary.status != .unprepared and job.boundary.status != .released) or
                generation == 0 or generation - 1 != job.boundary.generation or parsed_runtime.value != null) return error.CorruptDelegationStore;
            job.boundary.generation = generation;
            job.boundary.status = .preparing;
        } else if (std.mem.eql(u8, rec_kind, "boundary_prepared")) {
            const runtime = parsed_runtime.value orelse return error.CorruptDelegationStore;
            if (generation != job.boundary.generation or job.boundary.status != .preparing or
                !runtime.handle.validFor(job.boundary.kind)) return error.CorruptDelegationStore;
            job.boundary.runtime = try runtime.clone(self.allocator);
            job.boundary.status = .prepared;
        } else if (std.mem.eql(u8, rec_kind, "boundary_released")) {
            if (generation != job.boundary.generation or job.boundary.status != .prepared or
                !job.canReleaseBoundary() or parsed_runtime.value != null) return error.CorruptDelegationStore;
            self.publishBoundaryRelease(job);
        } else return error.CorruptDelegationStore;
    }

    fn replayJobStateLocked(self: *Store, obj: std.json.ObjectMap) !void {
        const j = try self.findPersistedJobLocked(obj);
        if (getString(obj, "state")) |s| {
            self.setJobStateLocked(j, std.meta.stringToEnum(JobState, s) orelse return error.CorruptDelegationStore, getInt(obj, "updated_at_ms") orelse j.updated_at_ms);
        }
        if (getInt(obj, "rev")) |v| j.rev = @intCast(v);
        if (getInt(obj, "ack_rev")) |v| j.ack_rev = @intCast(v);
        if (getInt(obj, "turns")) |v| j.turns = @intCast(v);
        if (getInt(obj, "runtime_ms")) |v| j.runtime_ms = v;
        if (obj.contains("active_since_ms")) j.active_since_ms = getInt(obj, "active_since_ms");
        if (getInt(obj, "updated_at_ms")) |v| j.updated_at_ms = v;
        j.started_at_ms = getInt(obj, "started_at_ms");
        if (getInt(obj, "last_contact_ms")) |v| j.last_contact_ms = v;
        j.finished_at_ms = getInt(obj, "finished_at_ms");
        j.seen_at_ms = getInt(obj, "seen_at_ms");
        j.handled_at_ms = getInt(obj, "handled_at_ms");
        if (getBool(obj, "announced")) |v| j.announced = v;
        if (getBool(obj, "authorized")) |v| j.authorized = v;
        if (getString(obj, "waiting_reason")) |v| try replaceOwned(self.allocator, &j.waiting_reason, v);
        if (getString(obj, "blocker_text")) |v| try replaceOwned(self.allocator, &j.blocker_text, v);
        if (obj.contains("question_choices")) {
            const choices = try parseOptionalChoices(self.allocator, obj, "question_choices");
            freeOwnedStrings(self.allocator, j.question_choices);
            j.question_choices = choices;
        }
        if (j.state != .needs_you) {
            clearOwnedStrings(self.allocator, &j.question_choices);
        }
        if (getString(obj, "last_progress")) |v| try replaceOwned(self.allocator, &j.last_progress, v);
        if (getString(obj, "outcome")) |v| try replaceOwned(self.allocator, &j.outcome, v);
        if (getString(obj, "last_steer_text")) |v| try replaceOwned(self.allocator, &j.last_steer_text, v);
    }
};

fn parseField(comptime T: type, allocator: Allocator, obj: std.json.ObjectMap, key: []const u8) !std.json.Parsed(T) {
    const value = obj.get(key) orelse return error.CorruptDelegationStore;
    return std.json.parseFromValue(T, allocator, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.CorruptDelegationStore,
    };
}

fn parseOptionalChoices(allocator: Allocator, obj: std.json.ObjectMap, key: []const u8) error{ OutOfMemory, CorruptDelegationStore }![][]u8 {
    const val = obj.get(key) orelse return &.{};
    if (val == .null) return &.{};
    if (val != .array or val.array.items.len > max_question_choices) return error.CorruptDelegationStore;
    if (val.array.items.len == 0) return &.{};
    const out = try allocator.alloc([]u8, val.array.items.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |item| allocator.free(item);
        allocator.free(out);
    }
    for (val.array.items, out) |item, *dst| {
        if (item != .string) return error.CorruptDelegationStore;
        dst.* = sanitizeQuestionChoice(allocator, item.string) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidQuestionChoices => return error.CorruptDelegationStore,
        };
        copied += 1;
    }
    return out;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return if (val == .integer) val.integer else null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const val = obj.get(key) orelse return null;
    return if (val == .bool) val.bool else null;
}

test "store persists jobs, truncates interrupted final record, reconciles Friday-to-Monday states, and preserves seen vs needs_you" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        store.now_ms_override = 1_700_000_000_000;

        const completed_ref = try store.createJob(.{
            .title = "Audit build cache",
            .goal = "Audit build cache hit rate",
            .recipient_kind = .user,
        });
        defer completed_ref.deinit(allocator);
        const claimed1 = (try store.claimNextQueued()).?;
        defer claimed1.deinit(allocator);
        try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(claimed1.id, claimed1.rev, .{ .finish = "Hit rate is 91%." }));

        const approval_ref = try store.createJob(.{
            .title = "Diagnose cold starts",
            .goal = "Diagnose Linux cold starts",
            .recipient_kind = .main_thread,
        });
        defer approval_ref.deinit(allocator);
        const claimed2 = (try store.claimNextQueued()).?;
        defer claimed2.deinit(allocator);
        try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(claimed2.id, claimed2.rev, .{ .question = "Apply cache preload fix? Approval required." }));
        try std.testing.expect(try store.markSeen(approval_ref.id));

        const stale_ref = try store.createJob(.{
            .title = "Index telemetry archive",
            .goal = "Scan archive",
        });
        defer stale_ref.deinit(allocator);
        const claimed3 = (try store.claimNextQueued()).?;
        defer claimed3.deinit(allocator);
        try std.testing.expect(try store.heartbeat(stale_ref.id, "Scanned the first shard."));

        const raw_file = try tmp.dir.openFile(io, store_file_name, .{ .mode = .read_write });
        defer raw_file.close(io);
        const end = try raw_file.length(io);
        try raw_file.writePositionalAll(io, "{\"crc32\":123,\"data\":{\"record\":\"partial_cut", end);
    }

    var reopened = try Store.open(allocator, io, tmp.dir);
    defer reopened.deinit();

    const snap = try reopened.summarySnapshot();
    defer snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), snap.counts.needs_you);
    try std.testing.expectEqual(@as(usize, 1), snap.counts.ready);
    try std.testing.expectEqual(@as(usize, 1), snap.counts.contact_lost);
    try std.testing.expectEqual(@as(usize, 0), snap.counts.running);
    const interrupted = (try reopened.snapshotTranscript("dlg_3")).?;
    defer interrupted.deinit(allocator);
    try std.testing.expectEqual(.contact_lost, interrupted.state);
    try std.testing.expectEqualStrings("Scanned the first shard.", interrupted.last_progress);
    try std.testing.expect((try reopened.claimNextQueued()) == null);

    try std.testing.expectEqual(JobState.needs_you, snap.requests[0].effective_state);
    try std.testing.expect(snap.requests[0].seen);

    const digest = try reopened.buildReturnDigest();
    defer digest.deinit(allocator);
    try std.testing.expect(digest.text != null);
    try std.testing.expect(std.mem.indexOf(u8, digest.text.?, "Since you left: 1 need you") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest.text.?, "ready") == null);
    try std.testing.expect(std.mem.indexOf(u8, digest.text.?, "contact lost") == null);

    const answer_receipt = try reopened.answer(snap.requests[0].id, "Approved");
    defer answer_receipt.deinit(allocator);
    const no_needs_digest = try reopened.buildReturnDigest();
    defer no_needs_digest.deinit(allocator);
    try std.testing.expect(no_needs_digest.text == null);
}

test "store delivers sibling evidence directly to target job without user noise and rolls up 100 children into 1 request" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const diag = try store.createJob(.{
        .id_override = "dlg_7k2",
        .title = "Diagnose cold starts",
        .goal = "Diagnose cold starts",
    });
    defer diag.deinit(allocator);
    const claimed_diag = (try store.claimNextQueued()).?;
    defer claimed_diag.deinit(allocator);

    const traces = try store.createJob(.{
        .title = "Find Linux traces",
        .goal = "Collect Linux cold-start traces",
        .recipient_kind = .delegation,
        .recipient_job_id = diag.id,
        .next_action = "Use the traces as evidence in the diagnosis.",
    });
    defer traces.deinit(allocator);
    const claimed_traces = (try store.claimNextQueued()).?;
    defer claimed_traces.deinit(allocator);

    try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(claimed_traces.id, claimed_traces.rev, .{ .finish = "cache_init=860ms" }));

    const follow_ons = try store.takePendingMainFollowOns();
    defer {
        for (follow_ons) |f| f.deinit(allocator);
        allocator.free(follow_ons);
    }
    try std.testing.expectEqual(@as(usize, 0), follow_ons.len);

    const diag_tr = (try store.snapshotTranscript(diag.id)).?;
    defer diag_tr.deinit(allocator);
    var saw_delivered = false;
    for (diag_tr.events) |ev| {
        if (ev.kind == .child_delivered and std.mem.indexOf(u8, ev.text, "cache_init=860ms") != null) {
            saw_delivered = true;
        }
    }
    try std.testing.expect(saw_delivered);

    const pkg = try store.createJob(.{
        .title = "Package checks",
        .goal = "Check 100 packages",
    });
    defer pkg.deinit(allocator);
    const claimed_pkg = (try store.claimNextQueued()).?;
    defer claimed_pkg.deinit(allocator);

    var specs: [100]ChildSpec = undefined;
    var goal_bufs: [100][24]u8 = undefined;
    for (0..100) |i| {
        const g = try std.fmt.bufPrint(&goal_bufs[i], "Check package {d}", .{i + 1});
        specs[i] = .{ .goal = g };
    }
    try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(claimed_pkg.id, claimed_pkg.rev, .{ .split = &specs }));

    for (0..100) |_| {
        const child = (try store.claimNextQueued()).?;
        defer child.deinit(allocator);
        try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(child.id, child.rev, .{ .finish = "ok" }));
    }

    const after_fanout = try store.summarySnapshot();
    defer after_fanout.deinit(allocator);
    var found_pkg = false;
    for (after_fanout.requests) |req| {
        if (std.mem.eql(u8, req.id, pkg.id)) {
            found_pkg = true;
            try std.testing.expectEqual(@as(usize, 100), req.children_total);
            try std.testing.expectEqual(@as(usize, 100), req.children_done);
            try std.testing.expectEqual(JobState.queued, req.effective_state);
        }
    }
    try std.testing.expect(found_pkg);
    try std.testing.expectEqual(@as(usize, 3), after_fanout.requests.len);
}

test "store strips ANSI escapes from public transcripts, invalidates stale pre-steer results, and enforces access revocation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const ref = try store.createJob(.{
        .title = "Investigate startup",
        .goal = "Check \x1b[31mstartup\x1b[0m\x1b]8;;https://evil.example\x07latency\x1b]8;;\x07",
    });
    defer ref.deinit(allocator);

    const tr0 = (try store.snapshotTranscript(ref.id)).?;
    defer tr0.deinit(allocator);
    try std.testing.expect(std.mem.indexOfScalar(u8, tr0.goal, 0x1b) == null);
    try std.testing.expect(std.mem.indexOf(u8, tr0.goal, "startup") != null);

    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    const receipt = try store.steer(ref.id, "Linux only");
    defer receipt.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), receipt.rev);
    try std.testing.expectEqual(@as(u64, 0), receipt.ack_rev);

    const stale_res = try store.applyStepOutcome(claimed.id, claimed.rev, .{ .finish = "pre-steer macOS result" });
    try std.testing.expectEqual(StepApplyResult.stale_requeued, stale_res);

    const reclaimed = (try store.claimNextQueued()).?;
    defer reclaimed.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), reclaimed.rev);

    const tr1 = (try store.snapshotTranscript(ref.id)).?;
    defer tr1.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), tr1.ack_rev);
    try std.testing.expect(std.mem.indexOf(u8, tr1.outcome, "pre-steer") == null);

    try std.testing.expect(try store.revokeAccess(ref.id));
    try std.testing.expect((try store.lookupAuthorized(ref.id)) == null);
    try std.testing.expect((try store.snapshotTranscript(ref.id)) == null);
}

test "store allows steering and resuming a failed job while keeping handled jobs closed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const ref = try store.createJob(.{ .title = "Retryable job", .goal = "Refactor loop" });
    defer ref.deinit(allocator);
    const c = (try store.claimNextQueued()).?;
    defer c.deinit(allocator);
    _ = try store.applyStepOutcome(c.id, c.rev, .{ .failed = "Transient error" });

    const receipt = try store.steer(ref.id, "Continue from existing worktree");
    defer receipt.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), receipt.rev);

    const resumed = (try store.claimNextQueued()).?;
    defer resumed.deinit(allocator);
    try std.testing.expectEqualStrings(ref.id, resumed.id);
    _ = try store.applyStepOutcome(resumed.id, resumed.rev, .{ .finish = "Done!" });

    try std.testing.expect(try store.markHandled(ref.id));
    try std.testing.expectError(error.JobClosed, store.steer(ref.id, "Too late"));
}

test "scheduler lock prevents second Store instance from clobbering running jobs and transfers on close" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var owner = try Store.open(allocator, io, tmp.dir);
    try std.testing.expect(owner.is_scheduler_owner);
    const ref = try owner.createJob(.{ .title = "Active task", .goal = "Stay running", .cwd = "/repos/app/nested", .repo_root = "/repos/app" });
    defer ref.deinit(allocator);
    const claimed = (try owner.claimNextQueued()).?;
    defer claimed.deinit(allocator);

    {
        var observer = try Store.open(allocator, io, tmp.dir);
        defer observer.deinit();
        try std.testing.expect(!observer.is_scheduler_owner);
        const snap = (try observer.snapshotTranscript(ref.id)).?;
        defer snap.deinit(allocator);
        try std.testing.expectEqual(JobState.running, snap.state);
        try std.testing.expectError(error.AssistantReadOnly, observer.createJob(.{ .goal = "Do not queue" }));
        try std.testing.expect(!(try observer.refreshObserver()));
        try std.testing.expect(try owner.heartbeat(ref.id, "Update from scheduler"));
        try std.testing.expect(try observer.refreshObserver());
        const updated = (try observer.snapshotTranscript(ref.id)).?;
        defer updated.deinit(allocator);
        try std.testing.expectEqualStrings("Update from scheduler", updated.last_progress);
        var projection = try observer.workProjection();
        defer projection.deinit();
        const entry = projection.find(ref.id).?;
        try std.testing.expectEqualStrings("/repos/app", entry.target_root);
        try std.testing.expect(!entry.actions.steer);
        try std.testing.expectError(error.AssistantReadOnly, observer.steerAtRevision(ref.id, entry.guard, "Do not steer"));
        try std.testing.expectError(error.AssistantReadOnly, observer.answerDecision(ref.id, entry.guard, "Do not answer"));
        observer.closeCleanly();
    }

    owner.closeCleanly();
    owner.deinit();

    var next_owner = try Store.open(allocator, io, tmp.dir);
    defer next_owner.deinit();
    try std.testing.expect(next_owner.is_scheduler_owner);
    const after = (try next_owner.snapshotTranscript(ref.id)).?;
    defer after.deinit(allocator);
    try std.testing.expectEqual(JobState.paused, after.state);
}

test "heartbeat persists lightweight delta records and ticker strips inline markdown" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        store.now_ms_override = 1000;
        const ref = try store.createJob(.{ .title = "Verify patch", .goal = "Check diff" });
        defer ref.deinit(allocator);
        const claimed = (try store.claimNextQueued()).?;
        defer claimed.deinit(allocator);
        store.now_ms_override = 2500;
        try std.testing.expect(try store.heartbeat(ref.id, "## **Ready** running `zig build test`"));

        const snap = try store.summarySnapshot();
        defer snap.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), snap.ticker_items.len);
        try std.testing.expect(std.mem.indexOf(u8, snap.ticker_items[0], "**") == null);
        try std.testing.expect(std.mem.indexOf(u8, snap.ticker_items[0], "`") == null);
        try std.testing.expect(std.mem.indexOf(u8, snap.ticker_items[0], "Ready running zig build test") != null);
    }

    const log_bytes = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
    defer allocator.free(log_bytes);
    try std.testing.expect(std.mem.indexOf(u8, log_bytes, "\"record\":\"job_heartbeat\"") != null);

    var reloaded = try Store.open(allocator, io, tmp.dir);
    defer reloaded.deinit();
    const tr = (try reloaded.snapshotTranscript("dlg_1")).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 2500), tr.last_contact_ms);
    try std.testing.expectEqualStrings("## **Ready** running `zig build test`", tr.last_progress);
}

test "model reply records persist stop reason and usage and replay as contact without touching progress" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        store.now_ms_override = 1000;
        const ref = try store.createJob(.{ .title = "Compare post", .goal = "Write a report" });
        defer ref.deinit(allocator);
        const claimed = (try store.claimNextQueued()).?;
        defer claimed.deinit(allocator);
        try std.testing.expect(try store.heartbeat(ref.id, "Thinking…"));
        store.now_ms_override = 99_000;
        try std.testing.expect(try store.recordModelReply(ref.id, .{
            .model = "us.anthropic.claude-fable-5-2",
            .stop_reason = "max_tokens",
            .prompt_tokens = 150000,
            .completion_tokens = 8192,
            .reasoning_tokens = null,
            .text_bytes = 0,
            .reasoning_bytes = 0,
            .tool_calls = 0,
            .duration_ms = 98_375,
        }));
    }

    const log_bytes = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
    defer allocator.free(log_bytes);
    try std.testing.expect(std.mem.indexOf(u8, log_bytes, "\"record\":\"job_heartbeat\",\"id\":\"dlg_1\",\"timestamp_ms\":99000,\"rev\":0,\"reply\":{\"model\":\"us.anthropic.claude-fable-5-2\",\"stop_reason\":\"max_tokens\",\"prompt_tokens\":150000,\"completion_tokens\":8192,") != null);

    var reloaded = try Store.open(allocator, io, tmp.dir);
    defer reloaded.deinit();
    const tr = (try reloaded.snapshotTranscript("dlg_1")).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 99_000), tr.last_contact_ms);
    try std.testing.expectEqualStrings("Thinking…", tr.last_progress);
}

test "stale-contact watchdog marks hung running jobs contact_lost and failed main-thread jobs produce handoffs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    store.now_ms_override = 1000;
    const hung = try store.createJob(.{ .title = "Hung task", .goal = "Wait forever" });
    defer hung.deinit(allocator);
    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);

    store.now_ms_override = 700_000;
    const stale = try store.markStaleRunningJobs(600_000);
    defer {
        for (stale) |id| allocator.free(id);
        allocator.free(stale);
    }
    try std.testing.expectEqual(@as(usize, 1), stale.len);
    try std.testing.expectEqualStrings(hung.id, stale[0]);
    const tr1 = (try store.snapshotTranscript(hung.id)).?;
    defer tr1.deinit(allocator);
    try std.testing.expectEqual(JobState.contact_lost, tr1.state);
    try std.testing.expectEqual(StepApplyResult.discarded, try store.applyStepOutcome(c1.id, c1.rev, .{ .failed = "Late timeout" }));
    const still_lost = (try store.snapshotTranscript(hung.id)).?;
    defer still_lost.deinit(allocator);
    try std.testing.expectEqual(JobState.contact_lost, still_lost.state);
    try std.testing.expectEqualStrings("", still_lost.outcome);

    const resumed = try store.steer(hung.id, "Resume after reviewing worktree changes.");
    defer resumed.deinit(allocator);
    const fresh = (try store.claimNextQueued()).?;
    defer fresh.deinit(allocator);
    try std.testing.expectEqual(StepApplyResult.discarded, try store.applyStepOutcome(c1.id, c1.rev, .{ .finish = "Old worker" }));
    const still_running = (try store.snapshotTranscript(hung.id)).?;
    defer still_running.deinit(allocator);
    try std.testing.expectEqual(JobState.running, still_running.state);

    const doomed = try store.createJob(.{ .title = "Failing task", .goal = "Hit provider error" });
    defer doomed.deinit(allocator);
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);
    _ = try store.applyStepOutcome(c2.id, c2.rev, .{ .failed = "Provider error: Unavailable" });

    const pending = try store.pendingReadyHandoffs();
    defer {
        for (pending) |ev| ev.deinit(allocator);
        allocator.free(pending);
    }
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expectEqualStrings(doomed.id, pending[0].id);

    const handoff = (try store.claimReadyHandoff(allocator, pending[0])).?;
    defer allocator.free(handoff.evidence);
    defer allocator.free(handoff.title);
    try std.testing.expectEqualStrings("Failing task", handoff.title);
    const evidence = handoff.evidence;
    try std.testing.expect(std.mem.indexOf(u8, evidence, "\"kind\":\"delegation_failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, evidence, "delegate.steer") != null);
}

test "reopen recovers the unreported main-thread workflow claim but not a reported result or a scheduled main claim" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var store = try Store.openWithClock(allocator, io, tmp.dir, 1000);
        defer store.deinit();
        const cases = [_]WorkflowSpec{
            .{ .attention = .interrupting, .handoff_packet = .{ .goal = "Packet" } },
            .{ .wake = .{ .trigger = .{ .run_after_ms = 1000 } }, .report_to_main = true },
            .{ .wake = .{ .target = .main, .trigger = .{ .run_after_ms = 1000 } } },
        };
        for (cases) |workflow| {
            const job = try store.createJob(.{ .goal = "Check", .workflow = workflow });
            job.deinit(allocator);
        }
        try std.testing.expect((try store.evaluateWakes()).changed);
        for (0..2) |_| {
            const work = (try store.claimNextQueued()).?;
            defer work.deinit(allocator);
            try std.testing.expectEqual(.applied, try store.applyStepOutcome(work.id, work.rev, .{ .finish = "Done" }));
        }
        const pending = try store.pendingReadyHandoffs();
        defer {
            for (pending) |event| event.deinit(allocator);
            allocator.free(pending);
        }
        try std.testing.expectEqual(@as(usize, 3), pending.len);
        for (pending, 0..) |event, index| {
            try std.testing.expectEqual(index == 2, event.scheduled_wake);
            const claimed = (try store.claimReadyHandoff(allocator, event)).?;
            defer allocator.free(claimed.title);
            defer allocator.free(claimed.evidence);
            defer if (claimed.packet) |packet| packet.deinit(allocator);
            try std.testing.expect((try store.claimReadyHandoff(allocator, event)) == null);
            if (index == 0) {
                try std.testing.expect(try store.finishReadyReport(event, true));
                try std.testing.expect(!try store.finishReadyReport(event, true));
            }
        }
        store.closeCleanly();
    }
    var store = try Store.openWithClock(allocator, io, tmp.dir, 1000);
    defer store.deinit();
    const pending = try store.pendingReadyHandoffs();
    defer {
        for (pending) |event| event.deinit(allocator);
        allocator.free(pending);
    }
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expectEqualStrings("dlg_2", pending[0].id);
    try std.testing.expect(!pending[0].scheduled_wake);
    try std.testing.expect((try store.claimNextQueued()) == null);
    var work = try store.workProjection();
    defer work.deinit();
    try std.testing.expect(work.find("dlg_1").?.reported);
    try std.testing.expectEqual(@as(usize, 0), work.need_you);
}

test "Work answers the blocked child and rejects a replacement question at the same revision" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const parent = try store.createJob(.{ .goal = "Parent", .cwd = "/repo/subdir", .repo_root = "/repo" });
    defer parent.deinit(allocator);
    const child = try store.createJob(.{ .goal = "Child", .parent_id = parent.id, .recipient_kind = .delegation, .recipient_job_id = parent.id, .cwd = "/repo/subdir", .repo_root = "/repo" });
    defer child.deinit(allocator);
    const first = (try store.claimNextQueued()).?;
    defer first.deinit(allocator);
    const second = (try store.claimNextQueued()).?;
    defer second.deinit(allocator);
    _ = try store.applyStepOutcome(child.id, 0, .{ .question = "First choice?" });
    var projection = try store.workProjection();
    defer projection.deinit();
    try std.testing.expectEqual(@as(usize, 1), projection.need_you);
    const item = projection.entries[0];
    try std.testing.expectEqualStrings(child.id, item.id);
    try std.testing.expectEqualStrings("/repo", item.target_root);
    _ = try store.appendEvent(child.id, .question, "Replacement choice?");
    try std.testing.expectError(error.StaleWorkTarget, store.answerDecision(item.id, item.guard, "old draft"));
    var refreshed = try store.workProjection();
    defer refreshed.deinit();
    const receipt = try store.answerDecision(item.id, refreshed.entries[0].guard, "new answer");
    defer receipt.deinit(allocator);
    try std.testing.expectEqualStrings(child.id, receipt.id);
    var after = try store.workProjection();
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 0), after.need_you);
    try std.testing.expectEqual(JobState.running, after.find(parent.id).?.guard.state);
}

test "revision-checked Done preserves questions and parent delivery, unguarded Done returns the latest result" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const parent = try store.createJob(.{ .goal = "Parent" });
    defer parent.deinit(allocator);
    const work = (try store.claimNextQueued()).?;
    defer work.deinit(allocator);
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(parent.id, work.rev, .{ .question = "Continue?" }));
    try std.testing.expectError(error.JobNotReady, store.markHandledAtRevision(parent.id, work.rev));
    const answer = try store.answerAtRevision(parent.id, work.rev, "Yes");
    defer answer.deinit(allocator);
    const resumed = (try store.claimNextQueued()).?;
    defer resumed.deinit(allocator);
    const child = try store.createJob(.{ .goal = "Child", .parent_id = parent.id, .recipient_kind = .delegation, .recipient_job_id = parent.id });
    defer child.deinit(allocator);
    const child_work = (try store.claimNextQueued()).?;
    defer child_work.deinit(allocator);
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(child.id, child_work.rev, .{ .finish = "Child result" }));
    try std.testing.expectError(error.NotUserFacing, store.markHandledAtRevision(child.id, child_work.rev));
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(parent.id, resumed.rev, .{ .finish = "Result" }));
    try std.testing.expectError(error.StaleRevision, store.markHandledAtRevision(parent.id, work.rev));
    try std.testing.expectError(error.ReportRequired, store.markHandledByAgent(parent.id));
    const receipt = try store.markHandledAtRevision("#1", null);
    defer receipt.deinit(allocator);
    try std.testing.expectEqualStrings(parent.id, receipt.id);
    try std.testing.expectEqual(parent.numeric_id, receipt.numeric_id);
    try std.testing.expectEqual(answer.rev, receipt.rev);
}

test "Work acknowledges a review, restores it once, and replays expired handles" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.open(allocator, io, tmp.dir);
    defer store.deinit();
    const job = try store.createJob(.{ .goal = "Review", .recipient_kind = .user });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(job.id, claimed.rev, .{ .finish = "Recorded result" });
    var before = try store.workProjection();
    defer before.deinit();
    const original = before.find(job.id).?;
    const handle = try store.handleAtRevision(job.id, original.guard, 100);
    defer handle.deinit(allocator);
    var handled = try store.workProjection();
    defer handled.deinit();
    try std.testing.expect(handled.find(job.id).?.recent);
    try store.undoHandle(handle, 8099);
    try std.testing.expectError(error.StaleWorkTarget, store.undoHandle(handle, 8099));
    var restored = try store.workProjection();
    defer restored.deinit();
    try std.testing.expectEqual(WorkObligation.review, restored.find(job.id).?.obligation.?);
    const again = try store.handleAtRevision(job.id, restored.find(job.id).?.guard, 10000);
    defer again.deinit(allocator);
    try std.testing.expectError(error.UndoExpired, store.undoHandle(again, 18000));
    store.closeCleanly();
    var replay = try Store.open(allocator, io, tmp.dir);
    defer replay.deinit();
    var history = try replay.workProjection();
    defer history.deinit();
    try std.testing.expectEqual(JobState.handled, history.find(job.id).?.guard.state);
    try std.testing.expectEqualStrings("Recorded result", history.find(job.id).?.context);
}

test "failed journal writes publish neither a handle nor an answer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.open(allocator, io, tmp.dir);
    defer store.deinit();
    const review = try store.createJob(.{ .goal = "Review", .recipient_kind = .user });
    defer review.deinit(allocator);
    const question = try store.createJob(.{ .goal = "Question" });
    defer question.deinit(allocator);
    for (0..2) |_| {
        const claimed = (try store.claimNextQueued()).?;
        defer claimed.deinit(allocator);
    }
    _ = try store.applyStepOutcome(review.id, 0, .{ .finish = "Review this." });
    _ = try store.applyStepOutcome(question.id, 0, .{ .question = "Proceed?" });
    var before = try store.workProjection();
    defer before.deinit();
    store.journal_write_failed = true;
    try std.testing.expectError(error.JournalUnavailable, store.handleAtRevision(review.id, before.find(review.id).?.guard, 1000));
    try std.testing.expectError(error.JournalUnavailable, store.answerDecision(question.id, before.find(question.id).?.guard, "yes"));
    try std.testing.expect((try store.claimNextQueued()) == null);
    var after = try store.workProjection();
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 2), after.need_you);
    const transcript = (try store.snapshotTranscript(question.id)).?;
    defer transcript.deinit(allocator);
    for (transcript.events) |event| try std.testing.expect(event.kind != .answer);
}

const test_base_commit = "0123456789012345678901234567890123456789";
const test_worktree_path = "/assistant/worktrees/dlg_1";
const test_worktree_branch = "simplex/dlg_1";

test "replay preserves target and result evidence independently of the released runtime" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        const job = try store.createJob(.{
            .goal = "Export results",
            .target = .{ .repo = "/repos/app", .subdir = "api", .baseCommit = test_base_commit },
            .boundary = .{ .kind = .remote, .profile = "team-dev" },
        });
        defer job.deinit(allocator);
        const work = (try store.claimNextQueued()).?;
        defer work.deinit(allocator);
        try std.testing.expectEqualStrings("/repos/app/api", work.cwd.?);
        const generation = try store.beginBoundaryPrepare(job.id, work.rev);
        try std.testing.expectEqual(@as(u64, 1), generation);
        try std.testing.expectEqual(.discarded, try store.applyStepOutcome(job.id, work.rev, .{ .finish = "Unprepared" }));
        try store.finishBoundaryPrepare(job.id, generation, .{
            .handle = .{ .remote = "worker-1" },
            .capabilities = .{ .exec = true, .reattach = true },
            .enforcement = .enforced,
        });
        try std.testing.expectEqual(.applied, try store.applyStepOutcome(job.id, work.rev, .{ .finish_with_evidence = .{
            .generation = generation,
            .summary = "Export complete",
            .evidence = &.{
                .{ .git_commit = test_base_commit },
                .{ .patch = .{ .baseCommit = test_base_commit, .digest = "sha256-a1b2" } },
                .{ .artifact = "build-log" },
            },
        } }));
        try store.releaseBoundary(job.id, generation);
        store.closeCleanly();
    }

    const log = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
    defer allocator.free(log);
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    while (lines.next()) |line| try std.testing.expect(std.mem.indexOf(u8, line, "\"schema\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"repo_root\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"worktree_path\"") == null);

    var replay = try Store.open(allocator, io, tmp.dir);
    defer replay.deinit();
    const transcript = (try replay.snapshotTranscript("dlg_1")).?;
    defer transcript.deinit(allocator);
    try std.testing.expectEqual(.ready, transcript.state);
    try std.testing.expectEqualStrings("/repos/app", transcript.target.?.repo);
    try std.testing.expectEqualStrings("api", transcript.target.?.subdir);
    try std.testing.expectEqualStrings(test_base_commit, transcript.target.?.baseCommit.?);
    try std.testing.expectEqual(.remote, transcript.boundary.kind);
    try std.testing.expectEqualStrings("team-dev", transcript.boundary.profile.?);
    try std.testing.expectEqual(.released, transcript.boundary.status);
    try std.testing.expectEqual(@as(u64, 1), transcript.boundary.generation);
    try std.testing.expect(transcript.boundary.runtime == null);
    const result = transcript.result.?;
    try std.testing.expectEqual(@as(u64, 0), result.rev);
    try std.testing.expectEqual(@as(u64, 1), result.generation);
    try std.testing.expectEqualStrings("Export complete", result.summary);
    try std.testing.expectEqual(@as(usize, 3), result.evidence.len);
    try std.testing.expectEqualStrings(test_base_commit, result.evidence[0].git_commit);
    try std.testing.expectEqualStrings(test_base_commit, result.evidence[1].patch.baseCommit);
    try std.testing.expectEqualStrings("sha256-a1b2", result.evidence[1].patch.digest);
    try std.testing.expectEqualStrings("build-log", result.evidence[2].artifact);
    try std.testing.expectEqual(.outcome, transcript.events[transcript.events.len - 1].kind);
}

test "split children replay the same pinned model and effort as the parent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        const created = try store.createJob(.{
            .goal = "Split the work",
            .model_name = "openai/vendor/pinned",
            .reasoning_effort = .medium,
        });
        defer created.deinit(allocator);
        const parent = (try store.claimNextQueued()).?;
        defer parent.deinit(allocator);
        try std.testing.expectEqualStrings("openai/vendor/pinned", parent.model_name);
        try std.testing.expectEqual(.medium, parent.reasoning_effort);
        try std.testing.expectEqual(.applied, try store.applyStepOutcome(parent.id, parent.rev, .{ .split = &.{
            .{ .title = "One", .goal = "First part" },
            .{ .title = "Two", .goal = "Second part" },
        } }));
        store.closeCleanly();
    }
    var replay = try Store.open(allocator, io, tmp.dir);
    defer replay.deinit();
    for ([_][]const u8{ "dlg_2", "dlg_3" }) |id| {
        const child = (try replay.claimNextQueued()).?;
        defer child.deinit(allocator);
        try std.testing.expectEqualStrings(id, child.id);
        try std.testing.expectEqualStrings("dlg_1", child.parent_id.?);
        try std.testing.expectEqualStrings("openai/vendor/pinned", child.model_name);
        try std.testing.expectEqual(.medium, child.reasoning_effort);
    }
}

test "conditional cancel preserves a decision that opens without a revision change" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.open(allocator, io, tmp.dir);
    defer store.deinit();

    const job = try store.createJob(.{ .goal = "Choose a rollout" });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    const choices: []const []const u8 = &.{ "Canary", "Hold" };
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(claimed.id, claimed.rev, .{
        .question_with_choices = .{ .text = "Which rollout?", .choices = choices },
    }));

    var before = try store.workProjection();
    defer before.deinit();
    const guard = before.find(job.id).?.guard;
    try std.testing.expectEqual(claimed.rev, guard.rev);
    try std.testing.expect(guard.decision_seq > 0);
    const journal_before = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
    defer allocator.free(journal_before);

    try std.testing.expectError(error.NeedsYouProtected, store.cancelJobUpdateWithOptions(job.id, .{
        .unless_needs_you = true,
        .expected_rev = claimed.rev,
    }));
    try std.testing.expectError(error.RevConflict, store.cancelJobUpdateWithOptions(job.id, .{ .expected_rev = claimed.rev + 1 }));

    var after = try store.workProjection();
    defer after.deinit();
    try std.testing.expectEqual(guard, after.find(job.id).?.guard);
    const transcript = (try store.snapshotTranscript(job.id)).?;
    defer transcript.deinit(allocator);
    try std.testing.expectEqual(.needs_you, transcript.state);
    try std.testing.expectEqualStrings("Which rollout?", transcript.blocker_text);
    try std.testing.expectEqual(choices.len, transcript.question_choices.len);
    for (choices, transcript.question_choices) |want, got| try std.testing.expectEqualStrings(want, got);
    const journal_after = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
    defer allocator.free(journal_after);
    try std.testing.expectEqualSlices(u8, journal_before, journal_after);

    const cancelled = try store.cancelJobUpdate(job.id);
    defer allocator.free(cancelled.id);
    try std.testing.expectEqual(.failed, cancelled.state);
}

test "conditional cancel protects overdue wakes and their parent rollup" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.openWithClock(allocator, io, tmp.dir, 10_000);
    defer store.deinit();

    const parent = try store.createJob(.{ .goal = "Parent work" });
    defer parent.deinit(allocator);
    const child = try store.createJob(.{
        .goal = "Follow up later",
        .parent_id = parent.id,
        .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 20_000 }, .missed_policy = .ask } },
    });
    defer child.deinit(allocator);
    store.now_ms_override = 140_000;
    try std.testing.expect(try store.recordWorkflowEvent(child.id, 0, .{ .wake_overdue = .{ .overdue_ms = 120_000 } }));

    const summary = try store.summarySnapshot();
    defer summary.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), summary.requests.len);
    try std.testing.expectEqual(.queued, summary.requests[0].own_state);
    try std.testing.expectEqual(.needs_you, summary.requests[0].effective_state);
    const journal_before = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
    defer allocator.free(journal_before);

    for ([_][]const u8{ parent.id, child.id }) |id| {
        try std.testing.expectError(error.NeedsYouProtected, store.cancelJobUpdateWithOptions(id, .{ .unless_needs_you = true }));
    }
    var projection = try store.workProjection();
    defer projection.deinit();
    try std.testing.expectEqual(.queued, projection.find(parent.id).?.guard.state);
    const wake = projection.find(child.id).?;
    try std.testing.expectEqual(.needs_you, wake.guard.state);
    try std.testing.expectEqual(.overdue_wake, wake.obligation.?);
    try std.testing.expectEqual(@as(?i64, 120_000), wake.overdue_ms);
    const journal_after = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
    defer allocator.free(journal_after);
    try std.testing.expectEqualSlices(u8, journal_before, journal_after);

    const cancelled = try store.cancelJobUpdate(child.id);
    defer allocator.free(cancelled.id);
    try std.testing.expectEqual(.handled, cancelled.state);
}

test "a versionless journal is rejected without translation or truncation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "{\"record\":\"shutdown_clean\",\"timestamp_ms\":0}";
    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        _ = try store.appendChecksummedJsonLocked(original);
    }
    const before = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(4096));
    defer allocator.free(before);
    try std.testing.expectError(error.UnsupportedDelegationSchema, Store.open(allocator, io, tmp.dir));
    const after = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(4096));
    defer allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "torn handle append replays the same durable prepare intent without running work" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var intent_end: u64 = undefined;
    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        const job = try store.createJob(.{ .goal = "Prepare checkout", .isolation = .worktree });
        defer job.deinit(allocator);
        const work = (try store.claimNextQueued()).?;
        defer work.deinit(allocator);
        try std.testing.expectError(error.StaleBoundaryGeneration, store.setJobWorktree(job.id, 1, test_worktree_path, test_worktree_branch));
        const generation = try store.beginBoundaryPrepare(job.id, work.rev);
        intent_end = try store.file.?.length(io);
        try store.setJobWorktree(job.id, generation, test_worktree_path, test_worktree_branch);
        try store.file.?.setLength(io, (try store.file.?.length(io)) - 1);
    }

    var replay = try Store.open(allocator, io, tmp.dir);
    defer replay.deinit();
    const transcript = (try replay.snapshotTranscript("dlg_1")).?;
    defer transcript.deinit(allocator);
    try std.testing.expectEqual(.contact_lost, transcript.state);
    try std.testing.expectEqual(.preparing, transcript.boundary.status);
    try std.testing.expectEqual(@as(u64, 1), transcript.boundary.generation);
    try std.testing.expect(transcript.boundary.runtime == null);
    try std.testing.expect((try replay.claimNextQueued()) == null);
    const log = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
    defer allocator.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log[0..@intCast(intent_end)], "boundary_prepare_intent") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "boundary_prepared") == null);

    const receipt = try replay.steer("dlg_1", "Reconcile the interrupted prepare");
    defer receipt.deinit(allocator);
    const resumed = (try replay.claimNextQueued()).?;
    defer resumed.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), try replay.beginBoundaryPrepare(resumed.id, resumed.rev));
}

test "reusing a prepared generation after restart does not authorize pre-steer evidence" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        const job = try store.createJob(.{ .goal = "Prepare checkout", .isolation = .worktree });
        defer job.deinit(allocator);
        const work = (try store.claimNextQueued()).?;
        defer work.deinit(allocator);
        try std.testing.expectEqual(@as(u64, 1), try store.beginBoundaryPrepare(job.id, work.rev));
        try store.setJobWorktree(job.id, 1, test_worktree_path, test_worktree_branch);
        const steer = try store.steer(job.id, "New scope, same checkout");
        defer steer.deinit(allocator);
        try std.testing.expectEqual(.stale_requeued, try store.applyStepOutcome(job.id, work.rev, .{ .finish = "Old scope" }));
    }

    var replay = try Store.open(allocator, io, tmp.dir);
    defer replay.deinit();
    const work = (try replay.claimNextQueued()).?;
    defer work.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), work.rev);
    try std.testing.expectEqual(.prepared, work.boundary.status);
    try std.testing.expectEqualStrings(test_worktree_path, work.worktree_path);
    try std.testing.expectEqualStrings(test_worktree_branch, work.branch_name);
    try std.testing.expectEqual(.checkout_only, work.boundary.enforcement());
    try std.testing.expectEqual(@as(u64, 1), try replay.beginBoundaryPrepare(work.id, work.rev));
    const stale: StepOutcome = .{ .finish_with_evidence = .{
        .generation = 1,
        .summary = "Obsolete result",
        .evidence = &.{.{ .artifact = "stale-log" }},
    } };
    try std.testing.expectEqual(.discarded, try replay.applyStepOutcome(work.id, 0, stale));
    var current = stale;
    current.finish_with_evidence.generation = 0;
    try std.testing.expectEqual(.discarded, try replay.applyStepOutcome(work.id, work.rev, current));
    current.finish_with_evidence.generation = 1;
    current.finish_with_evidence.summary = "Current result";
    current.finish_with_evidence.evidence = &.{.{ .artifact = "fresh-log" }};
    try std.testing.expectEqual(.applied, try replay.applyStepOutcome(work.id, work.rev, current));
    const transcript = (try replay.snapshotTranscript(work.id)).?;
    defer transcript.deinit(allocator);
    try std.testing.expectEqualStrings("Current result", transcript.outcome);
    try std.testing.expectEqualStrings("fresh-log", transcript.result.?.evidence[0].artifact);
}

test "a failed isolation journal append does not publish an intent, handle, or result" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.open(allocator, io, tmp.dir);
    defer store.deinit();
    const job = try store.createJob(.{ .goal = "Prepare checkout", .isolation = .worktree });
    defer job.deinit(allocator);
    const work = (try store.claimNextQueued()).?;
    defer work.deinit(allocator);

    store.journal_write_failed = true;
    try std.testing.expectError(error.JournalUnavailable, store.beginBoundaryPrepare(job.id, work.rev));
    const before_intent = (try store.snapshotTranscript(job.id)).?;
    defer before_intent.deinit(allocator);
    try std.testing.expectEqual(.unprepared, before_intent.boundary.status);
    try std.testing.expectEqual(@as(u64, 0), before_intent.boundary.generation);

    store.journal_write_failed = false;
    const generation = try store.beginBoundaryPrepare(job.id, work.rev);
    store.journal_write_failed = true;
    try std.testing.expectError(error.JournalUnavailable, store.setJobWorktree(job.id, generation, test_worktree_path, test_worktree_branch));
    const before_handle = (try store.snapshotTranscript(job.id)).?;
    defer before_handle.deinit(allocator);
    try std.testing.expectEqual(.preparing, before_handle.boundary.status);
    try std.testing.expect(before_handle.boundary.runtime == null);

    store.journal_write_failed = false;
    try store.setJobWorktree(job.id, generation, test_worktree_path, test_worktree_branch);
    store.journal_write_failed = true;
    try std.testing.expectError(error.JournalUnavailable, store.applyStepOutcome(job.id, work.rev, .{ .finish = "Not durable" }));
    const before_result = (try store.snapshotTranscript(job.id)).?;
    defer before_result.deinit(allocator);
    try std.testing.expectEqual(.running, before_result.state);
    try std.testing.expect(before_result.result == null);
}

const v2_created =
    \\{"schema":2,"record":"job_created","id":"dlg_1","numeric_id":1,"title":"Legacy audit","goal":"Audit the cache","recipient_kind":"user","next_action":"Review","location":"local","target":{"repo":"/repos/app","subdir":"api"},"boundary":{"kind":"readonly"},"model_name":"openai/vendor/pinned","reasoning_effort":"medium","created_at_ms":1000}
;
const v2_outcome =
    \\{"schema":2,"record":"job_event","id":"dlg_1","kind":"outcome","timestamp_ms":1010,"rev":0,"text":"Cache is healthy."}
;
const v2_state =
    \\{"schema":2,"record":"job_state","id":"dlg_1","state":"ready","rev":0,"turns":1,"updated_at_ms":1010,"started_at_ms":1000,"last_contact_ms":1010,"finished_at_ms":1010,"outcome":"Cache is healthy."}
;

test "mixed v2 and v3 journals retain legacy fields and owned workflow payloads" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const events: []const WorkflowEvent = &.{
        .{ .wake_probe = .{ .exit_code = 3, .output_hash = "4c0ffee", .changed = true, .blob_path = "probe-log", .next_probe_ms = 19_000, .timed_out = true } },
        .{ .wake_snoozed = .{ .run_after_ms = 25_000 } },
        .{ .wake_overdue = .{ .overdue_ms = 7_000 } },
        .{ .wake_disposition = .{ .action = .run_now, .reason = "user selected run now" } },
        .{ .wake_fired = .{ .reason = "dependency settled", .dependency_id = "dlg_1" } },
        .{ .gate_evaluated = .{ .gate_name = "unit", .exit_code = 1, .duration_ms = 91, .passed = false, .retry_index = 2, .summary = "one assertion failed", .blob_path = "gate-log" } },
    };
    {
        var fixture = try Store.open(allocator, io, tmp.dir);
        defer fixture.deinit();
        for ([_][]const u8{ v2_created, v2_outcome, v2_state }) |line| _ = try fixture.appendChecksummedJsonLocked(line);
    }
    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        store.now_ms_override = 12_000;
        var packet_goal = "Inspect the cache again".*;
        var ref = "notes/cache.md".*;
        const wake = try store.createJob(.{
            .goal = "unused",
            .parent_id = "#1",
            .workflow = .{
                .wake = .{ .target = .main, .missed_policy = .fire_once, .trigger = .{
                    .run_after_ms = 14_000,
                    .fresh_context = true,
                    .barrier = .{ .after = &.{"dlg_1"}, .mode = .any, .on_dependency_failed = .cancel },
                    .watch = .{ .cmd = "status", .interval_ms = 5_000, .timeout_ms = 60_000, .expect_exit = 3 },
                } },
                .handoff_packet = .{ .goal = &packet_goal, .refs = &.{&ref}, .stop_condition = "Record hit rate", .state_file = "cache.json", .origin_session_id = "origin", .origin_event_offset = 117 },
                .gates = &.{.{ .name = "unit", .cmd = "zig build test", .on_fail = "fix the assertion" }},
            },
        });
        defer wake.deinit(allocator);
        @memset(&packet_goal, 'x');
        @memset(&ref, 'x');
        try std.testing.expectEqualStrings("dlg_2", wake.id);
        try std.testing.expectEqual(.scheduled, wake.state);
        for (events, [_]u64{ 0, 0, 1, 2, 2, 3 }) |event, rev| {
            try std.testing.expect(try store.recordWorkflowEvent(wake.id, rev, event));
        }
        try std.testing.expect((try store.claimNextQueued()) == null);
    }
    var replay = try Store.open(allocator, io, tmp.dir);
    defer replay.deinit();
    const legacy = (try replay.snapshotTranscript("dlg_1")).?;
    defer legacy.deinit(allocator);
    try std.testing.expectEqualStrings("/repos/app/api", legacy.cwd.?);
    try std.testing.expectEqualStrings("openai/vendor/pinned", legacy.model_name);
    try std.testing.expectEqualStrings("Cache is healthy.", legacy.outcome);
    try std.testing.expectEqualStrings("Cache is healthy.", legacy.events[1].text);
    try std.testing.expectEqual(.ready, legacy.state);
    try std.testing.expect(legacy.workflow.wake == null and legacy.lineage_root_id == null);
    const wake = (try replay.snapshotTranscript("dlg_2")).?;
    defer wake.deinit(allocator);
    try std.testing.expectEqualStrings("Inspect the cache again", wake.goal);
    try std.testing.expectEqualStrings("dlg_1", wake.parent_id.?);
    try std.testing.expectEqualStrings("dlg_1", wake.lineage_root_id.?);
    try std.testing.expectEqual(1, wake.chain_depth);
    try std.testing.expectEqual(.ready, wake.state);
    try std.testing.expectEqual(.ambient, wake.workflow.attention);
    try std.testing.expectEqual(.advisory, wake.workflow.authority);
    try std.testing.expectEqual(.main, wake.workflow.wake.?.target);
    try std.testing.expectEqual(25_000, wake.workflow.wake.?.trigger.run_after_ms.?);
    try std.testing.expectEqual(.cancel, wake.workflow.wake.?.trigger.barrier.?.on_dependency_failed);
    try std.testing.expectEqual(3, wake.workflow.wake.?.trigger.watch.?.expect_exit.?);
    const packet = wake.workflow.handoff_packet.?;
    try std.testing.expectEqualStrings("notes/cache.md", packet.refs[0]);
    try std.testing.expectEqualStrings("Record hit rate", packet.stop_condition);
    try std.testing.expectEqualStrings("cache.json", packet.state_file.?);
    try std.testing.expectEqualStrings("origin", packet.origin_session_id.?);
    try std.testing.expectEqual(117, packet.origin_event_offset.?);
    try std.testing.expectEqualStrings("fix the assertion", wake.workflow.gates[0].on_fail);
    try std.testing.expectEqual(events.len + 2, wake.events.len);
    try std.testing.expectEqual(.wake_scheduled, wake.events[1].kind);
    for (events, wake.events[2..]) |expected, actual| try std.testing.expectEqualDeep(expected, actual.workflow.?);
    try std.testing.expect((try replay.claimNextQueued()) == null);
    const handoffs = try replay.pendingReadyHandoffs();
    defer allocator.free(handoffs);
    defer for (handoffs) |handoff| handoff.deinit(allocator);
    try std.testing.expectEqual(1, handoffs.len);
    try std.testing.expect(handoffs[0].scheduled_wake);
}

test "a partial wake_scheduled append leaves earlier offsets, order, and IDs intact" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var offsets: [2]u64 = undefined;
    var acknowledged_end: u64 = undefined;
    const options: CreateJobOptions = .{ .goal = "Check at the next interval", .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 15_000 } } } };
    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        store.now_ms_override = 10_000;
        const first = try store.createJob(options);
        defer first.deinit(allocator);
        try std.testing.expect(try store.recordWorkflowEvent(first.id, 0, .{ .wake_probe = .{ .exit_code = 0, .output_hash = "stable", .changed = false, .next_probe_ms = 15_000 } }));
        const snap = (try store.snapshotTranscript(first.id)).?;
        defer snap.deinit(allocator);
        offsets = .{ snap.events[1].journal_offset.?, snap.events[2].journal_offset.? };
        acknowledged_end = try store.file.?.length(io);
        const torn = try store.createJob(.{ .goal = "This append was interrupted", .workflow = options.workflow });
        defer torn.deinit(allocator);
        try store.file.?.setLength(io, acknowledged_end + 95);
    }
    var replay = try Store.openWithClock(allocator, io, tmp.dir, 10_100);
    defer replay.deinit();
    try std.testing.expectEqual(acknowledged_end, try replay.file.?.length(io));
    try std.testing.expect((try replay.snapshotTranscript("dlg_2")) == null);
    const first = (try replay.snapshotTranscript("dlg_1")).?;
    defer first.deinit(allocator);
    try std.testing.expectEqual(.scheduled, first.state);
    try std.testing.expectEqual(3, first.events.len);
    try std.testing.expectEqual(.wake_scheduled, first.events[1].kind);
    try std.testing.expectEqual(.wake_probe, first.events[2].kind);
    try std.testing.expectEqual(@as(u64, 0), offsets[0]);
    try std.testing.expect(offsets[0] < offsets[1] and offsets[1] < acknowledged_end);
    try std.testing.expectEqual(offsets[0], first.events[1].journal_offset.?);
    try std.testing.expectEqual(offsets[1], first.events[2].journal_offset.?);
    replay.now_ms_override = 10_100;
    const next = try replay.createJob(options);
    defer next.deinit(allocator);
    try std.testing.expectEqualStrings("dlg_2", next.id);
    const second = (try replay.snapshotTranscript(next.id)).?;
    defer second.deinit(allocator);
    try std.testing.expectEqual(acknowledged_end, second.events[1].journal_offset.?);
}

test "observer refresh interleaved with a split owner append preserves bytes, visibility, and offsets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var prior_offsets: [2]u64 = undefined;
    var split_event_offset: u64 = undefined;
    var replacement_event_offset: u64 = undefined;
    var expected_final_len: u64 = undefined;

    {
        var owner = try Store.open(allocator, io, tmp.dir);
        defer owner.deinit();
        owner.now_ms_override = 10_000;
        try std.testing.expect(owner.is_scheduler_owner);

        const job = try owner.createJob(.{
            .title = "Split append job",
            .goal = "Track durable offsets",
            .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 20_000 } } },
        });
        defer job.deinit(allocator);
        owner.now_ms_override = 11_000;
        try std.testing.expect(try owner.appendEvent(job.id, .progress, "Committed baseline"));

        var observer = try Store.open(allocator, io, tmp.dir);
        defer observer.deinit();
        try std.testing.expect(!observer.is_scheduler_owner);

        {
            const snap = (try observer.snapshotTranscript(job.id)).?;
            defer snap.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 3), snap.events.len);
            try std.testing.expectEqual(.wake_scheduled, snap.events[1].kind);
            try std.testing.expectEqual(.progress, snap.events[2].kind);
            prior_offsets = .{ snap.events[1].journal_offset.?, snap.events[2].journal_offset.? };
            try std.testing.expectEqual(@as(u64, 0), prior_offsets[0]);
            try std.testing.expect(prior_offsets[1] > prior_offsets[0]);
        }

        const version_before_split = observer.currentVersion();
        split_event_offset = try owner.file.?.length(io);

        const split_frame = try record_codec.encodeLine(allocator, .{
            .schema = schema_version,
            .record = "job_event",
            .id = job.id,
            .kind = @tagName(EventKind.progress),
            .timestamp_ms = @as(i64, 12_000),
            .rev = @as(u64, 0),
            .text = "Completed after split write",
        });
        defer allocator.free(split_frame.line);

        const mid_split = split_frame.line.len / 2;
        const pre_newline = split_frame.line.len - 1;
        try std.testing.expectEqual(@as(u8, '\n'), split_frame.line[pre_newline]);

        try owner.file.?.writePositionalAll(io, split_frame.line[0..mid_split], split_event_offset);
        const bytes_mid_before = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
        defer allocator.free(bytes_mid_before);

        try std.testing.expect(!(try observer.refreshObserver()));
        try std.testing.expectEqual(version_before_split, observer.currentVersion());

        const bytes_mid_after = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
        defer allocator.free(bytes_mid_after);
        try std.testing.expectEqualSlices(u8, bytes_mid_before, bytes_mid_after);

        {
            const snap = (try observer.snapshotTranscript(job.id)).?;
            defer snap.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 3), snap.events.len);
            try std.testing.expectEqualStrings("Committed baseline", snap.events[2].text);
            try std.testing.expectEqual(prior_offsets[0], snap.events[1].journal_offset.?);
            try std.testing.expectEqual(prior_offsets[1], snap.events[2].journal_offset.?);
        }

        try owner.file.?.writePositionalAll(io, split_frame.line[mid_split..pre_newline], split_event_offset + mid_split);
        const bytes_pre_nl_before = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
        defer allocator.free(bytes_pre_nl_before);

        try std.testing.expect(!(try observer.refreshObserver()));
        try std.testing.expectEqual(version_before_split, observer.currentVersion());

        const bytes_pre_nl_after = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
        defer allocator.free(bytes_pre_nl_after);
        try std.testing.expectEqualSlices(u8, bytes_pre_nl_before, bytes_pre_nl_after);

        {
            const snap = (try observer.snapshotTranscript(job.id)).?;
            defer snap.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 3), snap.events.len);
        }

        try owner.file.?.writePositionalAll(io, split_frame.line[pre_newline..], split_event_offset + pre_newline);
        try owner.file.?.sync(io);

        try std.testing.expect(try observer.refreshObserver());
        try std.testing.expect(observer.currentVersion() > version_before_split);

        {
            const snap = (try observer.snapshotTranscript(job.id)).?;
            defer snap.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 4), snap.events.len);
            try std.testing.expectEqual(prior_offsets[0], snap.events[1].journal_offset.?);
            try std.testing.expectEqual(prior_offsets[1], snap.events[2].journal_offset.?);
            try std.testing.expectEqual(split_event_offset, snap.events[3].journal_offset.?);
            try std.testing.expectEqualStrings("Completed after split write", snap.events[3].text);
        }

        replacement_event_offset = try owner.file.?.length(io);
        const replacement_frame = try record_codec.encodeLine(allocator, .{
            .schema = schema_version,
            .record = "job_event",
            .id = job.id,
            .kind = @tagName(EventKind.progress),
            .timestamp_ms = @as(i64, 13_000),
            .rev = @as(u64, 0),
            .text = "Committed after rollback",
        });
        defer allocator.free(replacement_frame.line);

        const aborted_partial = try allocator.alloc(u8, replacement_frame.line.len);
        defer allocator.free(aborted_partial);
        @memset(aborted_partial, 'x');
        try owner.file.?.writePositionalAll(io, aborted_partial, replacement_event_offset);
        try std.testing.expect(!(try observer.refreshObserver()));

        try owner.file.?.setLength(io, replacement_event_offset);
        try owner.file.?.writePositionalAll(io, replacement_frame.line, replacement_event_offset);
        try owner.file.?.sync(io);

        try std.testing.expect(try observer.refreshObserver());
        {
            const snap = (try observer.snapshotTranscript(job.id)).?;
            defer snap.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 5), snap.events.len);
            try std.testing.expectEqual(replacement_event_offset, snap.events[4].journal_offset.?);
            try std.testing.expectEqualStrings("Committed after rollback", snap.events[4].text);
        }

        expected_final_len = try owner.file.?.length(io);
    }

    var reopened = try Store.openWithClock(allocator, io, tmp.dir, 14_000);
    defer reopened.deinit();
    try std.testing.expect(reopened.is_scheduler_owner);
    try std.testing.expectEqual(expected_final_len, try reopened.file.?.length(io));

    const snap = (try reopened.snapshotTranscript("dlg_1")).?;
    defer snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 5), snap.events.len);
    try std.testing.expectEqual(.wake_scheduled, snap.events[1].kind);
    try std.testing.expectEqual(.progress, snap.events[2].kind);
    try std.testing.expectEqual(.progress, snap.events[3].kind);
    try std.testing.expectEqual(.progress, snap.events[4].kind);
    try std.testing.expectEqual(prior_offsets[0], snap.events[1].journal_offset.?);
    try std.testing.expectEqual(prior_offsets[1], snap.events[2].journal_offset.?);
    try std.testing.expectEqual(split_event_offset, snap.events[3].journal_offset.?);
    try std.testing.expectEqual(replacement_event_offset, snap.events[4].journal_offset.?);
    try std.testing.expectEqualStrings("Committed baseline", snap.events[2].text);
    try std.testing.expectEqualStrings("Completed after split write", snap.events[3].text);
    try std.testing.expectEqualStrings("Committed after rollback", snap.events[4].text);
}

test "a tighter child cap survives restart and siblings cannot reset the reschedule allowance" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        store.now_ms_override = 10_000;
        const root = try store.createJob(.{ .goal = "Root", .workflow = .{ .caps = .{
            .max_reschedules = 6,
            .max_iterations = 4,
            .max_runtime_ms = 9_000,
            .expires_at_ms = 20_000,
        } } });
        defer root.deinit(allocator);
        const child = try store.createJob(.{ .goal = "Follow up", .parent_id = root.id, .workflow = .{
            .wake = .{},
            .caps = .{ .max_reschedules = 2, .max_iterations = 50, .max_runtime_ms = 3_000, .expires_at_ms = 30_000 },
        } });
        defer child.deinit(allocator);
        const sibling = try store.createJob(.{ .goal = "Another follow up", .parent_id = root.id, .workflow = .{ .wake = .{} } });
        defer sibling.deinit(allocator);
    }
    {
        var replay = try Store.open(allocator, io, tmp.dir);
        defer replay.deinit();
        replay.now_ms_override = 11_000;
        const child = (try replay.snapshotTranscript("dlg_2")).?;
        defer child.deinit(allocator);
        try std.testing.expectEqualDeep(RunawayCaps{ .max_reschedules = 2, .max_iterations = 4, .max_runtime_ms = 3_000, .expires_at_ms = 20_000 }, child.workflow.caps.?);
        try std.testing.expectEqual(2, replay.lineageBudget("dlg_1").?.reschedules);
        try std.testing.expectError(error.LineageCapReached, replay.createJob(.{ .goal = "Try again", .parent_id = "dlg_2", .workflow = .{ .wake = .{} } }));
        const blocked = (try replay.snapshotTranscript("dlg_2")).?;
        defer blocked.deinit(allocator);
        try std.testing.expectEqual(.needs_you, blocked.state);
        try std.testing.expectEqualStrings("Reschedule limit reached (2/2)", blocked.blocker_text);
        try std.testing.expectEqual(.reschedules, blocked.events[2].workflow.?.wake_disposition.cap.?);
        try std.testing.expect((try replay.snapshotTranscript("dlg_4")) == null);
        var work = try replay.workProjection();
        defer work.deinit();
        try std.testing.expectEqual(1, work.need_you);
        try std.testing.expectEqual(.needs_you, work.find("dlg_2").?.guard.state);
    }
    var reopened = try Store.open(allocator, io, tmp.dir);
    defer reopened.deinit();
    const still_blocked = (try reopened.snapshotTranscript("dlg_2")).?;
    defer still_blocked.deinit(allocator);
    try std.testing.expectEqual(.needs_you, still_blocked.state);
    try std.testing.expectEqualStrings("Reschedule limit reached (2/2)", still_blocked.blocker_text);
}

test "gate retries consume lineage iterations while queued waits do not consume runtime" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    store.now_ms_override = 1_000;
    const root = try store.createJob(.{ .goal = "Build", .workflow = .{ .caps = .{ .max_iterations = 2, .max_runtime_ms = 100 } } });
    defer root.deinit(allocator);
    const first = (try store.claimNextQueued()).?;
    defer first.deinit(allocator);
    store.now_ms_override = 1_025;
    try std.testing.expect(try store.recordWorkflowEvent(first.id, first.rev, .{ .gate_retry = .{ .retry_index = 1 } }));
    store.now_ms_override = 6_000;
    const second = (try store.claimNextQueued()).?;
    defer second.deinit(allocator);
    try std.testing.expectEqual(25, store.lineageBudget(root.id).?.runtime_ms);
    store.now_ms_override = 6_050;
    try std.testing.expect(try store.recordWorkflowEvent(second.id, second.rev, .{ .gate_retry = .{ .retry_index = 2 } }));
    const third = (try store.claimNextQueued()).?;
    defer third.deinit(allocator);
    try std.testing.expectEqual(2, store.lineageBudget(root.id).?.iterations);
    try std.testing.expect(!try store.recordWorkflowEvent(root.id, third.rev, .{ .gate_retry = .{ .retry_index = 3 } }));
    const child = try store.createJob(.{ .goal = "Follow up", .parent_id = root.id });
    defer child.deinit(allocator);
    const child_work = (try store.claimNextQueued()).?;
    defer child_work.deinit(allocator);
    store.now_ms_override = 6_125;
    try std.testing.expectEqual(.discarded, try store.applyStepOutcome(child.id, child_work.rev, .{ .progress = "Over budget" }));
    const stopped = (try store.snapshotTranscript(child.id)).?;
    defer stopped.deinit(allocator);
    try std.testing.expectEqualStrings("Lineage runtime limit reached (150/100 ms)", stopped.blocker_text);
}

test "a scheduled wake at its expiry escalates without starting work" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    store.now_ms_override = 100;
    const wake = try store.createJob(.{ .goal = "Wake", .workflow = .{ .wake = .{}, .caps = .{ .expires_at_ms = 150 } } });
    defer wake.deinit(allocator);
    store.now_ms_override = 150;
    try std.testing.expect(!try store.recordWorkflowEvent(wake.id, 0, .{ .wake_fired = .{ .reason = "timer" } }));
    try std.testing.expect((try store.claimNextQueued()) == null);
    const snap = (try store.snapshotTranscript(wake.id)).?;
    defer snap.deinit(allocator);
    try std.testing.expectEqual(.needs_you, snap.state);
    try std.testing.expectEqual(.expired, snap.events[2].workflow.?.wake_disposition.action);
}

pub fn wakeDuration(ms: i64) WakeDuration {
    return .{ .ms = @max(0, ms) };
}

const WakeDuration = struct {
    ms: i64,

    pub fn format(self: WakeDuration, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const seconds = @divFloor(self.ms, 1000);
        if (seconds >= 86_400) return writer.print("{d}d {d}h", .{ @divFloor(seconds, 86_400), @mod(@divFloor(seconds, 3600), 24) });
        if (seconds >= 3600) return writer.print("{d}h {d}m", .{ @divFloor(seconds, 3600), @mod(@divFloor(seconds, 60), 60) });
        if (seconds >= 60) return writer.print("{d}m {d}s", .{ @divFloor(seconds, 60), @mod(seconds, 60) });
        return writer.print("{d}s", .{seconds});
    }
};

test "startup leaves stale wakes unclaimable until Run now, Snooze, or Drop" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var store = try Store.openWithClock(allocator, io, tmp.dir, 10_000);
        defer store.deinit();
        for ([_]i64{ 20_000, 20_000, 20_000, 80_000, 150_000, 20_000, 20_000 }, 0..) |due, index| {
            const job = try store.createJob(.{ .goal = "Check the build", .parent_id = if (index == 2) "dlg_1" else null, .workflow = .{ .wake = .{
                .trigger = .{ .run_after_ms = due },
                .missed_policy = switch (index) {
                    5 => .fire_once,
                    6 => .drop,
                    else => .ask,
                },
            } } });
            job.deinit(allocator);
        }
    }
    {
        var store = try Store.openWithClock(allocator, io, tmp.dir, 140_000);
        defer store.deinit();
        try std.testing.expect((try store.claimNextQueued()) == null);
        var work = try store.workProjection();
        defer work.deinit();
        for ([_][]const u8{ "dlg_1", "dlg_2", "dlg_3" }) |id| {
            const entry = work.find(id).?;
            try std.testing.expectEqual(.overdue_wake, entry.obligation.?);
            try std.testing.expectEqual(@as(i64, 120_000), entry.overdue_ms.?);
            const snap = (try store.snapshotTranscript(id)).?;
            defer snap.deinit(allocator);
            try std.testing.expectEqualStrings("Overdue by 2m 0s", snap.waiting_reason);
        }
        for ([_][]const u8{ "dlg_4", "dlg_5", "dlg_6" }) |id| {
            try std.testing.expectEqual(.scheduled, work.find(id).?.guard.state);
        }
        try std.testing.expectEqual(.handled, work.find("dlg_7").?.guard.state);
        const digest = try store.buildReturnDigest();
        defer digest.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 3), digest.overdue_wakes);
        try std.testing.expect(std.mem.indexOf(u8, digest.text.?, "Overdue by 2m 0s") != null);
        try std.testing.expect(std.mem.indexOf(u8, digest.text.?, "choose Run now, Snooze, or Drop") != null);
        try std.testing.expect(std.mem.indexOf(u8, digest.text.?, "#3 Check the build") != null);

        try store.controlWake("#1", work.find("dlg_1").?.guard, .run_now);
        try store.controlWake("#2", work.find("dlg_2").?.guard, .{ .snooze = 90_000 });
        try store.controlWake("#3", work.find("dlg_3").?.guard, .drop);
        try std.testing.expectError(error.StaleWorkTarget, store.controlWake("#2", work.find("dlg_2").?.guard, .run_now));
    }
    var replay = try Store.openWithClock(allocator, io, tmp.dir, 140_000);
    defer replay.deinit();
    var work = try replay.workProjection();
    defer work.deinit();
    try std.testing.expectEqual(.scheduled, work.find("dlg_2").?.guard.state);
    try std.testing.expectEqual(.ambient, work.find("dlg_2").?.workflow.attention);
    try std.testing.expectEqual(@as(i64, 230_000), work.find("dlg_2").?.workflow.wake.?.trigger.run_after_ms.?);
    try std.testing.expectEqual(.handled, work.find("dlg_3").?.guard.state);
    const claimed = (try replay.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    try std.testing.expectEqualStrings("dlg_1", claimed.id);
    try std.testing.expect((try replay.claimNextQueued()) == null);
    try std.testing.expect((try replay.evaluateWakes()).changed);
    for ([_][]const u8{ "dlg_4", "dlg_6" }) |eligible| {
        const due = (try replay.claimNextQueued()).?;
        defer due.deinit(allocator);
        try std.testing.expectEqualStrings(eligible, due.id);
    }
    try std.testing.expect((try replay.claimNextQueued()) == null);
}

test "store replays legacy decimal CRC32 envelopes alongside record_codec frames and rejects corrupted CRCs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const file = try tmp.dir.createFile(io, store_file_name, .{ .read = true, .truncate = true });
        defer file.close(io);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for ([_][]const u8{ v2_created, v2_outcome, v2_state }) |payload| {
            const crc = std.hash.Crc32.hash(payload);
            try buf.print(allocator, "{{\"crc32\":{d},\"data\":{s}}}\n", .{ crc, payload });
        }
        try file.writePositionalAll(io, buf.items, 0);
        try file.sync(io);
    }

    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        const ref = try store.createJob(.{ .title = "Codec framed job", .goal = "Verify record_codec framing" });
        defer ref.deinit(allocator);
        try std.testing.expectEqualStrings("dlg_2", ref.id);
    }

    const raw = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(64 * 1024));
    defer allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, record_codec.crc_prefix) != null);

    {
        var replay = try Store.open(allocator, io, tmp.dir);
        defer replay.deinit();
        const legacy = (try replay.snapshotTranscript("dlg_1")).?;
        defer legacy.deinit(allocator);
        try std.testing.expectEqualStrings("Cache is healthy.", legacy.outcome);
        const newer = (try replay.snapshotTranscript("dlg_2")).?;
        defer newer.deinit(allocator);
        try std.testing.expectEqualStrings("Codec framed job", newer.title);
    }

    {
        const file = try tmp.dir.openFile(io, store_file_name, .{ .mode = .read_write });
        defer file.close(io);
        const end = try file.length(io);
        try file.writePositionalAll(io, "{\"crc32\":0,\"data\":{\"schema\":3,\"record\":\"shutdown_clean\",\"timestamp_ms\":0}}\n", end);
    }
    try std.testing.expectError(error.CorruptDelegationStore, Store.open(allocator, io, tmp.dir));
}

test "store replays legacy journals with soak_ladder, loop_spec, hat_transition, soft_deadline, and idle_policy without error" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const legacy_records = [_][]const u8{
        "{\"schema\":3,\"record\":\"job_created\",\"id\":\"dlg_1\",\"numeric_id\":1,\"title\":\"Legacy hat loop\",\"goal\":\"Fix bug via loop\",\"parent_id\":null,\"lineage_root_id\":\"dlg_1\",\"chain_depth\":0,\"reschedules\":0,\"iterations\":0,\"recipient_kind\":\"main_thread\",\"recipient_job_id\":null,\"next_action\":\"Report\",\"location\":\"local\",\"target\":null,\"boundary\":{\"kind\":\"shared\",\"profile\":null},\"model_name\":\"test/model\",\"reasoning_effort\":null,\"created_at_ms\":1000,\"workflow\":{\"wake\":null,\"attention\":\"ambient\",\"authority\":\"user_direct\",\"handoff_packet\":null,\"caps\":{\"max_reschedules\":8,\"max_iterations\":12,\"max_runtime_ms\":null,\"expires_at_ms\":null},\"gates\":[],\"max_gate_retries\":3,\"soft_deadline_ms\":5000,\"loop_spec\":{\"preset\":\"code-assist\",\"start_event\":\"loop.start\",\"completion_event\":\"LOOP_COMPLETE\",\"state_file\":\".simplex/loops/dlg_1.md\",\"hats\":[{\"id\":\"planner\",\"name\":\"Planner\",\"triggers\":[\"loop.start\"],\"publishes\":[\"plan.ready\"],\"default_publishes\":\"plan.ready\",\"instructions\":\"Plan\",\"skill\":null,\"model\":null,\"thinking\":null,\"isolation\":{\"kind\":\"readonly\",\"profile\":null},\"gates\":[],\"fresh_context\":true,\"max_iterations\":4}],\"max_iterations\":12,\"max_runtime_ms\":null,\"soft_deadline_ms\":5000},\"soak_ladder\":null}}",
        "{\"schema\":3,\"record\":\"job_state\",\"id\":\"dlg_1\",\"state\":\"running\",\"rev\":0,\"ack_rev\":0,\"turns\":0,\"runtime_ms\":0,\"active_since_ms\":1000,\"updated_at_ms\":1000,\"started_at_ms\":1000,\"last_contact_ms\":1000,\"finished_at_ms\":null,\"seen_at_ms\":null,\"handled_at_ms\":null,\"announced\":false,\"authorized\":true,\"waiting_reason\":\"\",\"blocker_text\":\"\",\"last_progress\":\"\",\"outcome\":\"\",\"last_steer_text\":\"\"}",
        "{\"schema\":3,\"record\":\"soft_budget_warned\",\"id\":\"dlg_1\",\"timestamp_ms\":6000,\"rev\":0,\"payload\":{\"elapsed_ms\":5001,\"soft_deadline_ms\":5000}}",
        "{\"schema\":3,\"record\":\"job_event\",\"id\":\"dlg_1\",\"kind\":\"soft_deadline\",\"timestamp_ms\":6100,\"rev\":0,\"text\":\"Soft deadline notice\"}",
        "{\"schema\":3,\"record\":\"hat_transition\",\"id\":\"dlg_1\",\"timestamp_ms\":7000,\"rev\":0,\"payload\":{\"from_hat\":\"planner\",\"to_hat\":\"builder\",\"event\":\"plan.ready\",\"iteration\":1,\"child_job_id\":null,\"summary\":\"Plan ready\",\"artifacts\":[],\"result\":null}}",
        "{\"schema\":3,\"record\":\"job_state\",\"id\":\"dlg_1\",\"state\":\"running\",\"rev\":1,\"ack_rev\":1,\"turns\":1,\"runtime_ms\":6000,\"active_since_ms\":7500,\"updated_at_ms\":7500,\"started_at_ms\":1000,\"last_contact_ms\":7500,\"finished_at_ms\":null,\"seen_at_ms\":null,\"handled_at_ms\":null,\"announced\":false,\"authorized\":true,\"waiting_reason\":\"\",\"blocker_text\":\"\",\"last_progress\":\"\",\"outcome\":\"\",\"last_steer_text\":\"\"}",
        "{\"schema\":3,\"record\":\"hat_transition\",\"id\":\"dlg_1\",\"timestamp_ms\":9000,\"rev\":1,\"payload\":{\"from_hat\":\"builder\",\"to_hat\":null,\"event\":\"LOOP_COMPLETE\",\"iteration\":1,\"child_job_id\":null,\"summary\":\"All tests green\",\"artifacts\":[],\"result\":{\"rev\":1,\"generation\":0,\"summary\":\"All tests green\",\"evidence\":[]}}}",
        "{\"schema\":3,\"record\":\"work_disposition\",\"id\":\"dlg_1\",\"state\":\"handled\",\"kind\":\"handled_by_user\",\"marker\":7,\"timestamp_ms\":9500,\"text\":\"Marked handled\"}",
        "{\"schema\":3,\"record\":\"soak_ladder_scheduled\",\"rungs\":[{\"schema\":3,\"record\":\"wake_scheduled\",\"id\":\"dlg_2\",\"numeric_id\":2,\"title\":\"Canary +5m\",\"goal\":\"Check canary\",\"parent_id\":null,\"lineage_root_id\":\"dlg_2\",\"chain_depth\":0,\"reschedules\":0,\"iterations\":0,\"recipient_kind\":\"main_thread\",\"recipient_job_id\":null,\"next_action\":\"Report\",\"location\":\"local\",\"target\":null,\"boundary\":{\"kind\":\"readonly\",\"profile\":null},\"model_name\":\"\",\"reasoning_effort\":null,\"created_at_ms\":10000,\"workflow\":{\"wake\":{\"trigger\":{\"run_after_ms\":310000,\"barrier\":null,\"watch\":null,\"fresh_context\":true,\"soft_deadline_ms\":2000,\"ladder\":{\"group_id\":\"dlg_2\",\"rung_index\":0,\"rung_count\":2},\"idle_policy\":\"when_idle\",\"idle_for_ms\":60000,\"max_defer_ms\":120000},\"target\":\"worker\",\"missed_policy\":\"fire_once\"},\"attention\":\"ambient\",\"authority\":\"user_direct\",\"handoff_packet\":null,\"caps\":null,\"gates\":[],\"max_gate_retries\":3,\"soft_deadline_ms\":null,\"loop_spec\":null,\"soak_ladder\":{\"rungs\":[{\"in_ms\":300000,\"title\":\"Canary +5m\",\"goal\":\"Check canary\",\"watch\":null,\"gates\":[]}]}}},{\"schema\":3,\"record\":\"wake_scheduled\",\"id\":\"dlg_3\",\"numeric_id\":3,\"title\":\"Canary +30m\",\"goal\":\"Check steady state\",\"parent_id\":\"dlg_2\",\"lineage_root_id\":\"dlg_2\",\"chain_depth\":1,\"reschedules\":1,\"iterations\":0,\"recipient_kind\":\"main_thread\",\"recipient_job_id\":null,\"next_action\":\"Report\",\"location\":\"local\",\"target\":null,\"boundary\":{\"kind\":\"readonly\",\"profile\":null},\"model_name\":\"\",\"reasoning_effort\":null,\"created_at_ms\":10000,\"workflow\":{\"wake\":{\"trigger\":{\"run_after_ms\":1810000,\"barrier\":null,\"watch\":null,\"fresh_context\":true,\"soft_deadline_ms\":null,\"ladder\":{\"group_id\":\"dlg_2\",\"rung_index\":1,\"rung_count\":2},\"idle_policy\":\"when_active\",\"idle_for_ms\":null,\"max_defer_ms\":null},\"target\":\"worker\",\"missed_policy\":\"ask\"},\"attention\":\"ambient\",\"authority\":\"advisory\",\"handoff_packet\":null,\"caps\":null,\"gates\":[],\"max_gate_retries\":3,\"soft_deadline_ms\":null,\"loop_spec\":null,\"soak_ladder\":null}}]}",
        "{\"schema\":3,\"record\":\"wake_disposition\",\"id\":\"dlg_2\",\"timestamp_ms\":311000,\"rev\":0,\"payload\":{\"action\":\"ladder_cancelled\",\"reason\":\"Error spike detected\",\"run_after_ms\":null,\"cap\":null,\"ladder_alert\":true}}",
        "{\"schema\":3,\"record\":\"wake_disposition\",\"id\":\"dlg_3\",\"timestamp_ms\":311000,\"rev\":0,\"payload\":{\"action\":\"ladder_cancelled\",\"reason\":\"Cancelled downstream\",\"run_after_ms\":null,\"cap\":null,\"ladder_alert\":false}}",
        "{\"schema\":3,\"record\":\"job_event\",\"id\":\"dlg_3\",\"kind\":\"hat_transition\",\"timestamp_ms\":312000,\"rev\":1,\"text\":\"Legacy event\"}",
    };

    {
        var fixture = try Store.open(allocator, io, tmp.dir);
        defer fixture.deinit();
        for (legacy_records) |line| _ = try fixture.appendChecksummedJsonLocked(line);
    }

    var replay = try Store.open(allocator, io, tmp.dir);
    defer replay.deinit();

    const loop_job = (try replay.snapshotTranscript("dlg_1")).?;
    defer loop_job.deinit(allocator);
    try std.testing.expectEqual(JobState.handled, loop_job.state);
    try std.testing.expectEqualStrings("All tests green", loop_job.outcome);

    const rung1 = (try replay.snapshotTranscript("dlg_2")).?;
    defer rung1.deinit(allocator);
    try std.testing.expectEqual(JobState.needs_you, rung1.state);
    try std.testing.expectEqualStrings("Error spike detected", rung1.blocker_text);

    const rung2 = (try replay.snapshotTranscript("dlg_3")).?;
    defer rung2.deinit(allocator);
    try std.testing.expectEqual(JobState.handled, rung2.state);

    const next_job = try replay.createJob(.{ .goal = "Fresh work after legacy replay" });
    defer next_job.deinit(allocator);
    try std.testing.expectEqualStrings("dlg_4", next_job.id);
}

test "question_with_choices persists and replays across journal reload, rejects stale WorkGuard, clears on answer, and preserves 1-arg questions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var j1_id: []u8 = undefined;
    var j2_id: []u8 = undefined;
    var stale_guard: WorkGuard = undefined;
    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();

        const r1 = try store.createJob(.{ .title = "Plain question", .goal = "Ask without choices" });
        j1_id = r1.id;
        allocator.free(r1.title);

        const r2 = try store.createJob(.{ .title = "Quick-pick question", .goal = "Ask with choices" });
        j2_id = r2.id;
        allocator.free(r2.title);

        const c1 = (try store.claimNextQueued()).?;
        defer c1.deinit(allocator);
        try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(c1.id, c1.rev, .{ .question = "Proceed with plain question?" }));

        const c2 = (try store.claimNextQueued()).?;
        defer c2.deinit(allocator);

        try std.testing.expectError(error.InvalidQuestionChoices, store.applyStepOutcome(c2.id, c2.rev, .{
            .question_with_choices = .{ .text = "Choose?", .choices = &.{"   "} },
        }));
        try std.testing.expectError(error.InvalidQuestionChoices, store.applyStepOutcome(c2.id, c2.rev, .{
            .question_with_choices = .{ .text = "Choose?", .choices = &.{"\x1b[31m\x1b[0m"} },
        }));
        const too_many = [_][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9" };
        try std.testing.expectError(error.InvalidQuestionChoices, store.applyStepOutcome(c2.id, c2.rev, .{
            .question_with_choices = .{ .text = "Choose?", .choices = &too_many },
        }));
        const too_long: [max_question_choice_bytes + 1]u8 = @splat('x');
        try std.testing.expectError(error.InvalidQuestionChoices, store.applyStepOutcome(c2.id, c2.rev, .{
            .question_with_choices = .{ .text = "Choose?", .choices = &.{&too_long} },
        }));

        try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(c2.id, c2.rev, .{
            .question_with_choices = .{
                .text = "Deploy strategy?",
                .choices = &.{ "\x1b[31mCanary\x1b[0m", "Full\nrollout", "  Hold  " },
            },
        }));

        store.closeCleanly();
    }
    defer allocator.free(j1_id);
    defer allocator.free(j2_id);

    {
        var reopened = try Store.open(allocator, io, tmp.dir);
        defer reopened.deinit();

        var proj = try reopened.workProjection();
        defer proj.deinit();
        const e1 = proj.find(j1_id).?;
        const e2 = proj.find(j2_id).?;
        try std.testing.expectEqual(@as(usize, 0), e1.question_choices.len);
        try std.testing.expectEqual(@as(usize, 3), e2.question_choices.len);
        try std.testing.expectEqualStrings("Canary", e2.question_choices[0]);
        try std.testing.expectEqualStrings("Full rollout", e2.question_choices[1]);
        try std.testing.expectEqualStrings("Hold", e2.question_choices[2]);
        stale_guard = e2.guard;

        const tr2 = (try reopened.snapshotTranscript(j2_id)).?;
        defer tr2.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 3), tr2.question_choices.len);
        try std.testing.expectEqualStrings("Canary", tr2.question_choices[0]);
        const last_ev = tr2.events[tr2.events.len - 1];
        try std.testing.expectEqual(EventKind.question, last_ev.kind);
        try std.testing.expectEqual(@as(usize, 3), last_ev.choices.len);

        const pending = try reopened.pendingQuestions();
        defer {
            for (pending) |q| q.deinit(allocator);
            allocator.free(pending);
        }
        try std.testing.expectEqual(@as(usize, 2), pending.len);

        const receipt = try reopened.answerDecision(j2_id, e2.guard, e2.question_choices[0]);
        defer receipt.deinit(allocator);
        try std.testing.expectError(error.StaleWorkTarget, reopened.answerDecision(j2_id, stale_guard, "Hold"));

        const after_tr = (try reopened.snapshotTranscript(j2_id)).?;
        defer after_tr.deinit(allocator);
        try std.testing.expectEqual(JobState.queued, after_tr.state);
        try std.testing.expectEqual(@as(usize, 0), after_tr.question_choices.len);

        reopened.closeCleanly();
    }

    {
        var after_reload = try Store.open(allocator, io, tmp.dir);
        defer after_reload.deinit();

        const tr2 = (try after_reload.snapshotTranscript(j2_id)).?;
        defer tr2.deinit(allocator);
        try std.testing.expectEqual(JobState.queued, tr2.state);
        try std.testing.expectEqual(@as(usize, 0), tr2.question_choices.len);
    }
}

test "observer refresh incrementally tails appended bytes and falls back cleanly on truncation or replacement" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try Store.open(allocator, io, tmp.dir);
    defer writer.deinit();

    const job1 = try writer.createJob(.{
        .title = "Initial job",
        .goal = "Verify incremental observer tailing",
    });
    defer job1.deinit(allocator);

    const len_after_job1 = (try tmp.dir.statFile(io, store_file_name, .{})).size;
    try std.testing.expect(len_after_job1 > 0);

    var observer = try Store.openObserver(allocator, io, tmp.dir);
    defer observer.deinit();
    try std.testing.expectEqual(@as(u64, 0), observer.incremental_tail_count);
    try std.testing.expectEqual(@as(u64, 0), observer.full_rebuild_count);

    try std.testing.expect(!(try observer.refreshObserver()));
    try std.testing.expectEqual(@as(u64, 0), observer.incremental_tail_count);
    try std.testing.expectEqual(@as(u64, 0), observer.full_rebuild_count);

    const job2 = try writer.createJob(.{
        .title = "Appended job",
        .goal = "Parsed incrementally",
    });
    defer job2.deinit(allocator);
    const claimed = (try writer.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    try std.testing.expectEqual(StepApplyResult.applied, try writer.applyStepOutcome(claimed.id, claimed.rev, .{ .finish = "Done incrementally." }));

    const len_after_append = (try tmp.dir.statFile(io, store_file_name, .{})).size;
    const expected_new_bytes = len_after_append - len_after_job1;
    try std.testing.expect(expected_new_bytes > 0);

    try std.testing.expect(try observer.refreshObserver());
    try std.testing.expectEqual(@as(u64, 1), observer.incremental_tail_count);
    try std.testing.expectEqual(@as(u64, 0), observer.full_rebuild_count);
    try std.testing.expectEqual(expected_new_bytes, observer.last_refresh_parsed_bytes);
    try std.testing.expect(observer.last_refresh_parsed_bytes < observer.observed_file_size);

    const snap1 = (try observer.snapshotTranscript(job1.id)).?;
    defer snap1.deinit(allocator);
    try std.testing.expectEqual(JobState.ready, snap1.state);
    const snap2 = (try observer.snapshotTranscript(job2.id)).?;
    defer snap2.deinit(allocator);
    try std.testing.expectEqualStrings("Appended job", snap2.title);

    {
        const f = try tmp.dir.openFile(io, store_file_name, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "{\"type\":\"partial", len_after_append);
    }
    try std.testing.expect(!(try observer.refreshObserver()));
    try std.testing.expectEqual(@as(u64, 0), observer.full_rebuild_count);

    {
        const f = try tmp.dir.openFile(io, store_file_name, .{ .mode = .read_write });
        defer f.close(io);
        try f.setLength(io, len_after_job1);
        try f.sync(io);
    }
    try std.testing.expect(try observer.refreshObserver());
    try std.testing.expectEqual(@as(u64, 1), observer.full_rebuild_count);
    try std.testing.expect((try observer.snapshotTranscript(job2.id)) == null);
    const after_trunc = (try observer.snapshotTranscript(job1.id)).?;
    defer after_trunc.deinit(allocator);
    try std.testing.expectEqual(JobState.queued, after_trunc.state);

    var replacement_tmp = std.testing.tmpDir(.{});
    defer replacement_tmp.cleanup();
    var replacement_store = try Store.open(allocator, io, replacement_tmp.dir);
    defer replacement_store.deinit();
    const replaced_job = try replacement_store.createJob(.{
        .title = "Replaced inode job",
        .goal = "Survive atomic rename",
    });
    defer replaced_job.deinit(allocator);
    const replacement_bytes = try replacement_tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(1024 * 1024));
    defer allocator.free(replacement_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "delegations.jsonl.tmp", .data = replacement_bytes });
    try std.Io.Dir.rename(tmp.dir, "delegations.jsonl.tmp", tmp.dir, store_file_name, io);

    try std.testing.expect(try observer.refreshObserver());
    try std.testing.expectEqual(@as(u64, 2), observer.full_rebuild_count);
    const replaced_snap = (try observer.snapshotTranscript(replaced_job.id)).?;
    defer replaced_snap.deinit(allocator);
    try std.testing.expectEqualStrings("Replaced inode job", replaced_snap.title);
}

test "workProjection projects arena-owned boundary profile, canceled flag, and normalizes assistant workspace" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();

    const remote_job = try store.createJob(.{
        .title = "Migrate prod DB on spark",
        .goal = "Run remote migration",
        .repo_root = "/Users/dev/.simplex/assistant",
        .boundary = .{ .kind = .remote, .profile = "columba" },
    });
    defer remote_job.deinit(allocator);

    const container_job = try store.createJob(.{
        .title = "Build linux release",
        .goal = "Compile in container",
        .repo_root = "/repos/simple-agent",
        .boundary = .{ .kind = .container, .profile = "dev" },
    });
    defer container_job.deinit(allocator);

    const canceled_job = try store.createJob(.{
        .title = "Aborted run",
        .goal = "Cancel me",
        .repo_root = "/repos/simple-agent",
    });
    defer canceled_job.deinit(allocator);
    const canceled_id = try store.cancelJob(canceled_job.id);
    defer allocator.free(canceled_id);

    var proj = try store.workProjection();
    defer proj.deinit();

    const r = proj.find(remote_job.id).?;
    try std.testing.expectEqual(IsolationMode.remote, r.isolation);
    try std.testing.expectEqualStrings("columba", r.boundary_profile.?);
    try std.testing.expect(r.execution_host == null);
    try std.testing.expect(!r.canceled);
    try std.testing.expectEqualStrings("assistant", normalizeWorkspaceName(r.target_root).?);
    try std.testing.expectEqualStrings("assistant", normalizeWorkspaceName("~/.simplex/assistant").?);
    try std.testing.expect(normalizeWorkspaceName("/repos/simple-agent") == null);

    const c = proj.find(container_job.id).?;
    try std.testing.expectEqual(IsolationMode.container, c.isolation);
    try std.testing.expectEqualStrings("dev", c.boundary_profile.?);
    try std.testing.expect(c.execution_host == null);

    const x = proj.find(canceled_job.id).?;
    try std.testing.expect(x.canceled);
    try std.testing.expect(x.recent);
}

test "dependency wake firing and legacy wake replay avoid barrier jargon" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();

    const dep = try store.createJob(.{ .title = "Upstream build", .goal = "Build artifacts" });
    defer dep.deinit(allocator);
    const waiter = try store.createJob(.{
        .title = "Deploy after build",
        .goal = "Deploy artifacts",
        .workflow = .{ .wake = .{ .trigger = .{ .barrier = .{ .after = &.{dep.id} } } } },
    });
    defer waiter.deinit(allocator);

    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{ .finish = "Build green" });

    _ = try store.evaluateWakes();
    const tr = (try store.snapshotTranscript(waiter.id)).?;
    defer tr.deinit(allocator);

    var saw_satisfied = false;
    for (tr.events) |ev| {
        const lower = try std.ascii.allocLowerString(allocator, ev.text);
        defer allocator.free(lower);
        try std.testing.expect(std.mem.indexOf(u8, lower, "barrier") == null);
        if (ev.kind == .wake_fired) {
            try std.testing.expectEqualStrings("Waiting dependencies satisfied", ev.text);
            try std.testing.expectEqualStrings("Waiting dependencies satisfied", ev.workflow.?.wake_fired.reason);
            saw_satisfied = true;
        }
    }
    try std.testing.expect(saw_satisfied);

    const legacy_waiter = try store.createJob(.{
        .title = "Legacy wake",
        .goal = "Replay check",
        .workflow = .{ .wake = .{ .trigger = .{ .barrier = .{ .after = &.{dep.id} } } } },
    });
    defer legacy_waiter.deinit(allocator);
    try std.testing.expect(try store.recordWorkflowEvent(legacy_waiter.id, 0, .{
        .wake_fired = .{ .reason = "Dependency barrier settled" },
    }));
    const legacy_tr = (try store.snapshotTranscript(legacy_waiter.id)).?;
    defer legacy_tr.deinit(allocator);

    var saw_normalized = false;
    for (legacy_tr.events) |ev| {
        const lower = try std.ascii.allocLowerString(allocator, ev.text);
        defer allocator.free(lower);
        try std.testing.expect(std.mem.indexOf(u8, lower, "barrier") == null);
        if (ev.kind == .wake_fired) {
            try std.testing.expectEqualStrings("Waiting dependencies satisfied", ev.text);
            saw_normalized = true;
        }
    }
    try std.testing.expect(saw_normalized);
}

test "new recurring and evidence-only wakes are fenced in their first durable records" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.openWithClock(allocator, io, tmp.dir, 1000);
    defer store.deinit();

    const ordinary = try store.createJob(.{ .title = "Ordinary", .goal = "Stay compatible" });
    defer ordinary.deinit(allocator);
    const standing = try store.createJob(.{
        .title = "Recurring",
        .goal = "Run periodically",
        .workflow = .{ .wake = .{ .trigger = .{ .every_ms = 60_000 } } },
    });
    defer standing.deinit(allocator);
    const constrained = try store.createJob(.{
        .title = "Evidence only",
        .goal = "Do not read upstream prose",
        .workflow = .{ .wake = .{ .trigger = .{ .barrier = .{ .after = &.{ordinary.id}, .evidence_only = true } } } },
    });
    defer constrained.deinit(allocator);

    const bytes = try tmp.dir.readFileAlloc(io, store_file_name, allocator, .limited(16_384));
    defer allocator.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    for ([_][]const u8{ ordinary.id, standing.id, constrained.id }, [_]i64{ 3, 4, 4 }) |id, schema| {
        const line = lines.next() orelse return error.MissingCreationRecord;
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, try record_codec.unwrapVerifiedJson(line), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(schema, getInt(parsed.value.object, "schema").?);
        try std.testing.expectEqualStrings(id, getString(parsed.value.object, "id").?);
    }
    try std.testing.expect(lines.next() == null);
}

test "standing recurring wake spawns one child per tick, skips overlapping ticks while child is active or needs_you, and cancels cleanly on drop" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();
    store.now_ms_override = 1_000;

    const standing = try store.createJob(.{
        .title = "Periodic health check",
        .goal = "Check service health",
        .workflow = .{
            .wake = .{
                .missed_policy = .fire_once,
                .trigger = .{ .every_ms = 60_000 },
            },
        },
    });
    defer standing.deinit(allocator);
    try std.testing.expectEqual(JobState.scheduled, standing.state);
    try std.testing.expectEqual(@as(?i64, 61_000), standing.run_after_ms);

    const early = try store.evaluateWakes();
    try std.testing.expect(!early.changed);
    try std.testing.expectEqual(@as(?i64, 61_000), early.next_due_ms);

    store.now_ms_override = 61_000;
    const tick1 = try store.evaluateWakes();
    try std.testing.expect(tick1.changed);
    try std.testing.expectEqual(@as(?i64, 121_000), tick1.next_due_ms);

    const standing_after_1 = (try store.snapshotTranscript(standing.id)).?;
    defer standing_after_1.deinit(allocator);
    try std.testing.expectEqual(JobState.scheduled, standing_after_1.state);
    try std.testing.expectEqual(@as(?i64, 121_000), standing_after_1.workflow.wake.?.trigger.run_after_ms);

    const child1 = (try store.snapshotTranscript("dlg_2")).?;
    defer child1.deinit(allocator);
    try std.testing.expectEqual(JobState.queued, child1.state);
    try std.testing.expectEqualStrings(standing.id, child1.parent_id.?);
    try std.testing.expectEqual(WakeAuthority.advisory, child1.workflow.authority);
    try std.testing.expect(child1.workflow.handoff_packet != null);

    store.now_ms_override = 121_000;
    const tick2 = try store.evaluateWakes();
    try std.testing.expect(tick2.changed);
    try std.testing.expectEqual(@as(?i64, 181_000), tick2.next_due_ms);
    try std.testing.expect((try store.snapshotTranscript("dlg_3")) == null);

    const claimed1 = (try store.claimNextQueued()).?;
    defer claimed1.deinit(allocator);
    try std.testing.expectEqualStrings("dlg_2", claimed1.id);
    _ = try store.applyStepOutcome(claimed1.id, claimed1.rev, .{ .question = "Approve restart?" });

    store.now_ms_override = 181_000;
    const tick3 = try store.evaluateWakes();
    try std.testing.expect(tick3.changed);
    try std.testing.expectEqual(@as(?i64, 241_000), tick3.next_due_ms);
    try std.testing.expect((try store.snapshotTranscript("dlg_3")) == null);
    try std.testing.expectError(error.RecurringWakeOverlap, store.controlWake(standing.id, null, .run_now));

    const ans = try store.answer(claimed1.id, "Yes");
    ans.deinit(allocator);
    const resumed1 = (try store.claimNextQueued()).?;
    defer resumed1.deinit(allocator);
    _ = try store.applyStepOutcome(resumed1.id, resumed1.rev, .{ .finish = "Healthy" });

    store.now_ms_override = 241_000;
    const tick4 = try store.evaluateWakes();
    try std.testing.expect(tick4.changed);
    try std.testing.expectEqual(@as(?i64, 301_000), tick4.next_due_ms);
    const child2 = (try store.snapshotTranscript("dlg_3")).?;
    defer child2.deinit(allocator);
    try std.testing.expectEqual(JobState.queued, child2.state);
    try std.testing.expectEqualStrings(standing.id, child2.parent_id.?);

    try store.controlWake(standing.id, null, .drop);
    const dropped = (try store.snapshotTranscript(standing.id)).?;
    defer dropped.deinit(allocator);
    try std.testing.expectEqual(JobState.handled, dropped.state);

    store.now_ms_override = 400_000;
    const after_drop = try store.evaluateWakes();
    try std.testing.expect(!after_drop.changed);
    try std.testing.expect((try store.snapshotTranscript("dlg_4")) == null);
}

test "recurring wakes coalesce missed ticks after simulated sleep via missed_policy without burst catch-up" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const start_ms: i64 = 1_773_136_800_000;
    {
        var store = try Store.openWithClock(allocator, io, tmp.dir, start_ms);
        defer store.deinit();
        defer store.closeCleanly();

        const fire_once = try store.createJob(.{
            .title = "Fire once every 1m",
            .goal = "Sweep cache",
            .workflow = .{ .wake = .{ .missed_policy = .fire_once, .trigger = .{ .every_ms = 60_000 } } },
        });
        defer fire_once.deinit(allocator);

        const drop_missed = try store.createJob(.{
            .title = "Drop missed every 1m",
            .goal = "Ephemeral ping",
            .workflow = .{ .wake = .{ .missed_policy = .drop, .trigger = .{ .every_ms = 60_000 } } },
        });
        defer drop_missed.deinit(allocator);

        const ask_missed = try store.createJob(.{
            .title = "Ask missed every 1m",
            .goal = "Sensitive check",
            .workflow = .{ .wake = .{ .missed_policy = .ask, .trigger = .{ .every_ms = 60_000 } } },
        });
        defer ask_missed.deinit(allocator);

        const cron_fire_once = try store.createJob(.{
            .title = "Cron every 5m",
            .goal = "Cron sweep",
            .workflow = .{ .wake = .{ .missed_policy = .fire_once, .trigger = .{ .cron = "*/5 * * * *" } } },
        });
        defer cron_fire_once.deinit(allocator);
    }

    const wake_ms: i64 = start_ms + 3_600_000;
    var reopened = try Store.openWithClock(allocator, io, tmp.dir, wake_ms);
    defer reopened.deinit();
    defer reopened.closeCleanly();

    const tr_drop = (try reopened.snapshotTranscript("dlg_2")).?;
    defer tr_drop.deinit(allocator);
    try std.testing.expectEqual(JobState.scheduled, tr_drop.state);
    try std.testing.expect(tr_drop.workflow.wake.?.trigger.run_after_ms.? > wake_ms);

    const tr_ask = (try reopened.snapshotTranscript("dlg_3")).?;
    defer tr_ask.deinit(allocator);
    try std.testing.expectEqual(JobState.needs_you, tr_ask.state);

    const tick = try reopened.evaluateWakes();
    try std.testing.expect(tick.changed);
    const second_tick = try reopened.evaluateWakes();
    try std.testing.expect(!second_tick.changed);

    var fire_once_children: usize = 0;
    var drop_children: usize = 0;
    var ask_children: usize = 0;
    var cron_children: usize = 0;
    for (reopened.jobs.items) |*job| {
        const pid = job.parent_id orelse continue;
        if (std.mem.eql(u8, pid, "dlg_1")) fire_once_children += 1;
        if (std.mem.eql(u8, pid, "dlg_2")) drop_children += 1;
        if (std.mem.eql(u8, pid, "dlg_3")) ask_children += 1;
        if (std.mem.eql(u8, pid, "dlg_4")) cron_children += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), fire_once_children);
    try std.testing.expectEqual(@as(usize, 0), drop_children);
    try std.testing.expectEqual(@as(usize, 0), ask_children);
    try std.testing.expectEqual(@as(usize, 1), cron_children);

    const tr_fire_once = (try reopened.snapshotTranscript("dlg_1")).?;
    defer tr_fire_once.deinit(allocator);
    try std.testing.expectEqual(JobState.scheduled, tr_fire_once.state);
    try std.testing.expectEqual(@as(?i64, wake_ms + 60_000), tr_fire_once.workflow.wake.?.trigger.run_after_ms);

    const tr_cron = (try reopened.snapshotTranscript("dlg_4")).?;
    defer tr_cron.deinit(allocator);
    try std.testing.expectEqual(JobState.scheduled, tr_cron.state);
    try std.testing.expect(tr_cron.workflow.wake.?.trigger.run_after_ms.? > wake_ms);

    const resumed = try reopened.controlWakeUpdate("dlg_3", null, .run_now, null);
    defer allocator.free(resumed.id);
    try std.testing.expectEqual(JobState.scheduled, resumed.state);
    try std.testing.expect(resumed.run_after_ms.? > wake_ms);
}

test "Store rejects recurring wakes from background child lineage and replays legacy and recurring delegations.jsonl cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const legacy_json =
        "{\"schema\":3,\"record\":\"wake_scheduled\",\"id\":\"dlg_1\",\"numeric_id\":1,\"parent_id\":null,\"lineage_root_id\":\"dlg_1\",\"chain_depth\":0,\"workflow\":{\"wake\":{\"trigger\":{\"run_after_ms\":50000,\"barrier\":null,\"watch\":null,\"fresh_context\":false},\"target\":\"worker\",\"missed_policy\":\"ask\"},\"attention\":\"ambient\",\"authority\":\"advisory\",\"handoff_packet\":{\"goal\":\"Legacy timer\",\"context\":null,\"refs\":[],\"stop_condition\":\"\",\"state_file\":null,\"parent_id\":null,\"lineage_root_id\":\"dlg_1\",\"origin_session_id\":null,\"origin_event_offset\":null},\"caps\":null,\"gates\":[],\"max_gate_retries\":3},\"reschedules\":0,\"iterations\":0,\"title\":\"Legacy timer\",\"goal\":\"Legacy timer\",\"recipient_kind\":\"main_thread\",\"recipient_job_id\":null,\"next_action\":\"Report\",\"location\":\"local\",\"target\":null,\"boundary\":{\"kind\":\"shared\",\"profile\":null},\"model_name\":\"\",\"reasoning_effort\":null,\"created_at_ms\":1000}";
    const framed = try record_codec.frameJsonObject(allocator, legacy_json);
    defer allocator.free(framed.line);
    try tmp.dir.writeFile(io, .{ .sub_path = store_file_name, .data = framed.line });

    {
        var store = try Store.openWithClock(allocator, io, tmp.dir, 10_000);
        defer store.deinit();
        defer store.closeCleanly();

        const legacy = (try store.snapshotTranscript("dlg_1")).?;
        defer legacy.deinit(allocator);
        try std.testing.expectEqual(JobState.scheduled, legacy.state);
        try std.testing.expect(legacy.workflow.wake.?.trigger.every_ms == null);
        try std.testing.expect(legacy.workflow.wake.?.trigger.cron == null);

        const parent = try store.createJob(.{ .goal = "Parent worker" });
        defer parent.deinit(allocator);
        try std.testing.expectError(error.WorkerRecurringWakeForbidden, store.createJob(.{
            .goal = "Illegal worker interval",
            .parent_id = parent.id,
            .workflow = .{ .wake = .{ .trigger = .{ .every_ms = 60_000 } } },
        }));
        try std.testing.expectError(error.WorkerRecurringWakeForbidden, store.createJob(.{
            .goal = "Illegal worker cron",
            .parent_id = parent.id,
            .workflow = .{ .wake = .{ .trigger = .{ .cron = "*/5 * * * *" } } },
        }));

        const recurring = try store.createJob(.{
            .title = "Standing cron",
            .goal = "Audit metrics",
            .workflow = .{ .wake = .{ .missed_policy = .fire_once, .trigger = .{ .every_ms = 60_000 } } },
        });
        defer recurring.deinit(allocator);
        store.now_ms_override = 70_000;
        _ = try store.evaluateWakes();
        store.now_ms_override = 130_000;
        _ = try store.evaluateWakes();
    }

    var replayed = try Store.openWithClock(allocator, io, tmp.dir, 130_000);
    defer replayed.deinit();
    defer replayed.closeCleanly();

    const standing = (try replayed.snapshotTranscript("dlg_3")).?;
    defer standing.deinit(allocator);
    try std.testing.expectEqual(JobState.scheduled, standing.state);
    try std.testing.expectEqual(@as(?i64, 60_000), standing.workflow.wake.?.trigger.every_ms);
    try std.testing.expectEqual(@as(?i64, 190_000), standing.workflow.wake.?.trigger.run_after_ms);

    const spawned = (try replayed.snapshotTranscript("dlg_4")).?;
    defer spawned.deinit(allocator);
    try std.testing.expectEqualStrings("dlg_3", spawned.parent_id.?);
    try std.testing.expectEqual(JobState.queued, spawned.state);
}

test "evidenceOnly barrier starts fresh, forwards commit/patch/artifact refs without upstream prose, and survives journal replay" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const commit_sha = "0123456789abcdef0123456789abcdef01234567";
    const base_sha = "fedcba9876543210fedcba9876543210fedcba98";
    const patch_digest = "patch_digest_abcd1234";
    const artifact_digest = "artifact_digest_ef5678";

    var dep_id: []u8 = &.{};
    defer allocator.free(dep_id);
    var failed_dep_id: []u8 = &.{};
    defer allocator.free(failed_dep_id);
    var reviewer_id: []u8 = &.{};
    defer allocator.free(reviewer_id);
    var normal_id: []u8 = &.{};
    defer allocator.free(normal_id);

    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        store.now_ms_override = 1000;

        const dep = try store.createJob(.{ .title = "Implement fix", .goal = "Write patch" });
        defer dep.deinit(allocator);
        dep_id = try allocator.dupe(u8, dep.id);

        const dep_fail = try store.createJob(.{ .title = "Failed check", .goal = "Run check" });
        defer dep_fail.deinit(allocator);
        failed_dep_id = try allocator.dupe(u8, dep_fail.id);

        const deps = [_][]const u8{ dep.id, dep_fail.id };
        const reviewer = try store.createJob(.{
            .title = "Independent reviewer",
            .goal = "Audit only the concrete evidence",
            .workflow = .{
                .wake = .{
                    .trigger = .{
                        .fresh_context = false,
                        .barrier = .{ .after = &deps, .evidence_only = true },
                    },
                },
            },
        });
        defer reviewer.deinit(allocator);
        reviewer_id = try allocator.dupe(u8, reviewer.id);

        const normal = try store.createJob(.{
            .title = "Normal joiner",
            .goal = "Receive full prose outcomes",
            .workflow = .{
                .wake = .{
                    .trigger = .{
                        .barrier = .{ .after = &deps, .evidence_only = false },
                    },
                },
            },
        });
        defer normal.deinit(allocator);
        normal_id = try allocator.dupe(u8, normal.id);

        const snap1 = (try store.claimNextQueued()).?;
        defer snap1.deinit(allocator);
        try std.testing.expectEqualStrings(dep.id, snap1.id);
        const evidence = [_]isolation.Evidence{
            .{ .git_commit = commit_sha },
            .{ .patch = .{ .baseCommit = base_sha, .digest = patch_digest } },
            .{ .artifact = artifact_digest },
        };
        try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(dep.id, snap1.rev, .{
            .finish_with_evidence = .{
                .generation = snap1.boundary.generation,
                .summary = "UPSTREAM_PROSE_RATIONALE_DO_NOT_FORWARD",
                .evidence = &evidence,
            },
        }));

        const snap2 = (try store.claimNextQueued()).?;
        defer snap2.deinit(allocator);
        try std.testing.expectEqualStrings(dep_fail.id, snap2.id);
        try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(dep_fail.id, snap2.rev, .{
            .failed = "UPSTREAM_FAILURE_RATIONALE_DO_NOT_FORWARD",
        }));
    }

    {
        var reopened = try Store.open(allocator, io, tmp.dir);
        defer reopened.deinit();
        reopened.now_ms_override = 2000;

        const pre = (try reopened.snapshotTranscript(reviewer_id)).?;
        defer pre.deinit(allocator);
        try std.testing.expect(pre.workflow.wake.?.trigger.fresh_context);
        try std.testing.expect(pre.workflow.wake.?.trigger.barrier.?.evidence_only);

        const tick = try reopened.evaluateWakes();
        try std.testing.expect(tick.changed);
    }

    {
        var after_fire = try Store.open(allocator, io, tmp.dir);
        defer after_fire.deinit();
        after_fire.now_ms_override = 3000;

        const first_snap = (try after_fire.claimNextQueued()).?;
        defer first_snap.deinit(allocator);
        const second_snap = (try after_fire.claimNextQueued()).?;
        defer second_snap.deinit(allocator);

        const reviewer_snap = if (std.mem.eql(u8, first_snap.id, reviewer_id)) first_snap else second_snap;
        const normal_snap = if (std.mem.eql(u8, first_snap.id, normal_id)) first_snap else second_snap;

        try std.testing.expect(reviewer_snap.workflow.wake.?.trigger.fresh_context);
        try std.testing.expect(reviewer_snap.workflow.wake.?.trigger.barrier.?.evidence_only);
        try std.testing.expectEqual(@as(usize, 2), reviewer_snap.child_outcomes.len);
        const ev_line = reviewer_snap.child_outcomes[0];
        try std.testing.expect(std.mem.indexOf(u8, ev_line, "commit " ++ commit_sha) != null);
        try std.testing.expect(std.mem.indexOf(u8, ev_line, "patch " ++ patch_digest) != null);
        try std.testing.expect(std.mem.indexOf(u8, ev_line, "artifact " ++ artifact_digest) != null);
        try std.testing.expect(std.mem.indexOf(u8, ev_line, "UPSTREAM_PROSE_RATIONALE_DO_NOT_FORWARD") == null);
        try std.testing.expect(std.mem.indexOf(u8, reviewer_snap.child_outcomes[1], "UPSTREAM_FAILURE_RATIONALE_DO_NOT_FORWARD") == null);

        try std.testing.expect(std.mem.indexOf(u8, normal_snap.child_outcomes[0], "UPSTREAM_PROSE_RATIONALE_DO_NOT_FORWARD") != null);
        try std.testing.expect(std.mem.indexOf(u8, normal_snap.child_outcomes[1], "UPSTREAM_FAILURE_RATIONALE_DO_NOT_FORWARD") != null);
    }
}

test "steer actor attribution persists across reload and legacy work_instruction defaults to assistant" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const job_id = blk: {
        var store = try Store.openWithClock(allocator, io, tmp.dir, 1_700_000_000_000);
        defer store.deinit();

        const ref = try store.createJob(.{ .title = "Actor attribution", .goal = "Verify steer actors" });
        defer ref.deinit(allocator);

        const user_r = try store.steerAs(ref.id, "Direct human guidance", .user);
        defer user_r.deinit(allocator);
        const asst_r = try store.steer(ref.id, "Assistant follow-up");
        defer asst_r.deinit(allocator);

        break :blk try allocator.dupe(u8, ref.id);
    };
    defer allocator.free(job_id);

    {
        const legacy_line = try record_codec.encodeLine(allocator, .{
            .schema = schema_version,
            .record = "work_instruction",
            .id = job_id,
            .kind = "steer_sent",
            .timestamp_ms = @as(i64, 1_700_000_000_500),
            .rev = @as(u64, 3),
            .text = "Legacy persisted steer",
        });
        defer allocator.free(legacy_line.line);

        var file = try tmp.dir.openFile(io, store_file_name, .{ .mode = .read_write });
        defer file.close(io);
        const end = (try file.stat(io)).size;
        try file.writePositionalAll(io, legacy_line.line, end);
    }

    var reopened = try Store.openWithClock(allocator, io, tmp.dir, 1_700_000_001_000);
    defer reopened.deinit();

    const tr = (try reopened.snapshotTranscript(job_id)).?;
    defer tr.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 4), tr.events.len);
    for (tr.events, 0..) |ev, i| {
        try std.testing.expectEqual(i, ev.event_index);
    }
    try std.testing.expectEqual(EventKind.request, tr.events[0].kind);
    try std.testing.expectEqual(@as(?SteerActor, null), tr.events[0].actor);

    try std.testing.expectEqual(EventKind.steer_sent, tr.events[1].kind);
    try std.testing.expectEqual(@as(?SteerActor, .user), tr.events[1].actor);
    try std.testing.expectEqualStrings("Direct human guidance", tr.events[1].text);

    try std.testing.expectEqual(EventKind.steer_sent, tr.events[2].kind);
    try std.testing.expectEqual(@as(?SteerActor, .assistant), tr.events[2].actor);
    try std.testing.expectEqualStrings("Assistant follow-up", tr.events[2].text);

    try std.testing.expectEqual(EventKind.steer_sent, tr.events[3].kind);
    try std.testing.expectEqual(@as(?SteerActor, .assistant), tr.events[3].actor);
    try std.testing.expectEqualStrings("Legacy persisted steer", tr.events[3].text);
}

test "handoff payloads include human user_steers with transcript cursors and exclude assistant steers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const ready_ref = try store.createJob(.{ .title = "Ready with steers", .goal = "Build feature" });
    defer ready_ref.deinit(allocator);

    const r_asst = try store.steerAs(ready_ref.id, "Internal assistant rework", .assistant);
    defer r_asst.deinit(allocator);
    const r_user1 = try store.steerAs(ready_ref.id, "Keep output JSON compact", .user);
    defer r_user1.deinit(allocator);
    try std.testing.expect(try store.appendEvent(ready_ref.id, .progress, "Running checks"));

    const huge_steer = try allocator.alloc(u8, max_handoff_user_steer_bytes + 120);
    defer allocator.free(huge_steer);
    @memset(huge_steer, 'a');
    const r_user2 = try store.steerAs(ready_ref.id, huge_steer, .user);
    defer r_user2.deinit(allocator);

    const ready_work = (try store.claimNextQueued()).?;
    defer ready_work.deinit(allocator);
    try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(ready_work.id, ready_work.rev, .{ .finish = "Done." }));

    const ready_tr = (try store.snapshotTranscript(ready_ref.id)).?;
    defer ready_tr.deinit(allocator);

    const ready_handoff = (try store.claimReadyHandoff(allocator, .{ .id = ready_ref.id, .rev = ready_tr.rev })).?;
    defer {
        allocator.free(ready_handoff.evidence);
        allocator.free(ready_handoff.title);
    }

    const parsed_ready = try std.json.parseFromSlice(std.json.Value, allocator, ready_handoff.evidence, .{});
    defer parsed_ready.deinit();
    const ready_obj = parsed_ready.value.object;
    try std.testing.expectEqualStrings("delegation_ready", ready_obj.get("kind").?.string);
    const ready_steers = ready_obj.get("user_steers").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), ready_steers.len);

    {
        const item = ready_steers[0].object;
        try std.testing.expectEqualStrings("Keep output JSON compact", item.get("text").?.string);
        const cursor = item.get("cursor").?.object;
        const idx: usize = @intCast(cursor.get("event_index").?.integer);
        try std.testing.expectEqualStrings(ready_ref.id, cursor.get("delegation_id").?.string);
        try std.testing.expectEqual(@as(i64, @intCast(ready_tr.events.len)), cursor.get("total_events").?.integer);
        try std.testing.expectEqual(EventKind.steer_sent, ready_tr.events[idx].kind);
        try std.testing.expectEqual(@as(?SteerActor, .user), ready_tr.events[idx].actor);
        try std.testing.expectEqualStrings("Keep output JSON compact", ready_tr.events[idx].text);
        try std.testing.expectEqual(@as(i64, @intCast(ready_tr.events[idx].rev)), item.get("rev").?.integer);
        try std.testing.expectEqual(ready_tr.events[idx].timestamp_ms, item.get("ts_ms").?.integer);
        const expected_ref = try std.fmt.allocPrint(allocator, "{s}#event:{d}", .{ ready_ref.id, idx });
        defer allocator.free(expected_ref);
        try std.testing.expectEqualStrings(expected_ref, cursor.get("ref").?.string);
    }

    {
        const item = ready_steers[1].object;
        const bounded = item.get("text").?.string;
        try std.testing.expect(bounded.len <= max_handoff_user_steer_bytes);
        try std.testing.expect(std.mem.endsWith(u8, bounded, "..."));
        const cursor = item.get("cursor").?.object;
        const idx: usize = @intCast(cursor.get("event_index").?.integer);
        try std.testing.expectEqual(EventKind.steer_sent, ready_tr.events[idx].kind);
        try std.testing.expectEqual(@as(?SteerActor, .user), ready_tr.events[idx].actor);
        try std.testing.expectEqual(huge_steer.len, ready_tr.events[idx].text.len);
    }

    try std.testing.expect(std.mem.indexOf(u8, ready_handoff.evidence, "Internal assistant rework") == null);

    const failed_ref = try store.createJob(.{ .title = "Failed with steer", .goal = "Deploy" });
    defer failed_ref.deinit(allocator);
    const f_user = try store.steerAs(failed_ref.id, "Use staging cluster only", .user);
    defer f_user.deinit(allocator);
    const f_asst = try store.steerAs(failed_ref.id, "Retry timeout", .assistant);
    defer f_asst.deinit(allocator);

    const failed_work = (try store.claimNextQueued()).?;
    defer failed_work.deinit(allocator);
    try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(failed_work.id, failed_work.rev, .{ .failed = "Cluster unreachable" }));

    const failed_tr = (try store.snapshotTranscript(failed_ref.id)).?;
    defer failed_tr.deinit(allocator);

    const failed_handoff = (try store.claimReadyHandoff(allocator, .{ .id = failed_ref.id, .rev = failed_tr.rev })).?;
    defer {
        allocator.free(failed_handoff.evidence);
        allocator.free(failed_handoff.title);
    }

    const parsed_failed = try std.json.parseFromSlice(std.json.Value, allocator, failed_handoff.evidence, .{});
    defer parsed_failed.deinit();
    const failed_obj = parsed_failed.value.object;
    try std.testing.expectEqualStrings("delegation_failed", failed_obj.get("kind").?.string);
    const failed_steers = failed_obj.get("user_steers").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), failed_steers.len);
    try std.testing.expectEqualStrings("Use staging cluster only", failed_steers[0].object.get("text").?.string);
    const failed_idx: usize = @intCast(failed_steers[0].object.get("cursor").?.object.get("event_index").?.integer);
    try std.testing.expectEqualStrings("Use staging cluster only", failed_tr.events[failed_idx].text);
    try std.testing.expect(std.mem.indexOf(u8, failed_handoff.evidence, "Retry timeout") == null);

    const asst_only_ref = try store.createJob(.{ .title = "Assistant only", .goal = "Audit" });
    defer asst_only_ref.deinit(allocator);
    const ao_r = try store.steerAs(asst_only_ref.id, "Assistant only instruction", .assistant);
    defer ao_r.deinit(allocator);

    const ao_work = (try store.claimNextQueued()).?;
    defer ao_work.deinit(allocator);
    try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(ao_work.id, ao_work.rev, .{ .finish = "Clean." }));

    const ao_tr = (try store.snapshotTranscript(asst_only_ref.id)).?;
    defer ao_tr.deinit(allocator);

    const ao_handoff = (try store.claimReadyHandoff(allocator, .{ .id = asst_only_ref.id, .rev = ao_tr.rev })).?;
    defer {
        allocator.free(ao_handoff.evidence);
        allocator.free(ao_handoff.title);
    }
    const parsed_ao = try std.json.parseFromSlice(std.json.Value, allocator, ao_handoff.evidence, .{});
    defer parsed_ao.deinit();
    try std.testing.expect(parsed_ao.value.object.get("user_steers") == null);

    const parent_ref = try store.createJob(.{ .title = "Parent job", .goal = "Coordinate" });
    defer parent_ref.deinit(allocator);
    const parent_work = (try store.claimNextQueued()).?;
    defer parent_work.deinit(allocator);
    try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(parent_work.id, parent_work.rev, .{
        .split = &.{.{ .title = "Child task", .goal = "Inspect module" }},
    }));

    const child_work = (try store.claimNextQueued()).?;
    defer child_work.deinit(allocator);
    const c_asst = try store.steerAs(child_work.id, "Assistant child note", .assistant);
    defer c_asst.deinit(allocator);
    const c_user = try store.steerAs(child_work.id, "Check error handling path", .user);
    defer c_user.deinit(allocator);

    const child_tr_mid = (try store.snapshotTranscript(child_work.id)).?;
    defer child_tr_mid.deinit(allocator);
    var user_steer_idx: ?usize = null;
    for (child_tr_mid.events) |ev| {
        if (ev.kind == .steer_sent and ev.actor == .user) user_steer_idx = ev.event_index;
    }
    try std.testing.expect(user_steer_idx != null);

    try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(child_work.id, c_user.rev, .{ .finish = "Checked." }));

    const parent_tr = (try store.snapshotTranscript(parent_ref.id)).?;
    defer parent_tr.deinit(allocator);
    var delivered_text: ?[]const u8 = null;
    for (parent_tr.events) |ev| {
        if (ev.kind == .child_delivered) delivered_text = ev.text;
    }
    try std.testing.expect(delivered_text != null);
    const expected_child_ref = try std.fmt.allocPrint(allocator, "{s}#event:{d}", .{ child_work.id, user_steer_idx.? });
    defer allocator.free(expected_child_ref);
    try std.testing.expect(std.mem.indexOf(u8, delivered_text.?, expected_child_ref) != null);
    try std.testing.expect(std.mem.indexOf(u8, delivered_text.?, "Check error handling path") != null);
    try std.testing.expect(std.mem.indexOf(u8, delivered_text.?, "Assistant child note") == null);
}

test "refreshObserver transactional incremental tail leaves observer untouched on malformed multi-line append" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try Store.open(allocator, io, tmp.dir);
    defer writer.deinit();

    const job1 = try writer.createJob(.{
        .title = "Base job",
        .goal = "Must stay intact on corrupt incremental tail",
    });
    defer job1.deinit(allocator);

    const len_after_job1 = (try tmp.dir.statFile(io, store_file_name, .{})).size;
    try std.testing.expect(len_after_job1 > 0);

    var observer = try Store.openObserver(allocator, io, tmp.dir);
    defer observer.deinit();
    const version_before = observer.currentVersion();
    const next_id_before = observer.next_numeric_id;
    try std.testing.expectEqual(@as(usize, 1), observer.jobs.items.len);

    const job2 = try writer.createJob(.{
        .title = "Committed before corrupt line",
        .goal = "Should not leak into observer on failed multi-line tail",
    });
    defer job2.deinit(allocator);
    const claimed = (try writer.claimNextQueued()).?;
    defer claimed.deinit(allocator);

    const len_after_valid_lines = (try tmp.dir.statFile(io, store_file_name, .{})).size;
    try std.testing.expect(len_after_valid_lines > len_after_job1);
    {
        const f = try tmp.dir.openFile(io, store_file_name, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "{not-valid-json\n", len_after_valid_lines);
        try f.sync(io);
    }

    try std.testing.expectError(error.CorruptDelegationStore, observer.refreshObserver());
    try std.testing.expectEqual(@as(usize, 1), observer.jobs.items.len);
    try std.testing.expectEqual(len_after_job1, observer.replayed_length);
    try std.testing.expectEqual(version_before, observer.currentVersion());
    try std.testing.expectEqual(next_id_before, observer.next_numeric_id);
    try std.testing.expect((try observer.snapshotTranscript(job2.id)) == null);
    const snap1 = (try observer.snapshotTranscript(job1.id)).?;
    defer snap1.deinit(allocator);
    try std.testing.expectEqual(JobState.queued, snap1.state);

    {
        const f = try tmp.dir.openFile(io, store_file_name, .{ .mode = .read_write });
        defer f.close(io);
        try f.setLength(io, len_after_job1);
        try f.sync(io);
    }
    try std.testing.expect(!(try observer.refreshObserver()));
    try std.testing.expectEqual(@as(usize, 1), observer.jobs.items.len);
    const snap1_after_rollback = (try observer.snapshotTranscript(job1.id)).?;
    defer snap1_after_rollback.deinit(allocator);
    try std.testing.expectEqual(JobState.queued, snap1_after_rollback.state);
}

test "StoreMode distinguishes memory, owner health, and observer and recovers from journal write fault" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var mem = Store.initInMemory(allocator, io);
    defer mem.deinit();
    try std.testing.expectEqual(StoreMode.memory, mem.storeMode());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var owner = try Store.open(allocator, io, tmp.dir);
    defer owner.deinit();
    try std.testing.expectEqual(StoreMode{ .owner = .healthy }, owner.storeMode());

    var observer = try Store.openObserver(allocator, io, tmp.dir);
    defer observer.deinit();
    try std.testing.expectEqual(StoreMode.observer, observer.storeMode());
    try std.testing.expectError(error.AssistantReadOnly, observer.recoverJournalWriteFault());

    const first = try owner.createJob(.{ .title = "Before fault", .goal = "Persist cleanly" });
    defer first.deinit(allocator);
    const clean_len = (try tmp.dir.statFile(io, store_file_name, .{})).size;

    {
        const f = try tmp.dir.openFile(io, store_file_name, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "{\"record\":\"partial_torn_tail", clean_len);
        try f.sync(io);
    }

    owner.journal_write_failed = true;
    try std.testing.expectEqual(StoreMode{ .owner = .write_faulted }, owner.storeMode());
    try std.testing.expectError(error.JournalUnavailable, owner.createJob(.{ .title = "Blocked", .goal = "Should fail" }));

    try std.testing.expect(try owner.recoverJournalWriteFault());
    try std.testing.expectEqual(StoreMode{ .owner = .healthy }, owner.storeMode());
    try std.testing.expect(!(try owner.recoverJournalWriteFault()));
    try std.testing.expectEqual(clean_len, (try tmp.dir.statFile(io, store_file_name, .{})).size);

    const after = try owner.createJob(.{ .title = "After recovery", .goal = "Commits cleanly" });
    defer after.deinit(allocator);
    try std.testing.expect(try observer.refreshObserver());
    const after_snap = (try observer.snapshotTranscript(after.id)).?;
    defer after_snap.deinit(allocator);
    try std.testing.expectEqualStrings("After recovery", after_snap.title);

    owner.releaseSchedulerLock();
    try std.testing.expectEqual(StoreMode.observer, owner.storeMode());
}

test "reconcileOnStartup degrades scheduled job without workflow wake metadata safely" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var created_id: []u8 = &.{};
    defer allocator.free(created_id);
    {
        var store = try Store.openWithClock(allocator, io, tmp.dir, 10_000);
        defer store.deinit();
        const job = try store.createJob(.{
            .title = "Orphaned scheduled record",
            .goal = "Ensure startup reconciliation does not panic when wake metadata is absent",
        });
        defer job.deinit(allocator);
        created_id = try allocator.dupe(u8, job.id);

        const encoded = try record_codec.encodeLine(allocator, .{
            .schema = schema_version,
            .record = "job_state",
            .id = job.id,
            .state = "scheduled",
            .rev = @as(u64, 0),
            .ack_rev = @as(u64, 0),
            .turns = @as(u32, 0),
            .runtime_ms = @as(i64, 0),
            .updated_at_ms = @as(i64, 12_000),
            .last_contact_ms = @as(i64, 12_000),
        });
        defer allocator.free(encoded.line);

        const f = try tmp.dir.openFile(io, store_file_name, .{ .mode = .read_write });
        defer f.close(io);
        const end_pos = try f.length(io);
        try f.writePositionalAll(io, encoded.line, end_pos);
        try f.sync(io);
    }

    var reopened = try Store.openWithClock(allocator, io, tmp.dir, 90_000);
    defer reopened.deinit();

    try std.testing.expect(reopened.reconciled_on_open);
    const snap = (try reopened.snapshotTranscript(created_id)).?;
    defer snap.deinit(allocator);
    try std.testing.expectEqual(JobState.paused, snap.state);
    try std.testing.expectEqualStrings("Missing wake metadata", snap.waiting_reason);
    var saw_degrade_status = false;
    for (snap.events) |ev| {
        if (ev.kind == .status and std.mem.indexOf(u8, ev.text, "missing wake metadata") != null) {
            saw_degrade_status = true;
            break;
        }
    }
    try std.testing.expect(saw_degrade_status);

    const tick = try reopened.evaluateWakes();
    try std.testing.expect(!tick.changed);
    const AcceptAll = struct {
        fn accept(_: *anyopaque, _: []const u8, _: isolation.Boundary.Spec) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    try std.testing.expect((try reopened.claimDueWatch(.{ .ctx = &dummy, .accept = AcceptAll.accept })) == null);
}

test "JobRecord NeedsYouReason classifies question, overdue wake, and cap blocker transitions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var store = Store.initInMemory(allocator, io);
    defer store.deinit();
    store.now_ms_override = 10_000;

    const q_job = try store.createJob(.{ .title = "Question job", .goal = "Need user decision" });
    defer q_job.deinit(allocator);
    const q_work = (try store.claimNextQueued()).?;
    defer q_work.deinit(allocator);
    try std.testing.expectEqual(StepApplyResult.applied, try store.applyStepOutcome(q_work.id, q_work.rev, .{
        .question_with_choices = .{
            .text = "Deploy to staging?",
            .choices = &.{ "Yes", "No" },
        },
    }));

    const q_idx = store.findJobIndexLocked(q_job.id).?;
    const q_reason = store.jobs.items[q_idx].needsYouReason().?;
    try std.testing.expect(q_reason == .question);
    try std.testing.expectEqualStrings("Deploy to staging?", q_reason.question);
    try std.testing.expectEqual(@as(?WorkObligation, .answer), Store.workObligation(&store.jobs.items[q_idx]));
    try std.testing.expect(store.jobs.items[q_idx].phase() == .needs_you);

    const ans = try store.answer(q_job.id, "Yes");
    defer ans.deinit(allocator);
    try std.testing.expectEqual(JobState.queued, store.jobs.items[q_idx].state);
    try std.testing.expect(store.jobs.items[q_idx].needsYouReason() == null);
    try std.testing.expectEqual(@as(usize, 0), store.jobs.items[q_idx].question_choices.len);

    const wake_job = try store.createJob(.{
        .title = "Overdue wake job",
        .goal = "Check overdue and snooze transitions",
        .workflow = .{
            .attention = .ambient,
            .wake = .{
                .target = .worker,
                .missed_policy = .ask,
                .trigger = .{ .run_after_ms = 20_000 },
            },
            .caps = .{ .max_reschedules = 1 },
        },
    });
    defer wake_job.deinit(allocator);
    const w_idx = store.findJobIndexLocked(wake_job.id).?;
    try std.testing.expect(store.jobs.items[w_idx].isArmedWake());
    try std.testing.expect(try store.recordWorkflowEvent(wake_job.id, 0, .{ .wake_overdue = .{ .overdue_ms = 90_000 } }));
    try std.testing.expect(store.jobs.items[w_idx].isOverdueWake());
    try std.testing.expectEqual(NeedsYouReason{ .overdue_wake = 90_000 }, store.jobs.items[w_idx].needsYouReason().?);
    try std.testing.expectEqual(@as(?WorkObligation, .overdue_wake), Store.workObligation(&store.jobs.items[w_idx]));
    try std.testing.expectEqual(AttentionTier.interrupting, store.jobs.items[w_idx].workflow.attention);
    try std.testing.expectError(error.NoPendingDecision, store.answer(wake_job.id, "not a question"));

    const snoozed = try store.controlWakeUpdate(wake_job.id, null, .{ .snooze = 30_000 }, null);
    defer allocator.free(snoozed.id);
    try std.testing.expectEqual(JobState.scheduled, snoozed.state);
    try std.testing.expect(store.jobs.items[w_idx].isArmedWake());
    try std.testing.expect(store.jobs.items[w_idx].overdue_ms == null);
    try std.testing.expectEqual(AttentionTier.ambient, store.jobs.items[w_idx].workflow.attention);

    try store.escalateCapLocked(wake_job.id, .reschedules, .{
        .caps = .{ .max_reschedules = 1 },
        .reschedules = 1,
        .iterations = 0,
        .runtime_ms = 0,
    }, 15_000, "Cap reached");
    try std.testing.expectEqual(NeedsYouReason{ .cap_blocked = .reschedules }, store.jobs.items[w_idx].needsYouReason().?);
    try std.testing.expectEqual(@as(?WorkObligation, .failure), Store.workObligation(&store.jobs.items[w_idx]));
    try std.testing.expectError(error.NoPendingDecision, store.answer(wake_job.id, "still blocked"));

    const handle_job = try store.createJob(.{ .title = "Handle transition", .goal = "Verify settled_order on markHandled" });
    defer handle_job.deinit(allocator);
    const h_idx = store.findJobIndexLocked(handle_job.id).?;
    store.setJobStateLocked(&store.jobs.items[h_idx], .paused, 20_000);
    try std.testing.expect(store.jobs.items[h_idx].settled_order == null);
    try std.testing.expect(try store.markHandled(handle_job.id));
    try std.testing.expectEqual(JobState.handled, store.jobs.items[h_idx].state);
    try std.testing.expect(store.jobs.items[h_idx].settled_order != null);
    try std.testing.expect(store.jobs.items[h_idx].handled_at_ms != null);
    try std.testing.expect(store.jobs.items[h_idx].announced);
    try std.testing.expect(store.jobs.items[h_idx].phase() == .handled);
}

test "silent keepalive heartbeats and model reply records do not bump store work version" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.open(allocator, io, tmp.dir);
    defer store.deinit();
    store.now_ms_override = 1000;

    const ref = try store.createJob(.{ .title = "Heartbeat version test", .goal = "Keepalive should not spam work_update" });
    defer ref.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);

    const v0 = store.currentVersion();
    store.now_ms_override = 2000;
    try std.testing.expect(try store.heartbeat(ref.id, null));
    try std.testing.expectEqual(v0, store.currentVersion());

    store.now_ms_override = 3000;
    try std.testing.expect(try store.recordModelReply(ref.id, .{
        .model = "gemini-4-neon",
        .stop_reason = "tool_calls",
        .prompt_tokens = 1200,
        .completion_tokens = 200,
        .reasoning_tokens = null,
        .text_bytes = 0,
        .reasoning_bytes = 0,
        .tool_calls = 1,
        .duration_ms = 500,
    }));
    try std.testing.expectEqual(v0, store.currentVersion());

    store.now_ms_override = 4000;
    try std.testing.expect(try store.heartbeat(ref.id, "Running unit tests"));
    const v1 = store.currentVersion();
    try std.testing.expect(v1 > v0);

    store.now_ms_override = 5000;
    try std.testing.expect(try store.heartbeat(ref.id, "Running unit tests"));
    try std.testing.expectEqual(v1, store.currentVersion());
}
