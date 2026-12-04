const std = @import("std");
const codeshape = @import("codeshape.zig");
const metrics = @import("metrics.zig");

const ansi_reset = "\x1b[0m";
const ansi_dim = "\x1b[2m";
const ansi_cyan = "\x1b[36m";
const ansi_red = "\x1b[38;2;255;77;141m";
const ansi_reason_fg = "\x1b[38;2;136;136;136m";
const ansi_failed_reason_fg = "\x1b[38;2;168;168;168m";

const indent = "  ";
const ellipsis = "…";
const max_expanded_output_lines: usize = 64;

pub const ToolState = enum {
    running,
    success,
    failed,
};

pub const ToolReasoningMode = enum {
    single_line,
    codeshape,

    pub fn parse(text: []const u8) ?ToolReasoningMode {
        if (std.ascii.eqlIgnoreCase(text, "single_line") or
            std.ascii.eqlIgnoreCase(text, "single") or
            std.ascii.eqlIgnoreCase(text, "compact"))
        {
            return .single_line;
        }
        if (std.ascii.eqlIgnoreCase(text, "codeshape") or
            std.ascii.eqlIgnoreCase(text, "multiline"))
        {
            return .codeshape;
        }
        return null;
    }

    pub fn name(self: ToolReasoningMode) []const u8 {
        return switch (self) {
            .single_line => "single_line",
            .codeshape => "codeshape",
        };
    }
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
    output_revision: u64 = 0,
    cached_omitted_lines: ?usize = null,
    cached_output_revision: u64 = 0,
    cached_output_ptr: ?[*]const u8 = null,
    cached_output_len: usize = 0,

    pub fn deinit(self: ToolCard, allocator: std.mem.Allocator) void {
        allocator.free(self.tool_name);
        allocator.free(self.reasoning);
        allocator.free(self.command);
        allocator.free(self.output);
    }

    pub fn setOutput(self: *ToolCard, allocator: std.mem.Allocator, new_output: []u8) void {
        allocator.free(self.output);
        self.output = new_output;
        self.output_revision +%= 1;
        self.cached_omitted_lines = null;
        self.cached_output_ptr = null;
        self.cached_output_len = 0;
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
            .output_revision = self.output_revision,
        };
    }

    pub fn effectiveElapsedMs(self: ToolCard, now_ms: i64) u64 {
        if (self.state != .running) return self.elapsed_ms;
        if (now_ms <= self.started_at_ms) return 0;
        return @intCast(now_ms - self.started_at_ms);
    }

    pub fn plainSummary(self: ToolCard, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const reason = try collapseOneLine(allocator, if (self.reasoning.len > 0) self.reasoning else self.command);
        defer allocator.free(reason);

        var elapsed_buf: [24]u8 = undefined;
        const elapsed = formatElapsed(&elapsed_buf, self.elapsed_ms, self.state != .running);
        const glyph = toolGlyph(self.tool_name);

        return switch (self.state) {
            .running => std.fmt.allocPrint(allocator, "{s} {s}  · {s}", .{ glyph, reason, elapsed }),
            .success => std.fmt.allocPrint(allocator, "{s} {s}  {s}", .{ glyph, reason, elapsed }),
            .failed => if (self.exit_code) |code|
                std.fmt.allocPrint(allocator, "{s} {s}  ✗ exit {d} · {s}", .{ glyph, reason, code, elapsed })
            else
                std.fmt.allocPrint(allocator, "{s} {s}  ✗ error · {s}", .{ glyph, reason, elapsed }),
        };
    }
};

pub fn toolGlyph(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "bash")) return "$";
    if (std.mem.eql(u8, name, "park")) return "◈";
    if (std.mem.eql(u8, name, "recall")) return "?";
    if (std.mem.eql(u8, name, "codemode")) return "λ";
    return "·";
}

pub fn formatElapsed(buf: []u8, milliseconds: u64, subsecond_ms: bool) []const u8 {
    if (milliseconds < 1000) {
        if (!subsecond_ms) return "<1s";
        if (milliseconds == 0) return "<1ms";
        return std.fmt.bufPrint(buf, "{d}ms", .{milliseconds}) catch "<1s";
    }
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
    reasoning_mode: ToolReasoningMode,
    max_reasoning_lines: ?usize,
) error{OutOfMemory}![][]u8 {
    var local_card = card;
    return renderCardMut(allocator, &local_card, viewport_width, color, expanded, now_ms, reasoning_mode, max_reasoning_lines);
}

