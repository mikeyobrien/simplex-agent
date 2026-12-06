const std = @import("std");
const codeshape = @import("../codeshape/codeshape.zig");
const store = @import("../assistant/store.zig");

const Allocator = std.mem.Allocator;
const WorkEntry = store.WorkEntry;
const pal = codeshape.palette;

pub const compact_min = 98;
pub const wide_min = 118;
pub const prose_measure = 76;
pub const drawer_rows = 3;

pub const Override = enum { auto, pinned, collapsed };
pub const Mode = enum { hidden, compact, wide };

pub const Dock = struct {
    mode: Mode = .hidden,
    cols: usize = 0,

    pub fn chatOffset(self: Dock) usize {
        return if (self.cols == 0) 0 else self.cols + 1;
    }
};

pub fn dock(cols: usize, assistant: bool, visibility: Override, projection: ?store.WorkProjection) Dock {
    if (!assistant or cols < compact_min) return .{};
    const armed = if (projection) |work| work.armed_count != 0 else false;
    if (visibility == .collapsed and !armed) return .{};
    const busy = if (projection) |work| work.need_you != 0 or work.ambient != 0 else false;
    if (!busy and visibility != .pinned) return .{};
    if (cols < wide_min) return .{ .mode = .compact, .cols = 21 };
    return .{ .mode = .wide, .cols = std.math.clamp(cols / 4, 30, 34) };
}

const Group = enum { needs_you, active, recent };
const Band = struct {
    group: Group,
    entries: []const WorkEntry = &.{},
    start: usize = 0,
    height: usize = 0,
    stride: usize = 1,

    fn capacity(self: Band) usize {
        return (self.height -| 1 + self.stride - 1) / self.stride;
    }

    fn maxTop(self: Band) usize {
        return self.entries.len -| self.capacity();
    }
};

pub const State = struct {
    visibility: Override = .auto,
    compact_top: usize = 0,
    group_top: [3]usize = @splat(0),
    selected: ?u64 = null,
};

pub const Row = union(enum) {
    empty,
    label: []const u8,
    job: struct { entry: WorkEntry, progress: bool = false },
};

pub const View = struct {
    mode: Mode,
    rows: usize,
    entries: []const WorkEntry,
    bands: [3]Band,
    compact_stride: usize,

    pub fn init(mode: Mode, rows: usize, projection: ?store.WorkProjection) View {
        const entries = if (projection) |work| work.entries else &.{};
        const needs = if (projection) |work| work.need_you else 0;
        const active_end = needs + if (projection) |work| work.ambient else 0;
        const available = rows -| 1;
        const has_active = active_end > needs;
        const need_stride: usize = if (rows >= 8 and for (entries[0..needs]) |entry| {
            if (entry.overdue_ms != null) break true;
        } else false) 2 else 1;
        const recent_count = entries.len - active_end;
        const available_for_recent = available -| ((if (needs > 0) @as(usize, 2) else 0) + (if (has_active) @as(usize, 3) else 0));
        const recent_height = if (recent_count > 0 and available_for_recent >= 2)
            @min(@min(recent_count, 2) + 1, available_for_recent)
        else
            0;
        const body_height = available - recent_height;
        const need_height = if (needs == 0) 0 else @min(needs * need_stride + 1, if (has_active) @min(body_height, @max(2, body_height / 2)) else body_height);
        const active_height = if (has_active) body_height - need_height else 0;
        return .{
            .mode = mode,
            .rows = rows,
            .entries = entries,
            .compact_stride = if (rows >= 3 and (if (projection) |work| work.armed_count > 0 else false)) 2 else 1,
            .bands = .{
                .{ .group = .needs_you, .entries = entries[0..needs], .start = 1, .height = need_height, .stride = need_stride },
                .{ .group = .active, .entries = entries[needs..active_end], .start = 1 + need_height, .height = active_height, .stride = 2 },
                .{ .group = .recent, .entries = entries[active_end..], .start = rows - recent_height, .height = recent_height },
            },
        };
    }

    pub fn rowAt(self: View, state: State, row: usize) Row {
        if (row >= self.rows or self.mode == .hidden) return .empty;
        if (row == 0) return .{ .label = " Work · Ctrl+B" };
        if (self.entries.len == 0) return if (row == 1) .{ .label = " All clear" } else .empty;
        if (self.mode == .compact) {
            const offset = row - 1;
            const index = @min(state.compact_top, self.compactMaxTop()) + offset / self.compact_stride;
            return if (index < self.entries.len) .{ .job = .{ .entry = self.entries[index], .progress = offset % self.compact_stride != 0 } } else .empty;
        }
        for (self.bands) |band| {
            if (row < band.start or row >= band.start + band.height) continue;
            if (row == band.start) return .{ .label = switch (band.group) {
                .needs_you => " Needs You",
                .active => " Active",
                .recent => " Recent",
            } };
            const offset = row - band.start - 1;
            const index = @min(state.group_top[@backingInt(band.group)], band.maxTop()) + offset / band.stride;
            if (index >= band.entries.len) break;
            return .{ .job = .{ .entry = band.entries[index], .progress = offset % band.stride != 0 } };
        }
        return .empty;
    }

    fn compactMaxTop(self: View) usize {
        return self.entries.len -| ((self.rows -| 1 + self.compact_stride - 1) / self.compact_stride);
    }

    pub fn scroll(self: View, state: *State, row: usize, delta: isize) bool {
        if (row >= self.rows or self.mode == .hidden) return false;
        if (self.mode == .compact) return shift(&state.compact_top, self.compactMaxTop(), delta);
        for (self.bands) |band| {
            if (row >= band.start and row < band.start + band.height) {
                return shift(&state.group_top[@backingInt(band.group)], band.maxTop(), delta);
            }
        }
        return false;
    }
};

