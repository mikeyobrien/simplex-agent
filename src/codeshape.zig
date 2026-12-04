const std = @import("std");
const highlight = @import("codeshape_highlight.zig");

pub const palette = highlight.palette;
pub const displayWidth = highlight.displayWidth;
pub const escapeSequenceLen = highlight.escapeSequenceLen;
pub const nextColumnEnd = highlight.nextColumnEnd;
pub const renderedProseWidth = highlight.renderedProseWidth;
pub const stripAnsi = highlight.stripAnsi;
pub const utf8SequenceLen = highlight.utf8SequenceLen;
pub const highlightProse = highlight.highlightProse;

const RowKind = highlight.RowKind;
const ShapedRow = highlight.ShapedRow;

pub const default_target_width: usize = 56;
const spaces_per_indent: usize = 2;
const max_subordinate_depth: usize = 2;
const min_subord_prefix_cols: usize = 14;
const min_coord_prefix_cols: usize = 24;
const min_remaining_cols: usize = 14;
const min_punct_prefix_cols: usize = 18;
const min_punct_remaining_cols: usize = 12;
const min_trailing_segment_cols: usize = 10;
const min_parenthetical_inner_cols: usize = 14;
const soft_break_lookback: usize = 3;

const abbreviations = [_][]const u8{
    "a.m", "approx", "apr", "aug", "co",  "dec", "dr",
    "e.g", "etc",    "feb", "fig", "i.e", "inc", "jan",
    "jr",  "jul",    "jun", "ltd", "mar", "mr",  "mrs",
    "ms",  "no",     "nov", "oct", "p.m", "sep", "sept",
    "sr",  "st",     "u.s", "vol", "vs",
};

pub const LayoutMode = enum {
    ordinary,
    clause_breaks,
    codeshape,
    calm,

    pub fn parse(text: []const u8) ?LayoutMode {
        if (std.ascii.eqlIgnoreCase(text, "ordinary")) return .ordinary;
        if (std.ascii.eqlIgnoreCase(text, "clause_breaks")) return .clause_breaks;
        if (std.ascii.eqlIgnoreCase(text, "codeshape")) return .codeshape;
        if (std.ascii.eqlIgnoreCase(text, "calm") or
            std.ascii.eqlIgnoreCase(text, "calm_codeprose") or
            std.ascii.eqlIgnoreCase(text, "calm-codeprose") or
            std.ascii.eqlIgnoreCase(text, "codeprose"))
        {
            return .calm;
        }
        return null;
    }

    pub fn usesCodeShapeIndent(self: LayoutMode) bool {
        return self == .codeshape or self == .calm;
    }

    pub fn calmProseColors(self: LayoutMode) bool {
        return self == .calm;
    }
};

pub const FormatOptions = struct {
    color: bool = false,
    layout: LayoutMode = .codeshape,
    first_prefix: []const u8 = "",
    rest_prefix: []const u8 = "",
};

pub fn freeRows(allocator: std.mem.Allocator, rows: [][]u8) void {
    for (rows) |row| {
        allocator.free(row);
    }
    allocator.free(rows);
}

pub fn formatLiteral(
    allocator: std.mem.Allocator,
    text: []const u8,
    viewport_width: usize,
) error{OutOfMemory}![][]u8 {
    var rows: std.ArrayList([]u8) = .empty;
    errdefer {
        for (rows.items) |row| allocator.free(row);
        rows.deinit(allocator);
    }

    const width = @max(viewport_width, 1);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        try appendHardWrapped(allocator, &rows, line, width);
    }

    return rows.toOwnedSlice(allocator);
}

pub fn stableMarkdownPrefixLen(text: []const u8) usize {
    var pos: usize = 0;
    var active_fence: ?Fence = null;
    var saw_blank_after_content = false;
    var saw_content = false;
    var last_safe: usize = 0;

    while (pos < text.len) {
        const line_start = pos;
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const raw_line = std.mem.trimEnd(u8, text[line_start..nl], "\r");
        const trimmed = std.mem.trim(u8, raw_line, " \t");
        pos = if (nl < text.len) nl + 1 else text.len;

        if (active_fence) |fence| {
            if (isClosingFence(trimmed, fence)) {
                active_fence = null;
            }
            continue;
        }

        if (trimmed.len == 0) {
            if (saw_content) saw_blank_after_content = true;
            continue;
        }

        if (saw_blank_after_content) {
            const indented = raw_line.len > 0 and (raw_line[0] == ' ' or raw_line[0] == '\t');
            if (!indented) {
                last_safe = line_start;
            }
            saw_blank_after_content = false;
        }

        saw_content = true;
        if (parseFenceHeader(trimmed)) |fence| {
            active_fence = fence;
        }
    }

    return last_safe;
}

pub fn formatProse(
    allocator: std.mem.Allocator,
    text: []const u8,
    viewport_width: usize,
) error{OutOfMemory}![][]u8 {
    return formatProseStyled(allocator, text, viewport_width, .{});
}

pub fn formatProseWithPrefix(
    allocator: std.mem.Allocator,
    text: []const u8,
    viewport_width: usize,
    first_prefix: []const u8,
    rest_prefix: []const u8,
) error{OutOfMemory}![][]u8 {
    return formatProseStyled(allocator, text, viewport_width, .{
        .first_prefix = first_prefix,
        .rest_prefix = rest_prefix,
    });
}

pub fn formatProseStyled(
    allocator: std.mem.Allocator,
    text: []const u8,
    viewport_width: usize,
    options: FormatOptions,
) error{OutOfMemory}![][]u8 {
    const safe_viewport = @max(viewport_width, 1);
    const prefix_cols = @max(displayWidth(options.first_prefix), displayWidth(options.rest_prefix));
    const inner_viewport = if (safe_viewport > prefix_cols) safe_viewport - prefix_cols else 1;
    const target_width = @min(default_target_width, inner_viewport);

    var shaped_rows: std.ArrayList(ShapedRow) = .empty;
    defer {
        for (shaped_rows.items) |row| allocator.free(row.text);
        shaped_rows.deinit(allocator);
    }

    var raw_lines: std.ArrayList([]const u8) = .empty;
    defer raw_lines.deinit(allocator);

    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |raw| {
        try raw_lines.append(allocator, std.mem.trimEnd(u8, raw, "\r"));
    }

    try shapeLines(allocator, &shaped_rows, raw_lines.items, inner_viewport, target_width, options.layout, 0);

    if (shaped_rows.items.len == 0) {
        if (options.first_prefix.len == 0) return try allocator.alloc([]u8, 0);
        const single = try allocator.alloc([]u8, 1);
        errdefer allocator.free(single);
        const prefix_fit = options.first_prefix[0..nextColumnEnd(options.first_prefix, safe_viewport)];
        single[0] = try allocator.dupe(u8, prefix_fit);
        return single;
    }

    var rendered: std.ArrayList([]u8) = .empty;
    errdefer {
        for (rendered.items) |row| allocator.free(row);
        rendered.deinit(allocator);
    }

    if (options.color) {
        try highlight.balanceInlineSpans(allocator, shaped_rows.items);
    }

    const highlight_opts: highlight.HighlightOptions = .{
        .calm_prose = options.layout.calmProseColors(),
    };
    const has_prefix = options.first_prefix.len > 0 or options.rest_prefix.len > 0;
    var emitted_index: usize = 0;
    for (shaped_rows.items) |row| {
        const body = if (options.color)
            try highlight.highlightRowWithOptions(allocator, row, highlight_opts)
        else
            try formatPlainRow(allocator, row);
        defer allocator.free(body);

        try appendViewportFittedRows(
            allocator,
            &rendered,
            body,
            if (has_prefix) options.first_prefix else "",
            if (has_prefix) options.rest_prefix else "",
            safe_viewport,
            &emitted_index,
        );
    }

    return rendered.toOwnedSlice(allocator);
}

fn appendViewportFittedRows(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    body: []const u8,
    first_prefix: []const u8,
    rest_prefix: []const u8,
    safe_viewport: usize,
    emitted_index: *usize,
) error{OutOfMemory}!void {
    const has_prefix = first_prefix.len > 0 or rest_prefix.len > 0;
    if (!has_prefix) {
        if (displayWidth(body) <= safe_viewport) {
            try out.append(allocator, try allocator.dupe(u8, body));
            emitted_index.* += 1;
            return;
        }
        try appendAnsiWrapped(allocator, out, body, safe_viewport);
        emitted_index.* += 1;
        return;
    }

    const prefix_cols = @max(displayWidth(first_prefix), displayWidth(rest_prefix));
    if (safe_viewport <= prefix_cols) {
        const prefix = if (emitted_index.* == 0) first_prefix else rest_prefix;
        const clipped = prefix[0..nextColumnEnd(prefix, safe_viewport)];
        try out.append(allocator, try allocator.dupe(u8, clipped));
        emitted_index.* += 1;
        return;
    }

    const inner_viewport = safe_viewport - prefix_cols;
    if (displayWidth(body) <= inner_viewport) {
        const prefix = if (emitted_index.* == 0) first_prefix else rest_prefix;
        try out.append(allocator, try std.mem.concat(allocator, u8, &.{ prefix, body }));
        emitted_index.* += 1;
        return;
    }

    var chunks: std.ArrayList([]u8) = .empty;
    defer {
        for (chunks.items) |chunk| allocator.free(chunk);
        chunks.deinit(allocator);
    }
    try appendAnsiWrapped(allocator, &chunks, body, inner_viewport);
    for (chunks.items) |chunk| {
        const prefix = if (emitted_index.* == 0) first_prefix else rest_prefix;
        try out.append(allocator, try std.mem.concat(allocator, u8, &.{ prefix, chunk }));
        emitted_index.* += 1;
    }
}

fn appendAnsiWrapped(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    line: []const u8,
    max_cols: usize,
) error{OutOfMemory}!void {
    const limit = @max(max_cols, 1);
    if (line.len == 0 or displayWidth(line) <= limit) {
        try out.append(allocator, try allocator.dupe(u8, line));
        return;
    }

    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);
    var active_ansi: std.ArrayList(u8) = .empty;
    defer active_ansi.deinit(allocator);

    var index: usize = 0;
    var used_cols: usize = 0;
    var saw_ansi = false;
    var in_hyperlink = false;

    while (index < line.len) {
        const esc_len = escapeSequenceLen(line, index);
        if (esc_len > 0) {
            const seq = line[index .. index + esc_len];
            try current.appendSlice(allocator, seq);
            if (std.mem.eql(u8, seq, "\x1b[0m")) {
                active_ansi.clearRetainingCapacity();
            } else if (std.mem.startsWith(u8, seq, "\x1b]8;;")) {
                if (std.mem.eql(u8, seq, "\x1b]8;;\x1b\\") or std.mem.eql(u8, seq, "\x1b]8;;\x07")) {
                    in_hyperlink = false;
                } else {
                    in_hyperlink = true;
                }
                try active_ansi.appendSlice(allocator, seq);
            } else {
                try active_ansi.appendSlice(allocator, seq);
            }
            saw_ansi = true;
            index += esc_len;
            continue;
        }

        const step = utf8SequenceLen(line[index]);
        const next = @min(index + step, line.len);
        const glyph = line[index..next];
        const w = displayWidth(glyph);

        if (used_cols > 0 and used_cols + w > limit) {
            if (in_hyperlink) {
                try current.appendSlice(allocator, "\x1b]8;;\x1b\\");
            }
            if (saw_ansi and active_ansi.items.len > 0) {
                try current.appendSlice(allocator, "\x1b[0m");
            }
            try out.append(allocator, try current.toOwnedSlice(allocator));
            if (active_ansi.items.len > 0) {
                try current.appendSlice(allocator, active_ansi.items);
            }
            used_cols = 0;
        }

        try current.appendSlice(allocator, glyph);
        used_cols += w;
        index = next;
    }

    if (current.items.len > 0) {
        try out.append(allocator, try current.toOwnedSlice(allocator));
    }
}

