const std = @import("std");
const codeshape = @import("../codeshape/codeshape.zig");
const store = @import("../assistant/store.zig");
const delegation_ui = @import("delegation_ui.zig");

const Allocator = std.mem.Allocator;
const WorkEntry = store.WorkEntry;
const pal = codeshape.palette;
const dim = "\x1b[2m";
const reset = "\x1b[0m";

pub const compact_min = 98;
pub const wide_min = 118;
pub const min_width: usize = 18;
pub const min_chat_cols: usize = 50;
pub const wide_width_min: usize = 26;
pub const compact_default_width: usize = 21;
pub const wide_default_min: usize = 30;
pub const wide_default_max: usize = 34;
pub const double_click_ms: i64 = 400;
pub const prose_measure = 76;

const max_recent: usize = 5;
const badge_width_min: usize = 24;
const wide_meta_width_min: usize = 38;
const wide_footer_width_min: usize = 27;

pub const Override = enum { auto, pinned, collapsed };
pub const Mode = enum { hidden, compact, wide };
pub const Group = enum { needs_you, active, recent };
pub const FooterAction = enum { open_work, hide_rail };

pub const Context = struct {
    work_roots: []const []const u8 = &.{},
    selected: ?u64 = null,
};

pub const Dock = struct {
    mode: Mode = .hidden,
    cols: usize = 0,

    pub fn chatOffset(self: Dock) usize {
        return if (self.cols == 0) 0 else self.cols + 1;
    }
};

pub fn maxWidth(cols: usize) usize {
    const by_chat = cols -| (min_chat_cols + 1);
    const by_half = cols / 2;
    return @max(min_width, @min(by_chat, by_half));
}

pub fn clampWidth(width: usize, cols: usize) usize {
    return std.math.clamp(width, min_width, maxWidth(cols));
}

pub fn dock(cols: usize, assistant: bool, visibility: Override, projection: ?store.WorkProjection, preferred_width: ?usize) Dock {
    if (!assistant or cols < compact_min or visibility == .collapsed) return .{};
    const busy = if (projection) |work| work.need_you != 0 or work.ambient != 0 or work.armed_count != 0 else false;
    if (!busy and visibility != .pinned) return .{};
    const width = if (preferred_width) |preferred|
        clampWidth(preferred, cols)
    else if (cols < wide_min)
        compact_default_width
    else
        std.math.clamp(cols / 4, wide_default_min, wide_default_max);
    return .{
        .mode = if (width >= wide_width_min) .wide else .compact,
        .cols = width,
    };
}

pub fn footerActionAt(cols: usize, col: usize) FooterAction {
    return if (col < cols / 2) .open_work else .hide_rail;
}

pub const DividerClick = struct {
    at_ms: i64,
    row: usize,
};

pub const State = struct {
    visibility: Override = .auto,
    preferred_width: ?usize = null,
    resizing: bool = false,
    resize_dragged: bool = false,
    resize_press_ms: i64 = 0,
    resize_press_row: usize = 0,
    last_divider_click: ?DividerClick = null,
    scroll_top: usize = 0,
    selected: ?u64 = null,
};

pub const Row = union(enum) {
    empty,
    all_clear,
    assistant,
    rule,
    section: struct { group: Group, count: usize },
    folder: struct { label: []const u8, count: usize },
    job: struct { entry: WorkEntry, detail: bool = false, indented: bool = false },
    footer,
};

const BodyScan = struct {
    target: ?usize,
    index: usize = 0,
    found: Row = .empty,

    fn emit(self: *BodyScan, row: Row) bool {
        if (self.target) |want| {
            if (self.index == want) {
                self.found = row;
                return true;
            }
        }
        self.index += 1;
        return false;
    }
};

