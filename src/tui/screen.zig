const side_rail = @import("side_rail.zig");
const kitty = @import("kitty.zig");
const std = @import("std");
const app_mod = @import("app.zig");
const codeshape = @import("../codeshape/codeshape.zig");
const metrics = @import("../metrics.zig");

const App = app_mod.App;
const Window = app_mod.Window;

pub const ansi = struct {
    pub const enter_alt_screen = "\x1b[?1049h";
    pub const leave_alt_screen = "\x1b[?1049l";
    pub const enable_focus = "\x1b[?1004h";
    pub const disable_focus = "\x1b[?1004l";
    pub const enable_mouse = "\x1b[?1000h\x1b[?1002h\x1b[?1006h";
    pub const disable_mouse = "\x1b[?1006l\x1b[?1002l\x1b[?1000l";
    pub const enable_bracketed_paste = "\x1b[?2004h";
    pub const disable_bracketed_paste = "\x1b[?2004l";
    pub const enable_in_band_resize = "\x1b[?2048h";
    pub const disable_in_band_resize = "\x1b[?2048l";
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

fn nextPow2Capacity(needed: usize) usize {
    const floor = @max(needed, 64);
    return std.math.ceilPowerOfTwo(usize, floor) catch floor;
}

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
        if (text.len > self.bytes.capacity) {
            try self.bytes.ensureTotalCapacityPrecise(allocator, nextPow2Capacity(text.len));
        }
        self.bytes.appendSliceAssumeCapacity(text);
        self.valid = true;
    }
};

const max_uploaded_images: usize = 32;

const ImageKey = struct {
    entry_revision: u64,
    image_index: usize,

    fn eql(self: ImageKey, other: ImageKey) bool {
        return self.entry_revision == other.entry_revision and self.image_index == other.image_index;
    }
};

const UploadedImage = struct {
    id: u32,
    key: ImageKey,
    last_used_frame: u64,
};

const Placement = struct {
    id: u32 = 0,
    key: ImageKey,
    row: usize,
    col: usize,
    size: kitty.Size,
};

pub const CursorMode = union(enum) {
    unknown,
    hidden,
    visible: CursorPosition,

    pub fn isKnown(self: CursorMode) bool {
        return self != .unknown;
    }

    pub fn isHidden(self: CursorMode) bool {
        return self == .hidden;
    }

    pub fn eql(self: CursorMode, other: CursorMode) bool {
        return switch (self) {
            .unknown => other == .unknown,
            .hidden => other == .hidden,
            .visible => |a| switch (other) {
                .visible => |b| a.eql(b),
                else => false,
            },
        };
    }
};

