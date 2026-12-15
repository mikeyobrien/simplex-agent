const std = @import("std");
const highlight = @import("highlight.zig");
const table = @import("table.zig");

pub const palette = highlight.palette;
pub const displayWidth = highlight.displayWidth;
pub const RowScan = highlight.RowScan;
pub const scanDisplayRow = highlight.scanDisplayRow;
pub const Grapheme = highlight.Grapheme;
pub const nextGrapheme = highlight.nextGrapheme;
pub const graphemeExtenderTailLen = highlight.graphemeExtenderTailLen;
pub const escapeSequenceLen = highlight.escapeSequenceLen;
pub const Osc8Kind = highlight.Osc8Kind;
pub const extractOsc8Uri = highlight.extractOsc8Uri;
pub const classifyOsc8 = highlight.classifyOsc8;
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
    plain,
    clauses,
    codeshape,
    calm,

    pub fn parse(text: []const u8) ?LayoutMode {
        if (std.ascii.eqlIgnoreCase(text, "plain") or
            std.ascii.eqlIgnoreCase(text, "ordinary"))
        {
            return .plain;
        }
        if (std.ascii.eqlIgnoreCase(text, "clauses") or
            std.ascii.eqlIgnoreCase(text, "clause_breaks") or
            std.ascii.eqlIgnoreCase(text, "clause-breaks"))
        {
            return .clauses;
        }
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

    pub fn name(self: LayoutMode) []const u8 {
        return @tagName(self);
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
    prose_measure: ?usize = null,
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
    const inner_viewport = @max(1, safe_viewport -| prefix_cols);
    const prose_viewport = @max(1, @min(safe_viewport, options.prose_measure orelse safe_viewport));
    const prose_width = @max(1, prose_viewport -| prefix_cols);
    const target_width = @min(default_target_width, prose_width);

    var shaped_rows: std.ArrayList(ShapedRow) = .empty;
    defer {
        for (shaped_rows.items) |*row| allocator.free(row.text);
        shaped_rows.deinit(allocator);
    }

    var raw_lines: std.ArrayList([]const u8) = .empty;
    defer raw_lines.deinit(allocator);

    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |raw| {
        try raw_lines.append(allocator, std.mem.trimEnd(u8, raw, "\r"));
    }

    try shapeLines(allocator, &shaped_rows, raw_lines.items, inner_viewport, prose_width, target_width, options.layout, 0);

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
    for (shaped_rows.items) |*row| {
        const body = if (options.color)
            try highlight.highlightRowWithOptions(allocator, row, highlight_opts)
        else
            try formatPlainRow(allocator, row);
        defer allocator.free(body);

        try appendViewportFittedRows(
            allocator,
            &rendered,
            body,
            options.first_prefix,
            options.rest_prefix,
            prefix_cols,
            switch (row.kind) {
                .prose, .heading, .list, .parenthetical => prose_viewport,
                else => safe_viewport,
            },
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
    prefix_cols: usize,
    safe_viewport: usize,
) error{OutOfMemory}!void {
    const prefix = if (out.items.len == 0) first_prefix else rest_prefix;
    if (safe_viewport <= prefix_cols) {
        const clipped = prefix[0..nextColumnEnd(prefix, safe_viewport)];
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try allocator.dupe(u8, clipped));
        return;
    }

    const inner_viewport = safe_viewport - prefix_cols;
    if (displayWidth(body) <= inner_viewport) {
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try std.mem.concat(allocator, u8, &.{ prefix, body }));
        return;
    }

    if (first_prefix.len == 0 and rest_prefix.len == 0) {
        try appendAnsiWrapped(allocator, out, body, inner_viewport);
        return;
    }

    var chunks: std.ArrayList([]u8) = .empty;
    defer {
        for (chunks.items) |chunk| allocator.free(chunk);
        chunks.deinit(allocator);
    }
    try appendAnsiWrapped(allocator, &chunks, body, inner_viewport);
    for (chunks.items) |chunk| {
        const chunk_prefix = if (out.items.len == 0) first_prefix else rest_prefix;
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try std.mem.concat(allocator, u8, &.{ chunk_prefix, chunk }));
    }
}

test "viewport row formatting releases every allocation when rendering runs out of memory" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var rows: std.ArrayList([]u8) = .empty;
            defer {
                for (rows.items) |row| allocator.free(row);
                rows.deinit(allocator);
            }
            try appendViewportFittedRows(allocator, &rows, "clipped", "> ", "  ", 2, 1);
            try appendViewportFittedRows(allocator, &rows, "fits", "> ", "  ", 2, 12);
            try appendViewportFittedRows(allocator, &rows, "wraps repeatedly", "> ", "  ", 2, 5);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

pub fn hasUnclosedHyperlink(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, "\x1b]8;") == null) return false;
    var in_hyperlink = false;
    var index: usize = 0;
    while (index < line.len) {
        const esc_len = escapeSequenceLen(line, index);
        if (esc_len > 0) {
            switch (classifyOsc8(line[index .. index + esc_len])) {
                .open => in_hyperlink = true,
                .close => in_hyperlink = false,
                .none => {},
            }
            index += esc_len;
            continue;
        }
        index += 1;
    }
    return in_hyperlink;
}

