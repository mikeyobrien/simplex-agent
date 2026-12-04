const std = @import("std");
const codeshape = @import("codeshape.zig");

const ansi_reset = "\x1b[0m";
const ansi_bold = "\x1b[1m";
const ansi_dim = "\x1b[2m";
const ansi_cyan = "\x1b[36m";
const ansi_green = "\x1b[32m";
const ansi_magenta = "\x1b[35m";
const ansi_red = "\x1b[31m";
const ansi_yellow = "\x1b[33m";

const bg_running = "\x1b[48;2;28;32;40m";
const bg_success = "\x1b[48;2;24;38;31m";
const bg_failed = "\x1b[48;2;46;24;27m";

const indent = "  ";
const arrow = "→";
const ellipsis = "…";
const max_expanded_output_lines: usize = 64;

pub const ToolState = enum {
    running,
    success,
    failed,
};

pub const ToolCard = struct {
    tool_name: []u8,
    reasoning: []u8,
    command: []u8,
    output: []u8,
    state: ToolState,
    exit_code: ?i32 = null,
    started_at_ms: i64 = 0,
    elapsed_ms: u64 = 0,

    pub fn deinit(self: ToolCard, allocator: std.mem.Allocator) void {
        allocator.free(self.tool_name);
        allocator.free(self.reasoning);
        allocator.free(self.command);
        allocator.free(self.output);
    }

    pub fn clone(self: ToolCard, allocator: std.mem.Allocator) error{OutOfMemory}!ToolCard {
        const tool_name = try allocator.dupe(u8, self.tool_name);
        errdefer allocator.free(tool_name);
        const reasoning = try allocator.dupe(u8, self.reasoning);
        errdefer allocator.free(reasoning);
        const command = try allocator.dupe(u8, self.command);
        errdefer allocator.free(command);
        const output = try allocator.dupe(u8, self.output);
        return .{
            .tool_name = tool_name,
            .reasoning = reasoning,
            .command = command,
            .output = output,
            .state = self.state,
            .exit_code = self.exit_code,
            .started_at_ms = self.started_at_ms,
            .elapsed_ms = self.elapsed_ms,
        };
    }

    pub fn effectiveElapsedMs(self: ToolCard, now_ms: i64) u64 {
        if (self.state != .running) return self.elapsed_ms;
        if (now_ms <= self.started_at_ms) return 0;
        return @intCast(now_ms - self.started_at_ms);
    }

    pub fn plainSummary(self: ToolCard, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        const goal = try collapseOneLine(allocator, if (self.reasoning.len > 0) self.reasoning else self.command);
        defer allocator.free(goal);
        const target = try collapseOneLine(allocator, self.command);
        defer allocator.free(target);

        try out.appendSlice(allocator, self.tool_name);
        if (goal.len > 0) {
            try out.append(allocator, ' ');
            try out.appendSlice(allocator, goal);
        }
        try out.append(allocator, '\n');
        try out.appendSlice(allocator, indent);
        if (target.len > 0) {
            try out.appendSlice(allocator, target);
            try out.append(allocator, ' ');
        }
        try out.appendSlice(allocator, arrow);
        try out.append(allocator, ' ');
        var elapsed_buf: [24]u8 = undefined;
        const elapsed = formatElapsed(&elapsed_buf, self.elapsed_ms);
        switch (self.state) {
            .running => try out.appendSlice(allocator, elapsed),
            .success => {
                try out.appendSlice(allocator, "done in ");
                try out.appendSlice(allocator, elapsed);
            },
            .failed => {
                if (self.exit_code) |code| {
                    var status_buf: [32]u8 = undefined;
                    const status = std.fmt.bufPrint(&status_buf, "exit {d} in ", .{code}) catch "error in ";
                    try out.appendSlice(allocator, status);
                } else {
                    try out.appendSlice(allocator, "error in ");
                }
                try out.appendSlice(allocator, elapsed);
            },
        }
        return out.toOwnedSlice(allocator);
    }
};