pub const Screen = struct {
    allocator: std.mem.Allocator,
    cached_rows: std.ArrayList(CachedRow) = .empty,
    frame_buffer: std.ArrayList(u8) = .empty,
    needs_clear: bool = true,
    cursor_mode: CursorMode = .unknown,
    last_window: ?Window = null,
    last_geom: ?app_mod.FrameGeometry = null,
    last_state_key: ?app_mod.FrameStateKey = null,
    last_spinner_revision: u64 = 0,
    uploaded_images: std.ArrayList(UploadedImage) = .empty,
    placements: std.ArrayList(Placement) = .empty,
    image_frame_seq: u64 = 0,
    next_image_id: u32 = 0x51000000,

    pub fn init(allocator: std.mem.Allocator) Screen {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Screen) void {
        for (self.cached_rows.items) |*row| {
            row.deinit(self.allocator);
        }
        self.cached_rows.deinit(self.allocator);
        self.frame_buffer.deinit(self.allocator);
        self.uploaded_images.deinit(self.allocator);
        self.placements.deinit(self.allocator);
    }

    pub fn invalidate(self: *Screen) void {
        self.needs_clear = true;
        for (self.cached_rows.items) |*row| {
            row.valid = false;
        }
        self.cursor_mode = .unknown;
        self.last_window = null;
        self.last_geom = null;
        self.last_state_key = null;
    }

    pub fn prepareResize(self: *Screen, io: std.Io) void {
        self.clearImages(io) catch {};
        writeStdout(io, ansi.hide_cursor) catch {};
        self.invalidate();
    }

    pub fn clearImages(self: *Screen, io: std.Io) !void {
        try self.clearImagesWithWriter(io, writeStdout);
    }

    fn clearImagesWithWriter(
        self: *Screen,
        writer_ctx: anytype,
        comptime writeFn: fn (@TypeOf(writer_ctx), []const u8) anyerror!void,
    ) !void {
        self.frame_buffer.clearRetainingCapacity();
        for (self.uploaded_images.items) |uploaded| {
            try kitty.appendDelete(&self.frame_buffer, self.allocator, uploaded.id);
        }
        try writeFn(writer_ctx, self.frame_buffer.items);
        self.placements.clearRetainingCapacity();
        self.uploaded_images.clearRetainingCapacity();
        self.invalidate();
    }

    pub fn render(self: *Screen, io: std.Io, app: *App, window: Window) !void {
        try self.renderWithWriter(app, window, io, writeStdout);
    }

    fn renderWithWriter(
        self: *Screen,
        app: *App,
        window: Window,
        writer_ctx: anytype,
        comptime writeFn: fn (@TypeOf(writer_ctx), []const u8) anyerror!void,
    ) !void {
        const frame = try self.renderFrame(app, window);
        errdefer {
            writeFn(writer_ctx, ansi.end_sync_update ++ ansi.show_cursor) catch {};
            self.clearImagesWithWriter(writer_ctx, writeFn) catch {};
            self.invalidate();
        }
        try writeFn(writer_ctx, frame);
    }

    pub fn renderFrame(self: *Screen, app: *App, window: Window) ![]const u8 {
        errdefer self.invalidate();
        self.frame_buffer.clearRetainingCapacity();

        const current_key = app.frameStateKey();
        if (!self.needs_clear and
            self.cursor_mode.isKnown() and
            self.last_window != null and std.meta.eql(self.last_window.?, window) and
            self.last_state_key != null and std.meta.eql(self.last_state_key.?, current_key) and
            self.last_geom != null and
            app.rendered_entry_count == app.entries.items.len and
            app.workProjectionCurrent() and
            !app.activeThreadNeedsLayout(window.cols) and
            self.cursor_mode.isHidden() == app.shouldHideCursor() and
            (app.hasActiveThread() or app.rendered_width == @max(window.cols -| app.workDock(window.cols).chatOffset(), 1)) and
            !app.needs_full_layout)
        {
            if (app.spinner_revision == self.last_spinner_revision) {
                return self.frame_buffer.items;
            }
            const geom = self.last_geom.?;
            self.last_spinner_revision = app.spinner_revision;
            const sep_row = geom.layout.separator_row orelse return self.frame_buffer.items;
            if (sep_row < self.cached_rows.items.len) {
                metrics.recordRowVisited();
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const rail = side_rail.View.init(geom.dock.mode, window.rows, app.work_projection, app.railContext());
                const text = if (app.hasOverlay()) app.rowTextInFrame(geom, sep_row) else app.separatorLineInFrame(geom);
                const composed = try compositeRow(arena.allocator(), app, geom, rail, sep_row, text);
                const cached = &self.cached_rows.items[sep_row];
                if (!cached.matches(composed)) {
                    var frame_started = false;
                    try self.beginFrame(&frame_started);
                    try appendRow(self.allocator, &self.frame_buffer, sep_row, composed, window.cols);
                    try cached.store(self.allocator, composed);
                    try self.finishFrameCursor(self.cursor_mode);
                }
                return self.frame_buffer.items;
            }
        }

        try app.prepareLayout(window.cols);
        try self.syncRowCapacity(window.rows);

        const geom = app.frameGeometry(window);
        const target_cursor = promptCursorPositionInFrame(app, geom);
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

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const rail = side_rail.View.init(geom.dock.mode, window.rows, app.work_projection, app.railContext());
        for (0..window.rows) |row_index| {
            _ = arena.reset(.retain_capacity);
            metrics.recordRowVisited();
            const text = try compositeRow(arena.allocator(), app, geom, rail, row_index, app.rowTextInFrame(geom, row_index));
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

        try self.updateImages(app, geom, cleared_screen, &frame_started);

        self.last_window = window;
        self.last_geom = geom;
        self.last_state_key = app.frameStateKey();
        self.last_spinner_revision = app.spinner_revision;

        const target_mode: CursorMode = if (app.shouldHideCursor()) .hidden else .{ .visible = target_cursor };
        const cursor_changed = !self.cursor_mode.eql(target_mode);
        if (!frame_started and !cursor_changed) {
            return self.frame_buffer.items;
        }

        try self.beginFrame(&frame_started);
        try self.finishFrameCursor(target_mode);
        self.cursor_mode = target_mode;

        return self.frame_buffer.items;
    }

    fn finishFrameCursor(self: *Screen, mode: CursorMode) !void {
        switch (mode) {
            .hidden => try self.frame_buffer.appendSlice(self.allocator, ansi.end_sync_update),
            .visible => |pos| {
                try appendCursorMove(self.allocator, &self.frame_buffer, pos);
                try self.frame_buffer.appendSlice(self.allocator, ansi.show_cursor ++ ansi.end_sync_update);
            },
            .unknown => unreachable,
        }
    }

    fn updateImages(self: *Screen, app: *const App, geom: app_mod.FrameGeometry, redraw_all: bool, frame_started: *bool) !void {
        if (!app.inline_images and self.placements.items.len == 0 and self.uploaded_images.items.len == 0) return;

        const Action = enum { keep, place, upload };
        const PendingPlacement = struct {
            placement: Placement,
            action: Action,
        };

        var next_uploaded: std.ArrayList(UploadedImage) = .empty;
        defer next_uploaded.deinit(self.allocator);
        try next_uploaded.appendSlice(self.allocator, self.uploaded_images.items);

        const frame_seq = self.image_frame_seq + 1;
        var next_image_id = self.next_image_id;

        var idx: usize = 0;
        while (idx < next_uploaded.items.len) {
            const uploaded = next_uploaded.items[idx];
            if (!app.inline_images or !app.hasImage(uploaded.key.entry_revision, uploaded.key.image_index)) {
                try self.beginFrame(frame_started);
                try kitty.appendDelete(&self.frame_buffer, self.allocator, uploaded.id);
                _ = next_uploaded.swapRemove(idx);
            } else {
                idx += 1;
            }
        }

        var pending: std.ArrayList(PendingPlacement) = .empty;
        defer pending.deinit(self.allocator);
        var next_placements: std.ArrayList(Placement) = .empty;
        defer next_placements.deinit(self.allocator);

        for (0..geom.window.rows) |row| {
            const preview = app.inlineImageAt(geom, row) orelse continue;
            const key: ImageKey = .{
                .entry_revision = preview.entry_revision,
                .image_index = preview.index,
            };
            const col = kitty.inlineImageColumn(geom.dock.chatOffset());

            var uploaded_id: ?u32 = null;
            for (next_uploaded.items) |*uploaded| {
                if (uploaded.key.eql(key)) {
                    uploaded.last_used_frame = frame_seq;
                    uploaded_id = uploaded.id;
                    break;
                }
            }

            var action: Action = .upload;
            const id = if (uploaded_id) |existing_id| blk: {
                action = .place;
                if (!redraw_all) {
                    for (self.placements.items) |old| {
                        if (old.id == existing_id and old.row == row and old.col == col and std.meta.eql(old.size, preview.size)) {
                            action = .keep;
                            break;
                        }
                    }
                }
                break :blk existing_id;
            } else blk: {
                const fresh_id = next_image_id;
                next_image_id = @max(next_image_id +% 1, 1);
                try next_uploaded.append(self.allocator, .{
                    .id = fresh_id,
                    .key = key,
                    .last_used_frame = frame_seq,
                });
                break :blk fresh_id;
            };

            const placement: Placement = .{
                .id = id,
                .key = key,
                .row = row,
                .col = col,
                .size = preview.size,
            };
            try pending.append(self.allocator, .{ .placement = placement, .action = action });
            try next_placements.append(self.allocator, placement);
        }

        for (self.placements.items) |old| {
            var still_uploaded = false;
            for (next_uploaded.items) |uploaded| {
                if (uploaded.id == old.id) {
                    still_uploaded = true;
                    break;
                }
            }
            if (!still_uploaded) continue;

            var kept = false;
            for (pending.items) |item| {
                if (item.placement.id == old.id and item.action == .keep) {
                    kept = true;
                    break;
                }
            }
            if (!kept) {
                try self.beginFrame(frame_started);
                try kitty.appendDeletePlacement(&self.frame_buffer, self.allocator, old.id);
            }
        }

        while (next_uploaded.items.len > max_uploaded_images) {
            var victim_index: ?usize = null;
            for (next_uploaded.items, 0..) |uploaded, i| {
                if (uploaded.last_used_frame == frame_seq) continue;
                if (victim_index == null or uploaded.last_used_frame < next_uploaded.items[victim_index.?].last_used_frame) {
                    victim_index = i;
                }
            }
            const evict_idx = victim_index orelse break;
            const victim = next_uploaded.swapRemove(evict_idx);
            try self.beginFrame(frame_started);
            try kitty.appendDelete(&self.frame_buffer, self.allocator, victim.id);
        }

        for (pending.items) |item| {
            switch (item.action) {
                .keep => {},
                .place => {
                    try self.beginFrame(frame_started);
                    try appendCursorMove(self.allocator, &self.frame_buffer, .{ .row = item.placement.row + 1, .col = item.placement.col });
                    try kitty.appendPlace(&self.frame_buffer, self.allocator, item.placement.id, item.placement.size);
                },
                .upload => {
                    const preview = app.inlineImageAt(geom, item.placement.row).?;
                    try self.beginFrame(frame_started);
                    try appendCursorMove(self.allocator, &self.frame_buffer, .{ .row = item.placement.row + 1, .col = item.placement.col });
                    try kitty.appendPng(&self.frame_buffer, self.allocator, item.placement.id, item.placement.size, preview.attachment.bytes);
                },
            }
        }

        try self.frame_buffer.ensureUnusedCapacity(self.allocator, 128);
        std.mem.swap(std.ArrayList(Placement), &self.placements, &next_placements);
        std.mem.swap(std.ArrayList(UploadedImage), &self.uploaded_images, &next_uploaded);
        self.next_image_id = next_image_id;
        self.image_frame_seq = frame_seq;
    }

    fn beginFrame(self: *Screen, started: *bool) error{OutOfMemory}!void {
        if (started.*) return;
        if (self.frame_buffer.capacity < 4096) {
            try self.frame_buffer.ensureTotalCapacityPrecise(self.allocator, 4096);
        }
        try self.frame_buffer.appendSlice(self.allocator, ansi.begin_sync_update ++ ansi.hide_cursor);
        started.* = true;
    }

    fn syncRowCapacity(self: *Screen, row_count: usize) error{OutOfMemory}!void {
        if (row_count < self.cached_rows.items.len) {
            for (self.cached_rows.items[row_count..]) |*row| {
                row.valid = false;
            }
            return;
        }
        if (row_count > self.cached_rows.capacity) {
            try self.cached_rows.ensureTotalCapacityPrecise(self.allocator, nextPow2Capacity(row_count));
        }
        while (self.cached_rows.items.len < row_count) {
            self.cached_rows.appendAssumeCapacity(.{});
        }
    }
};

pub fn enterAltScreen(io: std.Io) !void {
    try writeStdout(io, ansi.enter_alt_screen ++ ansi.enable_mouse ++ ansi.enable_focus ++ ansi.enable_bracketed_paste ++ ansi.enable_in_band_resize);
}

const alt_screen_teardown = ansi.end_sync_update ++ ansi.disable_in_band_resize ++ ansi.disable_bracketed_paste ++ ansi.disable_focus ++ ansi.disable_mouse ++ ansi.show_cursor ++ ansi.leave_alt_screen;

pub fn suspendAltScreen(io: std.Io) !void {
    try writeStdout(io, alt_screen_teardown);
}

pub fn resumeAltScreen(io: std.Io) !void {
    try writeStdout(io, ansi.enter_alt_screen ++ ansi.enable_mouse ++ ansi.enable_focus ++ ansi.enable_bracketed_paste ++ ansi.enable_in_band_resize);
}

pub fn leaveAltScreenAndPrintViewport(io: std.Io, app: *App, window: Window) !void {
    try writeStdout(io, alt_screen_teardown);

    try app.prepareLayout(window.cols);
    const geom = app.frameGeometry(window);
    const rail = side_rail.View.init(geom.dock.mode, window.rows, app.work_projection, app.railContext());
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    for (0..window.rows) |row| {
        _ = arena.reset(.retain_capacity);
        const line = try compositeRow(arena.allocator(), app, geom, rail, row, app.rowTextInFrame(geom, row));
        try writeStdout(io, line);
        if (codeshape.hasUnclosedHyperlink(line)) {
            try writeStdout(io, "\x1b]8;;\x1b\\");
        }
        try writeStdout(io, "\r\n");
    }
}

pub fn writeStdout(io: std.Io, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    const stdout = std.Io.File.stdout();

    var written: usize = 0;
    while (written < bytes.len) {
        const count = try stdout.writeStreaming(io, &.{}, &.{bytes[written..]}, 1);
        if (count == 0) return error.WriteFailed;
        written += count;
    }
}

fn promptCursorPositionInFrame(app: *App, geom: app_mod.FrameGeometry) CursorPosition {
    const pos = app.promptCursorPosInFrame(geom);
    return .{
        .row = pos.row,
        .col = pos.col + geom.dock.chatOffset(),
    };
}

fn appendCursorMove(allocator: std.mem.Allocator, out: *std.ArrayList(u8), pos: CursorPosition) !void {
    var buf: [32]u8 = undefined;
    const seq = try std.fmt.bufPrint(&buf, "\x1b[{d};{d}H", .{ pos.row, pos.col });
    try out.appendSlice(allocator, seq);
}

fn compositeRow(allocator: std.mem.Allocator, app: *const App, geom: app_mod.FrameGeometry, rail: side_rail.View, row: usize, chat: []const u8) ![]const u8 {
    if (geom.dock.cols == 0) return chat;
    const left = try side_rail.renderRow(allocator, rail.rowAt(app.rail, row), geom.dock.cols, app.rail.selected, app.color, app.work_wall_ms);
    var out: std.ArrayList(u8) = .empty;
    const used = try appendPaneCells(allocator, &out, left, geom.dock.cols);
    try out.appendNTimes(allocator, ' ', geom.dock.cols - used);
    const divider = if (!app.color)
        "│"
    else if (app.rail.resizing)
        codeshape.palette.entity ++ "│\x1b[0m"
    else
        "\x1b[2m│\x1b[0m";
    try out.appendSlice(allocator, divider);
    _ = try appendPaneCells(allocator, &out, chat, geom.window.cols);
    return out.items;
}

fn appendPaneCells(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, cols: usize) !usize {
    var index: usize = 0;
    var used: usize = 0;
    var styled = false;
    var hyperlink = false;
    while (index < text.len) {
        const esc_len = codeshape.escapeSequenceLen(text, index);
        if (esc_len != 0) {
            const seq = text[index .. index + esc_len];
            index += esc_len;
            const osc = paneHyperlink(seq);
            if (osc != .none) {
                hyperlink = osc == .open;
                try out.appendSlice(allocator, seq);
            } else if (paneSgr(seq)) {
                styled = !std.mem.eql(u8, seq, "\x1b[0m");
                try out.appendSlice(allocator, seq);
            }
            continue;
        }
        if (text[index] < 0x20 or text[index] == 0x7f) {
            index += 1;
            continue;
        }
        const grapheme = codeshape.nextGrapheme(text, index);
        if (grapheme.width > cols - used) break;
        const bytes = text[index .. index + grapheme.len];
        index += grapheme.len;
        if (grapheme.width == 0) continue;
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            try out.append(allocator, '?');
        } else if (bytes.len == 2 and bytes[0] == 0xc2 and bytes[1] < 0xa0) {
            try out.append(allocator, ' ');
        } else {
            try out.appendSlice(allocator, bytes);
        }
        used += grapheme.width;
    }
    if (hyperlink) try out.appendSlice(allocator, "\x1b]8;;\x1b\\");
    if (styled) try out.appendSlice(allocator, "\x1b[0m");
    return used;
}

