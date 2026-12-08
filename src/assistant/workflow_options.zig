const std = @import("std");
const types = @import("wake_types.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

pub const Error = error{ OutOfMemory, InvalidWorkflowOptions, InvalidWakeTime, InvalidCronExpression, InvalidWatchProbe, InvalidLineageCaps, InvalidGateSpec, InvalidIsolation };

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
const max_reschedules: u32 = 64;
const max_iterations: u32 = 50;
pub const max_epoch_ms: i64 = 253_402_300_799_999;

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

pub fn delay(ms: i64) Error!i64 {
    if (ms < 0 or ms > max_epoch_ms) return error.InvalidWakeTime;
    return ms;
}

pub fn everyInterval(ms: i64) Error!i64 {
    if (ms < types.WakeTrigger.min_every_ms or ms > max_epoch_ms) return error.InvalidWakeTime;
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

pub const CalendarParts = struct {
    year: u32,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
};

pub const CronSchedule = struct {
    minutes: u64 = 0,
    hours: u32 = 0,
    doms: u32 = 0,
    months: u16 = 0,
    dows: u8 = 0,
    dom_wildcard: bool = false,
    dow_wildcard: bool = false,

    const max_expr_bytes = 256;

    pub fn parse(raw: []const u8) Error!CronSchedule {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > max_expr_bytes) return error.InvalidCronExpression;
        for (trimmed) |byte| {
            if (byte == 0 or byte < 0x20 or byte > 0x7e) {
                if (byte != '\t') return error.InvalidCronExpression;
            }
        }
        var it = std.mem.tokenizeAny(u8, trimmed, " \t");
        const min_str = it.next() orelse return error.InvalidCronExpression;
        const hour_str = it.next() orelse return error.InvalidCronExpression;
        const dom_str = it.next() orelse return error.InvalidCronExpression;
        const month_str = it.next() orelse return error.InvalidCronExpression;
        const dow_str = it.next() orelse return error.InvalidCronExpression;
        if (it.next() != null) return error.InvalidCronExpression;

        const schedule: CronSchedule = .{
            .minutes = try parseCronField(min_str, 0, 59, .none),
            .hours = @intCast(try parseCronField(hour_str, 0, 23, .none)),
            .doms = @intCast(try parseCronField(dom_str, 1, 31, .none)),
            .months = @intCast(try parseCronField(month_str, 1, 12, .month)),
            .dows = @intCast(try parseCronField(dow_str, 0, 7, .dow)),
            .dom_wildcard = std.mem.eql(u8, dom_str, "*"),
            .dow_wildcard = std.mem.eql(u8, dow_str, "*"),
        };
        if (schedule.minutes == 0 or schedule.hours == 0 or schedule.doms == 0 or
            schedule.months == 0 or schedule.dows == 0 or !schedule.hasAnyValidDate())
        {
            return error.InvalidCronExpression;
        }
        return schedule;
    }

    fn hasAnyValidDate(self: CronSchedule) bool {
        if (!self.dom_wildcard and !self.dow_wildcard) {
            return self.months != 0 and self.dows != 0;
        }
        const max_days = [_]u8{ 0, 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        var m: u8 = 1;
        while (m <= 12) : (m += 1) {
            if (!self.matchesMonth(m)) continue;
            var d: u8 = 1;
            while (d <= max_days[m]) : (d += 1) {
                if ((self.doms & (@as(u32, 1) << @intCast(d))) != 0) return true;
            }
        }
        return false;
    }

    fn matchesMinute(self: CronSchedule, minute: u8) bool {
        return (self.minutes & (@as(u64, 1) << @intCast(minute))) != 0;
    }

    fn matchesHour(self: CronSchedule, hour: u8) bool {
        return (self.hours & (@as(u32, 1) << @intCast(hour))) != 0;
    }

    fn matchesMonth(self: CronSchedule, month: u8) bool {
        return (self.months & (@as(u16, 1) << @intCast(month))) != 0;
    }

    fn matchesDay(self: CronSchedule, dom: u8, dow: u8) bool {
        const dom_hit = (self.doms & (@as(u32, 1) << @intCast(dom))) != 0;
        const dow_hit = (self.dows & (@as(u8, 1) << @intCast(dow))) != 0;
        if (!self.dom_wildcard and !self.dow_wildcard) {
            return dom_hit or dow_hit;
        }
        return dom_hit and dow_hit;
    }

    fn firstBit(mask: u64, min_val: u8, max_val: u8) u8 {
        var v: u8 = min_val;
        while (v <= max_val) : (v += 1) {
            if ((mask & (@as(u64, 1) << @intCast(v))) != 0) return v;
        }
        return min_val;
    }

    fn nextBit(mask: u64, from: u8, max_val: u8) ?u8 {
        var v: u8 = from;
        while (v <= max_val) : (v += 1) {
            if ((mask & (@as(u64, 1) << @intCast(v))) != 0) return v;
        }
        return null;
    }

    pub fn nextCalendarMatch(self: CronSchedule, start: CalendarParts, max_year: u32) ?CalendarParts {
        var cur = start;
        const first_month = firstBit(self.months, 1, 12);
        const first_hour = firstBit(self.hours, 0, 23);
        const first_minute = firstBit(self.minutes, 0, 59);

        while (cur.year <= max_year) {
            if (!self.matchesMonth(cur.month)) {
                if (nextBit(self.months, cur.month + 1, 12)) |next_m| {
                    cur.month = next_m;
                } else {
                    cur.year += 1;
                    cur.month = first_month;
                }
                cur.day = 1;
                cur.hour = first_hour;
                cur.minute = first_minute;
                continue;
            }

            const dim = calendarDaysInMonth(cur.year, cur.month);
            if (cur.day > dim) {
                cur.day = 1;
                cur.hour = first_hour;
                cur.minute = first_minute;
                if (cur.month == 12) {
                    cur.month = 1;
                    cur.year += 1;
                } else {
                    cur.month += 1;
                }
                continue;
            }

            const wday = weekdayOf(cur.year, cur.month, cur.day);
            if (!self.matchesDay(cur.day, wday)) {
                cur.day += 1;
                cur.hour = first_hour;
                cur.minute = first_minute;
                continue;
            }

            if (!self.matchesHour(cur.hour)) {
                if (nextBit(self.hours, cur.hour + 1, 23)) |next_h| {
                    cur.hour = next_h;
                    cur.minute = first_minute;
                } else {
                    cur.day += 1;
                    cur.hour = first_hour;
                    cur.minute = first_minute;
                }
                continue;
            }

            if (!self.matchesMinute(cur.minute)) {
                if (nextBit(self.minutes, cur.minute + 1, 59)) |next_min| {
                    cur.minute = next_min;
                } else {
                    cur.minute = first_minute;
                    if (cur.hour == 23) {
                        cur.hour = first_hour;
                        cur.day += 1;
                    } else {
                        cur.hour += 1;
                    }
                }
                continue;
            }

            return cur;
        }
        return null;
    }

    pub fn nextFireUtcMs(self: CronSchedule, after_ms: i64) Error!i64 {
        const after_sec = @divFloor(after_ms, 1000);
        const next_min_sec = @divFloor(after_sec, 60) * 60 + 60;
        if (next_min_sec < 0) return error.InvalidWakeTime;
        const es = std.time.epoch.EpochSeconds{ .secs = @intCast(next_min_sec) };
        const epoch_day = es.getEpochDay();
        const yd = epoch_day.calculateYearDay();
        const md = yd.calculateMonthDay();
        const day_secs = es.getDaySeconds();
        const start: CalendarParts = .{
            .year = yd.year,
            .month = md.month.numeric(),
            .day = md.day_index + 1,
            .hour = day_secs.getHoursIntoDay(),
            .minute = day_secs.getMinutesIntoHour(),
        };
        const matched = self.nextCalendarMatch(start, start.year + 8) orelse return error.InvalidCronExpression;
        const days = daysSinceEpoch(matched.year, matched.month, matched.day) orelse return error.InvalidWakeTime;
        const ms = (((days * 24 + matched.hour) * 60 + matched.minute) * 60) * 1000;
        if (ms > max_epoch_ms) return error.InvalidWakeTime;
        return ms;
    }

    pub fn nextFireLocalMs(self: CronSchedule, after_ms: i64) Error!i64 {
        const after_sec: std.c.time_t = std.math.cast(std.c.time_t, @divFloor(after_ms, 1000)) orelse return error.InvalidWakeTime;
        var base_local: LocalTime = .{};
        if (localtime_r(&after_sec, &base_local) == null) return error.InvalidWakeTime;
        const next_min_sec: std.c.time_t = after_sec + (60 - base_local.sec);
        var start_local: LocalTime = .{};
        if (localtime_r(&next_min_sec, &start_local) == null) return error.InvalidWakeTime;
        if (start_local.year + 1900 < 1970) return error.InvalidWakeTime;

        var candidate: CalendarParts = .{
            .year = @intCast(start_local.year + 1900),
            .month = @intCast(start_local.mon + 1),
            .day = @intCast(start_local.mday),
            .hour = @intCast(start_local.hour),
            .minute = @intCast(start_local.min),
        };
        const max_year = candidate.year + 8;

        while (candidate.year <= max_year) {
            const matched = self.nextCalendarMatch(candidate, max_year) orelse return error.InvalidCronExpression;
            var local: LocalTime = .{
                .year = @intCast(matched.year - 1900),
                .mon = @intCast(matched.month - 1),
                .mday = @intCast(matched.day),
                .hour = @intCast(matched.hour),
                .min = @intCast(matched.minute),
                .sec = 0,
                .isdst = -1,
            };
            const ts = mktime(&local);
            if (ts != -1) {
                const ts_ms = @as(i64, ts) * 1000;
                var check: LocalTime = .{};
                if (ts_ms > after_ms and ts_ms <= max_epoch_ms and localtime_r(&ts, &check) != null and
                    check.year + 1900 == @as(c_int, @intCast(matched.year)) and
                    check.mon + 1 == @as(c_int, @intCast(matched.month)) and
                    check.mday == @as(c_int, @intCast(matched.day)) and
                    check.hour == @as(c_int, @intCast(matched.hour)) and
                    check.min == @as(c_int, @intCast(matched.minute)))
                {
                    return ts_ms;
                }
            }
            candidate = advanceOneMinute(matched);
        }
        return error.InvalidCronExpression;
    }
};

pub fn nextCronFireMs(expr: []const u8, after_ms: i64) Error!i64 {
    const schedule = try CronSchedule.parse(expr);
    return schedule.nextFireLocalMs(after_ms);
}

const CronFieldKind = enum { none, month, dow };

fn parseCronField(field_text: []const u8, min_val: u8, max_val: u8, kind: CronFieldKind) Error!u64 {
    if (field_text.len == 0) return error.InvalidCronExpression;
    var mask: u64 = 0;
    var items = std.mem.splitScalar(u8, field_text, ',');
    while (items.next()) |item| {
        if (item.len == 0) return error.InvalidCronExpression;
        var base = item;
        var step: u32 = 1;
        var has_step = false;
        if (std.mem.indexOfScalar(u8, item, '/')) |slash| {
            base = item[0..slash];
            const step_str = item[slash + 1 ..];
            if (base.len == 0 or step_str.len == 0 or std.mem.indexOfScalar(u8, step_str, '/') != null) {
                return error.InvalidCronExpression;
            }
            step = digits(step_str) orelse return error.InvalidCronExpression;
            if (step == 0) return error.InvalidCronExpression;
            has_step = true;
        }

        var start: u32 = undefined;
        var end: u32 = undefined;
        if (std.mem.eql(u8, base, "*")) {
            start = min_val;
            end = if (kind == .dow) 6 else max_val;
        } else if (std.mem.indexOfScalar(u8, base, '-')) |dash| {
            const left = base[0..dash];
            const right = base[dash + 1 ..];
            if (left.len == 0 or right.len == 0 or std.mem.indexOfScalar(u8, right, '-') != null) {
                return error.InvalidCronExpression;
            }
            start = parseCronAtom(left, kind) orelse return error.InvalidCronExpression;
            end = parseCronAtom(right, kind) orelse return error.InvalidCronExpression;
            if (kind == .dow and end == 0 and start > 0 and std.ascii.eqlIgnoreCase(right, "sun")) {
                end = 7;
            }
            if (start < min_val or end > max_val or start > end) return error.InvalidCronExpression;
        } else {
            const value = parseCronAtom(base, kind) orelse return error.InvalidCronExpression;
            if (value < min_val or value > max_val) return error.InvalidCronExpression;
            if (has_step) {
                start = if (kind == .dow and value == 7) 0 else value;
                end = if (kind == .dow) 6 else max_val;
            } else {
                start = value;
                end = value;
            }
        }

        var cur = start;
        while (cur <= end) {
            const bit: u32 = if (kind == .dow and cur == 7) 0 else cur;
            mask |= @as(u64, 1) << @intCast(bit);
            if (step > end - cur) break;
            cur += step;
        }
    }
    return mask;
}

fn parseCronAtom(text: []const u8, kind: CronFieldKind) ?u32 {
    if (text.len == 0) return null;
    if (digits(text)) |num| return num;
    return switch (kind) {
        .none => null,
        .month => blk: {
            const names = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };
            for (names, 1..) |name, idx| {
                if (std.ascii.eqlIgnoreCase(text, name)) break :blk @intCast(idx);
            }
            break :blk null;
        },
        .dow => blk: {
            const names = [_][]const u8{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" };
            for (names, 0..) |name, idx| {
                if (std.ascii.eqlIgnoreCase(text, name)) break :blk @intCast(idx);
            }
            break :blk null;
        },
    };
}

fn calendarDaysInMonth(year: u32, month: u8) u8 {
    return std.time.epoch.getDaysInMonth(@intCast(year), @fromBackingInt(@as(u4, @intCast(month))));
}

fn weekdayOf(year: u32, month: u8, day: u8) u8 {
    const days = daysSinceEpoch(year, month, day) orelse return 0;
    return @intCast(@mod(days + 4, 7));
}

fn advanceOneMinute(parts: CalendarParts) CalendarParts {
    var next = parts;
    if (next.minute < 59) {
        next.minute += 1;
        return next;
    }
    next.minute = 0;
    if (next.hour < 23) {
        next.hour += 1;
        return next;
    }
    next.hour = 0;
    const dim = calendarDaysInMonth(next.year, next.month);
    if (next.day < dim) {
        next.day += 1;
        return next;
    }
    next.day = 1;
    if (next.month < 12) {
        next.month += 1;
        return next;
    }
    next.month = 1;
    next.year += 1;
    return next;
}

test "5-field cron next-fire calculation handles month, leap year, year rollover, and weekday boundaries" {
    const parseIso = struct {
        fn ms(text: []const u8) i64 {
            return parseIsoTime(text).?;
        }
    }.ms;

    const every_15 = try CronSchedule.parse("*/15 * * * *");
    try std.testing.expectEqual(parseIso("2026-03-10T10:15:00Z"), try every_15.nextFireUtcMs(parseIso("2026-03-10T10:00:00Z")));
    try std.testing.expectEqual(parseIso("2026-03-10T10:15:00Z"), try every_15.nextFireUtcMs(parseIso("2026-03-10T10:14:59.999Z")));
    try std.testing.expectEqual(parseIso("2026-03-10T10:30:00Z"), try every_15.nextFireUtcMs(parseIso("2026-03-10T10:15:00Z")));

    const day_31 = try CronSchedule.parse("0 9 31 * *");
    try std.testing.expectEqual(parseIso("2026-03-31T09:00:00Z"), try day_31.nextFireUtcMs(parseIso("2026-01-31T09:00:00Z")));
    try std.testing.expectEqual(parseIso("2026-05-31T09:00:00Z"), try day_31.nextFireUtcMs(parseIso("2026-03-31T09:00:00Z")));

    const leap_day = try CronSchedule.parse("30 8 29 2 *");
    try std.testing.expectEqual(parseIso("2028-02-29T08:30:00Z"), try leap_day.nextFireUtcMs(parseIso("2026-02-28T23:59:00Z")));

    const new_year = try CronSchedule.parse("0 0 1 1 *");
    try std.testing.expectEqual(parseIso("2027-01-01T00:00:00Z"), try new_year.nextFireUtcMs(parseIso("2026-12-31T23:59:00Z")));

    const weekdays = try CronSchedule.parse("0 9 * * MON-FRI");
    try std.testing.expectEqual(parseIso("2026-03-09T09:00:00Z"), try weekdays.nextFireUtcMs(parseIso("2026-03-06T09:00:00Z")));

    const sun_7 = try CronSchedule.parse("0 12 * * 7");
    const sun_0 = try CronSchedule.parse("0 12 * * 0");
    try std.testing.expectEqual(parseIso("2026-03-08T12:00:00Z"), try sun_7.nextFireUtcMs(parseIso("2026-03-06T12:00:00Z")));
    try std.testing.expectEqual(try sun_0.nextFireUtcMs(parseIso("2026-03-06T12:00:00Z")), try sun_7.nextFireUtcMs(parseIso("2026-03-06T12:00:00Z")));

    const fri_sun = try CronSchedule.parse("0 10 * * FRI-SUN");
    try std.testing.expectEqual(parseIso("2026-03-07T10:00:00Z"), try fri_sun.nextFireUtcMs(parseIso("2026-03-06T10:00:00Z")));
    try std.testing.expectEqual(parseIso("2026-03-08T10:00:00Z"), try fri_sun.nextFireUtcMs(parseIso("2026-03-07T10:00:00Z")));
    try std.testing.expectEqual(parseIso("2026-03-13T10:00:00Z"), try fri_sun.nextFireUtcMs(parseIso("2026-03-08T10:00:00Z")));

    const dom_or_dow = try CronSchedule.parse("0 9 15 * 5");
    try std.testing.expectEqual(parseIso("2026-03-13T09:00:00Z"), try dom_or_dow.nextFireUtcMs(parseIso("2026-03-12T09:00:00Z")));
    try std.testing.expectEqual(parseIso("2026-03-15T09:00:00Z"), try dom_or_dow.nextFireUtcMs(parseIso("2026-03-13T09:00:00Z")));

    const named_month = try CronSchedule.parse("0 0 1 JAN,JUL *");
    try std.testing.expectEqual(parseIso("2026-07-01T00:00:00Z"), try named_month.nextFireUtcMs(parseIso("2026-01-01T00:00:00Z")));
    const local_base = parseIso("2026-03-10T10:00:30Z");
    const local_next = try nextCronFireMs("* * * * *", local_base);
    try std.testing.expectEqual(local_base + 30_000, local_next);
}

test "5-field cron parser rejects malformed expressions and impossible calendar dates" {
    const invalid = [_][]const u8{
        "",
        "* * * *",
        "* * * * * *",
        "60 * * * *",
        "* 24 * * *",
        "* * 0 * *",
        "* * 32 * *",
        "* * * 0 *",
        "* * * 13 *",
        "* * * * 8",
        "*/0 * * * *",
        "10-5 * * * *",
        "1,,2 * * * *",
        "0 0 31 2 *",
        "0 0 30 2 *",
        "0 0 31 4,6,9,11 *",
        "0 0 * FOO *",
        "0 0 * * BAR",
    };
    for (invalid) |expr| {
        try std.testing.expectError(error.InvalidCronExpression, CronSchedule.parse(expr));
    }
}
