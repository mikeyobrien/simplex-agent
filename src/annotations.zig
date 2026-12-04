const std = @import("std");
const codeshape = @import("codeshape.zig");

pub const margin_gap: usize = 4;
pub const margin_start_col: usize = codeshape.default_target_width + margin_gap;
pub const min_margin_width: usize = 24;
pub const max_margin_width: usize = 44;
pub const min_viewport_for_margin: usize = margin_start_col + min_margin_width;

pub const active_selection_bg = "\x1b[48;2;32;68;106m";
pub const pending_annotation_bg = "\x1b[48;2;30;58;82m";
pub const submitted_annotation_bg = "\x1b[48;2;26;34;44m";
pub const default_bg = "\x1b[49m";
pub const pending_marker_fg = "\x1b[38;2;82;196;218m";
pub const pending_note_fg = "\x1b[38;2;200;214;224m";
pub const submitted_marker_fg = "\x1b[38;2;96;116;128m";
pub const submitted_note_fg = "\x1b[38;2;120;120;120m";
pub const default_fg = "\x1b[39m";

const superscripts = [_][]const u8{
    "¹",
    "²",
    "³",
    "⁴",
    "⁵",
    "⁶",
    "⁷",
    "⁸",
    "⁹",
};

pub const Annotation = struct {
    id: usize,
    entry_index: usize,
    quote: []u8,
    note: []u8,
    submitted: bool = false,

    pub fn deinit(self: Annotation, allocator: std.mem.Allocator) void {
        allocator.free(self.quote);
        allocator.free(self.note);
    }
};

pub const ColumnRange = struct {
    start_col: usize,
    end_col: usize,
};

pub const NormalizedSelection = struct {
    start_row: usize,
    start_col: usize,
    end_row: usize,
    end_col: usize,
};

pub const DragSelection = struct {
    entry_index: usize,
    anchor_row: usize,
    anchor_col: usize,
    focus_row: usize,
    focus_col: usize,
    dragging: bool = false,

    pub fn isCollapsed(self: DragSelection) bool {
        return self.anchor_row == self.focus_row and self.anchor_col == self.focus_col;
    }

    pub fn normalized(self: DragSelection) NormalizedSelection {
        if (self.anchor_row < self.focus_row or
            (self.anchor_row == self.focus_row and self.anchor_col <= self.focus_col))
        {
            return .{
                .start_row = self.anchor_row,
                .start_col = self.anchor_col,
                .end_row = self.focus_row,
                .end_col = self.focus_col,
            };
        }
        return .{
            .start_row = self.focus_row,
            .start_col = self.focus_col,
            .end_row = self.anchor_row,
            .end_col = self.anchor_col,
        };
    }

    pub fn rangeForRow(self: DragSelection, row: usize, row_cols: usize) ?ColumnRange {
        const bounds = self.normalized();
        if (row < bounds.start_row or row > bounds.end_row or row_cols == 0) return null;

        const start_col = if (row == bounds.start_row) @min(bounds.start_col, row_cols) else 0;
        const end_col = if (row == bounds.end_row) @min(bounds.end_col + 1, row_cols) else row_cols;
        if (start_col >= end_col) return null;

        return .{
            .start_col = start_col,
            .end_col = end_col,
        };
    }
};

pub fn extractVisibleColumns(
    allocator: std.mem.Allocator,
    plain_row: []const u8,
    start_col: usize,
    end_col: usize,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;
    var col: usize = 0;
    while (index < plain_row.len and col < end_col) {
        const step = codeshape.utf8SequenceLen(plain_row[index]);
        const next = @min(index + step, plain_row.len);
        const width = codeshape.displayWidth(plain_row[index..next]);
        if (col + width > start_col and col < end_col) {
            try out.appendSlice(allocator, plain_row[index..next]);
        }
        col += width;
        index = next;
    }

    return out.toOwnedSlice(allocator);
}