fn paneSgr(seq: []const u8) bool {
    if (!std.mem.startsWith(u8, seq, "\x1b[") or !std.mem.endsWith(u8, seq, "m")) return false;
    for (seq[2 .. seq.len - 1]) |byte| {
        if (!std.ascii.isDigit(byte) and byte != ';' and byte != ':') return false;
    }
    return true;
}

fn paneHyperlink(seq: []const u8) codeshape.Osc8Kind {
    if (!std.mem.startsWith(u8, seq, "\x1b]8;")) return .none;
    const end = if (std.mem.endsWith(u8, seq, "\x1b\\")) seq.len - 2 else if (std.mem.endsWith(u8, seq, "\x07")) seq.len - 1 else return .none;
    for (seq[4..end]) |byte| if (byte < 0x20 or byte == 0x7f) return .none;
    return codeshape.classifyOsc8(seq);
}

fn appendRow(allocator: std.mem.Allocator, out: *std.ArrayList(u8), row: usize, line: []const u8, cols: usize) !void {
    try appendCursorMove(allocator, out, .{ .row = row + 1, .col = 1 });
    const scan = codeshape.scanDisplayRow(line);
    if (scan.cols <= cols) {
        try out.appendSlice(allocator, line);
        if (scan.unclosed_osc8) {
            try out.appendSlice(allocator, "\x1b]8;;\x1b\\");
        }
        if (scan.cols < cols) {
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
            switch (codeshape.classifyOsc8(seq)) {
                .open => in_hyperlink = true,
                .close => in_hyperlink = false,
                .none => {},
            }
            index += esc_len;
            saw_ansi = true;
            continue;
        }
        const b = line[index];
        if (b < 0x80 and b != 0x1b and (index + 1 >= line.len or line[index + 1] < 0x80)) {
            const run_start = index;
            while (index < line.len) {
                const c = line[index];
                if (c >= 0x80 or c == 0x1b) break;
                if (index + 1 < line.len and line[index + 1] >= 0x80) break;
                if (c != 0) {
                    if (used_cols >= max_cols) break;
                    used_cols += 1;
                }
                index += 1;
            }
            if (index > run_start) {
                try out.appendSlice(allocator, line[run_start..index]);
            }
            if (used_cols >= max_cols and index < line.len and line[index] != 0x1b) break;
            continue;
        }
        const g = codeshape.nextGrapheme(line, index);
        if (used_cols + g.width > max_cols) break;
        try out.appendSlice(allocator, line[index .. index + g.len]);
        used_cols += g.width;
        index += g.len;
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

test "single-pass frame geometry matches row-by-row lookup and cursor across resize, scrolling, and multiline prompts" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    try app.setModelLabel("gpt-6.2-sol");
    app.setEffortLabel("high");

    for (0..25) |i| {
        const msg = try std.fmt.allocPrint(allocator, "Entry {d}: testing viewport geometry reuse across frames.", .{i});
        defer allocator.free(msg);
        try app.appendEntry(.assistant_prose, msg);
    }
    _ = app.addPendingSlice("line one\nline two with wrapping text\nline three");

    var screen = Screen.init(allocator);
    defer screen.deinit();

    const windows = [_]Window{
        .{ .rows = 12, .cols = 30 },
        .{ .rows = 20, .cols = 60 },
        .{ .rows = 8, .cols = 18 },
    };
    for (windows) |win| {
        screen.invalidate();
        _ = try screen.renderFrame(&app, win);
        const geom = app.frameGeometry(win);
        try std.testing.expectEqual(app.promptCursorPos(win), app.promptCursorPosInFrame(geom));
        for (0..win.rows) |r| {
            const expected = try allocator.dupe(u8, app.rowText(win, r));
            defer allocator.free(expected);
            const actual = app.rowTextInFrame(geom, r);
            try std.testing.expectEqualStrings(expected, actual);
        }
        _ = app.scrollBy(win, 5);
        _ = try screen.renderFrame(&app, win);
        const scrolled_geom = app.frameGeometry(win);
        for (0..win.rows) |r| {
            const expected = try allocator.dupe(u8, app.rowText(win, r));
            defer allocator.free(expected);
            const actual = app.rowTextInFrame(scrolled_geom, r);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
}

test "spinner-only render visits only the separator, matches normal frame output, and falls back on simultaneous updates" {
    const allocator = std.testing.allocator;
    const window = Window{ .rows = 12, .cols = 50 };

    var app_fast = App.init(allocator);
    defer app_fast.deinit();
    var app_ref = App.init(allocator);
    defer app_ref.deinit();

    for (0..20) |i| {
        const msg = try std.fmt.allocPrint(allocator, "line {d}: spinner test transcript entry", .{i});
        defer allocator.free(msg);
        try app_fast.appendEntry(.assistant_prose, msg);
        try app_ref.appendEntry(.assistant_prose, msg);
    }
    app_fast.setBusy(true);
    app_ref.setBusy(true);

    var screen_fast = Screen.init(allocator);
    defer screen_fast.deinit();
    var screen_ref = Screen.init(allocator);
    defer screen_ref.deinit();

    _ = try screen_fast.renderFrame(&app_fast, window);
    _ = try screen_ref.renderFrame(&app_ref, window);

    app_fast.advanceSpinner();
    app_ref.advanceSpinner();

    screen_ref.last_state_key = null;
    const ref_bytes = try allocator.dupe(u8, try screen_ref.renderFrame(&app_ref, window));
    defer allocator.free(ref_bytes);

    metrics.reset();
    metrics.enabled = true;
    defer metrics.enabled = false;
    const fast_bytes = try screen_fast.renderFrame(&app_fast, window);
    try std.testing.expectEqual(@as(u64, 1), metrics.frame_rows_visited);
    try std.testing.expectEqualStrings(ref_bytes, fast_bytes);
    try std.testing.expectEqual(screen_ref.cursor_mode, screen_fast.cursor_mode);

    metrics.reset();
    app_fast.advanceSpinner();
    _ = app_fast.scrollBy(window, -3);
    const simultaneous = try screen_fast.renderFrame(&app_fast, window);
    try std.testing.expectEqual(@as(u64, window.rows), metrics.frame_rows_visited);
    try std.testing.expect(std.mem.indexOf(u8, simultaneous, "more") != null);
}

test "closes unclosed OSC 8 hyperlinks on the fast path of appendRow and renderFrame before clear-to-eol and the next row" {
    const allocator = std.testing.allocator;
    const unclosed = "\x1b]8;;https://example.com/dangling\x1b\\click";

    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(allocator);
    try appendRow(allocator, &row_buf, 0, unclosed, 20);
    try std.testing.expect(!codeshape.hasUnclosedHyperlink(row_buf.items));
    try std.testing.expect(std.mem.endsWith(u8, row_buf.items, "\x1b]8;;\x1b\\" ++ ansi.clear_to_eol));

    var exact_buf: std.ArrayList(u8) = .empty;
    defer exact_buf.deinit(allocator);
    try appendRow(allocator, &exact_buf, 0, unclosed, 5);
    try std.testing.expect(!codeshape.hasUnclosedHyperlink(exact_buf.items));
    try std.testing.expect(std.mem.endsWith(u8, exact_buf.items, "\x1b]8;;\x1b\\"));

    var app = App.init(allocator);
    defer app.deinit();
    var screen = Screen.init(allocator);
    defer screen.deinit();

    try app.appendEntry(.literal, unclosed);
    try app.appendEntry(.literal, "plain follow-up row");

    const frame = try screen.renderFrame(&app, .{ .rows = 8, .cols = 30 });
    const link_start = std.mem.indexOf(u8, frame, unclosed) orelse return error.TestUnexpectedResult;
    const next_row_start = std.mem.indexOf(u8, frame, "plain follow-up row") orelse return error.TestUnexpectedResult;
    try std.testing.expect(link_start < next_row_start);
    const between = frame[link_start + unclosed.len .. next_row_start];
    try std.testing.expect(std.mem.startsWith(u8, between, "\x1b]8;;\x1b\\" ++ ansi.clear_to_eol));
    try std.testing.expect(!codeshape.hasUnclosedHyperlink(frame));
}

test "Screen re-renders separator when exit-armed state toggles on and off" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    var screen = Screen.init(allocator);
    defer screen.deinit();
    const window = Window{ .rows = 8, .cols = 60 };

    _ = try screen.renderFrame(&app, window);

    try std.testing.expect(app.setExitArmed(true));
    const armed_frame = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.indexOf(u8, armed_frame, "Press Ctrl+C again to exit") != null);

    const unchanged = try screen.renderFrame(&app, window);
    try std.testing.expectEqual(@as(usize, 0), unchanged.len);

    try std.testing.expect(app.setExitArmed(false));
    const cleared_frame = try screen.renderFrame(&app, window);
    try std.testing.expect(cleared_frame.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, cleared_frame, "Press Ctrl+C again to exit") == null);
}

