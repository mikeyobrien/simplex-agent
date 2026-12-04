const std = @import("std");
const app_mod = @import("app.zig");

const App = app_mod.App;
const Window = app_mod.Window;

pub const ansi = struct {
    pub const enter_alt_screen = "\x1b[?1049h";
    pub const leave_alt_screen = "\x1b[?1049l";
    pub const enable_mouse = "\x1b[?1000h\x1b[?1002h\x1b[?1006h";
    pub const disable_mouse = "\x1b[?1006l\x1b[?1002l\x1b[?1000l";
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

pub const Screen = struct {
    allocator: std.mem.Allocator,
    cached_rows: std.ArrayList([]u8) = .empty,
    row_valid: std.ArrayList(bool) = .empty,
    frame_buffer: std.ArrayList(u8) = .empty,
    needs_clear: bool = true,
    cursor: ?CursorPosition = null,

    pub fn init(allocator: std.mem.Allocator) Screen {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Screen) void {
        for (self.cached_rows.items) |row| {
            self.allocator.free(row);
        }
        self.cached_rows.deinit(self.allocator);
        self.row_valid.deinit(self.allocator);
        self.frame_buffer.deinit(self.allocator);
    }

    pub fn invalidate(self: *Screen) void {
        self.needs_clear = true;
        @memset(self.row_valid.items, false);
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
        if (!self.needsRedraw(app, window, target_cursor)) {
            return self.frame_buffer.items;
        }

        try self.frame_buffer.appendSlice(self.allocator, ansi.begin_sync_update ++ ansi.hide_cursor);

        const cleared_screen = self.needs_clear;
        if (cleared_screen) {
            try self.frame_buffer.appendSlice(self.allocator, ansi.clear_screen);
            self.needs_clear = false;
            @memset(self.row_valid.items, false);
        }

        for (0..window.rows) |row| {
            const text = app.rowText(window, row);
            const should_write = if (cleared_screen)
                text.len > 0
            else
                !self.rowMatchesCache(row, text);

            if (should_write) {
                try appendRow(self.allocator, &self.frame_buffer, row, text, window.cols);
            }
            if (cleared_screen or should_write) {
                try self.storeCachedRow(row, text);
            }
        }

        try appendCursorMove(self.allocator, &self.frame_buffer, target_cursor);
        try self.frame_buffer.appendSlice(self.allocator, ansi.show_cursor ++ ansi.end_sync_update);
        self.cursor = target_cursor;

        return self.frame_buffer.items;
    }

    fn needsRedraw(self: *const Screen, app: *App, window: Window, target_cursor: CursorPosition) bool {
        if (self.needs_clear) return true;
        if (self.cursor == null or !self.cursor.?.eql(target_cursor)) return true;

        for (0..window.rows) |row| {
            const text = app.rowText(window, row);
            if (!self.rowMatchesCache(row, text)) return true;
        }
        return false;
    }

    fn rowMatchesCache(self: *const Screen, row: usize, text: []const u8) bool {
        return self.row_valid.items[row] and std.mem.eql(u8, self.cached_rows.items[row], text);
    }

    fn syncRowCapacity(self: *Screen, row_count: usize) !void {
        while (self.cached_rows.items.len > row_count) {
            self.allocator.free(self.cached_rows.pop().?);
            _ = self.row_valid.pop();
        }
        while (self.cached_rows.items.len < row_count) {
            try self.cached_rows.append(self.allocator, &.{});
            try self.row_valid.append(self.allocator, false);
        }
    }

    fn storeCachedRow(self: *Screen, row: usize, text: []const u8) !void {
        if (self.cached_rows.items[row].len != text.len) {
            self.allocator.free(self.cached_rows.items[row]);
            self.cached_rows.items[row] = if (text.len == 0)
                &.{}
            else
                try self.allocator.dupe(u8, text);
        } else if (text.len > 0) {
            @memcpy(self.cached_rows.items[row], text);
        }
        self.row_valid.items[row] = true;
    }
};

pub fn enterAltScreen(io: std.Io) !void {
    try writeStdout(io, ansi.enter_alt_screen ++ ansi.enable_mouse);
}

pub fn leaveAltScreenAndPrintViewport(io: std.Io, app: *App, window: Window) !void {
    try writeStdout(io, ansi.disable_mouse ++ ansi.show_cursor ++ ansi.leave_alt_screen);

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
    const prompt_cols = app_mod.displayWidth(app.pendingLine(window.cols));
    return .{
        .row = window.rows,
        .col = @min(prompt_cols + 1, window.cols),
    };
}

fn appendCursorMove(allocator: std.mem.Allocator, out: *std.ArrayList(u8), pos: CursorPosition) !void {
    var buf: [32]u8 = undefined;
    const seq = try std.fmt.bufPrint(&buf, "\x1b[{d};{d}H", .{ pos.row, pos.col });
    try out.appendSlice(allocator, seq);
}

fn appendRow(allocator: std.mem.Allocator, out: *std.ArrayList(u8), row: usize, line: []const u8, cols: usize) !void {
    try appendCursorMove(allocator, out, .{ .row = row + 1, .col = 1 });
    try out.appendSlice(allocator, line);
    if (app_mod.displayWidth(line) < cols) {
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
    try std.testing.expect(std.mem.indexOf(u8, frame, "\x1b[15;3H") != null);
}
