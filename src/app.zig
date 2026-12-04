const std = @import("std");
const codeshape = @import("codeshape.zig");

pub const max_line = 512;
pub const max_pending = 4096;
pub const max_viewport_rows = 1024;
pub const separator_char = "─";
pub const prompt_prefix = "> ";
pub const user_bar = "▎";
pub const user_gutter = user_bar ++ " ";
pub const spinner_frames = [_][]const u8{
    "⠋",
    "⠙",
    "⠹",
    "⠸",
    "⠼",
    "⠴",
    "⠦",
    "⠧",
    "⠇",
    "⠏",
};
const working_label = "Working";
const working_border_style = "\x1b[2;36m";
const working_label_style = "\x1b[0;36m";
const user_band_bg = "\x1b[48;2;24;38;54m";
const user_bar_fg = "\x1b[36m";
const default_fg = "\x1b[39m";
const ansi_reset = "\x1b[0m";
const separator_buffer_capacity = max_line * separator_char.len + 64;

pub const LayoutMode = codeshape.LayoutMode;
pub const displayWidth = codeshape.displayWidth;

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

pub const EntryKind = enum {
    user_prose,
    assistant_prose,
    literal,
};

pub const Entry = struct {
    kind: EntryKind,
    text: []u8,
};

const Activity = union(enum) {
    idle,
    working: usize,
};

const Layout = struct {
    header_rows: usize,
    history_rows: usize,
    first_message_row: usize,
    separator_row: ?usize,
    prompt_row: usize,
};

