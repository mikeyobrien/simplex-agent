const std = @import("std");

pub const max_messages = 64;
pub const max_line = 512;
pub const max_pending = 1024;
pub const max_viewport_rows = 1024;
pub const separator_char = "─";
pub const prompt_prefix = "> ";

pub const Window = struct {
    rows: usize = 24,
    cols: usize = 80,

    pub fn constrain(self: Window) Window {
        return .{
            .rows = @min(@max(self.rows, 1), max_viewport_rows),
            .cols = @max(self.cols, 1),
        };
    }

    pub fn eql(self: Window, other: Window) bool {
        return self.rows == other.rows and self.cols == other.cols;
    }
};

pub fn displayWidth(text: []const u8) usize {
    var cols: usize = 0;
    for (text) |byte| {
        const is_utf8_continuation = (byte & 0xC0) == 0x80;
        if (!is_utf8_continuation) cols += 1;
    }
    return cols;
}

const Layout = struct {
    header_rows: usize,
    history_rows: usize,
    first_message_row: usize,
    separator_row: ?usize,
    prompt_row: usize,
};

pub const App = struct {
    pub const header = [2][]const u8{
        "simple-agent chat",
        "Type a message and press Enter. Ctrl-C quits.",
    };

    separator: [max_line * separator_char.len]u8 = undefined,
    messages: [max_messages][max_line]u8 = undefined,
    message_lengths: [max_messages]usize = @splat(0),
    message_count: usize = 0,
    pending: [max_pending]u8 = undefined,
    pending_len: usize = 0,
    scratch: [max_line]u8 = undefined,
    scratch_len: usize = 0,

    pub fn messageAt(self: *const App, index: usize) []const u8 {
        return self.messages[index][0..self.message_lengths[index]];
    }

    pub fn rowText(self: *App, window: Window, row: usize) []const u8 {
        if (window.rows == 0 or row >= window.rows) return "";

        const layout = self.layoutFor(window);
        if (row == layout.prompt_row) return self.pendingLine(window.cols);
        if (layout.separator_row) |separator_row| {
            if (row == separator_row) return self.separatorLine(window.cols);
        }
        if (row < layout.header_rows) return clipToWidth(header[row], window.cols);
        if (row < layout.first_message_row) return "";

        const message_offset = row - layout.first_message_row;
        return clipToWidth(self.visibleMessage(layout.history_rows, message_offset), window.cols);
    }

    pub fn separatorLine(self: *App, width: usize) []const u8 {
        const count = @min(width, max_line);
        for (0..count) |i| {
            const start = i * separator_char.len;
            @memcpy(self.separator[start .. start + separator_char.len], separator_char);
        }
        return self.separator[0 .. count * separator_char.len];
    }

    pub fn pendingLine(self: *App, width: usize) []const u8 {
        const capped_width = @min(width, max_line);
        if (capped_width <= prompt_prefix.len) return prompt_prefix[0..capped_width];

        const available_cols = capped_width - prompt_prefix.len;
        const visible_len = @min(self.pending_len, available_cols);
        const start = self.pending_len - visible_len;
        const text = self.scratch[0 .. prompt_prefix.len + visible_len];

        @memcpy(text[0..prompt_prefix.len], prompt_prefix);
        @memcpy(text[prompt_prefix.len..], self.pending[start..self.pending_len]);
        self.scratch_len = text.len;
        return self.scratch[0..self.scratch_len];
    }

    pub fn addPendingByte(self: *App, byte: u8) void {
        if (self.pending_len == max_pending) return;
        self.pending[self.pending_len] = byte;
        self.pending_len += 1;
    }

    pub fn backspace(self: *App) void {
        if (self.pending_len > 0) self.pending_len -= 1;
    }

    pub fn clearPending(self: *App) void {
        self.pending_len = 0;
    }

    pub fn send(self: *App) void {
        if (self.pending_len == 0) return;

        const max_body_len = max_line - prompt_prefix.len;
        const body_len = @min(self.pending_len, max_body_len);
        @memcpy(self.scratch[0..prompt_prefix.len], prompt_prefix);
        @memcpy(self.scratch[prompt_prefix.len..][0..body_len], self.pending[0..body_len]);

        self.appendMessage(self.scratch[0 .. prompt_prefix.len + body_len]);
        self.clearPending();
    }

    fn layoutFor(self: *const App, window: Window) Layout {
        const prompt_row = window.rows - 1;
        if (window.rows == 1) {
            return .{
                .header_rows = 0,
                .history_rows = 0,
                .first_message_row = 0,
                .separator_row = null,
                .prompt_row = prompt_row,
            };
        }

        const separator_row = window.rows - 2;
        const content_rows = window.rows - 2;
        const header_fits = content_rows >= header.len and self.message_count <= content_rows - header.len;
        const header_rows: usize = if (header_fits) header.len else 0;
        const history_rows = content_rows - header_rows;
        const visible_messages = @min(history_rows, self.message_count);

        return .{
            .header_rows = header_rows,
            .history_rows = history_rows,
            .first_message_row = header_rows + history_rows - visible_messages,
            .separator_row = separator_row,
            .prompt_row = prompt_row,
        };
    }

    fn visibleMessage(self: *const App, history_rows: usize, offset: usize) []const u8 {
        const first_visible = if (self.message_count <= history_rows)
            0
        else
            self.message_count - history_rows;
        const index = first_visible + offset;
        if (index >= self.message_count) return "";
        return self.messageAt(index);
    }

    fn appendMessage(self: *App, line: []const u8) void {
        const len = @min(line.len, max_line);
        if (self.message_count == max_messages) {
            self.dropOldestMessage();
        }
        @memcpy(self.messages[self.message_count][0..len], line[0..len]);
        self.message_lengths[self.message_count] = len;
        self.message_count += 1;
    }

    fn dropOldestMessage(self: *App) void {
        std.mem.copyForwards([max_line]u8, self.messages[0 .. max_messages - 1], self.messages[1..]);
        std.mem.copyForwards(usize, self.message_lengths[0 .. max_messages - 1], self.message_lengths[1..]);
        self.message_count = max_messages - 1;
    }
};