pub fn renderCardMut(
    allocator: std.mem.Allocator,
    card: *ToolCard,
    viewport_width: usize,
    color: bool,
    expanded: bool,
    now_ms: i64,
    reasoning_mode: ToolReasoningMode,
    max_reasoning_lines: ?usize,
) error{OutOfMemory}![][]u8 {
    const width = @max(viewport_width, 1);

    const target = try collapseOneLine(allocator, card.command);
    defer allocator.free(target);
    const reason = try collapseOneLine(allocator, if (card.reasoning.len > 0) card.reasoning else target);
    defer allocator.free(reason);

    var elapsed_buf: [24]u8 = undefined;
    const elapsed = formatElapsed(&elapsed_buf, card.effectiveElapsedMs(now_ms), card.state != .running);

    var rows: std.ArrayList([]u8) = .empty;
    errdefer {
        for (rows.items) |row| allocator.free(row);
        rows.deinit(allocator);
    }

    const line_cap: ?usize = if (expanded) null else if (max_reasoning_lines) |limit| (if (limit > 0) limit else null) else null;

    if (reasoning_mode == .codeshape and std.mem.trim(u8, card.reasoning, " \t\r\n").len > 0) {
        try appendCodeShapeHeaderLines(allocator, &rows, card.*, elapsed, width, color, line_cap);
    } else {
        try rows.append(allocator, try renderHeaderLine(allocator, card.*, reason, elapsed, width, color));
    }

    if (expanded and card.state != .running) {
        try appendExpandedLines(allocator, &rows, card, width, color);
    } else if (card.state == .failed and target.len > 0) {
        try rows.append(allocator, try renderFailedCommandLine(allocator, target, width, color));
    }

    return rows.toOwnedSlice(allocator);
}

fn appendCodeShapeHeaderLines(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    card: ToolCard,
    elapsed: []const u8,
    width: usize,
    color: bool,
    max_lines: ?usize,
) error{OutOfMemory}!void {
    const glyph = toolGlyph(card.tool_name);
    const tail = try buildTail(allocator, card, elapsed, color);
    defer allocator.free(tail);

    const glyph_prefix = try buildGlyphPrefix(allocator, card.state, glyph, color);
    defer allocator.free(glyph_prefix);
    const prefix_cols = codeshape.displayWidth(glyph_prefix);
    if (width <= prefix_cols) {
        const fallback = try collapseOneLine(allocator, card.reasoning);
        defer allocator.free(fallback);
        try out.append(allocator, try renderHeaderLine(allocator, card, fallback, elapsed, width, color));
        return;
    }
    const body_width = width - prefix_cols;

    const shaped = try codeshape.formatProseStyled(allocator, card.reasoning, body_width, .{
        .color = color,
        .layout = .codeshape,
    });
    defer codeshape.freeRows(allocator, shaped);

    if (shaped.len == 0) {
        const fallback = try collapseOneLine(allocator, card.reasoning);
        defer allocator.free(fallback);
        try out.append(allocator, try renderHeaderLine(allocator, card, fallback, elapsed, width, color));
        return;
    }

    const truncated = if (max_lines) |limit| shaped.len > limit else false;
    const visible_count = if (max_lines) |limit| @min(shaped.len, limit) else shaped.len;

    const tail_width = codeshape.displayWidth(tail);
    for (shaped[0..visible_count], 0..) |line, idx| {
        const prefix = if (idx == 0) glyph_prefix else indent;
        const toned = if (color)
            try applyMutedTone(allocator, line, card.state)
        else
            try allocator.dupe(u8, line);
        defer allocator.free(toned);

        const combined = try std.mem.concat(allocator, u8, &.{ prefix, toned });
        if (idx + 1 < visible_count) {
            try out.append(allocator, combined);
            continue;
        }

        if (truncated) {
            defer allocator.free(combined);
            if (tail_width + 3 >= width) {
                try out.append(allocator, try truncateAnsi(allocator, tail, width, color));
                continue;
            }
            const head_budget = width - tail_width - 2;
            const head_width = codeshape.displayWidth(combined);
            const fitted = if (head_width + 1 <= head_budget)
                (if (color)
                    try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ combined, ansi_dim, ellipsis, ansi_reset })
                else
                    try std.fmt.allocPrint(allocator, "{s}{s}", .{ combined, ellipsis }))
            else
                try truncateAnsi(allocator, combined, head_budget, color);
            defer allocator.free(fitted);
            try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}  {s}", .{ fitted, tail }));
            continue;
        }

        if (codeshape.displayWidth(combined) + 2 + tail_width <= width) {
            defer allocator.free(combined);
            try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}  {s}", .{ combined, tail }));
        } else {
            try out.append(allocator, combined);
            const tail_line = try std.fmt.allocPrint(allocator, "{s}{s}", .{ indent, tail });
            defer allocator.free(tail_line);
            try out.append(allocator, try truncateAnsi(allocator, tail_line, width, color));
        }
    }
}