pub const View = struct {
    mode: Mode,
    rows: usize,
    entries: []const WorkEntry,
    needs: usize,
    active_end: usize,
    context: Context,

    pub fn init(mode: Mode, rows: usize, projection: ?store.WorkProjection, context: Context) View {
        const entries = if (projection) |work| work.entries else &.{};
        const needs = if (projection) |work| work.need_you else 0;
        const active_end = needs + if (projection) |work| work.ambient else 0;
        return .{
            .mode = mode,
            .rows = rows,
            .entries = entries,
            .needs = needs,
            .active_end = active_end,
            .context = context,
        };
    }

    fn bodyStart(self: View) usize {
        return if (self.rows >= 4) 2 else 1;
    }

    fn footerRow(self: View) usize {
        return if (self.rows >= 2) self.rows - 1 else self.rows;
    }

    fn bodyRows(self: View) usize {
        return self.footerRow() -| self.bodyStart();
    }

    fn scanBody(self: View, selected: ?u64, target: ?usize) BodyScan {
        var scan: BodyScan = .{ .target = target };
        if (self.entries.len == 0) {
            _ = scan.emit(.all_clear);
            return scan;
        }

        const needs = self.entries[0..self.needs];
        const active = self.entries[self.needs..self.active_end];
        const recent_all = self.entries[self.active_end..];
        const recent = recent_all[0..@min(recent_all.len, max_recent)];

        if (self.mode == .compact) {
            for (needs) |entry| if (scan.emit(.{ .job = .{ .entry = entry } })) return scan;
            for (active) |entry| if (scan.emit(.{ .job = .{ .entry = entry } })) return scan;
            for (recent) |entry| if (scan.emit(.{ .job = .{ .entry = entry } })) return scan;
            return scan;
        }

        var emitted_section = false;
        if (needs.len > 0) {
            if (scan.emit(.{ .section = .{ .group = .needs_you, .count = needs.len } })) return scan;
            for (needs) |entry| {
                if (scan.emit(.{ .job = .{ .entry = entry } })) return scan;
                if (scan.emit(.{ .job = .{ .entry = entry, .detail = true } })) return scan;
            }
            emitted_section = true;
        }

        if (active.len > 0) {
            if (emitted_section and scan.emit(.empty)) return scan;
            if (scan.emit(.{ .section = .{ .group = .active, .count = active.len } })) return scan;
            if (self.context.work_roots.len > 1) {
                for (self.context.work_roots) |root| {
                    const count = countRoot(active, root);
                    if (count == 0) continue;
                    const label = delegation_ui.repoLabel(root, self.context.work_roots);
                    if (scan.emit(.{ .folder = .{ .label = label, .count = count } })) return scan;
                    for (active) |entry| {
                        if (!std.mem.eql(u8, entry.target_root, root)) continue;
                        if (emitActiveJob(&scan, entry, selected, true)) return scan;
                    }
                }
                for (active) |entry| {
                    if (containsRoot(self.context.work_roots, entry.target_root)) continue;
                    if (emitActiveJob(&scan, entry, selected, false)) return scan;
                }
            } else {
                for (active) |entry| {
                    if (emitActiveJob(&scan, entry, selected, false)) return scan;
                }
            }
            emitted_section = true;
        }

        if (recent.len > 0) {
            if (emitted_section and scan.emit(.empty)) return scan;
            if (scan.emit(.{ .section = .{ .group = .recent, .count = recent.len } })) return scan;
            for (recent) |entry| {
                if (scan.emit(.{ .job = .{ .entry = entry } })) return scan;
                if (selected == entry.numeric_id) {
                    if (scan.emit(.{ .job = .{ .entry = entry, .detail = true } })) return scan;
                }
            }
        }

        return scan;
    }

    pub fn rowAt(self: View, state: State, row: usize) Row {
        if (row >= self.rows or self.mode == .hidden) return .empty;
        if (row == 0) return .assistant;
        if (row == self.footerRow()) return .footer;
        if (self.rows >= 4 and row == 1) return .rule;
        const body_start = self.bodyStart();
        if (row < body_start) return .empty;
        const selected = state.selected orelse self.context.selected;
        const max_top = self.scanBody(selected, null).index -| self.bodyRows();
        const top = @min(state.scroll_top, max_top);
        return self.scanBody(selected, top + (row - body_start)).found;
    }

    pub fn scroll(self: View, state: *State, row: usize, delta: isize) bool {
        if (row >= self.rows or self.mode == .hidden) return false;
        const selected = state.selected orelse self.context.selected;
        const max_top = self.scanBody(selected, null).index -| self.bodyRows();
        return shift(&state.scroll_top, max_top, delta);
    }
};

fn emitActiveJob(scan: *BodyScan, entry: WorkEntry, selected: ?u64, indented: bool) bool {
    if (scan.emit(.{ .job = .{ .entry = entry, .indented = indented } })) return true;
    if (entry.overdue_ms != null or selected == entry.numeric_id) {
        if (scan.emit(.{ .job = .{ .entry = entry, .detail = true, .indented = indented } })) return true;
    }
    return false;
}

fn countRoot(entries: []const WorkEntry, root: []const u8) usize {
    var count: usize = 0;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.target_root, root)) count += 1;
    }
    return count;
}

fn containsRoot(roots: []const []const u8, target: []const u8) bool {
    for (roots) |root| {
        if (std.mem.eql(u8, root, target)) return true;
    }
    return false;
}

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
    if (entry.obligation) |kind| return switch (kind) {
        .failure => "×",
        .answer, .review, .overdue_wake => "◆",
    };
    if (entry.guard.state == .scheduled) {
        if (entry.workflow.wake) |wake| {
            if (wake.trigger.watch != null) return "◎";
            if (wake.trigger.barrier != null) return "◷";
            if (wake.trigger.isRecurring()) return "↻";
        }
    }
    return switch (entry.guard.state) {
        .running => "●",
        .queued, .waiting => "◌",
        .scheduled => "◷",
        .paused, .contact_lost, .needs_you => "◆",
        .ready, .handled => "✓",
        .failed, .delivery_blocked => "×",
    };
}