pub fn formatElapsed(buf: []u8, milliseconds: u64) []const u8 {
    if (milliseconds < 1000) return "<1s";
    const seconds = milliseconds / 1000;
    if (seconds < 60) {
        return std.fmt.bufPrint(buf, "{d}s", .{seconds}) catch "<1s";
    }
    const minutes = seconds / 60;
    const rem_sec = seconds % 60;
    if (minutes < 60) {
        return std.fmt.bufPrint(buf, "{d}m {d:0>2}s", .{ minutes, rem_sec }) catch "<1s";
    }
    const hours = minutes / 60;
    const rem_min = minutes % 60;
    return std.fmt.bufPrint(buf, "{d}h {d:0>2}m", .{ hours, rem_min }) catch "<1s";
}

pub fn renderCard(
    allocator: std.mem.Allocator,
    card: ToolCard,
    viewport_width: usize,
    color: bool,
    expanded: bool,
    now_ms: i64,
) error{OutOfMemory}![][]u8 {
    const width = @max(viewport_width, 1);

    const target = try collapseOneLine(allocator, card.command);
    defer allocator.free(target);
    const headline_src = if (card.reasoning.len > 0) card.reasoning else target;
    const headline = try collapseOneLine(allocator, headline_src);
    defer allocator.free(headline);

    var elapsed_buf: [24]u8 = undefined;
    const elapsed = formatElapsed(&elapsed_buf, card.effectiveElapsedMs(now_ms));

    var raw_lines: std.ArrayList([]u8) = .empty;
    defer {
        for (raw_lines.items) |line| allocator.free(line);
        raw_lines.deinit(allocator);
    }

    try raw_lines.append(allocator, try buildHeadline(allocator, card, headline, color));
    try raw_lines.append(allocator, try buildDetailLine(allocator, card, target, elapsed, color));

    if (expanded and card.state != .running) {
        try appendExpandedLines(allocator, &raw_lines, card, color);
    }

    const bg = switch (card.state) {
        .running => bg_running,
        .success => bg_success,
        .failed => bg_failed,
    };

    const rendered = try allocator.alloc([]u8, raw_lines.items.len);
    var built: usize = 0;
    errdefer {
        for (rendered[0..built]) |row| allocator.free(row);
        allocator.free(rendered);
    }

    for (raw_lines.items, 0..) |line, idx| {
        const fitted = try fitToolLine(allocator, line, width, color);
        defer allocator.free(fitted);

        rendered[idx] = if (color)
            try applyBackgroundBand(allocator, fitted, width, bg)
        else
            try allocator.dupe(u8, fitted);
        built += 1;
    }

    return rendered;
}

fn toolColor(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "read") or
        std.mem.eql(u8, name, "grep") or
        std.mem.eql(u8, name, "find") or
        std.mem.eql(u8, name, "ls"))
    {
        return ansi_cyan;
    }
    if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit")) {
        return ansi_yellow;
    }
    return ansi_magenta;
}

fn buildHeadline(
    allocator: std.mem.Allocator,
    card: ToolCard,
    headline: []const u8,
    color: bool,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (card.state == .running) {
        if (color) {
            try out.appendSlice(allocator, ansi_dim ++ "·" ++ ansi_reset ++ " ");
        } else {
            try out.appendSlice(allocator, "· ");
        }
    }

    if (color) {
        try out.appendSlice(allocator, toolColor(card.tool_name));
        try out.appendSlice(allocator, ansi_bold);
        try out.appendSlice(allocator, card.tool_name);
        try out.appendSlice(allocator, ansi_reset);
    } else {
        try out.appendSlice(allocator, card.tool_name);
    }

    if (headline.len > 0) {
        try out.append(allocator, ' ');
        try out.appendSlice(allocator, headline);
    }

    return out.toOwnedSlice(allocator);
}

