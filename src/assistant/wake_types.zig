const std = @import("std");
const isolation = @import("isolation.zig");
const ReasoningEffort = @import("../providers/provider.zig").ReasoningEffort;
const Allocator = std.mem.Allocator;

pub const WakeTarget = enum { worker, main };
pub const AttentionTier = enum { ambient, interrupting };
pub const WakeAuthority = enum { user_direct, advisory, preauthorized };
pub const WorkObligation = enum { answer, review, failure, overdue_wake };

pub const HandoffPacket = struct {
    goal: []const u8,
    context: ?[]const u8 = null,
    refs: []const []const u8 = &.{},
    stop_condition: []const u8 = "",
    state_file: ?[]const u8 = null,
    parent_id: ?[]const u8 = null,
    lineage_root_id: ?[]const u8 = null,
    origin_session_id: ?[]const u8 = null,
    origin_event_offset: ?u64 = null,

    pub fn clone(self: HandoffPacket, allocator: Allocator) Allocator.Error!HandoffPacket {
        return cloneValue(self, allocator);
    }

    pub fn deinit(self: HandoffPacket, allocator: Allocator) void {
        freeValue(self, allocator);
    }
};

pub const BarrierSpec = struct {
    after: []const []const u8,
    mode: enum { all, any } = .all,
    on_dependency_failed: enum { wake, cancel } = .wake,
};

pub const WatchProbeSpec = struct {
    cmd: []const u8,
    interval_ms: i64,
    timeout_ms: i64,
    on_change_only: bool = true,
    expect_exit: ?i32 = null,
    probe_timeout_ms: u64 = 15_000,

    pub const min_interval_ms = 5_000;
};

pub const GateSpec = struct {
    name: []const u8,
    cmd: []const u8,
    timeout_ms: u64 = 120_000,
    on_fail: []const u8 = "",
    required: bool = true,
};

pub fn validateGates(specs: []const GateSpec) !void {
    if (specs.len > 16) return error.InvalidGateSpec;
    for (specs) |gate| {
        if (gate.name.len == 0 or gate.name.len > 128 or std.mem.trim(u8, gate.cmd, " \t\r\n").len == 0 or
            gate.cmd.len > 4096 or std.mem.indexOfScalar(u8, gate.cmd, 0) != null or gate.timeout_ms == 0 or
            gate.timeout_ms > 86_400_000 or gate.on_fail.len > 4096) return error.InvalidGateSpec;
    }
}

pub const SoakLadder = struct {
    rungs: []const Rung,

    pub const Rung = struct {
        in_ms: i64,
        title: ?[]const u8 = null,
        goal: []const u8,
        watch: ?WatchProbeSpec = null,
        gates: []const GateSpec = &.{},
    };

    pub const Ref = struct {
        group_id: []const u8,
        rung_index: u32,
        rung_count: u32,
    };
};

pub const IdlePolicy = enum { any, when_idle, when_active };
pub const MissedPolicy = enum { ask, fire_once, drop };
pub const WakeTrigger = struct {
    pub const Timer = union(enum) {
        in_ms: i64,
        at_ms: i64,

        pub fn runAfterMs(self: Timer, now_ms: i64) error{InvalidWakeDelay}!i64 {
            return switch (self) {
                .in_ms => |delay| if (delay < 0) error.InvalidWakeDelay else now_ms +| delay,
                .at_ms => |timestamp| timestamp,
            };
        }
    };

    run_after_ms: ?i64 = null,
    barrier: ?BarrierSpec = null,
    watch: ?WatchProbeSpec = null,
    fresh_context: bool = false,
    soft_deadline_ms: ?i64 = null,
    ladder: ?SoakLadder.Ref = null,
    idle_policy: IdlePolicy = .any,
    idle_for_ms: ?i64 = null,
    max_defer_ms: ?i64 = null,
};