fn glyphStyle(entry: WorkEntry, color: bool) []const u8 {
    if (!color) return "";
    if (entry.obligation) |kind| return switch (kind) {
        .failure => pal.negation ++ pal.bold,
        .answer, .review, .overdue_wake => pal.number ++ pal.bold,
    };
    if (entry.guard.state.isFailure()) return pal.negation;
    if (entry.recent) return pal.string;
    return switch (entry.guard.state) {
        .running => pal.entity,
        .scheduled => pal.keyword,
        .queued, .waiting => dim,
        .paused, .contact_lost, .needs_you => pal.number,
        .ready, .handled => pal.string,
        .failed, .delivery_blocked => pal.negation,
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
    const wake = entry.workflow.wake orelse return null;
    const trigger = wake.trigger;
    if (trigger.watch != null) {
        const next = countdownDeadline(entry).?;
        return try std.fmt.allocPrint(allocator, "{d} probe{s} · next {f}", .{ entry.probe_count, if (entry.probe_count == 1) "" else "s", store.wakeDuration(next -| now_ms) });
    }
    if (trigger.barrier) |barrier| return try std.fmt.allocPrint(allocator, "Waiting · {d}/{d} done", .{ entry.barrier_done, barrier.after.len });
    if (trigger.every_ms) |every_ms| {
        if (trigger.run_after_ms) |due| {
            if (due <= now_ms) return try std.fmt.allocPrint(allocator, "Every {f} · due", .{store.wakeDuration(every_ms)});
            return try std.fmt.allocPrint(allocator, "Every {f} · next {f}", .{ store.wakeDuration(every_ms), store.wakeDuration(due -| now_ms) });
        }
        return try std.fmt.allocPrint(allocator, "Every {f}", .{store.wakeDuration(every_ms)});
    }
    if (trigger.cron) |expr| {
        if (trigger.run_after_ms) |due| {
            if (due <= now_ms) return try std.fmt.allocPrint(allocator, "Cron {s} · due", .{expr});
            return try std.fmt.allocPrint(allocator, "Cron {s} · next {f}", .{ expr, store.wakeDuration(due -| now_ms) });
        }
        return try std.fmt.allocPrint(allocator, "Cron {s}", .{expr});
    }
    if (trigger.run_after_ms) |due| {
        return if (due <= now_ms) try allocator.dupe(u8, "Due") else try std.fmt.allocPrint(allocator, "In {f}", .{store.wakeDuration(due -| now_ms)});
    }
    return try allocator.dupe(u8, "Armed");
}

fn isRawShellNoise(text: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, text, " \t");
    return std.mem.startsWith(u8, trimmed, "$ ") or std.mem.startsWith(u8, trimmed, "ssh ");
}

fn compactDuration(allocator: Allocator, ms: i64) Allocator.Error![]const u8 {
    const secs: u64 = @intCast(@divFloor(@max(0, ms), 1000));
    if (secs >= 86_400) return std.fmt.allocPrint(allocator, "{d}d", .{secs / 86_400});
    if (secs >= 3600) return std.fmt.allocPrint(allocator, "{d}h", .{secs / 3600});
    if (secs >= 60) return std.fmt.allocPrint(allocator, "{d}m", .{secs / 60});
    return std.fmt.allocPrint(allocator, "{d}s", .{secs});
}

fn compactAge(allocator: Allocator, ms: i64) Allocator.Error![]const u8 {
    if (ms < 5_000) return "now";
    return compactDuration(allocator, ms);
}

fn compactBadge(allocator: Allocator, entry: WorkEntry, now_ms: i64) Allocator.Error![]const u8 {
    if (entry.overdue_ms) |duration| {
        if (duration < 1000) return "now";
        return std.fmt.allocPrint(allocator, "+{s}", .{try compactDuration(allocator, duration)});
    }
    if (entry.obligation) |kind| return switch (kind) {
        .failure => "err",
        .answer, .review, .overdue_wake => compactAge(allocator, now_ms -| entry.opened_ms),
    };
    if (entry.recent) return compactAge(allocator, now_ms -| entry.recent_ms);
    if (entry.guard.state == .scheduled) {
        if (entry.workflow.wake) |wake| {
            if (wake.trigger.barrier) |barrier| {
                return std.fmt.allocPrint(allocator, "{d}/{d}", .{ entry.barrier_done, barrier.after.len });
            }
            if (countdownDeadline(entry)) |due| {
                const remaining = due -| now_ms;
                return if (remaining <= 0) "due" else compactDuration(allocator, remaining);
            }
        }
        return "arm";
    }
    return switch (entry.guard.state) {
        .running => compactAge(allocator, now_ms -| (if (entry.created_at_ms > 0) entry.created_at_ms else entry.opened_ms)),
        .queued, .waiting => "wait",
        .failed => "err",
        else => compactAge(allocator, now_ms -| entry.opened_ms),
    };
}

fn singleLine(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    const safe = try store.sanitizePublicText(allocator, text);
    for (safe) |*byte| {
        if (byte.* == '\n') byte.* = ' ';
    }
    return safe;
}