test "retry after an allocation failure redraws the new message and draft" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var screen = Screen.init(failing.allocator());
    defer screen.deinit();

    const window = Window{ .rows = 10, .cols = 300 };
    try app_mod.sendText(&app, "old message");
    _ = try screen.renderFrame(&app, window);

    try app_mod.sendText(&app, "new message");
    const draft: [256]u8 = @splat('x');
    _ = app.addPendingSlice(&draft);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, screen.renderFrame(&app, window));

    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    const frame = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.indexOf(u8, frame, ansi.clear_screen) != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "new message") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, &draft) != null);
    try std.testing.expectEqualStrings("", try screen.renderFrame(&app, window));
}

test "scanDisplayRow computes display width and unclosed OSC 8 state in one pass" {
    const plain = "hello world";
    const s1 = codeshape.scanDisplayRow(plain);
    try std.testing.expectEqual(@as(usize, 11), s1.cols);
    try std.testing.expect(!s1.unclosed_osc8);

    const open_link = "\x1b]8;;https://example.com\x1b\\日本語link";
    const s2 = codeshape.scanDisplayRow(open_link);
    try std.testing.expectEqual(@as(usize, 10), s2.cols);
    try std.testing.expect(s2.unclosed_osc8);

    const closed_link = "\x1b]8;;https://example.com\x1b\\ok\x1b]8;;\x1b\\";
    const s3 = codeshape.scanDisplayRow(closed_link);
    try std.testing.expectEqual(@as(usize, 2), s3.cols);
    try std.testing.expect(!s3.unclosed_osc8);
}