fn formatPlainRow(allocator: std.mem.Allocator, row: ShapedRow) error{OutOfMemory}![]u8 {
    if (row.kind == .table_header or row.kind == .table_row) {
        const highlighted = try highlight.highlightRow(allocator, row);
        defer allocator.free(highlighted);
        return stripAnsi(allocator, highlighted);
    }
    if (row.quote_depth == 0 or row.text.len == 0) {
        return allocator.dupe(u8, row.text);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendNTimes(allocator, ' ', row.quote_depth * 2);
    try out.appendSlice(allocator, row.text);
    return out.toOwnedSlice(allocator);
}

fn shapeLines(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    lines: []const []const u8,
    viewport_width: usize,
    target_width: usize,
    layout: LayoutMode,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const start_len = out.items.len;
    var index: usize = 0;

    while (index < lines.len) {
        const line = lines[index];
        const trimmed = std.mem.trim(u8, line, " \t");

        if (trimmed.len == 0) {
            index += 1;
            continue;
        }

        if (parseFenceHeader(trimmed)) |fence| {
            try appendBlankSeparator(allocator, out, start_len, quote_depth);
            try appendCodeFenceHeader(allocator, out, fence.language, viewport_width, quote_depth);
            index += 1;
            const code_kind: RowKind = if (std.ascii.eqlIgnoreCase(fence.language, "diff") or
                std.ascii.eqlIgnoreCase(fence.language, "patch")) .diff else .code;
            while (index < lines.len) {
                const code_line = lines[index];
                const closing = isClosingFence(std.mem.trim(u8, code_line, " \t"), fence);
                if (closing) {
                    try appendCodeFenceFooter(allocator, out, viewport_width, quote_depth);
                    index += 1;
                    break;
                }
                try appendShapedLiteral(
                    allocator,
                    out,
                    code_line,
                    viewport_width,
                    code_kind,
                    quote_depth,
                );
                index += 1;
            }
            continue;
        }

        if (isTableLine(trimmed)) {
            try appendBlankSeparator(allocator, out, start_len, quote_depth);
            const table_start = index;
            while (index < lines.len) {
                const raw_trimmed = std.mem.trim(u8, lines[index], " \t");
                if (!isTableLine(raw_trimmed)) break;
                index += 1;
            }
            try appendFormattedTable(allocator, out, lines[table_start..index], viewport_width, quote_depth);
            continue;
        }

        if (isHorizontalRule(trimmed)) {
            try appendBlankSeparator(allocator, out, start_len, quote_depth);
            try appendHorizontalRule(allocator, out, target_width, quote_depth);
            index += 1;
            continue;
        }

        if (parseBlockquoteLine(line) != null) {
            try appendBlankSeparator(allocator, out, start_len, quote_depth);
            var quote_lines: std.ArrayList([]const u8) = .empty;
            defer quote_lines.deinit(allocator);
            while (index < lines.len) {
                const inner = parseBlockquoteLine(lines[index]) orelse break;
                try quote_lines.append(allocator, inner);
                index += 1;
            }
            const next_quote_depth = if (viewport_width > 2) quote_depth + 1 else quote_depth;
            const inner_viewport = if (viewport_width > 2) viewport_width - 2 else viewport_width;
            const inner_target = @min(target_width, inner_viewport);
            try shapeLines(
                allocator,
                out,
                quote_lines.items,
                inner_viewport,
                inner_target,
                .ordinary,
                next_quote_depth,
            );
            continue;
        }

        if (isPreformattedLine(line) and parseListItem(line) == null) {
            try appendBlankSeparator(allocator, out, start_len, quote_depth);
            while (index < lines.len) {
                const raw_line = lines[index];
                const raw_trimmed = std.mem.trim(u8, raw_line, " \t");
                if (raw_trimmed.len > 0 and !isPreformattedLine(raw_line)) break;
                try appendShapedLiteral(allocator, out, raw_line, viewport_width, .literal, quote_depth);
                index += 1;
            }
            while (out.items.len > start_len and out.items[out.items.len - 1].text.len == 0) {
                allocator.free(out.pop().?.text);
            }
            continue;
        }

        var block_lines: std.ArrayList(BlockLine) = .empty;
        defer block_lines.deinit(allocator);

        while (index < lines.len) {
            const current = lines[index];
            const current_trimmed = std.mem.trim(u8, current, " \t");
            if (current_trimmed.len == 0) break;
            if (parseFenceHeader(current_trimmed) != null) break;
            if (isTableLine(current_trimmed)) break;
            if (isHorizontalRule(current_trimmed)) break;
            if (parseBlockquoteLine(current) != null) break;

            const parsed_line = parseHardBreak(current, parseListItem(current) != null);
            try block_lines.append(allocator, parsed_line);
            index += 1;
        }

        try shapeBlock(allocator, out, start_len, block_lines.items, viewport_width, target_width, layout, quote_depth);
    }
}

const BlockLine = struct {
    text: []const u8,
    hard_break: bool,
};

fn parseHardBreak(raw: []const u8, preserve_leading_space: bool) BlockLine {
    const start_trimmed = if (preserve_leading_space) raw else std.mem.trimStart(u8, raw, " \t");

    var trailing_spaces: usize = 0;
    var scan = start_trimmed.len;
    while (scan > 0 and start_trimmed[scan - 1] == ' ') : (scan -= 1) {
        trailing_spaces += 1;
    }

    if (trailing_spaces >= 2) {
        return .{
            .text = std.mem.trimEnd(u8, start_trimmed, " \t"),
            .hard_break = true,
        };
    }

    const end_trimmed = std.mem.trimEnd(u8, start_trimmed, " \t");
    if (end_trimmed.len > 0 and end_trimmed[end_trimmed.len - 1] == '\\') {
        return .{
            .text = std.mem.trimEnd(u8, end_trimmed[0 .. end_trimmed.len - 1], " \t"),
            .hard_break = true,
        };
    }

    return .{
        .text = end_trimmed,
        .hard_break = false,
    };
}

const Fence = struct {
    marker: u8,
    length: usize,
    language: []const u8,
};

fn isPreformattedLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "    ") or std.mem.startsWith(u8, line, "\t");
}

fn isTableLine(trimmed: []const u8) bool {
    if (trimmed.len < 3 or trimmed[0] != '|') return false;
    return std.mem.indexOfScalarPos(u8, trimmed, 1, '|') != null;
}

const TableAlign = enum {
    left,
    center,
    right,
};

fn splitTableCells(allocator: std.mem.Allocator, raw_line: []const u8) error{OutOfMemory}![][]const u8 {
    var trimmed = std.mem.trim(u8, raw_line, " \t");
    if (trimmed.len > 0 and trimmed[0] == '|') {
        trimmed = trimmed[1..];
    }
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '|') {
        var backslashes: usize = 0;
        var scan = trimmed.len - 1;
        while (scan > 0 and trimmed[scan - 1] == '\\') : (scan -= 1) {
            backslashes += 1;
        }
        if (backslashes % 2 == 0) {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
    }

    var cells: std.ArrayList([]const u8) = .empty;
    errdefer cells.deinit(allocator);

    var start: usize = 0;
    var index: usize = 0;
    while (index < trimmed.len) : (index += 1) {
        if (trimmed[index] == '\\' and index + 1 < trimmed.len) {
            index += 1;
            continue;
        }
        if (trimmed[index] == '|') {
            try cells.append(allocator, std.mem.trim(u8, trimmed[start..index], " \t"));
            start = index + 1;
        }
    }
    try cells.append(allocator, std.mem.trim(u8, trimmed[start..], " \t"));
    return cells.toOwnedSlice(allocator);
}

fn parseTableDelimiterCell(cell: []const u8) ?TableAlign {
    if (cell.len == 0) return null;
    const left_colon = cell[0] == ':';
    const right_colon = cell[cell.len - 1] == ':';
    const start: usize = if (left_colon) 1 else 0;
    const end: usize = if (right_colon and cell.len > start) cell.len - 1 else cell.len;
    if (end <= start) return null;
    for (cell[start..end]) |ch| {
        if (ch != '-') return null;
    }
    if (left_colon and right_colon) return .center;
    if (right_colon) return .right;
    return .left;
}

const CellStyle = enum {
    plain,
    bold,
    italic,
    bold_italic,
    strikethrough,
    code,
};

const StyledGlyph = struct {
    bytes: []const u8,
    width: usize,
    style: CellStyle,
};

fn collectCellGlyphs(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(StyledGlyph),
    text: []const u8,
    style: CellStyle,
) error{OutOfMemory}!void {
    if (style == .code) {
        var idx: usize = 0;
        while (idx < text.len) {
            const step = utf8SequenceLen(text[idx]);
            const end = @min(idx + step, text.len);
            const slice = text[idx..end];
            try out.append(allocator, .{ .bytes = slice, .width = displayWidth(slice), .style = .code });
            idx = end;
        }
        return;
    }

    var idx: usize = 0;
    while (idx < text.len) {
        const byte = text[idx];
        if (byte == '\\' and idx + 1 < text.len and highlight.isEscapableMarkdownChar(text[idx + 1])) {
            const slice = text[idx + 1 .. idx + 2];
            try out.append(allocator, .{ .bytes = slice, .width = 1, .style = style });
            idx += 2;
            continue;
        }
        if (byte == '`') {
            if (highlight.findClosingBacktick(text, idx)) |close_end| {
                const inner = highlight.stripInlineCodeDelimiters(text[idx..close_end]);
                try collectCellGlyphs(allocator, out, inner, .code);
                idx = close_end;
                continue;
            }
        }
        if (highlight.matchEmphasisSpan(text, idx)) |span| {
            const next_style: CellStyle = switch (span.kind) {
                .bold => .bold,
                .italic => .italic,
                .bold_italic => .bold_italic,
                .strikethrough => .strikethrough,
            };
            try collectCellGlyphs(allocator, out, text[span.inner_start..span.inner_end], next_style);
            idx = span.next_index;
            continue;
        }
        if (byte == '!' and idx + 1 < text.len and text[idx + 1] == '[') {
            if (highlight.matchMarkdownImage(text, idx)) |img| {
                const alt = text[img.label_start..img.label_end];
                try collectCellGlyphs(allocator, out, if (alt.len > 0) alt else "image", style);
                idx = img.end;
                continue;
            }
        }
        if (byte == '[') {
            if (highlight.matchMarkdownLink(text, idx)) |link| {
                try collectCellGlyphs(allocator, out, text[link.label_start..link.label_end], style);
                idx = link.end;
                continue;
            }
        }
        if (byte == '<') {
            if (highlight.matchAutolink(text, idx)) |auto| {
                try collectCellGlyphs(allocator, out, text[auto.url_start..auto.url_end], style);
                idx = auto.end;
                continue;
            }
        }
        const step = utf8SequenceLen(byte);
        const end = @min(idx + step, text.len);
        const slice = text[idx..end];
        try out.append(allocator, .{ .bytes = slice, .width = displayWidth(slice), .style = style });
        idx = end;
    }
}

fn isGlyphSpace(g: StyledGlyph) bool {
    return g.bytes.len == 1 and (g.bytes[0] == ' ' or g.bytes[0] == '\t');
}

fn appendStyledRun(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    glyphs: []const StyledGlyph,
    style: CellStyle,
) error{OutOfMemory}!void {
    if (glyphs.len == 0) return;

    if (style == .plain) {
        for (glyphs) |g| {
            if (g.bytes.len == 1 and (g.bytes[0] == '*' or g.bytes[0] == '_' or g.bytes[0] == '`' or g.bytes[0] == '~' or g.bytes[0] == '\\')) {
                try out.append(allocator, '\\');
            }
            try out.appendSlice(allocator, g.bytes);
        }
        return;
    }

    if (style == .code) {
        var has_backtick = false;
        for (glyphs) |g| {
            if (std.mem.indexOfScalar(u8, g.bytes, '`') != null) {
                has_backtick = true;
                break;
            }
        }
        const delim = if (has_backtick) "``" else "`";
        const needs_pad = has_backtick and (glyphs[0].bytes[0] == '`' or glyphs[glyphs.len - 1].bytes[glyphs[glyphs.len - 1].bytes.len - 1] == '`');
        try out.appendSlice(allocator, delim);
        if (needs_pad) try out.append(allocator, ' ');
        for (glyphs) |g| try out.appendSlice(allocator, g.bytes);
        if (needs_pad) try out.append(allocator, ' ');
        try out.appendSlice(allocator, delim);
        return;
    }

    var first: usize = 0;
    while (first < glyphs.len and isGlyphSpace(glyphs[first])) : (first += 1) {
        try out.appendSlice(allocator, glyphs[first].bytes);
    }
    var last = glyphs.len;
    while (last > first and isGlyphSpace(glyphs[last - 1])) : (last -= 1) {}
    if (first < last) {
        const delim = switch (style) {
            .bold => "**",
            .italic => "*",
            .bold_italic => "***",
            .strikethrough => "~~",
            .plain, .code => unreachable,
        };
        try out.appendSlice(allocator, delim);
        for (glyphs[first..last]) |g| try out.appendSlice(allocator, g.bytes);
        try out.appendSlice(allocator, delim);
    }
    for (glyphs[last..]) |g| try out.appendSlice(allocator, g.bytes);
}

fn serializeStyledLine(
    allocator: std.mem.Allocator,
    glyphs: []const StyledGlyph,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var idx: usize = 0;
    while (idx < glyphs.len) {
        const style = glyphs[idx].style;
        var end = idx + 1;
        while (end < glyphs.len and glyphs[end].style == style) : (end += 1) {}
        try appendStyledRun(allocator, &out, glyphs[idx..end], style);
        idx = end;
    }
    return out.toOwnedSlice(allocator);
}