pub fn applyReasoningTone(
    allocator: std.mem.Allocator,
    line: []const u8,
) error{OutOfMemory}![]u8 {
    return applyMutedTone(allocator, line, .success);
}

fn applyMutedTone(
    allocator: std.mem.Allocator,
    line: []const u8,
    state: ToolState,
) error{OutOfMemory}![]u8 {
    const base_fg = if (state == .failed) ansi_failed_reason_fg else ansi_reason_fg;
    const default_fg = codeshape.palette.default_fg;
    const bold = codeshape.palette.bold;
    const normal_weight = codeshape.palette.normal_weight;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (state != .failed) try out.appendSlice(allocator, ansi_dim);
    try out.appendSlice(allocator, base_fg);

    var index: usize = 0;
    while (index < line.len) {
        if (std.mem.startsWith(u8, line[index..], default_fg)) {
            try out.appendSlice(allocator, base_fg);
            index += default_fg.len;
            continue;
        }
        if (state != .failed and std.mem.startsWith(u8, line[index..], bold)) {
            try out.appendSlice(allocator, normal_weight);
            try out.appendSlice(allocator, bold);
            index += bold.len;
            continue;
        }
        if (state != .failed and std.mem.startsWith(u8, line[index..], normal_weight)) {
            try out.appendSlice(allocator, normal_weight);
            try out.appendSlice(allocator, ansi_dim);
            index += normal_weight.len;
            continue;
        }
        try out.append(allocator, line[index]);
        index += 1;
    }

    try out.appendSlice(allocator, ansi_reset);
    return out.toOwnedSlice(allocator);
}

fn buildGlyphPrefix(
    allocator: std.mem.Allocator,
    state: ToolState,
    glyph: []const u8,
    color: bool,
) error{OutOfMemory}![]u8 {
    if (!color) return std.fmt.allocPrint(allocator, "{s} ", .{glyph});
    return switch (state) {
        .running => std.fmt.allocPrint(allocator, "{s}{s}{s} ", .{ ansi_cyan, glyph, ansi_reset }),
        .success => std.fmt.allocPrint(allocator, "{s}{s}{s} ", .{ ansi_dim, glyph, ansi_reset }),
        .failed => std.fmt.allocPrint(allocator, "{s}{s}{s} ", .{ ansi_red, glyph, ansi_reset }),
    };
}

fn renderHeaderLine(
    allocator: std.mem.Allocator,
    card: ToolCard,
    reason: []const u8,
    elapsed: []const u8,
    width: usize,
    color: bool,
) error{OutOfMemory}![]u8 {
    const glyph = toolGlyph(card.tool_name);
    const tail = try buildTail(allocator, card, elapsed, color);
    defer allocator.free(tail);

    const head = try buildHead(allocator, card.state, glyph, reason, color);
    defer allocator.free(head);

    const tail_width = codeshape.displayWidth(tail);
    const head_width = codeshape.displayWidth(head);

    if (head_width + 2 + tail_width <= width) {
        return std.fmt.allocPrint(allocator, "{s}  {s}", .{ head, tail });
    }
    if (tail_width + 3 >= width) {
        return truncateAnsi(allocator, tail, width, color);
    }

    const head_budget = width - tail_width - 2;
    const fitted_head = try truncateAnsi(allocator, head, head_budget, color);
    defer allocator.free(fitted_head);
    return std.fmt.allocPrint(allocator, "{s}  {s}", .{ fitted_head, tail });
}