pub fn cleanExcerptLine(raw_slice: []const u8) []const u8 {
    var slice = std.mem.trim(u8, raw_slice, " \t");
    while (true) {
        if (std.mem.startsWith(u8, slice, "│")) {
            slice = std.mem.trimStart(u8, slice["│".len..], " ");
        } else if (std.mem.startsWith(u8, slice, "▎")) {
            slice = std.mem.trimStart(u8, slice["▎".len..], " ");
        } else {
            break;
        }
    }
    return std.mem.trim(u8, slice, " \t");
}

pub fn applyBackgroundRange(
    allocator: std.mem.Allocator,
    styled_row: []const u8,
    range: ColumnRange,
    bg_code: []const u8,
) error{OutOfMemory}![]u8 {
    if (range.start_col >= range.end_col) return allocator.dupe(u8, styled_row);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;
    var col: usize = 0;
    var active = false;

    while (index < styled_row.len) {
        if (styled_row[index] == 0x1b and index + 1 < styled_row.len and styled_row[index + 1] == '[') {
            const seq_start = index;
            index += 2;
            while (index < styled_row.len) : (index += 1) {
                if (styled_row[index] >= 0x40 and styled_row[index] <= 0x7E) {
                    index += 1;
                    break;
                }
            }
            const seq = styled_row[seq_start..index];
            try out.appendSlice(allocator, seq);
            if (active and (std.mem.eql(u8, seq, "\x1b[0m") or std.mem.eql(u8, seq, default_bg))) {
                try out.appendSlice(allocator, bg_code);
            }
            continue;
        }

        if (!active and col >= range.start_col and col < range.end_col) {
            try out.appendSlice(allocator, bg_code);
            active = true;
        }

        const step = codeshape.utf8SequenceLen(styled_row[index]);
        const next = @min(index + step, styled_row.len);
        const glyph = styled_row[index..next];
        const width = codeshape.displayWidth(glyph);

        try out.appendSlice(allocator, glyph);
        col += width;
        index = next;

        if (active and col >= range.end_col) {
            try out.appendSlice(allocator, default_bg);
            active = false;
        }
    }

    if (active) {
        try out.appendSlice(allocator, default_bg);
    }

    return out.toOwnedSlice(allocator);
}

pub fn findQuoteRange(plain_row: []const u8, quote: []const u8) ?ColumnRange {
    if (quote.len == 0) return null;

    const first_line_end = std.mem.indexOfScalar(u8, quote, '\n') orelse quote.len;
    const needle = std.mem.trim(u8, quote[0..first_line_end], " \t");
    if (needle.len == 0) return null;

    if (std.mem.indexOf(u8, plain_row, needle)) |byte_pos| {
        const start_col = codeshape.displayWidth(plain_row[0..byte_pos]);
        const len_cols = codeshape.displayWidth(needle);
        return .{ .start_col = start_col, .end_col = start_col + len_cols };
    }

    var words = std.mem.tokenizeScalar(u8, needle, ' ');
    const first_word = words.next() orelse return null;
    if (std.mem.indexOf(u8, plain_row, first_word)) |byte_pos| {
        const start_col = codeshape.displayWidth(plain_row[0..byte_pos]);
        const rest_cols = codeshape.displayWidth(plain_row[byte_pos..]);
        const needle_cols = codeshape.displayWidth(needle);
        return .{
            .start_col = start_col,
            .end_col = start_col + @min(rest_cols, needle_cols),
        };
    }

    return null;
}

pub fn formatMarker(buf: []u8, id: usize) []const u8 {
    if (id >= 1 and id <= superscripts.len) {
        return superscripts[id - 1];
    }
    return std.fmt.bufPrint(buf, "[{d}]", .{id}) catch "*";
}

