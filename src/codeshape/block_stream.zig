const std = @import("std");

const Fence = struct {
    char: u8,
    len: usize,
};

const BlockKind = enum {
    none,
    paragraph,
    list,
    table,
    blockquote,
};

pub fn completedPrefixLen(text: []const u8) usize {
    var fence: ?Fence = null;
    var fence_in_list = false;
    var active_block: BlockKind = .none;
    var list_min_indent: usize = 0;
    var pending_list_blank_end: ?usize = null;
    var committed_end: usize = 0;
    var cursor: usize = 0;

    while (std.mem.indexOfScalarPos(u8, text, cursor, '\n')) |nl_index| {
        const line_start = cursor;
        const line_end = nl_index + 1;
        cursor = line_end;

        const raw_line = std.mem.trimEnd(u8, text[line_start..nl_index], "\r");
        const trimmed = std.mem.trim(u8, raw_line, " \t");

        if (fence) |open_fence| {
            if (isClosingFence(trimmed, open_fence)) {
                fence = null;
                if (fence_in_list) {
                    fence_in_list = false;
                    active_block = .list;
                } else {
                    active_block = .none;
                    committed_end = line_end;
                }
            }
            continue;
        }

        if (trimmed.len == 0) {
            if (active_block == .list) {
                pending_list_blank_end = line_end;
            } else if (active_block != .none) {
                committed_end = line_end;
                active_block = .none;
            }
            continue;
        }

        const line_indent = leadingIndentCols(raw_line);
        const list_continuation = active_block == .list and line_indent >= list_min_indent;

        if (pending_list_blank_end) |blank_end| {
            if (list_continuation) {
                pending_list_blank_end = null;
            } else {
                committed_end = blank_end;
                pending_list_blank_end = null;
                active_block = .none;
                list_min_indent = 0;
            }
        }

        if (parseFenceHeader(trimmed)) |open_fence| {
            if (list_continuation) {
                fence = open_fence;
                fence_in_list = true;
                continue;
            }
            if (active_block != .none) {
                committed_end = line_start;
                active_block = .none;
                list_min_indent = 0;
            }
            fence = open_fence;
            fence_in_list = false;
            continue;
        }

        if (isHeadingLine(trimmed) or isHorizontalRule(trimmed)) {
            if (list_continuation) continue;
            committed_end = line_end;
            active_block = .none;
            list_min_indent = 0;
            continue;
        }

        if (isTableLine(trimmed)) {
            if (list_continuation) continue;
            if (active_block != .none and active_block != .table) {
                committed_end = line_start;
            }
            active_block = .table;
            list_min_indent = 0;
            continue;
        }

        if (isBlockquoteLine(raw_line)) {
            if (list_continuation) continue;
            if (active_block != .none and active_block != .blockquote) {
                committed_end = line_start;
            }
            active_block = .blockquote;
            list_min_indent = 0;
            continue;
        }

        if (listItemContentIndent(raw_line)) |content_indent| {
            if (list_continuation) continue;
            if (active_block != .none) {
                committed_end = line_start;
            }
            active_block = .list;
            list_min_indent = content_indent;
            continue;
        }

        if (active_block == .table or active_block == .blockquote) {
            committed_end = line_start;
            active_block = .paragraph;
            continue;
        }

        if (active_block == .none) {
            active_block = .paragraph;
        }
    }

    return committed_end;
}

fn parseFenceHeader(trimmed: []const u8) ?Fence {
    if (trimmed.len < 3) return null;
    const ch = trimmed[0];
    if (ch != '`' and ch != '~') return null;

    var count: usize = 0;
    while (count < trimmed.len and trimmed[count] == ch) : (count += 1) {}
    if (count < 3) return null;

    if (ch == '`' and std.mem.indexOfScalar(u8, trimmed[count..], '`') != null) {
        return null;
    }

    return .{ .char = ch, .len = count };
}

fn isClosingFence(trimmed: []const u8, fence: Fence) bool {
    if (trimmed.len < fence.len) return false;
    var count: usize = 0;
    while (count < trimmed.len and trimmed[count] == fence.char) : (count += 1) {}
    if (count < fence.len) return false;
    return std.mem.trim(u8, trimmed[count..], " \t").len == 0;
}

