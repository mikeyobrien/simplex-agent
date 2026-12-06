const std = @import("std");
const types = @import("wake_types.zig");
const codemode = @import("../agent/codemode.zig");
const ReasoningEffort = @import("../providers/provider.zig").ReasoningEffort;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

pub const Error = error{ OutOfMemory, InvalidWorkflowOptions, InvalidWakeTime, InvalidWatchProbe, InvalidLineageCaps, InvalidGateSpec, InvalidIsolation };

const max_gates = 16;
const default_gate_timeout_ms: u64 = 120_000;
const max_refs = 32;
const max_ref_bytes = 2048;
const max_stop_condition_bytes = 4096;
const max_state_file_bytes = 1024;
const max_cmd_bytes = 4096;
const default_probe_timeout_ms: u64 = 15_000;
const ms_per_day: i64 = 86_400_000;
const max_probe_timeout_ms: u64 = ms_per_day;
const max_ladder_rungs = 8;
const max_reschedules: u32 = 64;
const max_iterations: u32 = 50;
const max_hats = 32;
const default_hat_max_iterations: u32 = 4;
const max_epoch_ms: i64 = 253_402_300_799_999;

fn parse(comptime T: type, arena: Allocator, value: Value) Error!T {
    try checkShape(T, value);
    return std.json.parseFromValueLeaky(T, arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidWorkflowOptions,
    };
}

fn checkShape(comptime T: type, value: Value) Error!void {
    switch (@typeInfo(T)) {
        .optional => |info| if (value != .null) try checkShape(info.child, value),
        .bool => if (value != .bool) return error.InvalidWorkflowOptions,
        .int => if (value != .integer) return error.InvalidWorkflowOptions,
        .@"enum" => if (value != .string) return error.InvalidWorkflowOptions,
        .pointer => |info| if (info.child == u8) {
            if (value != .string) return error.InvalidWorkflowOptions;
        } else {
            if (value != .array) return error.InvalidWorkflowOptions;
            for (value.array.items) |item| try checkShape(info.child, item);
        },
        .@"struct" => |info| {
            if (T == Value) return;
            if (value != .object) return error.InvalidWorkflowOptions;
            inline for (info.field_names, info.field_types) |name, Field| {
                if (value.object.get(name)) |entry| try checkShape(Field, entry);
            }
        },
        .@"union" => if (T != Value) @compileError("unsupported workflow option"),
        else => @compileError("unsupported workflow option"),
    }
}

fn exclusiveAlias(comptime T: type, camel: ?T, snake: ?T, comptime conflict_err: Error) Error!?T {
    if (camel != null and snake != null) return conflict_err;
    return camel orelse snake;
}

pub fn checkKeys(obj: Object, allowed: []const []const u8) Error!void {
    for (obj.keys()) |key| {
        for (allowed) |name| {
            if (std.mem.eql(u8, key, name)) break;
        } else return error.InvalidWorkflowOptions;
    }
}

pub fn field(comptime T: type, arena: Allocator, obj: Object, name: []const u8) Error!?T {
    return if (obj.get(name)) |value| try parse(T, arena, value) else null;
}

const Gate = struct {
    name: []const u8,
    cmd: []const u8,
    timeoutMs: ?u64 = null,
    timeout_ms: ?u64 = null,
    onFail: ?[]const u8 = null,
    on_fail: ?[]const u8 = null,
    required: bool = true,
};

pub fn gates(arena: Allocator, obj: Object, name: []const u8) Error!?[]const types.GateSpec {
    return if (obj.get(name)) |value| try parseGates(arena, value) else null;
}

fn parseGates(arena: Allocator, value: Value) Error![]const types.GateSpec {
    if (value != .array or value.array.items.len > max_gates) return error.InvalidGateSpec;
    const specs = try arena.alloc(types.GateSpec, value.array.items.len);
    for (specs, value.array.items) |*spec, item| {
        const input = try parse(Gate, arena, item);
        spec.* = .{
            .name = input.name,
            .cmd = input.cmd,
            .timeout_ms = (try exclusiveAlias(u64, input.timeoutMs, input.timeout_ms, error.InvalidGateSpec)) orelse default_gate_timeout_ms,
            .on_fail = (try exclusiveAlias([]const u8, input.onFail, input.on_fail, error.InvalidGateSpec)) orelse "",
            .required = input.required,
        };
    }
    try types.validateGates(specs);
    return specs;
}