pub const WakeSpec = struct {
    trigger: WakeTrigger = .{},
    target: WakeTarget = .worker,
    missed_policy: MissedPolicy = .ask,
};

pub const HatSpec = struct {
    id: []const u8,
    name: []const u8,
    triggers: []const []const u8,
    publishes: []const []const u8,
    default_publishes: ?[]const u8 = null,
    instructions: []const u8 = "",
    skill: ?[]const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?ReasoningEffort = null,
    isolation: isolation.Boundary.Spec = .{ .kind = .readonly },
    gates: []const GateSpec = &.{},
    fresh_context: bool = true,
    max_iterations: u32 = 4,

    pub fn canPublish(self: HatSpec, event: []const u8) bool {
        for (self.publishes) |allowed| if (std.mem.eql(u8, allowed, event)) return true;
        return false;
    }

    pub fn defaultEvent(self: HatSpec) ?[]const u8 {
        return self.default_publishes orelse if (self.publishes.len == 1) self.publishes[0] else null;
    }
};

pub const LoopSpec = struct {
    preset: ?[]const u8 = null,
    start_event: []const u8 = "loop.start",
    completion_event: []const u8 = "LOOP_COMPLETE",
    state_file: []const u8,
    hats: []const HatSpec,
    max_iterations: u32 = 12,
    max_runtime_ms: ?i64 = null,
    soft_deadline_ms: ?i64 = null,

    pub fn route(self: LoopSpec, event: []const u8) ?HatSpec {
        for (self.hats) |hat| {
            for (hat.triggers) |trigger| if (std.mem.eql(u8, trigger, event)) return hat;
        }
        return null;
    }

    pub fn findHat(self: LoopSpec, id: []const u8) ?HatSpec {
        for (self.hats) |hat| if (std.mem.eql(u8, hat.id, id)) return hat;
        return null;
    }

    pub fn mutableBoundary(self: LoopSpec) isolation.Boundary.Spec {
        for (self.hats) |hat| if (hat.isolation.kind != .readonly) return hat.isolation;
        return .{ .kind = .readonly };
    }

    pub fn validate(self: LoopSpec) !void {
        if (self.hats.len == 0 or self.hats.len > 32 or self.max_iterations == 0 or self.max_iterations > 50) return error.InvalidLoopLimits;
        if (self.max_runtime_ms) |limit| if (limit <= 0) return error.InvalidLoopLimits;
        if (!validEvent(self.start_event) or !validEvent(self.completion_event) or
            std.mem.eql(u8, self.start_event, self.completion_event) or self.route(self.start_event) == null or
            self.route(self.completion_event) != null) return error.InvalidLoopRouting;
        if (self.state_file.len != 0) {
            if (self.state_file.len > 1024 or std.fs.path.isAbsolute(self.state_file)) return error.InvalidLoopStateFile;
            var path = std.mem.splitScalar(u8, self.state_file, '/');
            while (path.next()) |part| {
                if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidLoopStateFile;
                for (part) |byte| if (std.ascii.isControl(byte) or byte == '\\') return error.InvalidLoopStateFile;
            }
        }
        const boundary = self.mutableBoundary();
        var can_complete = false;
        for (self.hats, 0..) |hat, index| {
            if (!validEvent(hat.id) or hat.name.len == 0 or hat.name.len > 80 or hat.max_iterations == 0 or
                hat.triggers.len == 0 or hat.triggers.len > 32 or hat.publishes.len == 0 or hat.publishes.len > 32) return error.InvalidHat;
            for (hat.name) |byte| if (std.ascii.isControl(byte)) return error.InvalidHat;
            if (hat.isolation.kind != .readonly and hat.isolation.kind != .worktree and hat.isolation.kind != .container and hat.isolation.kind != .remote) return error.InvalidLoopBoundary;
            if (!hat.isolation.valid() or (hat.isolation.kind != .readonly and
                (hat.isolation.kind != boundary.kind or !std.mem.eql(u8, hat.isolation.profile orelse "", boundary.profile orelse "")))) return error.ConflictingLoopBoundaries;
            for (self.hats[0..index]) |previous| if (std.mem.eql(u8, hat.id, previous.id)) return error.DuplicateHat;
            for (hat.triggers, 0..) |event, trigger_index| {
                if (!validEvent(event) or !std.mem.eql(u8, self.route(event).?.id, hat.id)) return error.InvalidLoopRouting;
                for (hat.triggers[0..trigger_index]) |previous| if (std.mem.eql(u8, previous, event)) return error.InvalidLoopRouting;
            }
            for (hat.publishes, 0..) |event, event_index| {
                if (!validEvent(event)) return error.InvalidLoopRouting;
                if (std.mem.eql(u8, self.completion_event, event)) {
                    can_complete = true;
                } else if (self.route(event) == null) return error.InvalidLoopRouting;
                for (hat.publishes[0..event_index]) |previous| if (std.mem.eql(u8, previous, event)) return error.InvalidLoopRouting;
            }
            if (hat.default_publishes) |event| if (!hat.canPublish(event)) return error.InvalidLoopRouting;
            try validateGates(hat.gates);
            if (hat.isolation.kind == .readonly and hat.gates.len != 0) return error.ReadonlyLoopGates;
        }
        if (!can_complete) return error.InvalidLoopRouting;
    }

    fn validEvent(event: []const u8) bool {
        if (event.len == 0 or event.len > 96) return false;
        for (event) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.' and byte != ':') return false;
        return true;
    }
};

