const std = @import("std");
const annotations_mod = @import("annotations.zig");
const codeshape = @import("../codeshape/codeshape.zig");
const composer_mod = @import("composer.zig");
const scroll_mod = @import("scroll.zig");
const tool_card_mod = @import("tool_card.zig");

const Composer = composer_mod.Composer;
const ScrollState = scroll_mod.ScrollState;
pub const ToolCard = tool_card_mod.ToolCard;
pub const ToolReasoningMode = tool_card_mod.ToolReasoningMode;

pub const max_line = 512;
pub const max_pending = composer_mod.max_pending;
pub const max_viewport_rows = 1024;
pub const separator_char = "─";
pub const prompt_prefix = "> ";
pub const prompt_cont_prefix = "  ";
pub const note_prompt_prefix = "note> ";
const max_prompt_rows: usize = 8;
pub const user_gutter = " ";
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
const thinking_label = "Thinking";
const working_border_style = "\x1b[2;36m";
const working_label_style = "\x1b[0;36m";
const user_band_bg = "\x1b[48;2;24;38;54m";
const placeholder_fg = "\x1b[38;2;111;111;111m";
const default_fg = "\x1b[39m";
const ansi_reset = "\x1b[0m";
const separator_buffer_capacity = max_line * separator_char.len + 160;

pub const Annotation = annotations_mod.Annotation;
pub const DragSelection = annotations_mod.DragSelection;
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
    assistant_reasoning,
    literal,
    tool_card,
};

pub const Entry = struct {
    kind: EntryKind,
    text: []u8,
    tool_card: ?ToolCard = null,
};

pub const BusyPhase = enum {
    working,
    thinking,
};

const Activity = union(enum) {
    idle,
    working: struct {
        frame: usize = 0,
        phase: BusyPhase = .working,
    },
};

pub const CursorPos = struct {
    row: usize,
    col: usize,
};

pub const Layout = struct {
    header_rows: usize,
    history_rows: usize,
    first_message_row: usize,
    separator_row: ?usize,
    prompt_start_row: usize,
    prompt_rows: usize,
    bottom_separator_row: ?usize,
};

pub const FrameStateKey = struct {
    version: u64,
    meta_revision: u64,
    entries_len: usize,
    rendered_rows_len: usize,
    needs_full_layout: bool,
    is_working: bool,
    busy_phase: ?BusyPhase,
    parked_count: usize,
    scroll: ScrollState,
    composer_revision: u64,
    selection: ?DragSelection,
    pending_annotations: usize,
};