fn buildDetailLine(
    allocator: std.mem.Allocator,
    card: ToolCard,
    target: []const u8,
    elapsed: []const u8,
    color: bool,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, indent);
    if (target.len > 0) {
        if (color) {
            try out.appendSlice(allocator, ansi_dim);
            try out.appendSlice(allocator, target);
            try out.appendSlice(allocator, ansi_reset);
        } else {
            try out.appendSlice(allocator, target);
        }
        try out.append(allocator, ' ');
    }

    if (color) {
        try out.appendSlice(allocator, ansi_dim ++ arrow ++ ansi_reset ++ " ");
    } else {
        try out.appendSlice(allocator, arrow ++ " ");
    }

    switch (card.state) {
        .running => {
            if (color) {
                try out.appendSlice(allocator, ansi_dim);
                try out.appendSlice(allocator, elapsed);
                try out.appendSlice(allocator, ansi_reset);
            } else {
                try out.appendSlice(allocator, elapsed);
            }
        },
        .success => {
            if (color) {
                try out.appendSlice(allocator, ansi_green ++ "done" ++ ansi_reset ++ " " ++ ansi_dim ++ "in ");
                try out.appendSlice(allocator, elapsed);
                try out.appendSlice(allocator, ansi_reset);
            } else {
                try out.appendSlice(allocator, "done in ");
                try out.appendSlice(allocator, elapsed);
            }
        },
        .failed => {
            var label_buf: [24]u8 = undefined;
            const status = if (card.exit_code) |code|
                std.fmt.bufPrint(&label_buf, "exit {d}", .{code}) catch "error"
            else
                "error";
            if (color) {
                try out.appendSlice(allocator, ansi_red);
                try out.appendSlice(allocator, status);
                try out.appendSlice(allocator, ansi_reset ++ " " ++ ansi_dim ++ "in ");
                try out.appendSlice(allocator, elapsed);
                try out.appendSlice(allocator, ansi_reset);
            } else {
                try out.appendSlice(allocator, status);
                try out.appendSlice(allocator, " in ");
                try out.appendSlice(allocator, elapsed);
            }
        },
    }

    return out.toOwnedSlice(allocator);
}

fn appendExpandedLines(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    card: ToolCard,
    color: bool,
) error{OutOfMemory}!void {
    const trimmed_cmd = std.mem.trimEnd(u8, card.command, " \t\r\n");
    if (trimmed_cmd.len > 0) {
        var cmd_lines = std.mem.splitScalar(u8, trimmed_cmd, '\n');
        var line_idx: usize = 0;
        while (cmd_lines.next()) |raw_line| : (line_idx += 1) {
            const expanded = try expandTabs(allocator, std.mem.trimEnd(u8, raw_line, "\r"));
            defer allocator.free(expanded);
            var row: std.ArrayList(u8) = .empty;
            errdefer row.deinit(allocator);
            try row.appendSlice(allocator, indent);
            if (line_idx == 0) {
                if (color) try row.appendSlice(allocator, ansi_cyan);
                try row.appendSlice(allocator, "$ ");
            } else {
                if (color) try row.appendSlice(allocator, ansi_cyan);
                try row.appendSlice(allocator, "  ");
            }
            try row.appendSlice(allocator, expanded);
            if (color) try row.appendSlice(allocator, ansi_reset);
            try out.append(allocator, try row.toOwnedSlice(allocator));
        }
    }

    const trimmed_out = std.mem.trimEnd(u8, card.output, " \t\r\n");
    if (trimmed_out.len > 0) {
        var out_lines = std.mem.splitScalar(u8, trimmed_out, '\n');
        var emitted: usize = 0;
        var omitted: usize = 0;
        while (out_lines.next()) |raw_line| {
            if (emitted < max_expanded_output_lines) {
                const expanded = try expandTabs(allocator, std.mem.trimEnd(u8, raw_line, "\r"));
                defer allocator.free(expanded);
                var row: std.ArrayList(u8) = .empty;
                errdefer row.deinit(allocator);
                try row.appendSlice(allocator, indent);
                if (color) try row.appendSlice(allocator, ansi_dim);
                try row.appendSlice(allocator, expanded);
                if (color) try row.appendSlice(allocator, ansi_reset);
                try out.append(allocator, try row.toOwnedSlice(allocator));
                emitted += 1;
            } else {
                omitted += 1;
            }
        }
        if (omitted > 0) {
            var note_buf: [64]u8 = undefined;
            const note = std.fmt.bufPrint(&note_buf, "… ({d} more lines)", .{omitted}) catch "… (more lines)";
            var row: std.ArrayList(u8) = .empty;
            errdefer row.deinit(allocator);
            try row.appendSlice(allocator, indent);
            if (color) try row.appendSlice(allocator, ansi_dim);
            try row.appendSlice(allocator, note);
            if (color) try row.appendSlice(allocator, ansi_reset);
            try out.append(allocator, try row.toOwnedSlice(allocator));
        }
    }
}