test "Screen performs zero steady-state repaint allocations and renders exact frames across shrink and regrow" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);

    for (0..26) |i| {
        const msg = try std.fmt.allocPrint(allocator, "entry-{d:0>2}: steady repaint line", .{i});
        defer allocator.free(msg);
        try app.appendEntry(.literal, msg);
    }
    app.setBusy(true);

    var counting = std.testing.FailingAllocator.init(allocator, .{});
    var screen = Screen.init(counting.allocator());
    defer screen.deinit();

    const large = Window{ .rows = 24, .cols = 60 };
    const small = Window{ .rows = 10, .cols = 60 };

    _ = app.addPendingSlice("draft");
    _ = try screen.renderFrame(&app, large);
    _ = app.scrollBy(large, -4);
    _ = try screen.renderFrame(&app, large);
    _ = app.scrollBy(large, 4);
    _ = try screen.renderFrame(&app, large);

    const allocs_after_warmup = counting.alloc_index;

    app.advanceSpinner();
    _ = try screen.renderFrame(&app, large);
    app.addPendingByte('!');
    _ = try screen.renderFrame(&app, large);
    app.backspace();
    _ = try screen.renderFrame(&app, large);
    _ = app.scrollBy(large, -2);
    _ = try screen.renderFrame(&app, large);
    _ = app.scrollBy(large, 2);
    _ = try screen.renderFrame(&app, large);
    try std.testing.expectEqual(allocs_after_warmup, counting.alloc_index);

    screen.invalidate();
    const small_frame = try allocator.dupe(u8, try screen.renderFrame(&app, small));
    defer allocator.free(small_frame);

    const allocs_after_shrink = counting.alloc_index;

    screen.invalidate();
    const regrown_frame = try allocator.dupe(u8, try screen.renderFrame(&app, large));
    defer allocator.free(regrown_frame);

    try std.testing.expectEqual(allocs_after_shrink, counting.alloc_index);

    screen.invalidate();
    _ = try screen.renderFrame(&app, small);
    screen.invalidate();
    const second_regrown = try allocator.dupe(u8, try screen.renderFrame(&app, large));
    defer allocator.free(second_regrown);
    try std.testing.expectEqual(allocs_after_shrink, counting.alloc_index);
    try std.testing.expectEqualStrings(regrown_frame, second_regrown);

    var ref_small = Screen.init(allocator);
    defer ref_small.deinit();
    const expected_small = try ref_small.renderFrame(&app, small);
    try std.testing.expectEqualStrings(expected_small, small_frame);

    var ref_large = Screen.init(allocator);
    defer ref_large.deinit();
    const expected_large = try ref_large.renderFrame(&app, large);
    try std.testing.expectEqualStrings(expected_large, regrown_frame);
    try std.testing.expect(std.mem.indexOf(u8, regrown_frame, "entry-25: steady repaint line") != null);
    try std.testing.expect(std.mem.indexOf(u8, regrown_frame, "> draft") != null);
}