pub const FrameGeometry = struct {
    window: Window,
    layout: Layout,
    first_visible_row: usize,
    rows_below_viewport: usize,
    composer_layout: ?composer_mod.FrameLayout = null,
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

const RenderedRow = struct {
    text: []u8,
    plain: []u8,
    entry_index: ?usize,
};

pub const MouseAction = enum {
    press,
    drag,
    release,
};

const StreamBlockCache = struct {
    entry_index: usize = 0,
    width: usize = 0,
    color: bool = true,
    layout_mode: LayoutMode = .codeshape,
    stable_text: []u8 = &.{},
    stable_rows: std.ArrayList([]u8) = .empty,
    active: bool = false,

    fn reset(self: *StreamBlockCache, allocator: std.mem.Allocator) void {
        if (self.stable_text.len > 0) allocator.free(self.stable_text);
        self.stable_text = &.{};
        for (self.stable_rows.items) |row| allocator.free(row);
        self.stable_rows.clearRetainingCapacity();
        self.active = false;
    }

    fn deinit(self: *StreamBlockCache, allocator: std.mem.Allocator) void {
        self.reset(allocator);
        self.stable_rows.deinit(allocator);
    }
};

pub const App = struct {
    const header = [_][]const u8{
        " ____  _                 _",
        "/ ___|(_)_ __ ___  _ __ | | _____  __",
        "\\___ \\| | '_ ` _ \\| '_ \\| |/ _ \\ \\/ /",
        " ___) | | | | | | | |_) | |  __/>  <",
        "|____/|_|_| |_| |_| .__/|_|\\___/_/\\_\\",
        "                  |_|",
    };
    const header_width = width: {
        var widest = 0;
        for (header) |line| widest = @max(widest, line.len);
        break :width widest;
    };
    const compact_header = "Simplex";

    allocator: std.mem.Allocator,
    separator: [separator_buffer_capacity]u8 = undefined,
    entries: std.ArrayList(Entry) = .empty,
    annotations: std.ArrayList(Annotation) = .empty,
    next_annotation_id: usize = 1,
    selection: ?DragSelection = null,
    rendered_rows: std.ArrayList(RenderedRow) = .empty,
    rendered_width: usize = 0,
    rendered_version: u64 = 0,
    rendered_entry_count: usize = 0,
    needs_full_layout: bool = true,
    last_user_start: ?usize = null,
    version: u64 = 0,
    scroll: ScrollState = .auto,
    color: bool = true,
    layout_mode: LayoutMode = .codeshape,
    tool_reasoning_mode: ToolReasoningMode = .single_line,
    tool_reasoning_lines: ?usize = null,
    show_reasoning: bool = false,
    tools_expanded: bool = false,
    tool_clock_ms: i64 = 0,
    last_tool_tick_sec: ?u64 = null,
    parked_count: usize = 0,
    model_label: ?[]u8 = null,
    effort_label: ?[]const u8 = null,
    meta_revision: u64 = 0,
    spinner_revision: u64 = 0,
    composer: Composer = .{},
    stream_cache: StreamBlockCache = .{},
    activity: Activity = .idle,
    scratch: [max_line]u8 = undefined,
    scratch_len: usize = 0,
    highlight_scratch: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) App {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *App) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.text);
            if (entry.tool_card) |card| card.deinit(self.allocator);
        }
        self.entries.deinit(self.allocator);
        for (self.annotations.items) |annotation| {
            annotation.deinit(self.allocator);
        }
        self.annotations.deinit(self.allocator);
        self.clearRenderedRows();
        self.rendered_rows.deinit(self.allocator);
        if (self.model_label) |label| self.allocator.free(label);
        self.composer.deinit(self.allocator);
        self.stream_cache.deinit(self.allocator);
        self.highlight_scratch.deinit(self.allocator);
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
        return self.composer.text();
    }

    pub fn setColor(self: *App, enabled: bool) void {
        if (self.color != enabled) {
            self.color = enabled;
            self.needs_full_layout = true;
            self.version += 1;
        }
    }

    pub fn setLayoutMode(self: *App, mode: LayoutMode) void {
        if (self.layout_mode != mode) {
            self.layout_mode = mode;
            self.needs_full_layout = true;
            self.version += 1;
        }
    }

    pub fn setToolReasoningMode(self: *App, mode: ToolReasoningMode) void {
        if (self.tool_reasoning_mode != mode) {
            self.tool_reasoning_mode = mode;
            self.needs_full_layout = true;
            self.version += 1;
        }
    }

    pub fn setToolReasoningLines(self: *App, limit: ?usize) void {
        const normalized: ?usize = if (limit) |n| (if (n > 0) n else null) else null;
        if (self.tool_reasoning_lines != normalized) {
            self.tool_reasoning_lines = normalized;
            self.needs_full_layout = true;
            self.version += 1;
        }
    }

    pub fn setShowReasoning(self: *App, show: bool) void {
        if (self.show_reasoning != show) {
            self.show_reasoning = show;
            self.needs_full_layout = true;
            self.version += 1;
        }
    }

    pub fn setBusy(self: *App, is_busy: bool) void {
        if (!is_busy) {
            self.activity = .idle;
            self.parked_count = 0;
        } else if (self.activity == .idle) {
            self.activity = .{ .working = .{} };
        }
    }

    pub fn setBusyPhase(self: *App, phase: BusyPhase) void {
        switch (self.activity) {
            .idle => {},
            .working => |*state| state.phase = phase,
        }
    }

    pub fn setParkedCount(self: *App, count: usize) void {
        self.parked_count = count;
    }

    pub fn setModelLabel(self: *App, model: ?[]const u8) error{OutOfMemory}!void {
        const next = if (model) |m| (if (m.len > 0) try self.allocator.dupe(u8, m) else null) else null;
        if (self.model_label) |old| self.allocator.free(old);
        self.model_label = next;
        self.meta_revision += 1;
    }

    pub fn setEffortLabel(self: *App, effort: ?[]const u8) void {
        self.effort_label = if (effort) |e|
            (if (e.len > 0 and !std.ascii.eqlIgnoreCase(e, "default")) e else null)
        else
            null;
        self.meta_revision += 1;
    }

    pub fn advanceSpinner(self: *App) void {
        switch (self.activity) {
            .idle => {},
            .working => |*state| {
                state.frame = (state.frame + 1) % spinner_frames.len;
                self.spinner_revision += 1;
            },
        }
    }

    pub fn frameStateKey(self: *const App) FrameStateKey {
        return .{
            .version = self.version,
            .meta_revision = self.meta_revision,
            .entries_len = self.entries.items.len,
            .rendered_rows_len = self.rendered_rows.items.len,
            .needs_full_layout = self.needs_full_layout,
            .is_working = self.activity == .working,
            .busy_phase = switch (self.activity) {
                .idle => null,
                .working => |s| s.phase,
            },
            .parked_count = self.parked_count,
            .scroll = self.scroll,
            .composer_revision = self.composer.revision,
            .selection = self.selection,
            .pending_annotations = self.pendingAnnotationCount(),
        };
    }

    pub fn separatorLineInFrame(self: *App, geom: FrameGeometry) []const u8 {
        return self.separatorLineWithScroll(geom.window.cols, geom.rows_below_viewport);
    }

    pub fn hasSelection(self: *const App) bool {
        const sel = self.selection orelse return false;
        return !sel.isCollapsed();
    }

    pub fn clearSelection(self: *App) bool {
        if (self.selection == null) return false;
        self.selection = null;
        return true;
    }

    pub fn pendingAnnotationCount(self: *const App) usize {
        var count: usize = 0;
        for (self.annotations.items) |annotation| {
            if (!annotation.submitted) count += 1;
        }
        return count;
    }

    pub fn discardPendingAnnotations(self: *App) bool {
        var removed = false;
        var index = self.annotations.items.len;
        while (index > 0) {
            index -= 1;
            if (!self.annotations.items[index].submitted) {
                const item = self.annotations.orderedRemove(index);
                item.deinit(self.allocator);
                removed = true;
            }
        }
        if (removed) {
            self.needs_full_layout = true;
            self.version += 1;
        }
        return removed;
    }

    pub fn handleMouse(self: *App, window: Window, action: MouseAction, row: usize, col: usize) bool {
        self.prepareLayout(window.cols) catch {};

        switch (action) {
            .press => {
                const layout = self.layoutFor(window);
                if (layout.separator_row) |sep_row| {
                    if (row == sep_row and self.activity == .idle and self.pendingAnnotationCount() == 0 and self.rowsBelowViewport(window) > 0) {
                        _ = self.clearSelection();
                        return self.scrollToBottom(window);
                    }
                }
                const rendered_index = self.renderedIndexAt(window, row) orelse {
                    return self.clearSelection();
                };
                const target = self.rendered_rows.items[rendered_index];
                const entry_index = target.entry_index orelse return self.clearSelection();
                const plain_cols = displayWidth(target.plain);
                if (plain_cols == 0) return self.clearSelection();
                const clamped_col = @min(col, plain_cols - 1);

                self.selection = .{
                    .entry_index = entry_index,
                    .anchor_row = rendered_index,
                    .anchor_col = clamped_col,
                    .focus_row = rendered_index,
                    .focus_col = clamped_col,
                    .dragging = true,
                };
                return true;
            },
            .drag => {
                var sel = self.selection orelse return false;
                if (!sel.dragging) return false;
                const rendered_index = self.renderedIndexAt(window, row) orelse return false;
                const target = self.rendered_rows.items[rendered_index];
                if (target.entry_index != sel.entry_index) return false;

                const plain_cols = displayWidth(target.plain);
                const clamped_col = if (plain_cols > 0) @min(col, plain_cols - 1) else 0;
                if (sel.focus_row == rendered_index and sel.focus_col == clamped_col) return false;

                sel.focus_row = rendered_index;
                sel.focus_col = clamped_col;
                self.selection = sel;
                return true;
            },
            .release => {
                var sel = self.selection orelse return false;
                if (!sel.dragging) return false;
                if (self.renderedIndexAt(window, row)) |rendered_index| {
                    const target = self.rendered_rows.items[rendered_index];
                    if (target.entry_index == sel.entry_index) {
                        const plain_cols = displayWidth(target.plain);
                        sel.focus_row = rendered_index;
                        sel.focus_col = if (plain_cols > 0) @min(col, plain_cols - 1) else 0;
                    }
                }
                sel.dragging = false;
                self.selection = sel;

                if (sel.isCollapsed()) {
                    self.selection = null;
                    return true;
                }
                const excerpt = self.extractSelectedExcerpt(self.allocator) catch null;
                if (excerpt) |text| {
                    defer self.allocator.free(text);
                    if (text.len == 0) {
                        self.selection = null;
                    }
                } else {
                    self.selection = null;
                }
                return true;
            },
        }
    }

    pub fn pinSelectionNote(self: *App) error{OutOfMemory}!bool {
        const sel = self.selection orelse return false;
        if (sel.isCollapsed()) return false;

        const expanded_note = try self.expandPendingText(self.allocator);
        defer self.allocator.free(expanded_note);
        const note_text = std.mem.trim(u8, expanded_note, " \t\r\n");
        if (note_text.len == 0) return false;

        const quote = (try self.extractSelectedExcerpt(self.allocator)) orelse return false;
        errdefer self.allocator.free(quote);
        if (quote.len == 0) {
            self.allocator.free(quote);
            return false;
        }

        const owned_note = try self.allocator.dupe(u8, note_text);
        errdefer self.allocator.free(owned_note);

        try self.annotations.append(self.allocator, .{
            .id = self.next_annotation_id,
            .entry_index = sel.entry_index,
            .quote = quote,
            .note = owned_note,
            .submitted = false,
        });
        self.next_annotation_id += 1;
        self.selection = null;
        self.clearPending();
        self.needs_full_layout = true;
        self.version += 1;
        return true;
    }

    pub fn takePendingReview(self: *App, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        if (self.pendingAnnotationCount() == 0) return null;

        const expanded = try self.expandPendingText(allocator);
        defer allocator.free(expanded);
        const prompt = try annotations_mod.formatReviewPrompt(allocator, self.annotations.items, expanded);
        errdefer allocator.free(prompt);

        for (self.annotations.items) |*annotation| {
            if (!annotation.submitted) annotation.submitted = true;
        }
        self.selection = null;
        self.clearPending();
        self.needs_full_layout = true;
        self.version += 1;
        return prompt;
    }

    fn extractSelectedExcerpt(self: *const App, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const sel = self.selection orelse return null;
        if (sel.isCollapsed()) return null;

        const bounds = sel.normalized();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var row = bounds.start_row;
        while (row <= bounds.end_row and row < self.rendered_rows.items.len) : (row += 1) {
            const rendered = self.rendered_rows.items[row];
            if (rendered.entry_index != sel.entry_index) continue;
            const plain_cols = displayWidth(rendered.plain);
            const range = sel.rangeForRow(row, plain_cols) orelse continue;

            const raw = try annotations_mod.extractVisibleColumns(allocator, rendered.plain, range.start_col, range.end_col);
            defer allocator.free(raw);

            const cleaned = annotations_mod.cleanExcerptLine(raw);
            if (cleaned.len == 0) continue;

            if (out.items.len > 0) try out.append(allocator, ' ');
            try out.appendSlice(allocator, cleaned);
        }

        if (out.items.len == 0) {
            out.deinit(allocator);
            return null;
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn prepareLayout(self: *App, width: usize) error{OutOfMemory}!void {
        const safe_width = @max(width, 1);
        if (self.rendered_width == safe_width and self.rendered_version == self.version and !self.needs_full_layout) {
            return;
        }

        const full_rebuild = self.needs_full_layout or
            self.rendered_width != safe_width or
            self.rendered_entry_count > self.entries.items.len;

        if (full_rebuild) {
            if (self.rendered_width != safe_width) {
                self.selection = null;
            }
            self.clearRenderedRows();
            self.rendered_entry_count = 0;
            self.last_user_start = null;
        }

        var entry_notes: std.ArrayList(Annotation) = .empty;
        defer entry_notes.deinit(self.allocator);

        var entry_index = self.rendered_entry_count;
        while (entry_index < self.entries.items.len) : (entry_index += 1) {
            const entry = self.entries.items[entry_index];
            if (entry.kind == .assistant_reasoning and !self.show_reasoning) continue;

            const prev_is_tool = self.rendered_rows.items.len > 0 and blk: {
                const last_entry_idx = self.rendered_rows.items[self.rendered_rows.items.len - 1].entry_index orelse break :blk false;
                break :blk self.entries.items[last_entry_idx].kind == .tool_card;
            };
            const tight_tools = prev_is_tool and entry.kind == .tool_card;
            const needs_gap = self.rendered_rows.items.len > 0 and !tight_tools;
            if (needs_gap) {
                try self.rendered_rows.append(self.allocator, .{
                    .text = try self.allocator.dupe(u8, ""),
                    .plain = try self.allocator.dupe(u8, ""),
                    .entry_index = null,
                });
            }

            if (entry.kind == .user_prose) {
                self.last_user_start = self.rendered_rows.items.len;
            }

            const base_rows = try self.formatEntry(entry_index, &self.entries.items[entry_index], safe_width);
            defer codeshape.freeRows(self.allocator, base_rows);

            entry_notes.clearRetainingCapacity();
            for (self.annotations.items) |annotation| {
                if (annotation.entry_index == entry_index) {
                    try entry_notes.append(self.allocator, annotation);
                }
            }

            const composed = try annotations_mod.composeEntryWithAnnotations(
                self.allocator,
                base_rows,
                entry_notes.items,
                safe_width,
                self.color,
            );
            errdefer {
                for (composed) |row| {
                    self.allocator.free(row.text);
                    self.allocator.free(row.plain);
                }
                self.allocator.free(composed);
            }

            try self.rendered_rows.ensureUnusedCapacity(self.allocator, composed.len);
            for (composed) |row| {
                self.rendered_rows.appendAssumeCapacity(.{
                    .text = row.text,
                    .plain = row.plain,
                    .entry_index = entry_index,
                });
            }
            self.allocator.free(composed);
        }

        self.rendered_entry_count = self.entries.items.len;
        self.rendered_width = safe_width;
        self.rendered_version = self.version;
        self.needs_full_layout = false;
    }

    fn formatEntry(self: *App, entry_index: usize, entry: *Entry, width: usize) error{OutOfMemory}![][]u8 {
        return switch (entry.kind) {
            .user_prose => self.formatUserEntry(entry.text, width),
            .assistant_prose => self.formatStreamingProse(entry_index, entry.text, width),
            .assistant_reasoning => self.formatReasoningEntry(entry.text, width),
            .literal => codeshape.formatLiteral(self.allocator, entry.text, width),
            .tool_card => tool_card_mod.renderCardMut(
                self.allocator,
                &entry.tool_card.?,
                width,
                self.color,
                self.tools_expanded,
                self.tool_clock_ms,
                self.tool_reasoning_mode,
                self.tool_reasoning_lines,
            ),
        };
    }

    fn formatStreamingProse(self: *App, entry_index: usize, text: []const u8, width: usize) error{OutOfMemory}![][]u8 {
        const stable_end = codeshape.stableMarkdownPrefixLen(text);
        if (stable_end == 0) {
            if (self.stream_cache.active and self.stream_cache.entry_index == entry_index) {
                self.stream_cache.reset(self.allocator);
            }
            return codeshape.formatProseStyled(self.allocator, text, width, .{
                .color = self.color,
                .layout = self.layout_mode,
            });
        }

        const cache_matches = self.stream_cache.active and
            self.stream_cache.entry_index == entry_index and
            self.stream_cache.width == width and
            self.stream_cache.color == self.color and
            self.stream_cache.layout_mode == self.layout_mode and
            self.stream_cache.stable_text.len <= stable_end and
            std.mem.eql(u8, text[0..self.stream_cache.stable_text.len], self.stream_cache.stable_text);

        if (!cache_matches) {
            self.stream_cache.reset(self.allocator);
            self.stream_cache.entry_index = entry_index;
            self.stream_cache.width = width;
            self.stream_cache.color = self.color;
            self.stream_cache.layout_mode = self.layout_mode;
            self.stream_cache.active = true;
        }

        const cached_len = self.stream_cache.stable_text.len;
        if (stable_end > cached_len) {
            const delta_text = text[cached_len..stable_end];
            const delta_rows = try codeshape.formatProseStyled(self.allocator, delta_text, width, .{
                .color = self.color,
                .layout = self.layout_mode,
            });
            errdefer codeshape.freeRows(self.allocator, delta_rows);

            if (delta_rows.len > 0) {
                if (self.stream_cache.stable_rows.items.len > 0) {
                    try self.stream_cache.stable_rows.append(self.allocator, try self.allocator.dupe(u8, ""));
                }
                try self.stream_cache.stable_rows.ensureUnusedCapacity(self.allocator, delta_rows.len);
                for (delta_rows) |row| {
                    self.stream_cache.stable_rows.appendAssumeCapacity(row);
                }
                self.allocator.free(delta_rows);
            } else {
                self.allocator.free(delta_rows);
            }

            const new_prefix = try self.allocator.dupe(u8, text[0..stable_end]);
            if (self.stream_cache.stable_text.len > 0) self.allocator.free(self.stream_cache.stable_text);
            self.stream_cache.stable_text = new_prefix;
        }

        const tail_text = text[self.stream_cache.stable_text.len..];
        const tail_rows = if (std.mem.trim(u8, tail_text, " \t\r\n").len > 0)
            try codeshape.formatProseStyled(self.allocator, tail_text, width, .{
                .color = self.color,
                .layout = self.layout_mode,
            })
        else
            try self.allocator.alloc([]u8, 0);
        defer codeshape.freeRows(self.allocator, tail_rows);

        const need_sep = self.stream_cache.stable_rows.items.len > 0 and tail_rows.len > 0;
        const total = self.stream_cache.stable_rows.items.len + (if (need_sep) @as(usize, 1) else 0) + tail_rows.len;
        var out = try self.allocator.alloc([]u8, total);
        var written: usize = 0;
        errdefer {
            for (out[0..written]) |r| self.allocator.free(r);
            self.allocator.free(out);
        }

        for (self.stream_cache.stable_rows.items) |row| {
            out[written] = try self.allocator.dupe(u8, row);
            written += 1;
        }
        if (need_sep) {
            out[written] = try self.allocator.dupe(u8, "");
            written += 1;
        }
        for (tail_rows) |row| {
            out[written] = try self.allocator.dupe(u8, row);
            written += 1;
        }
        return out;
    }

    fn formatReasoningEntry(self: *App, text: []const u8, width: usize) error{OutOfMemory}![][]u8 {
        if (!self.show_reasoning) return try self.allocator.alloc([]u8, 0);
        const rows = try codeshape.formatProseStyled(self.allocator, text, width, .{
            .color = self.color,
            .layout = self.layout_mode,
        });
        if (!self.color) return rows;
        errdefer codeshape.freeRows(self.allocator, rows);

        for (rows) |*row| {
            const toned = try tool_card_mod.applyReasoningTone(self.allocator, row.*);
            self.allocator.free(row.*);
            row.* = toned;
        }
        return rows;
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

    pub fn scrollBy(self: *App, window: Window, delta: isize) bool {
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        return self.scroll.jumpBy(self.rendered_rows.items.len, layout.history_rows, self.last_user_start, delta);
    }

    pub fn smoothScrollBy(self: *App, window: Window, delta: isize) bool {
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        return self.scroll.smoothBy(self.rendered_rows.items.len, layout.history_rows, self.last_user_start, delta);
    }

    pub fn scrollPage(self: *App, window: Window, down: bool) bool {
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        const step: isize = @intCast(@max(layout.history_rows / 2, 1));
        return self.smoothScrollBy(window, if (down) step else -step);
    }

    pub fn scrollToBottom(self: *App, window: Window) bool {
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        return self.scroll.jumpToBottom(self.rendered_rows.items.len, layout.history_rows, self.last_user_start);
    }

    pub fn scrollToTop(self: *App, window: Window) bool {
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        return self.scroll.jumpToTop(self.rendered_rows.items.len, layout.history_rows, self.last_user_start);
    }

    pub fn isScrolling(self: *const App) bool {
        return self.scroll.isAnimating();
    }

    pub fn stepScroll(self: *App, window: Window) bool {
        if (!self.scroll.isAnimating()) return false;
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        return self.scroll.step(self.rendered_rows.items.len, layout.history_rows);
    }

    fn firstVisibleRow(self: *const App, history_rows: usize) usize {
        return self.scroll.firstVisible(self.rendered_rows.items.len, history_rows, self.last_user_start);
    }

    pub fn rowsBelowViewport(self: *const App, window: Window) usize {
        const layout = self.layoutFor(window);
        const total = self.rendered_rows.items.len;
        const first = self.firstVisibleRow(layout.history_rows);
        return total -| (first + layout.history_rows);
    }

    pub fn rowsAboveViewport(self: *const App, window: Window) usize {
        const layout = self.layoutFor(window);
        return self.firstVisibleRow(layout.history_rows);
    }

    pub fn frameGeometry(self: *App, window: Window) FrameGeometry {
        var composer_layout: ?composer_mod.FrameLayout = null;
        const prompt_rows: usize = if (window.rows <= 3 or self.hasSelection() or self.composer.isEmpty())
            1
        else blk: {
            const avail = chatPromptAvailableCols(window.cols);
            const cap = @min(max_prompt_rows, @min(@max(window.rows / 3, 1), window.rows - 3));
            const fl = self.composer.layoutFrame(avail, cap);
            composer_layout = fl;
            break :blk fl.visible_rows;
        };

        const layout = self.layoutForWithPromptRows(window, prompt_rows);
        const first_visible = self.firstVisibleRow(layout.history_rows);
        const total = self.rendered_rows.items.len;
        const rows_below = total -| (first_visible + layout.history_rows);
        return .{
            .window = window,
            .layout = layout,
            .first_visible_row = first_visible,
            .rows_below_viewport = rows_below,
            .composer_layout = composer_layout,
        };
    }

    pub fn rowText(self: *App, window: Window, row: usize) []const u8 {
        if (window.rows == 0 or row >= window.rows) return "";
        self.prepareLayout(window.cols) catch {};
        return self.rowTextInFrame(self.frameGeometry(window), row);
    }

    pub fn rowTextInFrame(self: *App, geom: FrameGeometry, row: usize) []const u8 {
        const window = geom.window;
        if (window.rows == 0 or row >= window.rows) return "";

        const layout = geom.layout;
        if (layout.bottom_separator_row) |bottom_row| {
            if (row == bottom_row) return self.bottomSeparatorLine(window.cols);
        }
        if (row >= layout.prompt_start_row) return self.promptRowLineInFrame(geom, row - layout.prompt_start_row);
        if (layout.separator_row) |separator_row| {
            if (row == separator_row) return self.separatorLineWithScroll(window.cols, geom.rows_below_viewport);
        }
        if (row < layout.header_rows) return if (layout.header_rows == 1) compact_header else header[row];
        if (row < layout.first_message_row) return "";

        const visual_offset = row - layout.first_message_row;
        return self.visibleRenderedRowAt(geom.first_visible_row, visual_offset);
    }

    pub fn separatorLine(self: *App, width: usize) []const u8 {
        return self.separatorLineWithScroll(width, 0);
    }

    pub fn bottomSeparatorLine(self: *App, width: usize) []const u8 {
        const cols = @min(width, max_line);
        var right_buf: [128]u8 = undefined;
        const right = if (cols >= 2) self.selectRightBadge(&right_buf, cols - 2) else null;

        var line = FixedLine{ .buf = &self.separator };
        const use_border_style = self.color and (self.activity == .working or self.pendingAnnotationCount() > 0);
        if (use_border_style) line.append(working_border_style);
        if (right) |badge| {
            const badge_cols = displayWidth(badge);
            const lead = cols - (badge_cols + 3);
            line.appendRepeat(separator_char, lead);
            line.append(" ");
            if (self.color and !use_border_style) line.append(placeholder_fg);
            line.append(badge);
            if (self.color and !use_border_style) line.append(default_fg);
            line.append(" ");
            line.append(separator_char);
        } else {
            line.appendRepeat(separator_char, cols);
        }
        if (use_border_style) line.append(ansi_reset);
        return line.written();
    }

    fn separatorLineFor(self: *App, window: Window) []const u8 {
        return self.separatorLineWithScroll(
            window.cols,
            self.rowsBelowViewport(window),
        );
    }

    fn separatorLineWithScroll(self: *App, width: usize, below: usize) []const u8 {
        const cols = @min(width, max_line);
        return switch (self.activity) {
            .idle => blk: {
                const pending_notes = self.pendingAnnotationCount();
                if (pending_notes > 0) {
                    break :blk self.notesSeparatorLine(cols, pending_notes);
                }
                if (below > 0) {
                    break :blk self.scrollSeparatorLine(cols, below);
                }
                break :blk self.plainSeparatorLine(cols);
            },
            .working => |state| self.workingSeparatorLine(cols, spinner_frames[state.frame], state.phase, below),
        };
    }

    fn fitsLabeledSeparator(cols: usize, label: []const u8) bool {
        return cols >= 1 + 1 + displayWidth(label) + 1;
    }

    fn scrollSeparatorLine(self: *App, cols: usize, below: usize) []const u8 {
        var label_buf: [64]u8 = undefined;
        const full_label = std.fmt.bufPrint(&label_buf, "↓ {d} more · Esc to bottom", .{below}) catch "↓ more · Esc";
        if (fitsLabeledSeparator(cols, full_label)) {
            return self.labeledSeparatorLine(cols, full_label);
        }

        const short_label = std.fmt.bufPrint(&label_buf, "↓ {d} more · Esc", .{below}) catch "↓ more";
        if (fitsLabeledSeparator(cols, short_label)) {
            return self.labeledSeparatorLine(cols, short_label);
        }

        const compact_label = std.fmt.bufPrint(&label_buf, "↓ {d} more", .{below}) catch "↓ more";
        return self.labeledSeparatorLine(cols, compact_label);
    }

    fn labeledSeparatorLine(self: *App, cols: usize, label: []const u8) []const u8 {
        if (!fitsLabeledSeparator(cols, label)) {
            return self.plainSeparatorLine(cols);
        }
        return self.renderLabeledSeparator(cols, label, self.color);
    }

    fn selectRightBadge(self: *const App, buf: []u8, available_cols: usize) ?[]const u8 {
        const model = self.model_label orelse return null;
        if (model.len == 0) return null;

        if (self.effort_label) |effort| {
            if (effort.len > 0) {
                if (std.fmt.bufPrint(buf, "{s} · {s}", .{ model, effort })) |full| {
                    if (displayWidth(full) + 3 <= available_cols) return full;
                } else |_| {}
            }
        }

        if (displayWidth(model) + 3 <= available_cols) return model;
        return null;
    }

    fn renderLabeledSeparator(self: *App, cols: usize, label: []const u8, use_color: bool) []const u8 {
        const left_total = 1 + 1 + displayWidth(label) + 1;
        const remaining = cols - left_total;

        var line = FixedLine{ .buf = &self.separator };
        if (use_color) line.append(working_border_style);
        line.append(separator_char);
        line.append(" ");
        if (use_color) line.append(working_label_style);
        line.append(label);
        if (use_color) line.append(working_border_style);
        line.append(" ");
        line.appendRepeat(separator_char, remaining);
        if (use_color) line.append(ansi_reset);
        return line.written();
    }

    fn notesSeparatorLine(self: *App, cols: usize, note_count: usize) []const u8 {
        var label_buf: [40]u8 = undefined;
        const suffix = if (note_count == 1) "note" else "notes";
        const label = std.fmt.bufPrint(&label_buf, "{d} {s} · Enter sends", .{ note_count, suffix }) catch "notes";
        return self.labeledSeparatorLine(cols, label);
    }

    fn plainSeparatorLine(self: *App, cols: usize) []const u8 {
        var line = FixedLine{ .buf = &self.separator };
        line.appendRepeat(separator_char, cols);
        return line.written();
    }

    fn workingSeparatorLine(self: *App, cols: usize, spinner: []const u8, phase: BusyPhase, below: usize) []const u8 {
        const status_word = if (phase == .thinking) thinking_label else working_label;
        if (below > 0) {
            var label_buf: [96]u8 = undefined;
            const full_label = if (self.parked_count > 0)
                std.fmt.bufPrint(&label_buf, "{s} {s} · {d} parked · ↓ {d} more", .{ spinner, status_word, self.parked_count, below }) catch status_word
            else
                std.fmt.bufPrint(&label_buf, "{s} {s} · ↓ {d} more", .{ spinner, status_word, below }) catch status_word;
            if (fitsLabeledSeparator(cols, full_label)) {
                return self.renderLabeledSeparator(cols, full_label, true);
            }

            const short_label = std.fmt.bufPrint(&label_buf, "{s} {s} · ↓ {d} more", .{ spinner, status_word, below }) catch status_word;
            if (fitsLabeledSeparator(cols, short_label)) {
                return self.renderLabeledSeparator(cols, short_label, true);
            }
        }

        if (self.parked_count > 0) {
            var parked_buf: [64]u8 = undefined;
            const parked_label = std.fmt.bufPrint(&parked_buf, "{s} {s} · {d} parked", .{ spinner, status_word, self.parked_count }) catch status_word;
            if (fitsLabeledSeparator(cols, parked_label)) {
                return self.renderLabeledSeparator(cols, parked_label, true);
            }
        }

        var label_buf: [32]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "{s} {s}", .{ spinner, status_word }) catch status_word;
        if (!fitsLabeledSeparator(cols, label)) {
            return self.compactWorkingSeparatorLine(cols, spinner, status_word);
        }
        return self.renderLabeledSeparator(cols, label, true);
    }

    fn compactWorkingSeparatorLine(self: *App, cols: usize, spinner: []const u8, status_word: []const u8) []const u8 {
        if (cols == 0) return "";

        var line = FixedLine{ .buf = &self.separator };
        line.append(working_label_style);
        line.append(spinner);
        var used_cols: usize = 1;

        if (cols >= 2) {
            line.append(" ");
            used_cols += 1;
            const label_fit = @min(status_word.len, cols - used_cols);
            line.append(status_word[0..label_fit]);
            used_cols += label_fit;
        }

        if (used_cols < cols) {
            line.append(working_border_style);
            line.appendRepeat(separator_char, cols - used_cols);
        }

        line.append(ansi_reset);
        return line.written();
    }

    fn chatPromptAvailableCols(width: usize) usize {
        const capped = @min(@max(width, 1), max_line);
        return if (capped > prompt_prefix.len) capped - prompt_prefix.len else 1;
    }

    pub fn isChatMultiline(self: *const App, window: Window) bool {
        if (self.hasSelection() or self.composer.isEmpty()) return false;
        return self.composer.visualLineCount(chatPromptAvailableCols(window.cols)) > 1;
    }

    fn promptRowCount(self: *const App, window: Window) usize {
        if (window.rows <= 3 or self.hasSelection() or self.composer.isEmpty()) return 1;
        const avail = chatPromptAvailableCols(window.cols);
        const total = self.composer.visualLineCount(avail);
        const cap = @min(max_prompt_rows, @min(@max(window.rows / 3, 1), window.rows - 3));
        return @min(@max(total, 1), cap);
    }

    pub fn promptCursorPos(self: *App, window: Window) CursorPos {
        if (window.rows == 0) return .{ .row = 1, .col = 1 };
        return self.promptCursorPosInFrame(self.frameGeometry(window));
    }

    pub fn promptCursorPosInFrame(self: *App, geom: FrameGeometry) CursorPos {
        const window = geom.window;
        if (window.rows == 0) return .{ .row = 1, .col = 1 };
        const layout = geom.layout;
        if (self.hasSelection() or self.composer.isEmpty()) {
            return .{
                .row = layout.prompt_start_row + 1,
                .col = self.promptCursorCol(window.cols),
            };
        }

        const capped_width = @min(@max(window.cols, 1), max_line);
        const max_row = layout.prompt_start_row + layout.prompt_rows;
        if (capped_width <= prompt_prefix.len) {
            return .{ .row = max_row, .col = capped_width };
        }
        if (geom.composer_layout) |fl| {
            const rel_row = fl.cursor_line -| fl.scroll_top;
            return .{
                .row = @min(layout.prompt_start_row + rel_row + 1, max_row),
                .col = @min(prompt_prefix.len + fl.cursor_col + 1, capped_width),
            };
        }
        const avail = capped_width - prompt_prefix.len;
        const scroll_top = self.composer.syncScroll(avail, layout.prompt_rows);
        const cur = self.composer.cursorPosition(avail);
        const rel_row = cur.line -| scroll_top;
        return .{
            .row = @min(layout.prompt_start_row + rel_row + 1, max_row),
            .col = @min(prompt_prefix.len + cur.col + 1, capped_width),
        };
    }

    pub fn promptCursorCol(self: *const App, width: usize) usize {
        const prefix = if (self.hasSelection()) note_prompt_prefix else prompt_prefix;
        const capped_width = @min(@max(width, 1), max_line);
        if (capped_width <= prefix.len) return capped_width;

        const available_cols = capped_width - prefix.len;
        if (self.hasSelection() or self.composer.isEmpty()) {
            const tail = self.composer.visibleTail(available_cols);
            return @min(prefix.len + tail.cols + 1, capped_width);
        }
        const cur = self.composer.cursorPosition(available_cols);
        return @min(prefix.len + cur.col + 1, capped_width);
    }

    fn promptRowLineInFrame(self: *App, geom: FrameGeometry, offset: usize) []const u8 {
        const window = geom.window;
        if (self.hasSelection() or self.composer.isEmpty()) {
            return self.pendingLine(window.cols);
        }
        const capped_width = @min(window.cols, max_line);
        if (capped_width <= prompt_prefix.len) {
            const prefix = if (offset == 0) prompt_prefix else prompt_cont_prefix;
            return prefix[0..capped_width];
        }

        if (geom.composer_layout) |fl| {
            const vis_idx = fl.scroll_top + offset;
            const prefix = if (vis_idx == 0) prompt_prefix else prompt_cont_prefix;
            var line = FixedLine{ .buf = &self.scratch };
            line.append(prefix);
            if (offset < fl.visible_count) {
                const vis = fl.visible_lines[offset];
                line.len += self.composer.writeDisplayRange(vis.start, vis.end, line.buf[line.len..]);
            }
            self.scratch_len = line.len;
            return line.written();
        }

        const avail = capped_width - prompt_prefix.len;
        const scroll_top = self.composer.syncScroll(avail, geom.layout.prompt_rows);
        const vis_idx = scroll_top + offset;
        const prefix = if (vis_idx == 0) prompt_prefix else prompt_cont_prefix;

        var line = FixedLine{ .buf = &self.scratch };
        line.append(prefix);
        if (self.composer.visualLineAt(avail, vis_idx)) |vis| {
            line.len += self.composer.writeDisplayRange(vis.start, vis.end, line.buf[line.len..]);
        }
        self.scratch_len = line.len;
        return line.written();
    }

    pub fn pendingLine(self: *App, width: usize) []const u8 {
        const prefix = if (self.hasSelection()) note_prompt_prefix else prompt_prefix;
        const capped_width = @min(width, max_line);
        if (capped_width <= prefix.len) return prefix[0..capped_width];

        const available_cols = capped_width - prefix.len;
        var line = FixedLine{ .buf = &self.scratch };
        line.append(prefix);

        if (!self.composer.isEmpty()) {
            const tail = self.composer.visibleTail(available_cols);
            line.len += self.composer.writeDisplayTail(tail.start, line.buf[line.len..]);
        } else if (self.hasSelection()) {
            self.appendPlaceholder(&line, "Add a note…", available_cols);
        } else {
            const pending_notes = self.pendingAnnotationCount();
            if (pending_notes > 0) {
                var hint_buf: [64]u8 = undefined;
                const noun = if (pending_notes == 1) "note" else "notes";
                const hint = std.fmt.bufPrint(&hint_buf, "Enter to send {d} {s}, or add a comment…", .{ pending_notes, noun }) catch "Enter to send…";
                self.appendPlaceholder(&line, hint, available_cols);
            }
        }

        self.scratch_len = line.len;
        return line.written();
    }

    fn appendPlaceholder(self: *const App, line: *FixedLine, text: []const u8, available_cols: usize) void {
        if (available_cols == 0) return;
        const fit = text[0..codeshape.nextColumnEnd(text, available_cols)];
        if (fit.len == 0) return;
        if (self.color) line.append(placeholder_fg);
        line.append(fit);
        if (self.color) line.append(default_fg);
    }

    pub fn addPendingByte(self: *App, byte: u8) void {
        if (self.hasSelection() and byte == '\n') return;
        self.composer.addByte(self.allocator, byte);
    }

    pub fn moveCursorLeft(self: *App) bool {
        return self.composer.moveLeft();
    }

    pub fn moveCursorRight(self: *App) bool {
        return self.composer.moveRight();
    }

    pub fn moveCursorLineStart(self: *App) bool {
        return self.composer.moveLineStart();
    }

    pub fn moveCursorLineEnd(self: *App) bool {
        return self.composer.moveLineEnd();
    }

    pub fn moveCursorVertical(self: *App, window: Window, delta: isize) bool {
        if (self.hasSelection()) return false;
        return self.composer.moveVertical(chatPromptAvailableCols(window.cols), delta);
    }

    pub fn deleteForward(self: *App) bool {
        return self.composer.deleteForward(self.allocator);
    }

    pub fn deleteWordBackward(self: *App) bool {
        return self.composer.deleteWordBackward(self.allocator);
    }

    pub fn killToLineStart(self: *App) bool {
        return self.composer.killToLineStart(self.allocator);
    }

    pub fn replaceTrailingBackslashWithNewline(self: *App) bool {
        if (self.hasSelection()) return false;
        return self.composer.replaceTrailingBackslashWithNewline();
    }

    pub fn beginPaste(self: *App) void {
        self.composer.beginPaste();
    }

    pub fn finishPaste(self: *App) error{OutOfMemory}!bool {
        return self.composer.finishPaste(self.allocator);
    }

    pub fn addPastedText(self: *App, text: []const u8) error{OutOfMemory}!bool {
        return self.composer.addPastedText(self.allocator, text);
    }

    pub fn expandPendingText(self: *const App, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return self.composer.expandText(allocator);
    }

    pub fn addPendingSlice(self: *App, text: []const u8) bool {
        return self.composer.addSlice(self.allocator, text);
    }

    pub fn backspace(self: *App) void {
        self.composer.backspace(self.allocator);
    }

    pub fn clearPending(self: *App) void {
        self.composer.clear(self.allocator);
    }

    pub fn replacePendingText(self: *App, text: []const u8) void {
        self.composer.setText(self.allocator, text);
    }

    pub fn clearTranscript(self: *App) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.text);
            if (entry.tool_card) |card| card.deinit(self.allocator);
        }
        self.entries.clearRetainingCapacity();
        for (self.annotations.items) |annotation| {
            annotation.deinit(self.allocator);
        }
        self.annotations.clearRetainingCapacity();
        self.next_annotation_id = 1;
        self.selection = null;
        self.last_tool_tick_sec = null;
        self.clearRenderedRows();
        self.rendered_entry_count = 0;
        self.last_user_start = null;
        self.scroll.pinAuto();
        self.stream_cache.reset(self.allocator);
        self.needs_full_layout = true;
        self.version += 1;
    }

    pub fn toggleToolsExpanded(self: *App) bool {
        self.tools_expanded = !self.tools_expanded;
        var has_tool_card = false;
        for (self.entries.items) |entry| {
            if (entry.kind == .tool_card) {
                has_tool_card = true;
                break;
            }
        }
        if (!has_tool_card) return false;
        self.needs_full_layout = true;
        self.version += 1;
        return true;
    }

    pub fn upsertToolCard(self: *App, existing_index: ?usize, card: ToolCard) error{OutOfMemory}!usize {
        var owned_card = card;
        errdefer owned_card.deinit(self.allocator);

        const summary = try owned_card.plainSummary(self.allocator);
        errdefer self.allocator.free(summary);

        if (owned_card.state == .running) {
            self.tool_clock_ms = owned_card.started_at_ms;
            self.last_tool_tick_sec = 0;
        } else {
            self.last_tool_tick_sec = null;
        }

        if (existing_index) |index| {
            if (index < self.entries.items.len) {
                self.allocator.free(self.entries.items[index].text);
                if (self.entries.items[index].tool_card) |old_card| old_card.deinit(self.allocator);
                self.entries.items[index] = .{
                    .kind = .tool_card,
                    .text = summary,
                    .tool_card = owned_card,
                };
                self.version += 1;
                self.invalidateEntryLayout(index);
                return index;
            }
        }

        try self.entries.append(self.allocator, .{
            .kind = .tool_card,
            .text = summary,
            .tool_card = owned_card,
        });
        self.version += 1;
        return self.entries.items.len - 1;
    }

    pub fn tickToolCards(self: *App, now_ms: i64) bool {
        var running_index: ?usize = null;
        var idx = self.entries.items.len;
        while (idx > 0) {
            idx -= 1;
            const entry = self.entries.items[idx];
            if (entry.kind == .tool_card) {
                if (entry.tool_card) |card| {
                    if (card.state == .running) {
                        running_index = idx;
                        break;
                    }
                }
            }
        }
        const active_idx = running_index orelse return false;
        const card = self.entries.items[active_idx].tool_card.?;
        const elapsed_sec = card.effectiveElapsedMs(now_ms) / 1000;
        if (self.last_tool_tick_sec == elapsed_sec) return false;

        self.tool_clock_ms = now_ms;
        self.last_tool_tick_sec = elapsed_sec;
        self.version += 1;
        self.invalidateEntryLayout(active_idx);
        return true;
    }

    pub fn send(self: *App) error{OutOfMemory}!void {
        if (self.composer.isEmpty()) return;
        const expanded = try self.expandPendingText(self.allocator);
        defer self.allocator.free(expanded);
        try self.appendEntry(.user_prose, expanded);
        self.clearPending();
    }

    pub fn appendEntry(self: *App, kind: EntryKind, text: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        try self.entries.append(self.allocator, .{
            .kind = kind,
            .text = owned,
        });
        self.scroll.pinAuto();
        self.version += 1;
    }

    pub fn upsertStreamingEntry(self: *App, existing_index: ?usize, kind: EntryKind, text: []const u8) error{OutOfMemory}!usize {
        if (existing_index) |index| {
            try self.setEntryText(index, text);
            return index;
        }
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        try self.entries.append(self.allocator, .{
            .kind = kind,
            .text = owned,
        });
        self.version += 1;
        return self.entries.items.len - 1;
    }

    pub fn upsertStreamingAssistant(self: *App, existing_index: ?usize, text: []const u8) error{OutOfMemory}!usize {
        return self.upsertStreamingEntry(existing_index, .assistant_prose, text);
    }

    pub fn upsertStreamingReasoning(self: *App, existing_index: ?usize, text: []const u8) error{OutOfMemory}!usize {
        return self.upsertStreamingEntry(existing_index, .assistant_reasoning, text);
    }

    pub fn setEntryText(self: *App, index: usize, text: []const u8) error{OutOfMemory}!void {
        if (index >= self.entries.items.len) return;
        const owned = try self.allocator.dupe(u8, text);
        self.allocator.free(self.entries.items[index].text);
        self.entries.items[index].text = owned;
        self.version += 1;
        self.invalidateEntryLayout(index);
    }

    fn invalidateEntryLayout(self: *App, index: usize) void {
        if (index + 1 == self.entries.items.len and
            self.entries.items[index].kind != .user_prose and
            self.rendered_entry_count == self.entries.items.len and
            !self.needs_full_layout)
        {
            self.truncateRenderedFromEntry(index);
        } else {
            self.needs_full_layout = true;
        }
    }

    fn truncateRenderedFromEntry(self: *App, entry_index: usize) void {
        while (self.rendered_rows.items.len > 0) {
            const last = self.rendered_rows.items[self.rendered_rows.items.len - 1];
            if (last.entry_index != entry_index) break;
            const popped = self.rendered_rows.pop().?;
            self.allocator.free(popped.text);
            self.allocator.free(popped.plain);
        }
        if (entry_index > 0 and self.rendered_rows.items.len > 0) {
            const last = self.rendered_rows.items[self.rendered_rows.items.len - 1];
            if (last.entry_index == null) {
                const popped = self.rendered_rows.pop().?;
                self.allocator.free(popped.text);
                self.allocator.free(popped.plain);
            }
        }
        self.rendered_entry_count = entry_index;
    }

    fn clearRenderedRows(self: *App) void {
        for (self.rendered_rows.items) |row| {
            self.allocator.free(row.text);
            self.allocator.free(row.plain);
        }
        self.rendered_rows.clearRetainingCapacity();
    }

    fn renderedIndexAt(self: *const App, window: Window, viewport_row: usize) ?usize {
        if (window.rows == 0 or viewport_row >= window.rows) return null;
        const layout = self.layoutFor(window);
        if (viewport_row < layout.first_message_row) return null;
        if (viewport_row >= layout.header_rows + layout.history_rows) return null;

        const first_visible = self.firstVisibleRow(layout.history_rows);
        const index = first_visible + (viewport_row - layout.first_message_row);
        if (index >= self.rendered_rows.items.len) return null;
        return index;
    }

    fn layoutFor(self: *const App, window: Window) Layout {
        return self.layoutForWithPromptRows(window, self.promptRowCount(window));
    }

    fn layoutForWithPromptRows(self: *const App, window: Window, desired_prompt_rows: usize) Layout {
        const bottom_separator_row: ?usize = if (window.rows >= 3) window.rows - 1 else null;
        const prompt_end_row = bottom_separator_row orelse window.rows;
        const prompt_rows = @min(desired_prompt_rows, prompt_end_row);
        const prompt_start_row = prompt_end_row - prompt_rows;
        if (prompt_start_row == 0) {
            return .{
                .header_rows = 0,
                .history_rows = 0,
                .first_message_row = 0,
                .separator_row = null,
                .prompt_start_row = 0,
                .prompt_rows = prompt_rows,
                .bottom_separator_row = bottom_separator_row,
            };
        }

        const separator_row = prompt_start_row - 1;
        const content_rows = separator_row;
        const total_visual_rows = self.rendered_rows.items.len;
        const spare_rows = content_rows -| total_visual_rows;
        const header_rows: usize = if (window.cols >= header_width and spare_rows >= header.len)
            header.len
        else if (window.cols >= compact_header.len and spare_rows > 0)
            1
        else
            0;
        const history_rows = content_rows - header_rows;
        const visible_rows = @min(history_rows, total_visual_rows);

        return .{
            .header_rows = header_rows,
            .history_rows = history_rows,
            .first_message_row = header_rows + history_rows - visible_rows,
            .separator_row = separator_row,
            .prompt_start_row = prompt_start_row,
            .prompt_rows = prompt_rows,
            .bottom_separator_row = bottom_separator_row,
        };
    }

    fn visibleRenderedRowAt(self: *App, first_visible: usize, offset: usize) []const u8 {
        const total = self.rendered_rows.items.len;
        const index = first_visible + offset;
        if (index >= total) return "";

        const rendered = self.rendered_rows.items[index];
        if (self.selection) |sel| {
            if (!sel.isCollapsed() and rendered.entry_index == sel.entry_index) {
                const plain_cols = displayWidth(rendered.plain);
                if (sel.rangeForRow(index, plain_cols)) |range| {
                    const highlighted = annotations_mod.applyBackgroundRange(
                        self.allocator,
                        rendered.text,
                        range,
                        annotations_mod.active_selection_bg,
                    ) catch return rendered.text;
                    self.highlight_scratch.clearRetainingCapacity();
                    self.highlight_scratch.appendSlice(self.allocator, highlighted) catch {
                        self.allocator.free(highlighted);
                        return rendered.text;
                    };
                    self.allocator.free(highlighted);
                    return self.highlight_scratch.items;
                }
            }
        }
        return rendered.text;
    }
};