pub const RunawayCaps = struct {
    max_reschedules: u32 = 8,
    max_iterations: u32 = 12,
    max_runtime_ms: ?i64 = null,
    expires_at_ms: ?i64 = null,

    pub fn tighten(self: RunawayCaps, other: RunawayCaps) RunawayCaps {
        return .{
            .max_reschedules = @min(self.max_reschedules, other.max_reschedules),
            .max_iterations = @min(self.max_iterations, other.max_iterations),
            .max_runtime_ms = tightenOpt(self.max_runtime_ms, other.max_runtime_ms),
            .expires_at_ms = tightenOpt(self.expires_at_ms, other.expires_at_ms),
        };
    }

    pub fn tightenOpt(a: ?i64, b: ?i64) ?i64 {
        return if (a) |va| if (b) |vb| @min(va, vb) else va else b;
    }
};

pub const WorkflowSpec = struct {
    wake: ?WakeSpec = null,
    attention: AttentionTier = .ambient,
    authority: WakeAuthority = .advisory,
    handoff_packet: ?HandoffPacket = null,
    caps: ?RunawayCaps = null,
    gates: []const GateSpec = &.{},
    max_gate_retries: u32 = 3,
    soft_deadline_ms: ?i64 = null,
    loop_spec: ?LoopSpec = null,
    soak_ladder: ?SoakLadder = null,

    pub fn clone(self: WorkflowSpec, allocator: Allocator) Allocator.Error!WorkflowSpec {
        return cloneValue(self, allocator);
    }

    pub fn deinit(self: WorkflowSpec, allocator: Allocator) void {
        freeValue(self, allocator);
    }
};

pub const WakeDisposition = enum { run_now, snooze, drop, ladder_cancelled, cap_tripped, expired };
pub const CapKind = enum { reschedules, iterations, runtime, expiry };

pub const WatchMatch = enum { watch_expect_exit, watch_exit_changed, watch_output_changed };