fn appendAnsiWrapped(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    line: []const u8,
    max_cols: usize,
) error{OutOfMemory}!void {
    const limit = @max(max_cols, 1);
    if (line.len == 0 or displayWidth(line) <= limit) {
        try out.ensureUnusedCapacity(allocator, 1);
        if (hasUnclosedHyperlink(line)) {
            out.appendAssumeCapacity(try std.mem.concat(allocator, u8, &.{ line, "\x1b]8;;\x1b\\" }));
        } else {
            out.appendAssumeCapacity(try allocator.dupe(u8, line));
        }
        return;
    }

    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);
    var active_ansi: std.ArrayList(u8) = .empty;
    defer active_ansi.deinit(allocator);

    var index: usize = 0;
    var used_cols: usize = 0;
    var active_hyperlink: ?[]const u8 = null;

    while (index < line.len) {
        const esc_len = escapeSequenceLen(line, index);
        if (esc_len > 0) {
            const seq = line[index .. index + esc_len];
            try current.appendSlice(allocator, seq);
            switch (classifyOsc8(seq)) {
                .open => active_hyperlink = seq,
                .close => active_hyperlink = null,
                .none => {
                    if (std.mem.eql(u8, seq, "\x1b[0m")) {
                        active_ansi.clearRetainingCapacity();
                    } else if (std.mem.startsWith(u8, seq, "\x1b[")) {
                        try active_ansi.appendSlice(allocator, seq);
                    }
                },
            }
            index += esc_len;
            continue;
        }

        const g = nextGrapheme(line, index);
        const next = @min(index + g.len, line.len);
        const glyph = line[index..next];
        const w = g.width;

        if (used_cols > 0 and used_cols + w > limit) {
            if (active_hyperlink != null) {
                try current.appendSlice(allocator, "\x1b]8;;\x1b\\");
            }
            if (active_ansi.items.len > 0) {
                try current.appendSlice(allocator, "\x1b[0m");
            }
            try out.ensureUnusedCapacity(allocator, 1);
            out.appendAssumeCapacity(try current.toOwnedSlice(allocator));
            if (active_hyperlink) |hyperlink| {
                try current.appendSlice(allocator, hyperlink);
            }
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
        if (active_hyperlink != null) {
            try current.appendSlice(allocator, "\x1b]8;;\x1b\\");
        }
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try current.toOwnedSlice(allocator));
    }
}

