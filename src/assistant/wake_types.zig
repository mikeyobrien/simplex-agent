const std = @import("std");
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
    evidence_only: bool = false,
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

pub const MissedPolicy = enum { ask, fire_once, drop };
pub const WakeTrigger = struct {
    pub const min_every_ms: i64 = 5_000;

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
    every_ms: ?i64 = null,
    cron: ?[]const u8 = null,
    barrier: ?BarrierSpec = null,
    watch: ?WatchProbeSpec = null,
    fresh_context: bool = false,

    pub fn isRecurring(self: WakeTrigger) bool {
        return self.every_ms != null or self.cron != null;
    }
};

pub const WakeSpec = struct {
    trigger: WakeTrigger = .{},
    target: WakeTarget = .worker,
    missed_policy: MissedPolicy = .ask,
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
    report_to_main: bool = false,
    attention: AttentionTier = .ambient,
    authority: WakeAuthority = .advisory,
    handoff_packet: ?HandoffPacket = null,
    caps: ?RunawayCaps = null,
    gates: []const GateSpec = &.{},
    max_gate_retries: u32 = 3,
    expect: ?@import("isolation.zig").DeliveryRequirement = null,

    pub fn clone(self: WorkflowSpec, allocator: Allocator) Allocator.Error!WorkflowSpec {
        return cloneValue(self, allocator);
    }

    pub fn deinit(self: WorkflowSpec, allocator: Allocator) void {
        freeValue(self, allocator);
    }
};

pub const WakeDisposition = enum { run_now, snooze, drop, cap_tripped, expired, skip_overlap, skip_missed };
pub const CapKind = enum { reschedules, iterations, runtime, expiry };

pub const WatchMatch = enum { watch_expect_exit, watch_exit_changed, watch_output_changed };

pub const WorkflowEvent = union(enum) {
    wake_fired: struct {
        reason: []const u8,
        dependency_id: ?[]const u8 = null,
        dependency_outcomes: []const []const u8 = &.{},
        watch_evidence: ?[]const u8 = null,
        child_id: ?[]const u8 = null,
        next_run_after_ms: ?i64 = null,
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