const FixedLine = struct {
    buf: []u8,
    len: usize = 0,

    fn append(self: *FixedLine, text: []const u8) void {
        @memcpy(self.buf[self.len .. self.len + text.len], text);
        self.len += text.len;
    }

    fn appendRepeat(self: *FixedLine, text: []const u8, count: usize) void {
        for (0..count) |_| self.append(text);
    }

    fn written(self: *const FixedLine) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const App = struct {
    pub const header = [2][]const u8{
        "simplex chat",
        "Type a message and press Enter. Ctrl-C quits.",
    };

    allocator: std.mem.Allocator,
    separator: [separator_buffer_capacity]u8 = undefined,
    entries: std.ArrayList(Entry) = .empty,
    rendered_rows: std.ArrayList([]u8) = .empty,
    rendered_width: usize = 0,
    rendered_version: u64 = 0,
    version: u64 = 0,
    color: bool = true,
    layout_mode: LayoutMode = .codeshape,
    pending: [max_pending]u8 = undefined,
    pending_len: usize = 0,
    activity: Activity = .idle,
    scratch: [max_line]u8 = undefined,
    scratch_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator) App {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *App) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.text);
        }
        self.entries.deinit(self.allocator);
        self.clearRenderedRows();
        self.rendered_rows.deinit(self.allocator);
    }

    pub fn entryCount(self: *const App) usize {
        return self.entries.items.len;
    }

    pub fn entryText(self: *const App, index: usize) []const u8 {
        return self.entries.items[index].text;
    }

    pub fn copyEntry(self: *const App, index: usize) ?[]const u8 {
        if (index >= self.entries.items.len) return null;
        return self.entries.items[index].text;
    }

    pub fn copyLatest(self: *const App) ?[]const u8 {
        if (self.entries.items.len == 0) return null;
        return self.entries.items[self.entries.items.len - 1].text;
    }

    pub fn pendingText(self: *const App) []const u8 {
        return self.pending[0..self.pending_len];
    }

    pub fn setColor(self: *App, enabled: bool) void {
        if (self.color != enabled) {
            self.color = enabled;
            self.version += 1;
        }
    }

    pub fn setLayoutMode(self: *App, mode: LayoutMode) void {
        if (self.layout_mode != mode) {
            self.layout_mode = mode;
            self.version += 1;
        }
    }

    pub fn setBusy(self: *App, is_busy: bool) void {
        if (!is_busy) {
            self.activity = .idle;
        } else if (self.activity == .idle) {
            self.activity = .{ .working = 0 };
        }
    }

    pub fn advanceSpinner(self: *App) void {
        switch (self.activity) {
            .idle => {},
            .working => |*frame| frame.* = (frame.* + 1) % spinner_frames.len,
        }
    }

    pub fn prepareLayout(self: *App, width: usize) error{OutOfMemory}!void {
        const safe_width = @max(width, 1);
        if (self.rendered_width == safe_width and self.rendered_version == self.version) return;

        self.clearRenderedRows();
        for (self.entries.items, 0..) |entry, entry_index| {
            if (entry_index > 0) {
                try self.rendered_rows.append(self.allocator, try self.allocator.dupe(u8, ""));
            }

            const rows = try self.formatEntry(entry, safe_width);
            errdefer codeshape.freeRows(self.allocator, rows);

            try self.rendered_rows.ensureUnusedCapacity(self.allocator, rows.len);
            for (rows) |row| {
                self.rendered_rows.appendAssumeCapacity(row);
            }
            self.allocator.free(rows);
        }

        self.rendered_width = safe_width;
        self.rendered_version = self.version;
    }

    fn formatEntry(self: *App, entry: Entry, width: usize) error{OutOfMemory}![][]u8 {
        return switch (entry.kind) {
            .user_prose => self.formatUserEntry(entry.text, width),
            .assistant_prose => codeshape.formatProseStyled(self.allocator, entry.text, width, .{
                .color = self.color,
                .layout = self.layout_mode,
            }),
            .literal => codeshape.formatLiteral(self.allocator, entry.text, width),
        };
    }

    fn formatUserEntry(self: *App, text: []const u8, width: usize) error{OutOfMemory}![][]u8 {
        const plain_rows = try codeshape.formatProseStyled(self.allocator, text, width, .{
            .color = self.color,
            .layout = self.layout_mode,
            .first_prefix = user_gutter,
            .rest_prefix = user_gutter,
        });
        defer codeshape.freeRows(self.allocator, plain_rows);

        const styled_rows = try self.allocator.alloc([]u8, plain_rows.len);
        var built: usize = 0;
        errdefer {
            for (styled_rows[0..built]) |row| self.allocator.free(row);
            self.allocator.free(styled_rows);
        }

        for (plain_rows, 0..) |plain, index| {
            styled_rows[index] = try styleUserRow(self.allocator, plain, width);
            built += 1;
        }
        return styled_rows;
    }

    pub fn rowText(self: *App, window: Window, row: usize) []const u8 {
        if (window.rows == 0 or row >= window.rows) return "";
        self.prepareLayout(window.cols) catch {};

        const layout = self.layoutFor(window);
        if (row == layout.prompt_row) return self.pendingLine(window.cols);
        if (layout.separator_row) |separator_row| {
            if (row == separator_row) return self.separatorLine(window.cols);
        }
        if (row < layout.header_rows) return clipToWidth(header[row], window.cols);
        if (row < layout.first_message_row) return "";

        const visual_offset = row - layout.first_message_row;
        return self.visibleRenderedRow(layout.history_rows, visual_offset);
    }

    pub fn separatorLine(self: *App, width: usize) []const u8 {
        const cols = @min(width, max_line);
        return switch (self.activity) {
            .idle => self.plainSeparatorLine(cols),
            .working => |frame| self.workingSeparatorLine(cols, spinner_frames[frame]),
        };
    }

    fn plainSeparatorLine(self: *App, cols: usize) []const u8 {
        var line = FixedLine{ .buf = &self.separator };
        line.appendRepeat(separator_char, cols);
        return line.written();
    }

    fn workingSeparatorLine(self: *App, cols: usize, spinner: []const u8) []const u8 {
        const min_full_cols = 1 + 1 + 1 + 1 + working_label.len + 1;
        if (cols < min_full_cols) {
            return self.compactWorkingSeparatorLine(cols, spinner);
        }

        var line = FixedLine{ .buf = &self.separator };
        line.append(working_border_style);
        line.append(separator_char);
        line.append(" ");
        line.append(working_label_style);
        line.append(spinner);
        line.append(" ");
        line.append(working_label);
        line.append(working_border_style);
        line.append(" ");
        line.appendRepeat(separator_char, cols - min_full_cols);
        line.append(ansi_reset);
        return line.written();
    }

    fn compactWorkingSeparatorLine(self: *App, cols: usize, spinner: []const u8) []const u8 {
        if (cols == 0) return "";

        var line = FixedLine{ .buf = &self.separator };
        line.append(working_label_style);
        line.append(spinner);
        var used_cols: usize = 1;

        if (cols >= 2) {
            line.append(" ");
            used_cols += 1;
            const label_fit = @min(working_label.len, cols - used_cols);
            line.append(working_label[0..label_fit]);
            used_cols += label_fit;
        }

        if (used_cols < cols) {
            line.append(working_border_style);
            line.appendRepeat(separator_char, cols - used_cols);
        }

        line.append(ansi_reset);
        return line.written();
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

    pub fn send(self: *App) error{OutOfMemory}!void {
        if (self.pending_len == 0) return;
        try self.appendEntry(.user_prose, self.pendingText());
        self.clearPending();
    }

    pub fn appendEntry(self: *App, kind: EntryKind, text: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        try self.entries.append(self.allocator, .{
            .kind = kind,
            .text = owned,
        });
        self.version += 1;
    }

    fn clearRenderedRows(self: *App) void {
        for (self.rendered_rows.items) |row| {
            self.allocator.free(row);
        }
        self.rendered_rows.clearRetainingCapacity();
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
        const total_visual_rows = self.rendered_rows.items.len;
        const header_fits = content_rows >= header.len and total_visual_rows <= content_rows - header.len;
        const header_rows: usize = if (header_fits) header.len else 0;
        const history_rows = content_rows - header_rows;
        const visible_rows = @min(history_rows, total_visual_rows);

        return .{
            .header_rows = header_rows,
            .history_rows = history_rows,
            .first_message_row = header_rows + history_rows - visible_rows,
            .separator_row = separator_row,
            .prompt_row = prompt_row,
        };
    }

    fn visibleRenderedRow(self: *const App, history_rows: usize, offset: usize) []const u8 {
        const total = self.rendered_rows.items.len;
        const first_visible = if (total <= history_rows) 0 else total - history_rows;
        const index = first_visible + offset;
        if (index >= total) return "";
        return self.rendered_rows.items[index];
    }
};