test "appendClippedAnsi clips on whole grapheme boundaries without splitting ZWJ emoji, skin tones, flags, or combining marks" {
    const allocator = std.testing.allocator;

    const family = "ab👨‍👩‍👧Z";
    var out1: std.ArrayList(u8) = .empty;
    defer out1.deinit(allocator);
    try appendClippedAnsi(allocator, &out1, family, 3);
    try std.testing.expectEqualStrings("ab" ++ ansi.clear_to_eol, out1.items);

    var out2: std.ArrayList(u8) = .empty;
    defer out2.deinit(allocator);
    try appendClippedAnsi(allocator, &out2, family, 4);
    try std.testing.expectEqualStrings("ab👨‍👩‍👧", out2.items);

    const accented = "abce\u{0301}Z";
    var out3: std.ArrayList(u8) = .empty;
    defer out3.deinit(allocator);
    try appendClippedAnsi(allocator, &out3, accented, 4);
    try std.testing.expectEqualStrings("abce\u{0301}", out3.items);

    const tone_and_flag = "a👋🏽🇺🇸Z";
    var out4: std.ArrayList(u8) = .empty;
    defer out4.deinit(allocator);
    try appendClippedAnsi(allocator, &out4, tone_and_flag, 4);
    try std.testing.expectEqualStrings("a👋🏽" ++ ansi.clear_to_eol, out4.items);

    var out5: std.ArrayList(u8) = .empty;
    defer out5.deinit(allocator);
    try appendClippedAnsi(allocator, &out5, tone_and_flag, 5);
    try std.testing.expectEqualStrings("a👋🏽🇺🇸", out5.items);
}

test "inline image placements are reused, deleted off-screen, and rebuilt when visible again" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.inline_images = true;
    var screen = Screen.init(allocator);
    defer screen.deinit();
    const window: Window = .{ .rows = 20, .cols = 60 };
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x20";
    try app.appendUserWithImages("first", &.{.{ .format = .png, .bytes = png }});
    const first = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.indexOf(u8, first, "\x1b_Ga=T,") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "[image #1 · png") != null);
    try std.testing.expectEqualStrings("", try screen.renderFrame(&app, window));
    _ = app.addPendingSlice("composer edit");
    const edited = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.indexOf(u8, edited, "\x1b_G") == null);

    const uploaded_id = screen.placements.items[0].id;
    for (0..20) |_| try app.appendEntry(.assistant_prose, "another row");
    _ = app.scrollToBottom(window);
    const scrolled = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.indexOf(u8, scrolled, "\x1b_Ga=d,d=i,") != null);
    try std.testing.expect(std.mem.indexOf(u8, scrolled, "\x1b_Ga=d,d=I,") == null);
    try std.testing.expect(std.mem.indexOf(u8, scrolled, "\x1b_Ga=T,") == null);
    _ = app.scrollToTop(window);
    const returned = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.indexOf(u8, returned, "\x1b_Ga=p,") != null);
    try std.testing.expect(std.mem.indexOf(u8, returned, "\x1b_Ga=T,") == null);
    try std.testing.expectEqual(uploaded_id, screen.placements.items[0].id);

    app.clearTranscript();
    const cleared = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\x1b_Ga=d,d=I,") != null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\x1b_Ga=T,") == null);
    try std.testing.expectEqual(@as(usize, 0), screen.uploaded_images.items.len);
}

test "Assistant Work composes three breakpoints without leaking text past either pane" {
    const allocator = std.testing.allocator;
    const store_mod = @import("../assistant/store.zig");
    var store = store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const job = try store.createJob(.{ .goal = "Trace startup", .title = "Wide 字界👋🏽 emoji title that does not fit the rail" });
    defer job.deinit(allocator);
    const running = (try store.claimNextQueued()).?;
    defer running.deinit(allocator);
    _ = try store.appendEvent(job.id, .progress, "Checking startup events");
    const question = try store.createJob(.{ .goal = "Choose one" });
    defer question.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(question.id, claimed.rev, .{ .question = "Which test should run?" });
    const done = try store.createJob(.{ .goal = "Previous outcome" });
    defer done.deinit(allocator);
    const result = try store.cancelJob(done.id);
    defer allocator.free(result);

    var app = App.init(allocator);
    defer app.deinit();
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);
    const code = "ZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZ";
    try app.appendEntry(.assistant_prose, "Chat begins here.\n\n\x60\x60\x60diff\n+" ++ code ++ "\n\x60\x60\x60");
    _ = app.addPendingSlice("Composer draft");
    var screen = Screen.init(allocator);
    defer screen.deinit();

    for ([_]usize{ 84, 104, 132 }, [_]usize{ 0, 21, 33 }) |cols, rail_cols| {
        const window = Window{ .rows = 24, .cols = cols };
        const frame = try screen.renderFrame(&app, window);
        const geom = screen.last_geom.?;
        try std.testing.expectEqual(rail_cols, geom.dock.cols);
        try std.testing.expectEqual(rail_cols == 0, geom.layout.work_row != null);
        try std.testing.expectEqual(rail_cols == 33, std.mem.find(u8, frame, "NEEDS YOU") != null);
        try std.testing.expect(std.mem.find(u8, frame, "Which test should run?") != null);
        try std.testing.expect(std.mem.find(u8, frame, "Alt+A Answer") != null);
        try std.testing.expect(std.mem.find(u8, frame, "Checking startup events") == null);
        try std.testing.expectEqual(rail_cols == 33, std.mem.find(u8, frame, "RECENT") != null);
        if (rail_cols != 0) {
            const top_plain = try codeshape.stripAnsi(allocator, screen.cached_rows.items[0].bytes.items);
            defer allocator.free(top_plain);
            try std.testing.expect(std.mem.startsWith(u8, top_plain, "▎⋔ Assistant"));
            const rule_plain = try codeshape.stripAnsi(allocator, screen.cached_rows.items[1].bytes.items);
            defer allocator.free(rule_plain);
            try std.testing.expect(std.mem.startsWith(u8, rule_plain, " ─"));
        }
        for (screen.cached_rows.items[0..window.rows]) |row| {
            const plain = try codeshape.stripAnsi(allocator, row.bytes.items);
            defer allocator.free(plain);
            try std.testing.expect(codeshape.displayWidth(plain) <= cols);
            if (rail_cols != 0) {
                const divider = std.mem.find(u8, plain, "│") orelse return error.MissingDivider;
                try std.testing.expectEqual(rail_cols, codeshape.displayWidth(plain[0..divider]));
                if (std.mem.find(u8, plain, "Chat begins here.")) |start| {
                    try std.testing.expectEqual(rail_cols + 1, codeshape.displayWidth(plain[0..start]));
                }
            }
        }
        const prompt = screen.cached_rows.items[geom.layout.prompt_start_row].bytes.items;
        try std.testing.expect(std.mem.find(u8, prompt, "Composer draft") != null);
        try std.testing.expectEqual(@as(usize, if (rail_cols == 0) 17 else rail_cols + 18), screen.cursor_mode.visible.col);
        try std.testing.expectEqualStrings("", try screen.renderFrame(&app, window));
    }
    app.rail.selected = job.numeric_id;
    _ = try store.appendEvent(job.id, .progress, "Startup trace verified");
    try std.testing.expect(app.refreshDelegations(1000));
    const updated = try screen.renderFrame(&app, .{ .cols = 132, .rows = 24 });
    try std.testing.expect(std.mem.find(u8, updated, "Startup trace verified") != null);
    const back_top = try codeshape.stripAnsi(allocator, screen.cached_rows.items[0].bytes.items);
    defer allocator.free(back_top);
    try std.testing.expect(std.mem.startsWith(u8, back_top, " ⋔ Assistant"));
    try std.testing.expect(std.mem.find(u8, back_top, "← main") != null);

    const cancelled_active = try store.cancelJob(job.id);
    defer allocator.free(cancelled_active);
    const cancelled_question = try store.cancelJob(question.id);
    defer allocator.free(cancelled_question);
    try std.testing.expect(app.refreshDelegations(1001));
    const idle = try screen.renderFrame(&app, .{ .cols = 132, .rows = 24 });
    try std.testing.expect(std.mem.find(u8, idle, "│") == null);
    try std.testing.expect(std.mem.find(u8, idle, "Chat begins here.") != null);
}

