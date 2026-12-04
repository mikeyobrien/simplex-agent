const std = @import("std");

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

const subordinating_words = [_][]const u8{
    "after", "although", "because", "before",  "if",
    "once",  "since",    "though",  "unless",  "until",
    "when",  "whenever", "where",   "whereas", "which",
    "while", "who",      "whom",    "whose",
};

const coordinating_words = [_][]const u8{
    "and", "but", "nor", "or", "so", "yet",
};

const adverbial_words = [_][]const u8{
    "also",    "anyway",    "besides",  "furthermore", "however",
    "instead", "meanwhile", "moreover", "otherwise",   "still",
    "then",    "therefore", "thus",
};

const negation_words = [_][]const u8{
    "aren't",   "can't",     "cannot", "couldn't", "didn't",  "doesn't",
    "don't",    "hadn't",    "hasn't", "haven't",  "isn't",   "never",
    "no",       "nobody",    "none",   "nor",      "not",     "nothing",
    "nowhere",  "shouldn't", "wasn't", "weren't",  "without", "won't",
    "wouldn't",
};

pub const palette = struct {
    pub const keyword = "\x1b[38;2;196;114;251m";
    pub const negation = "\x1b[38;2;255;77;141m";
    pub const string = "\x1b[38;2;98;192;115m";
    pub const number = "\x1b[38;2;255;178;36m";
    pub const entity = "\x1b[38;2;82;168;255m";
    pub const muted = "\x1b[38;2;111;111;111m";
    pub const default_fg = "\x1b[39m";
    pub const bold = "\x1b[1m";
    pub const normal_weight = "\x1b[22m";
};

const soft_break_words = [_][]const u8{
    "about", "as", "by", "for",  "from", "in", "into",
    "like",  "of", "on", "than", "that", "to", "with",
};

const abbreviations = [_][]const u8{
    "a.m", "approx", "apr", "aug", "co",  "dec", "dr",
    "e.g", "etc",    "feb", "fig", "i.e", "inc", "jan",
    "jr",  "jul",    "jun", "ltd", "mar", "mr",  "mrs",
    "ms",  "no",     "nov", "oct", "p.m", "sep", "sept",
    "sr",  "st",     "u.s", "vol", "vs",
};

pub fn displayWidth(text: []const u8) usize {
    var cols: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == '[') {
            index += 2;
            while (index < text.len) : (index += 1) {
                if (text[index] >= 0x40 and text[index] <= 0x7E) {
                    index += 1;
                    break;
                }
            }
            continue;
        }
        const is_utf8_continuation = (text[index] & 0xC0) == 0x80;
        if (!is_utf8_continuation) cols += 1;
        index += 1;
    }
    return cols;
}

pub fn stripAnsi(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == '[') {
            index += 2;
            while (index < text.len) : (index += 1) {
                if (text[index] >= 0x40 and text[index] <= 0x7E) {
                    index += 1;
                    break;
                }
            }
            continue;
        }
        try out.append(allocator, text[index]);
        index += 1;
    }
    return out.toOwnedSlice(allocator);
}

pub fn utf8SequenceLen(first_byte: u8) usize {
    return std.unicode.utf8ByteSequenceLength(first_byte) catch 1;
}

pub fn nextColumnEnd(text: []const u8, max_cols: usize) usize {
    var index: usize = 0;
    var cols: usize = 0;
    while (index < text.len and cols < max_cols) {
        const step = utf8SequenceLen(text[index]);
        if (index + step > text.len) break;
        index += step;
        cols += 1;
    }
    if (index == 0 and text.len > 0) return 1;
    return index;
}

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

pub const FormatOptions = struct {
    color: bool = false,
    first_prefix: []const u8 = "",
    rest_prefix: []const u8 = "",
};

const RowKind = enum {
    prose,
    heading,
    list,
    parenthetical,
    literal,
    blank,
};

