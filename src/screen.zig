const std = @import("std");
const app_mod = @import("app.zig");
const codeshape = @import("codeshape.zig");

const App = app_mod.App;
const Window = app_mod.Window;

pub const ansi = struct {
    pub const enter_alt_screen = "\x1b[?1049h";
    pub const leave_alt_screen = "\x1b[?1049l";
    pub const enable_mouse = "\x1b[?1000h\x1b[?1002h\x1b[?1006h";
    pub const disable_mouse = "\x1b[?1006l\x1b[?1002l\x1b[?1000l";
    pub const enable_bracketed_paste = "\x1b[?2004h";
    pub const disable_bracketed_paste = "\x1b[?2004l";
    pub const begin_sync_update = "\x1b[?2026h";
    pub const end_sync_update = "\x1b[?2026l";
    pub const hide_cursor = "\x1b[?25l";
    pub const show_cursor = "\x1b[?25h";
    pub const clear_screen = "\x1b[2J\x1b[H";
    pub const clear_to_eol = "\x1b[K";
};

const CursorPosition = struct {
    row: usize = 0,
    col: usize = 0,

    fn eql(self: CursorPosition, other: CursorPosition) bool {
        return self.row == other.row and self.col == other.col;
    }
};

const CachedRow = struct {
    bytes: std.ArrayList(u8) = .empty,
    valid: bool = false,

    fn deinit(self: *CachedRow, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
    }

    fn matches(self: *const CachedRow, text: []const u8) bool {
        return self.valid and std.mem.eql(u8, self.bytes.items, text);
    }

    fn store(self: *CachedRow, allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!void {
        self.bytes.clearRetainingCapacity();
        try self.bytes.appendSlice(allocator, text);
        self.valid = true;
    }
};

pub const Screen = struct {
    allocator: std.mem.Allocator,
    cached_rows: std.ArrayList(CachedRow) = .empty,
    frame_buffer: std.ArrayList(u8) = .empty,
    needs_clear: bool = true,
    cursor: ?CursorPosition = null,

    pub fn init(allocator: std.mem.Allocator) Screen {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Screen) void {
        for (self.cached_rows.items) |*row| {
            row.deinit(self.allocator);
        }
        self.cached_rows.deinit(self.allocator);
        self.frame_buffer.deinit(self.allocator);
    }

    pub fn invalidate(self: *Screen) void {
        self.needs_clear = true;
        for (self.cached_rows.items) |*row| {
            row.valid = false;
        }
        self.cursor = null;
    }

    pub fn render(self: *Screen, io: std.Io, app: *App, window: Window) !void {
        const frame = try self.renderFrame(app, window);
        try writeStdout(io, frame);
    }

    pub fn renderFrame(self: *Screen, app: *App, window: Window) ![]const u8 {
        try app.prepareLayout(window.cols);
        try self.syncRowCapacity(window.rows);
        self.frame_buffer.clearRetainingCapacity();

        const target_cursor = promptCursorPosition(app, window);
        const cleared_screen = self.needs_clear;
        var frame_started = false;

        if (cleared_screen) {
            try self.beginFrame(&frame_started);
            try self.frame_buffer.appendSlice(self.allocator, ansi.clear_screen);
            self.needs_clear = false;
            for (self.cached_rows.items) |*row| {
                row.valid = false;
            }
        }

        for (0..window.rows) |row_index| {
            const text = app.rowText(window, row_index);
            const cached = &self.cached_rows.items[row_index];
            const should_write = if (cleared_screen)
                text.len > 0
            else
                !cached.matches(text);

            if (should_write) {
                try self.beginFrame(&frame_started);
                try appendRow(self.allocator, &self.frame_buffer, row_index, text, window.cols);
            }
            if (cleared_screen or should_write) {
                try cached.store(self.allocator, text);
            }
        }

        const cursor_changed = self.cursor == null or !self.cursor.?.eql(target_cursor);
        if (!frame_started and !cursor_changed) {
            return self.frame_buffer.items;
        }

        try self.beginFrame(&frame_started);
        try appendCursorMove(self.allocator, &self.frame_buffer, target_cursor);
        try self.frame_buffer.appendSlice(self.allocator, ansi.show_cursor ++ ansi.end_sync_update);
        self.cursor = target_cursor;

        return self.frame_buffer.items;
    }

    fn beginFrame(self: *Screen, started: *bool) error{OutOfMemory}!void {
        if (started.*) return;
        try self.frame_buffer.appendSlice(self.allocator, ansi.begin_sync_update ++ ansi.hide_cursor);
        started.* = true;
    }

    fn syncRowCapacity(self: *Screen, row_count: usize) error{OutOfMemory}!void {
        while (self.cached_rows.items.len > row_count) {
            var removed = self.cached_rows.pop().?;
            removed.deinit(self.allocator);
        }
        while (self.cached_rows.items.len < row_count) {
            try self.cached_rows.append(self.allocator, .{});
        }
    }
};

pub fn enterAltScreen(io: std.Io) !void {
    try writeStdout(io, ansi.enter_alt_screen ++ ansi.enable_mouse ++ ansi.enable_bracketed_paste);
}

pub fn leaveAltScreenAndPrintViewport(io: std.Io, app: *App, window: Window) !void {
    try writeStdout(io, ansi.disable_bracketed_paste ++ ansi.disable_mouse ++ ansi.show_cursor ++ ansi.leave_alt_screen);

    for (0..window.rows) |row| {
        try writeStdout(io, app.rowText(window, row));
        try writeStdout(io, "\r\n");
    }
}

pub fn writeStdout(io: std.Io, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    const stdout = std.Io.File.stdout();

    var written: usize = 0;
    while (written < bytes.len) {
        written += try stdout.writeStreaming(io, &.{}, &.{bytes[written..]}, 1);
    }
}

fn promptCursorPosition(app: *App, window: Window) CursorPosition {
    const pos = app.promptCursorPos(window);
    return .{
        .row = pos.row,
        .col = pos.col,
    };
}

fn appendCursorMove(allocator: std.mem.Allocator, out: *std.ArrayList(u8), pos: CursorPosition) !void {
    var buf: [32]u8 = undefined;
    const seq = try std.fmt.bufPrint(&buf, "\x1b[{d};{d}H", .{ pos.row, pos.col });
    try out.appendSlice(allocator, seq);
}

fn appendRow(allocator: std.mem.Allocator, out: *std.ArrayList(u8), row: usize, line: []const u8, cols: usize) !void {
    try appendCursorMove(allocator, out, .{ .row = row + 1, .col = 1 });
    const line_cols = app_mod.displayWidth(line);
    if (line_cols <= cols) {
        try out.appendSlice(allocator, line);
        if (line_cols < cols) {
            try out.appendSlice(allocator, ansi.clear_to_eol);
        }
        return;
    }
    try appendClippedAnsi(allocator, out, line, cols);
}

fn appendClippedAnsi(allocator: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8, max_cols: usize) !void {
    var index: usize = 0;
    var used_cols: usize = 0;
    var saw_ansi = false;
    var in_hyperlink = false;
    while (index < line.len) {
        const esc_len = codeshape.escapeSequenceLen(line, index);
        if (esc_len > 0) {
            const seq = line[index .. index + esc_len];
            try out.appendSlice(allocator, seq);
            if (std.mem.startsWith(u8, seq, "\x1b]8;;")) {
                in_hyperlink = !(std.mem.eql(u8, seq, "\x1b]8;;\x1b\\") or std.mem.eql(u8, seq, "\x1b]8;;\x07"));
            }
            index += esc_len;
            saw_ansi = true;
            continue;
        }
        const step = codeshape.utf8SequenceLen(line[index]);
        const next = @min(index + step, line.len);
        const glyph = line[index..next];
        const w = codeshape.displayWidth(glyph);
        if (used_cols + w > max_cols) break;
        try out.appendSlice(allocator, glyph);
        used_cols += w;
        index = next;
    }
    if (in_hyperlink) {
        try out.appendSlice(allocator, "\x1b]8;;\x1b\\");
    }
    if (saw_ansi) {
        try out.appendSlice(allocator, "\x1b[0m");
    }
    if (used_cols < max_cols) {
        try out.appendSlice(allocator, ansi.clear_to_eol);
    }
}

test "redraws history when new same-length entries scroll viewport" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    var screen = Screen.init(std.testing.allocator);
    defer screen.deinit();

    const window = Window{ .rows = 6, .cols = 20 };
    var buf: [16]u8 = undefined;
    for (0..70) |i| {
        const label = try std.fmt.bufPrint(&buf, "msg-{d:0>3}", .{i});
        try app_mod.sendText(&app, label);
    }
    _ = try screen.renderFrame(&app, window);

    try app_mod.sendText(&app, "msg-999");
    const frame = try screen.renderFrame(&app, window);

    try std.testing.expect(std.mem.indexOf(u8, frame, "msg-999") != null);
}