fn buildHead(
    allocator: std.mem.Allocator,
    state: ToolState,
    glyph: []const u8,
    reason: []const u8,
    color: bool,
) error{OutOfMemory}![]u8 {
    if (reason.len == 0) {
        if (!color) return allocator.dupe(u8, glyph);
        return switch (state) {
            .running => std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ ansi_cyan, glyph, ansi_reset }),
            .success => std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ ansi_dim, glyph, ansi_reset }),
            .failed => std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ ansi_red, glyph, ansi_reset }),
        };
    }

    const highlighted = try codeshape.highlightProse(allocator, reason, false);
    defer allocator.free(highlighted);

    if (!color) {
        const plain = try codeshape.stripAnsi(allocator, highlighted);
        defer allocator.free(plain);
        return std.fmt.allocPrint(allocator, "{s} {s}", .{ glyph, plain });
    }

    const glyph_prefix = try buildGlyphPrefix(allocator, state, glyph, true);
    defer allocator.free(glyph_prefix);
    const toned = try applyMutedTone(allocator, highlighted, state);
    defer allocator.free(toned);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ glyph_prefix, toned });
}

fn buildTail(
    allocator: std.mem.Allocator,
    card: ToolCard,
    elapsed: []const u8,
    color: bool,
) error{OutOfMemory}![]u8 {
    switch (card.state) {
        .running => return if (color)
            std.fmt.allocPrint(allocator, "{s}· {s}{s}", .{ ansi_dim, elapsed, ansi_reset })
        else
            std.fmt.allocPrint(allocator, "· {s}", .{elapsed}),
        .success => return if (color)
            std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ ansi_dim, elapsed, ansi_reset })
        else
            allocator.dupe(u8, elapsed),
        .failed => {
            var status_buf: [24]u8 = undefined;
            const status = if (card.exit_code) |code|
                std.fmt.bufPrint(&status_buf, "✗ exit {d}", .{code}) catch "✗ error"
            else
                "✗ error";
            return if (color)
                std.fmt.allocPrint(allocator, "{s}{s}{s} {s}· {s}{s}", .{ ansi_red, status, ansi_reset, ansi_dim, elapsed, ansi_reset })
            else
                std.fmt.allocPrint(allocator, "{s} · {s}", .{ status, elapsed });
        },
    }
}

fn renderFailedCommandLine(
    allocator: std.mem.Allocator,
    target: []const u8,
    width: usize,
    color: bool,
) error{OutOfMemory}![]u8 {
    const raw = if (color)
        try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ indent, ansi_dim, target, ansi_reset })
    else
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ indent, target });
    defer allocator.free(raw);
    return truncateAnsi(allocator, raw, width, color);
}