fn wrapTableCell(
    allocator: std.mem.Allocator,
    raw_cell: []const u8,
    max_cols: usize,
) error{OutOfMemory}![][]u8 {
    const limit = @max(max_cols, 1);
    if (renderedProseWidth(raw_cell) <= limit) {
        const single = try allocator.alloc([]u8, 1);
        errdefer allocator.free(single);
        single[0] = try allocator.dupe(u8, raw_cell);
        return single;
    }

    var glyphs: std.ArrayList(StyledGlyph) = .empty;
    defer glyphs.deinit(allocator);
    try collectCellGlyphs(allocator, &glyphs, raw_cell, .plain);

    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    var current: std.ArrayList(StyledGlyph) = .empty;
    defer current.deinit(allocator);
    var current_cols: usize = 0;

    var idx: usize = 0;
    while (idx < glyphs.items.len) {
        while (idx < glyphs.items.len and isGlyphSpace(glyphs.items[idx])) : (idx += 1) {}
        if (idx >= glyphs.items.len) break;

        const word_start = idx;
        var word_cols: usize = 0;
        while (idx < glyphs.items.len and !isGlyphSpace(glyphs.items[idx])) : (idx += 1) {
            word_cols += glyphs.items[idx].width;
        }
        const word = glyphs.items[word_start..idx];

        if (current_cols > 0 and current_cols + 1 + word_cols <= limit) {
            const space_style: CellStyle = if (current.items[current.items.len - 1].style == word[0].style and word[0].style == .code) .code else .plain;
            try current.append(allocator, .{ .bytes = " ", .width = 1, .style = space_style });
            try current.appendSlice(allocator, word);
            current_cols += 1 + word_cols;
            continue;
        }

        if (current_cols == 0 and word_cols <= limit) {
            try current.appendSlice(allocator, word);
            current_cols = word_cols;
            continue;
        }

        if (word_cols <= limit) {
            try lines.append(allocator, try serializeStyledLine(allocator, current.items));
            current.clearRetainingCapacity();
            try current.appendSlice(allocator, word);
            current_cols = word_cols;
            continue;
        }

        if (current_cols > 0) {
            try lines.append(allocator, try serializeStyledLine(allocator, current.items));
            current.clearRetainingCapacity();
            current_cols = 0;
        }

        for (word) |g| {
            if (current_cols > 0 and current_cols + g.width > limit) {
                try lines.append(allocator, try serializeStyledLine(allocator, current.items));
                current.clearRetainingCapacity();
                current_cols = 0;
            }
            try current.append(allocator, g);
            current_cols += g.width;
        }
    }

    if (current.items.len > 0 or lines.items.len == 0) {
        try lines.append(allocator, try serializeStyledLine(allocator, current.items));
    }
    return lines.toOwnedSlice(allocator);
}

fn appendStackedTable(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    parsed_rows: []const [][]const u8,
    num_cols: usize,
    viewport_width: usize,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const header_cells = parsed_rows[0];
    const width = @max(viewport_width, 1);

    if (parsed_rows.len == 1) {
        for (0..num_cols) |col| {
            const header_text = if (col < header_cells.len) header_cells[col] else "";
            if (header_text.len == 0) continue;
            const wrapped = try wrapTableCell(allocator, header_text, width);
            defer freeRows(allocator, wrapped);
            for (wrapped) |line| {
                try out.append(allocator, .{
                    .text = try allocator.dupe(u8, line),
                    .kind = .table_header,
                    .quote_depth = quote_depth,
                });
            }
        }
        return;
    }

    for (parsed_rows[1..], 0..) |row_cells, body_idx| {
        if (body_idx > 0) {
            var rule: std.ArrayList(u8) = .empty;
            errdefer rule.deinit(allocator);
            const rule_cols = @min(width, 16);
            for (0..rule_cols) |_| try rule.appendSlice(allocator, "─");
            try out.append(allocator, .{
                .text = try rule.toOwnedSlice(allocator),
                .kind = .rule,
                .quote_depth = quote_depth,
            });
        }

        for (0..num_cols) |col| {
            const header_text = if (col < header_cells.len) header_cells[col] else "";
            const val_text = if (col < row_cells.len) row_cells[col] else "";
            if (header_text.len == 0 and val_text.len == 0) continue;

            const combined = if (header_text.len > 0) blk: {
                if (std.mem.indexOfScalar(u8, header_text, '*') == null) {
                    break :blk try std.fmt.allocPrint(allocator, "**{s}:** {s}", .{ header_text, val_text });
                }
                break :blk try std.fmt.allocPrint(allocator, "{s}: {s}", .{ header_text, val_text });
            } else try allocator.dupe(u8, val_text);
            defer allocator.free(combined);

            const wrapped = try wrapTableCell(allocator, combined, width);
            defer freeRows(allocator, wrapped);
            for (wrapped) |line| {
                try out.append(allocator, .{
                    .text = try allocator.dupe(u8, line),
                    .kind = .prose,
                    .quote_depth = quote_depth,
                });
            }
        }
    }
}

fn appendTableFallback(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    raw_lines: []const []const u8,
    viewport_width: usize,
    quote_depth: usize,
) error{OutOfMemory}!void {
    for (raw_lines) |raw_line| {
        const trimmed = std.mem.trim(u8, raw_line, " \t");
        try appendShapedLiteral(allocator, out, trimmed, viewport_width, .literal, quote_depth);
    }
}

fn appendFormattedTable(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    raw_lines: []const []const u8,
    viewport_width: usize,
    quote_depth: usize,
) error{OutOfMemory}!void {
    if (raw_lines.len < 2) {
        try appendTableFallback(allocator, out, raw_lines, viewport_width, quote_depth);
        return;
    }

    const delim_cells = try splitTableCells(allocator, raw_lines[1]);
    defer allocator.free(delim_cells);
    if (delim_cells.len == 0) {
        try appendTableFallback(allocator, out, raw_lines, viewport_width, quote_depth);
        return;
    }

    var parsed_aligns: std.ArrayList(TableAlign) = .empty;
    defer parsed_aligns.deinit(allocator);
    for (delim_cells) |cell| {
        const alignment = parseTableDelimiterCell(cell) orelse {
            try appendTableFallback(allocator, out, raw_lines, viewport_width, quote_depth);
            return;
        };
        try parsed_aligns.append(allocator, alignment);
    }

    var parsed_rows: std.ArrayList([][]const u8) = .empty;
    defer {
        for (parsed_rows.items) |row_cells| allocator.free(row_cells);
        parsed_rows.deinit(allocator);
    }

    var num_cols: usize = parsed_aligns.items.len;
    const header_cells = try splitTableCells(allocator, raw_lines[0]);
    try parsed_rows.append(allocator, header_cells);
    num_cols = @max(num_cols, header_cells.len);

    for (raw_lines[2..]) |body_line| {
        const body_cells = try splitTableCells(allocator, body_line);
        try parsed_rows.append(allocator, body_cells);
        num_cols = @max(num_cols, body_cells.len);
    }

    const alignments = try allocator.alloc(TableAlign, num_cols);
    defer allocator.free(alignments);
    const col_widths = try allocator.alloc(usize, num_cols);
    defer allocator.free(col_widths);
    const min_widths = try allocator.alloc(usize, num_cols);
    defer allocator.free(min_widths);

    for (0..num_cols) |col| {
        alignments[col] = if (col < parsed_aligns.items.len) parsed_aligns.items[col] else .left;
        col_widths[col] = 1;
    }

    for (parsed_rows.items) |row_cells| {
        for (row_cells, 0..) |cell, col| {
            col_widths[col] = @max(col_widths[col], renderedProseWidth(cell));
        }
    }

    const sep_cols = (num_cols - 1) * 3;
    var total_width = sep_cols;
    var min_total = sep_cols;
    for (col_widths, 0..) |w, col| {
        total_width += w;
        min_widths[col] = @min(w, 6);
        min_total += min_widths[col];
    }

    if (total_width > viewport_width) {
        if (viewport_width < min_total) {
            try appendStackedTable(allocator, out, parsed_rows.items, num_cols, viewport_width, quote_depth);
            return;
        }
        while (total_width > viewport_width) {
            var shrink_col: ?usize = null;
            var best_excess: usize = 0;
            for (col_widths, 0..) |w, col| {
                if (w > min_widths[col]) {
                    const excess = w - min_widths[col];
                    if (excess > best_excess) {
                        best_excess = excess;
                        shrink_col = col;
                    }
                }
            }
            const col = shrink_col orelse break;
            col_widths[col] -= 1;
            total_width -= 1;
        }
        if (total_width > viewport_width) {
            try appendStackedTable(allocator, out, parsed_rows.items, num_cols, viewport_width, quote_depth);
            return;
        }
    }

    const wrapped_cols = try allocator.alloc([][]u8, num_cols);
    defer allocator.free(wrapped_cols);

    for (parsed_rows.items, 0..) |row_cells, row_index| {
        var wrapped_count: usize = 0;
        defer {
            for (wrapped_cols[0..wrapped_count]) |cell_lines| freeRows(allocator, cell_lines);
        }

        var row_height: usize = 1;
        for (0..num_cols) |col| {
            const raw_cell = if (col < row_cells.len) row_cells[col] else "";
            wrapped_cols[col] = try wrapTableCell(allocator, raw_cell, col_widths[col]);
            wrapped_count = col + 1;
            row_height = @max(row_height, wrapped_cols[col].len);
        }

        for (0..row_height) |sub| {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);

            for (0..num_cols) |col| {
                if (col > 0) try buf.appendSlice(allocator, " │ ");
                const cell_line = if (sub < wrapped_cols[col].len) wrapped_cols[col][sub] else "";
                const width = col_widths[col];
                const cell_cols = renderedProseWidth(cell_line);
                const pad = if (width > cell_cols) width - cell_cols else 0;

                switch (alignments[col]) {
                    .left => {
                        try buf.appendSlice(allocator, cell_line);
                        try buf.appendNTimes(allocator, ' ', pad);
                    },
                    .right => {
                        try buf.appendNTimes(allocator, ' ', pad);
                        try buf.appendSlice(allocator, cell_line);
                    },
                    .center => {
                        const left_pad = pad / 2;
                        const right_pad = pad - left_pad;
                        try buf.appendNTimes(allocator, ' ', left_pad);
                        try buf.appendSlice(allocator, cell_line);
                        try buf.appendNTimes(allocator, ' ', right_pad);
                    },
                }
            }

            try out.append(allocator, .{
                .text = try buf.toOwnedSlice(allocator),
                .kind = if (row_index == 0) .table_header else .table_row,
                .quote_depth = quote_depth,
            });
        }

        if (row_index == 0) {
            var divider: std.ArrayList(u8) = .empty;
            errdefer divider.deinit(allocator);
            for (col_widths, 0..) |w, col| {
                if (col > 0) try divider.appendSlice(allocator, "─┼─");
                for (0..w) |_| try divider.appendSlice(allocator, "─");
            }
            try out.append(allocator, .{
                .text = try divider.toOwnedSlice(allocator),
                .kind = .rule,
                .quote_depth = quote_depth,
            });
        }
    }
}

fn isHorizontalRule(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    const marker = trimmed[0];
    if (marker != '-' and marker != '*' and marker != '_') return false;
    var count: usize = 0;
    for (trimmed) |byte| {
        if (byte == marker) {
            count += 1;
        } else if (byte != ' ' and byte != '\t') {
            return false;
        }
    }
    return count >= 3;
}

fn appendHorizontalRule(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    target_width: usize,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const cols = @max(@min(target_width, 24), 1);
    const dash = "─";
    const buf = try allocator.alloc(u8, cols * dash.len);
    for (0..cols) |i| {
        @memcpy(buf[i * dash.len .. (i + 1) * dash.len], dash);
    }
    try out.append(allocator, .{
        .text = buf,
        .kind = .rule,
        .quote_depth = quote_depth,
    });
}

fn parseBlockquoteLine(raw_line: []const u8) ?[]const u8 {
    var leading: usize = 0;
    while (leading < raw_line.len and leading < 3 and raw_line[leading] == ' ') : (leading += 1) {}
    if (leading >= raw_line.len or raw_line[leading] != '>') return null;
    const rest = raw_line[leading + 1 ..];
    if (rest.len > 0 and rest[0] == ' ') return rest[1..];
    return rest;
}

fn parseFenceHeader(trimmed: []const u8) ?Fence {
    if (trimmed.len < 3) return null;
    const marker = trimmed[0];
    if (marker != '`' and marker != '~') return null;

    var count: usize = 0;
    while (count < trimmed.len and trimmed[count] == marker) : (count += 1) {}
    if (count < 3) return null;

    const rest = std.mem.trim(u8, trimmed[count..], " \t");
    const lang_end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    return .{
        .marker = marker,
        .length = count,
        .language = rest[0..lang_end],
    };
}

