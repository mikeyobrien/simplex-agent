const std = @import("std");
const codeshape = @import("codeshape.zig");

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

pub const Composer = struct {
    pending: [max_pending]u8 = undefined,
    pending_len: usize = 0,
    pasted_blocks: std.ArrayList(PastedBlock) = .empty,
    next_paste_id: usize = 1,
    paste_active: bool = false,
    paste_buffer: std.ArrayList(u8) = .empty,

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

    pub fn addByte(self: *Composer, allocator: std.mem.Allocator, byte: u8) void {
        if (self.paste_active) {
            self.paste_buffer.append(allocator, byte) catch {};
            return;
        }
        if (self.pending_len == max_pending) return;
        self.pending[self.pending_len] = byte;
        self.pending_len += 1;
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

        @memcpy(self.pending[self.pending_len .. self.pending_len + marker.len], marker);
        self.pending_len += marker.len;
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
        if (self.pending_len == 0) return;

        const current = self.pending[0..self.pending_len];
        var idx = self.pasted_blocks.items.len;
        while (idx > 0) {
            idx -= 1;
            const block = self.pasted_blocks.items[idx];
            if (std.mem.endsWith(u8, current, block.marker)) {
                self.pending_len -= block.marker.len;
                const removed = self.pasted_blocks.orderedRemove(idx);
                removed.deinit(allocator);
                return;
            }
        }

        self.pending_len -= 1;
        while (self.pending_len > 0 and (self.pending[self.pending_len] & 0xC0) == 0x80) {
            self.pending_len -= 1;
        }
    }

    pub fn clear(self: *Composer, allocator: std.mem.Allocator) void {
        self.pending_len = 0;
        self.paste_active = false;
        self.paste_buffer.clearRetainingCapacity();
        for (self.pasted_blocks.items) |block| block.deinit(allocator);
        self.pasted_blocks.clearRetainingCapacity();
        self.next_paste_id = 1;
    }

    pub fn visibleTail(self: *const Composer, available_cols: usize) VisibleTail {
        const slice = self.text();
        if (slice.len == 0 or available_cols == 0) return .{ .start = slice.len, .cols = 0 };

        var cols: usize = 0;
        var pos: usize = slice.len;
        while (pos > 0) {
            var char_start = pos - 1;
            while (char_start > 0 and (slice[char_start] & 0xC0) == 0x80) : (char_start -= 1) {}
            const glyph = slice[char_start..pos];
            const glyph_cols = glyphWidth(glyph);
            if (cols + glyph_cols > available_cols) break;
            cols += glyph_cols;
            pos = char_start;
        }
        return .{ .start = pos, .cols = cols };
    }

    pub fn writeDisplayTail(self: *const Composer, start: usize, dest: []u8) usize {
        const slice = self.pending[start..self.pending_len];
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

    fn glyphWidth(glyph: []const u8) usize {
        if (glyph.len == 1 and (glyph[0] == '\n' or glyph[0] == '\t')) return 1;
        return codeshape.displayWidth(glyph);
    }
};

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
    try std.testing.expectEqual(@as(usize, 0), composer.pasted_blocks.items.len);
}
