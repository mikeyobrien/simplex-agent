const std = @import("std");
const highlight = @import("highlight.zig");

const ShapedRow = highlight.ShapedRow;
const nextGrapheme = highlight.nextGrapheme;
const renderedProseWidth = highlight.renderedProseWidth;

fn freeRows(allocator: std.mem.Allocator, rows: [][]u8) void {
    for (rows) |row| allocator.free(row);
    allocator.free(rows);
}

pub fn isTableLine(trimmed: []const u8) bool {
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
    while (index < trimmed.len) {
        if (trimmed[index] == '\\' and index + 1 < trimmed.len) {
            index += 2;
            continue;
        }
        if (trimmed[index] == '`') {
            if (highlight.findClosingBacktick(trimmed, index)) |close_end| {
                index = close_end;
                continue;
            }
            while (index < trimmed.len and trimmed[index] == '`') : (index += 1) {}
            continue;
        }
        if (trimmed[index] == '|') {
            try cells.append(allocator, std.mem.trim(u8, trimmed[start..index], " \t"));
            start = index + 1;
            index += 1;
            continue;
        }
        index += 1;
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
    link_url: ?[]const u8 = null,
};

fn sameOptionalSlice(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn collectCellGlyphs(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(StyledGlyph),
    text: []const u8,
    style: CellStyle,
    link_url: ?[]const u8,
) error{OutOfMemory}!void {
    if (style == .code) {
        var idx: usize = 0;
        while (idx < text.len) {
            const g = nextGrapheme(text, idx);
            const end = @min(idx + g.len, text.len);
            try out.append(allocator, .{
                .bytes = text[idx..end],
                .width = g.width,
                .style = .code,
                .link_url = link_url,
            });
            idx = end;
        }
        return;
    }

    var idx: usize = 0;
    while (idx < text.len) {
        const byte = text[idx];
        if (byte == '\\' and idx + 1 < text.len and highlight.isEscapableMarkdownChar(text[idx + 1])) {
            const slice = text[idx + 1 .. idx + 2];
            try out.append(allocator, .{ .bytes = slice, .width = 1, .style = style, .link_url = link_url });
            idx += 2;
            continue;
        }
        if (byte == '`') {
            if (highlight.findClosingBacktick(text, idx)) |close_end| {
                const inner = highlight.stripInlineCodeDelimiters(text[idx..close_end]);
                try collectCellGlyphs(allocator, out, inner, .code, link_url);
                idx = close_end;
                continue;
            }
            while (idx < text.len and text[idx] == '`') : (idx += 1) {
                try out.append(allocator, .{ .bytes = text[idx .. idx + 1], .width = 1, .style = style, .link_url = link_url });
            }
            continue;
        }
        if (highlight.matchEmphasisSpan(text, idx)) |span| {
            const next_style: CellStyle = switch (span.kind) {
                .bold => .bold,
                .italic => .italic,
                .bold_italic => .bold_italic,
                .strikethrough => .strikethrough,
            };
            try collectCellGlyphs(allocator, out, text[span.inner_start..span.inner_end], next_style, link_url);
            idx = span.next_index;
            continue;
        }
        if (byte == '!' and idx + 1 < text.len and text[idx + 1] == '[') {
            if (highlight.matchMarkdownImage(text, idx)) |img| {
                const alt = text[img.label_start..img.label_end];
                const url = text[img.url_start..img.url_end];
                try collectCellGlyphs(allocator, out, if (alt.len > 0) alt else "image", style, url);
                idx = img.end;
                continue;
            }
        }
        if (byte == '[') {
            if (highlight.matchMarkdownLink(text, idx)) |link| {
                const url = text[link.url_start..link.url_end];
                try collectCellGlyphs(allocator, out, text[link.label_start..link.label_end], style, url);
                idx = link.end;
                continue;
            }
        }
        if (byte == '<') {
            if (highlight.matchAutolink(text, idx)) |auto| {
                const url = text[auto.url_start..auto.url_end];
                try collectCellGlyphs(allocator, out, url, style, url);
                idx = auto.end;
                continue;
            }
        }
        if (link_url == null) {
            if (highlight.matchUrl(text, idx)) |url_end| {
                const url = text[idx..url_end];
                try collectCellGlyphs(allocator, out, url, style, url);
                idx = url_end;
                continue;
            }
        }
        const g = nextGrapheme(text, idx);
        const end = @min(idx + g.len, text.len);
        try out.append(allocator, .{
            .bytes = text[idx..end],
            .width = g.width,
            .style = style,
            .link_url = link_url,
        });
        idx = end;
    }
}

fn isGlyphSpace(g: StyledGlyph) bool {
    return g.bytes.len == 1 and (g.bytes[0] == ' ' or g.bytes[0] == '\t');
}

fn isProseSpace(g: StyledGlyph) bool {
    return g.style != .code and isGlyphSpace(g);
}

fn appendStyledRun(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    glyphs: []const StyledGlyph,
    style: CellStyle,
    link_url: ?[]const u8,
) error{OutOfMemory}!void {
    if (glyphs.len == 0) return;

    if (style == .plain) {
        if (link_url) |url| {
            try out.append(allocator, '[');
            for (glyphs) |g| try out.appendSlice(allocator, g.bytes);
            try out.appendSlice(allocator, "](");
            try out.appendSlice(allocator, url);
            try out.append(allocator, ')');
            return;
        }
        for (glyphs) |g| {
            if (g.bytes.len == 1 and (g.bytes[0] == '*' or g.bytes[0] == '_' or g.bytes[0] == '`' or g.bytes[0] == '~' or g.bytes[0] == '\\')) {
                try out.append(allocator, '\\');
            }
            try out.appendSlice(allocator, g.bytes);
        }
        return;
    }

    if (style == .code) {
        var max_backtick_run: usize = 0;
        var current_run: usize = 0;
        for (glyphs) |g| {
            for (g.bytes) |b| {
                if (b == '`') {
                    current_run += 1;
                    if (current_run > max_backtick_run) max_backtick_run = current_run;
                } else {
                    current_run = 0;
                }
            }
        }
        const tick_count = max_backtick_run + 1;
        const first_byte = glyphs[0].bytes[0];
        const last_slice = glyphs[glyphs.len - 1].bytes;
        const last_byte = last_slice[last_slice.len - 1];
        var all_spaces = true;
        for (glyphs) |g| {
            if (!(g.bytes.len == 1 and g.bytes[0] == ' ')) {
                all_spaces = false;
                break;
            }
        }
        const needs_pad = first_byte == '`' or last_byte == '`' or
            (first_byte == ' ' and last_byte == ' ' and !all_spaces);

        if (link_url != null) try out.append(allocator, '[');
        try out.appendNTimes(allocator, '`', tick_count);
        if (needs_pad) try out.append(allocator, ' ');
        for (glyphs) |g| try out.appendSlice(allocator, g.bytes);
        if (needs_pad) try out.append(allocator, ' ');
        try out.appendNTimes(allocator, '`', tick_count);
        if (link_url) |url| {
            try out.appendSlice(allocator, "](");
            try out.appendSlice(allocator, url);
            try out.append(allocator, ')');
        }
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
        if (link_url != null) try out.append(allocator, '[');
        for (glyphs[first..last]) |g| try out.appendSlice(allocator, g.bytes);
        if (link_url) |url| {
            try out.appendSlice(allocator, "](");
            try out.appendSlice(allocator, url);
            try out.append(allocator, ')');
        }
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
        const link_url = glyphs[idx].link_url;
        var end = idx + 1;
        while (end < glyphs.len and glyphs[end].style == style and sameOptionalSlice(glyphs[end].link_url, link_url)) : (end += 1) {}
        try appendStyledRun(allocator, &out, glyphs[idx..end], style, link_url);
        idx = end;
    }
    return out.toOwnedSlice(allocator);
}

fn appendWrappedWordGlyphs(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList([]u8),
    current: *std.ArrayList(StyledGlyph),
    current_cols: *usize,
    word: []const StyledGlyph,
    limit: usize,
) error{OutOfMemory}!void {
    var pos: usize = 0;
    while (pos < word.len) {
        const chunk_is_space = isGlyphSpace(word[pos]);
        const chunk_start = pos;
        var chunk_cols: usize = 0;
        while (pos < word.len and isGlyphSpace(word[pos]) == chunk_is_space) : (pos += 1) {
            chunk_cols += word[pos].width;
        }
        const chunk = word[chunk_start..pos];

        if (current_cols.* > 0 and current_cols.* + chunk_cols <= limit) {
            try current.appendSlice(allocator, chunk);
            current_cols.* += chunk_cols;
            continue;
        }
        if (chunk_cols <= limit) {
            if (current_cols.* > 0) {
                try lines.ensureUnusedCapacity(allocator, 1);
                lines.appendAssumeCapacity(try serializeStyledLine(allocator, current.items));
                current.clearRetainingCapacity();
                current_cols.* = 0;
            }
            try current.appendSlice(allocator, chunk);
            current_cols.* = chunk_cols;
            continue;
        }
        if (current_cols.* > 0) {
            try lines.ensureUnusedCapacity(allocator, 1);
            lines.appendAssumeCapacity(try serializeStyledLine(allocator, current.items));
            current.clearRetainingCapacity();
            current_cols.* = 0;
        }
        for (chunk) |g| {
            if (current_cols.* > 0 and current_cols.* + g.width > limit) {
                try lines.ensureUnusedCapacity(allocator, 1);
                lines.appendAssumeCapacity(try serializeStyledLine(allocator, current.items));
                current.clearRetainingCapacity();
                current_cols.* = 0;
            }
            try current.append(allocator, g);
            current_cols.* += g.width;
        }
    }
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
    try collectCellGlyphs(allocator, &glyphs, raw_cell, .plain, null);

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
        var pending_space: ?StyledGlyph = null;
        while (idx < glyphs.items.len and isProseSpace(glyphs.items[idx])) : (idx += 1) {
            if (pending_space == null) pending_space = glyphs.items[idx];
        }
        if (idx >= glyphs.items.len) break;

        const word_start = idx;
        var word_cols: usize = 0;
        while (idx < glyphs.items.len and !isProseSpace(glyphs.items[idx])) : (idx += 1) {
            word_cols += glyphs.items[idx].width;
        }
        const word = glyphs.items[word_start..idx];

        if (current_cols > 0 and current_cols + 1 + word_cols <= limit) {
            const space_glyph = StyledGlyph{
                .bytes = " ",
                .width = 1,
                .style = if (pending_space) |sp| sp.style else .plain,
                .link_url = if (pending_space) |sp| sp.link_url else null,
            };
            try current.append(allocator, space_glyph);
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
            try lines.ensureUnusedCapacity(allocator, 1);
            lines.appendAssumeCapacity(try serializeStyledLine(allocator, current.items));
            current.clearRetainingCapacity();
            try current.appendSlice(allocator, word);
            current_cols = word_cols;
            continue;
        }

        if (current_cols > 0) {
            try lines.ensureUnusedCapacity(allocator, 1);
            lines.appendAssumeCapacity(try serializeStyledLine(allocator, current.items));
            current.clearRetainingCapacity();
            current_cols = 0;
        }

        try appendWrappedWordGlyphs(allocator, &lines, &current, &current_cols, word, limit);
    }

    if (current.items.len > 0 or lines.items.len == 0) {
        try lines.ensureUnusedCapacity(allocator, 1);
        lines.appendAssumeCapacity(try serializeStyledLine(allocator, current.items));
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
            try out.ensureUnusedCapacity(allocator, wrapped.len);
            for (wrapped) |line| {
                out.appendAssumeCapacity(.{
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
            try out.ensureUnusedCapacity(allocator, 1);
            out.appendAssumeCapacity(.{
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
            try out.ensureUnusedCapacity(allocator, wrapped.len);
            for (wrapped) |line| {
                out.appendAssumeCapacity(.{
                    .text = try allocator.dupe(u8, line),
                    .kind = .prose,
                    .quote_depth = quote_depth,
                });
            }
        }
    }
}

pub fn appendFormattedTable(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    raw_lines: []const []const u8,
    viewport_width: usize,
    quote_depth: usize,
) error{OutOfMemory}!bool {
    if (raw_lines.len < 2) return false;

    const delim_cells = try splitTableCells(allocator, raw_lines[1]);
    defer allocator.free(delim_cells);
    if (delim_cells.len == 0) return false;

    var parsed_aligns: std.ArrayList(TableAlign) = .empty;
    defer parsed_aligns.deinit(allocator);
    for (delim_cells) |cell| {
        const alignment = parseTableDelimiterCell(cell) orelse return false;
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

    if (!fitColumnWidths(col_widths, min_widths, viewport_width)) {
        try appendStackedTable(allocator, out, parsed_rows.items, num_cols, viewport_width, quote_depth);
        return true;
    }

    const wrapped_cols = try allocator.alloc([][]u8, num_cols);
    defer allocator.free(wrapped_cols);

    for (parsed_rows.items, 0..) |row_cells, row_index| {
        try appendTableRow(
            allocator,
            out,
            row_cells,
            wrapped_cols,
            col_widths,
            alignments,
            if (row_index == 0) .table_header else .table_row,
            quote_depth,
        );
        if (row_index == 0) {
            try appendTableHeaderDivider(allocator, out, col_widths, quote_depth);
        }
    }
    return true;
}

fn fitColumnWidths(col_widths: []usize, min_widths: []usize, viewport_width: usize) bool {
    const sep_cols = (col_widths.len - 1) * 3;
    var total_width = sep_cols;
    var min_total = sep_cols;
    for (col_widths, 0..) |w, col| {
        total_width += w;
        min_widths[col] = @min(w, 6);
        min_total += min_widths[col];
    }

    if (total_width <= viewport_width) return true;
    if (viewport_width < min_total) return false;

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
    return total_width <= viewport_width;
}

fn appendTableRow(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    row_cells: []const []const u8,
    wrapped_cols: [][][]u8,
    col_widths: []const usize,
    alignments: []const TableAlign,
    kind: @FieldType(ShapedRow, "kind"),
    quote_depth: usize,
) error{OutOfMemory}!void {
    const num_cols = col_widths.len;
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
            try appendAlignedCell(allocator, &buf, cell_line, col_widths[col], alignments[col]);
        }

        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(.{
            .text = try buf.toOwnedSlice(allocator),
            .kind = kind,
            .quote_depth = quote_depth,
        });
    }
}

fn appendAlignedCell(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    cell_line: []const u8,
    width: usize,
    alignment: TableAlign,
) error{OutOfMemory}!void {
    const cell_cols = renderedProseWidth(cell_line);
    const pad = if (width > cell_cols) width - cell_cols else 0;
    switch (alignment) {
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

fn appendTableHeaderDivider(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    col_widths: []const usize,
    quote_depth: usize,
) error{OutOfMemory}!void {
    var divider: std.ArrayList(u8) = .empty;
    errdefer divider.deinit(allocator);
    for (col_widths, 0..) |w, col| {
        if (col > 0) try divider.appendSlice(allocator, "─┼─");
        for (0..w) |_| try divider.appendSlice(allocator, "─");
    }
    try out.ensureUnusedCapacity(allocator, 1);
    out.appendAssumeCapacity(.{
        .text = try divider.toOwnedSlice(allocator),
        .kind = .rule,
        .quote_depth = quote_depth,
    });
}

test "splitTableCells skips pipes inside matched code spans while preserving escape parity and unmatched backticks" {
    const allocator = std.testing.allocator;

    const code_pipe = try splitTableCells(allocator, "| `a|b` | LAST |");
    defer allocator.free(code_pipe);
    try std.testing.expectEqual(@as(usize, 2), code_pipe.len);
    try std.testing.expectEqualStrings("`a|b`", code_pipe[0]);
    try std.testing.expectEqualStrings("LAST", code_pipe[1]);

    const multi_tick = try splitTableCells(allocator, "| ``a|b`c`` | LAST |");
    defer allocator.free(multi_tick);
    try std.testing.expectEqual(@as(usize, 2), multi_tick.len);
    try std.testing.expectEqualStrings("``a|b`c``", multi_tick[0]);
    try std.testing.expectEqualStrings("LAST", multi_tick[1]);

    const unmatched = try splitTableCells(allocator, "| ``a|b` | LAST |");
    defer allocator.free(unmatched);
    try std.testing.expectEqual(@as(usize, 3), unmatched.len);
    try std.testing.expectEqualStrings("``a", unmatched[0]);
    try std.testing.expectEqualStrings("b`", unmatched[1]);
    try std.testing.expectEqualStrings("LAST", unmatched[2]);

    const escaped_pipe = try splitTableCells(allocator, "| a\\|b | LAST |");
    defer allocator.free(escaped_pipe);
    try std.testing.expectEqual(@as(usize, 2), escaped_pipe.len);
    try std.testing.expectEqualStrings("a\\|b", escaped_pipe[0]);
    try std.testing.expectEqualStrings("LAST", escaped_pipe[1]);

    const escaped_slash_pipe = try splitTableCells(allocator, "| a\\\\|b | LAST |");
    defer allocator.free(escaped_slash_pipe);
    try std.testing.expectEqual(@as(usize, 3), escaped_slash_pipe.len);
    try std.testing.expectEqualStrings("a\\\\", escaped_slash_pipe[0]);
    try std.testing.expectEqualStrings("b", escaped_slash_pipe[1]);
    try std.testing.expectEqualStrings("LAST", escaped_slash_pipe[2]);

    const escaped_bt = try splitTableCells(allocator, "| \\`a|b` | LAST |");
    defer allocator.free(escaped_bt);
    try std.testing.expectEqual(@as(usize, 3), escaped_bt.len);

    const slash_before_bt = try splitTableCells(allocator, "| \\\\`a|b` | LAST |");
    defer allocator.free(slash_before_bt);
    try std.testing.expectEqual(@as(usize, 2), slash_before_bt.len);
    try std.testing.expectEqualStrings("LAST", slash_before_bt[1]);
}