fn appendCodeFenceHeader(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    language: []const u8,
    width: usize,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const cols = @max(width, 1);
    const dash = "─";
    const lang_cols = displayWidth(language);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    if (lang_cols > 0 and cols >= lang_cols + 4) {
        try buf.appendSlice(allocator, dash);
        try buf.append(allocator, ' ');
        try buf.appendSlice(allocator, language);
        try buf.append(allocator, ' ');
        for (0..cols - lang_cols - 3) |_| {
            try buf.appendSlice(allocator, dash);
        }
    } else {
        for (0..cols) |_| {
            try buf.appendSlice(allocator, dash);
        }
    }

    try out.append(allocator, .{
        .text = try buf.toOwnedSlice(allocator),
        .kind = .fence,
        .quote_depth = quote_depth,
    });
}

fn appendCodeFenceFooter(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    width: usize,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const cols = @max(width, 1);
    const dash = "─";
    const buf = try allocator.alloc(u8, cols * dash.len);
    for (0..cols) |i| {
        @memcpy(buf[i * dash.len .. (i + 1) * dash.len], dash);
    }
    try out.append(allocator, .{
        .text = buf,
        .kind = .fence,
        .quote_depth = quote_depth,
    });
}

fn isClosingFence(trimmed: []const u8, fence: Fence) bool {
    if (trimmed.len < fence.length) return false;
    var count: usize = 0;
    while (count < trimmed.len and trimmed[count] == fence.marker) : (count += 1) {}
    return count >= fence.length and count == trimmed.len;
}

fn appendBlankSeparator(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    start_len: usize,
    quote_depth: usize,
) error{OutOfMemory}!void {
    if (out.items.len <= start_len) return;
    if (out.items[out.items.len - 1].text.len == 0) return;
    try out.append(allocator, .{
        .text = try allocator.dupe(u8, ""),
        .kind = .blank,
        .quote_depth = quote_depth,
    });
}

const GroupKind = enum {
    heading,
    list,
    prose,
};

const LineGroup = struct {
    kind: GroupKind,
    text: std.ArrayList(u8) = .empty,
    items: std.ArrayList(BlockLine) = .empty,
    last_line: BlockLine = .{ .text = "", .hard_break = false },
    continued_prose: bool = false,

    fn deinit(self: *LineGroup, allocator: std.mem.Allocator) void {
        self.text.deinit(allocator);
        self.items.deinit(allocator);
    }
};

fn shapeBlock(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    start_len: usize,
    lines: []const BlockLine,
    viewport_width: usize,
    target_width: usize,
    layout: LayoutMode,
    quote_depth: usize,
) error{OutOfMemory}!void {
    var groups: std.ArrayList(LineGroup) = .empty;
    defer {
        for (groups.items) |*group| group.deinit(allocator);
        groups.deinit(allocator);
    }

    for (lines) |line| {
        const kind = classifyLine(line.text);
        if (groups.items.len > 0) {
            const prev = &groups.items[groups.items.len - 1];
            if (kind == .prose and prev.kind == .prose and !prev.last_line.hard_break and shouldJoinProse(prev.last_line.text, layout)) {
                try prev.text.append(allocator, ' ');
                try prev.text.appendSlice(allocator, line.text);
                prev.last_line = line;
                continue;
            }
            if (kind == .list and prev.kind == .list) {
                try prev.items.append(allocator, line);
                continue;
            }
        }

        const continued_prose = kind == .prose and groups.items.len > 0 and groups.items[groups.items.len - 1].kind == .prose;
        var group = LineGroup{
            .kind = kind,
            .last_line = line,
            .continued_prose = continued_prose,
        };
        errdefer group.deinit(allocator);

        if (kind == .list) {
            try group.items.append(allocator, line);
        } else {
            try group.text.appendSlice(allocator, line.text);
        }
        try groups.append(allocator, group);
    }

    for (groups.items) |*group| {
        if (!group.continued_prose) {
            try appendBlankSeparator(allocator, out, start_len, quote_depth);
        }

        switch (group.kind) {
            .heading => {
                const heading = try formatHeadingText(allocator, group.text.items);
                defer allocator.free(heading);
                try appendWrappedLine(allocator, out, heading, 0, viewport_width, target_width, .heading, true, quote_depth);
            },
            .list => {
                for (group.items.items) |raw_item| {
                    try shapeListItem(allocator, out, raw_item.text, viewport_width, target_width, layout, quote_depth);
                }
            },
            .prose => {
                try shapeProseParagraph(allocator, out, group.text.items, viewport_width, target_width, layout, quote_depth);
            },
        }
    }
}

fn shouldJoinProse(prev_line: []const u8, layout: LayoutMode) bool {
    if (layout == .ordinary) return true;
    return isJoinableProseLine(prev_line);
}

fn classifyLine(line: []const u8) GroupKind {
    if (isHeadingLine(line)) return .heading;
    if (parseListItem(line) != null) return .list;
    return .prose;
}

fn isHeadingLine(line: []const u8) bool {
    var hashes: usize = 0;
    while (hashes < line.len and hashes < 6 and line[hashes] == '#') : (hashes += 1) {}
    return hashes >= 1 and hashes < line.len and line[hashes] == ' ';
}

fn formatHeadingText(allocator: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]u8 {
    var hashes: usize = 0;
    while (hashes < line.len and hashes < 6 and line[hashes] == '#') : (hashes += 1) {}
    const body = std.mem.trimStart(u8, line[hashes..], " \t");
    return std.mem.concat(allocator, u8, &.{ line[0..hashes], " ", body });
}

const ListItem = struct {
    nest_level: usize,
    marker: []const u8,
    body: []const u8,
};

fn parseListItem(line: []const u8) ?ListItem {
    var leading_spaces: usize = 0;
    while (leading_spaces < line.len and line[leading_spaces] == ' ') : (leading_spaces += 1) {}
    const trimmed = line[leading_spaces..];
    const nest_level = @min(leading_spaces / 2, 2);

    if (trimmed.len >= 3 and (trimmed[0] == '-' or trimmed[0] == '*' or trimmed[0] == '+') and trimmed[1] == ' ') {
        const body = std.mem.trimStart(u8, trimmed[2..], " \t");
        if (body.len > 0) return .{ .nest_level = nest_level, .marker = trimmed[0..1], .body = body };
    }

    var digits: usize = 0;
    while (digits < trimmed.len and digits < 3 and std.ascii.isDigit(trimmed[digits])) : (digits += 1) {}
    if (digits >= 1 and digits + 2 < trimmed.len and (trimmed[digits] == '.' or trimmed[digits] == ')') and trimmed[digits + 1] == ' ') {
        const body = std.mem.trimStart(u8, trimmed[digits + 2 ..], " \t");
        if (body.len > 0) return .{ .nest_level = nest_level, .marker = trimmed[0 .. digits + 1], .body = body };
    }

    return null;
}

fn isJoinableProseLine(prev_line: []const u8) bool {
    if (displayWidth(prev_line) < 40) return false;
    const last = prev_line[prev_line.len - 1];
    return !std.mem.containsAtLeastScalar(u8, ".!?:;)]\"", 1, last);
}

fn shapeListItem(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    raw_item: []const u8,
    viewport_width: usize,
    target_width: usize,
    layout: LayoutMode,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const parsed = parseListItem(raw_item) orelse {
        try appendWrappedLine(allocator, out, raw_item, 0, viewport_width, target_width, .prose, true, quote_depth);
        return;
    };

    const base_indent_cols = @min(2 + parsed.nest_level * 2, if (target_width > 6) target_width - 6 else 0);
    const base_spaces = try allocator.alloc(u8, base_indent_cols);
    defer allocator.free(base_spaces);
    @memset(base_spaces, ' ');

    const marker_prefix = try std.fmt.allocPrint(allocator, "{s}{s} ", .{ base_spaces, parsed.marker });
    defer allocator.free(marker_prefix);

    const prefix_cols = displayWidth(marker_prefix);
    const continuation_indent = try allocator.alloc(u8, prefix_cols);
    defer allocator.free(continuation_indent);
    @memset(continuation_indent, ' ');

    const body_viewport = if (viewport_width > prefix_cols) viewport_width - prefix_cols else 1;
    const body_width = if (target_width > prefix_cols) target_width - prefix_cols else 1;

    var inner_rows: std.ArrayList(ShapedRow) = .empty;
    defer {
        for (inner_rows.items) |row| allocator.free(row.text);
        inner_rows.deinit(allocator);
    }
    try shapeProseParagraph(allocator, &inner_rows, parsed.body, body_viewport, body_width, layout, 0);

    for (inner_rows.items, 0..) |inner, line_index| {
        const prefix = if (line_index == 0) marker_prefix else continuation_indent;
        try out.append(allocator, .{
            .text = try std.mem.concat(allocator, u8, &.{ prefix, inner.text }),
            .kind = if (line_index == 0) .list else inner.kind,
            .sentence_start = if (line_index == 0) true else inner.sentence_start,
            .quote_depth = quote_depth,
        });
    }
}

fn shapeProseParagraph(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    paragraph: []const u8,
    viewport_width: usize,
    target_width: usize,
    layout: LayoutMode,
    quote_depth: usize,
) error{OutOfMemory}!void {
    if (layout == .ordinary) {
        try appendWrappedLine(allocator, out, paragraph, 0, viewport_width, target_width, .prose, true, quote_depth);
        return;
    }

    const sentences = try splitSentences(allocator, paragraph);
    defer freeRows(allocator, sentences);

    for (sentences) |sentence| {
        if (displayWidth(sentence) <= target_width) {
            try out.append(allocator, .{
                .text = try allocator.dupe(u8, sentence),
                .kind = .prose,
                .sentence_start = true,
                .quote_depth = quote_depth,
            });
            continue;
        }

        const sentence_chunks = try splitParentheticalChunks(allocator, sentence);
        defer freeChunks(allocator, sentence_chunks);

        var first_segment = true;
        var last_depth: usize = 0;

        for (sentence_chunks) |chunk| {
            if (chunk.is_parenthetical) {
                const depth = if (layout.usesCodeShapeIndent()) @min(last_depth + 1, max_subordinate_depth) else 0;
                try appendWrappedLine(allocator, out, chunk.text, depth, viewport_width, target_width, .parenthetical, false, quote_depth);
                continue;
            }

            const segments = try splitClauses(allocator, chunk.text);
            defer freeClauses(allocator, segments);

            for (segments) |segment| {
                const depth = if (layout.usesCodeShapeIndent())
                    (if (first_segment) 0 else @max(@as(usize, 1), segment.depth))
                else
                    0;
                const indent_wraps = layout.usesCodeShapeIndent();
                try appendWrappedClause(
                    allocator,
                    out,
                    segment.text,
                    depth,
                    viewport_width,
                    target_width,
                    first_segment,
                    indent_wraps,
                    quote_depth,
                );
                last_depth = depth;
                first_segment = false;
            }
        }
    }
}

const Token = struct {
    text: []const u8,
    is_atomic: bool,
};

fn nextProseToken(text: []const u8, index: *usize) ?Token {
    while (index.* < text.len and std.ascii.isWhitespace(text[index.*])) : (index.* += 1) {}
    if (index.* >= text.len) return null;

    const start = index.*;
    var atomic = false;
    while (index.* < text.len and !std.ascii.isWhitespace(text[index.*])) {
        if (text[index.*] == '`') {
            if (highlight.findClosingBacktick(text, index.*)) |close_end| {
                atomic = true;
                index.* = close_end;
                continue;
            }
        }
        if (text[index.*] == '!' and index.* + 1 < text.len and text[index.* + 1] == '[') {
            if (highlight.matchMarkdownImage(text, index.*)) |img| {
                atomic = true;
                index.* = img.end;
                continue;
            }
        }
        if (text[index.*] == '[') {
            if (highlight.matchMarkdownLink(text, index.*)) |link| {
                atomic = true;
                index.* = link.end;
                continue;
            }
        }
        index.* += 1;
    }

    return .{
        .text = text[start..index.*],
        .is_atomic = atomic,
    };
}

fn tokenizeProse(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);

    var index: usize = 0;
    while (nextProseToken(text, &index)) |token| {
        try tokens.append(allocator, token);
    }

    return tokens.toOwnedSlice(allocator);
}

fn splitSentences(allocator: std.mem.Allocator, paragraph: []const u8) error{OutOfMemory}![][]u8 {
    const tokens = try tokenizeProse(allocator, paragraph);
    defer allocator.free(tokens);

    var result: std.ArrayList([]u8) = .empty;
    errdefer {
        for (result.items) |item| allocator.free(item);
        result.deinit(allocator);
    }

    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);

    for (tokens, 0..) |token, index| {
        if (current.items.len > 0) {
            try current.append(allocator, ' ');
        }
        try current.appendSlice(allocator, token.text);

        if (index + 1 >= tokens.len) continue;
        if (token.is_atomic) continue;

        const next_token = tokens[index + 1];
        if (isSentenceBoundary(token.text, next_token.text)) {
            try result.append(allocator, try current.toOwnedSlice(allocator));
        }
    }

    if (current.items.len > 0) {
        try result.append(allocator, try current.toOwnedSlice(allocator));
    }

    return result.toOwnedSlice(allocator);
}