fn isHeadingLine(trimmed: []const u8) bool {
    var hashes: usize = 0;
    while (hashes < trimmed.len and hashes < 6 and trimmed[hashes] == '#') : (hashes += 1) {}
    if (hashes == 0 or hashes >= trimmed.len) return false;
    return trimmed[hashes] == ' ' or trimmed[hashes] == '\t';
}

fn isHorizontalRule(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    const marker = trimmed[0];
    if (marker != '-' and marker != '*' and marker != '_') return false;
    var count: usize = 0;
    for (trimmed) |ch| {
        if (ch == marker) {
            count += 1;
        } else if (ch != ' ' and ch != '\t') {
            return false;
        }
    }
    return count >= 3;
}

fn isTableLine(trimmed: []const u8) bool {
    return trimmed.len >= 3 and trimmed[0] == '|' and std.mem.indexOfScalarPos(u8, trimmed, 1, '|') != null;
}

fn isBlockquoteLine(line: []const u8) bool {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    return indent < line.len and line[indent] == '>';
}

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

fn listItemContentIndent(line: []const u8) ?usize {
    var idx: usize = 0;
    var indent: usize = 0;
    while (idx < line.len) : (idx += 1) {
        if (line[idx] == ' ') {
            indent += 1;
        } else if (line[idx] == '\t') {
            indent += 4 - (indent % 4);
        } else {
            break;
        }
    }
    const rest = line[idx..];
    if (rest.len < 2) return null;

    var marker_len: usize = 0;
    if ((rest[0] == '-' or rest[0] == '*' or rest[0] == '+') and rest[1] == ' ') {
        marker_len = 1;
    } else {
        var digits: usize = 0;
        while (digits < rest.len and std.ascii.isDigit(rest[digits])) : (digits += 1) {}
        if (digits == 0 or digits + 1 >= rest.len) return null;
        if ((rest[digits] != '.' and rest[digits] != ')') or rest[digits + 1] != ' ') return null;
        marker_len = digits + 1;
    }

    var spaces_after: usize = 0;
    while (marker_len + spaces_after < rest.len and rest[marker_len + spaces_after] == ' ') : (spaces_after += 1) {}
    if (spaces_after == 0) return null;
    return indent + marker_len + (if (spaces_after <= 4) spaces_after else 1);
}

test "holds incomplete paragraphs and emits only once a blank line completes the block" {
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen("The agent logs"));
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen("The agent logs\nbefore running"));
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen("The agent logs\nbefore running\n"));

    const two_paragraphs = "First paragraph.\n\nSecond paragraph still streaming";
    const prefix_len = completedPrefixLen(two_paragraphs);
    try std.testing.expectEqualStrings("First paragraph.\n\n", two_paragraphs[0..prefix_len]);
}

test "emits headings immediately on newline and holds fenced code blocks across internal blank lines" {
    const heading_partial = "## Plan";
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen(heading_partial));

    const heading_done = "## Plan\nStarting";
    try std.testing.expectEqualStrings("## Plan\n", heading_done[0..completedPrefixLen(heading_done)]);

    const open_code = "Intro line.\n```zig\nconst a = 1;\n\nconst b = 2;\n";
    try std.testing.expectEqualStrings("Intro line.\n", open_code[0..completedPrefixLen(open_code)]);

    const closed_code = "Intro line.\n```zig\nconst a = 1;\n\nconst b = 2;\n```\nTrailing";
    try std.testing.expectEqualStrings(
        "Intro line.\n```zig\nconst a = 1;\n\nconst b = 2;\n```\n",
        closed_code[0..completedPrefixLen(closed_code)],
    );
}