pub fn fitToolLine(
    allocator: std.mem.Allocator,
    line: []const u8,
    width: usize,
    color: bool,
) error{OutOfMemory}![]u8 {
    const max = @max(width, 1);
    if (codeshape.displayWidth(line) <= max) {
        return allocator.dupe(u8, line);
    }

    const arrow_pos = std.mem.indexOf(u8, line, arrow) orelse {
        return truncateAnsi(allocator, line, max, color);
    };

    const tail_start = if (arrow_pos >= ansi_dim.len and std.mem.eql(u8, line[arrow_pos - ansi_dim.len .. arrow_pos], ansi_dim))
        arrow_pos - ansi_dim.len
    else
        arrow_pos;

    const tail = line[tail_start..];
    const tail_width = codeshape.displayWidth(tail);
    if (tail_width + 2 >= max) {
        return truncateAnsi(allocator, tail, max, color);
    }

    const head_budget = max - tail_width - 1;
    const head_raw = std.mem.trimEnd(u8, line[0..tail_start], " ");
    const fitted_head = try truncateAnsi(allocator, head_raw, head_budget, color);
    defer allocator.free(fitted_head);

    return std.fmt.allocPrint(allocator, "{s} {s}", .{ fitted_head, tail });
}

fn truncateAnsi(
    allocator: std.mem.Allocator,
    text: []const u8,
    max_cols: usize,
    color: bool,
) error{OutOfMemory}![]u8 {
    if (codeshape.displayWidth(text) <= max_cols) {
        return allocator.dupe(u8, text);
    }
    if (max_cols <= 1) {
        return allocator.dupe(u8, ellipsis);
    }

    const budget = max_cols - 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var cols: usize = 0;
    var index: usize = 0;
    var saw_ansi = false;

    while (index < text.len) {
        if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == '[') {
            const start = index;
            index += 2;
            while (index < text.len) : (index += 1) {
                if (text[index] >= 0x40 and text[index] <= 0x7E) {
                    index += 1;
                    break;
                }
            }
            try out.appendSlice(allocator, text[start..index]);
            saw_ansi = true;
            continue;
        }

        const seq_len = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        const step = if (index + seq_len <= text.len) seq_len else 1;
        const cp_width = codeshape.displayWidth(text[index .. index + step]);
        if (cols + cp_width > budget) break;
        try out.appendSlice(allocator, text[index .. index + step]);
        cols += cp_width;
        index += step;
    }

    try out.appendSlice(allocator, ellipsis);
    if (color and saw_ansi) {
        try out.appendSlice(allocator, ansi_reset);
    }
    return out.toOwnedSlice(allocator);
}

fn applyBackgroundBand(
    allocator: std.mem.Allocator,
    fitted: []const u8,
    width: usize,
    bg: []const u8,
) error{OutOfMemory}![]u8 {
    const visible_cols = codeshape.displayWidth(fitted);
    const pad_cols = width -| visible_cols;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, bg);
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, fitted, cursor, ansi_reset)) |pos| {
        try out.appendSlice(allocator, fitted[cursor..pos]);
        try out.appendSlice(allocator, ansi_reset);
        try out.appendSlice(allocator, bg);
        cursor = pos + ansi_reset.len;
    }
    try out.appendSlice(allocator, fitted[cursor..]);
    try out.appendNTimes(allocator, ' ', pad_cols);
    try out.appendSlice(allocator, ansi_reset);

    return out.toOwnedSlice(allocator);
}