fn styleUserRow(allocator: std.mem.Allocator, plain_row: []const u8, width: usize) error{OutOfMemory}![]u8 {
    const visible_cols = displayWidth(plain_row);
    const pad_cols = width -| visible_cols;
    const has_bar = std.mem.startsWith(u8, plain_row, user_bar);
    const body = if (has_bar) plain_row[user_bar.len..] else plain_row;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, user_band_bg);
    if (has_bar) {
        try out.appendSlice(allocator, user_bar_fg);
        try out.appendSlice(allocator, user_bar);
        try out.appendSlice(allocator, default_fg);
    }
    try out.appendSlice(allocator, body);
    try out.appendNTimes(allocator, ' ', pad_cols);
    try out.appendSlice(allocator, ansi_reset);
    return out.toOwnedSlice(allocator);
}

fn clipToWidth(line: []const u8, width: usize) []const u8 {
    if (width == 0) return "";
    return line[0..codeshape.nextColumnEnd(line, width)];
}

pub fn sendText(app: *App, text: []const u8) error{OutOfMemory}!void {
    for (text) |byte| app.addPendingByte(byte);
    try app.send();
}

test "renders submitted user messages in a full-width shaded band with a left bar" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "hi");

    const window = Window{ .rows = 6, .cols = 20 };
    const row = app.rowText(window, 3);
    try std.testing.expectEqualStrings("hi", app.entryText(0));
    try std.testing.expectEqual(@as(usize, 20), displayWidth(row));
    try std.testing.expect(std.mem.startsWith(u8, row, user_band_bg));
    try std.testing.expect(std.mem.indexOf(u8, row, user_bar_fg ++ user_bar ++ default_fg ++ " hi") != null);
    try std.testing.expect(std.mem.endsWith(u8, row, ansi_reset));
}

test "inserts a blank row between user message and assistant response" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "ping");
    try app.appendEntry(.assistant_prose, "pong");

    const window = Window{ .rows = 8, .cols = 24 };
    const user_row = app.rowText(window, 3);
    const gap_row = app.rowText(window, 4);
    const reply_row = app.rowText(window, 5);

    try std.testing.expect(std.mem.indexOf(u8, user_row, "ping") != null);
    try std.testing.expect(std.mem.startsWith(u8, user_row, user_band_bg));
    try std.testing.expectEqualStrings("", gap_row);
    try std.testing.expectEqualStrings("pong", reply_row);
}

test "places the separator directly above the prompt" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    const window = Window{ .rows = 6, .cols = 14 };

    try std.testing.expectEqualStrings("──────────────", app.separatorLine(window.cols));
    try std.testing.expectEqualStrings("> ", app.rowText(window, window.rows - 1));
    try std.testing.expectEqualStrings("──────────────", app.rowText(window, window.rows - 2));
}

test "keeps submitted messages in order" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "first");
    try sendText(&app, "second");

    try std.testing.expectEqualStrings("first", app.entryText(0));
    try std.testing.expectEqualStrings("second", app.entryText(1));
}

test "hides the header when formatted rows overflow the viewport" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    const window = Window{ .rows = 8, .cols = 20 };

    for (0..5) |_| try sendText(&app, "message");

    try std.testing.expectEqualStrings("", app.rowText(window, 0));
}

test "handles small terminals and long pending input safely" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    for ("abcdefghij") |byte| app.addPendingByte(byte);

    try std.testing.expectEqualStrings("> efghij", app.pendingLine(8));
    try std.testing.expectEqualStrings(">", app.pendingLine(1));
    try std.testing.expectEqualStrings("> efghij", app.rowText(.{ .rows = 1, .cols = 8 }, 0));
    try std.testing.expectEqualStrings("────────", app.rowText(.{ .rows = 2, .cols = 8 }, 0));
    try std.testing.expectEqualStrings("> efghij", app.rowText(.{ .rows = 2, .cols = 8 }, 1));
}