test "emits completed list items, tables, and blockquotes at clean block boundaries" {
    const list_mid = "- first item\n  continued\n- second item";
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen(list_mid));

    const list_next = "- first item\n  continued\n- second item\n";
    try std.testing.expectEqualStrings(
        "- first item\n  continued\n",
        list_next[0..completedPrefixLen(list_next)],
    );

    const table_then_prose = "| a | b |\n| - | - |\n| 1 | 2 |\nSummary line\n";
    try std.testing.expectEqualStrings(
        "| a | b |\n| - | - |\n| 1 | 2 |\n",
        table_then_prose[0..completedPrefixLen(table_then_prose)],
    );

    const quote_then_prose = "> quoted line\n> second quote\nFollow up\n";
    try std.testing.expectEqualStrings(
        "> quoted line\n> second quote\n",
        quote_then_prose[0..completedPrefixLen(quote_then_prose)],
    );
}

test "streamed block prefix extraction stays monotonic and lossless across arbitrary chunk boundaries" {
    const allocator = std.testing.allocator;
    const sample =
        "## Summary — café 🚀\n" ++
        "Intro with **bold spanning words**, *italic*, and `inline_code` plus 日本語.\n\n" ++
        "```zig\n" ++
        "const x = \"**not bold**\";\n\n" ++
        "return x;\n" ++
        "```\n" ++
        "| Key | Value | Note |\n" ++
        "| --- | :---: | ---: |\n" ++
        "| **alpha** | `10` | café |\n" ++
        "| beta | 日本語 | 42 |\n" ++
        "- first item with **emphasis**\n\n" ++
        "  indented continuation paragraph\n" ++
        "- second item\n\n" ++
        "> quoted line with — dash\n\n" ++
        "Final trailing sentence.";

    var prng = std.Random.DefaultPrng.init(0x51a7e2026);
    const rand = prng.random();

    for (0..34) |mode| {
        var acc: std.ArrayList(u8) = .empty;
        defer acc.deinit(allocator);
        var committed: usize = 0;
        var pos: usize = 0;
        while (pos < sample.len) {
            const step: usize = switch (mode) {
                0 => sample.len,
                1 => 1,
                else => rand.intRangeAtMost(usize, 1, 17),
            };
            const end = @min(pos + step, sample.len);
            try acc.appendSlice(allocator, sample[pos..end]);
            pos = end;

            const next_committed = completedPrefixLen(acc.items);
            try std.testing.expect(next_committed >= committed);
            try std.testing.expect(next_committed <= acc.items.len);
            try std.testing.expect(std.unicode.utf8ValidateSlice(acc.items[0..next_committed]));
            committed = next_committed;
        }
        try std.testing.expectEqualStrings(sample, acc.items);
        try std.testing.expect(committed <= sample.len);
    }
}

test "defers finalizing list block boundaries across blank lines until the next nonblank line disambiguates" {
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen("- first\n\n"));
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen("- first\n\n  second\n"));
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen("- first\n\n  second\n\n"));

    const loose_then_para = "- first\n\n  second\n\nNext paragraph\n";
    try std.testing.expectEqualStrings(
        "- first\n\n  second\n\n",
        loose_then_para[0..completedPrefixLen(loose_then_para)],
    );

    const list_then_para = "- first\n\nNext paragraph\n";
    try std.testing.expectEqualStrings(
        "- first\n\n",
        list_then_para[0..completedPrefixLen(list_then_para)],
    );

    const list_then_sibling = "- first\n\n- second\n";
    try std.testing.expectEqualStrings(
        "- first\n\n",
        list_then_sibling[0..completedPrefixLen(list_then_sibling)],
    );

    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen("1. first\n\n"));
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen("1. first\n\n   second\n"));

    const ordered_insufficient = "1. first\n\n  not enough\n";
    try std.testing.expectEqualStrings(
        "1. first\n\n",
        ordered_insufficient[0..completedPrefixLen(ordered_insufficient)],
    );
}

test "holds pipe table rows without a trailing pipe until a non-table boundary" {
    const open_table = "| a | b |\n| - | -\n| 1 | 2\n";
    try std.testing.expectEqual(@as(usize, 0), completedPrefixLen(open_table));

    const table_then_prose = "| a | b\n| - | -\n| 1 | 2\nSummary line\n";
    try std.testing.expectEqualStrings(
        "| a | b\n| - | -\n| 1 | 2\n",
        table_then_prose[0..completedPrefixLen(table_then_prose)],
    );
}