pub fn packet(arena: Allocator, value: Value, goal: []const u8) Error!types.HandoffPacket {
    const input = try parse(struct {
        refs: []const []const u8 = &.{},
        stopCondition: []const u8 = "",
        stateFile: ?[]const u8 = null,
        parentId: ?[]const u8 = null,
    }, arena, value);
    return makePacket(goal, input.refs, input.stopCondition, input.stateFile, input.parentId);
}

pub fn makePacket(goal: []const u8, refs: []const []const u8, stop: []const u8, path: ?[]const u8, parent: ?[]const u8) Error!types.HandoffPacket {
    if (refs.len > max_refs or stop.len > max_stop_condition_bytes) return error.InvalidWorkflowOptions;
    for (refs) |ref| if (!nonempty(ref) or ref.len > max_ref_bytes) return error.InvalidWorkflowOptions;
    if (path) |p| if (!nonempty(p) or p.len > max_state_file_bytes) return error.InvalidWorkflowOptions;
    if (parent) |id| if (!nonempty(id)) return error.InvalidWorkflowOptions;
    return .{ .goal = goal, .refs = refs, .stop_condition = stop, .state_file = path, .parent_id = parent };
}

pub fn nonempty(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len != 0 and std.mem.indexOfScalar(u8, text, 0) == null;
}

pub fn watch(arena: Allocator, value: Value) Error!types.WatchProbeSpec {
    const input = try parse(struct {
        cmd: []const u8,
        intervalMs: i64,
        timeoutMs: i64,
        onChangeOnly: bool = true,
        expectExit: ?i32 = null,
        probeTimeoutMs: u64 = default_probe_timeout_ms,
    }, arena, value);
    if (!nonempty(input.cmd) or input.cmd.len > max_cmd_bytes or input.intervalMs < types.WatchProbeSpec.min_interval_ms or
        input.timeoutMs <= 0 or input.timeoutMs > max_epoch_ms or
        input.probeTimeoutMs == 0 or input.probeTimeoutMs > max_probe_timeout_ms) return error.InvalidWatchProbe;
    if (input.expectExit) |code| if (code < 0 or code > 255) return error.InvalidWatchProbe;
    return .{
        .cmd = input.cmd,
        .interval_ms = input.intervalMs,
        .timeout_ms = input.timeoutMs,
        .on_change_only = input.onChangeOnly,
        .expect_exit = input.expectExit,
        .probe_timeout_ms = input.probeTimeoutMs,
    };
}

pub fn ladder(arena: Allocator, value: Value) Error!types.SoakLadder {
    if (value != .array or value.array.items.len == 0 or value.array.items.len > max_ladder_rungs) return error.InvalidWorkflowOptions;
    const rungs = try arena.alloc(types.SoakLadder.Rung, value.array.items.len);
    for (rungs, value.array.items) |*rung, item| {
        const input = try parse(struct {
            inMs: i64,
            title: ?[]const u8 = null,
            goal: []const u8,
            when: Value = .null,
            gates: Value = .null,
        }, arena, item);
        if (!nonempty(input.goal)) return error.InvalidWorkflowOptions;
        var probe = if (input.when != .null) try watch(arena, input.when) else null;
        if (probe) |*spec| spec.timeout_ms +|= input.inMs;
        rung.* = .{
            .in_ms = try delay(input.inMs),
            .title = input.title,
            .goal = input.goal,
            .watch = probe,
            .gates = if (input.gates != .null) try parseGates(arena, input.gates) else &.{},
        };
    }
    return .{ .rungs = rungs };
}

pub fn caps(arena: Allocator, value: Value, now_ms: i64, inherited: bool) Error!types.RunawayCaps {
    const input = try parse(struct {
        maxReschedules: ?u32 = null,
        maxIterations: ?u32 = null,
        maxRuntimeMs: ?i64 = null,
        expiresAtMs: ?i64 = null,
    }, arena, value);
    const defaults: types.RunawayCaps = if (inherited) .{ .max_reschedules = max_reschedules, .max_iterations = max_iterations } else .{};
    var result = defaults;
    result.max_reschedules = input.maxReschedules orelse defaults.max_reschedules;
    result.max_iterations = input.maxIterations orelse defaults.max_iterations;
    result.max_runtime_ms = input.maxRuntimeMs orelse defaults.max_runtime_ms;
    result.expires_at_ms = input.expiresAtMs;
    if (result.max_reschedules > max_reschedules or result.max_iterations == 0 or result.max_iterations > max_iterations) return error.InvalidLineageCaps;
    if (result.max_runtime_ms) |ms| if (ms <= 0) return error.InvalidLineageCaps;
    if (result.expires_at_ms) |expiry| if (expiry <= now_ms or expiry > max_epoch_ms) return error.InvalidLineageCaps;
    return result;
}