fn isSentenceBoundary(word: []const u8, next_word: []const u8) bool {
    if (!endsWithSentencePunctuation(word)) return false;
    if (isAbbreviationOrInitial(word)) return false;
    return startsSentenceToken(next_word);
}

fn endsWithSentencePunctuation(word: []const u8) bool {
    var slice = word;
    while (slice.len > 0) {
        if (isClosingAscii(slice[slice.len - 1])) {
            slice = slice[0 .. slice.len - 1];
        } else if (std.mem.endsWith(u8, slice, "”")) {
            slice = slice[0 .. slice.len - "”".len];
        } else if (std.mem.endsWith(u8, slice, "’")) {
            slice = slice[0 .. slice.len - "’".len];
        } else {
            break;
        }
    }
    if (slice.len == 0) return false;
    if (std.mem.endsWith(u8, slice, "…")) return true;
    const ch = slice[slice.len - 1];
    return ch == '.' or ch == '!' or ch == '?';
}

fn isClosingAscii(byte: u8) bool {
    return byte == '"' or byte == '\'' or byte == ')' or byte == ']';
}

fn startsSentenceToken(word: []const u8) bool {
    var slice = word;
    while (slice.len > 0) {
        if (slice[0] == '"' or slice[0] == '\'' or slice[0] == '(' or slice[0] == '[') {
            slice = slice[1..];
        } else if (std.mem.startsWith(u8, slice, "“")) {
            slice = slice["“".len..];
        } else if (std.mem.startsWith(u8, slice, "‘")) {
            slice = slice["‘".len..];
        } else {
            break;
        }
    }
    if (slice.len == 0) return false;
    return std.ascii.isUpper(slice[0]) or std.ascii.isDigit(slice[0]);
}

fn isAbbreviationOrInitial(word: []const u8) bool {
    if (word.len < 2 or word[word.len - 1] != '.') return false;

    const stem = word[0 .. word.len - 1];
    if (stem.len == 1 and std.ascii.isUpper(stem[0])) return true;

    var lower_buf: [16]u8 = undefined;
    if (stem.len <= lower_buf.len) {
        for (stem, 0..) |byte, i| {
            lower_buf[i] = std.ascii.toLower(byte);
        }
        const lower = lower_buf[0..stem.len];
        for (abbreviations) |abbr| {
            if (std.mem.eql(u8, lower, abbr)) return true;
        }
    }

    return false;
}

const SentenceChunk = struct {
    text: []u8,
    is_parenthetical: bool,
};

fn freeChunks(allocator: std.mem.Allocator, list: []SentenceChunk) void {
    for (list) |item| allocator.free(item.text);
    allocator.free(list);
}

const Span = struct {
    start: usize,
    end: usize,
};

fn splitParentheticalChunks(allocator: std.mem.Allocator, sentence: []const u8) error{OutOfMemory}![]SentenceChunk {
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(allocator);
    var pairs: std.ArrayList(Span) = .empty;
    defer pairs.deinit(allocator);

    var index: usize = 0;
    while (index < sentence.len) {
        if (sentence[index] == '`') {
            if (highlight.findClosingBacktick(sentence, index)) |close_end| {
                index = close_end;
                continue;
            }
        }
        if (sentence[index] == '[') {
            if (highlight.matchMarkdownLink(sentence, index)) |link| {
                index = link.end;
                continue;
            }
        }
        if (index == 0 or std.ascii.isWhitespace(sentence[index - 1])) {
            var token_end = index;
            while (token_end < sentence.len and !std.ascii.isWhitespace(sentence[token_end])) : (token_end += 1) {}
            if (std.mem.indexOf(u8, sentence[index..token_end], "://") != null) {
                index = token_end;
                continue;
            }
        }
        if (sentence[index] == '(') {
            try stack.append(allocator, index);
        } else if (sentence[index] == ')' and stack.items.len > 0) {
            const open = stack.pop().?;
            try pairs.append(allocator, .{ .start = open, .end = index + 1 });
        }
        index += 1;
    }

    std.mem.sort(Span, pairs.items, {}, spanLessThan);

    var outer: std.ArrayList(Span) = .empty;
    defer outer.deinit(allocator);
    for (pairs.items) |pair| {
        if (outer.items.len == 0 or pair.start >= outer.items[outer.items.len - 1].end) {
            try outer.append(allocator, pair);
        }
    }

    var result: std.ArrayList(SentenceChunk) = .empty;
    errdefer {
        for (result.items) |item| allocator.free(item.text);
        result.deinit(allocator);
    }

    var last: usize = 0;
    for (outer.items) |pair| {
        const inner_cols = displayWidth(sentence[pair.start + 1 .. pair.end - 1]);
        if (inner_cols < min_parenthetical_inner_cols) continue;

        const before = std.mem.trim(u8, sentence[last..pair.start], " \t");
        if (before.len > 0) {
            try result.append(allocator, .{ .text = try allocator.dupe(u8, before), .is_parenthetical = false });
        }
        try result.append(allocator, .{ .text = try allocator.dupe(u8, sentence[pair.start..pair.end]), .is_parenthetical = true });
        last = pair.end;
    }

    const tail = std.mem.trim(u8, sentence[last..], " \t");
    if (tail.len > 0) {
        if (result.items.len > 0 and isOnlyPunctuation(tail)) {
            const prev = &result.items[result.items.len - 1];
            const merged = try std.mem.concat(allocator, u8, &.{ prev.text, tail });
            allocator.free(prev.text);
            prev.text = merged;
        } else {
            try result.append(allocator, .{ .text = try allocator.dupe(u8, tail), .is_parenthetical = false });
        }
    }

    return result.toOwnedSlice(allocator);
}

fn spanLessThan(_: void, a: Span, b: Span) bool {
    return a.start < b.start;
}

fn isOnlyPunctuation(text: []const u8) bool {
    for (text) |byte| {
        if (!std.mem.containsAtLeastScalar(u8, ".,;:!?", 1, byte)) return false;
    }
    return text.len > 0;
}

const ClauseSegment = struct {
    text: []u8,
    depth: usize,
};

fn freeClauses(allocator: std.mem.Allocator, list: []ClauseSegment) void {
    for (list) |item| allocator.free(item.text);
    allocator.free(list);
}

fn splitClauses(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]ClauseSegment {
    const tokens = try tokenizeProse(allocator, text);
    defer allocator.free(tokens);

    var segments: std.ArrayList(ClauseSegment) = .empty;
    errdefer {
        for (segments.items) |seg| allocator.free(seg.text);
        segments.deinit(allocator);
    }

    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);

    const total_cols = displayWidth(text);
    var current_cols: usize = 0;
    var consumed_cols: usize = 0;
    var depth: usize = 0;

    for (tokens) |token| {
        const remaining_cols = total_cols -| consumed_cols;
        if (current.items.len > 0 and !token.is_atomic) {
            if (clauseTrigger(token.text)) |trigger| {
                const min_prefix = if (trigger == .coord) min_coord_prefix_cols else min_subord_prefix_cols;
                if (current_cols >= min_prefix and remaining_cols >= min_remaining_cols) {
                    const next_depth = if (trigger == .subord)
                        @min(depth + 1, max_subordinate_depth)
                    else
                        1;
                    try segments.append(allocator, .{
                        .text = try current.toOwnedSlice(allocator),
                        .depth = depth,
                    });
                    depth = next_depth;
                    current_cols = 0;
                }
            }
        }

        if (isStandaloneDash(token.text) and current.items.len > 0) {
            try current.appendSlice(allocator, " —");
            const next_depth = @max(depth, 1);
            try segments.append(allocator, .{
                .text = try current.toOwnedSlice(allocator),
                .depth = depth,
            });
            depth = next_depth;
            current_cols = 0;
            consumed_cols += displayWidth(token.text) + 1;
            continue;
        }

        if (current.items.len > 0) try current.append(allocator, ' ');
        try current.appendSlice(allocator, token.text);
        const token_cols = displayWidth(token.text) + 1;
        current_cols += token_cols;
        consumed_cols += token_cols;

        if (!token.is_atomic and endsWithClausePunctuation(token.text)) {
            const after_cols = total_cols -| consumed_cols;
            if (current_cols >= min_punct_prefix_cols and after_cols >= min_punct_remaining_cols) {
                const next_depth = @max(depth, 1);
                try segments.append(allocator, .{
                    .text = try current.toOwnedSlice(allocator),
                    .depth = depth,
                });
                depth = next_depth;
                current_cols = 0;
            }
        }
    }

    if (current.items.len > 0) {
        try segments.append(allocator, .{
            .text = try current.toOwnedSlice(allocator),
            .depth = depth,
        });
    }

    var index = segments.items.len;
    while (index > 1) {
        index -= 1;
        if (displayWidth(segments.items[index].text) < min_trailing_segment_cols) {
            const merged = try std.mem.concat(allocator, u8, &.{
                segments.items[index - 1].text,
                " ",
                segments.items[index].text,
            });
            allocator.free(segments.items[index - 1].text);
            allocator.free(segments.items[index].text);
            segments.items[index - 1].text = merged;
            _ = segments.orderedRemove(index);
        }
    }

    return segments.toOwnedSlice(allocator);
}

const ClauseTrigger = enum {
    subord,
    coord,
    adverb,
};

fn clauseTrigger(word: []const u8) ?ClauseTrigger {
    var buf: [48]u8 = undefined;
    const normalized = highlight.normalizeWord(word, &buf) orelse return null;
    if (highlight.containsWord(&highlight.subordinating_words, normalized)) return .subord;
    if (highlight.containsWord(&highlight.coordinating_words, normalized)) return .coord;
    if (highlight.containsWord(&highlight.adverbial_words, normalized)) return .adverb;
    return null;
}

fn isSoftBreakWord(word: []const u8) bool {
    var buf: [48]u8 = undefined;
    const normalized = highlight.normalizeWord(word, &buf) orelse return false;
    return highlight.containsWord(&highlight.soft_break_words, normalized);
}

fn isStandaloneDash(word: []const u8) bool {
    return std.mem.eql(u8, word, "—") or std.mem.eql(u8, word, "–");
}

fn endsWithClausePunctuation(word: []const u8) bool {
    if (word.len == 0) return false;
    const last = word[word.len - 1];
    if (last == ',' or last == ';' or last == ':') return true;
    return std.mem.endsWith(u8, word, "—") or std.mem.endsWith(u8, word, "–");
}

fn appendWrappedClause(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    text: []const u8,
    depth: usize,
    viewport_width: usize,
    target_width: usize,
    is_sentence_start: bool,
    indent_wraps: bool,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const first_indent = clampedIndentCols(depth, target_width);
    const cont_depth = if (indent_wraps) @min(depth + 1, max_subordinate_depth + 1) else depth;
    const cont_indent = clampedIndentCols(cont_depth, target_width);
    const first_width = @max(target_width - first_indent, 1);
    const cont_width = @max(target_width - cont_indent, 1);

    const wrapped = try wrapTextWithWidths(allocator, text, first_width, cont_width);
    defer freeRows(allocator, wrapped);

    for (wrapped, 0..) |segment, line_index| {
        const line_indent = if (line_index == 0) first_indent else cont_indent;
        try appendIndentedRows(
            allocator,
            out,
            segment,
            line_indent,
            viewport_width,
            target_width,
            .prose,
            is_sentence_start and line_index == 0,
            quote_depth,
        );
    }
}

fn appendWrappedLine(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    text: []const u8,
    depth: usize,
    viewport_width: usize,
    target_width: usize,
    kind: RowKind,
    is_sentence_start: bool,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const indent_cols = clampedIndentCols(depth, target_width);
    const body_width = @max(target_width - indent_cols, 1);

    const wrapped = try wrapText(allocator, text, body_width);
    defer freeRows(allocator, wrapped);

    for (wrapped, 0..) |segment, line_index| {
        try appendIndentedRows(
            allocator,
            out,
            segment,
            indent_cols,
            viewport_width,
            target_width,
            kind,
            is_sentence_start and line_index == 0,
            quote_depth,
        );
    }
}

fn clampedIndentCols(depth: usize, target_width: usize) usize {
    const desired = depth * spaces_per_indent;
    if (target_width <= 4) return 0;
    return @min(desired, target_width - 4);
}