fn appendExpandedLines(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    card: *ToolCard,
    width: usize,
    color: bool,
) error{OutOfMemory}!void {
    const trimmed_cmd = std.mem.trimEnd(u8, card.command, " \t\r\n");
    if (trimmed_cmd.len > 0) {
        const glyph = toolGlyph(card.tool_name);
        var glyph_prefix_buf: [8]u8 = undefined;
        const first_prefix = std.fmt.bufPrint(&glyph_prefix_buf, "{s} ", .{glyph}) catch "$ ";
        var cmd_lines = std.mem.splitScalar(u8, trimmed_cmd, '\n');
        var line_idx: usize = 0;
        while (cmd_lines.next()) |raw_line| : (line_idx += 1) {
            const expanded = try expandTabs(allocator, std.mem.trimEnd(u8, raw_line, "\r"));
            defer allocator.free(expanded);
            const prefix = if (line_idx == 0) first_prefix else "  ";
            const raw = if (color)
                try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}{s}", .{ indent, ansi_cyan, prefix, expanded, ansi_reset })
            else
                try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ indent, prefix, expanded });
            defer allocator.free(raw);
            try out.append(allocator, try truncateAnsi(allocator, raw, width, color));
        }
    }

    const trimmed_out = std.mem.trimEnd(u8, card.output, " \t\r\n");
    if (trimmed_out.len > 0) {
        const cache_hit = card.cached_omitted_lines != null and
            card.cached_output_revision == card.output_revision and
            card.cached_output_ptr == trimmed_out.ptr and
            card.cached_output_len == trimmed_out.len;
        var out_lines = std.mem.splitScalar(u8, trimmed_out, '\n');
        var emitted: usize = 0;
        var omitted: usize = 0;
        while (out_lines.next()) |raw_line| {
            metrics.recordToolOutputBytesScanned(raw_line.len);
            if (emitted < max_expanded_output_lines) {
                const expanded = try expandTabs(allocator, std.mem.trimEnd(u8, raw_line, "\r"));
                defer allocator.free(expanded);
                const raw = if (color)
                    try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ indent, ansi_dim, expanded, ansi_reset })
                else
                    try std.fmt.allocPrint(allocator, "{s}{s}", .{ indent, expanded });
                defer allocator.free(raw);
                try out.append(allocator, try truncateAnsi(allocator, raw, width, color));
                emitted += 1;
                if (cache_hit and emitted == max_expanded_output_lines) {
                    omitted = card.cached_omitted_lines.?;
                    break;
                }
            } else {
                omitted += 1;
            }
        }
        if (!cache_hit) {
            card.cached_omitted_lines = omitted;
            card.cached_output_revision = card.output_revision;
            card.cached_output_ptr = trimmed_out.ptr;
            card.cached_output_len = trimmed_out.len;
        }
        if (omitted > 0) {
            var note_buf: [64]u8 = undefined;
            const note = std.fmt.bufPrint(&note_buf, "… ({d} more lines)", .{omitted}) catch "… (more lines)";
            const raw = if (color)
                try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ indent, ansi_dim, note, ansi_reset })
            else
                try std.fmt.allocPrint(allocator, "{s}{s}", .{ indent, note });
            defer allocator.free(raw);
            try out.append(allocator, try truncateAnsi(allocator, raw, width, color));
        }
    }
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
        const esc_len = codeshape.escapeSequenceLen(text, index);
        if (esc_len > 0) {
            try out.appendSlice(allocator, text[index .. index + esc_len]);
            index += esc_len;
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

test "renders quiet single-line glyph and reason, preserves elapsed tail on narrow width, and expands on Ctrl+O" {
    const allocator = std.testing.allocator;
    const card = ToolCard{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("run the full test suite to confirm green"),
        .command = @constCast("zig build test --summary all"),
        .output = @constCast("all 87 tests passed\n\tzero leaks"),
        .state = .success,
        .exit_code = 0,
        .elapsed_ms = 2300,
    };

    const collapsed = try renderCard(allocator, card, 30, true, false, 0, .single_line, null);
    defer codeshape.freeRows(allocator, collapsed);
    try std.testing.expectEqual(@as(usize, 1), collapsed.len);
    try std.testing.expect(codeshape.displayWidth(collapsed[0]) <= 30);

    const plain = try codeshape.stripAnsi(allocator, collapsed[0]);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.startsWith(u8, plain, "$ run the full"));
    try std.testing.expect(std.mem.endsWith(u8, plain, "  2s"));

    const expanded = try renderCard(allocator, card, 60, false, true, 0, .single_line, null);
    defer codeshape.freeRows(allocator, expanded);
    try std.testing.expectEqual(@as(usize, 4), expanded.len);
    try std.testing.expectEqualStrings("$ run the full test suite to confirm green  2s", expanded[0]);
    try std.testing.expectEqualStrings("  $ zig build test --summary all", expanded[1]);
    try std.testing.expectEqualStrings("  all 87 tests passed", expanded[2]);
    try std.testing.expectEqualStrings("          zero leaks", expanded[3]);
}

test "auto-reveals failed command on non-zero exit and ticks running elapsed time on one line" {
    const allocator = std.testing.allocator;

    const running = ToolCard{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("build project"),
        .command = @constCast("zig build"),
        .output = @constCast(""),
        .state = .running,
        .started_at_ms = 10_000,
    };
    const run_rows = try renderCard(allocator, running, 50, false, true, 14_200, .single_line, null);
    defer codeshape.freeRows(allocator, run_rows);
    try std.testing.expectEqual(@as(usize, 1), run_rows.len);
    try std.testing.expectEqualStrings("$ build project  · 4s", run_rows[0]);

    const failed = ToolCard{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("lint changed files"),
        .command = @constCast("zig build lint-check"),
        .output = @constCast("comment found"),
        .state = .failed,
        .exit_code = 1,
        .elapsed_ms = 1200,
    };
    const fail_rows = try renderCard(allocator, failed, 60, false, false, 0, .single_line, null);
    defer codeshape.freeRows(allocator, fail_rows);
    try std.testing.expectEqual(@as(usize, 2), fail_rows.len);
    try std.testing.expectEqualStrings("$ lint changed files  ✗ exit 1 · 1s", fail_rows[0]);
    try std.testing.expectEqualStrings("  zig build lint-check", fail_rows[1]);
}

