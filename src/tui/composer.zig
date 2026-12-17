const std = @import("std");
const codeshape = @import("../codeshape/codeshape.zig");

pub const max_pending: usize = 16384;

pub const PastedBlock = struct {
    marker: []u8,
    content: []u8,

    pub fn deinit(self: PastedBlock, allocator: std.mem.Allocator) void {
        allocator.free(self.marker);
        allocator.free(self.content);
    }
};

pub const VisibleTail = struct {
    start: usize,
    cols: usize,
};

pub const VisualLine = struct {
    start: usize,
    end: usize,
    cols: usize,
};

pub const CursorLineCol = struct {
    line: usize,
    col: usize,
};

pub const VisualLineIter = struct {
    text: []const u8,
    limit: usize,
    pos: usize = 0,
    done: bool = false,

    pub fn init(text: []const u8, available_cols: usize) VisualLineIter {
        return .{
            .text = text,
            .limit = @max(available_cols, 1),
        };
    }

    pub fn next(self: *VisualLineIter) ?VisualLine {
        if (self.done) return null;

        const line_start = self.pos;
        var index = line_start;
        var cols: usize = 0;
        var last_space_end: ?usize = null;
        var last_space_cols: usize = 0;

        while (index < self.text.len) {
            if (self.text[index] == '\n') {
                self.pos = index + 1;
                return .{ .start = line_start, .end = index, .cols = cols };
            }

            const step = codeshape.utf8SequenceLen(self.text[index]);
            const end = @min(index + step, self.text.len);
            const w = glyphWidth(self.text[index..end]);

            if (cols > 0 and cols + w > self.limit) {
                if (last_space_end) |break_end| {
                    self.pos = break_end;
                    return .{ .start = line_start, .end = break_end, .cols = last_space_cols };
                }
                self.pos = index;
                return .{ .start = line_start, .end = index, .cols = cols };
            }

            const is_space = end - index == 1 and (self.text[index] == ' ' or self.text[index] == '\t');
            cols += w;
            index = end;
            if (is_space) {
                last_space_end = index;
                last_space_cols = cols;
            }
        }

        self.pos = self.text.len;
        self.done = true;
        return .{ .start = line_start, .end = self.text.len, .cols = cols };
    }
};

pub const max_frame_lines: usize = 8;

pub const FrameLayout = struct {
    total_lines: usize = 1,
    cursor_line: usize = 0,
    cursor_col: usize = 0,
    scroll_top: usize = 0,
    visible_rows: usize = 1,
    visible_lines: [max_frame_lines]VisualLine = undefined,
    visible_count: usize = 0,
};