fn styleUserRow(allocator: std.mem.Allocator, plain_row: []const u8, width: usize) error{OutOfMemory}![]u8 {
    const visible_cols = displayWidth(plain_row);
    const pad_cols = width -| visible_cols;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, user_band_bg);
    try out.appendSlice(allocator, plain_row);
    try out.appendNTimes(allocator, ' ', pad_cols);
    try out.appendSlice(allocator, ansi_reset);
    return out.toOwnedSlice(allocator);
}

pub fn sendText(app: *App, text: []const u8) error{OutOfMemory}!void {
    for (text) |byte| app.addPendingByte(byte);
    try app.send();
}

test "renders submitted user messages in a full-width shaded band without a vertical bar" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "hi");

    const window = Window{ .rows = 6, .cols = 20 };
    const row = app.rowText(window, 2);
    try std.testing.expectEqualStrings("hi", app.entryText(0));
    try std.testing.expectEqual(@as(usize, 20), displayWidth(row));
    try std.testing.expect(std.mem.startsWith(u8, row, user_band_bg ++ " hi"));
    try std.testing.expect(std.mem.indexOf(u8, row, "▎") == null);
    try std.testing.expect(std.mem.endsWith(u8, row, ansi_reset));
}

test "inserts a blank row between user message and assistant response" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "ping");
    try app.appendEntry(.assistant_prose, "pong");

    const window = Window{ .rows = 8, .cols = 24 };
    const user_row = app.rowText(window, 2);
    const gap_row = app.rowText(window, 3);
    const reply_row = app.rowText(window, 4);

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
    try std.testing.expectEqualStrings("──────────────", app.rowText(window, window.rows - 3));
    try std.testing.expectEqualStrings("> ", app.rowText(window, window.rows - 2));
    try std.testing.expectEqualStrings("──────────────", app.rowText(window, window.rows - 1));
}