fn shift(top: *usize, max_top: usize, delta: isize) bool {
    const prior = @min(top.*, max_top);
    top.* = if (delta < 0) prior -| @abs(delta) else @min(max_top, prior +| @abs(delta));
    return top.* != prior;
}

fn status(entry: WorkEntry) []const u8 {
    if (entry.obligation) |kind| return switch (kind) {
        .answer => "Needs an answer",
        .review => "Ready for review",
        .failure => "Failed",
        .overdue_wake => "Overdue wake",
    };
    return if (entry.reported) "reported" else entry.guard.state.shortLabel();
}

pub fn glyph(entry: WorkEntry) []const u8 {
    if (entry.obligation != null) return "!";
    if (entry.workflow.loop_spec != null and entry.armed()) return "↻";
    if (entry.guard.state == .scheduled) {
        if (entry.workflow.wake) |wake| {
            if (wake.trigger.watch != null) return "◎";
            if (wake.trigger.barrier != null) return "⫘";
        }
    }
    return switch (entry.guard.state) {
        .running => "●",
        .queued, .waiting => "○",
        .scheduled => "◷",
        .paused, .contact_lost, .needs_you => "∥",
        .ready, .handled => "✓",
        .failed => "×",
    };
}

pub fn countdownDeadline(entry: WorkEntry) ?i64 {
    if (entry.guard.state != .scheduled) return null;
    const wake = entry.workflow.wake orelse return null;
    const trigger = wake.trigger;
    if (trigger.watch != null) return entry.next_probe_ms orelse trigger.run_after_ms orelse entry.created_at_ms;
    return trigger.run_after_ms;
}

pub fn subtitle(allocator: Allocator, entry: WorkEntry, now_ms: i64) Allocator.Error!?[]const u8 {
    if (entry.overdue_ms) |duration| return try std.fmt.allocPrint(allocator, "Overdue by {f}", .{store.wakeDuration(duration)});
    if (!entry.armed()) return null;
    if (entry.workflow.loop_spec) |loop| {
        const hat = entry.hat_name orelse return try std.fmt.allocPrint(allocator, "Loop · {s}", .{loop.preset orelse "awaiting first hat"});
        return try std.fmt.allocPrint(allocator, "{s} {d}/{d}", .{ hat, entry.hat_iteration, loop.max_iterations });
    }
    const wake = entry.workflow.wake orelse return null;
    const trigger = wake.trigger;
    if (trigger.watch != null) {
        const next = countdownDeadline(entry).?;
        return try std.fmt.allocPrint(allocator, "{d} probe{s} · next {f}", .{ entry.probe_count, if (entry.probe_count == 1) "" else "s", store.wakeDuration(next -| now_ms) });
    }
    if (trigger.barrier) |barrier| return try std.fmt.allocPrint(allocator, "Barrier · {d}/{d} done", .{ entry.barrier_done, barrier.after.len });
    if (trigger.run_after_ms) |due| {
        const countdown = if (due <= now_ms) "Due" else try std.fmt.allocPrint(allocator, "In {f}", .{store.wakeDuration(due -| now_ms)});
        if (trigger.ladder) |rung| return try std.fmt.allocPrint(allocator, "{s} · rung {d}/{d}", .{ countdown, rung.rung_index +| 1, rung.rung_count });
        return countdown;
    }
    return switch (trigger.idle_policy) {
        .when_idle => "Waiting for idle",
        .when_active => "Waiting for return",
        .any => "Armed",
    };
}