pub const LoopCaps = struct {
    maxIterations: ?u32 = null,
    maxRuntimeMs: ?i64 = null,
    softDeadlineMs: ?i64 = null,

    pub fn validate(self: LoopCaps) Error!void {
        if (self.maxIterations) |n| if (n == 0 or n > max_iterations) return error.InvalidLineageCaps;
        if (self.maxRuntimeMs) |ms| if (ms <= 0) return error.InvalidLineageCaps;
        if (self.softDeadlineMs) |ms| if (ms <= 0) return error.InvalidLineageCaps;
    }
};

pub fn hats(arena: Allocator, value: Value) Error![]const types.HatSpec {
    if (value != .array or value.array.items.len == 0 or value.array.items.len > max_hats) return error.InvalidWorkflowOptions;
    const specs = try arena.alloc(types.HatSpec, value.array.items.len);
    for (specs, value.array.items) |*spec, item| {
        const input = try parse(struct {
            id: []const u8,
            name: ?[]const u8 = null,
            triggers: []const []const u8,
            publishes: []const []const u8,
            defaultPublishes: ?[]const u8 = null,
            default_publishes: ?[]const u8 = null,
            instructions: []const u8 = "",
            skill: ?[]const u8 = null,
            model: ?[]const u8 = null,
            thinking: ?[]const u8 = null,
            isolation: Value = .null,
            gates: Value = .null,
            freshContext: ?bool = null,
            fresh_context: ?bool = null,
            maxIterations: ?u32 = null,
            max_iterations: ?u32 = null,
        }, arena, item);
        spec.* = .{
            .id = input.id,
            .name = input.name orelse input.id,
            .triggers = input.triggers,
            .publishes = input.publishes,
            .default_publishes = try exclusiveAlias([]const u8, input.defaultPublishes, input.default_publishes, error.InvalidWorkflowOptions),
            .instructions = input.instructions,
            .skill = input.skill,
            .model = input.model,
            .thinking = if (input.thinking) |effort| ReasoningEffort.parse(effort) orelse return error.InvalidWorkflowOptions else null,
            .isolation = if (input.isolation != .null) try codemode.parseDelegationIsolation(input.isolation) else .{ .kind = .readonly },
            .gates = if (input.gates != .null) try parseGates(arena, input.gates) else &.{},
            .fresh_context = (try exclusiveAlias(bool, input.freshContext, input.fresh_context, error.InvalidWorkflowOptions)) orelse true,
            .max_iterations = (try exclusiveAlias(u32, input.maxIterations, input.max_iterations, error.InvalidWorkflowOptions)) orelse default_hat_max_iterations,
        };
    }
    return specs;
}

pub fn delay(ms: i64) Error!i64 {
    if (ms < 0 or ms > max_epoch_ms) return error.InvalidWakeTime;
    return ms;
}

pub fn absoluteTime(value: Value) Error!i64 {
    return switch (value) {
        .integer => |ms| if (ms >= 0 and ms <= max_epoch_ms) ms else error.InvalidWakeTime,
        .string => |text| parseIsoTime(text) orelse error.InvalidWakeTime,
        else => error.InvalidWakeTime,
    };
}

fn digits(text: []const u8) ?u32 {
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(u32, text, 10) catch null;
}

fn daysSinceEpoch(year: u32, month: u32, day: u32) ?i64 {
    if (year < 1970 or month == 0 or month > 12 or day == 0) return null;
    const epoch = std.time.epoch;
    if (day > epoch.getDaysInMonth(@intCast(year), @fromBackingInt(@intCast(month)))) return null;
    var days: i64 = day - 1;
    for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
    for (1..month) |m| days += epoch.getDaysInMonth(@intCast(year), @fromBackingInt(@intCast(m)));
    return days;
}

const IsoTimeTail = struct {
    second: i64 = 0,
    ms: i64 = 0,
    tz: []const u8,
};