fn appendIndentedRows(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    segment: []const u8,
    indent_cols: usize,
    viewport_width: usize,
    target_width: usize,
    kind: RowKind,
    is_sentence_start: bool,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const safe_viewport = @max(viewport_width, 1);
    const body_width = @max(target_width - indent_cols, 1);
    const seg_width = renderedProseWidth(segment);
    if (seg_width <= body_width) {
        try out.append(allocator, .{
            .text = try prependSpaces(allocator, indent_cols, segment),
            .kind = kind,
            .sentence_start = is_sentence_start,
            .quote_depth = quote_depth,
        });
        return;
    }

    if (containsUnbreakableToken(segment)) {
        if (indent_cols + seg_width <= safe_viewport) {
            try out.append(allocator, .{
                .text = try prependSpaces(allocator, indent_cols, segment),
                .kind = kind,
                .sentence_start = is_sentence_start,
                .quote_depth = quote_depth,
            });
            return;
        }
        if (seg_width <= safe_viewport) {
            const fitted_indent = @min(indent_cols, safe_viewport - seg_width);
            try out.append(allocator, .{
                .text = try prependSpaces(allocator, fitted_indent, segment),
                .kind = kind,
                .sentence_start = is_sentence_start,
                .quote_depth = quote_depth,
            });
            return;
        }

        const tokens = try tokenizeProse(allocator, segment);
        defer allocator.free(tokens);
        if (tokens.len > 1) {
            var line_buf: std.ArrayList(u8) = .empty;
            defer line_buf.deinit(allocator);
            var first_part = true;
            for (tokens) |tok| {
                const tok_w = renderedProseWidth(tok.text);
                if (line_buf.items.len > 0 and renderedProseWidth(line_buf.items) + 1 + tok_w > safe_viewport) {
                    try appendViewportClampedSegment(allocator, out, line_buf.items, indent_cols, safe_viewport, kind, is_sentence_start and first_part, quote_depth);
                    line_buf.clearRetainingCapacity();
                    first_part = false;
                }
                if (line_buf.items.len > 0) try line_buf.append(allocator, ' ');
                try line_buf.appendSlice(allocator, tok.text);
            }
            if (line_buf.items.len > 0) {
                try appendViewportClampedSegment(allocator, out, line_buf.items, indent_cols, safe_viewport, kind, is_sentence_start and first_part, quote_depth);
            }
            return;
        }

        try appendViewportClampedSegment(allocator, out, segment, 0, safe_viewport, kind, is_sentence_start, quote_depth);
        return;
    }

    try appendHardChunkedRow(allocator, out, segment, indent_cols, body_width, kind, is_sentence_start, quote_depth);
}

fn appendViewportClampedSegment(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    segment: []const u8,
    indent_cols: usize,
    viewport_width: usize,
    kind: RowKind,
    is_sentence_start: bool,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const seg_width = renderedProseWidth(segment);
    if (seg_width <= viewport_width) {
        const fitted_indent = @min(indent_cols, viewport_width - seg_width);
        try out.append(allocator, .{
            .text = try prependSpaces(allocator, fitted_indent, segment),
            .kind = kind,
            .sentence_start = is_sentence_start,
            .quote_depth = quote_depth,
        });
        return;
    }
    try appendHardChunkedRow(allocator, out, segment, 0, viewport_width, kind, is_sentence_start, quote_depth);
}

fn appendHardChunkedRow(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    segment: []const u8,
    indent_cols: usize,
    max_body_width: usize,
    kind: RowKind,
    is_sentence_start: bool,
    quote_depth: usize,
) error{OutOfMemory}!void {
    var remaining = segment;
    var first = true;
    while (remaining.len > 0) {
        const chunk_len = nextColumnEnd(remaining, max_body_width);
        try out.append(allocator, .{
            .text = try prependSpaces(allocator, indent_cols, remaining[0..chunk_len]),
            .kind = kind,
            .sentence_start = is_sentence_start and first,
            .quote_depth = quote_depth,
        });
        remaining = remaining[chunk_len..];
        first = false;
    }
}

fn containsUnbreakableToken(text: []const u8) bool {
    var index: usize = 0;
    while (nextProseToken(text, &index)) |token| {
        if (isUnbreakableToken(token.text)) return true;
    }
    return false;
}

fn isUnbreakableToken(text: []const u8) bool {
    if (text.len == 0) return false;
    if (std.mem.indexOf(u8, text, "://") != null) return true;
    if (std.mem.indexOf(u8, text, "mailto:") != null) return true;
    if (hasMarkdownLinkOrImage(text)) return true;

    const core = trimTokenWrappers(text);
    if (core.len == 0) return false;
    if (std.ascii.startsWithIgnoreCase(core, "www.")) return true;
    if (std.mem.startsWith(u8, core, "/") or
        std.mem.startsWith(u8, core, "~/") or
        std.mem.startsWith(u8, core, "./") or
        std.mem.startsWith(u8, core, "../"))
    {
        return core.len > 1;
    }
    if (core.len >= 3 and std.ascii.isAlphabetic(core[0]) and core[1] == ':' and (core[2] == '\\' or core[2] == '/')) {
        return true;
    }
    if (hasPathSeparatorBetweenChars(core, '/') or hasPathSeparatorBetweenChars(core, '\\')) {
        return true;
    }
    return false;
}

fn hasMarkdownLinkOrImage(text: []const u8) bool {
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        if (text[index] == '!' and index + 1 < text.len and text[index + 1] == '[') {
            if (highlight.matchMarkdownImage(text, index) != null) return true;
        }
        if (text[index] == '[') {
            if (highlight.matchMarkdownLink(text, index) != null) return true;
        }
    }
    return false;
}

fn trimTokenWrappers(text: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = text.len;
    while (start < end and std.mem.indexOfScalar(u8, "([{<'\"`*_~", text[start]) != null) : (start += 1) {}
    while (end > start and std.mem.indexOfScalar(u8, ")]}>'\"`*_~.,;:!?", text[end - 1]) != null) : (end -= 1) {}
    return text[start..end];
}

fn hasPathSeparatorBetweenChars(text: []const u8, sep: u8) bool {
    for (text, 0..) |byte, idx| {
        if (byte == sep and idx > 0 and idx + 1 < text.len) return true;
    }
    return false;
}

fn prependSpaces(allocator: std.mem.Allocator, count: usize, text: []const u8) error{OutOfMemory}![]u8 {
    const buf = try allocator.alloc(u8, count + text.len);
    @memset(buf[0..count], ' ');
    @memcpy(buf[count..], text);
    return buf;
}

fn wrapText(allocator: std.mem.Allocator, text: []const u8, width: usize) error{OutOfMemory}![][]u8 {
    return wrapTextWithWidths(allocator, text, width, width);
}

fn wrapTextWithWidths(
    allocator: std.mem.Allocator,
    text: []const u8,
    first_width: usize,
    rest_width: usize,
) error{OutOfMemory}![][]u8 {
    if (renderedProseWidth(text) <= first_width) {
        const single = try allocator.alloc([]u8, 1);
        errdefer allocator.free(single);
        single[0] = try allocator.dupe(u8, text);
        return single;
    }

    const tokens = try tokenizeProse(allocator, text);
    defer allocator.free(tokens);

    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    var line_tokens: std.ArrayList(Token) = .empty;
    defer line_tokens.deinit(allocator);

    for (tokens) |token| {
        const limit = if (lines.items.len == 0) first_width else rest_width;
        if (line_tokens.items.len > 0 and joinedWidth(line_tokens.items) + 1 + renderedProseWidth(token.text) > limit) {
            const cut = findSoftCutIndex(line_tokens.items);
            try lines.append(allocator, try joinTokens(allocator, line_tokens.items[0..cut]));
            const remaining_count = line_tokens.items.len - cut;
            std.mem.copyForwards(Token, line_tokens.items[0..remaining_count], line_tokens.items[cut..]);
            line_tokens.items.len = remaining_count;
        }
        try line_tokens.append(allocator, token);
    }

    if (line_tokens.items.len > 0) {
        try lines.append(allocator, try joinTokens(allocator, line_tokens.items));
    }

    return lines.toOwnedSlice(allocator);
}

fn findSoftCutIndex(tokens: []const Token) usize {
    const min_cut = if (tokens.len > soft_break_lookback) tokens.len - soft_break_lookback else 1;
    var index = tokens.len;
    while (index > min_cut) {
        index -= 1;
        if (!tokens[index].is_atomic and isSoftBreakWord(tokens[index].text)) {
            return index;
        }
    }
    return tokens.len;
}

fn joinedWidth(tokens: []const Token) usize {
    var total: usize = 0;
    for (tokens, 0..) |token, index| {
        if (index > 0) total += 1;
        total += renderedProseWidth(token.text);
    }
    return total;
}

fn joinTokens(allocator: std.mem.Allocator, tokens: []const Token) error{OutOfMemory}![]u8 {
    var total_bytes: usize = 0;
    for (tokens, 0..) |token, index| {
        if (index > 0) total_bytes += 1;
        total_bytes += token.text.len;
    }

    const buf = try allocator.alloc(u8, total_bytes);
    var offset: usize = 0;
    for (tokens, 0..) |token, index| {
        if (index > 0) {
            buf[offset] = ' ';
            offset += 1;
        }
        @memcpy(buf[offset .. offset + token.text.len], token.text);
        offset += token.text.len;
    }
    return buf;
}

fn appendShapedLiteral(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    line: []const u8,
    width: usize,
    kind: RowKind,
    quote_depth: usize,
) error{OutOfMemory}!void {
    if (line.len == 0) {
        try out.append(allocator, .{
            .text = try allocator.dupe(u8, ""),
            .kind = kind,
            .quote_depth = quote_depth,
        });
        return;
    }

    var remaining = line;
    while (remaining.len > 0) {
        const chunk_len = nextColumnEnd(remaining, width);
        try out.append(allocator, .{
            .text = try allocator.dupe(u8, remaining[0..chunk_len]),
            .kind = kind,
            .quote_depth = quote_depth,
        });
        remaining = remaining[chunk_len..];
    }
}

fn appendHardWrapped(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    line: []const u8,
    width: usize,
) error{OutOfMemory}!void {
    if (line.len == 0) {
        try out.append(allocator, try allocator.dupe(u8, ""));
        return;
    }
    if (displayWidth(line) <= width) {
        try out.append(allocator, try allocator.dupe(u8, line));
        return;
    }

    var lead_spaces: usize = 0;
    while (lead_spaces < line.len and line[lead_spaces] == ' ') : (lead_spaces += 1) {}
    const cont_indent: usize = if (lead_spaces > 0 and lead_spaces + 4 <= width) lead_spaces else 0;

    var remaining = line;
    var is_first = true;
    while (remaining.len > 0) {
        const prefix_len: usize = if (is_first) 0 else cont_indent;
        const budget = width - prefix_len;
        const hard_end = nextColumnEnd(remaining, budget);
        if (hard_end >= remaining.len) {
            try appendIndentedRow(allocator, out, prefix_len, remaining);
            break;
        }

        const min_break: usize = if (is_first) lead_spaces else 0;
        var split_at: ?usize = null;
        if (hard_end < remaining.len and remaining[hard_end] == ' ') {
            if (hard_end > min_break) split_at = hard_end;
        }
        if (split_at == null) {
            var idx = hard_end;
            while (idx > min_break) {
                idx -= 1;
                if (remaining[idx] == ' ') {
                    split_at = idx;
                    break;
                }
            }
        }

        if (split_at) |sp| {
            const slice = std.mem.trimEnd(u8, remaining[0..sp], " ");
            try appendIndentedRow(allocator, out, prefix_len, slice);
            var next_start = sp;
            while (next_start < remaining.len and remaining[next_start] == ' ') : (next_start += 1) {}
            remaining = remaining[next_start..];
        } else {
            const chunk_len = @max(hard_end, 1);
            try appendIndentedRow(allocator, out, prefix_len, remaining[0..chunk_len]);
            remaining = remaining[chunk_len..];
        }
        is_first = false;
    }
}

fn appendIndentedRow(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    indent: usize,
    text: []const u8,
) error{OutOfMemory}!void {
    if (indent == 0) {
        try out.append(allocator, try allocator.dupe(u8, text));
        return;
    }
    const row = try allocator.alloc(u8, indent + text.len);
    @memset(row[0..indent], ' ');
    @memcpy(row[indent..], text);
    try out.append(allocator, row);
}

test "formats documented subordinate clause example at default width" {
    const allocator = std.testing.allocator;
    const input = "The agent records the command before it starts the shell because replay needs the original decision.";

    const rows = try formatProse(allocator, input, 80);
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("The agent records the command", rows[0]);
    try std.testing.expectEqualStrings("  before it starts the shell", rows[1]);
    try std.testing.expectEqualStrings("    because replay needs the original decision.", rows[2]);
}

test "supports ordinary, clause_breaks, and codeshape layout modes at the same width" {
    const allocator = std.testing.allocator;
    const input = "The agent records the command before it starts the shell because replay needs the original decision.";

    const ordinary = try formatProseStyled(allocator, input, 80, .{ .layout = .ordinary });
    defer freeRows(allocator, ordinary);
    try std.testing.expectEqual(@as(usize, 2), ordinary.len);
    try std.testing.expect(!std.mem.startsWith(u8, ordinary[1], "  "));

    const breaks_only = try formatProseStyled(allocator, input, 80, .{ .layout = .clause_breaks });
    defer freeRows(allocator, breaks_only);
    try std.testing.expectEqual(@as(usize, 3), breaks_only.len);
    try std.testing.expectEqualStrings("The agent records the command", breaks_only[0]);
    try std.testing.expectEqualStrings("before it starts the shell", breaks_only[1]);
    try std.testing.expectEqualStrings("because replay needs the original decision.", breaks_only[2]);

    const shaped = try formatProseStyled(allocator, input, 80, .{ .layout = .codeshape });
    defer freeRows(allocator, shaped);
    try std.testing.expectEqualStrings("  before it starts the shell", shaped[1]);
    try std.testing.expectEqualStrings("    because replay needs the original decision.", shaped[2]);
}