test "renders multiline CodeShape tool reasoning with clause indentation, semantic color, and elapsed tail" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(ToolReasoningMode.single_line, ToolReasoningMode.parse("single_line").?);
    try std.testing.expectEqual(ToolReasoningMode.single_line, ToolReasoningMode.parse("compact").?);
    try std.testing.expectEqual(ToolReasoningMode.codeshape, ToolReasoningMode.parse("codeshape").?);
    try std.testing.expectEqual(ToolReasoningMode.codeshape, ToolReasoningMode.parse("multiline").?);
    try std.testing.expect(ToolReasoningMode.parse("bogus") == null);

    const card = ToolCard{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("Inspect the event log before retrying the write because duplicate appends break replay."),
        .command = @constCast("tail -n 20 .simplex/events.log"),
        .output = @constCast("ok"),
        .state = .success,
        .exit_code = 0,
        .elapsed_ms = 2100,
    };

    const rows = try renderCard(allocator, card, 64, true, false, 0, .codeshape, null);
    defer codeshape.freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 3), rows.len);
    for (rows) |row| {
        try std.testing.expect(codeshape.displayWidth(row) <= 64);
    }

    const r0 = try codeshape.stripAnsi(allocator, rows[0]);
    defer allocator.free(r0);
    const r1 = try codeshape.stripAnsi(allocator, rows[1]);
    defer allocator.free(r1);
    const r2 = try codeshape.stripAnsi(allocator, rows[2]);
    defer allocator.free(r2);

    try std.testing.expectEqualStrings("$ Inspect the event log", r0);
    try std.testing.expectEqualStrings("    before retrying the write", r1);
    try std.testing.expectEqualStrings("      because duplicate appends break replay.  2s", r2);
    try std.testing.expect(std.mem.indexOf(u8, rows[0], ansi_dim ++ ansi_reason_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[1], codeshape.palette.keyword ++ "before" ++ ansi_reason_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[2], codeshape.palette.keyword ++ "because" ++ ansi_reason_fg) != null);

    const capped = try renderCard(allocator, card, 64, true, false, 0, .codeshape, 2);
    defer codeshape.freeRows(allocator, capped);
    try std.testing.expectEqual(@as(usize, 2), capped.len);
    const c1 = try codeshape.stripAnsi(allocator, capped[1]);
    defer allocator.free(c1);
    try std.testing.expectEqualStrings("    before retrying the write…  2s", c1);

    const expanded_capped = try renderCard(allocator, card, 64, false, true, 0, .codeshape, 2);
    defer codeshape.freeRows(allocator, expanded_capped);
    try std.testing.expectEqual(@as(usize, 5), expanded_capped.len);
    try std.testing.expectEqualStrings("      because duplicate appends break replay.  2s", expanded_capped[2]);
}

test "formats sub-second completed tool durations in milliseconds while keeping running state under 1s quiet" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("<1ms", formatElapsed(&buf, 0, true));
    try std.testing.expectEqualStrings("42ms", formatElapsed(&buf, 42, true));
    try std.testing.expectEqualStrings("999ms", formatElapsed(&buf, 999, true));
    try std.testing.expectEqualStrings("1s", formatElapsed(&buf, 1000, true));
    try std.testing.expectEqualStrings("<1s", formatElapsed(&buf, 250, false));
}

test "renders recall tool card collapsed by default and expands matches directly without redundant query line" {
    const allocator = std.testing.allocator;
    const card = ToolCard{
        .tool_name = @constCast("recall"),
        .reasoning = @constCast("recall \"LOSSLESS_TAIL_OK\" (2 matches)"),
        .command = @constCast(""),
        .output = @constCast("1. bash result\n   exit 0 · LOSSLESS_TAIL_OK"),
        .state = .success,
        .elapsed_ms = 3,
    };

    const collapsed = try renderCard(allocator, card, 60, false, false, 0, .codeshape, null);
    defer codeshape.freeRows(allocator, collapsed);
    try std.testing.expectEqual(@as(usize, 1), collapsed.len);
    try std.testing.expectEqualStrings("? recall \"LOSSLESS_TAIL_OK\" (2 matches)  3ms", collapsed[0]);

    const expanded = try renderCard(allocator, card, 60, false, true, 0, .codeshape, null);
    defer codeshape.freeRows(allocator, expanded);
    try std.testing.expectEqual(@as(usize, 3), expanded.len);
    try std.testing.expectEqualStrings("? recall \"LOSSLESS_TAIL_OK\" (2 matches)  3ms", expanded[0]);
    try std.testing.expectEqualStrings("  1. bash result", expanded[1]);
    try std.testing.expectEqualStrings("     exit 0 · LOSSLESS_TAIL_OK", expanded[2]);
}