const ShapedRow = struct {
    text: []u8,
    kind: RowKind,
    sentence_start: bool = false,
};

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

    try shapeDocument(allocator, &shaped_rows, text, inner_viewport, target_width);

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

    const has_prefix = options.first_prefix.len > 0 or options.rest_prefix.len > 0;
    for (shaped_rows.items, 0..) |row, index| {
        const body = if (options.color)
            try highlightRow(allocator, row)
        else
            try allocator.dupe(u8, row.text);

        if (!has_prefix) {
            try rendered.append(allocator, body);
            continue;
        }
        defer allocator.free(body);

        const prefix = if (index == 0) options.first_prefix else options.rest_prefix;
        if (safe_viewport <= displayWidth(prefix)) {
            const clipped = prefix[0..nextColumnEnd(prefix, safe_viewport)];
            try rendered.append(allocator, try allocator.dupe(u8, clipped));
        } else {
            try rendered.append(allocator, try std.mem.concat(allocator, u8, &.{ prefix, body }));
        }
    }

    return rendered.toOwnedSlice(allocator);
}

const RawLine = struct {
    text: []const u8,
};

fn shapeDocument(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    text: []const u8,
    viewport_width: usize,
    target_width: usize,
) error{OutOfMemory}!void {
    var lines: std.ArrayList(RawLine) = .empty;
    defer lines.deinit(allocator);

    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |raw| {
        try lines.append(allocator, .{ .text = std.mem.trimEnd(u8, raw, "\r") });
    }

    var index: usize = 0;
    while (index < lines.items.len) {
        const line = lines.items[index].text;
        const trimmed = std.mem.trim(u8, line, " \t");

        if (trimmed.len == 0) {
            index += 1;
            continue;
        }

        if (parseFenceHeader(trimmed)) |fence| {
            try appendBlankSeparator(allocator, out);
            try appendShapedLiteral(allocator, out, line, viewport_width);
            index += 1;
            while (index < lines.items.len) {
                const code_line = lines.items[index].text;
                try appendShapedLiteral(allocator, out, code_line, viewport_width);
                index += 1;
                if (isClosingFence(std.mem.trim(u8, code_line, " \t"), fence)) break;
            }
            continue;
        }

        if (isPreformattedLine(line)) {
            try appendBlankSeparator(allocator, out);
            while (index < lines.items.len) {
                const raw_line = lines.items[index].text;
                const raw_trimmed = std.mem.trim(u8, raw_line, " \t");
                if (raw_trimmed.len > 0 and !isPreformattedLine(raw_line)) break;
                try appendShapedLiteral(allocator, out, raw_line, viewport_width);
                index += 1;
            }
            while (out.items.len > 0 and out.items[out.items.len - 1].text.len == 0) {
                allocator.free(out.pop().?.text);
            }
            continue;
        }

        var block_lines: std.ArrayList([]const u8) = .empty;
        defer block_lines.deinit(allocator);

        while (index < lines.items.len) {
            const current = lines.items[index].text;
            const current_trimmed = std.mem.trim(u8, current, " \t");
            if (current_trimmed.len == 0) break;
            if (parseFenceHeader(current_trimmed) != null) break;
            try block_lines.append(allocator, current_trimmed);
            index += 1;
        }

        try shapeBlock(allocator, out, block_lines.items, target_width);
    }
}

const Fence = struct {
    marker: u8,
    length: usize,
};

fn isPreformattedLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "    ") or std.mem.startsWith(u8, line, "\t");
}

fn parseFenceHeader(trimmed: []const u8) ?Fence {
    if (trimmed.len < 3) return null;
    const marker = trimmed[0];
    if (marker != '`' and marker != '~') return null;

    var count: usize = 0;
    while (count < trimmed.len and trimmed[count] == marker) : (count += 1) {}
    if (count < 3) return null;
    return .{ .marker = marker, .length = count };
}

fn isClosingFence(trimmed: []const u8, fence: Fence) bool {
    if (trimmed.len < fence.length) return false;
    var count: usize = 0;
    while (count < trimmed.len and trimmed[count] == fence.marker) : (count += 1) {}
    return count >= fence.length and count == trimmed.len;
}