test "emits empty frame when screen state is unchanged" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    var screen = Screen.init(std.testing.allocator);
    defer screen.deinit();

    const window = Window{ .rows = 6, .cols = 20 };
    const first = try screen.renderFrame(&app, window);
    try std.testing.expect(first.len > 0);

    const second = try screen.renderFrame(&app, window);
    try std.testing.expectEqual(@as(usize, 0), second.len);
}

test "does not emit clear-to-eol after full-width rows" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    var screen = Screen.init(std.testing.allocator);
    defer screen.deinit();

    const window = Window{ .rows = 6, .cols = 20 };
    const frame = try screen.renderFrame(&app, window);

    const separator = app.separatorLine(window.cols);
    const sep_start = std.mem.indexOf(u8, frame, separator) orelse return error.TestUnexpectedResult;
    const after_separator = frame[sep_start + separator.len ..];
    try std.testing.expect(!std.mem.startsWith(u8, after_separator, ansi.clear_to_eol));
}

test "clears screen and repositions cursor on resize" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    var screen = Screen.init(std.testing.allocator);
    defer screen.deinit();

    _ = try screen.renderFrame(&app, .{ .rows = 10, .cols = 40 });
    screen.invalidate();
    const frame = try screen.renderFrame(&app, .{ .rows = 15, .cols = 30 });

    try std.testing.expect(std.mem.indexOf(u8, frame, ansi.clear_screen) != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "\x1b[14;3H") != null);
}

test "clips over-wide unbroken rows to terminal width without wrapping onto the next row" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    const wide_url = "\x1b[38;2;100;160;220mhttps://example.com/very/long/unbroken/path/file.zig\x1b[0m";
    try appendRow(std.testing.allocator, &out, 0, wide_url, 20);

    const plain = try codeshape.stripAnsi(std.testing.allocator, out.items);
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqual(@as(usize, 20), codeshape.displayWidth(plain));
    try std.testing.expectEqualStrings("https://example.com/", plain);
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\x1b[0m"));
}