pub const WorkflowEvent = union(enum) {
    wake_fired: struct {
        reason: []const u8,
        dependency_id: ?[]const u8 = null,
        dependency_outcomes: []const []const u8 = &.{},
        watch_evidence: ?[]const u8 = null,
    },
    wake_probe: struct {
        exit_code: ?i32 = null,
        output_hash: ?[]const u8 = null,
        changed: bool = false,
        blob_path: ?[]const u8 = null,
        next_probe_ms: i64,
        timed_out: bool = false,
        stderr_blob_path: ?[]const u8 = null,
        probe_count: u64 = 0,
        started_at_ms: ?i64 = null,
        execution_error: ?[]const u8 = null,
        evidence: ?[]const u8 = null,
        match: ?WatchMatch = null,
    },
    wake_disposition: struct {
        action: WakeDisposition,
        reason: []const u8 = "",
        run_after_ms: ?i64 = null,
        cap: ?CapKind = null,
        ladder_alert: bool = false,
    },
    wake_snoozed: struct { run_after_ms: i64 },
    wake_overdue: struct { overdue_ms: i64 },
    gate_evaluated: struct {
        gate_name: []const u8,
        exit_code: ?i32,
        duration_ms: u64,
        passed: bool,
        retry_index: u32,
        summary: []const u8,
        blob_path: ?[]const u8 = null,
        stderr_blob_path: ?[]const u8 = null,
        stdout_preview: []const u8 = "",
        stderr_preview: []const u8 = "",
        required: bool = true,
        timed_out: bool = false,
        execution_error: ?[]const u8 = null,
    },
    gate_retry: struct {
        retry_index: u32,
        feedback: []const u8 = "",
    },
    hat_transition: struct {
        from_hat: ?[]const u8 = null,
        to_hat: ?[]const u8 = null,
        event: []const u8,
        iteration: u32,
        child_job_id: ?[]const u8 = null,
        summary: ?[]const u8 = null,
        artifacts: []const []const u8 = &.{},
        result: ?isolation.Result = null,
    },
    soft_budget_warned: struct { elapsed_ms: u64, soft_deadline_ms: u64 },

    pub fn clone(self: WorkflowEvent, allocator: Allocator) Allocator.Error!WorkflowEvent {
        return cloneValue(self, allocator);
    }

    pub fn deinit(self: WorkflowEvent, allocator: Allocator) void {
        freeValue(self, allocator);
    }
};

fn cloneValue(value: anytype, allocator: Allocator) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .pointer => |ptr| {
            if (ptr.size != .slice or !ptr.attrs.@"const") @compileError("expected an immutable schema slice");
            if (ptr.child == u8) return allocator.dupe(u8, value);
            const items = try allocator.alloc(ptr.child, value.len);
            var copied: usize = 0;
            errdefer {
                for (items[0..copied]) |item| freeValue(item, allocator);
                allocator.free(items);
            }
            for (value, items) |src, *dst| {
                dst.* = try cloneValue(src, allocator);
                copied += 1;
            }
            return items;
        },
        .optional => return if (value) |inner| try cloneValue(inner, allocator) else null,
        .@"struct" => |info| {
            var result: T = undefined;
            inline for (info.field_names, 0..) |field, i| {
                @field(result, field) = cloneValue(@field(value, field), allocator) catch |err| {
                    inline for (info.field_names[0..i]) |previous| freeValue(@field(result, previous), allocator);
                    return err;
                };
            }
            return result;
        },
        .@"union" => switch (value) {
            inline else => |inner, tag| return @unionInit(T, @tagName(tag), try cloneValue(inner, allocator)),
        },
        .bool, .int, .@"enum" => return value,
        else => @compileError("unsupported workflow schema type"),
    }
}

fn freeValue(value: anytype, allocator: Allocator) void {
    switch (@typeInfo(@TypeOf(value))) {
        .pointer => |ptr| {
            if (ptr.child != u8) for (value) |item| freeValue(item, allocator);
            allocator.free(value);
        },
        .optional => if (value) |inner| freeValue(inner, allocator),
        .@"struct" => |info| inline for (info.field_names) |field| freeValue(@field(value, field), allocator),
        .@"union" => switch (value) {
            inline else => |inner| freeValue(inner, allocator),
        },
        .bool, .int, .@"enum" => {},
        else => @compileError("unsupported workflow schema type"),
    }
}