pub const Composer = struct {
    pending: [max_pending]u8 = undefined,
    pending_len: usize = 0,
    cursor: usize = 0,
    scroll_top: usize = 0,
    pasted_blocks: std.ArrayList(PastedBlock) = .empty,
    next_paste_id: usize = 1,
    paste_active: bool = false,
    paste_buffer: std.ArrayList(u8) = .empty,
    revision: u64 = 0,

    pub fn deinit(self: *Composer, allocator: std.mem.Allocator) void {
        for (self.pasted_blocks.items) |block| block.deinit(allocator);
        self.pasted_blocks.deinit(allocator);
        self.paste_buffer.deinit(allocator);
    }

    pub fn text(self: *const Composer) []const u8 {
        return self.pending[0..self.pending_len];
    }

    pub fn isEmpty(self: *const Composer) bool {
        return self.pending_len == 0;
    }

    fn insertSliceAtCursor(self: *Composer, bytes: []const u8) bool {
        if (bytes.len == 0) return false;
        if (self.pending_len + bytes.len > max_pending) return false;
        if (self.cursor < self.pending_len) {
            std.mem.copyBackwards(
                u8,
                self.pending[self.cursor + bytes.len .. self.pending_len + bytes.len],
                self.pending[self.cursor..self.pending_len],
            );
        }
        @memcpy(self.pending[self.cursor .. self.cursor + bytes.len], bytes);
        self.pending_len += bytes.len;
        self.cursor += bytes.len;
        self.revision += 1;
        return true;
    }

    fn removeRange(self: *Composer, start: usize, end: usize) void {
        if (start >= end or end > self.pending_len) return;
        const removed = end - start;
        if (end < self.pending_len) {
            std.mem.copyForwards(
                u8,
                self.pending[start .. self.pending_len - removed],
                self.pending[end..self.pending_len],
            );
        }
        self.pending_len -= removed;
        if (self.cursor > end) {
            self.cursor -= removed;
        } else if (self.cursor > start) {
            self.cursor = start;
        }
        self.revision += 1;
    }

    pub fn replaceRange(self: *Composer, start: usize, end: usize, replacement: []const u8) bool {
        if (self.pending_len - (end - start) + replacement.len > max_pending) return false;
        self.removeRange(start, end);
        self.cursor = start;
        return self.insertSliceAtCursor(replacement);
    }

    fn pruneOrphanedBlocks(self: *Composer, allocator: std.mem.Allocator) void {
        const current = self.text();
        var idx = self.pasted_blocks.items.len;
        while (idx > 0) {
            idx -= 1;
            if (std.mem.indexOf(u8, current, self.pasted_blocks.items[idx].marker) == null) {
                const removed = self.pasted_blocks.orderedRemove(idx);
                removed.deinit(allocator);
            }
        }
    }

    pub const max_paste_bytes: usize = 256 * 1024;

    pub fn addByte(self: *Composer, allocator: std.mem.Allocator, byte: u8) void {
        if (self.paste_active) {
            if (self.paste_buffer.items.len < max_paste_bytes) {
                self.paste_buffer.append(allocator, byte) catch {};
            }
            return;
        }
        _ = self.insertSliceAtCursor(&.{byte});
    }

    pub fn abortPaste(self: *Composer) void {
        self.paste_active = false;
        self.paste_buffer.clearRetainingCapacity();
    }

    pub fn addSlice(self: *Composer, allocator: std.mem.Allocator, input: []const u8) bool {
        var added = false;
        var index: usize = 0;
        while (index < input.len and self.pending_len < max_pending) : (index += 1) {
            const byte = input[index];
            if (byte == '\r') {
                if (index + 1 < input.len and input[index + 1] == '\n') index += 1;
                self.addByte(allocator, '\n');
                added = true;
            } else if (byte == '\n' or byte == '\t' or (byte >= 32 and byte <= 126) or byte >= 0x80) {
                self.addByte(allocator, byte);
                added = true;
            }
        }
        return added;
    }

    pub fn beginPaste(self: *Composer) void {
        self.paste_active = true;
        self.paste_buffer.clearRetainingCapacity();
    }

    pub fn finishPaste(self: *Composer, allocator: std.mem.Allocator) error{OutOfMemory}!bool {
        if (!self.paste_active) return false;
        self.paste_active = false;
        const captured = try self.paste_buffer.toOwnedSlice(allocator);
        defer allocator.free(captured);
        return self.addPastedText(allocator, captured);
    }

    pub fn addPastedText(self: *Composer, allocator: std.mem.Allocator, input: []const u8) error{OutOfMemory}!bool {
        var normalized: std.ArrayList(u8) = .empty;
        defer normalized.deinit(allocator);

        var newlines: usize = 0;
        var index: usize = 0;
        while (index < input.len) : (index += 1) {
            const byte = input[index];
            if (byte == '\r') {
                if (index + 1 < input.len and input[index + 1] == '\n') index += 1;
                try normalized.append(allocator, '\n');
                newlines += 1;
            } else if (byte == '\n') {
                try normalized.append(allocator, '\n');
                newlines += 1;
            } else if (byte == '\t' or (byte >= 32 and byte <= 126) or byte >= 0x80) {
                try normalized.append(allocator, byte);
            }
        }

        if (normalized.items.len == 0) return false;
        if (newlines == 0) {
            return self.addSlice(allocator, normalized.items);
        }

        const paste_id = self.next_paste_id;
        const unit = if (newlines == 1) "line" else "lines";
        const marker = try std.fmt.allocPrint(allocator, "[paste #{d} +{d} {s}]", .{ paste_id, newlines, unit });
        errdefer allocator.free(marker);

        if (self.pending_len + marker.len > max_pending) {
            allocator.free(marker);
            return false;
        }

        const content = try normalized.toOwnedSlice(allocator);
        errdefer allocator.free(content);

        try self.pasted_blocks.append(allocator, .{
            .marker = marker,
            .content = content,
        });
        self.next_paste_id += 1;

        _ = self.insertSliceAtCursor(marker);
        return true;
    }

    pub fn expandText(self: *const Composer, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const raw = self.text();
        if (self.pasted_blocks.items.len == 0) return allocator.dupe(u8, raw);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var index: usize = 0;
        while (index < raw.len) {
            var matched: ?PastedBlock = null;
            for (self.pasted_blocks.items) |block| {
                if (std.mem.startsWith(u8, raw[index..], block.marker)) {
                    matched = block;
                    break;
                }
            }
            if (matched) |block| {
                try out.appendSlice(allocator, block.content);
                index += block.marker.len;
            } else {
                try out.append(allocator, raw[index]);
                index += 1;
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn backspace(self: *Composer, allocator: std.mem.Allocator) void {
        if (self.cursor == 0) return;

        const before = self.pending[0..self.cursor];
        var idx = self.pasted_blocks.items.len;
        while (idx > 0) {
            idx -= 1;
            const block = self.pasted_blocks.items[idx];
            if (std.mem.endsWith(u8, before, block.marker)) {
                self.removeRange(self.cursor - block.marker.len, self.cursor);
                const removed = self.pasted_blocks.orderedRemove(idx);
                removed.deinit(allocator);
                return;
            }
        }

        const prev = prevCharStart(self.text(), self.cursor);
        self.removeRange(prev, self.cursor);
    }

    pub fn deleteForward(self: *Composer, allocator: std.mem.Allocator) bool {
        if (self.cursor >= self.pending_len) return false;

        const after = self.pending[self.cursor..self.pending_len];
        var idx = self.pasted_blocks.items.len;
        while (idx > 0) {
            idx -= 1;
            const block = self.pasted_blocks.items[idx];
            if (std.mem.startsWith(u8, after, block.marker)) {
                self.removeRange(self.cursor, self.cursor + block.marker.len);
                const removed = self.pasted_blocks.orderedRemove(idx);
                removed.deinit(allocator);
                return true;
            }
        }

        const next = nextCharEnd(self.text(), self.cursor);
        self.removeRange(self.cursor, next);
        return true;
    }

    pub fn deleteWordBackward(self: *Composer, allocator: std.mem.Allocator) bool {
        if (self.cursor == 0) return false;
        const start_cursor = self.cursor;
        var pos = self.cursor;

        if (self.pending[pos - 1] == '\n') {
            self.removeRange(pos - 1, pos);
            return true;
        }
        while (pos > 0 and (self.pending[pos - 1] == ' ' or self.pending[pos - 1] == '\t')) : (pos -= 1) {}
        while (pos > 0 and self.pending[pos - 1] != ' ' and self.pending[pos - 1] != '\t' and self.pending[pos - 1] != '\n') {
            pos = self.stepLeftBoundary(pos);
        }
        if (pos == start_cursor) return false;
        self.removeRange(pos, start_cursor);
        self.pruneOrphanedBlocks(allocator);
        return true;
    }

    pub fn killToLineStart(self: *Composer, allocator: std.mem.Allocator) bool {
        if (self.cursor == 0) return false;
        var line_start = self.cursor;
        while (line_start > 0 and self.pending[line_start - 1] != '\n') : (line_start -= 1) {}
        if (line_start == self.cursor) {
            self.removeRange(self.cursor - 1, self.cursor);
        } else {
            self.removeRange(line_start, self.cursor);
            self.pruneOrphanedBlocks(allocator);
        }
        return true;
    }

    pub fn replaceTrailingBackslashWithNewline(self: *Composer) bool {
        if (self.cursor == 0 or self.pending[self.cursor - 1] != '\\') return false;
        self.pending[self.cursor - 1] = '\n';
        self.revision += 1;
        return true;
    }

    pub fn moveLeft(self: *Composer) bool {
        if (self.cursor == 0) return false;
        self.cursor = self.stepLeftBoundary(self.cursor);
        self.revision += 1;
        return true;
    }

    pub fn moveRight(self: *Composer) bool {
        if (self.cursor >= self.pending_len) return false;
        self.cursor = self.stepRightBoundary(self.cursor);
        self.revision += 1;
        return true;
    }

    pub fn moveLineStart(self: *Composer) bool {
        var pos = self.cursor;
        while (pos > 0 and self.pending[pos - 1] != '\n') : (pos -= 1) {}
        if (pos == self.cursor) return false;
        self.cursor = pos;
        self.revision += 1;
        return true;
    }

    pub fn moveLineEnd(self: *Composer) bool {
        var pos = self.cursor;
        while (pos < self.pending_len and self.pending[pos] != '\n') : (pos += 1) {}
        if (pos == self.cursor) return false;
        self.cursor = pos;
        self.revision += 1;
        return true;
    }

    pub fn moveVertical(self: *Composer, available_cols: usize, delta: isize) bool {
        const cur = self.cursorPosition(available_cols);
        const total = self.visualLineCount(available_cols);
        if (total <= 1) return false;

        const target_line: usize = if (delta < 0) blk: {
            if (cur.line == 0) return false;
            break :blk cur.line - 1;
        } else blk: {
            if (cur.line + 1 >= total) return false;
            break :blk cur.line + 1;
        };

        const line = self.visualLineAt(available_cols, target_line) orelse return false;
        const raw = self.text();
        var pos = line.start;
        var cols: usize = 0;
        while (pos < line.end) {
            const next_pos = self.stepRightBoundary(pos);
            const bounded_next = @min(next_pos, line.end);
            const w = sliceDisplayWidth(raw[pos..bounded_next]);
            if (cols + w > cur.col) break;
            cols += w;
            pos = bounded_next;
        }
        if (pos == self.cursor) return false;
        self.cursor = pos;
        self.revision += 1;
        return true;
    }

    pub fn clear(self: *Composer, allocator: std.mem.Allocator) void {
        self.pending_len = 0;
        self.cursor = 0;
        self.scroll_top = 0;
        self.paste_active = false;
        self.paste_buffer.clearRetainingCapacity();
        for (self.pasted_blocks.items) |block| block.deinit(allocator);
        self.pasted_blocks.clearRetainingCapacity();
        self.next_paste_id = 1;
        self.revision += 1;
    }

    pub fn setText(self: *Composer, allocator: std.mem.Allocator, input: []const u8) void {
        self.clear(allocator);
        _ = self.addSlice(allocator, input);
    }

    pub fn setTextAndCursor(self: *Composer, allocator: std.mem.Allocator, input: []const u8, cursor: usize) void {
        self.clear(allocator);
        _ = self.addSlice(allocator, input);
        var clamped = @min(cursor, self.pending_len);
        while (clamped > 0 and clamped < self.pending_len and (self.pending[clamped] & 0xC0) == 0x80) {
            clamped -= 1;
        }
        self.cursor = clamped;
        self.revision += 1;
    }

    pub fn visualLineCount(self: *const Composer, available_cols: usize) usize {
        var iter = VisualLineIter.init(self.text(), available_cols);
        var count: usize = 0;
        while (iter.next() != null) : (count += 1) {}
        return @max(count, 1);
    }

    pub fn visualLineAt(self: *const Composer, available_cols: usize, target: usize) ?VisualLine {
        var iter = VisualLineIter.init(self.text(), available_cols);
        var idx: usize = 0;
        while (iter.next()) |line| : (idx += 1) {
            if (idx == target) return line;
        }
        return null;
    }

    pub fn cursorPosition(self: *const Composer, available_cols: usize) CursorLineCol {
        const raw = self.text();
        var iter = VisualLineIter.init(raw, available_cols);
        var line_idx: usize = 0;
        var last_line: VisualLine = .{ .start = 0, .end = 0, .cols = 0 };
        var last_idx: usize = 0;

        while (iter.next()) |line| {
            if (self.cursor >= line.start and self.cursor < line.end) {
                return .{
                    .line = line_idx,
                    .col = sliceDisplayWidth(raw[line.start..self.cursor]),
                };
            }
            if (self.cursor == line.end) {
                const is_hard_eol = line.end >= raw.len or raw[line.end] == '\n';
                if (is_hard_eol) {
                    return .{
                        .line = line_idx,
                        .col = line.cols,
                    };
                }
            }
            last_line = line;
            last_idx = line_idx;
            line_idx += 1;
        }

        return .{
            .line = last_idx,
            .col = last_line.cols,
        };
    }

    pub fn clampedScrollTop(self: *const Composer, available_cols: usize, visible_rows: usize) usize {
        const total = self.visualLineCount(available_cols);
        if (total <= visible_rows) return 0;
        const cur = self.cursorPosition(available_cols);
        var top = @min(self.scroll_top, total - visible_rows);
        if (cur.line < top) {
            top = cur.line;
        } else if (cur.line >= top + visible_rows) {
            top = cur.line + 1 - visible_rows;
        }
        return top;
    }

    pub fn syncScroll(self: *Composer, available_cols: usize, visible_rows: usize) usize {
        const top = self.clampedScrollTop(available_cols, visible_rows);
        self.scroll_top = top;
        return top;
    }

    pub fn layoutFrame(self: *Composer, available_cols: usize, max_visible_rows: usize) FrameLayout {
        const raw = self.text();
        var iter = VisualLineIter.init(raw, available_cols);
        var buf: [256]VisualLine = undefined;
        var line_idx: usize = 0;
        var last_line: VisualLine = .{ .start = 0, .end = 0, .cols = 0 };
        var last_idx: usize = 0;
        var found_cursor = false;
        var cursor_line: usize = 0;
        var cursor_col: usize = 0;

        while (iter.next()) |line| {
            if (line_idx < buf.len) buf[line_idx] = line;
            if (!found_cursor) {
                if (self.cursor >= line.start and self.cursor < line.end) {
                    cursor_line = line_idx;
                    cursor_col = sliceDisplayWidth(raw[line.start..self.cursor]);
                    found_cursor = true;
                } else if (self.cursor == line.end) {
                    const is_hard_eol = line.end >= raw.len or raw[line.end] == '\n';
                    if (is_hard_eol) {
                        cursor_line = line_idx;
                        cursor_col = line.cols;
                        found_cursor = true;
                    }
                }
            }
            last_line = line;
            last_idx = line_idx;
            line_idx += 1;
        }

        if (!found_cursor) {
            cursor_line = last_idx;
            cursor_col = last_line.cols;
        }

        const total = @max(line_idx, 1);
        const cap = @min(@max(max_visible_rows, 1), max_frame_lines);
        const visible_rows = @min(total, cap);

        var top: usize = 0;
        if (total > visible_rows) {
            top = @min(self.scroll_top, total - visible_rows);
            if (cursor_line < top) {
                top = cursor_line;
            } else if (cursor_line >= top + visible_rows) {
                top = cursor_line + 1 - visible_rows;
            }
        }
        self.scroll_top = top;

        var out: FrameLayout = .{
            .total_lines = total,
            .cursor_line = cursor_line,
            .cursor_col = cursor_col,
            .scroll_top = top,
            .visible_rows = visible_rows,
            .visible_count = 0,
        };

        var vis_i: usize = 0;
        while (vis_i < visible_rows) : (vis_i += 1) {
            const target = top + vis_i;
            if (target < line_idx) {
                if (target < buf.len) {
                    out.visible_lines[vis_i] = buf[target];
                    out.visible_count = vis_i + 1;
                } else if (self.visualLineAt(available_cols, target)) |vis| {
                    out.visible_lines[vis_i] = vis;
                    out.visible_count = vis_i + 1;
                }
            }
        }
        return out;
    }

    pub fn visibleTail(self: *const Composer, available_cols: usize) VisibleTail {
        const slice = self.text();
        if (slice.len == 0 or available_cols == 0) return .{ .start = slice.len, .cols = 0 };

        var cols: usize = 0;
        var pos: usize = slice.len;
        while (pos > 0) {
            const char_start = prevCharStart(slice, pos);
            const glyph = slice[char_start..pos];
            const glyph_cols = glyphWidth(glyph);
            if (cols + glyph_cols > available_cols) break;
            cols += glyph_cols;
            pos = char_start;
        }
        return .{ .start = pos, .cols = cols };
    }

    pub fn writeDisplayTail(self: *const Composer, start: usize, dest: []u8) usize {
        return writeDisplaySlice(self.pending[start..self.pending_len], dest);
    }

    pub fn writeDisplayRange(self: *const Composer, start: usize, end: usize, dest: []u8) usize {
        if (start >= end or end > self.pending_len) return 0;
        return writeDisplaySlice(self.pending[start..end], dest);
    }

    fn stepLeftBoundary(self: *const Composer, pos: usize) usize {
        if (pos == 0) return 0;
        const before = self.pending[0..pos];
        for (self.pasted_blocks.items) |block| {
            if (std.mem.endsWith(u8, before, block.marker)) {
                return pos - block.marker.len;
            }
        }
        return prevCharStart(self.text(), pos);
    }

    fn stepRightBoundary(self: *const Composer, pos: usize) usize {
        if (pos >= self.pending_len) return self.pending_len;
        const after = self.pending[pos..self.pending_len];
        for (self.pasted_blocks.items) |block| {
            if (std.mem.startsWith(u8, after, block.marker)) {
                return pos + block.marker.len;
            }
        }
        return nextCharEnd(self.text(), pos);
    }

    fn writeDisplaySlice(slice: []const u8, dest: []u8) usize {
        var len: usize = 0;
        var idx: usize = 0;
        while (idx < slice.len) {
            if (slice[idx] == '\n') {
                const glyph = "↵";
                if (len + glyph.len > dest.len) break;
                @memcpy(dest[len .. len + glyph.len], glyph);
                len += glyph.len;
                idx += 1;
                continue;
            }
            if (slice[idx] == '\t') {
                if (len + 1 > dest.len) break;
                dest[len] = ' ';
                len += 1;
                idx += 1;
                continue;
            }
            const step = codeshape.utf8SequenceLen(slice[idx]);
            const end = @min(idx + step, slice.len);
            const chunk = slice[idx..end];
            if (len + chunk.len > dest.len) break;
            @memcpy(dest[len .. len + chunk.len], chunk);
            len += chunk.len;
            idx = end;
        }
        return len;
    }

    fn prevCharStart(slice: []const u8, pos: usize) usize {
        if (pos == 0) return 0;
        var start = pos - 1;
        while (start > 0 and (slice[start] & 0xC0) == 0x80) : (start -= 1) {}
        return start;
    }

    fn nextCharEnd(slice: []const u8, pos: usize) usize {
        if (pos >= slice.len) return slice.len;
        const step = codeshape.utf8SequenceLen(slice[pos]);
        return @min(pos + step, slice.len);
    }

    fn sliceDisplayWidth(slice: []const u8) usize {
        var total: usize = 0;
        var idx: usize = 0;
        while (idx < slice.len) {
            const step = codeshape.utf8SequenceLen(slice[idx]);
            const end = @min(idx + step, slice.len);
            total += glyphWidth(slice[idx..end]);
            idx = end;
        }
        return total;
    }
};

pub const PromptHistory = struct {
    pub const max_entries: usize = 500;
    const max_file_bytes: usize = 2 * 1024 * 1024;

    entries: std.ArrayList([]u8) = .empty,
    cursor: ?usize = null,
    draft: ?[]u8 = null,
    browsing: bool = false,

    pub fn deinit(self: *PromptHistory, allocator: std.mem.Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry);
        self.entries.deinit(allocator);
        if (self.draft) |saved| allocator.free(saved);
        self.draft = null;
        self.cursor = null;
        self.browsing = false;
    }

    pub fn len(self: *const PromptHistory) usize {
        return self.entries.items.len;
    }

    pub fn resetNavigation(self: *PromptHistory, allocator: std.mem.Allocator) void {
        if (self.draft) |saved| allocator.free(saved);
        self.draft = null;
        self.cursor = null;
        self.browsing = false;
    }

    pub fn onEdit(self: *PromptHistory) void {
        self.browsing = false;
    }

    pub fn record(self: *PromptHistory, allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
        self.resetNavigation(allocator);
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return false;
        if (self.entries.items.len > 0 and std.mem.eql(u8, self.entries.items[self.entries.items.len - 1], text)) {
            return false;
        }
        const owned = try allocator.dupe(u8, text);
        errdefer allocator.free(owned);
        try self.entries.append(allocator, owned);
        if (self.entries.items.len > max_entries) {
            const oldest = self.entries.orderedRemove(0);
            allocator.free(oldest);
        }
        return true;
    }

    pub fn prev(self: *PromptHistory, allocator: std.mem.Allocator, current_draft: []const u8) error{OutOfMemory}!?[]const u8 {
        if (self.entries.items.len == 0) return null;
        if (self.cursor) |idx| {
            if (idx == 0) return null;
            self.cursor = idx - 1;
        } else {
            const saved = try allocator.dupe(u8, current_draft);
            if (self.draft) |old| allocator.free(old);
            self.draft = saved;
            self.cursor = self.entries.items.len - 1;
        }
        self.browsing = true;
        return self.entries.items[self.cursor.?];
    }

    pub fn next(self: *PromptHistory) ?[]const u8 {
        const idx = self.cursor orelse return null;
        if (idx + 1 < self.entries.items.len) {
            self.cursor = idx + 1;
            self.browsing = true;
            return self.entries.items[self.cursor.?];
        }
        self.cursor = null;
        self.browsing = false;
        return self.draft orelse "";
    }

    pub fn resolvePath(allocator: std.mem.Allocator, environ_map: *const std.process.Environ.Map) error{OutOfMemory}!?[]u8 {
        const home = environ_map.get("HOME") orelse return null;
        if (home.len == 0) return null;
        return try std.fs.path.join(allocator, &.{ home, ".simplex", "prompt_history.jsonl" });
    }

    pub fn loadFromFile(self: *PromptHistory, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => return err,
        };
        defer file.close(io);

        var read_buf: [4096]u8 = undefined;
        var reader = file.reader(io, &read_buf);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        _ = reader.interface.streamRemaining(&out.writer) catch return;
        const data = out.written();
        const slice = if (data.len > max_file_bytes) data[data.len - max_file_bytes ..] else data;

        var lines = std.mem.splitScalar(u8, slice, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            const parsed = std.json.parseFromSlice([]const u8, allocator, line, .{}) catch continue;
            defer parsed.deinit();
            _ = try self.record(allocator, parsed.value);
        }
    }

    pub fn appendToFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, text: []const u8) !void {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
        if (std.fs.path.dirname(path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        const encoded = try std.json.Stringify.valueAlloc(allocator, text, .{});
        defer allocator.free(encoded);
        const line = try std.fmt.allocPrint(allocator, "{s}\n", .{encoded});
        defer allocator.free(line);

        var file = try std.Io.Dir.createFileAbsolute(io, path, .{
            .truncate = false,
            .permissions = .fromMode(0o600),
        });
        defer file.close(io);
        const offset = try file.length(io);
        try file.writePositionalAll(io, line, offset);
    }
};

fn glyphWidth(glyph: []const u8) usize {
    if (glyph.len == 1 and (glyph[0] == '\n' or glyph[0] == '\t')) return 1;
    return codeshape.displayWidth(glyph);
}

test "Composer tracks multiline paste markers, expands them, and backspaces atomically" {
    const allocator = std.testing.allocator;
    var composer = Composer{};
    defer composer.deinit(allocator);

    _ = composer.addSlice(allocator, "Note: ");
    composer.beginPaste();
    for ("alpha\r\nbeta\ngamma") |b| composer.addByte(allocator, b);
    try std.testing.expect(try composer.finishPaste(allocator));
    try std.testing.expectEqualStrings("Note: [paste #1 +2 lines]", composer.text());

    const expanded = try composer.expandText(allocator);
    defer allocator.free(expanded);
    try std.testing.expectEqualStrings("Note: alpha\nbeta\ngamma", expanded);

    composer.backspace(allocator);
    try std.testing.expectEqualStrings("Note: ", composer.text());
}

test "Composer wraps multiline text, tracks 2D cursor, and supports mid-buffer editing" {
    const allocator = std.testing.allocator;
    var composer = Composer{};
    defer composer.deinit(allocator);

    _ = composer.addSlice(allocator, "first line\nsecond line here");
    try std.testing.expectEqual(@as(usize, 3), composer.visualLineCount(12));

    const end_pos = composer.cursorPosition(12);
    try std.testing.expectEqual(@as(usize, 2), end_pos.line);
    try std.testing.expectEqual(@as(usize, 4), end_pos.col);

    try std.testing.expect(composer.moveVertical(12, -1));
    const mid_pos = composer.cursorPosition(12);
    try std.testing.expectEqual(@as(usize, 1), mid_pos.line);
    try std.testing.expectEqual(@as(usize, 4), mid_pos.col);

    try std.testing.expect(composer.moveVertical(12, -1));
    const top_pos = composer.cursorPosition(12);
    try std.testing.expectEqual(@as(usize, 0), top_pos.line);
    try std.testing.expectEqual(@as(usize, 4), top_pos.col);

    _ = composer.addSlice(allocator, "!");
    try std.testing.expectEqualStrings("firs!t line\nsecond line here", composer.text());

    try std.testing.expect(composer.moveLineEnd());
    composer.addByte(allocator, '\\');
    try std.testing.expect(composer.replaceTrailingBackslashWithNewline());
    try std.testing.expectEqualStrings("firs!t line\n\nsecond line here", composer.text());
}

test "single-pass layoutFrame matches multi-pass count, cursor, scroll, and visible line ranges" {
    const allocator = std.testing.allocator;
    var c: Composer = .{};
    defer c.deinit(allocator);

    _ = c.addSlice(allocator, "alpha beta gamma delta epsilon\nsecond line wraps nicely here\nthird\nfourth\nfifth\nsixth");
    const avail: usize = 14;
    const max_vis: usize = 4;

    var c_ref: Composer = .{};
    defer c_ref.deinit(allocator);
    _ = c_ref.addSlice(allocator, c.text());

    for (0..5) |_| {
        const frame = c.layoutFrame(avail, max_vis);
        const ref_total = c_ref.visualLineCount(avail);
        const ref_vis = @min(ref_total, max_vis);
        const ref_scroll = c_ref.syncScroll(avail, ref_vis);
        const ref_cur = c_ref.cursorPosition(avail);

        try std.testing.expectEqual(ref_total, frame.total_lines);
        try std.testing.expectEqual(ref_vis, frame.visible_rows);
        try std.testing.expectEqual(ref_scroll, frame.scroll_top);
        try std.testing.expectEqual(ref_cur.line, frame.cursor_line);
        try std.testing.expectEqual(ref_cur.col, frame.cursor_col);
        for (0..frame.visible_count) |i| {
            const ref_line = c_ref.visualLineAt(avail, ref_scroll + i).?;
            try std.testing.expectEqual(ref_line, frame.visible_lines[i]);
        }

        _ = c.moveVertical(avail, -1);
        _ = c_ref.moveVertical(avail, -1);
    }
}

test "seeded random composer edits match reference Unicode code-point editor" {
    const allocator = std.testing.allocator;

    const Op = union(enum) {
        insert: u21,
        left,
        right,
        backspace,
        delete_forward,
    };

    const RefEditor = struct {
        chars: std.ArrayList(u21) = .empty,
        cursor: usize = 0,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.chars.deinit(alloc);
        }

        fn apply(self: *@This(), alloc: std.mem.Allocator, op: Op) !void {
            switch (op) {
                .insert => |cp| {
                    try self.chars.insert(alloc, self.cursor, cp);
                    self.cursor += 1;
                },
                .left => {
                    if (self.cursor > 0) self.cursor -= 1;
                },
                .right => {
                    if (self.cursor < self.chars.items.len) self.cursor += 1;
                },
                .backspace => {
                    if (self.cursor > 0) {
                        self.cursor -= 1;
                        _ = self.chars.orderedRemove(self.cursor);
                    }
                },
                .delete_forward => {
                    if (self.cursor < self.chars.items.len) {
                        _ = self.chars.orderedRemove(self.cursor);
                    }
                },
            }
        }

        fn toUtf8(self: *const @This(), alloc: std.mem.Allocator) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            var buf: [4]u8 = undefined;
            for (self.chars.items) |cp| {
                const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                try out.appendSlice(alloc, buf[0..n]);
            }
            return out.toOwnedSlice(alloc);
        }

        fn cursorByteOffset(self: *const @This()) usize {
            var offset: usize = 0;
            for (self.chars.items[0..self.cursor]) |cp| {
                offset += std.unicode.utf8CodepointSequenceLength(cp) catch unreachable;
            }
            return offset;
        }
    };

    const alphabet = [_]u21{ 'a', 'Z', '0', ' ', '\t', '\n', 'é', 'ñ', '─', '日', '本', '🚀' };

    for (0..32) |seed_idx| {
        const seed: u64 = 0x9e3779b97f4a7c15 ^ (@as(u64, seed_idx) *% 0xbf58476d1ce4e5b9);
        var prng = std.Random.DefaultPrng.init(seed);
        const rand = prng.random();

        var composer: Composer = .{};
        defer composer.deinit(allocator);
        var ref: RefEditor = .{};
        defer ref.deinit(allocator);
        var history: std.ArrayList(Op) = .empty;
        defer history.deinit(allocator);

        for (0..200) |step| {
            const pick = rand.uintLessThan(u8, 10);
            const op: Op = switch (pick) {
                0, 1, 2, 3 => .{ .insert = alphabet[rand.uintLessThan(usize, alphabet.len)] },
                4, 5 => .left,
                6, 7 => .right,
                8 => .backspace,
                else => .delete_forward,
            };
            try history.append(allocator, op);

            switch (op) {
                .insert => |cp| {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                    _ = composer.addSlice(allocator, buf[0..n]);
                },
                .left => _ = composer.moveLeft(),
                .right => _ = composer.moveRight(),
                .backspace => composer.backspace(allocator),
                .delete_forward => _ = composer.deleteForward(allocator),
            }
            try ref.apply(allocator, op);

            const expected_utf8 = try ref.toUtf8(allocator);
            defer allocator.free(expected_utf8);
            const expected_cursor = ref.cursorByteOffset();

            if (!std.mem.eql(u8, expected_utf8, composer.text()) or expected_cursor != composer.cursor) {
                std.debug.print("composer reference mismatch: seed=0x{x} step={d} ops={d}\n", .{ seed, step, history.items.len });
                for (history.items, 0..) |recorded, idx| {
                    std.debug.print("  [{d}] {any}\n", .{ idx, recorded });
                }
                return error.TestExpectedEqual;
            }
        }
    }
}