fn appendBlankSeparator(allocator: std.mem.Allocator, out: *std.ArrayList(ShapedRow)) error{OutOfMemory}!void {
    if (out.items.len == 0) return;
    if (out.items[out.items.len - 1].text.len == 0) return;
    try out.append(allocator, .{
        .text = try allocator.dupe(u8, ""),
        .kind = .blank,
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
    items: std.ArrayList([]const u8) = .empty,
    last_line: []const u8 = "",
    continued_prose: bool = false,

    fn deinit(self: *LineGroup, allocator: std.mem.Allocator) void {
        self.text.deinit(allocator);
        self.items.deinit(allocator);
    }
};

fn shapeBlock(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    lines: []const []const u8,
    target_width: usize,
) error{OutOfMemory}!void {
    var groups: std.ArrayList(LineGroup) = .empty;
    defer {
        for (groups.items) |*group| group.deinit(allocator);
        groups.deinit(allocator);
    }

    for (lines) |line| {
        const kind = classifyLine(line);
        if (groups.items.len > 0) {
            const prev = &groups.items[groups.items.len - 1];
            if (kind == .prose and prev.kind == .prose and isJoinableProseLine(prev.last_line)) {
                try prev.text.append(allocator, ' ');
                try prev.text.appendSlice(allocator, line);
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
            try group.text.appendSlice(allocator, line);
        }
        try groups.append(allocator, group);
    }

    for (groups.items) |*group| {
        if (!group.continued_prose) {
            try appendBlankSeparator(allocator, out);
        }

        switch (group.kind) {
            .heading => {
                const body = stripHeadingPrefix(group.text.items);
                const heading = try std.mem.concat(allocator, u8, &.{ "# ", body });
                defer allocator.free(heading);
                try appendWrappedLine(allocator, out, heading, 0, target_width, .heading, true);
            },
            .list => {
                for (group.items.items) |raw_item| {
                    try shapeListItem(allocator, out, raw_item, target_width);
                }
            },
            .prose => {
                try shapeProseParagraph(allocator, out, group.text.items, target_width);
            },
        }
    }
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

fn stripHeadingPrefix(line: []const u8) []const u8 {
    var index: usize = 0;
    while (index < line.len and line[index] == '#') : (index += 1) {}
    return std.mem.trimStart(u8, line[index..], " \t");
}

const ListItem = struct {
    marker: []const u8,
    body: []const u8,
};

fn parseListItem(line: []const u8) ?ListItem {
    if (line.len >= 3 and (line[0] == '-' or line[0] == '*') and line[1] == ' ') {
        const body = std.mem.trimStart(u8, line[2..], " \t");
        if (body.len > 0) return .{ .marker = "-", .body = body };
    }

    var digits: usize = 0;
    while (digits < line.len and digits < 3 and std.ascii.isDigit(line[digits])) : (digits += 1) {}
    if (digits >= 1 and digits + 2 < line.len and (line[digits] == '.' or line[digits] == ')') and line[digits + 1] == ' ') {
        const body = std.mem.trimStart(u8, line[digits + 2 ..], " \t");
        if (body.len > 0) return .{ .marker = line[0 .. digits + 1], .body = body };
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
    target_width: usize,
) error{OutOfMemory}!void {
    const parsed = parseListItem(raw_item) orelse {
        try appendWrappedLine(allocator, out, raw_item, 0, target_width, .prose, true);
        return;
    };

    const marker_prefix = try std.fmt.allocPrint(allocator, "  {s} ", .{parsed.marker});
    defer allocator.free(marker_prefix);
    const continuation_indent = "    ";

    const prefix_cols = displayWidth(marker_prefix);
    const body_width = if (target_width > prefix_cols) target_width - prefix_cols else 1;

    const wrapped = try wrapText(allocator, parsed.body, body_width);
    defer freeRows(allocator, wrapped);

    for (wrapped, 0..) |segment, line_index| {
        const prefix = if (line_index == 0) marker_prefix else continuation_indent;
        try out.append(allocator, .{
            .text = try std.mem.concat(allocator, u8, &.{ prefix, segment }),
            .kind = .list,
            .sentence_start = line_index == 0,
        });
    }
}

fn shapeProseParagraph(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    paragraph: []const u8,
    target_width: usize,
) error{OutOfMemory}!void {
    const sentences = try splitSentences(allocator, paragraph);
    defer freeRows(allocator, sentences);

    for (sentences) |sentence| {
        if (displayWidth(sentence) <= target_width) {
            try out.append(allocator, .{
                .text = try allocator.dupe(u8, sentence),
                .kind = .prose,
                .sentence_start = true,
            });
            continue;
        }

        const sentence_chunks = try splitParentheticalChunks(allocator, sentence);
        defer freeChunks(allocator, sentence_chunks);

        var first_segment = true;
        var last_depth: usize = 0;

        for (sentence_chunks) |chunk| {
            if (chunk.is_parenthetical) {
                const depth = @min(last_depth + 1, max_subordinate_depth);
                try appendWrappedLine(allocator, out, chunk.text, depth, target_width, .parenthetical, false);
                continue;
            }

            const segments = try splitClauses(allocator, chunk.text);
            defer freeClauses(allocator, segments);

            for (segments) |segment| {
                const depth = if (first_segment) 0 else @max(@as(usize, 1), segment.depth);
                try appendWrappedClause(allocator, out, segment.text, depth, target_width, first_segment);
                last_depth = depth;
                first_segment = false;
            }
        }
    }
}

const Token = struct {
    text: []const u8,
    is_code: bool,
};

fn tokenizeProse(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);

    var index: usize = 0;
    while (index < text.len) {
        while (index < text.len and std.ascii.isWhitespace(text[index])) : (index += 1) {}
        if (index >= text.len) break;

        const start = index;
        var has_code = false;
        while (index < text.len and !std.ascii.isWhitespace(text[index])) {
            if (text[index] == '`') {
                if (findClosingBacktick(text, index)) |close_end| {
                    has_code = true;
                    index = close_end;
                    continue;
                }
            }
            index += 1;
        }

        try tokens.append(allocator, .{
            .text = text[start..index],
            .is_code = has_code,
        });
    }

    return tokens.toOwnedSlice(allocator);
}

fn findClosingBacktick(text: []const u8, open_start: usize) ?usize {
    var ticks: usize = 0;
    while (open_start + ticks < text.len and text[open_start + ticks] == '`') : (ticks += 1) {}
    if (ticks == 0) return null;

    var scan = open_start + ticks;
    while (scan < text.len) {
        if (text[scan] == '`') {
            var close_ticks: usize = 0;
            while (scan + close_ticks < text.len and text[scan + close_ticks] == '`') : (close_ticks += 1) {}
            if (close_ticks == ticks) return scan + close_ticks;
            scan += close_ticks;
        } else {
            scan += 1;
        }
    }
    return null;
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
        if (token.is_code) continue;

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
    var end = word.len;
    while (end > 0 and isClosingBracketOrQuote(word[end - 1])) : (end -= 1) {}
    if (end == 0) return false;
    const ch = word[end - 1];
    return ch == '.' or ch == '!' or ch == '?';
}

fn isClosingBracketOrQuote(byte: u8) bool {
    return byte == '"' or byte == '\'' or byte == ')' or byte == ']';
}

fn startsSentenceToken(word: []const u8) bool {
    var index: usize = 0;
    while (index < word.len and (word[index] == '"' or word[index] == '\'' or word[index] == '(' or word[index] == '[')) : (index += 1) {}
    if (index >= word.len) return false;
    return std.ascii.isUpper(word[index]) or std.ascii.isDigit(word[index]);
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
            if (findClosingBacktick(sentence, index)) |close_end| {
                index = close_end;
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
        if (current.items.len > 0 and !token.is_code) {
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

        if (!token.is_code and endsWithClausePunctuation(token.text)) {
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
    var buf: [32]u8 = undefined;
    const normalized = normalizeWord(word, &buf) orelse return null;
    if (containsWord(&subordinating_words, normalized)) return .subord;
    if (containsWord(&coordinating_words, normalized)) return .coord;
    if (containsWord(&adverbial_words, normalized)) return .adverb;
    return null;
}

fn isSoftBreakWord(word: []const u8) bool {
    var buf: [32]u8 = undefined;
    const normalized = normalizeWord(word, &buf) orelse return false;
    return containsWord(&soft_break_words, normalized);
}

fn normalizeWord(word: []const u8, buf: []u8) ?[]const u8 {
    var start: usize = 0;
    while (start < word.len and !std.ascii.isAlphabetic(word[start])) : (start += 1) {}
    var end = word.len;
    while (end > start and !std.ascii.isAlphabetic(word[end - 1]) and word[end - 1] != '\'') : (end -= 1) {}
    if (end <= start) return null;

    const slice = word[start..end];
    if (slice.len > buf.len) return null;
    for (slice, 0..) |byte, i| {
        buf[i] = std.ascii.toLower(byte);
    }
    return buf[0..slice.len];
}

fn containsWord(list: []const []const u8, candidate: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, candidate)) return true;
    }
    return false;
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
    target_width: usize,
    is_sentence_start: bool,
) error{OutOfMemory}!void {
    const first_indent = clampedIndentCols(depth, target_width);
    const cont_depth = @min(depth + 1, max_subordinate_depth + 1);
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
            target_width,
            .prose,
            is_sentence_start and line_index == 0,
        );
    }
}

fn appendWrappedLine(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ShapedRow),
    text: []const u8,
    depth: usize,
    target_width: usize,
    kind: RowKind,
    is_sentence_start: bool,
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
            target_width,
            kind,
            is_sentence_start and line_index == 0,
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
    target_width: usize,
    kind: RowKind,
    is_sentence_start: bool,
) error{OutOfMemory}!void {
    const body_width = @max(target_width - indent_cols, 1);
    if (displayWidth(segment) <= body_width) {
        try out.append(allocator, .{
            .text = try prependSpaces(allocator, indent_cols, segment),
            .kind = kind,
            .sentence_start = is_sentence_start,
        });
        return;
    }

    var remaining = segment;
    var first = true;
    while (remaining.len > 0) {
        const chunk_len = nextColumnEnd(remaining, body_width);
        try out.append(allocator, .{
            .text = try prependSpaces(allocator, indent_cols, remaining[0..chunk_len]),
            .kind = kind,
            .sentence_start = is_sentence_start and first,
        });
        remaining = remaining[chunk_len..];
        first = false;
    }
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
    if (displayWidth(text) <= first_width) {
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
        if (line_tokens.items.len > 0 and joinedWidth(line_tokens.items) + 1 + displayWidth(token.text) > limit) {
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
        if (!tokens[index].is_code and isSoftBreakWord(tokens[index].text)) {
            return index;
        }
    }
    return tokens.len;
}

fn joinedWidth(tokens: []const Token) usize {
    var total: usize = 0;
    for (tokens, 0..) |token, index| {
        if (index > 0) total += 1;
        total += displayWidth(token.text);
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
) error{OutOfMemory}!void {
    if (line.len == 0) {
        try out.append(allocator, .{
            .text = try allocator.dupe(u8, ""),
            .kind = .literal,
        });
        return;
    }

    var remaining = line;
    while (remaining.len > 0) {
        const chunk_len = nextColumnEnd(remaining, width);
        try out.append(allocator, .{
            .text = try allocator.dupe(u8, remaining[0..chunk_len]),
            .kind = .literal,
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

    var remaining = line;
    while (remaining.len > 0) {
        const chunk_len = nextColumnEnd(remaining, width);
        try out.append(allocator, try allocator.dupe(u8, remaining[0..chunk_len]));
        remaining = remaining[chunk_len..];
    }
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

test "keeps abbreviations and initials together when splitting sentences" {
    const allocator = std.testing.allocator;
    const input = "Dr. J. Smith tested e.g. Ollama. Next sentence stays separate.";

    const rows = try formatProse(allocator, input, 80);
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("Dr. J. Smith tested e.g. Ollama.", rows[0]);
    try std.testing.expectEqualStrings("Next sentence stays separate.", rows[1]);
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
    try std.testing.expectEqualStrings("```bash", rows[4]);
    try std.testing.expectEqualStrings("if true; then", rows[5]);
    try std.testing.expectEqualStrings("    echo \"hello because world\"", rows[6]);
    try std.testing.expectEqualStrings("fi", rows[7]);
    try std.testing.expectEqualStrings("```", rows[8]);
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

fn highlightRow(allocator: std.mem.Allocator, row: ShapedRow) error{OutOfMemory}![]u8 {
    return switch (row.kind) {
        .blank, .literal => allocator.dupe(u8, row.text),
        .parenthetical => wrapColor(allocator, palette.muted, row.text),
        .heading => highlightHeading(allocator, row.text),
        .list => highlightListRow(allocator, row.text, row.sentence_start),
        .prose => highlightProse(allocator, row.text, row.sentence_start),
    };
}

fn wrapColor(allocator: std.mem.Allocator, color: []const u8, text: []const u8) error{OutOfMemory}![]u8 {
    return std.mem.concat(allocator, u8, &.{ color, text, palette.default_fg });
}

fn highlightHeading(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    if (std.mem.startsWith(u8, text, "# ")) {
        return std.mem.concat(allocator, u8, &.{
            palette.muted,
            "#",
            palette.default_fg,
            " ",
            palette.bold,
            text[2..],
            palette.normal_weight,
        });
    }
    return std.mem.concat(allocator, u8, &.{ palette.bold, text, palette.normal_weight });
}

fn highlightListRow(allocator: std.mem.Allocator, text: []const u8, sentence_start: bool) error{OutOfMemory}![]u8 {
    if (!sentence_start or !std.mem.startsWith(u8, text, "  ")) {
        return highlightProse(allocator, text, false);
    }

    const after_indent = text[2..];
    const space_idx = std.mem.indexOfScalar(u8, after_indent, ' ') orelse {
        return highlightProse(allocator, text, sentence_start);
    };

    const marker = after_indent[0..space_idx];
    const body = after_indent[space_idx + 1 ..];
    const colored_body = try highlightProse(allocator, body, true);
    defer allocator.free(colored_body);

    return std.mem.concat(allocator, u8, &.{
        "  ",
        palette.keyword,
        marker,
        palette.default_fg,
        " ",
        colored_body,
    });
}

fn highlightProse(allocator: std.mem.Allocator, text: []const u8, starts_sentence: bool) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;
    var first_word = starts_sentence;

    while (index < text.len) {
        const byte = text[index];

        if (std.ascii.isWhitespace(byte)) {
            const start = index;
            while (index < text.len and std.ascii.isWhitespace(text[index])) : (index += 1) {}
            try out.appendSlice(allocator, text[start..index]);
            continue;
        }

        if (byte == '`') {
            if (findClosingBacktick(text, index)) |close_end| {
                try out.appendSlice(allocator, text[index..close_end]);
                index = close_end;
                first_word = false;
                continue;
            }
        }

        if (matchUrl(text, index)) |url_end| {
            try appendColored(allocator, &out, palette.entity, text[index..url_end]);
            index = url_end;
            first_word = false;
            continue;
        }

        if (byte == '"') {
            if (matchQuotedString(text, index)) |quote_end| {
                try appendColored(allocator, &out, palette.string, text[index..quote_end]);
                index = quote_end;
                first_word = false;
                continue;
            }
        }

        if (matchNumber(text, index)) |num_end| {
            try appendColored(allocator, &out, palette.number, text[index..num_end]);
            index = num_end;
            first_word = false;
            continue;
        }

        if (std.ascii.isAlphabetic(byte)) {
            const start = index;
            while (index < text.len and isWordChar(text[index])) : (index += 1) {}
            const word = text[start..index];
            if (wordColor(word, first_word)) |color| {
                try appendColored(allocator, &out, color, word);
            } else {
                try out.appendSlice(allocator, word);
            }
            first_word = false;
            continue;
        }

        const step = utf8SequenceLen(byte);
        const end = @min(index + step, text.len);
        const glyph = text[index..end];
        if (isPunctuationGlyph(glyph)) {
            try appendColored(allocator, &out, palette.muted, glyph);
        } else {
            try out.appendSlice(allocator, glyph);
        }
        index = end;
    }

    return out.toOwnedSlice(allocator);
}

fn appendColored(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    color: []const u8,
    text: []const u8,
) error{OutOfMemory}!void {
    try out.appendSlice(allocator, color);
    try out.appendSlice(allocator, text);
    try out.appendSlice(allocator, palette.default_fg);
}

fn matchUrl(text: []const u8, start: usize) ?usize {
    const rest = text[start..];
    if (!std.mem.startsWith(u8, rest, "http://") and !std.mem.startsWith(u8, rest, "https://")) {
        return null;
    }
    var end = start;
    while (end < text.len and !std.ascii.isWhitespace(text[end]) and text[end] != ')') : (end += 1) {}
    return if (end > start + 8) end else null;
}

fn matchQuotedString(text: []const u8, start: usize) ?usize {
    var scan = start + 1;
    const limit = @min(text.len, start + 242);
    while (scan < limit) : (scan += 1) {
        if (text[scan] == '\n') return null;
        if (text[scan] == '"') return scan + 1;
    }
    return null;
}

fn matchNumber(text: []const u8, start: usize) ?usize {
    var index = start;
    if (text[index] == '$') {
        index += 1;
    } else if (std.mem.startsWith(u8, text[index..], "€")) {
        index += "€".len;
    } else if (std.mem.startsWith(u8, text[index..], "£")) {
        index += "£".len;
    }

    if (index >= text.len or !std.ascii.isDigit(text[index])) return null;
    while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {}

    while (index + 1 < text.len and
        (text[index] == '.' or text[index] == ',' or text[index] == ':') and
        std.ascii.isDigit(text[index + 1]))
    {
        index += 1;
        while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {}
    }

    const suffixes = [_][]const u8{ "bn", "st", "nd", "rd", "th", "%", "k", "K", "m", "M", "B", "x", "s" };
    for (suffixes) |suffix| {
        if (std.mem.startsWith(u8, text[index..], suffix)) {
            const after = index + suffix.len;
            if (after >= text.len or !std.ascii.isAlphanumeric(text[after])) {
                index = after;
                break;
            }
        }
    }

    return index;
}

fn isWordChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '\'' or byte == '-';
}

fn wordColor(word: []const u8, is_sentence_start: bool) ?[]const u8 {
    var buf: [32]u8 = undefined;
    if (normalizeWord(word, &buf)) |normalized| {
        if (containsWord(&negation_words, normalized)) return palette.negation;
        if (containsWord(&subordinating_words, normalized) or
            containsWord(&coordinating_words, normalized) or
            containsWord(&adverbial_words, normalized))
        {
            return palette.keyword;
        }
    }

    if (isAcronym(word)) return palette.entity;
    if (!is_sentence_start and isProperNoun(word)) return palette.entity;
    return null;
}

fn isAcronym(word: []const u8) bool {
    const stem = if (std.mem.endsWith(u8, word, "'s")) word[0 .. word.len - 2] else word;
    if (stem.len < 2) return false;
    for (stem) |byte| {
        if (!std.ascii.isUpper(byte)) return false;
    }
    return true;
}

fn isProperNoun(word: []const u8) bool {
    if (word.len < 2) return false;
    if (std.mem.eql(u8, word, "I")) return false;
    return std.ascii.isUpper(word[0]) and std.ascii.isLower(word[1]);
}

fn isPunctuationGlyph(glyph: []const u8) bool {
    if (glyph.len == 1) {
        return std.mem.containsAtLeastScalar(u8, ".,;:!?()[]", 1, glyph[0]);
    }
    return std.mem.eql(u8, glyph, "—") or std.mem.eql(u8, glyph, "–");
}

test "highlights connectors, negations, numbers, strings, and keeps code blocks literal" {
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
        const stripped = try stripAnsi(allocator, colored_row);
        defer allocator.free(stripped);
        try std.testing.expectEqualStrings(plain_row, stripped);
        try std.testing.expectEqual(displayWidth(plain_row), displayWidth(colored_row));
    }

    const joined = try std.mem.join(allocator, "\n", colored);
    defer allocator.free(joined);

    try std.testing.expect(std.mem.indexOf(u8, joined, palette.negation ++ "never" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.number ++ "2" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.keyword ++ "before" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.string ++ "\"ok\"" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.keyword ++ "because" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, palette.number ++ "100%" ++ palette.default_fg) != null);
    try std.testing.expectEqualStrings("echo \"not and 42\"", colored[colored.len - 2]);
}

test "displays literal payloads verbatim even when containing English sentences" {
    const allocator = std.testing.allocator;
    const input = "The agent records the command before it starts the shell because replay needs the original decision.";

    const rows = try formatLiteral(allocator, input, 120);
    defer freeRows(allocator, rows);

    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings(input, rows[0]);
}