fn collapseOneLine(allocator: std.mem.Allocator, input: []const u8) error{OutOfMemory}![]u8 {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var last_space = false;
    for (trimmed) |byte| {
        const is_ws = byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
        if (is_ws) {
            if (!last_space) {
                try out.append(allocator, ' ');
                last_space = true;
            }
        } else {
            try out.append(allocator, byte);
            last_space = false;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn expandTabs(allocator: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var col: usize = 0;
    var index: usize = 0;
    while (index < line.len) {
        if (line[index] == '\t') {
            const spaces = 8 - (col % 8);
            try out.appendNTimes(allocator, ' ', spaces);
            col += spaces;
            index += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(line[index]) catch 1;
        const step = if (index + seq_len <= line.len) seq_len else 1;
        try out.appendSlice(allocator, line[index .. index + step]);
        col += codeshape.displayWidth(line[index .. index + step]);
        index += step;
    }
    return out.toOwnedSlice(allocator);
}

test "formats elapsed durations across sub-second, second, minute, and hour ranges" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("<1s", formatElapsed(&buf, 420));
    try std.testing.expectEqualStrings("3s", formatElapsed(&buf, 3400));
    try std.testing.expectEqualStrings("2m 05s", formatElapsed(&buf, 125_000));
    try std.testing.expectEqualStrings("1h 02m", formatElapsed(&buf, 3_720_000));
}

test "renders 2-line tinted tool card preserving result tail on narrow viewports and expanding on Ctrl+O" {
    const allocator = std.testing.allocator;
    const card = ToolCard{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("run the full test suite to confirm green"),
        .command = @constCast("zig build test --summary all --verbose-output-flag"),
        .output = @constCast("all 84 tests passed\n\tzero leaks"),
        .state = .success,
        .exit_code = 0,
        .elapsed_ms = 2300,
    };

    const collapsed = try renderCard(allocator, card, 38, true, false, 0);
    defer codeshape.freeRows(allocator, collapsed);
    try std.testing.expectEqual(@as(usize, 2), collapsed.len);
    try std.testing.expect(std.mem.startsWith(u8, collapsed[0], bg_success));
    try std.testing.expectEqual(@as(usize, 38), codeshape.displayWidth(collapsed[0]));
    try std.testing.expectEqual(@as(usize, 38), codeshape.displayWidth(collapsed[1]));

    const plain_line2 = try codeshape.stripAnsi(allocator, collapsed[1]);
    defer allocator.free(plain_line2);
    try std.testing.expect(std.mem.indexOf(u8, plain_line2, "→ done in 2s") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_line2, "…") != null);

    const expanded = try renderCard(allocator, card, 60, false, true, 0);
    defer codeshape.freeRows(allocator, expanded);
    try std.testing.expectEqual(@as(usize, 5), expanded.len);
    try std.testing.expectEqualStrings("  $ zig build test --summary all --verbose-output-flag", expanded[2]);
    try std.testing.expectEqualStrings("  all 84 tests passed", expanded[3]);
    try std.testing.expectEqualStrings("          zero leaks", expanded[4]);
}

test "running card shows live dot and ticking elapsed time without expanding while in flight" {
    const allocator = std.testing.allocator;
    const card = ToolCard{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("build the project"),
        .command = @constCast("zig build"),
        .output = @constCast(""),
        .state = .running,
        .started_at_ms = 10_000,
    };

    const rows = try renderCard(allocator, card, 50, false, true, 14_200);
    defer codeshape.freeRows(allocator, rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("· bash build the project", rows[0]);
    try std.testing.expectEqualStrings("  zig build → 4s", rows[1]);
}