test "replays stored answer at a narrower width without mutating original text" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    const original =
        \\The agent records the command before it starts the shell because replay needs the original decision.
        \\
        \\```bash
        \\  echo "keep"
        \\```
    ;
    try app.appendEntry(.assistant_prose, original);

    const wide = Window{ .rows = 12, .cols = 80 };
    try app.prepareLayout(wide.cols);
    const r3 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(wide, 3));
    defer std.testing.allocator.free(r3);
    const r4 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(wide, 4));
    defer std.testing.allocator.free(r4);
    const r5 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(wide, 5));
    defer std.testing.allocator.free(r5);

    try std.testing.expectEqualStrings("The agent records the command", r3);
    try std.testing.expectEqualStrings("│ before it starts the shell", r4);
    try std.testing.expectEqualStrings("│ │ because replay needs the original decision.", r5);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(wide, 4), codeshape.palette.guide ++ "│ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(wide, 4), codeshape.palette.keyword ++ "before") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(wide, 5), codeshape.palette.keyword ++ "because") != null);
    try std.testing.expectEqualStrings("  echo \"keep\"", app.rowText(wide, 8));

    const narrow = Window{ .rows = 14, .cols = 32 };
    try app.prepareLayout(narrow.cols);
    for (0..narrow.rows) |row| {
        try std.testing.expect(displayWidth(app.rowText(narrow, row)) <= narrow.cols);
    }

    var found_literal = false;
    for (0..narrow.rows) |row| {
        if (std.mem.eql(u8, app.rowText(narrow, row), "  echo \"keep\"")) {
            found_literal = true;
        }
    }
    try std.testing.expect(found_literal);
    try std.testing.expectEqualStrings(original, app.entryText(0));
}

test "renders animated working indicator inside top separator line at exact column width" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    const window = Window{ .rows = 6, .cols = 30 };
    app.setBusy(true);

    const frame0 = app.rowText(window, window.rows - 2);
    try std.testing.expectEqual(@as(usize, 30), displayWidth(frame0));
    try std.testing.expect(std.mem.indexOf(u8, frame0, "⠋ Working") != null);
    try std.testing.expectEqualStrings("> ", app.rowText(window, window.rows - 1));

    app.advanceSpinner();
    const frame1 = app.rowText(window, window.rows - 2);
    try std.testing.expectEqual(@as(usize, 30), displayWidth(frame1));
    try std.testing.expect(std.mem.indexOf(u8, frame1, "⠙ Working") != null);

    try std.testing.expectEqual(@as(usize, 8), displayWidth(app.separatorLine(8)));

    app.setBusy(false);
    try std.testing.expectEqualStrings("──────────────────────────────", app.rowText(window, window.rows - 2));
}

test "preserves nested block quote structure across narrow and wide resizes and copies original markdown" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    const quotation =
        \\> > First line with break  
        \\> > The agent records the command before it starts the shell because replay needs the original decision.
        \\> >
        \\> > ```bash
        \\> >     echo "nested"
        \\> > ```
    ;
    try app.appendEntry(.assistant_prose, quotation);

    const wide = Window{ .rows = 16, .cols = 80 };
    try app.prepareLayout(wide.cols);
    const copied_before = app.copyEntry(0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(quotation, copied_before);

    const narrow = Window{ .rows = 18, .cols = 34 };
    try app.prepareLayout(narrow.cols);
    var found_narrow_code = false;
    for (0..narrow.rows - 2) |row| {
        const text = app.rowText(narrow, row);
        try std.testing.expect(displayWidth(text) <= narrow.cols);
        const plain = try codeshape.stripAnsi(std.testing.allocator, text);
        defer std.testing.allocator.free(plain);
        if (std.mem.eql(u8, plain, "│ │     echo \"nested\"")) {
            found_narrow_code = true;
        }
    }
    try std.testing.expect(found_narrow_code);

    const copied_after_narrow = app.copyEntry(0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(quotation, copied_after_narrow);

    try app.prepareLayout(wide.cols);
    var found_explicit_break_first_line = false;
    for (0..wide.rows - 2) |row| {
        const plain = try codeshape.stripAnsi(std.testing.allocator, app.rowText(wide, row));
        defer std.testing.allocator.free(plain);
        if (std.mem.eql(u8, plain, "│ │ First line with break")) {
            found_explicit_break_first_line = true;
        }
    }
    try std.testing.expect(found_explicit_break_first_line);
    try std.testing.expectEqualStrings(quotation, app.copyLatest().?);
}