test "honors explicit markdown hard breaks and retains heading levels and list markers" {
    const allocator = std.testing.allocator;
    const input =
        \\### Deep Section
        \\
        \\First line with explicit break  
        \\Second line stays separate\
        \\Third line also separate
        \\
        \\* Star item
        \\+ Plus item
        \\2) Numbered item
    ;

    const rows = try formatProse(allocator, input, 80);
    defer freeRows(allocator, rows);

    try std.testing.expectEqualStrings("### Deep Section", rows[0]);
    try std.testing.expectEqualStrings("First line with explicit break", rows[2]);
    try std.testing.expectEqualStrings("Second line stays separate", rows[3]);
    try std.testing.expectEqualStrings("Third line also separate", rows[4]);
    try std.testing.expectEqualStrings("  * Star item", rows[6]);
    try std.testing.expectEqualStrings("  + Plus item", rows[7]);
    try std.testing.expectEqualStrings("  2) Numbered item", rows[8]);
}

test "preserves nested block quote depth with ordinary wrapping, explicit breaks, and fenced code" {
    const allocator = std.testing.allocator;
    const input =
        \\> > First quoted line  
        \\> > The agent records the command before it starts the shell because replay needs the original decision.
        \\> >
        \\> > ```bash
        \\> >     echo "keep indent"
        \\> > ```
    ;

    const wide = try formatProse(allocator, input, 80);
    defer freeRows(allocator, wide);

    try std.testing.expectEqualStrings("    First quoted line", wide[0]);
    try std.testing.expect(std.mem.startsWith(u8, wide[1], "    The agent records the command"));
    try std.testing.expect(!std.mem.startsWith(u8, wide[2], "      before"));
    try std.testing.expect(std.mem.startsWith(u8, wide[2], "    "));

    const narrow = try formatProse(allocator, input, 34);
    defer freeRows(allocator, narrow);

    for (narrow) |row| {
        try std.testing.expect(displayWidth(row) <= 34);
        if (row.len > 0) try std.testing.expect(std.mem.startsWith(u8, row, "    "));
        try std.testing.expect(std.mem.indexOf(u8, row, "│") == null);
    }

    var found_code = false;
    for (narrow) |row| {
        if (std.mem.eql(u8, row, "        echo \"keep indent\"")) found_code = true;
    }
    try std.testing.expect(found_code);
}

test "renders markdown links as OSC 8 clickable hyperlinks and wraps by label width" {
    const allocator = std.testing.allocator;
    const input = "See [before and after](https://example.com/very/long/path/that/would/otherwise/wrap) for details.";

    const rows = try formatProseStyled(allocator, input, 56, .{ .color = true });
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const stripped = try stripAnsi(allocator, rows[0]);
    defer allocator.free(stripped);
    try std.testing.expectEqualStrings("See before and after for details.", stripped);
    try std.testing.expect(std.mem.indexOf(u8, rows[0], "\x1b]8;;https://example.com/very/long/path/that/would/otherwise/wrap\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[0], palette.underline ++ palette.entity ++ "before and after" ++ palette.default_fg ++ palette.no_underline) != null);
    try std.testing.expectEqual(displayWidth(stripped), displayWidth(rows[0]));
}

test "keeps abbreviations and initials together and splits typographic sentence endings" {
    const allocator = std.testing.allocator;
    const input = "Dr. J. Smith tested e.g. Ollama. “Wait…” “Next sentence stays separate.”";

    const rows = try formatProse(allocator, input, 80);
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("Dr. J. Smith tested e.g. Ollama.", rows[0]);
    try std.testing.expectEqualStrings("“Wait…”", rows[1]);
    try std.testing.expectEqualStrings("“Next sentence stays separate.”", rows[2]);
}

test "shapes explanatory prose while keeping fenced bash blocks and indentation verbatim" {
    const allocator = std.testing.allocator;
    const input =
        \\The agent records the command before it starts the shell because replay needs the original decision.
        \\
        \\```bash
        \\if true; then
        \\    echo "hello because world"
        \\fi
        \\```
    ;

    const rows = try formatProse(allocator, input, 80);
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 9), rows.len);
    try std.testing.expectEqualStrings("The agent records the command", rows[0]);
    try std.testing.expectEqualStrings("  before it starts the shell", rows[1]);
    try std.testing.expectEqualStrings("    because replay needs the original decision.", rows[2]);
    try std.testing.expectEqualStrings("", rows[3]);
    try std.testing.expect(std.mem.startsWith(u8, rows[4], "─ bash ─"));
    try std.testing.expectEqual(@as(usize, 80), displayWidth(rows[4]));
    try std.testing.expectEqualStrings("if true; then", rows[5]);
    try std.testing.expectEqualStrings("    echo \"hello because world\"", rows[6]);
    try std.testing.expectEqualStrings("fi", rows[7]);
    try std.testing.expect(std.mem.startsWith(u8, rows[8], "────"));
    try std.testing.expectEqual(@as(usize, 80), displayWidth(rows[8]));
}

test "rewraps prose to narrower viewport while keeping literal code intact" {
    const allocator = std.testing.allocator;
    const input =
        \\The agent records the command before it starts the shell because replay needs the original decision.
        \\
        \\```bash
        \\  echo "ok"
        \\```
    ;

    const rows = try formatProse(allocator, input, 34);
    defer freeRows(allocator, rows);

    for (rows) |row| {
        try std.testing.expect(displayWidth(row) <= 34);
    }

    var found_literal = false;
    for (rows) |row| {
        if (std.mem.eql(u8, row, "  echo \"ok\"")) found_literal = true;
    }
    try std.testing.expect(found_literal);
}

test "preserves inline code spans without splitting on internal dots or keywords" {
    const allocator = std.testing.allocator;
    const input = "Call `std.Io.Dir.cwd()` when reading files.";

    const rows = try formatProse(allocator, input, 80);
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("Call `std.Io.Dir.cwd()` when reading files.", rows[0]);
}