fn formatPlainRow(allocator: std.mem.Allocator, row: *const ShapedRow) error{OutOfMemory}![]u8 {
    if (row.kind == .table_header or row.kind == .table_row) {
        const highlighted = try highlight.highlightRowWithOptions(allocator, row, .{});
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

const ListContext = struct {
    source_content_indent: usize,
    rendered_indent_cols: usize,
};

fn leadingIndentCols(line: []const u8) usize {
    var cols: usize = 0;
    for (line) |ch| {
        if (ch == ' ') {
            cols += 1;
        } else if (ch == '\t') {
            cols += 4 - (cols % 4);
        } else {
            break;
        }
    }
    return cols;
}

fn stripLeadingIndentCols(line: []const u8, max_cols: usize) []const u8 {
    var idx: usize = 0;
    var cols: usize = 0;
    while (idx < line.len and cols < max_cols) : (idx += 1) {
        if (line[idx] == ' ') {
            cols += 1;
        } else if (line[idx] == '\t') {
            cols += 4 - (cols % 4);
        } else {
            break;
        }
    }
    return line[idx..];
}

fn pruneListStack(stack: *std.ArrayList(ListContext), indent_cols: usize) void {
    while (stack.items.len > 0 and stack.items[stack.items.len - 1].source_content_indent > indent_cols) {
        _ = stack.pop();
    }
}

fn listItemRenderedIndentCols(parsed: ListItem, target_width: usize) usize {
    const base_indent_cols = @min(2 + parsed.nest_level * 2, if (target_width > 6) target_width - 6 else 0);
    return base_indent_cols + parsed.marker.len + 1;
}

fn appendIndentedListContinuation(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    lines: []const []const u8,
    index: *usize,
    ctx: ListContext,
    viewport_width: usize,
    prose_width: usize,
    target_width: usize,
    layout: LayoutMode,
    quote_depth: usize,
) error{OutOfMemory}!void {
    var sub_lines: std.ArrayList([]const u8) = .empty;
    defer sub_lines.deinit(allocator);

    const first_stripped = stripLeadingIndentCols(lines[index.*], ctx.source_content_indent);
    const first_trimmed = std.mem.trim(u8, first_stripped, " \t");
    if (parseFenceHeader(first_trimmed)) |fence| {
        try sub_lines.append(allocator, first_stripped);
        index.* += 1;
        while (index.* < lines.len) {
            const raw = lines[index.*];
            const stripped = stripLeadingIndentCols(raw, ctx.source_content_indent);
            try sub_lines.append(allocator, stripped);
            index.* += 1;
            if (isClosingFence(std.mem.trim(u8, stripped, " \t"), fence)) break;
        }
    } else {
        while (index.* < lines.len) {
            const raw = lines[index.*];
            const raw_trimmed = std.mem.trim(u8, raw, " \t");
            if (raw_trimmed.len == 0) break;
            if (leadingIndentCols(raw) < ctx.source_content_indent) break;
            if (!isHorizontalRule(raw_trimmed) and parseListItem(raw) != null) break;
            try sub_lines.append(allocator, stripLeadingIndentCols(raw, ctx.source_content_indent));
            index.* += 1;
        }
    }

    const inner_viewport = if (viewport_width > ctx.rendered_indent_cols) viewport_width - ctx.rendered_indent_cols else 1;
    const inner_prose_width = if (prose_width > ctx.rendered_indent_cols) prose_width - ctx.rendered_indent_cols else 1;
    const inner_target = @min(if (target_width > ctx.rendered_indent_cols) target_width - ctx.rendered_indent_cols else 1, inner_prose_width);

    var inner_rows: std.ArrayList(ShapedRow) = .empty;
    defer {
        for (inner_rows.items) |*row| allocator.free(row.text);
        inner_rows.deinit(allocator);
    }
    try shapeLines(allocator, &inner_rows, sub_lines.items, inner_viewport, inner_prose_width, inner_target, layout, 0);

    const indent_spaces = try allocator.alloc(u8, ctx.rendered_indent_cols);
    defer allocator.free(indent_spaces);
    @memset(indent_spaces, ' ');

    try out.ensureUnusedCapacity(allocator, inner_rows.items.len);
    for (inner_rows.items) |*inner| {
        if (inner.text.len == 0) {
            out.appendAssumeCapacity(.{
                .text = try allocator.dupe(u8, ""),
                .kind = .blank,
                .quote_depth = quote_depth,
            });
        } else {
            out.appendAssumeCapacity(.{
                .text = try std.mem.concat(allocator, u8, &.{ indent_spaces, inner.text }),
                .kind = inner.kind,
                .sentence_start = inner.sentence_start,
                .quote_depth = quote_depth,
            });
        }
    }
}

fn shapeLines(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    lines: []const []const u8,
    viewport_width: usize,
    prose_width: usize,
    target_width: usize,
    layout: LayoutMode,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const start_len = out.items.len;
    var index: usize = 0;
    var list_stack: std.ArrayList(ListContext) = .empty;
    defer list_stack.deinit(allocator);

    while (index < lines.len) {
        const line = lines[index];
        const trimmed = std.mem.trim(u8, line, " \t");

        if (trimmed.len == 0) {
            index += 1;
            continue;
        }

        const line_indent = leadingIndentCols(line);
        const is_list_item = !isHorizontalRule(trimmed) and parseListItem(line) != null;
        pruneListStack(&list_stack, line_indent);

        if (!is_list_item and list_stack.items.len > 0) {
            const ctx = list_stack.items[list_stack.items.len - 1];
            try appendBlankSeparator(allocator, out, start_len, quote_depth);
            try appendIndentedListContinuation(
                allocator,
                out,
                lines,
                &index,
                ctx,
                viewport_width,
                prose_width,
                target_width,
                layout,
                quote_depth,
            );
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

        if (table.isTableLine(trimmed)) {
            try appendBlankSeparator(allocator, out, start_len, quote_depth);
            const table_start = index;
            while (index < lines.len) {
                const raw_trimmed = std.mem.trim(u8, lines[index], " \t");
                if (!table.isTableLine(raw_trimmed)) break;
                index += 1;
            }
            if (!try table.appendFormattedTable(allocator, out, lines[table_start..index], viewport_width, quote_depth)) {
                for (lines[table_start..index]) |raw_line| {
                    const fallback_trimmed = std.mem.trim(u8, raw_line, " \t");
                    try appendShapedLiteral(allocator, out, fallback_trimmed, viewport_width, .literal, quote_depth);
                }
            }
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
            const inner_prose_width = if (viewport_width > 2) @max(1, prose_width -| 2) else prose_width;
            const inner_target = @min(target_width, inner_prose_width);
            try shapeLines(
                allocator,
                out,
                quote_lines.items,
                inner_viewport,
                inner_prose_width,
                inner_target,
                .plain,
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
            if (table.isTableLine(current_trimmed)) break;
            if (isHorizontalRule(current_trimmed)) break;
            if (parseBlockquoteLine(current) != null) break;

            const current_indent = leadingIndentCols(current);
            const current_list_item = parseListItem(current);
            if (current_list_item) |item| {
                pruneListStack(&list_stack, item.leading_spaces);
                try list_stack.append(allocator, .{
                    .source_content_indent = item.content_indent,
                    .rendered_indent_cols = listItemRenderedIndentCols(item, target_width),
                });
            } else {
                pruneListStack(&list_stack, current_indent);
            }

            var parsed_line = parseHardBreak(current, current_list_item != null);
            parsed_line.leading_cols = current_indent;
            try block_lines.append(allocator, parsed_line);
            index += 1;
        }

        try shapeBlock(allocator, out, start_len, block_lines.items, prose_width, target_width, layout, quote_depth);
    }
}

const BlockLine = struct {
    text: []const u8,
    hard_break: bool,
    leading_cols: usize = 0,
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
    try out.ensureUnusedCapacity(allocator, 1);
    const buf = try allocator.alloc(u8, cols * dash.len);
    for (0..cols) |i| {
        @memcpy(buf[i * dash.len .. (i + 1) * dash.len], dash);
    }
    out.appendAssumeCapacity(.{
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

    try out.ensureUnusedCapacity(allocator, 1);
    out.appendAssumeCapacity(.{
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
    try out.ensureUnusedCapacity(allocator, 1);
    const buf = try allocator.alloc(u8, cols * dash.len);
    for (0..cols) |i| {
        @memcpy(buf[i * dash.len .. (i + 1) * dash.len], dash);
    }
    out.appendAssumeCapacity(.{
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
    try out.ensureUnusedCapacity(allocator, 1);
    out.appendAssumeCapacity(.{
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
    last_list_content_indent: usize = 0,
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
                if (parseListItem(line.text)) |item| prev.last_list_content_indent = item.content_indent;
                continue;
            }
            if (kind == .prose and prev.kind == .list and line.leading_cols >= prev.last_list_content_indent) {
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
            if (parseListItem(line.text)) |item| group.last_list_content_indent = item.content_indent;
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
                var item_idx: usize = 0;
                while (item_idx < group.items.items.len) {
                    const head = group.items.items[item_idx];
                    var next_idx = item_idx + 1;
                    while (next_idx < group.items.items.len and parseListItem(group.items.items[next_idx].text) == null) : (next_idx += 1) {}
                    try shapeListItem(
                        allocator,
                        out,
                        head,
                        group.items.items[item_idx + 1 .. next_idx],
                        viewport_width,
                        target_width,
                        layout,
                        quote_depth,
                    );
                    item_idx = next_idx;
                }
            },
            .prose => {
                try shapeProseParagraph(allocator, out, group.text.items, viewport_width, target_width, layout, quote_depth);
            },
        }
    }
}

fn shouldJoinProse(prev_line: []const u8, layout: LayoutMode) bool {
    if (layout == .plain) return true;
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
    leading_spaces: usize,
    content_indent: usize,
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
        if (body.len > 0) {
            const spaces_after = @intFromPtr(body.ptr) - @intFromPtr(trimmed.ptr) - 1;
            const content_indent = leading_spaces + 1 + (if (spaces_after <= 4) spaces_after else 1);
            return .{
                .leading_spaces = leading_spaces,
                .content_indent = content_indent,
                .nest_level = nest_level,
                .marker = trimmed[0..1],
                .body = body,
            };
        }
    }

    var digits: usize = 0;
    while (digits < trimmed.len and digits < 3 and std.ascii.isDigit(trimmed[digits])) : (digits += 1) {}
    if (digits >= 1 and digits + 2 < trimmed.len and (trimmed[digits] == '.' or trimmed[digits] == ')') and trimmed[digits + 1] == ' ') {
        const body = std.mem.trimStart(u8, trimmed[digits + 2 ..], " \t");
        if (body.len > 0) {
            const marker_len = digits + 1;
            const spaces_after = @intFromPtr(body.ptr) - @intFromPtr(trimmed.ptr) - marker_len;
            const content_indent = leading_spaces + marker_len + (if (spaces_after <= 4) spaces_after else 1);
            return .{
                .leading_spaces = leading_spaces,
                .content_indent = content_indent,
                .nest_level = nest_level,
                .marker = trimmed[0..marker_len],
                .body = body,
            };
        }
    }

    return null;
}

fn isJoinableProseLine(prev_line: []const u8) bool {
    if (displayWidth(prev_line) < 40) return false;
    const last = prev_line[prev_line.len - 1];
    return std.mem.indexOfScalar(u8, ".!?:;)]\"", last) == null;
}

fn shapeListItem(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    raw_item: BlockLine,
    continuations: []const BlockLine,
    viewport_width: usize,
    target_width: usize,
    layout: LayoutMode,
    quote_depth: usize,
) error{OutOfMemory}!void {
    const parsed = parseListItem(raw_item.text) orelse {
        try appendWrappedLine(allocator, out, raw_item.text, 0, viewport_width, target_width, .prose, true, quote_depth);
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
        for (inner_rows.items) |*row| allocator.free(row.text);
        inner_rows.deinit(allocator);
    }

    var current_para: std.ArrayList(u8) = .empty;
    defer current_para.deinit(allocator);
    try current_para.appendSlice(allocator, parsed.body);
    var prev_hard_break = raw_item.hard_break;

    for (continuations) |cont| {
        if (prev_hard_break) {
            try shapeProseParagraph(allocator, &inner_rows, current_para.items, body_viewport, body_width, layout, 0);
            current_para.clearRetainingCapacity();
            try current_para.appendSlice(allocator, cont.text);
        } else {
            try current_para.append(allocator, ' ');
            try current_para.appendSlice(allocator, cont.text);
        }
        prev_hard_break = cont.hard_break;
    }
    try shapeProseParagraph(allocator, &inner_rows, current_para.items, body_viewport, body_width, layout, 0);

    try out.ensureUnusedCapacity(allocator, inner_rows.items.len);
    for (inner_rows.items, 0..) |*inner, line_index| {
        const prefix = if (line_index == 0) marker_prefix else continuation_indent;
        out.appendAssumeCapacity(.{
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
    if (layout == .plain) {
        try appendWrappedLine(allocator, out, paragraph, 0, viewport_width, target_width, .prose, true, quote_depth);
        return;
    }

    const sentences = try splitSentences(allocator, paragraph);
    defer freeRows(allocator, sentences);

    for (sentences) |sentence| {
        if (displayWidth(sentence) <= target_width) {
            try out.ensureUnusedCapacity(allocator, 1);
            out.appendAssumeCapacity(.{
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

            for (segments) |*segment| {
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
            try result.ensureUnusedCapacity(allocator, 1);
            result.appendAssumeCapacity(try current.toOwnedSlice(allocator));
        }
    }

    if (current.items.len > 0) {
        try result.ensureUnusedCapacity(allocator, 1);
        result.appendAssumeCapacity(try current.toOwnedSlice(allocator));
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
    for (pairs.items) |*pair| {
        if (outer.items.len == 0 or pair.start >= outer.items[outer.items.len - 1].end) {
            try outer.append(allocator, pair.*);
        }
    }

    var result: std.ArrayList(SentenceChunk) = .empty;
    errdefer {
        for (result.items) |item| allocator.free(item.text);
        result.deinit(allocator);
    }

    var last: usize = 0;
    for (outer.items) |*pair| {
        const inner_cols = displayWidth(sentence[pair.start + 1 .. pair.end - 1]);
        if (inner_cols < min_parenthetical_inner_cols) continue;

        const before = std.mem.trim(u8, sentence[last..pair.start], " \t");
        if (before.len > 0) {
            try result.ensureUnusedCapacity(allocator, 1);
            result.appendAssumeCapacity(.{ .text = try allocator.dupe(u8, before), .is_parenthetical = false });
        }
        var chunk_end = pair.end;
        while (chunk_end < sentence.len and isTrailingPunctuationByte(sentence[chunk_end])) : (chunk_end += 1) {}
        try result.ensureUnusedCapacity(allocator, 1);
        result.appendAssumeCapacity(.{ .text = try allocator.dupe(u8, sentence[pair.start..chunk_end]), .is_parenthetical = true });
        last = chunk_end;
    }

    const tail = std.mem.trim(u8, sentence[last..], " \t");
    if (tail.len > 0) {
        if (result.items.len > 0 and isOnlyPunctuation(tail)) {
            const prev = &result.items[result.items.len - 1];
            const merged = try std.mem.concat(allocator, u8, &.{ prev.text, tail });
            allocator.free(prev.text);
            prev.text = merged;
        } else {
            try result.ensureUnusedCapacity(allocator, 1);
            result.appendAssumeCapacity(.{ .text = try allocator.dupe(u8, tail), .is_parenthetical = false });
        }
    }

    return result.toOwnedSlice(allocator);
}

fn spanLessThan(_: void, a: Span, b: Span) bool {
    return a.start < b.start;
}

fn isTrailingPunctuationByte(byte: u8) bool {
    return std.mem.indexOfScalar(u8, ".,;:!?", byte) != null;
}

fn isOnlyPunctuation(text: []const u8) bool {
    for (text) |byte| {
        if (!isTrailingPunctuationByte(byte)) return false;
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
        for (segments.items) |*seg| allocator.free(seg.text);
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
            if (clauseDepthAfterConnector(token.text, depth, current_cols, remaining_cols)) |next_depth| {
                try finishClause(allocator, &segments, &current, depth);
                depth = next_depth;
                current_cols = 0;
            }
        }

        const trailing_dash = current.items.len > 0 and isStandaloneDash(token.text);
        if (current.items.len > 0) try current.append(allocator, ' ');
        try current.appendSlice(allocator, if (trailing_dash) "—" else token.text);
        const token_cols = displayWidth(token.text) + 1;
        current_cols += token_cols;
        consumed_cols += token_cols;

        const after_cols = total_cols -| consumed_cols;
        const break_after_punctuation = !token.is_atomic and endsWithClausePunctuation(token.text) and
            current_cols >= min_punct_prefix_cols and after_cols >= min_punct_remaining_cols;
        if (trailing_dash or break_after_punctuation) {
            try finishClause(allocator, &segments, &current, depth);
            depth = @max(depth, 1);
            current_cols = 0;
        }
    }

    if (current.items.len > 0) {
        try finishClause(allocator, &segments, &current, depth);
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

fn finishClause(
    allocator: std.mem.Allocator,
    segments: *std.ArrayList(ClauseSegment),
    current: *std.ArrayList(u8),
    depth: usize,
) error{OutOfMemory}!void {
    try segments.ensureUnusedCapacity(allocator, 1);
    segments.appendAssumeCapacity(.{
        .text = try current.toOwnedSlice(allocator),
        .depth = depth,
    });
}

fn clauseDepthAfterConnector(word: []const u8, depth: usize, prefix_cols: usize, remaining_cols: usize) ?usize {
    if (remaining_cols < min_remaining_cols) return null;
    const trigger = clauseTrigger(word) orelse return null;
    const min_prefix = if (trigger == .coord) min_coord_prefix_cols else min_subord_prefix_cols;
    if (prefix_cols < min_prefix) return null;
    return if (trigger == .subord) @min(depth + 1, max_subordinate_depth) else 1;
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
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(.{
            .text = try prependSpaces(allocator, indent_cols, segment),
            .kind = kind,
            .sentence_start = is_sentence_start,
            .quote_depth = quote_depth,
        });
        return;
    }

    if (containsUnbreakableToken(segment)) {
        if (indent_cols + seg_width <= safe_viewport) {
            try out.ensureUnusedCapacity(allocator, 1);
            out.appendAssumeCapacity(.{
                .text = try prependSpaces(allocator, indent_cols, segment),
                .kind = kind,
                .sentence_start = is_sentence_start,
                .quote_depth = quote_depth,
            });
            return;
        }
        if (seg_width <= safe_viewport) {
            const fitted_indent = @min(indent_cols, safe_viewport - seg_width);
            try out.ensureUnusedCapacity(allocator, 1);
            out.appendAssumeCapacity(.{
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
    if (seg_width <= viewport_width or hasMarkdownLinkOrImage(segment)) {
        const fitted_indent = @min(indent_cols, viewport_width -| seg_width);
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(.{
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
        var chunk_len = nextColumnEnd(remaining, max_body_width);
        var next_start = chunk_len;
        if (chunk_len < remaining.len) {
            if (remaining[chunk_len] == ' ') {
                while (next_start < remaining.len and remaining[next_start] == ' ') : (next_start += 1) {}
            } else if (std.mem.lastIndexOfScalar(u8, remaining[0..chunk_len], ' ')) |space_idx| {
                if (space_idx > 0) {
                    chunk_len = space_idx;
                    next_start = space_idx + 1;
                    while (next_start < remaining.len and remaining[next_start] == ' ') : (next_start += 1) {}
                }
            }
        }
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(.{
            .text = try prependSpaces(allocator, indent_cols, remaining[0..chunk_len]),
            .kind = kind,
            .sentence_start = is_sentence_start and first,
            .quote_depth = quote_depth,
        });
        remaining = remaining[next_start..];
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

    var line_start: usize = 0;
    for (tokens, 0..) |token, index| {
        const pending = tokens[line_start..index];
        const limit = if (lines.items.len == 0) first_width else rest_width;
        if (pending.len > 0 and joinedWidth(pending) + 1 + renderedProseWidth(token.text) > limit) {
            const cut = findSoftCutIndex(pending);
            try lines.ensureUnusedCapacity(allocator, 1);
            lines.appendAssumeCapacity(try joinTokens(allocator, pending[0..cut]));
            line_start += cut;
        }
    }

    if (line_start < tokens.len) {
        try lines.ensureUnusedCapacity(allocator, 1);
        lines.appendAssumeCapacity(try joinTokens(allocator, tokens[line_start..]));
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
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(.{
            .text = try allocator.dupe(u8, ""),
            .kind = kind,
            .quote_depth = quote_depth,
        });
        return;
    }

    var remaining = line;
    while (remaining.len > 0) {
        const chunk_len = nextColumnEnd(remaining, width);
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(.{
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
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try allocator.dupe(u8, ""));
        return;
    }
    if (displayWidth(line) <= width) {
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try allocator.dupe(u8, line));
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
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try allocator.dupe(u8, text));
        return;
    }
    try out.ensureUnusedCapacity(allocator, 1);
    const row = try allocator.alloc(u8, indent + text.len);
    @memset(row[0..indent], ' ');
    @memcpy(row[indent..], text);
    out.appendAssumeCapacity(row);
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

test "supports plain, clauses, and codeshape layout modes at the same width" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(LayoutMode.plain, LayoutMode.parse("plain").?);
    try std.testing.expectEqual(LayoutMode.plain, LayoutMode.parse("ordinary").?);
    try std.testing.expectEqual(LayoutMode.clauses, LayoutMode.parse("clauses").?);
    try std.testing.expectEqual(LayoutMode.clauses, LayoutMode.parse("clause_breaks").?);
    try std.testing.expectEqual(LayoutMode.clauses, LayoutMode.parse("clause-breaks").?);

    const input = "The agent records the command before it starts the shell because replay needs the original decision.";

    const plain_rows = try formatProseStyled(allocator, input, 80, .{ .layout = .plain });
    defer freeRows(allocator, plain_rows);
    try std.testing.expectEqual(@as(usize, 2), plain_rows.len);
    try std.testing.expect(!std.mem.startsWith(u8, plain_rows[1], "  "));

    const breaks_only = try formatProseStyled(allocator, input, 80, .{ .layout = .clauses });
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

    for ([_]LayoutMode{ .codeshape, .clauses, .plain }) |layout| {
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

test "wrapping styled prose closes and reopens active OSC 8 hyperlinks without leaking stale URLs to later lines" {
    const allocator = std.testing.allocator;
    const url = "https://example.com/docs/osc8-wrap";
    const open_seq = "\x1b]8;;" ++ url ++ "\x1b\\";
    const close_seq = "\x1b]8;;\x1b\\";

    const highlighted = try highlightProse(
        allocator,
        "See [a very long clickable hyperlink label](" ++ url ++ ") followed by plain trailing words that keep wrapping onto later lines.",
        false,
    );
    defer allocator.free(highlighted);

    var rows: std.ArrayList([]u8) = .empty;
    defer {
        for (rows.items) |row| allocator.free(row);
        rows.deinit(allocator);
    }
    try appendAnsiWrapped(allocator, &rows, highlighted, 24);

    try std.testing.expect(rows.items.len >= 4);
    for (rows.items) |row| {
        try std.testing.expect(!hasUnclosedHyperlink(row));
        try std.testing.expect(displayWidth(row) <= 24);
    }

    try std.testing.expect(std.mem.indexOf(u8, rows.items[0], open_seq) != null);
    try std.testing.expect(std.mem.indexOf(u8, rows.items[0], close_seq) != null);
    try std.testing.expect(std.mem.startsWith(u8, rows.items[1], open_seq));
    try std.testing.expect(std.mem.indexOf(u8, rows.items[1], close_seq) != null);

    for (rows.items[2..]) |later_row| {
        try std.testing.expect(std.mem.indexOf(u8, later_row, "\x1b]8;") == null);
    }

    const sgr_reset_inside_link = open_seq ++ "\x1b[36mfirst half\x1b[0m second half still linked and long enough to wrap";
    var reset_rows: std.ArrayList([]u8) = .empty;
    defer {
        for (reset_rows.items) |row| allocator.free(row);
        reset_rows.deinit(allocator);
    }
    try appendAnsiWrapped(allocator, &reset_rows, sgr_reset_inside_link, 20);
    try std.testing.expect(reset_rows.items.len >= 2);
    for (reset_rows.items) |row| {
        try std.testing.expect(!hasUnclosedHyperlink(row));
    }
    try std.testing.expect(std.mem.startsWith(u8, reset_rows.items[1], open_seq));
    try std.testing.expect(std.mem.endsWith(u8, reset_rows.items[reset_rows.items.len - 1], close_seq));
}

test "keeps trailing punctuation attached to parentheticals and wraps long backticked spans on word boundaries" {
    const allocator = std.testing.allocator;
    const commit_line = "Committed as `eef1f1f` (`Use status dots on nested tools, show Done on pinned overflow, and add Omarchy preview workflow`):";
    const rows = try formatProseStyled(allocator, commit_line, 67, .{ .color = false, .layout = .codeshape });
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("Committed as `eef1f1f`", rows[0]);
    try std.testing.expectEqualStrings("  (`Use status dots on nested tools, show Done on pinned", rows[1]);
    try std.testing.expectEqualStrings("  overflow, and add Omarchy preview workflow`):", rows[2]);

    const narrow = try formatProseStyled(allocator, commit_line, 48, .{ .color = false, .layout = .codeshape });
    defer freeRows(allocator, narrow);
    for (narrow) |row| {
        const trimmed = std.mem.trim(u8, row, " ");
        try std.testing.expect(!std.mem.eql(u8, trimmed, ":"));
        try std.testing.expect(displayWidth(row) <= 48);
    }
    try std.testing.expect(std.mem.endsWith(u8, narrow[narrow.len - 1], "workflow`):"));

    const comma_after_paren = "Updated the parser (handling trailing punctuation cleanly), and added regression coverage for narrow widths.";
    const comma_rows = try formatProseStyled(allocator, comma_after_paren, 60, .{ .color = false, .layout = .codeshape });
    defer freeRows(allocator, comma_rows);
    for (comma_rows) |row| {
        const trimmed = std.mem.trimStart(u8, row, " ");
        try std.testing.expect(!std.mem.startsWith(u8, trimmed, ","));
    }

    try std.testing.expect(!isJoinableProseLine("This line ends with a period and is plenty long enough."));
    try std.testing.expect(!isJoinableProseLine("This line ends with a colon and is plenty long enough:"));
    try std.testing.expect(isJoinableProseLine("This line wraps naturally mid sentence without ending"));
}

test "table cells with pipes inside inline code keep exact column count and align following cells" {
    const allocator = std.testing.allocator;
    const input =
        \\| A | B |
        \\| --- | --- |
        \\| `a|b` | LAST |
    ;

    const rows = try formatProseStyled(allocator, input, 60, .{ .color = true });
    defer freeRows(allocator, rows);
    try std.testing.expectEqual(@as(usize, 3), rows.len);

    const header_plain = try stripAnsi(allocator, rows[0]);
    defer allocator.free(header_plain);
    const divider_plain = try stripAnsi(allocator, rows[1]);
    defer allocator.free(divider_plain);
    const body_plain = try stripAnsi(allocator, rows[2]);
    defer allocator.free(body_plain);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, header_plain, " │ "));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, divider_plain, "─┼─"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body_plain, " │ "));

    const header_sep = std.mem.indexOf(u8, header_plain, " │ ").?;
    const body_sep = std.mem.indexOf(u8, body_plain, " │ ").?;
    try std.testing.expectEqual(displayWidth(header_plain[0..header_sep]), displayWidth(body_plain[0..body_sep]));

    const col0 = std.mem.trim(u8, body_plain[0..body_sep], " ");
    const col1 = std.mem.trim(u8, body_plain[body_sep + " │ ".len ..], " ");
    try std.testing.expectEqualStrings("a|b", col0);
    try std.testing.expectEqualStrings("LAST", col1);
}

test "narrow table wrapping preserves ZWJ emoji clusters, inline code spaces, and OSC 8 URLs on every wrapped row" {
    const allocator = std.testing.allocator;
    const url = "https://example.com/docs/guide";
    const open_osc8 = "\x1b]8;;" ++ url ++ "\x1b\\";
    const close_osc8 = "\x1b]8;;\x1b\\";
    const code_open = palette.inline_code_bg ++ palette.inline_code;
    const code_close = palette.default_fg ++ palette.default_bg;
    const emoji = "👩‍💻";

    const two_col_table =
        \\| Kind | Value |
        \\| --- | --- |
        \\| Emoji | 👩‍💻👩‍💻👩‍💻👩‍💻 |
        \\| Code | `a   b   c   d` |
        \\| Link | [Simplex documentation guide](https://example.com/docs/guide) |
    ;

    const three_col_table =
        \\| Kind | Value | Extra |
        \\| --- | --- | --- |
        \\| Emoji | 👩‍💻👩‍💻👩‍💻👩‍💻 | ok |
        \\| Code | `a   b   c   d` | ok |
        \\| Link | [Simplex documentation guide](https://example.com/docs/guide) | ok |
    ;

    const tables = [_][]const u8{ two_col_table, three_col_table };
    const widths = [_]usize{ 15, 16, 18, 22, 30 };

    for (tables) |table_md| {
        for (widths) |width| {
            const rows = try formatProseStyled(allocator, table_md, width, .{ .color = true });
            defer freeRows(allocator, rows);

            var emoji_count: usize = 0;
            var code_buf: std.ArrayList(u8) = .empty;
            defer code_buf.deinit(allocator);
            var link_rows_seen: usize = 0;
            var link_text_buf: std.ArrayList(u8) = .empty;
            defer link_text_buf.deinit(allocator);

            for (rows) |row| {
                const scan = scanDisplayRow(row);
                try std.testing.expect(scan.cols <= width);
                try std.testing.expect(!scan.unclosed_osc8);

                const plain = try stripAnsi(allocator, row);
                defer allocator.free(plain);

                const row_emojis = std.mem.count(u8, plain, emoji);
                emoji_count += row_emojis;
                try std.testing.expectEqual(row_emojis, std.mem.count(u8, plain, "👩"));
                try std.testing.expectEqual(row_emojis, std.mem.count(u8, plain, "💻"));
                try std.testing.expectEqual(row_emojis, std.mem.count(u8, plain, "\u{200D}"));

                var code_pos: usize = 0;
                while (std.mem.indexOfPos(u8, row, code_pos, code_open)) |start| {
                    const inner_start = start + code_open.len;
                    const inner_end = std.mem.indexOfPos(u8, row, inner_start, code_close) orelse return error.TestUnexpectedResult;
                    try code_buf.appendSlice(allocator, row[inner_start..inner_end]);
                    code_pos = inner_end + code_close.len;
                }

                if (std.mem.indexOf(u8, row, open_osc8) != null) {
                    link_rows_seen += 1;
                    try std.testing.expect(std.mem.indexOf(u8, row, close_osc8) != null);
                    var lpos: usize = 0;
                    while (std.mem.indexOfPos(u8, row, lpos, open_osc8)) |lstart| {
                        const body_start = lstart + open_osc8.len;
                        const body_end = std.mem.indexOfPos(u8, row, body_start, close_osc8) orelse return error.TestUnexpectedResult;
                        const label_plain = try stripAnsi(allocator, row[body_start..body_end]);
                        defer allocator.free(label_plain);
                        try link_text_buf.appendSlice(allocator, label_plain);
                        lpos = body_end + close_osc8.len;
                    }
                } else {
                    try std.testing.expect(std.mem.indexOf(u8, plain, "Simplex") == null);
                    try std.testing.expect(std.mem.indexOf(u8, plain, "documen") == null);
                    try std.testing.expect(std.mem.indexOf(u8, plain, "tation") == null);
                    try std.testing.expect(std.mem.indexOf(u8, plain, "guide") == null);
                }
            }

            try std.testing.expectEqual(@as(usize, 4), emoji_count);
            try std.testing.expectEqualStrings("a   b   c   d", code_buf.items);
            try std.testing.expect(link_rows_seen >= 2);
            try std.testing.expect(std.mem.indexOf(u8, link_text_buf.items, "Simplex") != null);
            try std.testing.expect(std.mem.indexOf(u8, link_text_buf.items, "documentation") != null);
            try std.testing.expect(std.mem.indexOf(u8, link_text_buf.items, "guide") != null);
        }
    }
}

test "bold wrapping across lines preserves literal emphasis delimiters inside inline code with zero stray markers" {
    const allocator = std.testing.allocator;
    const input = "**A `**` B**";

    for ([_]usize{ 8, 12, 40 }) |width| {
        const rows = try formatProseStyled(allocator, input, width, .{ .color = true });
        defer freeRows(allocator, rows);

        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(allocator);
        var saw_code_stars = false;
        for (rows, 0..) |row, idx| {
            if (std.mem.indexOf(u8, row, palette.inline_code_bg ++ palette.inline_code ++ "**") != null) {
                saw_code_stars = true;
            }
            const plain = try stripAnsi(allocator, row);
            defer allocator.free(plain);
            try std.testing.expect(std.mem.indexOfScalar(u8, plain, '`') == null);
            if (idx > 0) try joined.append(allocator, ' ');
            try joined.appendSlice(allocator, std.mem.trim(u8, plain, " "));
        }
        try std.testing.expect(saw_code_stars);
        try std.testing.expectEqualStrings("A ** B", joined.items);
    }
}

test "keeps loose-list continuation paragraphs indented under their list item across blank lines" {
    const allocator = std.testing.allocator;
    const loose = "- first\n\n  second";

    const plain_rows = try formatProse(allocator, loose, 80);
    defer freeRows(allocator, plain_rows);
    try std.testing.expectEqual(@as(usize, 3), plain_rows.len);
    try std.testing.expectEqualStrings("  - first", plain_rows[0]);
    try std.testing.expectEqualStrings("", plain_rows[1]);
    try std.testing.expectEqualStrings("    second", plain_rows[2]);

    const styled_rows = try formatProseStyled(allocator, loose, 80, .{ .color = true });
    defer freeRows(allocator, styled_rows);
    try std.testing.expectEqual(@as(usize, 3), styled_rows.len);
    const styled_second = try stripAnsi(allocator, styled_rows[2]);
    defer allocator.free(styled_second);
    try std.testing.expectEqualStrings("    second", styled_second);

    const with_after = "- first\n\n  second\n\nAfter list";
    const after_rows = try formatProse(allocator, with_after, 80);
    defer freeRows(allocator, after_rows);
    try std.testing.expectEqual(@as(usize, 5), after_rows.len);
    try std.testing.expectEqualStrings("  - first", after_rows[0]);
    try std.testing.expectEqualStrings("", after_rows[1]);
    try std.testing.expectEqualStrings("    second", after_rows[2]);
    try std.testing.expectEqualStrings("", after_rows[3]);
    try std.testing.expectEqualStrings("After list", after_rows[4]);

    const ordered = "1. first\n\n   second";
    const ordered_rows = try formatProse(allocator, ordered, 80);
    defer freeRows(allocator, ordered_rows);
    try std.testing.expectEqual(@as(usize, 3), ordered_rows.len);
    try std.testing.expectEqualStrings("  1. first", ordered_rows[0]);
    try std.testing.expectEqualStrings("", ordered_rows[1]);
    try std.testing.expectEqualStrings("     second", ordered_rows[2]);

    const nested =
        \\- outer
        \\  - inner
        \\
        \\    inner second
        \\
        \\  outer second
    ;
    const nested_rows = try formatProse(allocator, nested, 80);
    defer freeRows(allocator, nested_rows);
    try std.testing.expectEqual(@as(usize, 6), nested_rows.len);
    try std.testing.expectEqualStrings("  - outer", nested_rows[0]);
    try std.testing.expectEqualStrings("    - inner", nested_rows[1]);
    try std.testing.expectEqualStrings("", nested_rows[2]);
    try std.testing.expectEqualStrings("      inner second", nested_rows[3]);
    try std.testing.expectEqualStrings("", nested_rows[4]);
    try std.testing.expectEqualStrings("    outer second", nested_rows[5]);
}