test "docked panes reject cursor motion and clip a wide grapheme before the divider" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const allocator = std.testing.allocator;
    const used = try appendPaneCells(allocator, &out, "\x1b[31mabc\x1b[1D界!", 4);
    try out.appendNTimes(allocator, ' ', 4 - used);
    try out.appendSlice(allocator, "│");
    _ = try appendPaneCells(allocator, &out, "\u{0301}\r\t\x1b[2Dchat!", 4);
    try std.testing.expectEqualStrings("\x1b[31mabc\x1b[0m │chat", out.items);
}

test "pinning and collapsing the Assistant rail rebuilds Kitty images at the new column" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setAssistantMode(true);
    app.inline_images = true;
    var screen = Screen.init(allocator);
    defer screen.deinit();
    const window: Window = .{ .rows = 20, .cols = 132 };
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x20";
    try app.appendUserWithImages("first", &.{.{ .format = .png, .bytes = png }});
    _ = try screen.renderFrame(&app, window);
    const start = screen.placements.items[0];
    try std.testing.expectEqual(@as(usize, 2), start.col);
    try std.testing.expect(app.toggleWorkRail(window));
    const pinned = try screen.renderFrame(&app, window);
    const moved = screen.placements.items[0];
    try std.testing.expectEqual(start.row, moved.row);
    try std.testing.expectEqual(@as(usize, 36), moved.col);
    try std.testing.expectEqual(start.id, moved.id);
    var command: [64]u8 = undefined;
    const placement = try std.fmt.bufPrint(&command, "\x1b[{d};36H\x1b_Ga=p,", .{moved.row + 1});
    try std.testing.expect(std.mem.find(u8, pinned, placement) != null);
    try std.testing.expect(std.mem.find(u8, pinned, "\x1b_Ga=T,") == null);
    try std.testing.expect(std.mem.find(u8, pinned, "\x1b_Ga=d,d=i,") != null);
    try std.testing.expect(app.toggleWorkRail(window));
    _ = try screen.renderFrame(&app, window);
    try std.testing.expectEqual(@as(usize, 2), screen.placements.items[0].col);
}