test "keeps submitted messages in order" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "first");
    try sendText(&app, "second");

    try std.testing.expectEqualStrings("first", app.entryText(0));
    try std.testing.expectEqualStrings("second", app.entryText(1));
}

test "renders the ASCII startup art when it fits and a readable title otherwise" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try std.testing.expectEqualStrings(" ____  _                 _", app.rowText(.{ .rows = 9, .cols = 37 }, 0));
    try std.testing.expectEqualStrings("                  |_|", app.rowText(.{ .rows = 9, .cols = 37 }, 5));
    try std.testing.expectEqualStrings(" ____  _                 _", app.rowText(.{ .rows = 9, .cols = 80 }, 0));
    try std.testing.expectEqualStrings("Simplex", app.rowText(.{ .rows = 9, .cols = 36 }, 0));
    try std.testing.expectEqualStrings("Simplex", app.rowText(.{ .rows = 7, .cols = 80 }, 0));
    try std.testing.expectEqualStrings("", app.rowText(.{ .rows = 9, .cols = 6 }, 0));
}

test "hides the header when formatted rows overflow the viewport" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    const window = Window{ .rows = 8, .cols = 39 };

    for (0..5) |_| try sendText(&app, "message");

    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, 0), "message") != null);
}

test "handles small terminals and wraps long pending chat input safely" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    for ("abcdefghij") |byte| app.addPendingByte(byte);

    try std.testing.expectEqualStrings("> efghij", app.pendingLine(8));
    try std.testing.expectEqualStrings(">", app.pendingLine(1));
    try std.testing.expectEqualStrings("  ghij", app.rowText(.{ .rows = 1, .cols = 8 }, 0));
    try std.testing.expectEqualStrings("────────", app.rowText(.{ .rows = 2, .cols = 8 }, 0));
    try std.testing.expectEqualStrings("  ghij", app.rowText(.{ .rows = 2, .cols = 8 }, 1));
    try std.testing.expectEqualStrings("> abcdef", app.rowText(.{ .rows = 6, .cols = 8 }, 3));
    try std.testing.expectEqualStrings("  ghij", app.rowText(.{ .rows = 6, .cols = 8 }, 4));
    try std.testing.expectEqualStrings("────────", app.rowText(.{ .rows = 6, .cols = 8 }, 5));
}