test "highlights connectors, negations, numbers, strings, and dims fences without prose indent guides" {
    const allocator = std.testing.allocator;
    const input =
        \\The agent never runs 2 commands before it logs "ok" because replay needs 100% fidelity.
        \\
        \\```bash
        \\echo "not and 42"
        \\```
    ;

    const plain = try formatProse(allocator, input, 80);
    defer freeRows(allocator, plain);

    const colored = try formatProseStyled(allocator, input, 80, .{ .color = true });
    defer freeRows(allocator, colored);

    try std.testing.expectEqual(plain.len, colored.len);
    for (plain, colored) |plain_row, colored_row| {
        try std.testing.expectEqual(displayWidth(plain_row), displayWidth(colored_row));
    }

    const joined = try std.mem.join(allocator, "\n", colored);
    defer allocator.free(joined);

    try std.testing.expect(std.mem.indexOf(u8, joined, palette.negation ++ "never" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.number ++ "2" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, colored[1], "│") == null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.keyword ++ "before" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.string ++ "\"ok\"" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.keyword ++ "because" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.number ++ "100%" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.startsWith(u8, colored[colored.len - 3], palette.muted ++ "─ bash ─"));
    const plain_code = try stripAnsi(allocator, colored[colored.len - 2]);
    defer allocator.free(plain_code);
    try std.testing.expectEqualStrings("echo \"not and 42\"", plain_code);
    try std.testing.expect(std.mem.indexOf(u8, colored[colored.len - 2], palette.string ++ "\"not and 42\"" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.startsWith(u8, colored[colored.len - 1], palette.muted ++ "────"));
}

test "shapes clauses inside list items and preserves nested bullet indentation" {
    const allocator = std.testing.allocator;
    const input =
        \\- The agent records the command before it starts the shell because replay needs the original decision.
        \\  - Nested child item.
    ;

    const rows = try formatProse(allocator, input, 80);
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqualStrings("  - The agent records the command", rows[0]);
    try std.testing.expectEqualStrings("      before it starts the shell", rows[1]);
    try std.testing.expectEqualStrings("        because replay needs the original decision.", rows[2]);
    try std.testing.expectEqualStrings("    - Nested child item.", rows[3]);
}

test "formats GFM pipe tables with column alignment, divider, and inline markdown" {
    const allocator = std.testing.allocator;
    const input =
        \\Summary:
        \\
        \\| Tool | Status | Count |
        \\| :--- | :---: | ---: |
        \\| `bash` | ok | 12 |
        \\| git | fail | 3 |
    ;

    const colored = try formatProseStyled(allocator, input, 80, .{ .color = true });
    defer freeRows(allocator, colored);

    try std.testing.expectEqual(@as(usize, 6), colored.len);

    const header_plain = try stripAnsi(allocator, colored[2]);
    defer allocator.free(header_plain);
    const divider_plain = try stripAnsi(allocator, colored[3]);
    defer allocator.free(divider_plain);
    const row1_plain = try stripAnsi(allocator, colored[4]);
    defer allocator.free(row1_plain);
    const row2_plain = try stripAnsi(allocator, colored[5]);
    defer allocator.free(row2_plain);

    try std.testing.expectEqualStrings("Tool │ Status │ Count", header_plain);
    try std.testing.expectEqualStrings("─────┼────────┼──────", divider_plain);
    try std.testing.expectEqualStrings("bash │   ok   │    12", row1_plain);
    try std.testing.expectEqualStrings("git  │  fail  │     3", row2_plain);

    try std.testing.expect(std.mem.indexOf(u8, colored[2], palette.bold) != null);
    try std.testing.expect(std.mem.indexOf(u8, colored[4], palette.inline_code_bg ++ palette.inline_code ++ "bash") != null);
}

test "highlights diff fenced blocks with added, removed, and hunk colors" {
    const allocator = std.testing.allocator;
    const input =
        \\```diff
        \\--- a/main.zig
        \\+++ b/main.zig
        \\@@ -1,2 +1,2 @@
        \\-const old = 1;
        \\+const new = 2;
        \\```
    ;

    const colored = try formatProseStyled(allocator, input, 80, .{ .color = true });
    defer freeRows(allocator, colored);

    try std.testing.expectEqual(@as(usize, 7), colored.len);
    try std.testing.expect(std.mem.startsWith(u8, colored[0], palette.muted ++ "─ diff ─"));
    try std.testing.expect(std.mem.indexOf(u8, colored[1], palette.muted ++ "--- a/main.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored[3], palette.inline_code ++ "@@ -1,2 +1,2 @@") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored[4], palette.negation ++ "-const old = 1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored[5], palette.string ++ "+const new = 2;") != null);
}

test "preserves bold and italic styling when CodeShape wraps or splits a span across multiple lines" {
    const allocator = std.testing.allocator;
    const input =
        \\- The block can inspect one Bash result and decide what to run next *without another model round trip*.
        \\
        \\The distinctive bit is **sending a program rather than a shell command**.
    ;

    const colored = try formatProseStyled(allocator, input, 56, .{ .color = true });
    defer freeRows(allocator, colored);

    var saw_italic_without = false;
    var saw_italic_round = false;
    var saw_bold_sending = false;
    var saw_bold_command = false;

    for (colored) |row| {
        const plain = try stripAnsi(allocator, row);
        defer allocator.free(plain);
        try std.testing.expect(std.mem.indexOf(u8, plain, "**") == null);
        try std.testing.expect(std.mem.indexOf(u8, plain, "*") == null);
        if (std.mem.indexOf(u8, row, palette.italic) != null and std.mem.indexOf(u8, plain, "without") != null) {
            saw_italic_without = true;
        }
        if (std.mem.indexOf(u8, row, palette.italic) != null and std.mem.indexOf(u8, plain, "round trip") != null) {
            saw_italic_round = true;
        }
        if (std.mem.indexOf(u8, row, palette.bold) != null and std.mem.indexOf(u8, plain, "sending a program") != null) {
            saw_bold_sending = true;
        }
        if (std.mem.indexOf(u8, row, palette.bold) != null and std.mem.indexOf(u8, plain, "shell command") != null) {
            saw_bold_command = true;
        }
    }

    try std.testing.expect(saw_italic_without);
    try std.testing.expect(saw_italic_round);
    try std.testing.expect(saw_bold_sending);
    try std.testing.expect(saw_bold_command);
}

test "preserves Markdown bold across line wraps without displaying markers" {
    const allocator = std.testing.allocator;
    const input = "**Bold words stay together** then plain.";

    for ([_]LayoutMode{ .codeshape, .clause_breaks, .ordinary }) |layout| {
        const rows = try formatProseStyled(allocator, input, 18, .{ .color = true, .layout = layout });
        defer freeRows(allocator, rows);

        var bold_rows: usize = 0;
        var saw_then_unbold = false;
        var saw_plain_unbold = false;
        for (rows) |row| {
            const plain = try stripAnsi(allocator, row);
            defer allocator.free(plain);
            try std.testing.expect(std.mem.indexOf(u8, plain, "**") == null);
            try std.testing.expect(displayWidth(row) <= 18);

            if (std.mem.indexOf(u8, plain, "Bold") != null or std.mem.indexOf(u8, plain, "together") != null) {
                try std.testing.expect(std.mem.indexOf(u8, row, palette.bold) != null);
                try std.testing.expect(std.mem.indexOf(u8, row, palette.normal_weight) != null);
                bold_rows += 1;
            }
            if (std.mem.indexOf(u8, row, "then")) |pos| {
                const last_bold = std.mem.lastIndexOf(u8, row[0..pos], palette.bold);
                const last_norm = std.mem.lastIndexOf(u8, row[0..pos], palette.normal_weight);
                if (last_bold) |b| try std.testing.expect(last_norm != null and last_norm.? > b);
                saw_then_unbold = true;
            }
            if (std.mem.indexOf(u8, row, "plain.")) |pos| {
                const last_bold = std.mem.lastIndexOf(u8, row[0..pos], palette.bold);
                const last_norm = std.mem.lastIndexOf(u8, row[0..pos], palette.normal_weight);
                if (last_bold) |b| try std.testing.expect(last_norm != null and last_norm.? > b);
                saw_plain_unbold = true;
            }
        }
        try std.testing.expect(bold_rows >= 2);
        try std.testing.expect(saw_then_unbold);
        try std.testing.expect(saw_plain_unbold);
    }

    const unmatched = try formatProseStyled(allocator, "**unmatched start\n\nkeep **bold** intact", 40, .{ .color = true });
    defer freeRows(allocator, unmatched);
    try std.testing.expect(std.mem.indexOf(u8, unmatched[0], "**unmatched") != null);
    var saw_intact_bold = false;
    for (unmatched) |row| {
        if (std.mem.indexOf(u8, row, palette.bold ++ "bold" ++ palette.normal_weight) != null) {
            saw_intact_bold = true;
        }
    }
    try std.testing.expect(saw_intact_bold);
}

test "displays literal payloads verbatim even when containing English sentences" {
    const allocator = std.testing.allocator;
    const input = "The agent records the command before it starts the shell because replay needs the original decision.";

    const rows = try formatLiteral(allocator, input, 120);
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings(input, rows[0]);
}

test "word-wraps long literal lines at spaces while preserving hanging indentation" {
    const allocator = std.testing.allocator;
    const input = "   The inline preview was truncated cleanly here.";

    const rows = try formatLiteral(allocator, input, 24);
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("   The inline preview", rows[0]);
    try std.testing.expectEqualStrings("   was truncated cleanly", rows[1]);
    try std.testing.expectEqualStrings("   here.", rows[2]);
}

test "never linebreaks filepaths or links in prose and keeps inline code styling intact" {
    const allocator = std.testing.allocator;
    const path = "~/.local/lib/node_modules/@earendil-works/pi-coding-agent/dist/core/system-prompt.js";
    const input =
        "The template is in `" ++ path ++ "`.\n\n" ++
        "Read https://en.wikipedia.org/wiki/Zig_(programming_language) and [the architecture reference guide](https://example.com/docs/simplex/architecture/overview.html) for details.";

    const colored = try formatProseStyled(allocator, input, 100, .{ .color = true });
    defer freeRows(allocator, colored);

    var saw_full_path_styled = false;
    var saw_full_wiki_url = false;
    var saw_full_md_link = false;

    for (colored) |row| {
        const plain = try stripAnsi(allocator, row);
        defer allocator.free(plain);
        if (std.mem.indexOf(u8, plain, path) != null) {
            try std.testing.expect(std.mem.indexOf(u8, plain, "`") == null);
            try std.testing.expect(std.mem.indexOf(u8, row, palette.inline_code) != null);
            saw_full_path_styled = true;
        }
        if (std.mem.indexOf(u8, plain, "https://en.wikipedia.org/wiki/Zig_(programming_language)") != null) {
            saw_full_wiki_url = true;
        }
        if (std.mem.indexOf(u8, plain, "the architecture reference guide") != null) {
            saw_full_md_link = true;
        }
    }

    try std.testing.expect(saw_full_path_styled);
    try std.testing.expect(saw_full_wiki_url);
    try std.testing.expect(saw_full_md_link);

    const narrow = try formatProseStyled(allocator, input, 40, .{ .color = true });
    defer freeRows(allocator, narrow);
    var joined_narrow: std.ArrayList(u8) = .empty;
    defer joined_narrow.deinit(allocator);
    for (narrow) |row| {
        try std.testing.expect(displayWidth(row) <= 40);
        const plain = try stripAnsi(allocator, row);
        defer allocator.free(plain);
        try joined_narrow.appendSlice(allocator, std.mem.trim(u8, plain, " "));
    }
    try std.testing.expect(std.mem.indexOf(u8, joined_narrow.items, "system-prompt.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined_narrow.items, "Zig_(programming_language)") != null);
}

test "renders GFM tables aligned by display width with inline markdown and wide Unicode across narrow widths without losing cell text" {
    const allocator = std.testing.allocator;
    const input =
        \\| Component | Locale | Notes | Count |
        \\| :--- | :---: | :--- | ---: |
        \\| `event_log` | 日本語 | **durable append** and recovery | 12 |
        \\| `codeshape` | café 🚀 | *aligned* columns with `inline_code` | 420 |
    ;

    const wide = try formatProseStyled(allocator, input, 90, .{ .color = true });
    defer freeRows(allocator, wide);
    try std.testing.expectEqual(@as(usize, 4), wide.len);

    var pipe_positions: [4][3]usize = undefined;
    for (wide, 0..) |row, r| {
        try std.testing.expect(displayWidth(row) <= 90);
        const plain = try stripAnsi(allocator, row);
        defer allocator.free(plain);
        if (r == 1) continue;
        var col_x: usize = 0;
        var found: usize = 0;
        var i: usize = 0;
        while (i < plain.len) {
            const step = utf8SequenceLen(plain[i]);
            const end = @min(i + step, plain.len);
            if (std.mem.eql(u8, plain[i..end], "│")) {
                pipe_positions[r][found] = col_x;
                found += 1;
            }
            col_x += displayWidth(plain[i..end]);
            i = end;
        }
        try std.testing.expectEqual(@as(usize, 3), found);
    }
    try std.testing.expectEqualSlices(usize, &pipe_positions[0], &pipe_positions[2]);
    try std.testing.expectEqualSlices(usize, &pipe_positions[0], &pipe_positions[3]);

    const wide_plain = try formatProseStyled(allocator, input, 90, .{ .color = false });
    defer freeRows(allocator, wide_plain);
    try std.testing.expectEqual(wide.len, wide_plain.len);
    for (wide, wide_plain) |c_row, p_row| {
        const stripped = try stripAnsi(allocator, c_row);
        defer allocator.free(stripped);
        try std.testing.expectEqualStrings(stripped, p_row);
    }

    for ([_]usize{ 44, 34, 22 }) |narrow_width| {
        const rows = try formatProseStyled(allocator, input, narrow_width, .{ .color = true });
        defer freeRows(allocator, rows);
        try std.testing.expect(rows.len >= 4);

        var combined: std.ArrayList(u8) = .empty;
        defer combined.deinit(allocator);
        var cols_joined: [4]std.ArrayList(u8) = .{ .empty, .empty, .empty, .empty };
        defer for (&cols_joined) |*c| c.deinit(allocator);

        var saw_pipes = false;
        for (rows) |row| {
            try std.testing.expect(displayWidth(row) <= narrow_width);
            const plain = try stripAnsi(allocator, row);
            defer allocator.free(plain);
            try combined.appendSlice(allocator, plain);
            try combined.append(allocator, '\n');

            if (std.mem.indexOf(u8, plain, " │ ") != null) {
                saw_pipes = true;
                var parts = std.mem.splitSequence(u8, plain, " │ ");
                var c_idx: usize = 0;
                while (parts.next()) |part| : (c_idx += 1) {
                    if (c_idx < 4) {
                        const cell_trimmed = std.mem.trim(u8, part, " ");
                        try cols_joined[c_idx].appendSlice(allocator, cell_trimmed);
                    }
                }
            }
        }
        try std.testing.expect(std.mem.indexOf(u8, combined.items, "**") == null);
        try std.testing.expect(std.mem.indexOf(u8, combined.items, "`") == null);

        if (saw_pipes) {
            try std.testing.expect(std.mem.indexOf(u8, cols_joined[0].items, "event_log") != null);
            try std.testing.expect(std.mem.indexOf(u8, cols_joined[0].items, "codeshape") != null);
            try std.testing.expect(std.mem.indexOf(u8, cols_joined[1].items, "日本語") != null);
            try std.testing.expect(std.mem.indexOf(u8, cols_joined[1].items, "café") != null);
            try std.testing.expect(std.mem.indexOf(u8, cols_joined[1].items, "🚀") != null);
            try std.testing.expect(std.mem.indexOf(u8, cols_joined[2].items, "durable") != null);
            try std.testing.expect(std.mem.indexOf(u8, cols_joined[2].items, "recovery") != null);
            try std.testing.expect(std.mem.indexOf(u8, cols_joined[2].items, "inline_code") != null);
            try std.testing.expect(std.mem.indexOf(u8, cols_joined[3].items, "420") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, combined.items, "event_log") != null);
            try std.testing.expect(std.mem.indexOf(u8, combined.items, "日本語") != null);
            try std.testing.expect(std.mem.indexOf(u8, combined.items, "durable") != null);
            try std.testing.expect(std.mem.indexOf(u8, combined.items, "recovery") != null);
            try std.testing.expect(std.mem.indexOf(u8, combined.items, "codeshape") != null);
            try std.testing.expect(std.mem.indexOf(u8, combined.items, "café") != null);
            try std.testing.expect(std.mem.indexOf(u8, combined.items, "🚀") != null);
            try std.testing.expect(std.mem.indexOf(u8, combined.items, "inline_code") != null);
            try std.testing.expect(std.mem.indexOf(u8, combined.items, "420") != null);
        }
    }
}

test "calm codeprose mode keeps CodeShape layout and idiomatic Markdown styling while stripping word-level prose colors" {
    const allocator = std.testing.allocator;
    const input =
        \\## Overview
        \\
        \\The agent logs each command before running Bash because duplicate writes never replay 42 "records" safely.
        \\
        \\Use `zig build test` and **verify** *every* [link](https://example.com) first.
        \\
        \\```zig
        \\const count = 42;
        \\```
    ;

    const calm_rows = try formatProseStyled(allocator, input, 80, .{ .color = true, .layout = .calm });
    defer freeRows(allocator, calm_rows);
    const shaped_rows = try formatProseStyled(allocator, input, 80, .{ .color = true, .layout = .codeshape });
    defer freeRows(allocator, shaped_rows);

    try std.testing.expectEqual(shaped_rows.len, calm_rows.len);
    for (shaped_rows, calm_rows) |s_row, c_row| {
        const s_plain = try stripAnsi(allocator, s_row);
        defer allocator.free(s_plain);
        const c_plain = try stripAnsi(allocator, c_row);
        defer allocator.free(c_plain);
        try std.testing.expectEqualStrings(s_plain, c_plain);
    }

    try std.testing.expect(std.mem.indexOf(u8, calm_rows[0], palette.bold) != null);
    try std.testing.expect(std.mem.indexOf(u8, calm_rows[0], palette.muted ++ "##") != null);

    var saw_before_plain = false;
    var saw_because_plain = false;
    var saw_md_code = false;
    var saw_md_bold = false;
    var saw_md_italic = false;
    var saw_code_keyword = false;
    for (calm_rows) |row| {
        if (std.mem.indexOf(u8, row, "before running") != null) {
            saw_before_plain = true;
            try std.testing.expect(std.mem.indexOf(u8, row, "\x1b[") == null);
        }
        if (std.mem.indexOf(u8, row, "because duplicate") != null) {
            saw_because_plain = true;
            try std.testing.expect(std.mem.indexOf(u8, row, "\x1b[") == null);
        }
        if (std.mem.indexOf(u8, row, palette.inline_code ++ "zig build test") != null) saw_md_code = true;
        if (std.mem.indexOf(u8, row, palette.bold ++ "verify" ++ palette.normal_weight) != null) saw_md_bold = true;
        if (std.mem.indexOf(u8, row, palette.italic ++ "every" ++ palette.no_italic) != null) saw_md_italic = true;
        if (std.mem.indexOf(u8, row, palette.keyword ++ "const") != null) saw_code_keyword = true;
    }
    try std.testing.expect(saw_before_plain);
    try std.testing.expect(saw_because_plain);
    try std.testing.expect(saw_md_code);
    try std.testing.expect(saw_md_bold);
    try std.testing.expect(saw_md_italic);
    try std.testing.expect(saw_code_keyword);
}