test "renders Markdown inline code and bold inside tool reasoning in both single-line and CodeShape modes" {
    const allocator = std.testing.allocator;
    const card = ToolCard{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("`git status` to verify **clean** working tree"),
        .command = @constCast("git status --short"),
        .output = @constCast(""),
        .state = .success,
        .exit_code = 0,
        .elapsed_ms = 12,
    };

    const single = try renderCard(allocator, card, 80, true, false, 0, .single_line, null);
    defer codeshape.freeRows(allocator, single);
    try std.testing.expectEqual(@as(usize, 1), single.len);
    try std.testing.expect(std.mem.indexOf(u8, single[0], codeshape.palette.inline_code ++ "git status") != null);
    try std.testing.expect(std.mem.indexOf(u8, single[0], codeshape.palette.normal_weight ++ codeshape.palette.bold ++ "clean" ++ codeshape.palette.normal_weight ++ ansi_dim) != null);
    const single_plain = try codeshape.stripAnsi(allocator, single[0]);
    defer allocator.free(single_plain);
    try std.testing.expectEqualStrings("$ git status to verify clean working tree  12ms", single_plain);

    const shaped = try renderCard(allocator, card, 80, true, false, 0, .codeshape, null);
    defer codeshape.freeRows(allocator, shaped);
    try std.testing.expect(std.mem.indexOf(u8, shaped[0], codeshape.palette.inline_code ++ "git status") != null);
    try std.testing.expect(std.mem.indexOf(u8, shaped[0], codeshape.palette.normal_weight ++ codeshape.palette.bold ++ "clean" ++ codeshape.palette.normal_weight ++ ansi_dim) != null);
}

test "caches omitted tool output line count across repeated renders and refreshes after output update" {
    const allocator = std.testing.allocator;
    var initial: std.ArrayList(u8) = .empty;
    defer initial.deinit(allocator);
    for (0..120) |i| {
        try initial.print(allocator, "line {d:0>3}: payload text\n", .{i});
    }

    var card: ToolCard = .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, "inspect large output"),
        .command = try allocator.dupe(u8, "cat large.log"),
        .output = try allocator.dupe(u8, initial.items),
        .state = .success,
        .exit_code = 0,
        .elapsed_ms = 10,
    };
    defer card.deinit(allocator);

    const prev_enabled = metrics.enabled;
    metrics.enabled = true;
    defer metrics.enabled = prev_enabled;

    metrics.reset();
    const first = try renderCardMut(allocator, &card, 80, false, true, 0, .codeshape, null);
    defer codeshape.freeRows(allocator, first);
    const first_scanned = metrics.tool_output_bytes_scanned;

    metrics.reset();
    const second = try renderCardMut(allocator, &card, 80, false, true, 0, .codeshape, null);
    defer codeshape.freeRows(allocator, second);
    const second_scanned = metrics.tool_output_bytes_scanned;

    try std.testing.expectEqual(first.len, second.len);
    for (first, second) |a, b| {
        try std.testing.expectEqualStrings(a, b);
    }
    try std.testing.expectEqualStrings("  … (56 more lines)", second[second.len - 1]);
    try std.testing.expect(second_scanned < first_scanned);

    var updated: std.ArrayList(u8) = .empty;
    defer updated.deinit(allocator);
    for (0..150) |i| {
        try updated.print(allocator, "updated {d:0>3}: payload text\n", .{i});
    }
    card.setOutput(allocator, try updated.toOwnedSlice(allocator));

    const third = try renderCardMut(allocator, &card, 80, false, true, 0, .codeshape, null);
    defer codeshape.freeRows(allocator, third);
    try std.testing.expectEqualStrings("  updated 000: payload text", third[2]);
    try std.testing.expectEqualStrings("  … (86 more lines)", third[third.len - 1]);
}