test "renders multiline UTF-8 chat input across prompt rows and backspaces whole codepoints" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try std.testing.expect(app.addPendingSlice("line 1\r\n“café”"));
    try std.testing.expectEqualStrings("line 1\n“café”", app.pendingText());
    const window = Window{ .rows = 8, .cols = 40 };
    try std.testing.expectEqualStrings("> line 1", app.rowText(window, 5));
    try std.testing.expectEqualStrings("  “café”", app.rowText(window, 6));
    try std.testing.expectEqual(@as(usize, 9), app.promptCursorCol(40));

    app.backspace();
    try std.testing.expectEqualStrings("line 1\n“café", app.pendingText());
    app.backspace();
    try std.testing.expectEqualStrings("line 1\n“caf", app.pendingText());
}

test "collapses multiline pastes into [paste #N +M lines] markers, expands on submit, and backspaces atomically" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    for ("Explain: ") |b| app.addPendingByte(b);
    app.beginPaste();
    const snippet = "line 1\r\nline 2\nline 3\nline 4";
    for (snippet) |b| app.addPendingByte(b);
    try std.testing.expect(try app.finishPaste());

    try std.testing.expectEqualStrings("Explain: [paste #1 +3 lines]", app.pendingText());
    try std.testing.expectEqualStrings("> Explain: [paste #1 +3 lines]", app.pendingLine(60));

    const expanded = try app.expandPendingText(allocator);
    defer allocator.free(expanded);
    try std.testing.expectEqualStrings("Explain: line 1\nline 2\nline 3\nline 4", expanded);

    try app.send();
    try std.testing.expectEqualStrings("Explain: line 1\nline 2\nline 3\nline 4", app.entryText(0));
    try std.testing.expectEqual(@as(usize, 0), app.pendingText().len);

    for ("Explain: ") |b| app.addPendingByte(b);
    try std.testing.expect(try app.addPastedText("a\nb"));
    try std.testing.expectEqualStrings("Explain: [paste #1 +1 line]", app.pendingText());

    app.backspace();
    try std.testing.expectEqualStrings("Explain: ", app.pendingText());
    try std.testing.expectEqual(@as(usize, 0), app.composer.pasted_blocks.items.len);

    try std.testing.expect(try app.addPastedText("single line stays inline"));
    try std.testing.expectEqualStrings("Explain: single line stays inline", app.pendingText());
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
    const r2 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(wide, 2));
    defer std.testing.allocator.free(r2);
    const r3 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(wide, 3));
    defer std.testing.allocator.free(r3);
    const r4 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(wide, 4));
    defer std.testing.allocator.free(r4);

    try std.testing.expectEqualStrings("The agent records the command", r2);
    try std.testing.expectEqualStrings("  before it starts the shell", r3);
    try std.testing.expectEqualStrings("    because replay needs the original decision.", r4);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(wide, 3), "│") == null);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(wide, 3), codeshape.palette.keyword ++ "before") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(wide, 4), codeshape.palette.keyword ++ "because") != null);
    const r7 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(wide, 7));
    defer std.testing.allocator.free(r7);
    try std.testing.expectEqualStrings("  echo \"keep\"", r7);

    const narrow = Window{ .rows = 14, .cols = 32 };
    try app.prepareLayout(narrow.cols);
    for (0..narrow.rows) |row| {
        try std.testing.expect(displayWidth(app.rowText(narrow, row)) <= narrow.cols);
    }

    var found_literal = false;
    for (0..narrow.rows) |row| {
        const plain_row = try codeshape.stripAnsi(std.testing.allocator, app.rowText(narrow, row));
        defer std.testing.allocator.free(plain_row);
        if (std.mem.eql(u8, plain_row, "  echo \"keep\"")) {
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

    const frame0 = app.rowText(window, window.rows - 3);
    try std.testing.expectEqual(@as(usize, 30), displayWidth(frame0));
    try std.testing.expect(std.mem.indexOf(u8, frame0, "⠋ Working") != null);
    try std.testing.expectEqualStrings("> ", app.rowText(window, window.rows - 2));
    try std.testing.expectEqual(@as(usize, 30), displayWidth(app.rowText(window, window.rows - 1)));

    app.advanceSpinner();
    const frame1 = app.rowText(window, window.rows - 3);
    try std.testing.expectEqual(@as(usize, 30), displayWidth(frame1));
    try std.testing.expect(std.mem.indexOf(u8, frame1, "⠙ Working") != null);

    try std.testing.expectEqual(@as(usize, 8), displayWidth(app.separatorLine(8)));

    app.setBusy(false);
    try std.testing.expectEqualStrings("──────────────────────────────", app.rowText(window, window.rows - 3));
    try std.testing.expectEqualStrings("──────────────────────────────", app.rowText(window, window.rows - 1));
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
        if (std.mem.eql(u8, plain, "        echo \"nested\"")) {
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
        if (std.mem.eql(u8, plain, "    First line with break")) {
            found_explicit_break_first_line = true;
        }
    }
    try std.testing.expect(found_explicit_break_first_line);
    try std.testing.expectEqualStrings(quotation, app.copyLatest().?);
}

test "mouse drag highlights text, pins Tufte margin notes, and batches them into one review prompt" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    const reply = "The agent records the command before it starts the shell because replay needs the original decision.";
    try app.appendEntry(.assistant_prose, reply);

    const window = Window{ .rows = 10, .cols = 100 };
    try app.prepareLayout(window.cols);

    const clause_row: usize = 5;
    try std.testing.expect(app.handleMouse(window, .press, clause_row, 2));
    try std.testing.expect(app.handleMouse(window, .drag, clause_row, 27));
    try std.testing.expect(app.handleMouse(window, .release, clause_row, 27));
    try std.testing.expect(app.hasSelection());
    const note_prompt = app.pendingLine(window.cols);
    try std.testing.expect(std.mem.startsWith(u8, note_prompt, "note> "));
    try std.testing.expect(std.mem.indexOf(u8, note_prompt, "Add a note…") != null);
    try std.testing.expectEqual(@as(usize, 7), app.promptCursorCol(window.cols));
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, clause_row), annotations_mod.active_selection_bg) != null);

    for ("what if fsync fails?") |byte| app.addPendingByte(byte);
    try std.testing.expect(try app.pinSelectionNote());
    try std.testing.expect(!app.hasSelection());
    try std.testing.expectEqual(@as(usize, 1), app.pendingAnnotationCount());

    const review_prompt = app.pendingLine(window.cols);
    try std.testing.expect(std.mem.startsWith(u8, review_prompt, "> "));
    try std.testing.expect(std.mem.indexOf(u8, review_prompt, "Enter to send 1 note, or add a comment…") != null);
    try std.testing.expectEqual(@as(usize, 3), app.promptCursorCol(window.cols));

    const sep = app.rowText(window, window.rows - 3);
    try std.testing.expect(std.mem.indexOf(u8, sep, "1 note · Enter sends") != null);
    try std.testing.expectEqual(@as(usize, 100), displayWidth(sep));

    const annotated_row = app.rowText(window, clause_row);
    try std.testing.expect(std.mem.indexOf(u8, annotated_row, "¹") != null);
    try std.testing.expect(std.mem.indexOf(u8, annotated_row, "what if fsync fails?") != null);

    const review = (try app.takePendingReview(std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(review);
    try std.testing.expect(std.mem.indexOf(u8, review, "Regarding \"before it starts the shell\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, review, "what if fsync fails?") != null);
    try std.testing.expectEqual(@as(usize, 0), app.pendingAnnotationCount());
    try std.testing.expectEqualStrings(reply, app.copyEntry(0).?);
}

test "pins long assistant response to the user's last message at row 0 and scrolls down" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "earlier prompt");
    try app.appendEntry(.assistant_prose, "earlier reply");
    try sendText(&app, "give me 10 lines");
    try app.appendEntry(.assistant_prose, "```text\nline 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\nline 09\nline 10\n```");

    const window = Window{ .rows = 8, .cols = 60 };
    try app.prepareLayout(window.cols);

    const top_row = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, 0));
    defer std.testing.allocator.free(top_row);
    try std.testing.expect(std.mem.indexOf(u8, top_row, "give me 10 lines") != null);
    const row3_initial = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, 3));
    defer std.testing.allocator.free(row3_initial);
    try std.testing.expectEqualStrings("line 01", row3_initial);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "more") != null);

    try std.testing.expect(app.scrollBy(window, 4));
    const row3_scrolled = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, 3));
    defer std.testing.allocator.free(row3_scrolled);
    try std.testing.expectEqualStrings("line 05", row3_scrolled);

    try std.testing.expect(app.scrollBy(window, 100));
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));
    const row3_bottom = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, 3));
    defer std.testing.allocator.free(row3_bottom);
    try std.testing.expectEqualStrings("line 10", row3_bottom);
    const last_row = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, 4));
    defer std.testing.allocator.free(last_row);
    try std.testing.expect(std.mem.startsWith(u8, last_row, "────"));
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "more") == null);
}