fn parseIsoTimeTail(raw: []const u8) ?IsoTimeTail {
    var rest = raw;
    var second: i64 = 0;
    var ms: i64 = 0;
    if (rest[0] == ':') {
        if (rest.len < 4) return null;
        second = digits(rest[1..3]) orelse return null;
        if (second > 59) return null;
        rest = rest[3..];
        if (rest[0] == '.') {
            var end: usize = 1;
            while (end < rest.len and std.ascii.isDigit(rest[end])) : (end += 1) {}
            if (end == 1 or end == rest.len) return null;
            const count: usize = @min(end - 1, 3);
            const scale: [3]u32 = .{ 100, 10, 1 };
            ms = (digits(rest[1..][0..count]) orelse return null) * @as(i64, scale[count - 1]);
            rest = rest[end..];
        }
    }
    return .{ .second = second, .ms = ms, .tz = rest };
}

fn parseIsoOffsetMinutes(tz: []const u8) ?i64 {
    if (tz.len == 1 and (tz[0] == 'Z' or tz[0] == 'z')) return 0;
    if (tz.len != 6 or (tz[0] != '+' and tz[0] != '-') or tz[3] != ':') return null;
    const hours = digits(tz[1..3]) orelse return null;
    const minutes = digits(tz[4..6]) orelse return null;
    if (hours > 23 or minutes > 59) return null;
    const offset: i64 = @intCast(hours * 60 + minutes);
    return if (tz[0] == '-') -offset else offset;
}

fn parseIsoTime(text: []const u8) ?i64 {
    if (text.len < 17 or text[4] != '-' or text[7] != '-' or (text[10] != 'T' and text[10] != 't') or text[13] != ':') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    if (hour > 23 or minute > 59) return null;
    const days = daysSinceEpoch(year, month, day) orelse return null;
    const tail = parseIsoTimeTail(text[16..]) orelse return null;
    const offset = parseIsoOffsetMinutes(tail.tz) orelse return null;
    return (((days * 24 + hour) * 60 + minute - offset) * 60 + tail.second) * 1000 + tail.ms;
}

pub fn duration(text: []const u8) ?i64 {
    if (text.len < 2) return null;
    const unit_at = std.mem.indexOfNone(u8, text, "0123456789") orelse return null;
    const amount = digits(text[0..unit_at]) orelse return null;
    const unit = text[unit_at..];
    const multiplier: i64 = if (std.mem.eql(u8, unit, "ms")) 1 else if (unit.len == 1) switch (unit[0]) {
        's' => 1_000,
        'm' => 60_000,
        'h' => 3_600_000,
        'd' => ms_per_day,
        else => return null,
    } else return null;
    return delay(@as(i64, amount) * multiplier) catch null;
}

const LocalTime = extern struct {
    sec: c_int = 0,
    min: c_int = 0,
    hour: c_int = 0,
    mday: c_int = 0,
    mon: c_int = 0,
    year: c_int = 0,
    wday: c_int = 0,
    yday: c_int = 0,
    isdst: c_int = -1,
    gmtoff: c_long = 0,
    zone: ?[*:0]const u8 = null,
};

extern "c" fn localtime_r(seconds: *const std.c.time_t, time: *LocalTime) ?*LocalTime;
extern "c" fn mktime(time: *LocalTime) std.c.time_t;

pub fn commandTime(text: []const u8, now_ms: i64) ?i64 {
    if (text.len != 5 or text[2] != ':') return parseIsoTime(text);
    const hour = digits(text[0..2]) orelse return null;
    const minute = digits(text[3..5]) orelse return null;
    if (hour > 23 or minute > 59) return null;
    const seconds: std.c.time_t = std.math.cast(std.c.time_t, @divFloor(now_ms, 1000)) orelse return null;
    var local: LocalTime = .{};
    if (localtime_r(&seconds, &local) == null) return null;
    local.hour = @intCast(hour);
    local.min = @intCast(minute);
    local.sec = 0;
    local.isdst = -1;
    var next = mktime(&local);
    if (next == -1) return null;
    if (next * 1000 <= now_ms) {
        local.mday += 1;
        local.hour = @intCast(hour);
        local.min = @intCast(minute);
        local.isdst = -1;
        next = mktime(&local);
        if (next == -1) return null;
    }
    return next * 1000;
}