fn clipText(allocator: Allocator, text: []const u8, max_cols: usize) Allocator.Error![]const u8 {
    if (max_cols == 0) return "";
    if (codeshape.displayWidth(text) <= max_cols) return text;
    if (max_cols == 1) return "…";
    var end: usize = 0;
    var used: usize = 0;
    while (end < text.len) {
        const g = codeshape.nextGrapheme(text, end);
        if (used + g.width > max_cols - 1) break;
        used += g.width;
        end += g.len;
    }
    return std.mem.concat(allocator, u8, &.{ text[0..end], "…" });
}

fn appendStyled(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8, style: []const u8) Allocator.Error!void {
    if (text.len == 0) return;
    if (style.len == 0) {
        try out.appendSlice(allocator, text);
        return;
    }
    try out.appendSlice(allocator, style);
    try out.appendSlice(allocator, text);
    try out.appendSlice(allocator, reset);
}

fn renderTwoCol(
    allocator: Allocator,
    inner_cols: usize,
    left_prefix: []const u8,
    prefix_style: []const u8,
    left_text: []const u8,
    left_style: []const u8,
    right_text: []const u8,
    right_style: []const u8,
) Allocator.Error![]const u8 {
    if (inner_cols == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    const prefix_width = codeshape.displayWidth(left_prefix);
    if (prefix_width >= inner_cols) {
        try appendStyled(allocator, &out, try clipText(allocator, left_prefix, inner_cols), prefix_style);
        return out.items;
    }
    try appendStyled(allocator, &out, left_prefix, prefix_style);

    const remaining = inner_cols - prefix_width;
    const right_width = codeshape.displayWidth(right_text);
    const show_right = right_width > 0 and remaining >= right_width + 2;
    const left_budget = if (show_right) remaining - right_width - 1 else remaining;
    const clipped_left = try clipText(allocator, left_text, left_budget);
    try appendStyled(allocator, &out, clipped_left, left_style);

    if (show_right) {
        const used = prefix_width + codeshape.displayWidth(clipped_left) + right_width;
        try out.appendNTimes(allocator, ' ', inner_cols -| used);
        try appendStyled(allocator, &out, right_text, right_style);
    }
    return out.items;
}

pub fn renderRow(allocator: Allocator, row: Row, cols: usize, selected: ?u64, color: bool, now_ms: i64) Allocator.Error![]const u8 {
    if (cols <= 1) return "";
    const inner_cols = cols - 1;
    switch (row) {
        .empty => return "",
        .all_clear => return styled(allocator, " All clear", inner_cols, if (color) dim else ""),
        .rule => {
            var out: std.ArrayList(u8) = .empty;
            try out.append(allocator, ' ');
            const rule_len = inner_cols -| 1;
            if (color and rule_len > 0) try out.appendSlice(allocator, dim);
            for (0..rule_len) |_| try out.appendSlice(allocator, "─");
            if (color and rule_len > 0) try out.appendSlice(allocator, reset);
            return out.items;
        },
        .assistant => {
            const is_main = selected == null;
            var out: std.ArrayList(u8) = .empty;
            if (is_main) {
                try appendStyled(allocator, &out, "▎", if (color) pal.entity else "");
            } else {
                try out.append(allocator, ' ');
            }
            try appendStyled(allocator, &out, "⋔", if (color) (if (is_main) pal.keyword else pal.entity) else "");
            try out.append(allocator, ' ');
            const prefix_width: usize = 3;
            const remaining = inner_cols -| prefix_width;
            const right_text: []const u8 = if (cols >= badge_width_min)
                (if (is_main) "main" else "← main")
            else
                "";
            const right_width = codeshape.displayWidth(right_text);
            const show_right = right_width > 0 and remaining >= right_width + 5;
            const left_budget = if (show_right) remaining - right_width - 1 else remaining;
            const label = try clipText(allocator, "Assistant", left_budget);
            const label_style = if (!color) "" else if (is_main) pal.bold else pal.entity;
            try appendStyled(allocator, &out, label, label_style);
            if (show_right) {
                const used = prefix_width + codeshape.displayWidth(label) + right_width;
                try out.appendNTimes(allocator, ' ', inner_cols -| used);
                const right_style = if (!color) "" else if (is_main) dim else pal.entity;
                try appendStyled(allocator, &out, right_text, right_style);
            }
            return out.items;
        },
        .section => |section| {
            const label = switch (section.group) {
                .needs_you => "NEEDS YOU",
                .active => "ACTIVE",
                .recent => "RECENT",
            };
            const count = try std.fmt.allocPrint(allocator, "{d}", .{section.count});
            const label_style = if (!color) "" else if (section.group == .needs_you) pal.number ++ pal.bold else dim;
            const count_style = if (!color) "" else if (section.group == .needs_you) pal.number else dim;
            return renderTwoCol(allocator, inner_cols, " ", "", label, label_style, count, count_style);
        },
        .folder => |folder| {
            const label = try singleLine(allocator, folder.label);
            const count = try std.fmt.allocPrint(allocator, "{d}", .{folder.count});
            return renderTwoCol(
                allocator,
                inner_cols,
                " ▾ ",
                if (color) dim else "",
                label,
                "",
                count,
                if (color) dim else "",
            );
        },
        .footer => {
            const text = if (cols < wide_footer_width_min) " ^T Work · ^B Hide" else " Ctrl+T Work · Ctrl+B Hide";
            return styled(allocator, text, inner_cols, if (color) dim else "");
        },
        .job => |job| {
            const entry = job.entry;
            const is_selected = selected == entry.numeric_id;
            if (job.detail) {
                const detail_raw = (try subtitle(allocator, entry, now_ms)) orelse
                    if (entry.context.len != 0 and !isRawShellNoise(entry.context)) entry.context else status(entry);
                const detail_clean = try singleLine(allocator, detail_raw);
                const indent = if (job.indented) "    " else "   ";
                const text = try std.fmt.allocPrint(allocator, "{s}#{d} · {s}", .{ indent, entry.numeric_id, detail_clean });
                return styled(allocator, text, inner_cols, if (color) dim else "");
            }

            var out: std.ArrayList(u8) = .empty;
            if (job.indented) try out.append(allocator, ' ');
            if (is_selected) {
                try appendStyled(allocator, &out, "▎", if (color) pal.entity else "");
            } else {
                try out.append(allocator, ' ');
            }
            try appendStyled(allocator, &out, glyph(entry), glyphStyle(entry, color));
            try out.append(allocator, ' ');

            const prefix_width: usize = if (job.indented) 4 else 3;
            const remaining = inner_cols -| prefix_width;
            const title = try singleLine(allocator, entry.title);
            const title_style = if (!color) "" else if (is_selected) pal.bold else if (entry.recent) dim else "";

            const right_meta = if (cols >= badge_width_min) blk: {
                const badge = try compactBadge(allocator, entry, now_ms);
                break :blk if (cols >= wide_meta_width_min)
                    try std.fmt.allocPrint(allocator, "#{d} · {s}", .{ entry.numeric_id, badge })
                else
                    badge;
            } else "";
            const right_width = codeshape.displayWidth(right_meta);
            const show_right = right_width > 0 and remaining >= right_width + 5;
            const title_budget = if (show_right) remaining - right_width - 1 else remaining;
            const clipped_title = try clipText(allocator, title, title_budget);
            try appendStyled(allocator, &out, clipped_title, title_style);

            if (show_right) {
                const used = prefix_width + codeshape.displayWidth(clipped_title) + right_width;
                try out.appendNTimes(allocator, ' ', inner_cols -| used);
                const meta_style = if (!color) "" else if (entry.obligation == .failure) pal.negation else if (entry.obligation != null) pal.number else dim;
                try appendStyled(allocator, &out, right_meta, meta_style);
            }
            return out.items;
        },
    }
}

fn styled(allocator: Allocator, text: []const u8, cols: usize, style: []const u8) Allocator.Error![]const u8 {
    const clipped = try clipText(allocator, text, cols);
    if (style.len == 0) return clipped;
    return std.mem.concat(allocator, u8, &.{ style, clipped, reset });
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

    pub fn inspectorLabel(self: Action) []const u8 {
        return switch (self) {
            .run_now => "[Run now:n]",
            .snooze => "[Snooze 30m:z]",
            .cancel => "[Cancel:c]",
            .drop => "[Drop:c]",
            .steer => "[Steer:s]",
            .answer => "[Answer:a]",
            .packet => "[Peek packet:g]",
            .transcript => "[Peek transcript]",
        };
    }

    pub fn compactInspectorLabel(self: Action) []const u8 {
        return switch (self) {
            .run_now => "[Run:n]",
            .snooze => "[Snooze:z]",
            .cancel => "[Cancel:c]",
            .drop => "[Drop:c]",
            .steer => "[Steer:s]",
            .answer => "[Answer:a]",
            .packet => "[Packet:g]",
            .transcript => "[Peek]",
        };
    }

    pub fn forInspectorKey(actions: store.WorkActions, key: u8) ?Action {
        return switch (key) {
            's' => if (actions.steer) .steer else null,
            'a' => if (actions.answer) .answer else null,
            'n' => if (actions.run_now) .run_now else null,
            'z' => if (actions.snooze) .snooze else null,
            'c' => if (actions.cancel) .cancel else if (actions.drop) .drop else null,
            else => null,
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

    pub fn slice(self: *const Actions) []const Action {
        return self.items[0..self.len];
    }

    fn append(self: *Actions, action: Action) void {
        self.items[self.len] = action;
        self.len += 1;
    }
};

test "dock clamps preferred rail width within min and max bounds and preserves right-edge margin" {
    const allocator = std.testing.allocator;
    var work_store = store.Store.initInMemory(allocator, std.testing.io);
    defer work_store.deinit();
    const title = "Investigate sidebar resizing across long titles";
    const job = try work_store.createJob(.{ .goal = "Resize rail", .title = title });
    defer job.deinit(allocator);
    const claimed = (try work_store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    var projection = try work_store.workProjection();
    defer projection.deinit();

    const narrow_clamped = dock(132, true, .auto, projection, 5);
    try std.testing.expectEqual(min_width, narrow_clamped.cols);
    try std.testing.expectEqual(Mode.compact, narrow_clamped.mode);

    const wide_clamped = dock(132, true, .auto, projection, 120);
    try std.testing.expectEqual(@as(usize, 66), wide_clamped.cols);
    try std.testing.expectEqual(Mode.wide, wide_clamped.mode);
    try std.testing.expect(132 - wide_clamped.chatOffset() >= min_chat_cols);

    const compact_edge = dock(compact_min, true, .auto, projection, 100);
    try std.testing.expectEqual(@as(usize, 47), compact_edge.cols);
    try std.testing.expectEqual(min_chat_cols, compact_min - compact_edge.chatOffset());

    try std.testing.expectEqual(@as(usize, 56), dock(132, true, .auto, projection, 56).cols);
    try std.testing.expectEqual(@as(usize, 52), dock(104, true, .auto, projection, 56).cols);
    try std.testing.expectEqual(@as(usize, 0), dock(84, true, .auto, projection, 56).cols);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const row = Row{ .job = .{ .entry = projection.entries[0] } };
    const clipped = try renderRow(arena.allocator(), row, min_width, null, false, 1000);
    try std.testing.expectEqual(min_width - 1, codeshape.displayWidth(clipped));
    try std.testing.expect(std.mem.endsWith(u8, clipped, "…"));

    const expanded = try renderRow(arena.allocator(), row, 66, null, false, 1000);
    try std.testing.expect(std.mem.indexOf(u8, expanded, title) != null);
    try std.testing.expect(!std.mem.endsWith(u8, expanded, "…"));
    try std.testing.expect(codeshape.displayWidth(expanded) <= 65);
}

test "active rows stay calm 1-line, suppress raw shell noise, and expand only for needs_you or selection" {
    const allocator = std.testing.allocator;
    var work_store = store.Store.initInMemory(allocator, std.testing.io);
    defer work_store.deinit();
    work_store.now_ms_override = 10_000;

    const active = try work_store.createJob(.{ .goal = "Retest leaks", .title = "Retest 7 TB 2.1 leak tasks" });
    defer active.deinit(allocator);
    const active_claimed = (try work_store.claimNextQueued()).?;
    defer active_claimed.deinit(allocator);
    _ = try work_store.appendEvent(active.id, .progress, "$ PID=$(cat /tmp/tb21.pid) && kill -0 $PID");

    const barrier = try work_store.createJob(.{
        .goal = "Audit UI",
        .title = "Blinded UI/UX Audit",
        .workflow = .{ .wake = .{ .trigger = .{ .barrier = .{ .after = &.{active.id} } } } },
    });
    defer barrier.deinit(allocator);

    const ask = try work_store.createJob(.{ .goal = "Restart spark-2", .title = "Approve spark-2 restart" });
    defer ask.deinit(allocator);
    const ask_claimed = (try work_store.claimNextQueued()).?;
    defer ask_claimed.deinit(allocator);
    _ = try work_store.applyStepOutcome(ask.id, ask_claimed.rev, .{ .question = "Proceed with restart?" });

    var projection = try work_store.workProjection();
    defer projection.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const tmp = arena.allocator();

    const view = View.init(.wide, 24, projection, .{});
    const state: State = .{};
    var saw_barrier_glyph = false;
    var saw_needs_you_detail = false;
    for (0..24) |r| {
        const line = try renderRow(tmp, view.rowAt(state, r), 34, null, false, 250_000);
        try std.testing.expect(codeshape.displayWidth(line) <= 33);
        try std.testing.expect(std.mem.indexOf(u8, line, "$ PID=") == null);
        try std.testing.expect(std.mem.indexOf(u8, line, "⫘") == null);
        if (std.mem.indexOf(u8, line, "◷ Blinded UI/UX Audit") != null and std.mem.indexOf(u8, line, "0/1") != null) {
            saw_barrier_glyph = true;
        }
        if (std.mem.indexOf(u8, line, "#3 · Proceed with restart?") != null) {
            saw_needs_you_detail = true;
        }
    }
    try std.testing.expect(saw_barrier_glyph);
    try std.testing.expect(saw_needs_you_detail);

    const sel_state: State = .{ .selected = active.numeric_id };
    const sel_view = View.init(.wide, 24, projection, .{ .selected = active.numeric_id });
    var saw_selected_bar = false;
    var saw_clean_selected_detail = false;
    for (0..24) |r| {
        const row = sel_view.rowAt(sel_state, r);
        const colored = try renderRow(tmp, row, 34, active.numeric_id, true, 250_000);
        try std.testing.expect(std.mem.indexOf(u8, colored, "\x1b[7m") == null);
        const plain = try codeshape.stripAnsi(tmp, colored);
        try std.testing.expect(codeshape.displayWidth(plain) <= 33);
        try std.testing.expect(std.mem.indexOf(u8, plain, "$ PID=") == null);
        if (std.mem.startsWith(u8, plain, "▎● Retest 7 TB 2.1")) saw_selected_bar = true;
        if (std.mem.indexOf(u8, plain, "#1 · running") != null) saw_clean_selected_detail = true;
    }
    try std.testing.expect(saw_selected_bar);
    try std.testing.expect(saw_clean_selected_detail);
}

test "flowing layout places RECENT directly after ACTIVE without dead void and supports scrolling and compact 21c width" {
    const allocator = std.testing.allocator;
    var work_store = store.Store.initInMemory(allocator, std.testing.io);
    defer work_store.deinit();
    work_store.now_ms_override = 10_000;

    for (0..2) |i| {
        const title = if (i == 0) "Active task one" else "Active task two";
        const j = try work_store.createJob(.{ .goal = title, .title = title });
        defer j.deinit(allocator);
        const c = (try work_store.claimNextQueued()).?;
        defer c.deinit(allocator);
    }
    for (0..6) |i| {
        work_store.now_ms_override = 20_000 + @as(i64, @intCast(i)) * 1000;
        const j = try work_store.createJob(.{ .goal = "Done task", .title = "Done task" });
        defer j.deinit(allocator);
        const res = try work_store.cancelJob(j.id);
        defer allocator.free(res);
    }

    var projection = try work_store.workProjection();
    defer projection.deinit();

    const view = View.init(.wide, 24, projection, .{});
    const state: State = .{};
    try std.testing.expect(view.rowAt(state, 0) == .assistant);
    try std.testing.expect(view.rowAt(state, 1) == .rule);
    try std.testing.expectEqual(Group.active, view.rowAt(state, 2).section.group);
    try std.testing.expect(view.rowAt(state, 5) == .empty);
    try std.testing.expectEqual(Group.recent, view.rowAt(state, 6).section.group);
    try std.testing.expectEqual(@as(usize, 5), view.rowAt(state, 6).section.count);
    try std.testing.expect(view.rowAt(state, 23) == .footer);

    const tight_view = View.init(.wide, 3, projection, .{});
    try std.testing.expect(tight_view.rowAt(state, 0) == .assistant);
    try std.testing.expectEqual(Group.active, tight_view.rowAt(state, 1).section.group);
    try std.testing.expect(tight_view.rowAt(state, 2) == .footer);

    const min_rule_view = View.init(.wide, 4, projection, .{});
    try std.testing.expect(min_rule_view.rowAt(state, 0) == .assistant);
    try std.testing.expect(min_rule_view.rowAt(state, 1) == .rule);
    try std.testing.expectEqual(Group.active, min_rule_view.rowAt(state, 2).section.group);
    try std.testing.expect(min_rule_view.rowAt(state, 3) == .footer);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    const compact_view = View.init(.compact, 8, projection, .{});
    try std.testing.expect(compact_view.rowAt(state, 0) == .assistant);
    try std.testing.expect(compact_view.rowAt(state, 1) == .rule);
    try std.testing.expect(compact_view.rowAt(state, 2) == .job);
    var scroll_state: State = .{};
    for (0..8) |r| {
        const line = try renderRow(tmp, compact_view.rowAt(scroll_state, r), 21, null, false, 100_000);
        try std.testing.expect(codeshape.displayWidth(line) <= 20);
        try std.testing.expect(std.mem.indexOf(u8, line, "ACTIVE") == null);
    }
    const compact_footer = try renderRow(tmp, compact_view.rowAt(scroll_state, 7), 21, null, false, 100_000);
    try std.testing.expectEqualStrings(" ^T Work · ^B Hide", compact_footer);
    try std.testing.expect(compact_view.scroll(&scroll_state, 3, 1));
    try std.testing.expectEqual(@as(usize, 1), scroll_state.scroll_top);

    try std.testing.expectEqual(FooterAction.open_work, footerActionAt(21, 3));
    try std.testing.expectEqual(FooterAction.hide_rail, footerActionAt(21, 14));
    try std.testing.expectEqual(FooterAction.open_work, footerActionAt(34, 5));
    try std.testing.expectEqual(FooterAction.open_work, footerActionAt(34, 16));
    try std.testing.expectEqual(FooterAction.hide_rail, footerActionAt(34, 17));
    try std.testing.expectEqual(FooterAction.hide_rail, footerActionAt(34, 20));
    try std.testing.expectEqual(FooterAction.open_work, footerActionAt(42, 16));
    try std.testing.expectEqual(FooterAction.hide_rail, footerActionAt(42, 21));
}

test "multi-space active jobs group under repoLabel folders and show #id · age at >=38 cols" {
    const allocator = std.testing.allocator;
    var work_store = store.Store.initInMemory(allocator, std.testing.io);
    defer work_store.deinit();
    work_store.now_ms_override = 10_000;

    const a = try work_store.createJob(.{ .goal = "Build PWA", .title = "Build Simplex PWA", .target = .{ .repo = "/Users/dev/projects/simple-agent" } });
    defer a.deinit(allocator);
    const ca = (try work_store.claimNextQueued()).?;
    defer ca.deinit(allocator);

    const b = try work_store.createJob(.{ .goal = "Deploy NVFP4", .title = "Deploy NVFP4 upgrades", .target = .{ .repo = "/Users/dev/projects/spark-2-infra" } });
    defer b.deinit(allocator);
    const cb = (try work_store.claimNextQueued()).?;
    defer cb.deinit(allocator);

    var projection = try work_store.workProjection();
    defer projection.deinit();
    const roots = try delegation_ui.buildProjectRoots(allocator, projection);
    defer allocator.free(roots);

    const view = View.init(.wide, 20, projection, .{ .work_roots = roots });
    const state: State = .{};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const tmp = arena.allocator();

    try std.testing.expect(view.rowAt(state, 0) == .assistant);
    try std.testing.expect(view.rowAt(state, 1) == .rule);
    const main_line = try renderRow(tmp, view.rowAt(state, 0), 42, null, false, 130_000);
    try std.testing.expect(std.mem.startsWith(u8, main_line, "▎⋔ Assistant"));
    try std.testing.expect(std.mem.indexOf(u8, main_line, "main") != null);
    try std.testing.expect(codeshape.displayWidth(main_line) <= 41);
    const back_line = try renderRow(tmp, view.rowAt(state, 0), 42, 1, false, 130_000);
    try std.testing.expect(std.mem.startsWith(u8, back_line, " ⋔ Assistant"));
    try std.testing.expect(std.mem.indexOf(u8, back_line, "← main") != null);
    try std.testing.expect(codeshape.displayWidth(back_line) <= 41);

    try std.testing.expectEqualStrings("simple-agent", view.rowAt(state, 3).folder.label);
    try std.testing.expect(view.rowAt(state, 4).job.indented);
    try std.testing.expectEqualStrings("spark-2-infra", view.rowAt(state, 5).folder.label);

    const folder_line = try renderRow(tmp, view.rowAt(state, 3), 42, null, false, 130_000);
    try std.testing.expect(std.mem.indexOf(u8, folder_line, "▾ simple-agent") != null);
    const job_line = try renderRow(tmp, view.rowAt(state, 4), 42, null, false, 130_000);
    try std.testing.expect(std.mem.indexOf(u8, job_line, "#1 · 2m") != null);
    try std.testing.expect(codeshape.displayWidth(job_line) <= 41);

    const cjk_job = try work_store.createJob(.{ .goal = "CJK", .title = "字界👋🏽漢字テスト長いタイトル" });
    defer cjk_job.deinit(allocator);
    var p2 = try work_store.workProjection();
    defer p2.deinit();
    const cjk_row = Row{ .job = .{ .entry = p2.entries[2] } };
    for ([_]usize{ min_width, 21, 34, 42 }) |w| {
        const rendered = try renderRow(tmp, cjk_row, w, null, false, 130_000);
        try std.testing.expect(codeshape.displayWidth(rendered) <= w - 1);
    }
}

test "dock auto-shows armed jobs but explicit collapse always hides the rail" {
    const allocator = std.testing.allocator;
    var work_store = store.Store.initInMemory(allocator, std.testing.io);
    defer work_store.deinit();
    work_store.now_ms_override = 10_000;

    const timer = try work_store.createJob(.{
        .goal = "Armed check",
        .title = "Armed check",
        .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 40_000 } } },
    });
    defer timer.deinit(allocator);

    var projection = try work_store.workProjection();
    defer projection.deinit();
    try std.testing.expectEqual(@as(usize, 1), projection.armed_count);

    const auto_dock = dock(132, true, .auto, projection, null);
    try std.testing.expectEqual(Mode.wide, auto_dock.mode);
    try std.testing.expect(auto_dock.cols > 0);

    const collapsed_dock = dock(132, true, .collapsed, projection, null);
    try std.testing.expectEqual(Mode.hidden, collapsed_dock.mode);
    try std.testing.expectEqual(@as(usize, 0), collapsed_dock.cols);

    const pinned_dock = dock(132, true, .pinned, projection, null);
    try std.testing.expectEqual(Mode.wide, pinned_dock.mode);
    try std.testing.expectEqual(auto_dock.cols, pinned_dock.cols);

    const armed_only: store.WorkProjection = .{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .version = 1,
        .entries = &.{},
        .need_you = 0,
        .ambient = 0,
        .armed_count = 1,
    };
    try std.testing.expectEqual(Mode.wide, dock(132, true, .auto, armed_only, null).mode);
    try std.testing.expectEqual(Mode.hidden, dock(132, true, .collapsed, armed_only, null).mode);
}