pub fn formatMarginNoteLines(
    allocator: std.mem.Allocator,
    annotation: Annotation,
    margin_width: usize,
    color: bool,
) error{OutOfMemory}![][]u8 {
    var marker_buf: [16]u8 = undefined;
    const marker = formatMarker(&marker_buf, annotation.id);
    const marker_cols = codeshape.displayWidth(marker) + 1;
    const body_width = if (margin_width > marker_cols) margin_width - marker_cols else 1;

    const wrapped = try codeshape.formatProseStyled(allocator, annotation.note, body_width, .{
        .color = false,
        .layout = .ordinary,
    });
    defer codeshape.freeRows(allocator, wrapped);

    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    const marker_fg = if (annotation.submitted) submitted_marker_fg else pending_marker_fg;
    const note_fg = if (annotation.submitted) submitted_note_fg else pending_note_fg;

    const indent = try allocator.alloc(u8, marker_cols);
    defer allocator.free(indent);
    @memset(indent, ' ');

    if (wrapped.len == 0) {
        const line = if (color)
            try std.mem.concat(allocator, u8, &.{ marker_fg, marker, default_fg })
        else
            try allocator.dupe(u8, marker);
        try lines.append(allocator, line);
        return lines.toOwnedSlice(allocator);
    }

    for (wrapped, 0..) |segment, index| {
        const line = if (index == 0) blk: {
            if (color) {
                break :blk try std.mem.concat(allocator, u8, &.{
                    marker_fg,
                    marker,
                    default_fg,
                    " ",
                    note_fg,
                    segment,
                    default_fg,
                });
            }
            break :blk try std.mem.concat(allocator, u8, &.{ marker, " ", segment });
        } else blk: {
            if (color) {
                break :blk try std.mem.concat(allocator, u8, &.{ indent, note_fg, segment, default_fg });
            }
            break :blk try std.mem.concat(allocator, u8, &.{ indent, segment });
        };
        try lines.append(allocator, line);
    }

    return lines.toOwnedSlice(allocator);
}

pub const ComposedRow = struct {
    text: []u8,
    plain: []u8,
};

pub fn composeEntryWithAnnotations(
    allocator: std.mem.Allocator,
    styled_rows: []const []const u8,
    entry_annotations: []const Annotation,
    viewport_width: usize,
    color: bool,
) error{OutOfMemory}![]ComposedRow {
    var rows: std.ArrayList(ComposedRow) = .empty;
    errdefer {
        for (rows.items) |row| {
            allocator.free(row.text);
            allocator.free(row.plain);
        }
        rows.deinit(allocator);
    }

    for (styled_rows) |styled| {
        const plain = try codeshape.stripAnsi(allocator, styled);
        errdefer allocator.free(plain);
        try rows.append(allocator, .{
            .text = try allocator.dupe(u8, styled),
            .plain = plain,
        });
    }

    if (entry_annotations.len == 0) return rows.toOwnedSlice(allocator);

    const anchor_rows = try allocator.alloc(usize, entry_annotations.len);
    defer allocator.free(anchor_rows);

    for (entry_annotations, 0..) |annotation, ann_index| {
        var found_row: usize = 0;
        for (rows.items, 0..) |*row, row_index| {
            if (findQuoteRange(row.plain, annotation.quote)) |range| {
                found_row = row_index;
                if (color) {
                    const bg = if (annotation.submitted) submitted_annotation_bg else pending_annotation_bg;
                    const updated = try applyBackgroundRange(allocator, row.text, range, bg);
                    allocator.free(row.text);
                    row.text = updated;
                }
                break;
            }
        }
        anchor_rows[ann_index] = found_row;
    }

    if (viewport_width < min_viewport_for_margin) {
        return rows.toOwnedSlice(allocator);
    }

    const margin_width = @min(viewport_width - margin_start_col, max_margin_width);
    var next_free_row: usize = 0;

    for (entry_annotations, 0..) |annotation, ann_index| {
        const note_lines = try formatMarginNoteLines(allocator, annotation, margin_width, color);
        defer codeshape.freeRows(allocator, note_lines);

        var target_row = @max(anchor_rows[ann_index], next_free_row);
        for (note_lines) |margin_line| {
            while (target_row >= rows.items.len) {
                try rows.append(allocator, .{
                    .text = try allocator.dupe(u8, ""),
                    .plain = try allocator.dupe(u8, ""),
                });
            }

            const left_cols = codeshape.displayWidth(rows.items[target_row].text);
            if (left_cols + 2 <= margin_start_col) {
                const pad = margin_start_col - left_cols;
                const spaces = try allocator.alloc(u8, pad);
                defer allocator.free(spaces);
                @memset(spaces, ' ');

                const merged = try std.mem.concat(allocator, u8, &.{
                    rows.items[target_row].text,
                    spaces,
                    margin_line,
                });
                allocator.free(rows.items[target_row].text);
                rows.items[target_row].text = merged;
            }
            target_row += 1;
        }
        next_free_row = target_row;
    }

    return rows.toOwnedSlice(allocator);
}