fn singleLine(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    const safe = try store.sanitizePublicText(allocator, text);
    for (safe) |*byte| {
        if (byte.* == '\n') byte.* = ' ';
    }
    return safe;
}

pub fn renderRow(allocator: Allocator, row: Row, cols: usize, selected: ?u64, color: bool, now_ms: i64) Allocator.Error![]const u8 {
    switch (row) {
        .empty => return "",
        .label => |label| return styled(allocator, label, cols, if (color) pal.muted else ""),
        .job => |job| {
            const entry = job.entry;
            const is_selected = selected == entry.numeric_id;
            const text = if (job.progress) blk: {
                const detail = (try subtitle(allocator, entry, now_ms)) orelse if (entry.context.len != 0) entry.context else status(entry);
                break :blk try std.fmt.allocPrint(allocator, "   {s}", .{try singleLine(allocator, detail)});
            } else try std.fmt.allocPrint(allocator, "{s}{s} #{d} {s}", .{
                if (is_selected) "›" else " ",
                glyph(entry),
                entry.numeric_id,
                try singleLine(allocator, entry.title),
            });
            const style = if (!color) "" else if (is_selected) "\x1b[7m" else if (job.progress or entry.recent) pal.muted else if (entry.obligation != null) pal.number else "";
            return styled(allocator, text, cols, style);
        },
    }
}

fn styled(allocator: Allocator, text: []const u8, cols: usize, style: []const u8) Allocator.Error![]const u8 {
    const clipped = if (codeshape.displayWidth(text) <= cols or cols == 0) text[0..codeshape.nextColumnEnd(text, cols)] else try std.mem.concat(allocator, u8, &.{ text[0..codeshape.nextColumnEnd(text, cols - 1)], "…" });
    if (style.len == 0) return clipped;
    return std.mem.concat(allocator, u8, &.{ style, clipped, "\x1b[0m" });
}

pub const Action = enum {
    run_now,
    snooze,
    cancel,
    drop,
    packet,
    steer,
    answer,
    transcript,

    pub fn label(self: Action) []const u8 {
        return switch (self) {
            .run_now => "[Run now]",
            .snooze => "[Snooze]",
            .cancel => "[Cancel]",
            .drop => "[Drop]",
            .packet => "[Peek packet]",
            .steer => "[Steer]",
            .answer => "[Answer]",
            .transcript => "[Peek transcript]",
        };
    }
};

pub const Actions = struct {
    items: [8]Action = undefined,
    len: usize = 0,

    pub fn init(entry: WorkEntry, peek: bool) Actions {
        var actions: Actions = .{};
        if (entry.actions.run_now) actions.append(.run_now);
        if (entry.actions.snooze) actions.append(.snooze);
        if (entry.actions.steer) actions.append(.steer);
        if (entry.actions.answer) actions.append(.answer);
        if (entry.actions.cancel) actions.append(.cancel);
        if (entry.actions.drop) actions.append(.drop);
        if (peek) actions.append(if (entry.workflow.handoff_packet != null) .packet else .transcript);
        return actions;
    }

    fn append(self: *Actions, action: Action) void {
        self.items[self.len] = action;
        self.len += 1;
    }
};

pub fn actionAt(entry: WorkEntry, col: usize) ?Action {
    const actions = Actions.init(entry, true);
    var start: usize = 2;
    for (actions.items[0..actions.len]) |action| {
        const end = start + action.label().len;
        if (col >= start and col < end) return action;
        start = end + 2;
    }
    return null;
}

pub fn drawerRow(allocator: Allocator, entry: WorkEntry, row: usize, cols: usize, color: bool, now_ms: i64) Allocator.Error![]const u8 {
    if (row == 0) {
        const title = try singleLine(allocator, entry.title);
        const label = try std.fmt.allocPrint(allocator, " ─ Work #{d} · {s} · {s}", .{ entry.numeric_id, status(entry), title });
        return styled(allocator, label, cols, if (color) pal.bold else "");
    }
    if (row == 1) {
        const detail = (try subtitle(allocator, entry, now_ms)) orelse if (entry.context.len != 0) entry.context else if (entry.next_action.len != 0) entry.next_action else entry.evidence;
        const text = try std.fmt.allocPrint(allocator, "   {s}", .{if (detail.len == 0) "No details yet." else try singleLine(allocator, detail)});
        return styled(allocator, text, cols, if (color) pal.muted else "");
    }
    const actions = Actions.init(entry, true);
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(allocator, "  ");
    for (actions.items[0..actions.len]) |action| {
        try line.appendSlice(allocator, action.label());
        try line.appendSlice(allocator, "  ");
    }
    try line.appendSlice(allocator, "Esc close");
    return styled(allocator, line.items, cols, if (color) pal.number else "");
}