test "PromptHistory cycles backward and forward, restores unsent draft, and deduplicates consecutive entries" {
    const allocator = std.testing.allocator;
    var history: PromptHistory = .{};
    defer history.deinit(allocator);

    try std.testing.expectEqual(@as(?[]const u8, null), try history.prev(allocator, "draft"));
    try std.testing.expectEqual(@as(?[]const u8, null), history.next());

    try std.testing.expect(!try history.record(allocator, "   \n\t  "));
    try std.testing.expect(try history.record(allocator, "first prompt"));
    try std.testing.expect(try history.record(allocator, "line 1\nline 2"));
    try std.testing.expect(!try history.record(allocator, "line 1\nline 2"));
    try std.testing.expect(try history.record(allocator, "/mcp status"));
    try std.testing.expectEqual(@as(usize, 3), history.len());

    try std.testing.expectEqualStrings("/mcp status", (try history.prev(allocator, "in-progress draft")).?);
    try std.testing.expect(history.browsing);
    try std.testing.expectEqualStrings("line 1\nline 2", (try history.prev(allocator, "ignored")).?);
    try std.testing.expectEqualStrings("first prompt", (try history.prev(allocator, "ignored")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try history.prev(allocator, "ignored"));

    try std.testing.expectEqualStrings("line 1\nline 2", history.next().?);
    try std.testing.expectEqualStrings("/mcp status", history.next().?);
    try std.testing.expectEqualStrings("in-progress draft", history.next().?);
    try std.testing.expect(!history.browsing);
    try std.testing.expectEqual(@as(?[]const u8, null), history.next());
}

test "PromptHistory persists multiline and UTF-8 prompts across reloads while ignoring malformed lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const path = try std.fs.path.join(allocator, &.{ root_buf[0..root_len], ".simplex", "prompt_history.jsonl" });
    defer allocator.free(path);

    try PromptHistory.appendToFile(allocator, io, path, "first \"quoted\" prompt");
    try PromptHistory.appendToFile(allocator, io, path, "multi\nline café");
    {
        var f = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = false });
        defer f.close(io);
        const len = try f.length(io);
        try f.writePositionalAll(io, "{not-valid-json\n", len);
    }
    try PromptHistory.appendToFile(allocator, io, path, "/stats");

    var reloaded: PromptHistory = .{};
    defer reloaded.deinit(allocator);
    try reloaded.loadFromFile(allocator, io, path);

    try std.testing.expectEqual(@as(usize, 3), reloaded.len());
    try std.testing.expectEqualStrings("/stats", (try reloaded.prev(allocator, "")).?);
    try std.testing.expectEqualStrings("multi\nline café", (try reloaded.prev(allocator, "")).?);
    try std.testing.expectEqualStrings("first \"quoted\" prompt", (try reloaded.prev(allocator, "")).?);
}