test "smooth scrolling eases toward target across ticks and stops once settled" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "long block");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n```");

    const window = Window{ .rows = 8, .cols = 40 };
    try app.prepareLayout(window.cols);
    const start_row = app.rowsAboveViewport(window);

    try std.testing.expect(app.smoothScrollBy(window, 12));
    try std.testing.expect(app.isScrolling());
    const after_first_step = app.rowsAboveViewport(window);
    try std.testing.expect(after_first_step > start_row);
    try std.testing.expect(after_first_step < start_row + 12);

    var steps: usize = 0;
    while (app.stepScroll(window)) : (steps += 1) {
        try std.testing.expect(steps < 20);
    }
    try std.testing.expect(!app.isScrolling());
    try std.testing.expectEqual(start_row + 12, app.rowsAboveViewport(window));
}

test "separator advertises Esc to bottom when rows lie below and clicking it jumps to bottom" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);

    try sendText(&app, "long block");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\n```");

    const window = Window{ .rows = 8, .cols = 50 };
    try app.prepareLayout(window.cols);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "Esc to bottom") != null);

    try std.testing.expect(app.handleMouse(window, .press, window.rows - 3, 10));
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "Esc to bottom") == null);
    try std.testing.expect(!app.scrollToBottom(window));
}

test "separator shows only lines remaining below and omits top line count when scrolled mid-transcript" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);

    try sendText(&app, "long block");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\n13\n14\n15\n```");

    const window = Window{ .rows = 8, .cols = 60 };
    try app.prepareLayout(window.cols);
    _ = app.scrollBy(window, 4);
    try std.testing.expect(app.rowsAboveViewport(window) > 0);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);

    const idle_sep = app.rowText(window, window.rows - 3);
    try std.testing.expect(std.mem.indexOf(u8, idle_sep, "↓ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, idle_sep, "↑") == null);

    app.setBusy(true);
    const busy_sep = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, window.rows - 3));
    defer std.testing.allocator.free(busy_sep);
    try std.testing.expect(std.mem.indexOf(u8, busy_sep, "↓ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, busy_sep, "↑") == null);
}

test "working separator updates remaining line count live as streamed blocks grow below viewport" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "stream long reply");
    app.setBusy(true);

    const window = Window{ .rows = 8, .cols = 60 };
    const idx = try app.upsertStreamingAssistant(null, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n```");

    const sep_after_block1 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, window.rows - 3));
    defer std.testing.allocator.free(sep_after_block1);
    const below1 = app.rowsBelowViewport(window);
    try std.testing.expect(below1 > 0);
    var expected1: [32]u8 = undefined;
    const expected1_str = try std.fmt.bufPrint(&expected1, "Working · ↓ {d} more", .{below1});
    try std.testing.expect(std.mem.indexOf(u8, sep_after_block1, expected1_str) != null);

    _ = try app.upsertStreamingAssistant(idx, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\n13\n14\n```");

    const sep_after_block2 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, window.rows - 3));
    defer std.testing.allocator.free(sep_after_block2);
    const below2 = app.rowsBelowViewport(window);
    try std.testing.expect(below2 > below1);
    var expected2: [32]u8 = undefined;
    const expected2_str = try std.fmt.bufPrint(&expected2, "Working · ↓ {d} more", .{below2});
    try std.testing.expect(std.mem.indexOf(u8, sep_after_block2, expected2_str) != null);
}

test "separator displays Thinking during thinking phase and switches back to Working" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);

    try sendText(&app, "think hard");
    app.setBusy(true);
    const window = Window{ .rows = 8, .cols = 60 };

    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "Working") != null);

    app.setBusyPhase(.thinking);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "Thinking") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "Working") == null);

    app.setBusyPhase(.working);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "Working") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "Thinking") == null);
}

test "model reasoning entries are hidden by default and render in muted tool reasoning tone when enabled" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(true);

    try sendText(&app, "solve it");
    try app.appendEntry(.assistant_reasoning, "Comparing two candidate paths.");
    try app.appendEntry(.assistant_prose, "Final answer.");

    const window = Window{ .rows = 12, .cols = 60 };
    try app.prepareLayout(window.cols);
    var saw_reasoning_hidden = false;
    var saw_answer_hidden = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.text, "Comparing two candidate paths.") != null) saw_reasoning_hidden = true;
        if (std.mem.indexOf(u8, row.text, "Final answer.") != null) saw_answer_hidden = true;
    }
    try std.testing.expect(!saw_reasoning_hidden);
    try std.testing.expect(saw_answer_hidden);

    app.setShowReasoning(true);
    try app.prepareLayout(window.cols);
    const expected_tone = try tool_card_mod.applyReasoningTone(std.testing.allocator, "Comparing two candidate paths.");
    defer std.testing.allocator.free(expected_tone);

    var saw_muted_reasoning = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.text, "Comparing two candidate paths.") != null) {
            try std.testing.expectEqualStrings(expected_tone, row.text);
            saw_muted_reasoning = true;
        }
    }
    try std.testing.expect(saw_muted_reasoning);
}

test "viewport invariant holds so no rendered row ever exceeds window width across entry types" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setShowReasoning(true);
    app.setToolReasoningMode(.codeshape);

    try sendText(&app, "Inspect `~/.local/lib/node_modules/@earendil-works/pi-coding-agent/dist/core/system-prompt.js` and https://example.com/very/long/path/with/segments/for/testing");
    try app.appendEntry(.assistant_reasoning, "Checking `~/.local/lib/node_modules/@earendil-works/pi-coding-agent/dist/core/system-prompt.js` and comparing layout bounds.");
    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, "rg to inspect ~/.local/lib/node_modules/@earendil-works/pi-coding-agent/dist/core/system-prompt.js before answering"),
        .command = try allocator.dupe(u8, "sed -n '1,40p' ~/.local/lib/node_modules/@earendil-works/pi-coding-agent/dist/core/system-prompt.js"),
        .output = try allocator.dupe(u8, "export const very_long_output_line = 'https://example.com/extremely/long/url/that/must/never/leak/off/any/narrow/viewport';"),
        .state = .failed,
        .exit_code = 1,
        .elapsed_ms = 42,
    });
    try app.appendEntry(.assistant_prose,
        \\The template is in `~/.local/lib/node_modules/@earendil-works/pi-coding-agent/dist/core/system-prompt.js`.
        \\
        \\- See [the very long architecture reference documentation link](https://example.com/docs/simplex/architecture/very/deep/path/overview.html)
        \\- Also check https://en.wikipedia.org/wiki/Zig_(programming_language)
        \\
        \\> > Nested blockquote with `~/.local/lib/node_modules/@earendil-works/pi-coding-agent/dist/core/system-prompt.js`
        \\
        \\| Column A | Column B | Column C |
        \\| --- | --- | --- |
        \\| long_value_alpha | long_value_beta | https://example.com/table/cell/path |
        \\
        \\```zig
        \\const super_long_code_line = "https://example.com/very/long/code/literal/that/wraps/cleanly/inside/viewport";
        \\```
    );
    try app.appendEntry(.literal, "Instructions (1):\n  /workspace/projects/simple-agent/some/deeply/nested/workspace/AGENTS.md");
    try app.annotations.append(allocator, .{
        .id = 1,
        .entry_index = 3,
        .quote = try allocator.dupe(u8, "The template is"),
        .note = try allocator.dupe(u8, "Check https://example.com/very/long/margin/annotation/url/that/exceeds/margin/width"),
    });
    for ("typing a very long prompt line with https://example.com/prompt/overflow/check/path/file.zig") |b| {
        app.addPendingByte(b);
    }

    const widths = [_]usize{ 1, 2, 3, 4, 8, 20, 40, 56, 80, 108 };
    for ([_]bool{ true, false }) |color| {
        app.setColor(color);
        for ([_]bool{ false, true }) |expanded| {
            app.tools_expanded = expanded;
            app.needs_full_layout = true;
            for (widths) |cols| {
                const window = Window{ .rows = 18, .cols = cols };
                try app.prepareLayout(cols);
                for (app.rendered_rows.items) |row| {
                    try std.testing.expect(displayWidth(row.text) <= cols);
                }
                for ([_]bool{ false, true }) |busy| {
                    app.setBusy(busy);
                    if (busy) app.setBusyPhase(.thinking);
                    for (0..window.rows) |r| {
                        try std.testing.expect(displayWidth(app.rowText(window, r)) <= cols);
                    }
                }
            }
        }
    }
}

test "multiline chat prompt grows with newlines and wraps while annotation note prompt stays single-line" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);

    const window = Window{ .rows = 15, .cols = 20 };
    _ = app.addPendingSlice("line one\nline two\nline three");

    try std.testing.expectEqualStrings("────────────────────", app.rowText(window, 10));
    try std.testing.expectEqualStrings("> line one", app.rowText(window, 11));
    try std.testing.expectEqualStrings("  line two", app.rowText(window, 12));
    try std.testing.expectEqualStrings("  line three", app.rowText(window, 13));
    try std.testing.expectEqualStrings("────────────────────", app.rowText(window, 14));

    const end_cursor = app.promptCursorPos(window);
    try std.testing.expectEqual(@as(usize, 14), end_cursor.row);
    try std.testing.expectEqual(@as(usize, 13), end_cursor.col);

    try std.testing.expect(app.moveCursorVertical(window, -1));
    const mid_cursor = app.promptCursorPos(window);
    try std.testing.expectEqual(@as(usize, 13), mid_cursor.row);
    try std.testing.expectEqual(@as(usize, 11), mid_cursor.col);

    app.clearPending();
    try app.appendEntry(.assistant_prose, "Pick a span to annotate.");
    try app.prepareLayout(window.cols);
    app.selection = .{
        .entry_index = 0,
        .anchor_row = 0,
        .anchor_col = 0,
        .focus_row = 0,
        .focus_col = 4,
    };
    app.addPendingByte('a');
    app.addPendingByte('\n');
    app.addPendingByte('b');
    try std.testing.expectEqualStrings("ab", app.pendingText());
    try std.testing.expectEqualStrings("note> ab", app.rowText(window, window.rows - 2));
    try std.testing.expectEqualStrings("────────────────────", app.rowText(window, window.rows - 1));
    try std.testing.expectEqual(@as(usize, window.rows - 1), app.promptCursorPos(window).row);
}

test "bottom separator right-justifies model and effort and drops effort before model as width narrows" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);
    try app.setModelLabel("gpt-6.2-sol");
    app.setEffortLabel("high");

    try std.testing.expectEqualStrings("────────────────────────────────────────", app.separatorLine(40));

    const wide = app.bottomSeparatorLine(40);
    try std.testing.expectEqual(@as(usize, 40), displayWidth(wide));
    try std.testing.expect(std.mem.endsWith(u8, wide, " gpt-6.2-sol · high ─"));

    const medium = app.bottomSeparatorLine(20);
    try std.testing.expectEqual(@as(usize, 20), displayWidth(medium));
    try std.testing.expect(std.mem.endsWith(u8, medium, " gpt-6.2-sol ─"));
    try std.testing.expect(std.mem.indexOf(u8, medium, "high") == null);

    const narrow = app.bottomSeparatorLine(12);
    try std.testing.expectEqual(@as(usize, 12), displayWidth(narrow));
    try std.testing.expectEqualStrings("────────────", narrow);

    app.setEffortLabel("default");
    const no_default = app.bottomSeparatorLine(40);
    try std.testing.expect(std.mem.indexOf(u8, no_default, "default") == null);
    try std.testing.expect(std.mem.endsWith(u8, no_default, " gpt-6.2-sol ─"));

    app.setEffortLabel("high");
    app.setBusy(true);
    const top_busy = try codeshape.stripAnsi(std.testing.allocator, app.separatorLine(40));
    defer std.testing.allocator.free(top_busy);
    try std.testing.expectEqual(@as(usize, 40), displayWidth(top_busy));
    try std.testing.expect(std.mem.startsWith(u8, top_busy, "─ ⠋ Working "));
    try std.testing.expect(std.mem.indexOf(u8, top_busy, "gpt-6.2-sol") == null);

    const bottom_busy = try codeshape.stripAnsi(std.testing.allocator, app.bottomSeparatorLine(40));
    defer std.testing.allocator.free(bottom_busy);
    try std.testing.expectEqual(@as(usize, 40), displayWidth(bottom_busy));
    try std.testing.expect(std.mem.endsWith(u8, bottom_busy, " gpt-6.2-sol · high ─"));
}

test "streamed block reuse matches full render byte-for-byte including code fences, wrapped bold, and resize" {
    const allocator = std.testing.allocator;
    const full_doc =
        \\## Overview
        \\
        \\**Bold words stay together across narrow wraps** then plain prose continues here.
        \\
        \\```zig
        \\const x: u32 = 42;
        \\
        \\const y: u32 = x + 1;
        \\```
        \\
        \\- First bullet with `inline_code`
        \\- Second bullet
        \\
        \\Final paragraph after the list.
    ;

    var streamed = App.init(allocator);
    defer streamed.deinit();
    var reference = App.init(allocator);
    defer reference.deinit();

    var stream_idx: ?usize = null;
    var pos: usize = 0;
    while (pos < full_doc.len) {
        pos = @min(pos + 17, full_doc.len);
        stream_idx = try streamed.upsertStreamingAssistant(stream_idx, full_doc[0..pos]);
        try streamed.prepareLayout(28);
    }

    try reference.appendEntry(.assistant_prose, full_doc);
    try reference.prepareLayout(28);

    try std.testing.expectEqual(reference.rendered_rows.items.len, streamed.rendered_rows.items.len);
    for (reference.rendered_rows.items, streamed.rendered_rows.items) |exp, act| {
        try std.testing.expectEqualStrings(exp.text, act.text);
        try std.testing.expectEqualStrings(exp.plain, act.plain);
    }

    for ([_]usize{ 18, 60, 90 }) |new_width| {
        try streamed.prepareLayout(new_width);
        try reference.prepareLayout(new_width);
        try std.testing.expectEqual(reference.rendered_rows.items.len, streamed.rendered_rows.items.len);
        for (reference.rendered_rows.items, streamed.rendered_rows.items) |exp, act| {
            try std.testing.expectEqualStrings(exp.text, act.text);
        }
    }
}

test "consecutive tool cards render without blank linebreaks between them in codeshape and single-line modes" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);

    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, "rg to inspect the layout spacing rules across consecutive tool cards"),
        .command = try allocator.dupe(u8, "rg tight_tools src/app.zig"),
        .output = try allocator.dupe(u8, "528:const tight_tools"),
        .state = .success,
        .exit_code = 0,
        .elapsed_ms = 12,
    });
    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, "zig test to confirm the layout check passes"),
        .command = try allocator.dupe(u8, "zig test src/main.zig"),
        .output = try allocator.dupe(u8, "ok"),
        .state = .success,
        .exit_code = 0,
        .elapsed_ms = 45,
    });

    for ([_]ToolReasoningMode{ .single_line, .codeshape }) |mode| {
        app.setToolReasoningMode(mode);
        for ([_]bool{ false, true }) |expanded| {
            app.tools_expanded = expanded;
            app.needs_full_layout = true;
            try app.prepareLayout(60);
            for (app.rendered_rows.items) |row| {
                try std.testing.expect(row.entry_index != null);
            }
        }
    }
}