test "dragging the Work rail divider highlights the divider, expands rail titles, and shifts chat and cursor columns" {
    const allocator = std.testing.allocator;
    const store_mod = @import("../assistant/store.zig");
    var store = store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const long_title = "Verify live sidebar resize reveals full title";
    const job = try store.createJob(.{ .goal = "Resize test", .title = long_title });
    defer job.deinit(allocator);
    const running = (try store.claimNextQueued()).?;
    defer running.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(true);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);
    try app.appendEntry(.assistant_prose, "Chat stays right of the divider.");
    _ = app.addPendingSlice("Draft");

    var screen = Screen.init(allocator);
    defer screen.deinit();
    const window: Window = .{ .rows = 20, .cols = 132 };

    const initial = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.find(u8, initial, "\x1b[2m│\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, initial, long_title) == null);
    try std.testing.expectEqual(@as(usize, 33 + 9), screen.cursor_mode.visible.col);

    try std.testing.expect(app.handleMouseAt(window, .press, 4, 33, 1000));
    const highlighted = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.find(u8, highlighted, codeshape.palette.entity ++ "│\x1b[0m") != null);

    try std.testing.expect(app.handleMouseAt(window, .drag, 4, 64, 1020));
    const widened = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.find(u8, widened, long_title) != null);
    try std.testing.expectEqual(@as(usize, 64), screen.last_geom.?.dock.cols);
    try std.testing.expectEqual(@as(usize, 64 + 9), screen.cursor_mode.visible.col);
    for (screen.cached_rows.items[0..window.rows]) |row| {
        const plain = try codeshape.stripAnsi(allocator, row.bytes.items);
        defer allocator.free(plain);
        try std.testing.expect(codeshape.displayWidth(plain) <= window.cols);
        const divider = std.mem.find(u8, plain, "│") orelse return error.MissingDivider;
        try std.testing.expectEqual(@as(usize, 64), codeshape.displayWidth(plain[0..divider]));
        if (std.mem.find(u8, plain, "Chat stays right of the divider.")) |start| {
            try std.testing.expectEqual(@as(usize, 65), codeshape.displayWidth(plain[0..start]));
        }
    }

    try std.testing.expect(app.handleMouseAt(window, .release, 4, 64, 1050));
    const released = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.find(u8, released, "\x1b[2m│\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, released, codeshape.palette.entity ++ "│\x1b[0m") == null);

    try std.testing.expect(app.handleMouseAt(window, .press, 4, 64, 1200));
    try std.testing.expect(app.handleMouseAt(window, .release, 4, 64, 1230));
    try std.testing.expect(app.handleMouseAt(window, .press, 4, 64, 1350));
    _ = try screen.renderFrame(&app, window);
    try std.testing.expectEqual(@as(usize, 33), screen.last_geom.?.dock.cols);
    try std.testing.expectEqual(@as(usize, 33 + 9), screen.cursor_mode.visible.col);
}

test "appendClippedAnsi and appendPaneCells clip keycap emoji as 2-cell graphemes" {
    const allocator = std.testing.allocator;
    const keycap = "1\u{FE0F}\u{20E3}";
    const line = "ab" ++ keycap ++ "Z";

    var clipped3: std.ArrayList(u8) = .empty;
    defer clipped3.deinit(allocator);
    try appendClippedAnsi(allocator, &clipped3, line, 3);
    try std.testing.expectEqualStrings("ab" ++ ansi.clear_to_eol, clipped3.items);

    var clipped4: std.ArrayList(u8) = .empty;
    defer clipped4.deinit(allocator);
    try appendClippedAnsi(allocator, &clipped4, line, 4);
    try std.testing.expectEqualStrings("ab" ++ keycap, clipped4.items);

    var pane3: std.ArrayList(u8) = .empty;
    defer pane3.deinit(allocator);
    const used3 = try appendPaneCells(allocator, &pane3, line, 3);
    try std.testing.expectEqual(@as(usize, 2), used3);
    try std.testing.expectEqualStrings("ab", pane3.items);

    var pane4: std.ArrayList(u8) = .empty;
    defer pane4.deinit(allocator);
    const used4 = try appendPaneCells(allocator, &pane4, line, 4);
    try std.testing.expectEqual(@as(usize, 4), used4);
    try std.testing.expectEqualStrings("ab" ++ keycap, pane4.items);
}

test "scrolling an inline image re-places the uploaded Kitty image ID without retransmitting PNG data" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.inline_images = true;
    var screen = Screen.init(allocator);
    defer screen.deinit();

    const window: Window = .{ .rows = 16, .cols = 60 };
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x20";
    try app.appendEntry(.assistant_prose, "line 1");
    try app.appendEntry(.assistant_prose, "line 2");
    try app.appendUserWithImages("attached", &.{.{ .format = .png, .bytes = png }});
    for (0..10) |_| try app.appendEntry(.assistant_prose, "tail");

    _ = app.scrollToTop(window);
    const initial = try screen.renderFrame(&app, window);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\x1b_Ga=T,") != null);
    try std.testing.expectEqual(@as(usize, 1), screen.placements.items.len);
    const first = screen.placements.items[0];

    _ = app.scrollBy(window, 1);
    const shifted = try screen.renderFrame(&app, window);
    try std.testing.expectEqual(@as(usize, 1), screen.placements.items.len);
    const moved = screen.placements.items[0];
    try std.testing.expectEqual(first.id, moved.id);
    try std.testing.expect(moved.row != first.row);
    try std.testing.expect(std.mem.indexOf(u8, shifted, "\x1b_Ga=p,") != null);
    try std.testing.expect(std.mem.indexOf(u8, shifted, "\x1b_Ga=d,d=i,") != null);
    try std.testing.expect(std.mem.indexOf(u8, shifted, "\x1b_Ga=T,") == null);
    try std.testing.expect(std.mem.indexOf(u8, shifted, "\x1b_Ga=d,d=I,") == null);

    const Sink = struct {
        buf: std.ArrayList(u8) = .empty,
        allocator: std.mem.Allocator,
        fn write(self: *@This(), bytes: []const u8) anyerror!void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink: Sink = .{ .allocator = allocator };
    defer sink.buf.deinit(allocator);
    try screen.clearImagesWithWriter(&sink, Sink.write);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "\x1b_Ga=d,d=I,") != null);
    try std.testing.expectEqual(@as(usize, 0), screen.uploaded_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), screen.placements.items.len);
}

test "partial write error closes synchronized output and restores cursor, and alt-screen teardown closes sync mode" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    try app.appendEntry(.assistant_prose, "hello sync recovery");

    var screen = Screen.init(allocator);
    defer screen.deinit();

    const PartialFailWriter = struct {
        allocator: std.mem.Allocator,
        written: std.ArrayList(u8) = .empty,
        fail_first: bool = true,

        fn write(self: *@This(), bytes: []const u8) anyerror!void {
            if (self.fail_first) {
                self.fail_first = false;
                const partial = @min(bytes.len, 16);
                try self.written.appendSlice(self.allocator, bytes[0..partial]);
                return error.BrokenPipe;
            }
            try self.written.appendSlice(self.allocator, bytes);
        }
    };

    var writer: PartialFailWriter = .{ .allocator = allocator };
    defer writer.written.deinit(allocator);

    try std.testing.expectError(
        error.BrokenPipe,
        screen.renderWithWriter(&app, .{ .rows = 8, .cols = 40 }, &writer, PartialFailWriter.write),
    );
    try std.testing.expect(std.mem.indexOf(u8, writer.written.items, ansi.begin_sync_update) != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.written.items, ansi.end_sync_update) != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.written.items, ansi.show_cursor) != null);
    try std.testing.expect(screen.needs_clear);

    const end_sync_pos = std.mem.indexOf(u8, alt_screen_teardown, ansi.end_sync_update) orelse return error.TestUnexpectedResult;
    const leave_pos = std.mem.indexOf(u8, alt_screen_teardown, ansi.leave_alt_screen) orelse return error.TestUnexpectedResult;
    try std.testing.expect(end_sync_pos < leave_pos);
}

test "Screen spinner fast-path never emits show_cursor while cursor_mode is hidden" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    app.setBusy(true);
    app.answer_panel.focused = true;

    var screen = Screen.init(allocator);
    defer screen.deinit();

    const window = Window{ .rows = 16, .cols = 60 };
    const first = try screen.renderFrame(&app, window);
    try std.testing.expect(first.len > 0);
    try std.testing.expectEqual(CursorMode.hidden, screen.cursor_mode);
    try std.testing.expect(std.mem.indexOf(u8, first, ansi.show_cursor) == null);

    app.advanceSpinner();
    const fast = try screen.renderFrame(&app, window);
    try std.testing.expect(fast.len > 0);
    try std.testing.expectEqual(CursorMode.hidden, screen.cursor_mode);
    try std.testing.expect(std.mem.indexOf(u8, fast, ansi.show_cursor) == null);
    try std.testing.expect(std.mem.indexOf(u8, fast, ansi.end_sync_update) != null);

    app.answer_panel.focused = false;
    const shown = try screen.renderFrame(&app, window);
    try std.testing.expect(screen.cursor_mode == .visible);
    try std.testing.expect(std.mem.indexOf(u8, shown, ansi.show_cursor) != null);
}