fn clipToWidth(line: []const u8, width: usize) []const u8 {
    return line[0..@min(line.len, width)];
}

pub fn sendText(app: *App, text: []const u8) void {
    for (text) |byte| app.addPendingByte(byte);
    app.send();
}

test "sends messages with a '>' prefix" {
    var app = App{};
    sendText(&app, "hi");

    try std.testing.expectEqualStrings("> hi", app.messageAt(0));
}

test "places the separator directly above the prompt" {
    var app = App{};
    const window = Window{ .rows = 6, .cols = 14 };

    try std.testing.expectEqualStrings("──────────────", app.separatorLine(window.cols));
    try std.testing.expectEqualStrings("> ", app.rowText(window, window.rows - 1));
    try std.testing.expectEqualStrings("──────────────", app.rowText(window, window.rows - 2));
}

test "keeps the latest messages in order" {
    var app = App{};
    sendText(&app, "first");
    sendText(&app, "second");

    try std.testing.expectEqualStrings("> first", app.messageAt(0));
    try std.testing.expectEqualStrings("> second", app.messageAt(1));
}

test "hides the header when messages overflow the viewport" {
    var app = App{};
    const window = Window{ .rows = 8, .cols = 20 };

    for (0..5) |_| sendText(&app, "message");

    try std.testing.expectEqualStrings("", app.rowText(window, 0));
}

test "preserves message order when history overflows max_messages" {
    var app = App{};
    var buf: [16]u8 = undefined;
    for (0..max_messages + 5) |i| {
        const label = try std.fmt.bufPrint(&buf, "msg-{d:0>3}", .{i});
        sendText(&app, label);
    }

    try std.testing.expectEqual(max_messages, app.message_count);
    try std.testing.expectEqualStrings("> msg-005", app.messageAt(0));
    try std.testing.expectEqualStrings("> msg-068", app.messageAt(max_messages - 1));
}

test "handles small terminals and long pending input safely" {
    var app = App{};
    for ("abcdefghij") |byte| app.addPendingByte(byte);

    try std.testing.expectEqualStrings("> efghij", app.pendingLine(8));
    try std.testing.expectEqualStrings(">", app.pendingLine(1));
    try std.testing.expectEqualStrings("> efghij", app.rowText(.{ .rows = 1, .cols = 8 }, 0));
    try std.testing.expectEqualStrings("────────", app.rowText(.{ .rows = 2, .cols = 8 }, 0));
    try std.testing.expectEqualStrings("> efghij", app.rowText(.{ .rows = 2, .cols = 8 }, 1));
}