pub fn formatReviewPrompt(
    allocator: std.mem.Allocator,
    annotations: []const Annotation,
    general_comment: []const u8,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var count: usize = 0;
    for (annotations) |annotation| {
        if (annotation.submitted) continue;
        if (count > 0) try out.appendSlice(allocator, "\n\n");
        try out.appendSlice(allocator, "Regarding \"");
        try out.appendSlice(allocator, annotation.quote);
        try out.appendSlice(allocator, "\":\n");
        try out.appendSlice(allocator, annotation.note);
        count += 1;
    }

    const trimmed_comment = std.mem.trim(u8, general_comment, " \t\r\n");
    if (trimmed_comment.len > 0) {
        if (count > 0) try out.appendSlice(allocator, "\n\n");
        try out.appendSlice(allocator, trimmed_comment);
    }

    return out.toOwnedSlice(allocator);
}

test "applies background highlight across ANSI-colored columns without changing display width" {
    const allocator = std.testing.allocator;
    const colored = "before " ++ codeshape.palette.keyword ++ "because" ++ codeshape.palette.default_fg ++ " replay";

    const highlighted = try applyBackgroundRange(allocator, colored, .{ .start_col = 7, .end_col = 14 }, active_selection_bg);
    defer allocator.free(highlighted);

    try std.testing.expectEqual(codeshape.displayWidth(colored), codeshape.displayWidth(highlighted));
    try std.testing.expect(std.mem.indexOf(u8, highlighted, active_selection_bg ++ "because") != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, default_bg) != null);
}

test "places non-overlapping Tufte margin notes beside anchored rows on wide viewports" {
    const allocator = std.testing.allocator;
    const styled_rows = [_][]const u8{
        "The agent records the command",
        "  before it starts the shell",
        "    because replay needs the original decision.",
    };
    const notes = [_]Annotation{
        .{
            .id = 1,
            .entry_index = 1,
            .quote = @constCast("before it starts the shell"),
            .note = @constCast("what if fsync fails here?"),
        },
        .{
            .id = 2,
            .entry_index = 1,
            .quote = @constCast("original decision"),
            .note = @constCast("keep exact bytes"),
        },
    };

    const composed = try composeEntryWithAnnotations(allocator, &styled_rows, &notes, 100, true);
    defer {
        for (composed) |row| {
            allocator.free(row.text);
            allocator.free(row.plain);
        }
        allocator.free(composed);
    }

    try std.testing.expectEqual(@as(usize, 3), composed.len);
    for (composed) |row| {
        try std.testing.expect(codeshape.displayWidth(row.text) <= 100);
    }
    try std.testing.expect(std.mem.indexOf(u8, composed[1].text, "¹") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed[1].text, "what if fsync fails here?") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed[2].text, "²") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed[2].text, "keep exact bytes") != null);
}

test "formats batched pending annotations and optional summary into a single review message" {
    const allocator = std.testing.allocator;
    const notes = [_]Annotation{
        .{
            .id = 1,
            .entry_index = 1,
            .quote = @constCast("old submitted"),
            .note = @constCast("already sent"),
            .submitted = true,
        },
        .{
            .id = 2,
            .entry_index = 1,
            .quote = @constCast("before it starts the shell"),
            .note = @constCast("what if fsync fails?"),
            .submitted = false,
        },
        .{
            .id = 3,
            .entry_index = 1,
            .quote = @constCast("tail -n 20"),
            .note = @constCast("limit to 5 lines"),
            .submitted = false,
        },
    };

    const prompt = try formatReviewPrompt(allocator, &notes, "please revise both");
    defer allocator.free(prompt);

    const expected =
        \\Regarding "before it starts the shell":
        \\what if fsync fails?
        \\
        \\Regarding "tail -n 20":
        \\limit to 5 lines
        \\
        \\please revise both
    ;
    try std.testing.expectEqualStrings(expected, prompt);
}
