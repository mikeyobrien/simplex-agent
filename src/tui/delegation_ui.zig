const std = @import("std");
const side_rail = @import("side_rail.zig");
const codeshape = @import("../codeshape/codeshape.zig");
const store_mod = @import("../assistant/store.zig");
const places_mod = @import("../assistant/places.zig");

const Allocator = std.mem.Allocator;
const JobState = store_mod.JobState;
const Store = store_mod.Store;
const TranscriptSnapshot = store_mod.TranscriptSnapshot;
const pal = codeshape.palette;

pub const link_start_bytes = "\u{E000}";
pub const link_end_bytes = "\u{E001}";
pub const unavail_start_bytes = "\u{E002}";
pub const unavail_end_bytes = "\u{E003}";

const focused_link_style = "\x1b[7;1m";
const ansi_reset = "\x1b[0m";
const header_bar_style = "\x1b[7m";

pub const LinkAnchor = struct {
    entry_index: usize,
    occurrence_index: usize,

    pub fn eql(self: LinkAnchor, other: LinkAnchor) bool {
        return self.entry_index == other.entry_index and self.occurrence_index == other.occurrence_index;
    }
};

pub const RefOccurrence = struct {
    occurrence_index: usize,
    delegation_id: []u8,

    pub fn deinit(self: RefOccurrence, allocator: Allocator) void {
        allocator.free(self.delegation_id);
    }
};

pub const PreprocessedProse = struct {
    text: []u8,
    occurrences: []RefOccurrence,

    pub fn deinit(self: PreprocessedProse, allocator: Allocator) void {
        allocator.free(self.text);
        for (self.occurrences) |occ| occ.deinit(allocator);
        allocator.free(self.occurrences);
    }
};

pub const RenderedLinkSpan = struct {
    rendered_row: usize,
    start_col: usize,
    end_col: usize,
    entry_index: usize,
    occurrence_index: usize,
    delegation_id: []u8,

    pub fn deinit(self: RenderedLinkSpan, allocator: Allocator) void {
        allocator.free(self.delegation_id);
    }

    pub fn contains(self: RenderedLinkSpan, rendered_row: usize, col: usize) bool {
        return self.rendered_row == rendered_row and col >= self.start_col and col < self.end_col;
    }
};

pub const ChatReturnAnchor = struct {
    entry_index: ?usize = null,
    occurrence_index: ?usize = null,
    relative_row_offset: usize = 0,
    was_at_bottom: bool = true,
    was_auto: bool = true,
    from_work_list: bool = false,
};

pub const OverlayInputMode = enum {
    none,
    steer,
    answer,
};

pub const OverlayHitAction = union(enum) {
    none,
    back,
    open_job: []u8,
    select_work_index: usize,
    select_tab: WorkTab,
    focus_preview,
    start_steer,
    start_answer,
    mark_handled,
    select_place: ?[]u8,
    pick_choice: struct { index: usize, guard: store_mod.WorkGuard },
    wake_action: struct { action: side_rail.Action, guard: store_mod.WorkGuard },

    pub fn deinit(self: OverlayHitAction, allocator: Allocator) void {
        switch (self) {
            .open_job => |id| allocator.free(id),
            .select_place => |maybe_slug| if (maybe_slug) |slug| allocator.free(slug),
            else => {},
        }
    }
};

pub const OverlayHitRegion = struct {
    row: usize,
    start_col: usize,
    end_col: usize,
    action: OverlayHitAction,

    pub fn deinit(self: OverlayHitRegion, allocator: Allocator) void {
        self.action.deinit(allocator);
    }
};

pub const RenderedOverlay = struct {
    rows: [][]u8,
    hits: []OverlayHitRegion,
    cursor_row: ?usize = null,
    cursor_col: ?usize = null,
    total_content_lines: usize = 0,
    viewport_content_lines: usize = 0,
    preview_total_lines: usize = 0,
    preview_viewport_lines: usize = 0,
    preview_start_row: usize = 0,
    preview_end_row: usize = 0,
    preview_start_col: usize = 0,
    preview_end_col: usize = 0,
    allow_quick_pick: bool = true,

    pub fn isInPreview(self: *const RenderedOverlay, row: usize, col: usize) bool {
        return row >= self.preview_start_row and row < self.preview_end_row and
            col >= self.preview_start_col and col < self.preview_end_col;
    }

    pub fn deinit(self: RenderedOverlay, allocator: Allocator) void {
        for (self.rows) |r| allocator.free(r);
        allocator.free(self.rows);
        for (self.hits) |h| h.deinit(allocator);
        allocator.free(self.hits);
    }
};

pub const Overlay = union(enum) {
    none,
    work_list: WorkListState,
    transcript_peek: TranscriptPeekState,

    pub fn deinit(self: *Overlay, allocator: Allocator) void {
        switch (self.*) {
            .none => {},
            .work_list => |*wl| wl.deinit(allocator),
            .transcript_peek => |*tp| tp.deinit(allocator),
        }
        self.* = .none;
    }

    pub fn isActive(self: *const Overlay) bool {
        return self.* != .none;
    }
};

pub const WorkTab = enum {
    now,
    recent,

    pub fn next(self: WorkTab) WorkTab {
        return switch (self) {
            .now => .recent,
            .recent => .now,
        };
    }
};

pub const WorkMark = struct {
    selected: ?[]u8 = null,
    top: usize = 0,
    top_key: ?[]u8 = null,

    pub fn select(self: *WorkMark, allocator: Allocator, id: ?[]const u8) Allocator.Error!void {
        const copy = if (id) |value| try allocator.dupe(u8, value) else null;
        if (self.selected) |old| allocator.free(old);
        self.selected = copy;
    }

    pub fn anchor(self: *WorkMark, allocator: Allocator, id: ?[]const u8) Allocator.Error!void {
        if (self.top_key) |old| {
            if (id != null and std.mem.eql(u8, old, id.?)) return;
        }
        const copy = if (id) |value| try allocator.dupe(u8, value) else null;
        if (self.top_key) |old| allocator.free(old);
        self.top_key = copy;
    }

    fn clear(self: *WorkMark, allocator: Allocator) void {
        if (self.top_key) |key| allocator.free(key);
        self.top_key = null;
        if (self.selected) |key| allocator.free(key);
        self.selected = null;
    }
};

pub const WorkPaneFocus = enum {
    list,
    preview,

    pub fn toggle(self: WorkPaneFocus) WorkPaneFocus {
        return switch (self) {
            .list => .preview,
            .preview => .list,
        };
    }
};

pub const WorkListState = struct {
    wall_ms: ?i64 = null,
    tab: WorkTab = .now,
    focus: WorkPaneFocus = .list,
    preview_scroll: usize = 0,
    marks: [2]WorkMark = @splat(.{}),
    guard: ?store_mod.WorkGuard = null,
    stale_input: bool = false,

    filter_active: bool = false,
    filter_buf: std.ArrayList(u8) = .empty,
    filter_cursor: usize = 0,

    place_picker_active: bool = false,
    place_query_buf: std.ArrayList(u8) = .empty,
    place_query_cursor: usize = 0,
    place_selected: usize = 0,
    place_scope: ?[]u8 = null,

    confirm_cancel_id: ?[]u8 = null,
    confirm_cancel_numeric_id: u64 = 0,
    confirm_cancel_guard: ?store_mod.WorkGuard = null,

    show_help: bool = false,

    input_mode: OverlayInputMode = .none,
    input_buf: std.ArrayList(u8) = .empty,
    input_cursor: usize = 0,
    target_id: ?[]u8 = null,
    target_label: ?[]u8 = null,
    status_banner: ?[]u8 = null,
    return_anchor: ChatReturnAnchor = .{},

    pub fn mark(self: *WorkListState) *WorkMark {
        return &self.marks[@backingInt(self.tab)];
    }

    pub fn isEditing(self: WorkListState) bool {
        return self.input_mode != .none or self.filter_active or self.place_picker_active;
    }

    pub fn hasModalPrompt(self: WorkListState) bool {
        return self.isEditing() or self.confirm_cancel_id != null;
    }

    pub fn hasLockedFilterOrScope(self: WorkListState) bool {
        return self.filter_buf.items.len > 0 or self.place_scope != null;
    }

    pub fn deinit(self: *WorkListState, allocator: Allocator) void {
        for (&self.marks) |*item| item.clear(allocator);
        self.filter_buf.deinit(allocator);
        self.place_query_buf.deinit(allocator);
        if (self.place_scope) |s| allocator.free(s);
        if (self.confirm_cancel_id) |id| allocator.free(id);
        self.input_buf.deinit(allocator);
        if (self.target_id) |t| allocator.free(t);
        if (self.target_label) |l| allocator.free(l);
        if (self.status_banner) |b| allocator.free(b);
    }

    pub fn setPlaceScope(self: *WorkListState, allocator: Allocator, scope: ?[]const u8) Allocator.Error!void {
        const copy = if (scope) |s| (if (s.len > 0) try allocator.dupe(u8, s) else null) else null;
        if (self.place_scope) |old| allocator.free(old);
        self.place_scope = copy;
    }

    pub fn closePlacePicker(self: *WorkListState) void {
        self.place_picker_active = false;
        self.place_query_buf.clearRetainingCapacity();
        self.place_query_cursor = 0;
        self.place_selected = 0;
    }

    pub fn clearFilter(self: *WorkListState) void {
        self.filter_active = false;
        self.filter_buf.clearRetainingCapacity();
        self.filter_cursor = 0;
    }

    pub fn startCancelConfirm(self: *WorkListState, allocator: Allocator, entry: store_mod.WorkEntry) Allocator.Error!void {
        const copy = try allocator.dupe(u8, entry.id);
        if (self.confirm_cancel_id) |old| allocator.free(old);
        self.confirm_cancel_id = copy;
        self.confirm_cancel_numeric_id = entry.numeric_id;
        self.confirm_cancel_guard = entry.guard;
    }

    pub fn clearCancelConfirm(self: *WorkListState, allocator: Allocator) void {
        if (self.confirm_cancel_id) |old| allocator.free(old);
        self.confirm_cancel_id = null;
        self.confirm_cancel_numeric_id = 0;
        self.confirm_cancel_guard = null;
    }

    pub fn setStatusBanner(self: *WorkListState, allocator: Allocator, text: []const u8) Allocator.Error!void {
        if (text.len == 0) {
            self.clearStatusBanner(allocator);
            return;
        }
        const copy = try allocator.dupe(u8, text);
        if (self.status_banner) |old| allocator.free(old);
        self.status_banner = copy;
    }

    pub fn clearStatusBanner(self: *WorkListState, allocator: Allocator) void {
        if (self.status_banner) |old| allocator.free(old);
        self.status_banner = null;
    }

    pub fn cancelInput(self: *WorkListState, allocator: Allocator) void {
        self.input_mode = .none;
        self.guard = null;
        self.stale_input = false;
        self.input_buf.clearRetainingCapacity();
        self.input_cursor = 0;
        if (self.target_id) |t| allocator.free(t);
        self.target_id = null;
        if (self.target_label) |l| allocator.free(l);
        self.target_label = null;
    }
};

pub const TranscriptPeekState = struct {
    delegation_id: []u8,
    work_entry: ?store_mod.WorkEntry = null,
    work_read_only: bool = false,
    wall_ms: i64 = 0,
    target_label: ?[]u8 = null,
    evidence_view: bool = false,
    transcript_scroll: ?struct { top: usize, follow: bool } = null,
    guard: ?store_mod.WorkGuard = null,
    stale_input: bool = false,
    return_anchor: ChatReturnAnchor = .{},
    scroll_top: usize = 0,
    follow_bottom: bool = true,
    initialized_scroll: bool = false,
    input_mode: OverlayInputMode = .none,
    input_buf: std.ArrayList(u8) = .empty,
    input_cursor: usize = 0,
    status_banner: ?[]u8 = null,

    pub fn deinit(self: *TranscriptPeekState, allocator: Allocator) void {
        allocator.free(self.delegation_id);
        if (self.target_label) |label| allocator.free(label);
        self.input_buf.deinit(allocator);
        if (self.status_banner) |b| allocator.free(b);
    }

    pub fn setStatusBanner(self: *TranscriptPeekState, allocator: Allocator, text: []const u8) Allocator.Error!void {
        if (text.len == 0) {
            self.clearStatusBanner(allocator);
            return;
        }
        const copy = try allocator.dupe(u8, text);
        if (self.status_banner) |old| allocator.free(old);
        self.status_banner = copy;
    }

    pub fn clearStatusBanner(self: *TranscriptPeekState, allocator: Allocator) void {
        if (self.status_banner) |old| allocator.free(old);
        self.status_banner = null;
    }

    pub fn cancelInput(self: *TranscriptPeekState) void {
        self.guard = null;
        self.stale_input = false;
        self.input_mode = .none;
        self.input_buf.clearRetainingCapacity();
        self.input_cursor = 0;
    }
};

pub const max_draft_bytes: usize = 8192;

fn prevDraftCharStart(bytes: []const u8, cursor: usize) usize {
    if (cursor == 0) return 0;
    var pos = @min(cursor, bytes.len) - 1;
    while (pos > 0 and (bytes[pos] & 0xc0) == 0x80) : (pos -= 1) {}
    return pos;
}

fn nextDraftCharEnd(bytes: []const u8, cursor: usize) usize {
    if (cursor >= bytes.len) return bytes.len;
    const step = codeshape.utf8SequenceLen(bytes[cursor]);
    return @min(cursor + step, bytes.len);
}

pub fn draftInsertByte(allocator: Allocator, buf: *std.ArrayList(u8), cursor: *usize, byte: u8) Allocator.Error!bool {
    if (byte < 32 or byte == 127 or buf.items.len >= max_draft_bytes) return false;
    cursor.* = @min(cursor.*, buf.items.len);
    try buf.insert(allocator, cursor.*, byte);
    cursor.* += 1;
    return true;
}

pub fn draftInsertTextSingleLine(allocator: Allocator, buf: *std.ArrayList(u8), cursor: *usize, text: []const u8) Allocator.Error!bool {
    cursor.* = @min(cursor.*, buf.items.len);
    var changed = false;
    var i: usize = 0;
    while (i < text.len and buf.items.len < max_draft_bytes) : (i += 1) {
        const b = text[i];
        if (b == '\r' or b == '\n' or b == '\t') {
            if (b == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
            const prev_is_space = cursor.* > 0 and buf.items[cursor.* - 1] == ' ';
            if (!prev_is_space) {
                try buf.insert(allocator, cursor.*, ' ');
                cursor.* += 1;
                changed = true;
            }
            continue;
        }
        if (b < 32 or b == 127) continue;
        try buf.insert(allocator, cursor.*, b);
        cursor.* += 1;
        changed = true;
    }
    return changed;
}

pub fn draftBackspace(buf: *std.ArrayList(u8), cursor: *usize) bool {
    cursor.* = @min(cursor.*, buf.items.len);
    if (cursor.* == 0) return false;
    const start = prevDraftCharStart(buf.items, cursor.*);
    const remove_len = cursor.* - start;
    const tail_len = buf.items.len - cursor.*;
    if (tail_len > 0) {
        std.mem.copyForwards(u8, buf.items[start .. start + tail_len], buf.items[cursor.*..]);
    }
    buf.shrinkRetainingCapacity(buf.items.len - remove_len);
    cursor.* = start;
    return true;
}

pub fn draftDeleteForward(buf: *std.ArrayList(u8), cursor: *usize) bool {
    cursor.* = @min(cursor.*, buf.items.len);
    if (cursor.* >= buf.items.len) return false;
    const end = nextDraftCharEnd(buf.items, cursor.*);
    const remove_len = end - cursor.*;
    const tail_len = buf.items.len - end;
    if (tail_len > 0) {
        std.mem.copyForwards(u8, buf.items[cursor.* .. cursor.* + tail_len], buf.items[end..]);
    }
    buf.shrinkRetainingCapacity(buf.items.len - remove_len);
    return true;
}

pub fn draftDeleteWordBackward(buf: *std.ArrayList(u8), cursor: *usize) bool {
    cursor.* = @min(cursor.*, buf.items.len);
    if (cursor.* == 0) return false;
    const end = cursor.*;
    var pos = end;
    while (pos > 0 and (buf.items[pos - 1] == ' ' or buf.items[pos - 1] == '\t')) : (pos -= 1) {}
    while (pos > 0 and buf.items[pos - 1] != ' ' and buf.items[pos - 1] != '\t') {
        pos = prevDraftCharStart(buf.items, pos);
    }
    if (pos == end) return false;
    const remove_len = end - pos;
    const tail_len = buf.items.len - end;
    if (tail_len > 0) {
        std.mem.copyForwards(u8, buf.items[pos .. pos + tail_len], buf.items[end..]);
    }
    buf.shrinkRetainingCapacity(buf.items.len - remove_len);
    cursor.* = pos;
    return true;
}

pub fn draftKillToStart(buf: *std.ArrayList(u8), cursor: *usize) bool {
    cursor.* = @min(cursor.*, buf.items.len);
    if (cursor.* == 0) return false;
    const tail_len = buf.items.len - cursor.*;
    if (tail_len > 0) {
        std.mem.copyForwards(u8, buf.items[0..tail_len], buf.items[cursor.*..]);
    }
    buf.shrinkRetainingCapacity(tail_len);
    cursor.* = 0;
    return true;
}

pub fn draftMoveLeft(buf: *const std.ArrayList(u8), cursor: *usize) bool {
    cursor.* = @min(cursor.*, buf.items.len);
    if (cursor.* == 0) return false;
    cursor.* = prevDraftCharStart(buf.items, cursor.*);
    return true;
}

pub fn draftMoveRight(buf: *const std.ArrayList(u8), cursor: *usize) bool {
    cursor.* = @min(cursor.*, buf.items.len);
    if (cursor.* >= buf.items.len) return false;
    cursor.* = nextDraftCharEnd(buf.items, cursor.*);
    return true;
}

pub fn draftMoveHome(cursor: *usize) bool {
    if (cursor.* == 0) return false;
    cursor.* = 0;
    return true;
}

pub fn draftMoveEnd(buf: *const std.ArrayList(u8), cursor: *usize) bool {
    if (cursor.* == buf.items.len) return false;
    cursor.* = buf.items.len;
    return true;
}

fn formatLinkLabel(allocator: Allocator, numeric_id: u64, title: []const u8, viewport_cols: usize) Allocator.Error![]u8 {
    var handle_buf: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&handle_buf, "↳ #{d} ", .{numeric_id}) catch "↳ #? ";
    const prefix_cols = codeshape.displayWidth(prefix);
    const max_label_cols = @max(@min(viewport_cols -| 2, 48), prefix_cols + 6);
    const max_title_cols = max_label_cols -| prefix_cols;

    if (codeshape.displayWidth(title) <= max_title_cols) {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, title });
    }
    if (max_title_cols <= 1) {
        return allocator.dupe(u8, std.mem.trimEnd(u8, prefix, " "));
    }
    const end = codeshape.nextColumnEnd(title, max_title_cols - 1);
    return std.fmt.allocPrint(allocator, "{s}{s}…", .{ prefix, title[0..end] });
}

const FenceMarker = struct { char: u8, len: usize };

fn matchFenceMarker(trimmed: []const u8) ?FenceMarker {
    if (trimmed.len < 3) return null;
    const ch = trimmed[0];
    if (ch != '`' and ch != '~') return null;
    var count: usize = 0;
    while (count < trimmed.len and trimmed[count] == ch) : (count += 1) {}
    if (count < 3) return null;
    return .{ .char = ch, .len = count };
}

pub fn preprocessAssistantProse(
    allocator: Allocator,
    raw_text: []const u8,
    store: ?*Store,
    viewport_cols: usize,
) Allocator.Error!PreprocessedProse {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var occurrences: std.ArrayList(RefOccurrence) = .empty;
    errdefer {
        for (occurrences.items) |occ| occ.deinit(allocator);
        occurrences.deinit(allocator);
    }

    if (std.mem.indexOf(u8, raw_text, "[[delegation:") == null) {
        return .{
            .text = try allocator.dupe(u8, raw_text),
            .occurrences = &.{},
        };
    }

    var fence_char: u8 = 0;
    var fence_len: usize = 0;
    var pos: usize = 0;
    var first_line = true;

    while (pos <= raw_text.len) {
        const nl = std.mem.indexOfScalarPos(u8, raw_text, pos, '\n') orelse raw_text.len;
        const line = raw_text[pos..nl];
        const has_nl = nl < raw_text.len;
        if (!first_line) try out.append(allocator, '\n');
        first_line = false;

        const trimmed_left = std.mem.trimStart(u8, line, " \t");
        if (fence_len > 0) {
            try out.appendSlice(allocator, line);
            if (matchFenceMarker(trimmed_left)) |fm| {
                if (fm.char == fence_char and fm.len >= fence_len and std.mem.trim(u8, trimmed_left[fm.len..], " \t\r").len == 0) {
                    fence_len = 0;
                    fence_char = 0;
                }
            }
            if (!has_nl) break;
            pos = nl + 1;
            continue;
        }

        if (matchFenceMarker(trimmed_left)) |fm| {
            fence_char = fm.char;
            fence_len = fm.len;
            try out.appendSlice(allocator, line);
            if (!has_nl) break;
            pos = nl + 1;
            continue;
        }

        const is_indented_code = std.mem.startsWith(u8, line, "    ") or std.mem.startsWith(u8, line, "\t");
        const is_blockquote = trimmed_left.len > 0 and trimmed_left[0] == '>';
        if (is_indented_code or is_blockquote or std.mem.indexOf(u8, line, "[[delegation:") == null) {
            try out.appendSlice(allocator, line);
            if (!has_nl) break;
            pos = nl + 1;
            continue;
        }

        var i: usize = 0;
        var inline_code_ticks: usize = 0;
        while (i < line.len) {
            if (line[i] == '`') {
                var ticks: usize = 0;
                while (i + ticks < line.len and line[i + ticks] == '`') : (ticks += 1) {}
                try out.appendSlice(allocator, line[i .. i + ticks]);
                if (inline_code_ticks == 0) {
                    inline_code_ticks = ticks;
                } else if (inline_code_ticks == ticks) {
                    inline_code_ticks = 0;
                }
                i += ticks;
                continue;
            }
            if (inline_code_ticks == 0 and std.mem.startsWith(u8, line[i..], "[[delegation:")) {
                const id_start = i + "[[delegation:".len;
                if (std.mem.indexOfPos(u8, line, id_start, "]]")) |close_pos| {
                    const candidate = line[id_start..close_pos];
                    if (store_mod.isValidDelegationId(candidate)) {
                        if (store) |s| {
                            if (try s.lookupAuthorized(candidate)) |auth| {
                                defer auth.deinit(allocator);
                                const label = try formatLinkLabel(allocator, auth.numeric_id, auth.title, viewport_cols);
                                defer allocator.free(label);
                                const occ_idx = occurrences.items.len;
                                try occurrences.append(allocator, .{
                                    .occurrence_index = occ_idx,
                                    .delegation_id = try allocator.dupe(u8, auth.id),
                                });
                                try out.appendSlice(allocator, link_start_bytes);
                                try out.appendSlice(allocator, label);
                                try out.appendSlice(allocator, link_end_bytes);
                                i = close_pos + 2;
                                continue;
                            }
                        }
                        try out.appendSlice(allocator, unavail_start_bytes);
                        try out.appendSlice(allocator, "[delegation unavailable]");
                        try out.appendSlice(allocator, unavail_end_bytes);
                        i = close_pos + 2;
                        continue;
                    }
                }
            }
            try out.append(allocator, line[i]);
            i += 1;
        }

        if (!has_nl) break;
        pos = nl + 1;
    }

    return .{
        .text = try out.toOwnedSlice(allocator),
        .occurrences = try occurrences.toOwnedSlice(allocator),
    };
}

pub fn styleLinkLabel(allocator: Allocator, text: []const u8, focused: bool) Allocator.Error![]u8 {
    return std.mem.concat(allocator, u8, &.{ if (focused) focused_link_style else pal.inline_code ++ pal.bold, text, ansi_reset });
}

pub const FinalizedLinkRow = struct {
    text: []u8,
    plain: []u8,
};

fn isLinkMarkerAt(text: []const u8, index: usize) bool {
    return index + 2 < text.len and
        text[index] == 0xEE and
        text[index + 1] == 0x80 and
        text[index + 2] >= 0x80 and text[index + 2] <= 0x83;
}

pub fn finalizeLinkRow(
    allocator: Allocator,
    styled_in: []const u8,
    plain_in: []const u8,
    entry_index: usize,
    rendered_row: usize,
    occurrences: []const RefOccurrence,
    active_occ: *?usize,
    next_occ: *usize,
    active_unavail: *bool,
    focused_anchor: ?LinkAnchor,
    color: bool,
    out_links: *std.ArrayList(RenderedLinkSpan),
) Allocator.Error!FinalizedLinkRow {
    var out_plain: std.ArrayList(u8) = .empty;
    errdefer out_plain.deinit(allocator);

    var span_start_col: ?usize = if (active_occ.* != null) 0 else null;
    var span_occ_for_plain: ?usize = active_occ.*;
    var plain_next_occ: usize = next_occ.*;
    var col: usize = 0;

    var pi: usize = 0;
    while (pi < plain_in.len) {
        if (std.mem.startsWith(u8, plain_in[pi..], link_start_bytes)) {
            if (plain_next_occ < occurrences.len) {
                span_occ_for_plain = plain_next_occ;
                span_start_col = col;
                plain_next_occ += 1;
            }
            pi += link_start_bytes.len;
            continue;
        }
        if (std.mem.startsWith(u8, plain_in[pi..], link_end_bytes)) {
            if (span_occ_for_plain) |occ_idx| {
                const start_c = span_start_col orelse col;
                if (col > start_c and occ_idx < occurrences.len) {
                    try out_links.append(allocator, .{
                        .rendered_row = rendered_row,
                        .start_col = start_c,
                        .end_col = col,
                        .entry_index = entry_index,
                        .occurrence_index = occurrences[occ_idx].occurrence_index,
                        .delegation_id = try allocator.dupe(u8, occurrences[occ_idx].delegation_id),
                    });
                }
            }
            span_occ_for_plain = null;
            span_start_col = null;
            pi += link_end_bytes.len;
            continue;
        }
        if (std.mem.startsWith(u8, plain_in[pi..], unavail_start_bytes)) {
            pi += unavail_start_bytes.len;
            continue;
        }
        if (std.mem.startsWith(u8, plain_in[pi..], unavail_end_bytes)) {
            pi += unavail_end_bytes.len;
            continue;
        }
        var seg_end = pi + 1;
        while (seg_end < plain_in.len and !isLinkMarkerAt(plain_in, seg_end)) {
            seg_end += 1;
        }
        while (pi < seg_end) {
            const g = codeshape.nextGrapheme(plain_in[0..seg_end], pi);
            const end = pi + g.len;
            try out_plain.appendSlice(allocator, plain_in[pi..end]);
            col += g.width;
            pi = end;
        }
    }

    if (span_occ_for_plain) |occ_idx| {
        const start_c = span_start_col orelse col;
        if (col > start_c and occ_idx < occurrences.len) {
            try out_links.append(allocator, .{
                .rendered_row = rendered_row,
                .start_col = start_c,
                .end_col = col,
                .entry_index = entry_index,
                .occurrence_index = occurrences[occ_idx].occurrence_index,
                .delegation_id = try allocator.dupe(u8, occurrences[occ_idx].delegation_id),
            });
        }
    }

    var out_styled: std.ArrayList(u8) = .empty;
    errdefer out_styled.deinit(allocator);

    if (color) {
        if (active_occ.*) |occ_idx| {
            const is_focused = focused_anchor != null and occ_idx < occurrences.len and
                focused_anchor.?.eql(.{ .entry_index = entry_index, .occurrence_index = occurrences[occ_idx].occurrence_index });
            try out_styled.appendSlice(allocator, if (is_focused) focused_link_style else pal.inline_code ++ pal.bold);
        } else if (active_unavail.*) {
            try out_styled.appendSlice(allocator, pal.muted);
        }
    }

    var si: usize = 0;
    while (si < styled_in.len) {
        if (styled_in[si] == 0x1b) {
            const esc = codeshape.escapeSequenceLen(styled_in, si);
            if (esc > 0) {
                if (active_occ.* == null and !active_unavail.*) {
                    try out_styled.appendSlice(allocator, styled_in[si .. si + esc]);
                }
                si += esc;
                continue;
            }
        }
        if (std.mem.startsWith(u8, styled_in[si..], link_start_bytes)) {
            if (next_occ.* < occurrences.len) {
                const occ_idx = next_occ.*;
                active_occ.* = occ_idx;
                next_occ.* += 1;
                if (color) {
                    const is_focused = focused_anchor != null and
                        focused_anchor.?.eql(.{ .entry_index = entry_index, .occurrence_index = occurrences[occ_idx].occurrence_index });
                    try out_styled.appendSlice(allocator, if (is_focused) focused_link_style else pal.inline_code ++ pal.bold);
                }
            }
            si += link_start_bytes.len;
            continue;
        }
        if (std.mem.startsWith(u8, styled_in[si..], link_end_bytes)) {
            active_occ.* = null;
            if (color) try out_styled.appendSlice(allocator, ansi_reset);
            si += link_end_bytes.len;
            continue;
        }
        if (std.mem.startsWith(u8, styled_in[si..], unavail_start_bytes)) {
            active_unavail.* = true;
            if (color) try out_styled.appendSlice(allocator, pal.muted);
            si += unavail_start_bytes.len;
            continue;
        }
        if (std.mem.startsWith(u8, styled_in[si..], unavail_end_bytes)) {
            active_unavail.* = false;
            if (color) try out_styled.appendSlice(allocator, ansi_reset);
            si += unavail_end_bytes.len;
            continue;
        }
        const seq = codeshape.utf8SequenceLen(styled_in[si]);
        const end = @min(si + seq, styled_in.len);
        try out_styled.appendSlice(allocator, styled_in[si..end]);
        si = end;
    }

    if (color and (active_occ.* != null or active_unavail.*)) {
        try out_styled.appendSlice(allocator, ansi_reset);
    }

    return .{
        .text = try out_styled.toOwnedSlice(allocator),
        .plain = try out_plain.toOwnedSlice(allocator),
    };
}

fn formatModelThinking(buf: []u8, model: []const u8, effort: []const u8) []const u8 {
    if (model.len > 0 and effort.len > 0) {
        return std.fmt.bufPrint(buf, "{s} · thinking: {s}", .{ model, effort }) catch model;
    }
    if (model.len > 0) return model;
    if (effort.len > 0) {
        return std.fmt.bufPrint(buf, "thinking: {s}", .{effort}) catch effort;
    }
    return "";
}

fn stateColor(state: JobState) []const u8 {
    return switch (state) {
        .needs_you => pal.number,
        .ready => pal.string,
        .failed, .contact_lost => pal.negation,
        .paused => pal.keyword,
        .running => pal.entity,
        .scheduled, .waiting, .queued, .handled => pal.muted,
    };
}

fn truncateToCols(allocator: Allocator, text: []const u8, max_cols: usize) Allocator.Error![]u8 {
    if (max_cols == 0) return allocator.dupe(u8, "");
    if (codeshape.displayWidth(text) <= max_cols) return allocator.dupe(u8, text);
    if (max_cols == 1) return allocator.dupe(u8, "…");
    var index: usize = 0;
    var cols: usize = 0;
    const budget = max_cols - 1;
    while (index < text.len) {
        const grapheme = codeshape.nextGrapheme(text, index);
        if (cols + grapheme.width > budget) break;
        cols += grapheme.width;
        index += grapheme.len;
    }
    return std.fmt.allocPrint(allocator, "{s}…", .{text[0..index]});
}

fn padOrClipRow(allocator: Allocator, line: []const u8, width: usize) Allocator.Error![]u8 {
    if (width == 0) return allocator.dupe(u8, "");
    const vis = codeshape.displayWidth(line);
    if (vis <= width) return allocator.dupe(u8, line);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var cols: usize = 0;
    var i: usize = 0;
    var saw_ansi = false;
    while (i < line.len) {
        if (line[i] == 0x1b) {
            const esc = codeshape.escapeSequenceLen(line, i);
            if (esc > 0) {
                saw_ansi = true;
                try out.appendSlice(allocator, line[i .. i + esc]);
                i += esc;
                continue;
            }
        }
        const grapheme = codeshape.nextGrapheme(line, i);
        const end = @min(i + grapheme.len, line.len);
        if (cols + grapheme.width > width -| 1) {
            if (width >= 1) try out.appendSlice(allocator, "…");
            break;
        }
        try out.appendSlice(allocator, line[i..end]);
        cols += grapheme.width;
        i = end;
    }
    if (saw_ansi) try out.appendSlice(allocator, ansi_reset);
    return out.toOwnedSlice(allocator);
}

fn exactCellRow(allocator: Allocator, line: []const u8, width: usize) Allocator.Error![]u8 {
    const clipped = try padOrClipRow(allocator, line, width);
    const vis = codeshape.displayWidth(clipped);
    if (vis >= width) return clipped;
    defer allocator.free(clipped);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, clipped);
    try out.appendNTimes(allocator, ' ', width - vis);
    return out.toOwnedSlice(allocator);
}

fn makeRuleRow(allocator: Allocator, width: usize, color: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (color) try out.appendSlice(allocator, pal.guide);
    for (0..width) |_| try out.appendSlice(allocator, "─");
    if (color) try out.appendSlice(allocator, ansi_reset);
    return out.toOwnedSlice(allocator);
}

const work_cue_prefix = " Work · ";
const work_cue_sep = " · ";
const work_cue_suffix = " ›";
const work_cue_suffix_hint = " · Ctrl+T ›";

const CuePart = struct {
    text: []const u8,
    style: []const u8,
    count: usize = 0,
};

const WorkCueSummary = struct {
    need_you: usize = 0,
    running: usize = 0,
    waiting: usize = 0,
    queued: usize = 0,
    paused: usize = 0,
    contact_lost: usize = 0,
    other: usize = 0,
    armed: usize = 0,
    active_total: usize = 0,
    single_entry: ?store_mod.WorkEntry = null,
};

fn summarizeWorkCue(projection: store_mod.WorkProjection) WorkCueSummary {
    var summary: WorkCueSummary = .{
        .armed = projection.armed_count,
    };
    var entry_need_you: usize = 0;
    var first_non_armed: ?store_mod.WorkEntry = null;

    for (projection.entries) |entry| {
        if (entry.obligation == null and entry.recent) continue;
        if (!entry.armed() and first_non_armed == null) first_non_armed = entry;
        if (entry.obligation != null) {
            entry_need_you += 1;
            continue;
        }
        if (entry.armed()) continue;
        switch (entry.guard.state) {
            .running => summary.running += 1,
            .waiting => summary.waiting += 1,
            .queued => summary.queued += 1,
            .paused => summary.paused += 1,
            .contact_lost => summary.contact_lost += 1,
            else => summary.other += 1,
        }
    }

    summary.need_you = @max(projection.need_you, entry_need_you);
    summary.active_total = summary.need_you + projection.ambient;
    const counted_non_armed = summary.running + summary.waiting + summary.queued +
        summary.paused + summary.contact_lost + summary.other;
    if (counted_non_armed == 0 and projection.ambient > projection.armed_count) {
        summary.other = projection.ambient - projection.armed_count;
    }
    if (summary.armed == 0 and summary.active_total == 1) {
        summary.single_entry = first_non_armed;
    }
    return summary;
}

fn appendCueSegment(
    out: *std.ArrayList(u8),
    allocator: Allocator,
    style: []const u8,
    text: []const u8,
    color: bool,
) Allocator.Error!void {
    if (color and style.len != 0) try out.appendSlice(allocator, style);
    try out.appendSlice(allocator, text);
    if (color and style.len != 0) try out.appendSlice(allocator, ansi_reset);
}

fn renderWorkCueParts(
    allocator: Allocator,
    tmp: Allocator,
    parts: []const CuePart,
    suffix: []const u8,
    cols: usize,
    color: bool,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendCueSegment(&out, tmp, pal.muted, work_cue_prefix, color);
    for (parts, 0..) |part, idx| {
        if (idx > 0) try appendCueSegment(&out, tmp, pal.muted, work_cue_sep, color);
        try appendCueSegment(&out, tmp, part.style, part.text, color);
    }
    try appendCueSegment(&out, tmp, pal.muted, suffix, color);
    return try padOrClipRow(allocator, out.items, cols);
}

pub fn formatWorkCue(allocator: Allocator, projection: store_mod.WorkProjection, cols: usize, color: bool) Allocator.Error!?[]u8 {
    return formatWorkCueAt(allocator, projection, cols, color, projection.captured_at_ms);
}

pub fn formatWorkCueAt(allocator: Allocator, projection: store_mod.WorkProjection, cols: usize, color: bool, now_ms: i64) Allocator.Error!?[]u8 {
    if (cols == 0 or (projection.need_you == 0 and projection.ambient == 0)) return null;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    const summary = summarizeWorkCue(projection);
    const chrome_cols = codeshape.displayWidth(work_cue_prefix) + codeshape.displayWidth(work_cue_suffix);
    const chrome_hint_cols = codeshape.displayWidth(work_cue_prefix) + codeshape.displayWidth(work_cue_suffix_hint);
    const sep_cols = codeshape.displayWidth(work_cue_sep);
    const need_you_style = pal.number ++ pal.bold;

    if (summary.single_entry) |entry| {
        const is_need_you = entry.obligation != null;
        const status_label = if (is_need_you) "need you" else entry.guard.state.shortLabel();
        const status_style = if (is_need_you) need_you_style else stateColor(entry.guard.state);
        const safe_title = try singleLineClean(tmp, entry.title);
        const status_cols = codeshape.displayWidth(status_label);
        const fixed_hint_cols = chrome_hint_cols + sep_cols + status_cols;
        const fixed_cols = chrome_cols + sep_cols + status_cols;

        if (safe_title.len > 0 and cols >= fixed_hint_cols + 6) {
            const shown_title = try truncateToCols(tmp, safe_title, cols - fixed_hint_cols);
            return try renderWorkCueParts(allocator, tmp, &.{
                .{ .text = shown_title, .style = pal.default_fg },
                .{ .text = status_label, .style = status_style },
            }, work_cue_suffix_hint, cols, color);
        }
        if (safe_title.len > 0 and cols >= fixed_cols + 6) {
            const shown_title = try truncateToCols(tmp, safe_title, cols - fixed_cols);
            return try renderWorkCueParts(allocator, tmp, &.{
                .{ .text = shown_title, .style = pal.default_fg },
                .{ .text = status_label, .style = status_style },
            }, work_cue_suffix, cols, color);
        }

        const compact_label = try std.fmt.allocPrint(tmp, "1 {s}", .{status_label});
        const compact_cols = codeshape.displayWidth(compact_label);
        if (chrome_hint_cols + compact_cols <= cols) {
            return try renderWorkCueParts(allocator, tmp, &.{
                .{ .text = compact_label, .style = status_style },
            }, work_cue_suffix_hint, cols, color);
        }
        const compact_text = if (chrome_cols + compact_cols <= cols) compact_label else "1";
        return try renderWorkCueParts(allocator, tmp, &.{
            .{ .text = compact_text, .style = status_style },
        }, work_cue_suffix, cols, color);
    }

    const BucketSpec = struct {
        count: usize,
        noun: []const u8,
        style: []const u8,
    };
    const specs = [_]BucketSpec{
        .{ .count = summary.need_you, .noun = "need you", .style = need_you_style },
        .{ .count = summary.running, .noun = "running", .style = stateColor(.running) },
        .{ .count = summary.waiting, .noun = "waiting", .style = stateColor(.waiting) },
        .{ .count = summary.queued, .noun = "queued", .style = stateColor(.queued) },
        .{ .count = summary.paused, .noun = "paused", .style = stateColor(.paused) },
        .{ .count = summary.contact_lost, .noun = "contact lost", .style = stateColor(.contact_lost) },
        .{ .count = summary.other, .noun = "active", .style = pal.muted },
        .{ .count = summary.armed, .noun = "armed", .style = pal.muted },
    };
    var use_hint = false;
    for (specs) |spec| {
        if (spec.count == 0) continue;
        const first_label = try std.fmt.allocPrint(tmp, "{d} {s}", .{ spec.count, spec.noun });
        use_hint = chrome_hint_cols + codeshape.displayWidth(first_label) <= cols;
        break;
    }
    const suffix = if (use_hint) work_cue_suffix_hint else work_cue_suffix;
    var parts: std.ArrayList(CuePart) = .empty;
    var used_cols = if (use_hint) chrome_hint_cols else chrome_cols;
    var primary_style: []const u8 = pal.muted;
    var saw_bucket = false;
    var overflowed = false;
    var shown_count: usize = 0;

    for (specs) |spec| {
        if (spec.count == 0) continue;
        if (!saw_bucket) {
            primary_style = spec.style;
            saw_bucket = true;
        }
        const label = try std.fmt.allocPrint(tmp, "{d} {s}", .{ spec.count, spec.noun });
        const extra = (if (parts.items.len > 0) sep_cols else 0) + codeshape.displayWidth(label);
        if (used_cols + extra > cols) {
            overflowed = true;
            break;
        }
        try parts.append(tmp, .{ .text = label, .style = spec.style, .count = spec.count });
        used_cols += extra;
        shown_count += spec.count;
    }

    if (parts.items.len == 0) {
        const total_label = try std.fmt.allocPrint(tmp, "{d}", .{summary.active_total});
        return try renderWorkCueParts(allocator, tmp, &.{
            .{ .text = total_label, .style = primary_style },
        }, work_cue_suffix, cols, color);
    }

    if (overflowed) {
        while (true) {
            const hidden_count = summary.active_total -| shown_count;
            if (hidden_count == 0) break;
            const more_label = try std.fmt.allocPrint(tmp, "+{d}", .{hidden_count});
            if (used_cols + sep_cols + codeshape.displayWidth(more_label) <= cols) {
                try parts.append(tmp, .{ .text = more_label, .style = pal.muted });
                break;
            }
            if (parts.items.len <= 1) break;
            const popped = parts.pop().?;
            used_cols -|= sep_cols + codeshape.displayWidth(popped.text);
            shown_count -|= popped.count;
        }
    } else if (summary.armed != 0) {
        var added_armed: usize = 0;
        for (projection.entries) |entry| {
            if (!entry.armed()) continue;
            const detail_raw = (try side_rail.subtitle(tmp, entry, now_ms)) orelse "";
            const safe_detail = try singleLineClean(tmp, detail_raw);
            const item = if (safe_detail.len > 0)
                try std.fmt.allocPrint(tmp, "{s} #{d} {s}", .{ side_rail.glyph(entry), entry.numeric_id, safe_detail })
            else
                try std.fmt.allocPrint(tmp, "{s} #{d}", .{ side_rail.glyph(entry), entry.numeric_id });
            const extra = sep_cols + codeshape.displayWidth(item);
            if (used_cols + extra <= cols) {
                try parts.append(tmp, .{ .text = item, .style = pal.muted });
                used_cols += extra;
                added_armed += 1;
            } else if (added_armed == 0 and cols >= used_cols + sep_cols + 8) {
                const clipped_item = try truncateToCols(tmp, item, cols - used_cols - sep_cols);
                try parts.append(tmp, .{ .text = clipped_item, .style = pal.muted });
                break;
            } else {
                break;
            }
        }
    }

    return try renderWorkCueParts(allocator, tmp, parts.items, suffix, cols, color);
}

pub fn buildProjectRoots(allocator: Allocator, projection: store_mod.WorkProjection) Allocator.Error![][]const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    errdefer roots.deinit(allocator);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    for (projection.entries) |entry| {
        if (entry.recent) continue;
        const slot = try seen.getOrPut(allocator, entry.target_root);
        if (!slot.found_existing) try roots.append(allocator, entry.target_root);
    }
    std.mem.sort([]const u8, roots.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return roots.toOwnedSlice(allocator);
}

pub const SpacesContext = struct {
    catalog: places_mod.PlaceCatalog = .{},
    assistant_mode: bool = false,
    assistant_dir: ?[]const u8 = null,
    home_dir: ?[]const u8 = null,
};

pub fn homeRelativeSuffix(path: []const u8, home: ?[]const u8) ?[]const u8 {
    const raw_home = home orelse return null;
    if (!std.fs.path.isAbsolute(raw_home)) return null;
    const prefix = std.mem.trimEnd(u8, raw_home, "/");
    if (std.mem.eql(u8, path, prefix) or (prefix.len == 0 and std.mem.eql(u8, path, "/"))) return "";
    if (path.len > prefix.len and path[prefix.len] == '/' and std.mem.startsWith(u8, path, prefix)) return path[prefix.len..];
    return null;
}

pub fn isAssistantStateDir(path: []const u8, home: ?[]const u8, assistant_dir: ?[]const u8) bool {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return false;
    if (assistant_dir) |dir| {
        const trimmed_dir = std.mem.trimEnd(u8, dir, "/");
        if (trimmed_dir.len > 0 and std.mem.eql(u8, trimmed, trimmed_dir)) return true;
    }
    if (std.mem.eql(u8, trimmed, "~/.simplex/assistant")) return true;
    if (home) |raw_home| {
        if (homeRelativeSuffix(trimmed, raw_home)) |suffix| {
            if (std.mem.eql(u8, suffix, "/.simplex/assistant")) return true;
        }
    } else if (std.mem.endsWith(u8, trimmed, "/.simplex/assistant")) {
        return true;
    }
    return false;
}

pub fn isAssistantDirTarget(path: []const u8, spaces: SpacesContext) bool {
    return spaces.assistant_mode and isAssistantStateDir(path, spaces.home_dir, spaces.assistant_dir);
}

pub fn targetScopeLabel(target_root: []const u8, roots: []const []const u8, spaces: SpacesContext) []const u8 {
    if (target_root.len == 0) return "";
    if (isAssistantDirTarget(target_root, spaces)) return "assistant";
    if (spaces.catalog.findByPath(target_root)) |place| return place.slug;
    return repoLabel(target_root, roots);
}

pub fn repoLabel(root: []const u8, roots: []const []const u8) []const u8 {
    if (root.len == 0) return "Unknown project";
    var suffix = std.fs.path.basename(root);
    while (true) {
        var unique = true;
        for (roots) |other| {
            if (std.mem.eql(u8, root, other) or !std.mem.endsWith(u8, other, suffix)) continue;
            const offset = other.len - suffix.len;
            if (offset == 0 or other[offset - 1] == '/') {
                unique = false;
                break;
            }
        }
        if (unique or suffix.len == root.len) return suffix;
        const offset = root.len - suffix.len;
        const parent = std.mem.lastIndexOfScalar(u8, root[0..offset -| 1], '/');
        suffix = root[if (parent) |slash| slash + 1 else 0..];
    }
}

pub fn spaceLabel(
    entry: store_mod.WorkEntry,
    roots: []const []const u8,
    spaces: SpacesContext,
) []const u8 {
    if (entry.target_root.len == 0) return "";
    if (isAssistantDirTarget(entry.target_root, spaces)) return "assistant";
    if (spaces.catalog.findByPath(entry.target_root)) |place| {
        return place.slug;
    }
    if (store_mod.normalizeWorkspaceName(entry.target_root)) |normalized| {
        return normalized;
    }
    return repoLabel(entry.target_root, roots);
}

pub fn formatBoundaryFull(allocator: Allocator, entry: store_mod.WorkEntry) Allocator.Error![]u8 {
    const base: []u8 = switch (entry.isolation) {
        .remote => if (entry.boundary_profile) |profile|
            try std.fmt.allocPrint(allocator, "remote:{s}", .{profile})
        else
            try allocator.dupe(u8, "remote"),
        .container => if (entry.boundary_profile) |profile|
            try std.fmt.allocPrint(allocator, "container:{s}", .{profile})
        else
            try allocator.dupe(u8, "container"),
        .worktree => try allocator.dupe(u8, "worktree"),
        .shared, .readonly => try allocator.dupe(u8, if (entry.location == .remote) "remote" else "local"),
    };
    if (entry.execution_host) |host| {
        if (host.len > 0) {
            defer allocator.free(base);
            return std.fmt.allocPrint(allocator, "{s} ({s})", .{ base, host });
        }
    }
    return base;
}

pub fn formatBoundaryCompact(allocator: Allocator, entry: store_mod.WorkEntry) Allocator.Error![]u8 {
    return switch (entry.isolation) {
        .remote => if (entry.boundary_profile) |profile|
            std.fmt.allocPrint(allocator, "r:{s}", .{profile})
        else
            allocator.dupe(u8, "r"),
        .container => if (entry.boundary_profile) |profile|
            std.fmt.allocPrint(allocator, "c:{s}", .{profile})
        else
            allocator.dupe(u8, "c"),
        .worktree => allocator.dupe(u8, "wt"),
        .shared, .readonly => allocator.dupe(u8, if (entry.location == .remote) "r" else ""),
    };
}

pub fn formatAccessLabel(entry: store_mod.WorkEntry) []const u8 {
    return if (entry.isolation == .readonly) "read-only" else "readwrite";
}

pub fn canCancelWorkEntry(entry: store_mod.WorkEntry) bool {
    return !entry.recent and (entry.actions.cancel or entry.actions.drop or (entry.actions.steer and entry.guard.state.isActive()));
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn isRecentCanceled(entry: store_mod.WorkEntry) bool {
    if (entry.canceled) return true;
    const eligible = entry.guard.state == .failed or (entry.guard.state == .handled and !entry.reported);
    if (!eligible) return false;
    return containsAsciiIgnoreCase(entry.context, "cancel") or
        containsAsciiIgnoreCase(entry.context, "dismissed") or
        containsAsciiIgnoreCase(entry.context, "dropped");
}

const RecentStatusKind = enum {
    done,
    failed,
    canceled,
};

const RecentStatus = struct {
    kind: RecentStatusKind,
    glyph: []const u8,
    label: []const u8,
    accent: []const u8,
};

fn recentStatus(entry: store_mod.WorkEntry) RecentStatus {
    if (isRecentCanceled(entry)) {
        return .{ .kind = .canceled, .glyph = "⊘", .label = "Canceled", .accent = pal.muted };
    }
    if (entry.guard.state == .failed or entry.obligation == .failure) {
        return .{ .kind = .failed, .glyph = "×", .label = "Failed", .accent = pal.negation };
    }
    return .{ .kind = .done, .glyph = "✓", .label = "Succeeded", .accent = pal.string };
}

pub fn entryStatusLabel(entry: store_mod.WorkEntry) []const u8 {
    if (entry.recent) return recentStatus(entry).label;
    if (entry.obligation) |kind| return switch (kind) {
        .answer => "Answer",
        .review => "Review",
        .failure => "Failed",
        .overdue_wake => "Overdue",
    };
    if (entry.armed()) {
        if (entry.workflow.wake) |wake| {
            if (wake.trigger.watch != null) return "Watching";
            if (wake.trigger.barrier != null) return "Waiting";
        }
        return "Scheduled";
    }
    return switch (entry.guard.state) {
        .running => "Running",
        .queued => "Queued",
        .waiting => "Waiting",
        .paused => "Paused",
        .contact_lost => "Offline",
        .ready => "Completed",
        .handled => if (entry.reported) "Reported" else "Handled",
        .failed => "Failed",
        .needs_you => "Needs you",
        .scheduled => "Scheduled",
    };
}

fn entryGlyphAndAccent(entry: store_mod.WorkEntry) struct { glyph: []const u8, accent: []const u8 } {
    if (entry.recent) {
        const st = recentStatus(entry);
        return .{ .glyph = st.glyph, .accent = st.accent };
    }
    if (entry.obligation) |kind| {
        return switch (kind) {
            .failure => .{ .glyph = "×", .accent = pal.negation },
            else => .{ .glyph = "◆", .accent = pal.number },
        };
    }
    if (entry.armed()) {
        if (entry.workflow.wake) |wake| {
            if (wake.trigger.watch != null) return .{ .glyph = "◎", .accent = pal.keyword };
            if (wake.trigger.barrier != null) return .{ .glyph = "⫘", .accent = pal.keyword };
        }
        return .{ .glyph = "◷", .accent = pal.keyword };
    }
    return switch (entry.guard.state) {
        .running => .{ .glyph = "●", .accent = pal.entity },
        .queued, .waiting => .{ .glyph = "○", .accent = pal.muted },
        .paused, .contact_lost => .{ .glyph = "∥", .accent = pal.number },
        else => .{ .glyph = "●", .accent = pal.entity },
    };
}

fn stateGlyph(state: JobState) []const u8 {
    return switch (state) {
        .ready, .handled => "✓",
        .failed, .contact_lost => "×",
        .needs_you => "◆",
        .running => "●",
        .scheduled => "◷",
        .queued, .waiting, .paused => "○",
    };
}

fn formatElapsedCompact(allocator: Allocator, timestamp_ms: i64, now_ms: i64) Allocator.Error![]u8 {
    if (timestamp_ms <= 0 or now_ms <= 0) return allocator.dupe(u8, "");
    if (now_ms <= timestamp_ms) return allocator.dupe(u8, "now");
    const secs = @divFloor(now_ms - timestamp_ms, 1000);
    if (secs < 5) return allocator.dupe(u8, "now");
    if (secs < 60) return std.fmt.allocPrint(allocator, "{d}s", .{secs});
    if (secs < 3600) return std.fmt.allocPrint(allocator, "{d}m", .{@divFloor(secs, 60)});
    if (secs < 86_400) return std.fmt.allocPrint(allocator, "{d}h", .{@divFloor(secs, 3600)});
    return std.fmt.allocPrint(allocator, "{d}d", .{@divFloor(secs, 86_400)});
}

fn formatCompactAge(allocator: Allocator, entry: store_mod.WorkEntry, now_ms: i64) Allocator.Error![]u8 {
    if (entry.overdue_ms) |duration| {
        return std.fmt.allocPrint(allocator, "-{f}", .{store_mod.wakeDuration(duration)});
    }
    if (entry.armed()) {
        if (entry.workflow.wake) |wake| {
            const trigger = wake.trigger;
            if (trigger.barrier) |barrier| {
                return std.fmt.allocPrint(allocator, "after {d}/{d}", .{ entry.barrier_done, barrier.after.len });
            }
            if (trigger.watch != null) {
                if (side_rail.countdownDeadline(entry)) |next| {
                    if (next > now_ms) {
                        return std.fmt.allocPrint(allocator, "in {f}", .{store_mod.wakeDuration(next -| now_ms)});
                    }
                }
                return allocator.dupe(u8, "watch");
            }
            if (trigger.run_after_ms) |due| {
                return if (due <= now_ms)
                    allocator.dupe(u8, "due")
                else
                    std.fmt.allocPrint(allocator, "in {f}", .{store_mod.wakeDuration(due -| now_ms)});
            }
        }
        return allocator.dupe(u8, "sched");
    }
    const ts = if (entry.recent) entry.recent_ms else if (entry.opened_ms > 0) entry.opened_ms else entry.created_at_ms;
    return formatElapsedCompact(allocator, ts, now_ms);
}

fn singleLineClean(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    const safe = try store_mod.sanitizePublicText(allocator, text);
    defer allocator.free(safe);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (safe) |byte| {
        if (byte == '\n' or byte == '\r' or byte == '\t') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                try out.append(allocator, ' ');
            }
        } else {
            try out.append(allocator, byte);
        }
    }
    const trimmed = std.mem.trim(u8, out.items, " ");
    const result = try allocator.dupe(u8, trimmed);
    out.deinit(allocator);
    return result;
}

pub fn matchesWorkFilter(
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    roots: []const []const u8,
    spaces: SpacesContext,
    place_scope: ?[]const u8,
    raw_query: []const u8,
) Allocator.Error!bool {
    const sp = spaceLabel(entry, roots, spaces);

    if (place_scope) |scope| {
        const trimmed_scope = std.mem.trim(u8, scope, " \t");
        if (trimmed_scope.len > 0) {
            const matched_slug = sp.len > 0 and std.ascii.eqlIgnoreCase(sp, trimmed_scope);
            const matched_catalog = if (spaces.catalog.find(trimmed_scope)) |place|
                std.mem.eql(u8, std.mem.trimEnd(u8, entry.target_root, "/"), std.mem.trimEnd(u8, place.path, "/"))
            else
                false;
            if (!matched_slug and !matched_catalog) return false;
        }
    }

    const query = std.mem.trim(u8, raw_query, " \t\r\n");
    if (query.len == 0) return true;

    const boundary_full = try formatBoundaryFull(tmp, entry);
    const boundary_compact = try formatBoundaryCompact(tmp, entry);
    const status_lbl = entryStatusLabel(entry);
    var id_buf: [32]u8 = undefined;
    const id_hash = std.fmt.bufPrint(&id_buf, "#{d}", .{entry.numeric_id}) catch "";

    var tokens = std.mem.tokenizeAny(u8, query, " \t");
    while (tokens.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "@") or
            startsWithAsciiIgnoreCase(tok, "area:") or
            startsWithAsciiIgnoreCase(tok, "project:") or
            startsWithAsciiIgnoreCase(tok, "space:"))
        {
            const needle = if (tok[0] == '@')
                tok[1..]
            else if (std.mem.indexOfScalar(u8, tok, ':')) |colon|
                tok[colon + 1 ..]
            else
                "";
            if (needle.len == 0) continue;
            if (!containsAsciiIgnoreCase(sp, needle) and !containsAsciiIgnoreCase(entry.target_root, needle)) {
                return false;
            }
            continue;
        }
        if (startsWithAsciiIgnoreCase(tok, "remote:") or startsWithAsciiIgnoreCase(tok, "r:")) {
            const colon = std.mem.indexOfScalar(u8, tok, ':').?;
            const needle = tok[colon + 1 ..];
            if (entry.isolation != .remote and entry.location != .remote) return false;
            if (needle.len > 0) {
                const prof = entry.boundary_profile orelse "";
                const host = entry.execution_host orelse "";
                if (!containsAsciiIgnoreCase(prof, needle) and !containsAsciiIgnoreCase(host, needle)) return false;
            }
            continue;
        }
        if (startsWithAsciiIgnoreCase(tok, "container:") or startsWithAsciiIgnoreCase(tok, "c:")) {
            const colon = std.mem.indexOfScalar(u8, tok, ':').?;
            const needle = tok[colon + 1 ..];
            if (entry.isolation != .container) return false;
            if (needle.len > 0) {
                const prof = entry.boundary_profile orelse "";
                if (!containsAsciiIgnoreCase(prof, needle)) return false;
            }
            continue;
        }
        if (startsWithAsciiIgnoreCase(tok, "host:")) {
            const needle = tok["host:".len..];
            if (needle.len == 0) continue;
            const prof = entry.boundary_profile orelse "";
            const host = entry.execution_host orelse "";
            if (!containsAsciiIgnoreCase(host, needle) and !containsAsciiIgnoreCase(prof, needle)) return false;
            continue;
        }
        if (startsWithAsciiIgnoreCase(tok, "boundary:") or startsWithAsciiIgnoreCase(tok, "iso:")) {
            const colon = std.mem.indexOfScalar(u8, tok, ':').?;
            const needle = tok[colon + 1 ..];
            if (needle.len == 0) continue;
            if (!containsAsciiIgnoreCase(boundary_full, needle) and !containsAsciiIgnoreCase(boundary_compact, needle)) return false;
            continue;
        }

        const matched = containsAsciiIgnoreCase(id_hash, tok) or
            containsAsciiIgnoreCase(entry.id, tok) or
            containsAsciiIgnoreCase(entry.title, tok) or
            containsAsciiIgnoreCase(sp, tok) or
            containsAsciiIgnoreCase(entry.target_root, tok) or
            containsAsciiIgnoreCase(boundary_full, tok) or
            (boundary_compact.len > 0 and containsAsciiIgnoreCase(boundary_compact, tok)) or
            (entry.execution_host != null and containsAsciiIgnoreCase(entry.execution_host.?, tok)) or
            containsAsciiIgnoreCase(status_lbl, tok);
        if (!matched) return false;
    }
    return true;
}

fn startsWithAsciiIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

pub fn buildWorkChoices(allocator: Allocator, projection: store_mod.WorkProjection, tab: WorkTab) Allocator.Error![]store_mod.WorkEntry {
    var choices: std.ArrayList(store_mod.WorkEntry) = .empty;
    errdefer choices.deinit(allocator);
    for (projection.entries) |entry| {
        const show = switch (tab) {
            .now => !entry.recent,
            .recent => entry.recent,
        };
        if (show) try choices.append(allocator, entry);
    }
    return choices.toOwnedSlice(allocator);
}

pub fn buildFilteredWorkChoices(
    allocator: Allocator,
    projection: store_mod.WorkProjection,
    tab: WorkTab,
    roots: []const []const u8,
    spaces: SpacesContext,
    place_scope: ?[]const u8,
    filter_query: []const u8,
) Allocator.Error![]store_mod.WorkEntry {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var choices: std.ArrayList(store_mod.WorkEntry) = .empty;
    errdefer choices.deinit(allocator);
    for (projection.entries) |entry| {
        const show = switch (tab) {
            .now => !entry.recent,
            .recent => entry.recent,
        };
        if (!show) continue;
        if (try matchesWorkFilter(tmp, entry, roots, spaces, place_scope, filter_query)) {
            try choices.append(allocator, entry);
        }
    }
    return choices.toOwnedSlice(allocator);
}

pub const PlaceOption = struct {
    slug: ?[]const u8,
    label: []const u8,
    need_you: usize = 0,
    active: usize = 0,
    recent: usize = 0,
};

pub fn buildPlaceOptions(
    allocator: Allocator,
    projection: store_mod.WorkProjection,
    roots: []const []const u8,
    spaces: SpacesContext,
    raw_query: []const u8,
) Allocator.Error![]PlaceOption {
    var needle = std.mem.trim(u8, raw_query, " \t\r\n");
    if (std.mem.startsWith(u8, needle, "@")) {
        needle = needle[1..];
    } else if (startsWithAsciiIgnoreCase(needle, "area:")) {
        needle = needle["area:".len..];
    } else if (startsWithAsciiIgnoreCase(needle, "project:")) {
        needle = needle["project:".len..];
    } else if (startsWithAsciiIgnoreCase(needle, "space:")) {
        needle = needle["space:".len..];
    }

    var total_need: usize = 0;
    var total_active: usize = 0;
    var total_recent: usize = 0;

    var per_space: std.ArrayList(PlaceOption) = .empty;
    defer per_space.deinit(allocator);

    for (spaces.catalog.places) |place| {
        if (place.slug.len == 0) continue;
        var exists = false;
        for (per_space.items) |item| {
            if (item.slug != null and std.ascii.eqlIgnoreCase(item.slug.?, place.slug)) {
                exists = true;
                break;
            }
        }
        if (!exists) {
            try per_space.append(allocator, .{ .slug = place.slug, .label = place.slug });
        }
    }

    for (projection.entries) |entry| {
        if (entry.recent) {
            total_recent += 1;
        } else {
            total_active += 1;
            if (entry.obligation != null) total_need += 1;
        }
        const slug = spaceLabel(entry, roots, spaces);
        if (slug.len == 0) continue;
        var found: ?*PlaceOption = null;
        for (per_space.items) |*item| {
            if (item.slug != null and std.ascii.eqlIgnoreCase(item.slug.?, slug)) {
                found = item;
                break;
            }
        }
        if (found == null) {
            try per_space.append(allocator, .{ .slug = slug, .label = slug });
            found = &per_space.items[per_space.items.len - 1];
        }
        if (entry.recent) {
            found.?.recent += 1;
        } else {
            found.?.active += 1;
            if (entry.obligation != null) found.?.need_you += 1;
        }
    }

    std.mem.sort(PlaceOption, per_space.items, {}, struct {
        fn lessThan(_: void, a: PlaceOption, b: PlaceOption) bool {
            if (a.need_you != b.need_you) return a.need_you > b.need_you;
            if (a.active != b.active) return a.active > b.active;
            return std.ascii.orderIgnoreCase(a.label, b.label) == .lt;
        }
    }.lessThan);

    var out: std.ArrayList(PlaceOption) = .empty;
    errdefer out.deinit(allocator);

    if (needle.len == 0 or containsAsciiIgnoreCase("All Spaces", needle)) {
        try out.append(allocator, .{
            .slug = null,
            .label = "All Spaces",
            .need_you = total_need,
            .active = total_active,
            .recent = total_recent,
        });
    }
    for (per_space.items) |item| {
        if (needle.len == 0 or containsAsciiIgnoreCase(item.label, needle)) {
            try out.append(allocator, item);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn selectedChoice(choices: []const store_mod.WorkEntry, mark: WorkMark) ?usize {
    if (mark.selected) |key| {
        for (choices, 0..) |item, index| if (std.mem.eql(u8, item.id, key)) return index;
    }
    return if (choices.len == 0) null else 0;
}

fn writeWorkRow(allocator: Allocator, rows: [][]u8, index: usize, plain: []const u8, width: usize, style: []const u8) Allocator.Error!void {
    const clipped = try padOrClipRow(allocator, plain, width);
    errdefer allocator.free(clipped);
    const row = if (style.len == 0) clipped else blk: {
        const styled = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ style, clipped, ansi_reset });
        allocator.free(clipped);
        break :blk styled;
    };
    allocator.free(rows[index]);
    rows[index] = row;
}

pub fn workActionLine(allocator: Allocator, actions: store_mod.WorkActions, tail: []const u8) Allocator.Error![]u8 {
    return workActionLineWithChoices(allocator, actions, 0, tail);
}

pub fn workActionLineWithChoices(allocator: Allocator, actions: store_mod.WorkActions, choice_count: usize, tail: []const u8) Allocator.Error![]u8 {
    var pick_buf: [24]u8 = undefined;
    const pick_hint: []const u8 = if (actions.answer and choice_count > 0)
        (if (choice_count == 1)
            "1 Pick · "
        else
            std.fmt.bufPrint(&pick_buf, "1-{d} Pick · ", .{@min(choice_count, store_mod.max_question_choices)}) catch "")
    else
        "";
    return std.fmt.allocPrint(allocator, " {s}{s}{s}{s}{s}", .{
        pick_hint,
        if (actions.answer) "a Answer · " else "",
        if (actions.steer) "s Steer · " else "",
        if (actions.handle) "d Handle · " else "",
        tail,
    });
}

fn isDiffHeaderLine(trimmed: []const u8) bool {
    return std.mem.startsWith(u8, trimmed, "diff --git ") or
        std.mem.startsWith(u8, trimmed, "@@ ") or
        std.mem.startsWith(u8, trimmed, "+++ ") or
        std.mem.startsWith(u8, trimmed, "--- ");
}

fn isRepoRelativePath(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    if (std.mem.indexOf(u8, trimmed, "://") != null) return false;

    var path = trimmed;
    if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon_idx| {
        const suffix = trimmed[colon_idx + 1 ..];
        if (suffix.len == 0) return false;
        var has_digit = false;
        for (suffix) |ch| {
            if (std.ascii.isDigit(ch)) {
                has_digit = true;
            } else if (ch != ':' and ch != '-' and ch != ',') {
                return false;
            }
        }
        if (!has_digit) return false;
        path = trimmed[0..colon_idx];
    }

    if (path.len < 3) return false;
    if (!(std.ascii.isAlphanumeric(path[0]) or path[0] == '.')) return false;

    var slash_count: usize = 0;
    var has_alpha = false;
    var has_sep_char = false;
    var prev_slash = false;
    for (path) |ch| {
        const allowed = std.ascii.isAlphanumeric(ch) or ch == '/' or ch == '.' or ch == '_' or ch == '-' or ch == '@' or ch == '+';
        if (!allowed) return false;
        if (ch == '/') {
            if (prev_slash) return false;
            slash_count += 1;
            prev_slash = true;
        } else {
            prev_slash = false;
            if (std.ascii.isAlphabetic(ch)) has_alpha = true;
            if (ch == '_' or ch == '-') has_sep_char = true;
        }
    }
    if (slash_count == 0 or !has_alpha) return false;
    if (path[path.len - 1] == '/') return true;
    if (path[0] == '.' or slash_count >= 2 or has_sep_char) return true;

    const last_slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return false;
    const base = path[last_slash + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot_idx| {
        if (dot_idx > 0 and dot_idx + 1 < base.len and
            std.ascii.isAlphanumeric(base[dot_idx - 1]) and
            std.ascii.isAlphanumeric(base[dot_idx + 1]))
        {
            return true;
        }
    }
    return false;
}

fn isLiteralTranscriptLine(raw_line: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw_line, " \t");
    if (trimmed.len == 0) return false;
    if (std.mem.startsWith(u8, trimmed, "$ ")) return true;
    if (isDiffHeaderLine(trimmed)) return true;
    if (raw_line.len >= 2 and raw_line[0] == '+' and
        (raw_line[1] != ' ' or (raw_line.len >= 3 and (raw_line[2] == ' ' or raw_line[2] == '\t'))))
    {
        return true;
    }
    if (raw_line.len >= 2 and raw_line[0] == '-' and
        ((raw_line[1] != ' ' and raw_line[1] != '-') or
            (raw_line[1] == ' ' and raw_line.len >= 3 and (raw_line[2] == ' ' or raw_line[2] == '\t'))))
    {
        return true;
    }
    if (trimmed.len >= 2 and ((trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') or (trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']'))) {
        return true;
    }
    if (std.mem.startsWith(u8, trimmed, "Commit: ") or
        std.mem.startsWith(u8, trimmed, "Patch: ") or
        std.mem.startsWith(u8, trimmed, "Artifact: "))
    {
        return true;
    }
    if (std.mem.indexOfAny(u8, trimmed, " \t") == null and std.mem.indexOfScalar(u8, trimmed, '/') != null) {
        const starts_like_path = trimmed[0] == '/' or std.mem.startsWith(u8, trimmed, "./") or std.mem.startsWith(u8, trimmed, "../");
        if (starts_like_path or isRepoRelativePath(trimmed)) {
            return true;
        }
    }
    return false;
}

fn flushCodeShapedProse(
    allocator: Allocator,
    out: *std.ArrayList([]u8),
    prose_buf: *std.ArrayList(u8),
    width: usize,
    color: bool,
    layout_mode: codeshape.LayoutMode,
    prefix: []const u8,
) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, prose_buf.items, "\n\r ");
    if (trimmed.len == 0) {
        prose_buf.clearRetainingCapacity();
        return;
    }
    const safe_width = @max(width, 1);
    const shaped = try codeshape.formatProseStyled(allocator, trimmed, safe_width, .{
        .color = color,
        .layout = layout_mode,
        .first_prefix = prefix,
        .rest_prefix = prefix,
        .prose_measure = @min(safe_width, 58),
    });
    defer codeshape.freeRows(allocator, shaped);
    for (shaped) |row| {
        try out.append(allocator, try allocator.dupe(u8, row));
    }
    prose_buf.clearRetainingCapacity();
}

fn appendCodeShapedMixed(
    allocator: Allocator,
    out: *std.ArrayList([]u8),
    text: []const u8,
    width: usize,
    color: bool,
    layout_mode: codeshape.LayoutMode,
    gutter_plain: []const u8,
    gutter_color: []const u8,
) Allocator.Error!void {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
    const prefix = if (color) gutter_color else gutter_plain;
    const prefix_cols = codeshape.displayWidth(prefix);
    const inner_width = @max(1, @max(width, 1) -| prefix_cols);

    var prose_buf: std.ArrayList(u8) = .empty;
    defer prose_buf.deinit(allocator);

    var fence: ?FenceMarker = null;
    var in_diff = false;
    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trim(u8, line, " \t");

        if (fence) |active| {
            if (prose_buf.items.len > 0) try prose_buf.append(allocator, '\n');
            try prose_buf.appendSlice(allocator, line);
            if (matchFenceMarker(trimmed)) |closing| {
                if (closing.char == active.char and closing.len >= active.len) {
                    const tail = std.mem.trim(u8, trimmed[closing.len..], " \t");
                    if (tail.len == 0) fence = null;
                }
            }
            continue;
        }

        if (matchFenceMarker(trimmed)) |opening| {
            in_diff = false;
            fence = opening;
            if (prose_buf.items.len > 0) try prose_buf.append(allocator, '\n');
            try prose_buf.appendSlice(allocator, line);
            continue;
        }

        if (isDiffHeaderLine(trimmed)) {
            in_diff = true;
        } else if (in_diff) {
            if (line.len == 0 or (line[0] != '+' and line[0] != '-' and line[0] != ' ' and line[0] != '\\')) {
                in_diff = false;
            }
        }

        if (in_diff or isLiteralTranscriptLine(line)) {
            const had_trailing_blank = prose_buf.items.len >= 2 and
                prose_buf.items[prose_buf.items.len - 1] == '\n' and
                prose_buf.items[prose_buf.items.len - 2] == '\n';
            const before_len = out.items.len;
            try flushCodeShapedProse(allocator, out, &prose_buf, width, color, layout_mode, prefix);
            if (had_trailing_blank and out.items.len > before_len) {
                try out.append(allocator, try allocator.dupe(u8, prefix));
            }
            const wrapped = try codeshape.formatLiteral(allocator, line, inner_width);
            defer codeshape.freeRows(allocator, wrapped);
            const is_cmd = std.mem.startsWith(u8, trimmed, "$ ");
            const is_diff_add = line.len >= 1 and line[0] == '+' and !std.mem.startsWith(u8, trimmed, "+++ ");
            const is_diff_del = line.len >= 1 and line[0] == '-' and !std.mem.startsWith(u8, trimmed, "--- ");
            for (wrapped) |w| {
                const formatted = if (color and is_cmd)
                    try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ prefix, pal.inline_code, w, ansi_reset })
                else if (color and is_diff_add)
                    try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ prefix, pal.string, w, ansi_reset })
                else if (color and is_diff_del)
                    try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ prefix, pal.negation, w, ansi_reset })
                else if (color)
                    try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ prefix, pal.muted, w, ansi_reset })
                else
                    try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, w });
                try out.append(allocator, formatted);
            }
            continue;
        }

        if (prose_buf.items.len > 0) try prose_buf.append(allocator, '\n');
        try prose_buf.appendSlice(allocator, line);
    }

    try flushCodeShapedProse(allocator, out, &prose_buf, width, color, layout_mode, prefix);
}

fn appendCodeShapedChoice(
    allocator: Allocator,
    tmp: Allocator,
    rows: *std.ArrayList([]u8),
    choice_owners: ?*std.ArrayList(?usize),
    choice_index: usize,
    raw_choice: []const u8,
    width: usize,
    color: bool,
    layout_mode: codeshape.LayoutMode,
    gutter_plain: []const u8,
    gutter_color: []const u8,
) Allocator.Error!void {
    const safe_width = @max(width, 1);
    const num_plain = try std.fmt.allocPrint(tmp, "{d}. ", .{choice_index + 1});
    const indent_spaces = try tmp.alloc(u8, num_plain.len);
    @memset(indent_spaces, ' ');

    const first_prefix = if (color)
        try std.fmt.allocPrint(tmp, "{s}{s}{s}{s}{s}", .{ gutter_color, pal.number, pal.bold, num_plain, ansi_reset })
    else
        try std.fmt.allocPrint(tmp, "{s}{s}", .{ gutter_plain, num_plain });

    const rest_prefix = if (color)
        try std.fmt.allocPrint(tmp, "{s}{s}", .{ gutter_color, indent_spaces })
    else
        try std.fmt.allocPrint(tmp, "{s}{s}", .{ gutter_plain, indent_spaces });

    const clean_choice = try store_mod.sanitizePublicText(tmp, raw_choice);
    const shaped = try codeshape.formatProseStyled(allocator, clean_choice, safe_width, .{
        .color = color,
        .layout = layout_mode,
        .first_prefix = first_prefix,
        .rest_prefix = rest_prefix,
        .prose_measure = @min(safe_width, 58),
    });
    defer codeshape.freeRows(allocator, shaped);

    const owner: ?usize = if (choice_index < store_mod.max_question_choices) choice_index else null;
    for (shaped) |row| {
        try rows.append(allocator, try padOrClipRow(allocator, row, safe_width));
        if (choice_owners) |owners| {
            try owners.append(allocator, owner);
        }
    }
}

fn padStyledCell(
    allocator: Allocator,
    text: []const u8,
    width: usize,
    style: []const u8,
    color: bool,
) Allocator.Error![]u8 {
    const fitted = try padOrClipRow(allocator, text, width);
    errdefer allocator.free(fitted);
    if (!color or style.len == 0) return fitted;
    const styled = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ style, fitted, ansi_reset });
    allocator.free(fitted);
    return styled;
}

const CellSeg = struct {
    text: []const u8,
    style: []const u8 = "",
};

fn segsDisplayWidth(segs: []const CellSeg) usize {
    var total: usize = 0;
    for (segs) |s| total += codeshape.displayWidth(s.text);
    return total;
}

fn renderSegsFitted(
    allocator: Allocator,
    segs: []const CellSeg,
    width: usize,
    color: bool,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var used: usize = 0;
    for (segs) |s| {
        if (used >= width) break;
        if (s.text.len == 0) continue;
        const rem = width - used;
        const seg_w = codeshape.displayWidth(s.text);
        const slice = if (seg_w <= rem) s.text else s.text[0..codeshape.nextColumnEnd(s.text, rem)];
        const slice_w = codeshape.displayWidth(slice);
        if (slice.len == 0) continue;
        if (color and s.style.len > 0) {
            try out.appendSlice(allocator, s.style);
            try out.appendSlice(allocator, slice);
            try out.appendSlice(allocator, ansi_reset);
        } else {
            try out.appendSlice(allocator, slice);
        }
        used += slice_w;
    }
    if (used < width) {
        try out.appendNTimes(allocator, ' ', width - used);
    }
    return out.toOwnedSlice(allocator);
}

fn renderLeftRightRow(
    allocator: Allocator,
    left: []const CellSeg,
    right: []const CellSeg,
    width: usize,
    color: bool,
) Allocator.Error![]u8 {
    const rw = segsDisplayWidth(right);
    if (rw >= width) {
        return renderSegsFitted(allocator, right, width, color);
    }
    const max_left = width - rw;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var lw: usize = 0;
    for (left) |s| {
        if (lw >= max_left) break;
        if (s.text.len == 0) continue;
        const rem = max_left - lw;
        const seg_w = codeshape.displayWidth(s.text);
        const slice = if (seg_w <= rem) s.text else s.text[0..codeshape.nextColumnEnd(s.text, rem)];
        const slice_w = codeshape.displayWidth(slice);
        if (slice.len == 0) continue;
        if (color and s.style.len > 0) {
            try out.appendSlice(allocator, s.style);
            try out.appendSlice(allocator, slice);
            try out.appendSlice(allocator, ansi_reset);
        } else {
            try out.appendSlice(allocator, slice);
        }
        lw += slice_w;
    }

    const gap = width -| (lw + rw);
    if (gap > 0) try out.appendNTimes(allocator, ' ', gap);

    var r_used: usize = 0;
    const r_budget = width -| (lw + gap);
    for (right) |s| {
        if (r_used >= r_budget) break;
        if (s.text.len == 0) continue;
        const rem = r_budget - r_used;
        const seg_w = codeshape.displayWidth(s.text);
        const slice = if (seg_w <= rem) s.text else s.text[0..codeshape.nextColumnEnd(s.text, rem)];
        const slice_w = codeshape.displayWidth(slice);
        if (slice.len == 0) continue;
        if (color and s.style.len > 0) {
            try out.appendSlice(allocator, s.style);
            try out.appendSlice(allocator, slice);
            try out.appendSlice(allocator, ansi_reset);
        } else {
            try out.appendSlice(allocator, slice);
        }
        r_used += slice_w;
    }
    const final_used = lw + gap + r_used;
    if (final_used < width) try out.appendNTimes(allocator, ' ', width - final_used);
    return out.toOwnedSlice(allocator);
}

fn renderSplitLine(
    allocator: Allocator,
    left_fitted: []const u8,
    div_style: []const u8,
    right_fitted: []const u8,
    color: bool,
) Allocator.Error![]u8 {
    if (color and div_style.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}{s}│{s} {s}", .{ left_fitted, div_style, ansi_reset, right_fitted });
    }
    return std.fmt.allocPrint(allocator, "{s}│ {s}", .{ left_fitted, right_fitted });
}

const WorkLayout = union(enum) {
    split: struct {
        left_cols: usize,
        divider_col: usize,
        right_start: usize,
        right_cols: usize,
        body_rows: usize,
    },
    dock: struct {
        list_rows: usize,
        dock_rows: usize,
    },
    tiny: struct {
        list_rows: usize,
    },
};

fn computeWorkLayout(cols: usize, rows: usize) WorkLayout {
    if (cols >= 88 and rows >= 14) {
        const left = std.math.clamp(cols * 38 / 100, 32, 46);
        return .{ .split = .{
            .left_cols = left,
            .divider_col = left,
            .right_start = left + 2,
            .right_cols = cols - left - 2,
            .body_rows = rows -| 3,
        } };
    }
    if (cols >= 56 and rows >= 14) {
        const avail = rows -| 4;
        const list_rows = (avail + 1) / 2;
        return .{ .dock = .{
            .list_rows = list_rows,
            .dock_rows = avail -| list_rows,
        } };
    }
    return .{ .tiny = .{
        .list_rows = rows -| 2,
    } };
}

const TabCounts = struct {
    active_total: usize = 0,
    recent_total: usize = 0,
    need_you_total: usize = 0,
};

fn countWorkTabs(projection: store_mod.WorkProjection) TabCounts {
    var counts: TabCounts = .{};
    for (projection.entries) |entry| {
        if (entry.recent) {
            counts.recent_total += 1;
        } else {
            counts.active_total += 1;
            if (entry.obligation != null) counts.need_you_total += 1;
        }
    }
    return counts;
}

const DetailBuild = struct {
    rows: std.ArrayList([]u8) = .empty,
    choice_owners: std.ArrayList(?usize) = .empty,
    props_row_index: ?usize = null,
    props_left_segs_plain: []const u8 = "",
    props_left_rendered: []const u8 = "",
};

fn buildDetailLines(
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    roots: []const []const u8,
    spaces: SpacesContext,
    wall_ms: i64,
    width: usize,
    color: bool,
    layout_mode: codeshape.LayoutMode,
    tight: bool,
) Allocator.Error!DetailBuild {
    var result: DetailBuild = .{};
    const safe_width = @max(width, 1);

    const pushRow = struct {
        fn add(a: Allocator, res: *DetailBuild, line: []u8, owner: ?usize) Allocator.Error!void {
            try res.rows.append(a, line);
            try res.choice_owners.append(a, owner);
        }
    }.add;

    const clean_title = try singleLineClean(tmp, entry.title);
    const id_prefix = try std.fmt.allocPrint(tmp, "#{d}  ", .{entry.numeric_id});
    const title_full = try std.fmt.allocPrint(tmp, "{s}{s}", .{ id_prefix, clean_title });
    const title_wrapped = try codeshape.formatLiteral(tmp, title_full, safe_width);
    for (title_wrapped, 0..) |line, idx| {
        const rendered = if (!color)
            try padOrClipRow(tmp, line, safe_width)
        else if (idx == 0 and std.mem.startsWith(u8, line, id_prefix))
            try renderSegsFitted(tmp, &.{
                .{ .text = id_prefix, .style = pal.muted },
                .{ .text = line[id_prefix.len..], .style = pal.bold },
            }, safe_width, color)
        else
            try renderSegsFitted(tmp, &.{.{ .text = line, .style = pal.bold }}, safe_width, color);
        try pushRow(tmp, &result, rendered, null);
    }

    const ga = entryGlyphAndAccent(entry);
    const st_label = entryStatusLabel(entry);
    const sp = spaceLabel(entry, roots, spaces);
    const boundary_full = try formatBoundaryFull(tmp, entry);
    const access_lbl = formatAccessLabel(entry);
    const age_str = try formatCompactAge(tmp, entry, wall_ms);

    var prop_segs: std.ArrayList(CellSeg) = .empty;
    const status_with_glyph = try std.fmt.allocPrint(tmp, "{s} {s}", .{ ga.glyph, st_label });
    try prop_segs.append(tmp, .{ .text = status_with_glyph, .style = ga.accent });
    if (sp.len > 0) {
        try prop_segs.append(tmp, .{ .text = " · ", .style = pal.muted });
        try prop_segs.append(tmp, .{ .text = sp, .style = "" });
    }
    try prop_segs.append(tmp, .{ .text = " · ", .style = pal.muted });
    const boundary_style = if (entry.isolation == .remote or entry.isolation == .container)
        pal.entity ++ pal.bold
    else
        pal.entity;
    try prop_segs.append(tmp, .{ .text = boundary_full, .style = boundary_style });
    try prop_segs.append(tmp, .{ .text = " · ", .style = pal.muted });
    try prop_segs.append(tmp, .{ .text = access_lbl, .style = pal.muted });
    if (age_str.len > 0) {
        try prop_segs.append(tmp, .{ .text = " · ", .style = pal.muted });
        const age_style = if (std.mem.startsWith(u8, age_str, "in ") or std.mem.startsWith(u8, age_str, "after "))
            pal.keyword
        else
            pal.muted;
        try prop_segs.append(tmp, .{ .text = age_str, .style = age_style });
    }
    result.props_row_index = result.rows.items.len;
    try pushRow(tmp, &result, try renderSegsFitted(tmp, prop_segs.items, safe_width, color), null);

    if (!tight) {
        try pushRow(tmp, &result, try makeRuleRow(tmp, safe_width, color), null);
    }

    if (!entry.recent) {
        if (try side_rail.subtitle(tmp, entry, wall_ms)) |detail| {
            const clean = try store_mod.sanitizePublicText(tmp, detail);
            const wrapped = try codeshape.formatLiteral(tmp, clean, safe_width);
            const accent = if (entry.obligation == .answer or entry.overdue_ms != null)
                pal.number
            else if (entry.obligation == .failure)
                pal.negation
            else
                pal.keyword;
            for (wrapped) |line| {
                try pushRow(tmp, &result, try renderSegsFitted(tmp, &.{.{ .text = line, .style = accent }}, safe_width, color), null);
            }
        }

        const section_title = if (entry.obligation == .answer)
            "Decision"
        else if (entry.obligation == .failure)
            "Failure"
        else if (entry.obligation == .review)
            "Review"
        else if (entry.armed())
            entryStatusLabel(entry)
        else
            "Context";
        const section_style = if (entry.obligation == .answer or entry.obligation == .review)
            pal.number ++ pal.bold
        else if (entry.obligation == .failure)
            pal.negation ++ pal.bold
        else
            pal.muted ++ pal.bold;
        try pushRow(tmp, &result, try renderSegsFitted(tmp, &.{.{ .text = section_title, .style = section_style }}, safe_width, color), null);

        const full_ctx = entry.fullContext();
        const body_src = if (full_ctx.len == 0) entry.title else full_ctx;
        const safe_body = try store_mod.sanitizePublicText(tmp, body_src);
        var body_lines: std.ArrayList([]u8) = .empty;
        try appendCodeShapedMixed(tmp, &body_lines, safe_body, safe_width, color, layout_mode, "", "");
        for (body_lines.items) |row| {
            try pushRow(tmp, &result, try padOrClipRow(tmp, row, safe_width), null);
        }

        if (entry.obligation == .answer and entry.question_choices.len > 0) {
            try pushRow(tmp, &result, try padOrClipRow(tmp, "", safe_width), null);
            for (entry.question_choices, 0..) |option, opt_idx| {
                try appendCodeShapedChoice(
                    tmp,
                    tmp,
                    &result.rows,
                    &result.choice_owners,
                    opt_idx,
                    option,
                    safe_width,
                    color,
                    layout_mode,
                    "",
                    "",
                );
            }
        }

        if (entry.evidence.len > 0) {
            try pushRow(tmp, &result, try padOrClipRow(tmp, "", safe_width), null);
            try pushRow(tmp, &result, try renderSegsFitted(tmp, &.{.{ .text = "Evidence", .style = pal.muted ++ pal.bold }}, safe_width, color), null);
            const safe_ev = try store_mod.sanitizePublicText(tmp, entry.evidence);
            var ev_lines: std.ArrayList([]u8) = .empty;
            try appendCodeShapedMixed(tmp, &ev_lines, safe_ev, safe_width, color, layout_mode, "", "");
            for (ev_lines.items) |row| {
                try pushRow(tmp, &result, try padOrClipRow(tmp, row, safe_width), null);
            }
        }

        if (entry.obligation != .answer and entry.next_action.len > 0) {
            try pushRow(tmp, &result, try padOrClipRow(tmp, "", safe_width), null);
            try pushRow(tmp, &result, try renderSegsFitted(tmp, &.{.{ .text = "Next action", .style = pal.muted ++ pal.bold }}, safe_width, color), null);
            const safe_next = try store_mod.sanitizePublicText(tmp, entry.next_action);
            var next_lines: std.ArrayList([]u8) = .empty;
            try appendCodeShapedMixed(tmp, &next_lines, safe_next, safe_width, color, layout_mode, "", "");
            for (next_lines.items) |row| {
                try pushRow(tmp, &result, try padOrClipRow(tmp, row, safe_width), null);
            }
        }
    } else {
        const status = recentStatus(entry);
        const section_title = switch (status.kind) {
            .failed => "Failure",
            .canceled => "Disposition",
            .done => "Outcome",
        };
        const section_style = switch (status.kind) {
            .failed => pal.negation ++ pal.bold,
            .canceled => pal.muted ++ pal.bold,
            .done => pal.bold,
        };
        try pushRow(tmp, &result, try renderSegsFitted(tmp, &.{.{ .text = section_title, .style = section_style }}, safe_width, color), null);

        const full_ctx = entry.fullContext();
        const body_src = if (full_ctx.len > 0) full_ctx else entry.title;
        const safe_body = try store_mod.sanitizePublicText(tmp, body_src);
        var body_lines: std.ArrayList([]u8) = .empty;
        try appendCodeShapedMixed(tmp, &body_lines, safe_body, safe_width, color, layout_mode, "", "");
        for (body_lines.items) |row| {
            try pushRow(tmp, &result, try padOrClipRow(tmp, row, safe_width), null);
        }

        if (entry.evidence.len > 0) {
            try pushRow(tmp, &result, try padOrClipRow(tmp, "", safe_width), null);
            try pushRow(tmp, &result, try renderSegsFitted(tmp, &.{.{ .text = "Evidence", .style = pal.muted ++ pal.bold }}, safe_width, color), null);
            const safe_ev = try store_mod.sanitizePublicText(tmp, entry.evidence);
            var ev_lines: std.ArrayList([]u8) = .empty;
            try appendCodeShapedMixed(tmp, &ev_lines, safe_ev, safe_width, color, layout_mode, "", "");
            for (ev_lines.items) |row| {
                try pushRow(tmp, &result, try padOrClipRow(tmp, row, safe_width), null);
            }
        }

        if (entry.next_action.len > 0) {
            try pushRow(tmp, &result, try padOrClipRow(tmp, "", safe_width), null);
            try pushRow(tmp, &result, try renderSegsFitted(tmp, &.{.{ .text = "Next action", .style = pal.muted ++ pal.bold }}, safe_width, color), null);
            const safe_next = try store_mod.sanitizePublicText(tmp, entry.next_action);
            var next_lines: std.ArrayList([]u8) = .empty;
            try appendCodeShapedMixed(tmp, &next_lines, safe_next, safe_width, color, layout_mode, "", "");
            for (next_lines.items) |row| {
                try pushRow(tmp, &result, try padOrClipRow(tmp, row, safe_width), null);
            }
        }

        if (entry.workflow.handoff_packet) |packet| {
            if (packet.goal.len > 0 and !std.mem.eql(u8, packet.goal, body_src)) {
                try pushRow(tmp, &result, try padOrClipRow(tmp, "", safe_width), null);
                try pushRow(tmp, &result, try renderSegsFitted(tmp, &.{.{ .text = "Handoff", .style = pal.muted ++ pal.bold }}, safe_width, color), null);
                const safe_goal = try store_mod.sanitizePublicText(tmp, packet.goal);
                var goal_lines: std.ArrayList([]u8) = .empty;
                try appendCodeShapedMixed(tmp, &goal_lines, safe_goal, safe_width, color, layout_mode, "", "");
                for (goal_lines.items) |row| {
                    try pushRow(tmp, &result, try padOrClipRow(tmp, row, safe_width), null);
                }
            }
        }

        if (entry.parent_id) |parent_id| {
            try pushRow(tmp, &result, try padOrClipRow(tmp, "", safe_width), null);
            const safe_parent = try singleLineClean(tmp, parent_id);
            const lineage = try std.fmt.allocPrint(tmp, "Lineage · parent {s}", .{safe_parent});
            try pushRow(tmp, &result, try renderSegsFitted(tmp, &.{.{ .text = lineage, .style = pal.muted }}, safe_width, color), null);
        }
    }

    return result;
}

fn composeWorkListRow(
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    roots: []const []const u8,
    spaces: SpacesContext,
    wall_ms: i64,
    width: usize,
    selected: bool,
    color: bool,
    multi_space: bool,
    compact40: bool,
) Allocator.Error![]u8 {
    const ga = entryGlyphAndAccent(entry);
    const sel_str = if (selected) (if (color) "▎ " else "› ") else "  ";
    const sel_style = if (selected) pal.entity ++ pal.bold else "";
    const glyph_str = try std.fmt.allocPrint(tmp, "{s} ", .{ga.glyph});
    const id_str = try std.fmt.allocPrint(tmp, "#{d} ", .{entry.numeric_id});

    const fixed_left = codeshape.displayWidth(sel_str) + codeshape.displayWidth(glyph_str) + codeshape.displayWidth(id_str);

    const age_raw = try formatCompactAge(tmp, entry, wall_ms);
    const age_str = if (age_raw.len > 0) try std.fmt.allocPrint(tmp, " {s}", .{age_raw}) else "";
    const age_w = codeshape.displayWidth(age_str);

    const boundary_raw = try formatBoundaryCompact(tmp, entry);
    var boundary_str: []const u8 = if (boundary_raw.len > 0) try std.fmt.allocPrint(tmp, " {s}", .{boundary_raw}) else "";
    if (boundary_str.len > 0) {
        const bw = codeshape.displayWidth(boundary_str);
        if (width < fixed_left + age_w + bw + 8) {
            if (compact40 and (std.mem.startsWith(u8, boundary_raw, "r:") or std.mem.startsWith(u8, boundary_raw, "c:"))) {
                const max_len = @min(boundary_raw.len, 5);
                boundary_str = try std.fmt.allocPrint(tmp, " {s}", .{boundary_raw[0..max_len]});
            }
            if (width < fixed_left + age_w + codeshape.displayWidth(boundary_str) + 8) {
                boundary_str = "";
            }
        }
    }
    const boundary_w = codeshape.displayWidth(boundary_str);

    var place_str: []const u8 = "";
    if (multi_space and !compact40) {
        const sp = spaceLabel(entry, roots, spaces);
        if (sp.len > 0) {
            const clean_sp = try singleLineClean(tmp, sp);
            const short_sp = try truncateToCols(tmp, clean_sp, 11);
            const candidate = try std.fmt.allocPrint(tmp, " @{s}", .{short_sp});
            if (width >= fixed_left + age_w + boundary_w + codeshape.displayWidth(candidate) + 8) {
                place_str = candidate;
            }
        }
    }
    const place_w = codeshape.displayWidth(place_str);

    const right_w = place_w + boundary_w + age_w;
    const title_budget = @max(@as(usize, 1), width -| (fixed_left + right_w));
    const clean_title = try singleLineClean(tmp, entry.title);
    const clipped_title = try truncateToCols(tmp, clean_title, title_budget);
    const title_w = codeshape.displayWidth(clipped_title);
    const pad_len = width -| (fixed_left + title_w + right_w);
    const pad_buf = try tmp.alloc(u8, pad_len);
    @memset(pad_buf, ' ');

    const title_style = if (selected)
        pal.bold
    else if (entry.recent and isRecentCanceled(entry))
        pal.muted
    else
        "";
    const age_style = if (std.mem.startsWith(u8, age_raw, "in ") or std.mem.startsWith(u8, age_raw, "after "))
        pal.keyword
    else
        pal.muted;

    var segs: std.ArrayList(CellSeg) = .empty;
    try segs.append(tmp, .{ .text = sel_str, .style = sel_style });
    try segs.append(tmp, .{ .text = glyph_str, .style = ga.accent });
    try segs.append(tmp, .{ .text = id_str, .style = pal.muted });
    try segs.append(tmp, .{ .text = clipped_title, .style = title_style });
    if (pad_len > 0) try segs.append(tmp, .{ .text = pad_buf, .style = "" });
    if (place_str.len > 0) try segs.append(tmp, .{ .text = place_str, .style = pal.muted });
    if (boundary_str.len > 0) try segs.append(tmp, .{ .text = boundary_str, .style = pal.inline_code });
    if (age_str.len > 0) try segs.append(tmp, .{ .text = age_str, .style = age_style });

    return renderSegsFitted(tmp, segs.items, width, color);
}

const ActiveListLine = union(enum) {
    group_header: struct {
        glyph: []const u8,
        title: []const u8,
        count: usize,
        is_needs_you: bool,
    },
    entry: struct {
        choice_index: usize,
        entry: store_mod.WorkEntry,
    },
};

fn buildListDisplayLines(
    tmp: Allocator,
    tab: WorkTab,
    choices: []const store_mod.WorkEntry,
) Allocator.Error![]ActiveListLine {
    var lines: std.ArrayList(ActiveListLine) = .empty;
    if (tab == .recent) {
        for (choices, 0..) |entry, idx| {
            try lines.append(tmp, .{ .entry = .{ .choice_index = idx, .entry = entry } });
        }
        return lines.toOwnedSlice(tmp);
    }

    var need_count: usize = 0;
    var run_count: usize = 0;
    var sched_count: usize = 0;
    for (choices) |entry| {
        if (entry.obligation != null) {
            need_count += 1;
        } else if (entry.armed()) {
            sched_count += 1;
        } else {
            run_count += 1;
        }
    }

    if (need_count > 0) {
        try lines.append(tmp, .{ .group_header = .{ .glyph = "◆", .title = "NEEDS YOU", .count = need_count, .is_needs_you = true } });
        for (choices, 0..) |entry, idx| {
            if (entry.obligation != null) {
                try lines.append(tmp, .{ .entry = .{ .choice_index = idx, .entry = entry } });
            }
        }
    }
    if (run_count > 0) {
        try lines.append(tmp, .{ .group_header = .{ .glyph = "●", .title = "RUNNING", .count = run_count, .is_needs_you = false } });
        for (choices, 0..) |entry, idx| {
            if (entry.obligation == null and !entry.armed()) {
                try lines.append(tmp, .{ .entry = .{ .choice_index = idx, .entry = entry } });
            }
        }
    }
    if (sched_count > 0) {
        try lines.append(tmp, .{ .group_header = .{ .glyph = "◷", .title = "SCHEDULED", .count = sched_count, .is_needs_you = false } });
        for (choices, 0..) |entry, idx| {
            if (entry.obligation == null and entry.armed()) {
                try lines.append(tmp, .{ .entry = .{ .choice_index = idx, .entry = entry } });
            }
        }
    }
    return lines.toOwnedSlice(tmp);
}

fn countDistinctSpaces(
    tmp: Allocator,
    choices: []const store_mod.WorkEntry,
    roots: []const []const u8,
    spaces: SpacesContext,
) Allocator.Error!usize {
    var seen: std.ArrayList([]const u8) = .empty;
    for (choices) |entry| {
        const sp = spaceLabel(entry, roots, spaces);
        if (sp.len == 0) continue;
        var exists = false;
        for (seen.items) |prev| {
            if (std.ascii.eqlIgnoreCase(prev, sp)) {
                exists = true;
                break;
            }
        }
        if (!exists) try seen.append(tmp, sp);
    }
    return seen.items.len;
}

fn workModeLabel(tmp: Allocator, wl: *const WorkListState, selected_entry: ?store_mod.WorkEntry) Allocator.Error![]const u8 {
    if (wl.confirm_cancel_id != null) {
        return std.fmt.allocPrint(tmp, "Cancel #{d}?", .{wl.confirm_cancel_numeric_id});
    }
    if (wl.input_mode != .none) {
        const verb = if (wl.input_mode == .answer) "Answer" else "Steer";
        if (wl.target_label) |lbl| {
            if (std.mem.indexOfScalar(u8, lbl, ' ')) |sp| {
                return std.fmt.allocPrint(tmp, "{s} {s}:", .{ verb, lbl[0..sp] });
            }
            return std.fmt.allocPrint(tmp, "{s} {s}:", .{ verb, lbl });
        }
        if (selected_entry) |e| {
            return std.fmt.allocPrint(tmp, "{s} #{d}:", .{ verb, e.numeric_id });
        }
        return std.fmt.allocPrint(tmp, "{s}:", .{verb});
    }
    if (wl.place_picker_active) return "Place:";
    if (wl.filter_active) return "Filter:";
    if (wl.focus == .preview) return "Output";
    return "List";
}

fn composeWorkHeaderRow(
    allocator: Allocator,
    tmp: Allocator,
    hits: *std.ArrayList(OverlayHitRegion),
    wl: *const WorkListState,
    counts: TabCounts,
    visible_count: usize,
    selected_entry: ?store_mod.WorkEntry,
    cols: usize,
    color: bool,
    is_tiny: bool,
) Allocator.Error![]u8 {
    const mode_lbl = try workModeLabel(tmp, wl, selected_entry);
    const mode_active = !std.mem.eql(u8, mode_lbl, "List");
    const mode_style = if (mode_active) pal.entity ++ pal.bold else pal.bold;

    const active_filtered = wl.tab == .now and wl.hasLockedFilterOrScope();
    const recent_filtered = wl.tab == .recent and wl.hasLockedFilterOrScope();

    if (is_tiny) {
        const act_lbl = if (active_filtered)
            try std.fmt.allocPrint(tmp, "Act({d}/{d})", .{ visible_count, counts.active_total })
        else
            try std.fmt.allocPrint(tmp, "Act({d})", .{counts.active_total});
        const rec_lbl = if (recent_filtered)
            try std.fmt.allocPrint(tmp, "Rec({d}/{d})", .{ visible_count, counts.recent_total })
        else
            try std.fmt.allocPrint(tmp, "Rec({d})", .{counts.recent_total});

        const act_start: usize = codeshape.displayWidth("Work ");
        const act_end = @min(cols, act_start + codeshape.displayWidth(act_lbl));
        const rec_start = @min(cols, act_end + 1);
        const rec_end = @min(cols, rec_start + codeshape.displayWidth(rec_lbl));
        if (!wl.hasModalPrompt()) {
            if (act_start < act_end) try hits.append(allocator, .{ .row = 0, .start_col = act_start, .end_col = act_end, .action = .{ .select_tab = .now } });
            if (rec_start < rec_end) try hits.append(allocator, .{ .row = 0, .start_col = rec_start, .end_col = rec_end, .action = .{ .select_tab = .recent } });
        }

        const left = [_]CellSeg{
            .{ .text = "Work ", .style = pal.bold },
            .{ .text = act_lbl, .style = if (wl.tab == .now) pal.bold ++ "\x1b[4m" else pal.muted },
            .{ .text = " ", .style = "" },
            .{ .text = rec_lbl, .style = if (wl.tab == .recent) pal.bold ++ "\x1b[4m" else pal.muted },
        };
        const right = [_]CellSeg{
            .{ .text = "[", .style = pal.muted },
            .{ .text = mode_lbl, .style = mode_style },
            .{ .text = "]", .style = pal.muted },
        };
        return renderLeftRightRow(allocator, &left, &right, cols, color);
    }

    const active_lbl = if (active_filtered)
        try std.fmt.allocPrint(tmp, "Active ({d}/{d})", .{ visible_count, counts.active_total })
    else
        try std.fmt.allocPrint(tmp, "Active ({d})", .{counts.active_total});
    const recent_lbl = if (recent_filtered)
        try std.fmt.allocPrint(tmp, "Recent ({d}/{d})", .{ visible_count, counts.recent_total })
    else
        try std.fmt.allocPrint(tmp, "Recent ({d})", .{counts.recent_total});

    var left: std.ArrayList(CellSeg) = .empty;
    try left.append(tmp, .{ .text = "Work", .style = pal.bold });
    try left.append(tmp, .{ .text = "  ", .style = "" });

    const act_start = segsDisplayWidth(left.items);
    try left.append(tmp, .{
        .text = active_lbl,
        .style = if (wl.tab == .now) pal.bold ++ "\x1b[4m" else pal.muted,
    });
    const act_end = segsDisplayWidth(left.items);

    try left.append(tmp, .{ .text = " · ", .style = pal.muted });

    const rec_start = segsDisplayWidth(left.items);
    try left.append(tmp, .{
        .text = recent_lbl,
        .style = if (wl.tab == .recent) pal.bold ++ "\x1b[4m" else pal.muted,
    });
    const rec_end = segsDisplayWidth(left.items);

    if (!wl.hasModalPrompt()) {
        if (act_start < @min(cols, act_end)) try hits.append(allocator, .{ .row = 0, .start_col = act_start, .end_col = @min(cols, act_end), .action = .{ .select_tab = .now } });
        if (rec_start < @min(cols, rec_end)) try hits.append(allocator, .{ .row = 0, .start_col = rec_start, .end_col = @min(cols, rec_end), .action = .{ .select_tab = .recent } });
    }

    if (wl.place_scope) |scope| {
        const scope_pill = try std.fmt.allocPrint(tmp, "  @{s}", .{scope});
        try left.append(tmp, .{ .text = scope_pill, .style = pal.inline_code ++ pal.bold });
    }

    const caret = if (color) "▏" else "|";
    if (wl.place_picker_active) {
        try left.append(tmp, .{ .text = "   ", .style = "" });
        try left.append(tmp, .{ .text = "Place: ", .style = pal.entity ++ pal.bold });
        try left.append(tmp, .{ .text = wl.place_query_buf.items, .style = pal.bold });
        try left.append(tmp, .{ .text = caret, .style = pal.entity });
    } else if (wl.filter_active or wl.filter_buf.items.len > 0) {
        try left.append(tmp, .{ .text = "   ", .style = "" });
        try left.append(tmp, .{ .text = "Filter: ", .style = pal.entity ++ pal.bold });
        try left.append(tmp, .{ .text = wl.filter_buf.items, .style = pal.bold });
        if (wl.filter_active) {
            try left.append(tmp, .{ .text = caret, .style = pal.entity });
        }
    } else if (cols >= 74) {
        try left.append(tmp, .{ .text = "   / Filter · p Place", .style = pal.muted });
    }

    var right: std.ArrayList(CellSeg) = .empty;
    try right.append(tmp, .{ .text = "[", .style = pal.muted });
    try right.append(tmp, .{ .text = mode_lbl, .style = mode_style });
    try right.append(tmp, .{ .text = "]", .style = pal.muted });
    if (cols >= 72) {
        try right.append(tmp, .{ .text = "  ? Keys · Esc", .style = pal.muted });
    } else {
        try right.append(tmp, .{ .text = " Esc", .style = pal.muted });
    }

    return renderLeftRightRow(allocator, left.items, right.items, cols, color);
}

fn formatOutsideNeedYouCue(
    tmp: Allocator,
    wl: *const WorkListState,
    outside_need_you: usize,
) Allocator.Error![]const u8 {
    if (wl.tab == .recent) {
        if (wl.hasLockedFilterOrScope()) {
            return std.fmt.allocPrint(tmp, "◆ {d} need you outside filter/scope", .{outside_need_you});
        }
        return std.fmt.allocPrint(tmp, "◆ {d} need you outside Recent · [ Active", .{outside_need_you});
    }
    if (wl.filter_buf.items.len > 0 and wl.place_scope != null) {
        return std.fmt.allocPrint(tmp, "◆ {d} need you outside filter/scope", .{outside_need_you});
    }
    if (wl.place_scope != null) {
        return std.fmt.allocPrint(tmp, "◆ {d} need you outside scope", .{outside_need_you});
    }
    return std.fmt.allocPrint(tmp, "◆ {d} need you outside filter", .{outside_need_you});
}

fn appendHelpStripRows(
    allocator: Allocator,
    rows: [][]u8,
    start_row: usize,
    cols: usize,
    color: bool,
) Allocator.Error!void {
    const line1 = [_]CellSeg{
        .{ .text = "Keys  ", .style = pal.entity ++ pal.bold },
        .{ .text = "j/k Move · Tab/h/l Pane · [ ] Tab · / Filter · p Place · Enter/v Peek", .style = pal.muted },
    };
    const line2 = [_]CellSeg{
        .{ .text = "Acts  ", .style = pal.number ++ pal.bold },
        .{ .text = "1-8 Pick · a Answer · s Steer · d Handle · u Undo · x Cancel · y Copy · Esc Unwind", .style = pal.muted },
    };
    allocator.free(rows[start_row]);
    rows[start_row] = try renderSegsFitted(allocator, &line1, cols, color);
    allocator.free(rows[start_row + 1]);
    rows[start_row + 1] = try renderSegsFitted(allocator, &line2, cols, color);
}

fn composeWorkFooterRow(
    allocator: Allocator,
    tmp: Allocator,
    wl: *const WorkListState,
    selected_entry: ?store_mod.WorkEntry,
    allow_quick_pick: bool,
    can_undo: bool,
    has_detail: bool,
    is_tiny: bool,
    cols: usize,
    color: bool,
) Allocator.Error!struct { row: []u8, cursor_col: ?usize } {
    const caret = if (color) "▏" else "|";

    if (wl.confirm_cancel_id != null) {
        const prompt = try std.fmt.allocPrint(tmp, "Cancel #{d}? (y/N)", .{wl.confirm_cancel_numeric_id});
        const left = [_]CellSeg{
            .{ .text = prompt, .style = pal.number ++ pal.bold },
            .{ .text = "   y Confirm · n/Esc Keep", .style = pal.muted },
        };
        return .{ .row = try renderSegsFitted(allocator, &left, cols, color), .cursor_col = null };
    }

    if (wl.input_mode != .none) {
        const verb = if (wl.input_mode == .answer) "Answer" else "Steer";
        const label = if (wl.target_label) |lbl|
            try std.fmt.allocPrint(tmp, "{s} {s}: ", .{ verb, lbl })
        else
            try std.fmt.allocPrint(tmp, "{s}: ", .{verb});
        const laid = try inputLine(tmp, label, wl.input_buf.items, wl.input_cursor, cols);
        const row = if (color) blk: {
            const label_end = @min(label.len, laid.text.len);
            break :blk try renderSegsFitted(allocator, &.{
                .{ .text = laid.text[0..label_end], .style = pal.number ++ pal.bold },
                .{ .text = laid.text[label_end..], .style = pal.bold },
                .{ .text = caret, .style = pal.entity },
            }, cols, color);
        } else try renderSegsFitted(allocator, &.{
            .{ .text = laid.text, .style = "" },
            .{ .text = caret, .style = "" },
        }, cols, false);
        return .{ .row = row, .cursor_col = laid.cursor_col };
    }

    if (wl.place_picker_active) {
        const label = "Place: ";
        const laid = try inputLine(tmp, label, wl.place_query_buf.items, wl.place_query_cursor, cols);
        const label_end = @min(label.len, laid.text.len);
        const left = [_]CellSeg{
            .{ .text = laid.text[0..label_end], .style = pal.entity ++ pal.bold },
            .{ .text = laid.text[label_end..], .style = pal.bold },
            .{ .text = caret, .style = pal.entity },
            .{ .text = "   ↑/↓ Select · Enter Apply · Esc Cancel", .style = pal.muted },
        };
        return .{ .row = try renderSegsFitted(allocator, &left, cols, color), .cursor_col = laid.cursor_col };
    }

    if (wl.filter_active) {
        const label = "Filter: ";
        const laid = try inputLine(tmp, label, wl.filter_buf.items, wl.filter_cursor, cols);
        const label_end = @min(label.len, laid.text.len);
        const left = [_]CellSeg{
            .{ .text = laid.text[0..label_end], .style = pal.entity ++ pal.bold },
            .{ .text = laid.text[label_end..], .style = pal.bold },
            .{ .text = caret, .style = pal.entity },
            .{ .text = "   Enter Lock · Esc Clear", .style = pal.muted },
        };
        return .{ .row = try renderSegsFitted(allocator, &left, cols, color), .cursor_col = laid.cursor_col };
    }

    if (is_tiny) {
        var left: std.ArrayList(CellSeg) = .empty;
        if (wl.status_banner) |banner| {
            try left.append(tmp, .{ .text = banner, .style = pal.entity });
        } else if (selected_entry != null) {
            try left.append(tmp, .{ .text = "Enter Open", .style = pal.entity ++ pal.bold });
            try left.append(tmp, .{ .text = " · j/k · / · [ ]", .style = pal.muted });
        } else if (wl.hasLockedFilterOrScope()) {
            try left.append(tmp, .{ .text = "Esc Clear · / Filter", .style = pal.muted });
        } else {
            try left.append(tmp, .{ .text = "[ ] Tab · Esc Close", .style = pal.muted });
        }
        const right = [_]CellSeg{.{ .text = "Esc", .style = pal.muted }};
        return .{ .row = try renderLeftRightRow(allocator, left.items, &right, cols, color), .cursor_col = null };
    }

    var left: std.ArrayList(CellSeg) = .empty;
    var first_seg = true;
    const addSep = struct {
        fn append(a: Allocator, list: *std.ArrayList(CellSeg), first: *bool) Allocator.Error!void {
            if (!first.*) try list.append(a, .{ .text = " · ", .style = pal.muted });
            first.* = false;
        }
    }.append;

    if (wl.status_banner) |banner| {
        const b_style = if (std.mem.startsWith(u8, banner, "✓") or
            std.mem.eql(u8, banner, "All caught up") or
            std.mem.eql(u8, banner, "No more matches need you"))
            pal.string ++ pal.bold
        else if (containsAsciiIgnoreCase(banner, "Target changed") or containsAsciiIgnoreCase(banner, "Nothing sent"))
            pal.number ++ pal.bold
        else
            pal.entity;
        try left.append(tmp, .{ .text = banner, .style = b_style });
        first_seg = false;
    }

    if (selected_entry) |entry| {
        if (wl.tab == .now) {
            if (can_undo) {
                try addSep(tmp, &left, &first_seg);
                try left.append(tmp, .{ .text = "u Undo", .style = pal.number ++ pal.bold });
            }
            if (allow_quick_pick and entry.actions.answer and entry.question_choices.len > 0) {
                try addSep(tmp, &left, &first_seg);
                const pick_lbl = if (entry.question_choices.len == 1)
                    "1 Pick"
                else
                    try std.fmt.allocPrint(tmp, "1-{d} Pick", .{@min(entry.question_choices.len, store_mod.max_question_choices)});
                try left.append(tmp, .{ .text = pick_lbl, .style = pal.number ++ pal.bold });
            }
            if (entry.actions.answer) {
                try addSep(tmp, &left, &first_seg);
                try left.append(tmp, .{ .text = "a Answer", .style = "" });
            }
            if (entry.actions.steer) {
                try addSep(tmp, &left, &first_seg);
                try left.append(tmp, .{ .text = "s Steer", .style = "" });
            }
            if (entry.actions.handle) {
                try addSep(tmp, &left, &first_seg);
                try left.append(tmp, .{ .text = "d Handle", .style = "" });
            }
            if (canCancelWorkEntry(entry)) {
                try addSep(tmp, &left, &first_seg);
                try left.append(tmp, .{ .text = "x Cancel", .style = "" });
            }
        }
        try addSep(tmp, &left, &first_seg);
        try left.append(tmp, .{ .text = "v Peek", .style = "" });
        try addSep(tmp, &left, &first_seg);
        try left.append(tmp, .{ .text = "y Copy", .style = "" });
        if (has_detail) {
            try addSep(tmp, &left, &first_seg);
            try left.append(tmp, .{ .text = if (wl.focus == .preview) "Tab List" else "Tab Output", .style = pal.muted });
        }
    } else if (wl.tab == .now and can_undo) {
        try addSep(tmp, &left, &first_seg);
        try left.append(tmp, .{ .text = "u Undo", .style = pal.number ++ pal.bold });
    } else if (wl.hasLockedFilterOrScope()) {
        try addSep(tmp, &left, &first_seg);
        try left.append(tmp, .{ .text = "Esc Clear filter/scope", .style = pal.muted });
    } else {
        try addSep(tmp, &left, &first_seg);
        try left.append(tmp, .{ .text = if (wl.tab == .now) "[ ] Recent" else "[ ] Active", .style = pal.muted });
    }

    const right = if (cols >= 74)
        [_]CellSeg{.{ .text = "[ ] Tab  ? Help", .style = pal.muted }}
    else
        [_]CellSeg{.{ .text = "[ ] Tab", .style = pal.muted }};

    return .{ .row = try renderLeftRightRow(allocator, left.items, &right, cols, color), .cursor_col = null };
}

pub fn renderWorkLenses(
    allocator: Allocator,
    projection: store_mod.WorkProjection,
    wl: *WorkListState,
    roots: []const []const u8,
    rows: usize,
    cols: usize,
    color: bool,
    can_undo: bool,
    spaces: SpacesContext,
    layout_mode: codeshape.LayoutMode,
) Allocator.Error!RenderedOverlay {
    const safe_rows = @max(rows, 1);
    const safe_cols = @max(cols, 1);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    const output = try allocator.alloc([]u8, safe_rows);
    var initialized: usize = 0;
    errdefer {
        for (output[0..initialized]) |row| allocator.free(row);
        allocator.free(output);
    }
    for (output) |*row| {
        row.* = try renderSegsFitted(allocator, &.{}, safe_cols, false);
        initialized += 1;
    }

    var hits: std.ArrayList(OverlayHitRegion) = .empty;
    errdefer {
        for (hits.items) |h| h.deinit(allocator);
        hits.deinit(allocator);
    }

    const counts = countWorkTabs(projection);
    const tab_total = if (wl.tab == .now) counts.active_total else counts.recent_total;
    const choices = try buildFilteredWorkChoices(
        tmp,
        projection,
        wl.tab,
        roots,
        spaces,
        wl.place_scope,
        wl.filter_buf.items,
    );

    const mark = wl.mark();
    const selected: ?usize = if (choices.len == 0) null else selectedChoice(choices, mark.*);
    if (selected) |index| {
        if (mark.selected == null or !std.mem.eql(u8, mark.selected.?, choices[index].id)) {
            try mark.select(allocator, choices[index].id);
            wl.preview_scroll = 0;
        }
    } else {
        wl.focus = .list;
        wl.preview_scroll = 0;
    }

    const selected_entry: ?store_mod.WorkEntry = if (selected) |idx| choices[idx] else null;
    const wall_ms = wl.wall_ms orelse projection.captured_at_ms;

    var visible_need_you: usize = 0;
    if (wl.tab == .now) {
        for (choices) |entry| {
            if (entry.obligation != null) visible_need_you += 1;
        }
    }
    const outside_need_you = counts.need_you_total -| visible_need_you;

    const layout = computeWorkLayout(safe_cols, safe_rows);
    const is_tiny = layout == .tiny;
    const header_rows: usize = if (is_tiny) 1 else 2;
    const footer_rows: usize = if (safe_rows >= 2) 1 else 0;
    const show_inline_draft_banner = wl.input_mode != .none and wl.status_banner != null and safe_rows >= 6;
    const draft_banner_rows: usize = if (show_inline_draft_banner) 1 else 0;
    const help_rows: usize = if (wl.show_help and !wl.hasModalPrompt() and !is_tiny and safe_rows >= 10) 2 else 0;
    const extra_bottom = draft_banner_rows + help_rows;

    {
        const hdr = try composeWorkHeaderRow(allocator, tmp, &hits, wl, counts, choices.len, selected_entry, safe_cols, color, is_tiny);
        allocator.free(output[0]);
        output[0] = hdr;
    }
    if (!is_tiny and safe_rows >= 2) {
        const rule = try makeRuleRow(allocator, safe_cols, color);
        allocator.free(output[1]);
        output[1] = rule;
    }

    const list_cols: usize = switch (layout) {
        .split => |s| s.left_cols,
        .dock, .tiny => safe_cols,
    };
    const total_list_rows: usize = switch (layout) {
        .split => |s| s.body_rows -| extra_bottom,
        .dock => |d| d.list_rows -| (extra_bottom / 2),
        .tiny => |t| t.list_rows -| extra_bottom,
    };

    var list_rendered: std.ArrayList([]u8) = .empty;
    var list_hit_indices: std.ArrayList(?usize) = .empty;
    var place_hit_slugs: std.ArrayList(?[]const u8) = .empty;
    var place_hit_present: std.ArrayList(bool) = .empty;

    const pushListLine = struct {
        fn add(
            a: Allocator,
            rows_list: *std.ArrayList([]u8),
            idx_list: *std.ArrayList(?usize),
            p_slugs: *std.ArrayList(?[]const u8),
            p_present: *std.ArrayList(bool),
            line: []u8,
            choice_idx: ?usize,
            place_slug: ?[]const u8,
            has_place_hit: bool,
        ) Allocator.Error!void {
            try rows_list.append(a, line);
            try idx_list.append(a, choice_idx);
            try p_slugs.append(a, place_slug);
            try p_present.append(a, has_place_hit);
        }
    }.add;

    if (wl.place_picker_active) {
        const opts = try buildPlaceOptions(tmp, projection, roots, spaces, wl.place_query_buf.items);
        if (opts.len > 0 and wl.place_selected >= opts.len) {
            wl.place_selected = opts.len - 1;
        } else if (opts.len == 0) {
            wl.place_selected = 0;
        }
        const hdr_txt = try std.fmt.allocPrint(tmp, "PLACES ({d})", .{opts.len});
        try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, try renderSegsFitted(tmp, &.{.{ .text = hdr_txt, .style = pal.entity ++ pal.bold }}, list_cols, color), null, null, false);
        if (opts.len == 0) {
            const empty_msg = try std.fmt.allocPrint(tmp, "0 places match \"{s}\" · Esc cancel", .{wl.place_query_buf.items});
            try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, try renderSegsFitted(tmp, &.{.{ .text = empty_msg, .style = pal.number ++ pal.bold }}, list_cols, color), null, null, false);
        } else {
            const avail_place_rows = total_list_rows -| 1;
            const p_top = if (avail_place_rows > 0 and wl.place_selected >= avail_place_rows)
                wl.place_selected + 1 - avail_place_rows
            else
                0;
            var pi = p_top;
            while (pi < opts.len and list_rendered.items.len < total_list_rows) : (pi += 1) {
                const opt = opts[pi];
                const is_sel = pi == wl.place_selected;
                const is_locked = (opt.slug == null and wl.place_scope == null) or
                    (opt.slug != null and wl.place_scope != null and std.ascii.eqlIgnoreCase(opt.slug.?, wl.place_scope.?));
                const sel_mark = if (is_sel) (if (color) "▎ " else "› ") else "  ";
                const name_txt = if (opt.slug) |slug|
                    try std.fmt.allocPrint(tmp, "@{s}", .{slug})
                else
                    opt.label;
                const counts_txt = if (opt.need_you > 0)
                    try std.fmt.allocPrint(tmp, "◆ {d} · {d}", .{ opt.need_you, opt.active })
                else if (opt.active > 0)
                    try std.fmt.allocPrint(tmp, "{d} active", .{opt.active})
                else if (opt.recent > 0)
                    try std.fmt.allocPrint(tmp, "{d} recent", .{opt.recent})
                else
                    "0";
                const left_segs = [_]CellSeg{
                    .{ .text = sel_mark, .style = if (is_sel) pal.entity ++ pal.bold else "" },
                    .{ .text = if (is_locked) "✓ " else "  ", .style = pal.string },
                    .{ .text = name_txt, .style = if (is_sel) pal.bold else "" },
                };
                const right_segs = [_]CellSeg{
                    .{ .text = counts_txt, .style = if (opt.need_you > 0) pal.number else pal.muted },
                };
                const row_str = try renderLeftRightRow(tmp, &left_segs, &right_segs, list_cols, color);
                try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, row_str, null, opt.slug, true);
            }
        }
    } else {
        var pinned_rows: usize = 0;
        if (outside_need_you > 0 and total_list_rows > 0) {
            const cue = try formatOutsideNeedYouCue(tmp, wl, outside_need_you);
            try pushListLine(
                tmp,
                &list_rendered,
                &list_hit_indices,
                &place_hit_slugs,
                &place_hit_present,
                try renderSegsFitted(tmp, &.{.{ .text = cue, .style = pal.number ++ pal.bold }}, list_cols, color),
                null,
                null,
                false,
            );
            pinned_rows = 1;
        }

        const scroll_viewport = total_list_rows -| pinned_rows;
        if (choices.len == 0) {
            if (wl.hasLockedFilterOrScope()) {
                const msg = if (wl.filter_buf.items.len > 0)
                    try std.fmt.allocPrint(tmp, "0 of {d} match \"{s}\" · Esc clear", .{ tab_total, wl.filter_buf.items })
                else
                    try std.fmt.allocPrint(tmp, "0 of {d} in @{s} · Esc clear", .{ tab_total, wl.place_scope.? });
                try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, try renderSegsFitted(tmp, &.{.{ .text = msg, .style = pal.number ++ pal.bold }}, list_cols, color), null, null, false);
            } else if (wl.tab == .now) {
                try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, try renderSegsFitted(tmp, &.{.{ .text = "No active work", .style = pal.muted ++ pal.bold }}, list_cols, color), null, null, false);
                try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, try renderSegsFitted(tmp, &.{.{ .text = "Background delegations and wakes appear here.", .style = pal.muted }}, list_cols, color), null, null, false);
            } else {
                try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, try renderSegsFitted(tmp, &.{.{ .text = "No recent outcomes", .style = pal.muted ++ pal.bold }}, list_cols, color), null, null, false);
                try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, try renderSegsFitted(tmp, &.{.{ .text = "Completed, failed, and canceled work appears here.", .style = pal.muted }}, list_cols, color), null, null, false);
            }
        } else {
            const display_lines = try buildListDisplayLines(tmp, wl.tab, choices);
            var selected_line: usize = 0;
            if (selected) |sel_idx| {
                for (display_lines, 0..) |dl, li| {
                    if (dl == .entry and dl.entry.choice_index == sel_idx) {
                        selected_line = li;
                        break;
                    }
                }
            }

            if (mark.top_key) |key| {
                for (display_lines, 0..) |dl, li| {
                    if (dl == .entry and std.mem.eql(u8, dl.entry.entry.id, key)) {
                        mark.top = if (li > 0 and display_lines[li - 1] == .group_header) li - 1 else li;
                        break;
                    }
                }
            }
            mark.top = @min(mark.top, display_lines.len -| scroll_viewport);
            if (selected_line < mark.top) {
                mark.top = if (selected_line > 0 and display_lines[selected_line - 1] == .group_header) selected_line - 1 else selected_line;
            }
            if (scroll_viewport > 0 and selected_line >= mark.top + scroll_viewport) {
                mark.top = selected_line + 1 - scroll_viewport;
            }
            var anchor_id: ?[]const u8 = null;
            for (display_lines[mark.top..]) |dl| {
                if (dl == .entry) {
                    anchor_id = dl.entry.entry.id;
                    break;
                }
            }
            try mark.anchor(allocator, anchor_id);

            const distinct_spaces = if (wl.place_scope == null) try countDistinctSpaces(tmp, choices, roots, spaces) else 0;
            const multi_space = distinct_spaces > 1;

            for (0..scroll_viewport) |off| {
                const li = mark.top + off;
                if (li >= display_lines.len) break;
                switch (display_lines[li]) {
                    .group_header => |gh| {
                        const count_str = try std.fmt.allocPrint(tmp, "{d}", .{gh.count});
                        const hdr_label = try std.fmt.allocPrint(tmp, "{s} {s} ", .{ gh.glyph, gh.title });
                        const row_str = try renderSegsFitted(tmp, &.{
                            .{ .text = hdr_label, .style = if (gh.is_needs_you) pal.number ++ pal.bold else pal.muted ++ pal.bold },
                            .{ .text = count_str, .style = if (gh.is_needs_you) pal.number else pal.muted },
                        }, list_cols, color);
                        try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, row_str, null, null, false);
                    },
                    .entry => |item| {
                        const is_sel = selected != null and selected.? == item.choice_index;
                        const row_str = try composeWorkListRow(
                            tmp,
                            item.entry,
                            roots,
                            spaces,
                            wall_ms,
                            list_cols,
                            is_sel,
                            color,
                            multi_space,
                            is_tiny,
                        );
                        try pushListLine(tmp, &list_rendered, &list_hit_indices, &place_hit_slugs, &place_hit_present, row_str, item.choice_index, null, false);
                    },
                }
            }
        }
    }

    const detail_cols: usize = switch (layout) {
        .split => |s| s.right_cols,
        .dock => safe_cols,
        .tiny => 0,
    };
    const detail_viewport: usize = switch (layout) {
        .split => |s| s.body_rows -| extra_bottom,
        .dock => |d| d.dock_rows -| (extra_bottom -| (extra_bottom / 2)),
        .tiny => 0,
    };

    var detail_build: DetailBuild = .{};
    if (detail_cols > 0 and detail_viewport > 0) {
        if (selected_entry) |entry| {
            detail_build = try buildDetailLines(
                tmp,
                entry,
                roots,
                spaces,
                wall_ms,
                detail_cols,
                color,
                layout_mode,
                layout == .dock,
            );
        } else if (wl.hasLockedFilterOrScope()) {
            const q_msg = if (wl.filter_buf.items.len > 0)
                try std.fmt.allocPrint(tmp, "Query retained: \"{s}\" — backspace to edit or Esc to clear.", .{wl.filter_buf.items})
            else
                try std.fmt.allocPrint(tmp, "Place scope: @{s} — press Esc or p to change scope.", .{wl.place_scope.?});
            try detail_build.rows.append(tmp, try renderSegsFitted(tmp, &.{.{ .text = "No matching entry selected", .style = pal.muted ++ pal.bold }}, detail_cols, color));
            try detail_build.choice_owners.append(tmp, null);
            try detail_build.rows.append(tmp, try renderSegsFitted(tmp, &.{.{ .text = "Selection, detail pane, and action/choice hotkeys are cleared.", .style = pal.muted }}, detail_cols, color));
            try detail_build.choice_owners.append(tmp, null);
            try detail_build.rows.append(tmp, try renderSegsFitted(tmp, &.{}, detail_cols, false));
            try detail_build.choice_owners.append(tmp, null);
            try detail_build.rows.append(tmp, try renderSegsFitted(tmp, &.{.{ .text = q_msg, .style = pal.muted }}, detail_cols, color));
            try detail_build.choice_owners.append(tmp, null);
        } else if (wl.tab == .now) {
            try detail_build.rows.append(tmp, try renderSegsFitted(tmp, &.{.{ .text = "All caught up", .style = pal.string ++ pal.bold }}, detail_cols, color));
            try detail_build.choice_owners.append(tmp, null);
            const rec_hint = if (counts.recent_total > 0)
                try std.fmt.allocPrint(tmp, "Press ] to review {d} recent outcome{s}.", .{ counts.recent_total, if (counts.recent_total == 1) "" else "s" })
            else
                "Active background work and decisions will appear here.";
            try detail_build.rows.append(tmp, try renderSegsFitted(tmp, &.{.{ .text = rec_hint, .style = pal.muted }}, detail_cols, color));
            try detail_build.choice_owners.append(tmp, null);
        } else {
            try detail_build.rows.append(tmp, try renderSegsFitted(tmp, &.{.{ .text = "No outcome to inspect", .style = pal.muted ++ pal.bold }}, detail_cols, color));
            try detail_build.choice_owners.append(tmp, null);
            if (counts.active_total > 0) {
                const act_hint = try std.fmt.allocPrint(tmp, "Press [ to return to Active ({d}).", .{counts.active_total});
                try detail_build.rows.append(tmp, try renderSegsFitted(tmp, &.{.{ .text = act_hint, .style = pal.muted }}, detail_cols, color));
                try detail_build.choice_owners.append(tmp, null);
            }
        }
    }

    const detail_total = detail_build.rows.items.len;
    if (detail_viewport == 0 and wl.focus == .preview) wl.focus = .list;
    const max_detail_scroll = detail_total -| detail_viewport;
    if (wl.preview_scroll > max_detail_scroll) wl.preview_scroll = max_detail_scroll;
    const detail_overflows = detail_total > detail_viewport and detail_viewport > 0;

    if (layout == .split and detail_overflows and selected_entry != null) {
        if (detail_build.props_row_index) |p_idx| {
            const first_line = @min(wl.preview_scroll + 1, detail_total);
            const last_line = @min(wl.preview_scroll + detail_viewport, detail_total);
            const range_str = try std.fmt.allocPrint(tmp, " {d}-{d}/{d}", .{ first_line, last_line, detail_total });
            const range_w = codeshape.displayWidth(range_str);
            if (detail_cols > range_w + 8) {
                const existing = detail_build.rows.items[p_idx];
                const trimmed_left = try exactCellRow(tmp, existing, detail_cols - range_w);
                detail_build.rows.items[p_idx] = if (color)
                    try std.fmt.allocPrint(tmp, "{s}{s}{s}{s}", .{ trimmed_left, pal.muted, range_str, ansi_reset })
                else
                    try std.fmt.allocPrint(tmp, "{s}{s}", .{ trimmed_left, range_str });
            }
        }
    }

    const allow_quick_pick = !is_tiny and !wl.place_picker_active and selected_entry != null and wl.tab == .now;
    var preview_start_row: usize = 0;
    var preview_end_row: usize = 0;
    var preview_start_col: usize = 0;
    var preview_end_col: usize = 0;

    switch (layout) {
        .split => |s| {
            const body_rows = s.body_rows -| extra_bottom;
            const div_style = if (wl.focus == .preview) pal.entity else pal.guide;
            preview_start_row = header_rows;
            preview_end_row = header_rows + body_rows;
            preview_start_col = s.right_start;
            preview_end_col = safe_cols;

            const blank_left = try renderSegsFitted(tmp, &.{}, s.left_cols, false);
            const blank_right = try renderSegsFitted(tmp, &.{}, s.right_cols, false);

            for (0..body_rows) |off| {
                const out_r = header_rows + off;
                if (out_r >= safe_rows) break;
                const left_line = if (off < list_rendered.items.len) try exactCellRow(tmp, list_rendered.items[off], s.left_cols) else blank_left;
                const d_idx = wl.preview_scroll + off;
                const right_line = if (d_idx < detail_total) try exactCellRow(tmp, detail_build.rows.items[d_idx], s.right_cols) else blank_right;

                const combined = try renderSplitLine(allocator, left_line, div_style, right_line, color);
                allocator.free(output[out_r]);
                output[out_r] = combined;

                if (off < list_hit_indices.items.len) {
                    if (place_hit_present.items[off]) {
                        const slug_copy = if (place_hit_slugs.items[off]) |slug| try allocator.dupe(u8, slug) else null;
                        try hits.append(allocator, .{
                            .row = out_r,
                            .start_col = 0,
                            .end_col = s.left_cols,
                            .action = .{ .select_place = slug_copy },
                        });
                    } else if (!wl.hasModalPrompt()) {
                        if (list_hit_indices.items[off]) |c_idx| {
                            try hits.append(allocator, .{
                                .row = out_r,
                                .start_col = 0,
                                .end_col = s.left_cols,
                                .action = .{ .select_work_index = c_idx },
                            });
                        }
                    }
                }

                if (!wl.hasModalPrompt() and selected_entry != null) {
                    var added_choice_hit = false;
                    if (allow_quick_pick and d_idx < detail_build.choice_owners.items.len) {
                        if (detail_build.choice_owners.items[d_idx]) |choice_idx| {
                            try hits.append(allocator, .{
                                .row = out_r,
                                .start_col = s.right_start,
                                .end_col = safe_cols,
                                .action = .{ .pick_choice = .{ .index = choice_idx, .guard = selected_entry.?.guard } },
                            });
                            added_choice_hit = true;
                        }
                    }
                    if (!added_choice_hit) {
                        try hits.append(allocator, .{
                            .row = out_r,
                            .start_col = s.right_start,
                            .end_col = safe_cols,
                            .action = .focus_preview,
                        });
                    }
                }
            }
        },
        .dock => {
            const list_start = header_rows;
            for (0..total_list_rows) |off| {
                const out_r = list_start + off;
                if (out_r >= safe_rows) break;
                if (off < list_rendered.items.len) {
                    allocator.free(output[out_r]);
                    output[out_r] = try allocator.dupe(u8, list_rendered.items[off]);
                    if (place_hit_present.items[off]) {
                        const slug_copy = if (place_hit_slugs.items[off]) |slug| try allocator.dupe(u8, slug) else null;
                        try hits.append(allocator, .{
                            .row = out_r,
                            .start_col = 0,
                            .end_col = safe_cols,
                            .action = .{ .select_place = slug_copy },
                        });
                    } else if (!wl.hasModalPrompt()) {
                        if (list_hit_indices.items[off]) |c_idx| {
                            try hits.append(allocator, .{
                                .row = out_r,
                                .start_col = 0,
                                .end_col = safe_cols,
                                .action = .{ .select_work_index = c_idx },
                            });
                        }
                    }
                }
            }

            const sep_row = list_start + total_list_rows;
            if (sep_row < safe_rows) {
                var sep_segs: std.ArrayList(CellSeg) = .empty;
                if (selected_entry) |entry| {
                    const label = try std.fmt.allocPrint(tmp, "#{d} Detail", .{entry.numeric_id});
                    try sep_segs.append(tmp, .{ .text = "─ ", .style = pal.guide });
                    try sep_segs.append(tmp, .{ .text = label, .style = if (wl.focus == .preview) pal.entity ++ pal.bold else pal.bold });
                    if (detail_overflows) {
                        const first_line = @min(wl.preview_scroll + 1, detail_total);
                        const last_line = @min(wl.preview_scroll + detail_viewport, detail_total);
                        const range_txt = try std.fmt.allocPrint(tmp, "{d}-{d}/{d}", .{ first_line, last_line, detail_total });
                        try sep_segs.append(tmp, .{ .text = " · ", .style = pal.muted });
                        try sep_segs.append(tmp, .{ .text = range_txt, .style = pal.entity });
                    }
                    try sep_segs.append(tmp, .{ .text = " ", .style = "" });
                }
                const used = segsDisplayWidth(sep_segs.items);
                const rem = safe_cols -| used;
                if (rem > 0) {
                    var fill: std.ArrayList(u8) = .empty;
                    for (0..rem) |_| try fill.appendSlice(tmp, "─");
                    try sep_segs.append(tmp, .{ .text = fill.items, .style = pal.guide });
                }
                allocator.free(output[sep_row]);
                output[sep_row] = try renderSegsFitted(allocator, sep_segs.items, safe_cols, color);
            }

            const dock_start = sep_row + 1;
            preview_start_row = dock_start;
            preview_end_row = @min(safe_rows, dock_start + detail_viewport);
            preview_start_col = 0;
            preview_end_col = safe_cols;

            for (0..detail_viewport) |off| {
                const out_r = dock_start + off;
                if (out_r >= safe_rows) break;
                const d_idx = wl.preview_scroll + off;
                if (d_idx < detail_total) {
                    allocator.free(output[out_r]);
                    output[out_r] = try exactCellRow(allocator, detail_build.rows.items[d_idx], safe_cols);
                }
                if (!wl.hasModalPrompt() and selected_entry != null) {
                    var added_choice_hit = false;
                    if (allow_quick_pick and d_idx < detail_build.choice_owners.items.len) {
                        if (detail_build.choice_owners.items[d_idx]) |choice_idx| {
                            try hits.append(allocator, .{
                                .row = out_r,
                                .start_col = 0,
                                .end_col = safe_cols,
                                .action = .{ .pick_choice = .{ .index = choice_idx, .guard = selected_entry.?.guard } },
                            });
                            added_choice_hit = true;
                        }
                    }
                    if (!added_choice_hit) {
                        try hits.append(allocator, .{
                            .row = out_r,
                            .start_col = 0,
                            .end_col = safe_cols,
                            .action = .focus_preview,
                        });
                    }
                }
            }
        },
        .tiny => {
            for (0..total_list_rows) |off| {
                const out_r = header_rows + off;
                if (out_r >= safe_rows) break;
                if (off < list_rendered.items.len) {
                    allocator.free(output[out_r]);
                    output[out_r] = try allocator.dupe(u8, list_rendered.items[off]);
                    if (place_hit_present.items[off]) {
                        const slug_copy = if (place_hit_slugs.items[off]) |slug| try allocator.dupe(u8, slug) else null;
                        try hits.append(allocator, .{
                            .row = out_r,
                            .start_col = 0,
                            .end_col = safe_cols,
                            .action = .{ .select_place = slug_copy },
                        });
                    } else if (!wl.hasModalPrompt()) {
                        if (list_hit_indices.items[off]) |c_idx| {
                            try hits.append(allocator, .{
                                .row = out_r,
                                .start_col = 0,
                                .end_col = safe_cols,
                                .action = .{ .select_work_index = c_idx },
                            });
                        }
                    }
                }
            }
        },
    }

    if (help_rows == 2 and safe_rows >= footer_rows + 2) {
        try appendHelpStripRows(allocator, output, safe_rows - footer_rows - 2, safe_cols, color);
    }
    if (show_inline_draft_banner and safe_rows >= footer_rows + 1) {
        const b_row = safe_rows - footer_rows - 1;
        const banner = wl.status_banner.?;
        const b_style = if (wl.stale_input or containsAsciiIgnoreCase(banner, "Nothing sent"))
            pal.number ++ pal.bold
        else
            pal.muted;
        allocator.free(output[b_row]);
        output[b_row] = try renderSegsFitted(allocator, &.{.{ .text = banner, .style = b_style }}, safe_cols, color);
    }

    var cursor_row: ?usize = null;
    var cursor_col: ?usize = null;
    if (footer_rows >= 1) {
        const f_row = safe_rows - 1;
        const footer_res = try composeWorkFooterRow(
            allocator,
            tmp,
            wl,
            selected_entry,
            allow_quick_pick,
            can_undo,
            detail_viewport > 0,
            is_tiny,
            safe_cols,
            color,
        );
        allocator.free(output[f_row]);
        output[f_row] = footer_res.row;
        if (footer_res.cursor_col) |cc| {
            cursor_row = f_row + 1;
            cursor_col = cc;
        }
    }

    return .{
        .rows = output,
        .hits = try hits.toOwnedSlice(allocator),
        .cursor_row = cursor_row,
        .cursor_col = cursor_col,
        .total_content_lines = choices.len,
        .viewport_content_lines = total_list_rows,
        .preview_total_lines = detail_total,
        .preview_viewport_lines = detail_viewport,
        .preview_start_row = preview_start_row,
        .preview_end_row = preview_end_row,
        .preview_start_col = preview_start_col,
        .preview_end_col = preview_end_col,
        .allow_quick_pick = allow_quick_pick,
    };
}

const InputLineLayout = struct {
    text: []u8,
    cursor_col: usize,
};

fn inputLine(allocator: Allocator, label: []const u8, text: []const u8, raw_cursor: usize, cols: usize) Allocator.Error!InputLineLayout {
    const safe_cols = @max(cols, 1);
    const prefix = try padOrClipRow(allocator, label, safe_cols -| @min(safe_cols / 3, 14) -| 1);
    defer allocator.free(prefix);
    const prefix_width = codeshape.displayWidth(prefix);
    const available = @max(@as(usize, 1), safe_cols -| prefix_width -| 1);
    const cursor = @min(raw_cursor, text.len);

    var start: usize = 0;
    var cursor_width = codeshape.displayWidth(text[0..cursor]);
    while (start < cursor and cursor_width > available) {
        const g = codeshape.nextGrapheme(text[0..cursor], start);
        cursor_width -|= g.width;
        start += g.len;
    }

    var slice_end = start;
    var visible_width: usize = 0;
    while (slice_end < text.len) {
        const g = codeshape.nextGrapheme(text, slice_end);
        if (visible_width + g.width > available) break;
        visible_width += g.width;
        slice_end += g.len;
    }

    const line = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, text[start..slice_end] });
    return .{
        .text = line,
        .cursor_col = @min(safe_cols, prefix_width + cursor_width + 1),
    };
}

fn inspectorProvenance(allocator: Allocator, tr: TranscriptSnapshot, cols: usize, spaces: SpacesContext) Allocator.Error![]u8 {
    const kind = switch (tr.boundary.kind) {
        .worktree => "Worktree",
        .readonly => "Read-only (advisory)",
        .shared => "Shared",
        .container => "Container",
        .remote => "Remote",
    };
    const boundary = if (tr.boundary.profile) |profile|
        try std.fmt.allocPrint(allocator, "{s} / {s}", .{ kind, profile })
    else
        try allocator.dupe(u8, kind);
    defer allocator.free(boundary);

    const target = tr.target orelse return allocator.dupe(u8, boundary);
    const label = if (isAssistantDirTarget(target.repo, spaces))
        "assistant"
    else if (spaces.catalog.findByPath(target.repo)) |place|
        place.slug
    else if (store_mod.normalizeWorkspaceName(target.repo)) |norm|
        norm
    else blk: {
        const basename = std.fs.path.basename(target.repo);
        break :blk if (basename.len == 0) target.repo else basename;
    };
    const repo = try store_mod.sanitizePublicText(allocator, label);
    defer allocator.free(repo);
    std.mem.replaceScalar(u8, repo, '\n', ' ');

    const repo_cols = cols -| (codeshape.displayWidth(boundary) + 3);
    if (repo.len == 0 or repo_cols == 0) return allocator.dupe(u8, boundary);
    const short_repo = try truncateToCols(allocator, repo, repo_cols);
    defer allocator.free(short_repo);
    return std.fmt.allocPrint(allocator, "{s} · {s}", .{ short_repo, boundary });
}

fn appendInspectorLiteral(allocator: Allocator, lines: *std.ArrayList([]u8), text: []const u8, cols: usize) Allocator.Error!void {
    const wrapped = try codeshape.formatLiteral(allocator, text, cols);
    errdefer codeshape.freeRows(allocator, wrapped);
    try lines.appendSlice(allocator, wrapped);
    allocator.free(wrapped);
}

fn renderLineageLinksRow(
    allocator: Allocator,
    tmp: Allocator,
    out_rows: [][]u8,
    hits: *std.ArrayList(OverlayHitRegion),
    tr: TranscriptSnapshot,
    row: usize,
    safe_cols: usize,
    color: bool,
) Allocator.Error!bool {
    if (tr.parent_id == null and tr.workflow.handoff_packet == null) return false;
    var links: std.ArrayList(u8) = .empty;
    const parent = tr.parent_id orelse if (tr.workflow.handoff_packet) |packet| packet.parent_id else null;
    const root = tr.lineage_root_id orelse if (tr.workflow.handoff_packet) |packet| packet.lineage_root_id else null;
    for ([_]?[]const u8{ parent, root }, [_][]const u8{ "Parent", "Root" }) |target, label| {
        const id = target orelse continue;
        const start = codeshape.displayWidth(links.items);
        try links.print(tmp, "[{s} {s}]", .{ label, try store_mod.sanitizePublicText(tmp, id) });
        const end = codeshape.displayWidth(links.items);
        if (end <= safe_cols and !std.mem.eql(u8, id, tr.id)) {
            const owned = try allocator.dupe(u8, id);
            errdefer allocator.free(owned);
            try hits.append(allocator, .{ .row = row, .start_col = start, .end_col = end, .action = .{ .open_job = owned } });
        }
        try links.appendSlice(tmp, "  ");
    }
    if (links.items.len == 0) return false;
    try writeWorkRow(allocator, out_rows, row, links.items, safe_cols, if (color) pal.inline_code else "");
    return true;
}

fn appendPeekSectionHeader(
    allocator: Allocator,
    lines: *std.ArrayList([]u8),
    glyph: []const u8,
    label: []const u8,
    accent: []const u8,
    safe_cols: usize,
    color: bool,
) Allocator.Error!void {
    const raw = if (color)
        try std.fmt.allocPrint(allocator, "{s}{s}{s} {s}{s}", .{ pal.bold, accent, glyph, label, ansi_reset })
    else
        try std.fmt.allocPrint(allocator, "{s} {s}", .{ glyph, label });
    defer allocator.free(raw);
    try lines.append(allocator, try padOrClipRow(allocator, raw, safe_cols));
}

fn appendLabeledCodeShapedProse(
    allocator: Allocator,
    tmp: Allocator,
    lines: *std.ArrayList([]u8),
    label: []const u8,
    text: []const u8,
    safe_cols: usize,
    color: bool,
    layout_mode: codeshape.LayoutMode,
) Allocator.Error!void {
    const first_prefix = if (color)
        try std.fmt.allocPrint(tmp, "{s}│ {s}{s}: {s}", .{ pal.guide, pal.muted, label, ansi_reset })
    else
        try std.fmt.allocPrint(tmp, "│ {s}: ", .{label});
    const rest_prefix = if (color)
        pal.guide ++ "│   " ++ ansi_reset
    else
        "│   ";
    const safe_width = @max(safe_cols, 1);
    const shaped = try codeshape.formatProseStyled(allocator, text, safe_width, .{
        .color = color,
        .layout = layout_mode,
        .first_prefix = first_prefix,
        .rest_prefix = rest_prefix,
        .prose_measure = @min(safe_width, 58),
    });
    defer codeshape.freeRows(allocator, shaped);
    for (shaped) |row| {
        try lines.append(allocator, try allocator.dupe(u8, row));
    }
}

fn appendInspectorStyledLiteral(
    allocator: Allocator,
    lines: *std.ArrayList([]u8),
    label: []const u8,
    value: []const u8,
    safe_cols: usize,
    color: bool,
) Allocator.Error!void {
    const full = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ label, value });
    defer allocator.free(full);
    const wrapped = try codeshape.formatLiteral(allocator, full, safe_cols);
    defer codeshape.freeRows(allocator, wrapped);
    for (wrapped, 0..) |row, idx| {
        if (color and idx == 0 and row.len >= label.len + 1) {
            try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{
                pal.muted,
                row[0 .. label.len + 1],
                ansi_reset,
                row[label.len + 1 ..],
            }));
        } else {
            try lines.append(allocator, try allocator.dupe(u8, row));
        }
    }
}

fn appendWorkflowDetails(
    allocator: Allocator,
    tmp: Allocator,
    lines: *std.ArrayList([]u8),
    work_entry: ?store_mod.WorkEntry,
    wall_ms: i64,
    tr: TranscriptSnapshot,
    safe_cols: usize,
    color: bool,
    layout_mode: codeshape.LayoutMode,
) Allocator.Error!void {
    if (work_entry) |entry| if (try side_rail.subtitle(tmp, entry, wall_ms)) |detail| {
        try appendInspectorLiteral(allocator, lines, try store_mod.sanitizePublicText(tmp, detail), safe_cols);
    };
    if (tr.workflow.wake) |wake| {
        const trigger = wake.trigger;
        if (trigger.watch) |probe| {
            const cmd = try store_mod.sanitizePublicText(tmp, probe.cmd);
            try appendInspectorStyledLiteral(allocator, lines, "Watching", cmd, safe_cols, color);
        }
        if (trigger.barrier) |barrier| {
            const ids = try std.mem.join(tmp, ", ", barrier.after);
            const safe = try store_mod.sanitizePublicText(tmp, ids);
            const lbl = try std.fmt.allocPrint(tmp, "Waiting ({s})", .{@tagName(barrier.mode)});
            try appendInspectorStyledLiteral(allocator, lines, lbl, safe, safe_cols, color);
        }
    }
    if (tr.workflow.handoff_packet) |packet| {
        try appendPeekSectionHeader(allocator, lines, "◈", "Handoff packet", pal.entity, safe_cols, color);
        const safe_goal = try store_mod.sanitizePublicText(tmp, packet.goal);
        if (safe_goal.len > 0) {
            try appendLabeledCodeShapedProse(allocator, tmp, lines, "Goal", safe_goal, safe_cols, color, layout_mode);
        }
        if (packet.context) |context| {
            const safe_ctx = try store_mod.sanitizePublicText(tmp, context);
            if (safe_ctx.len > 0) {
                try appendLabeledCodeShapedProse(allocator, tmp, lines, "Context", safe_ctx, safe_cols, color, layout_mode);
            }
        }
        for (packet.refs) |ref| {
            try appendInspectorStyledLiteral(allocator, lines, "Ref", try store_mod.sanitizePublicText(tmp, ref), safe_cols, color);
        }
        const stop_text = if (packet.stop_condition.len == 0) "Not set" else try store_mod.sanitizePublicText(tmp, packet.stop_condition);
        if (packet.stop_condition.len == 0) {
            try appendInspectorStyledLiteral(allocator, lines, "Stop condition", stop_text, safe_cols, color);
        } else {
            try appendLabeledCodeShapedProse(allocator, tmp, lines, "Stop condition", stop_text, safe_cols, color, layout_mode);
        }
        try appendInspectorStyledLiteral(allocator, lines, "State file", try store_mod.sanitizePublicText(tmp, packet.state_file orelse "Not set"), safe_cols, color);
        try lines.append(allocator, try allocator.dupe(u8, ""));
    }
}

fn formatTranscriptEventEntry(allocator: Allocator, tmp: Allocator, ev: anytype) Allocator.Error![]u8 {
    _ = tmp;
    if (ev.workflow) |workflow| switch (workflow) {
        .wake_probe => |probe| return std.fmt.allocPrint(allocator, "[{s}] #{d} · exit {?d}{s}", .{
            ev.kind.label(),
            probe.probe_count,
            probe.exit_code,
            if (probe.timed_out) " · timed out" else "",
        }),
        else => {},
    };
    return std.fmt.allocPrint(allocator, "[{s}] {s}", .{ ev.kind.label(), ev.text });
}

const WakeFooterPlan = struct {
    use_compact: bool,
    tail: []const u8,
    row_count: usize,
};

fn measureWakeButtonRows(buttons: []const side_rail.Action, use_compact: bool, tail: []const u8, safe_cols: usize) usize {
    const tail_width = codeshape.displayWidth(tail);
    var rows: usize = 1;
    var col_cursor: usize = 1;
    for (buttons) |action| {
        const label = if (use_compact) action.compactInspectorLabel() else action.inspectorLabel();
        const label_width = codeshape.displayWidth(label);
        const sep_len: usize = if (col_cursor > 1) 1 else 0;
        if (col_cursor > 1 and col_cursor + sep_len + label_width > safe_cols) {
            rows += 1;
            col_cursor = 1;
        } else if (sep_len > 0) {
            col_cursor += 1;
        }
        col_cursor += label_width;
    }
    if (tail_width > 0 and col_cursor > 1 and col_cursor + tail_width > safe_cols) {
        rows += 1;
    }
    return rows;
}

fn planWakeFooter(entry: store_mod.WorkEntry, evidence_view: bool, safe_cols: usize, max_rows: usize) WakeFooterPlan {
    const actions = side_rail.Actions.init(entry, entry.workflow.handoff_packet != null);
    const buttons = actions.slice();
    const full_tail = if (evidence_view) " · v Transcript · y Copy · Esc" else " · v Evidence · y Copy · Esc";
    const compact_tail = " · v · y · Esc";

    if (measureWakeButtonRows(buttons, false, full_tail, safe_cols) == 1) {
        return .{ .use_compact = false, .tail = full_tail, .row_count = 1 };
    }
    if (measureWakeButtonRows(buttons, false, compact_tail, safe_cols) == 1) {
        return .{ .use_compact = false, .tail = compact_tail, .row_count = 1 };
    }
    if (measureWakeButtonRows(buttons, true, compact_tail, safe_cols) == 1) {
        return .{ .use_compact = true, .tail = compact_tail, .row_count = 1 };
    }
    const wrapped_rows = measureWakeButtonRows(buttons, true, compact_tail, safe_cols);
    return .{
        .use_compact = true,
        .tail = compact_tail,
        .row_count = @min(@max(@as(usize, 1), max_rows), wrapped_rows),
    };
}

fn renderWakeFooterButtons(
    allocator: Allocator,
    tmp: Allocator,
    out_rows: [][]u8,
    hits: *std.ArrayList(OverlayHitRegion),
    entry: store_mod.WorkEntry,
    plan: WakeFooterPlan,
    start_row: usize,
    row_count: usize,
    safe_cols: usize,
    color: bool,
) Allocator.Error!void {
    const buttons = side_rail.Actions.init(entry, entry.workflow.handoff_packet != null);
    const style = if (color) pal.inline_code else "";
    var row_offset: usize = 0;
    var footer: std.ArrayList(u8) = .empty;
    try footer.appendSlice(tmp, " ");
    var col_cursor: usize = 1;

    for (buttons.slice()) |action| {
        const label = if (plan.use_compact) action.compactInspectorLabel() else action.inspectorLabel();
        const label_width = codeshape.displayWidth(label);
        const sep_len: usize = if (col_cursor > 1) 1 else 0;
        if (col_cursor > 1 and col_cursor + sep_len + label_width > safe_cols and row_offset + 1 < row_count) {
            try writeWorkRow(allocator, out_rows, start_row + row_offset, footer.items, safe_cols, style);
            row_offset += 1;
            footer.clearRetainingCapacity();
            try footer.appendSlice(tmp, " ");
            col_cursor = 1;
        } else if (sep_len > 0) {
            try footer.append(tmp, ' ');
            col_cursor += 1;
        }
        const start = col_cursor;
        try footer.appendSlice(tmp, label);
        col_cursor += label_width;
        if (start < safe_cols) {
            try hits.append(allocator, .{
                .row = start_row + row_offset,
                .start_col = start,
                .end_col = @min(col_cursor, safe_cols),
                .action = .{ .wake_action = .{ .action = action, .guard = entry.guard } },
            });
        }
    }

    const tail_width = codeshape.displayWidth(plan.tail);
    if (col_cursor + tail_width <= safe_cols) {
        try footer.appendSlice(tmp, plan.tail);
    } else if (row_offset + 1 < row_count) {
        try writeWorkRow(allocator, out_rows, start_row + row_offset, footer.items, safe_cols, style);
        row_offset += 1;
        footer.clearRetainingCapacity();
        const trimmed_tail = std.mem.trimStart(u8, plan.tail, " ·");
        try footer.append(tmp, ' ');
        try footer.appendSlice(tmp, trimmed_tail);
    }
    try writeWorkRow(allocator, out_rows, start_row + row_offset, footer.items, safe_cols, style);
}

fn syncChoiceOwners(
    allocator: Allocator,
    owners: *std.ArrayList(?usize),
    target_len: usize,
) Allocator.Error!void {
    while (owners.items.len < target_len) {
        try owners.append(allocator, null);
    }
}

fn appendChoiceLines(
    allocator: Allocator,
    tmp: Allocator,
    lines: *std.ArrayList([]u8),
    choice_owners: ?*std.ArrayList(?usize),
    choices: []const []const u8,
    cols: usize,
    color: bool,
    layout_mode: codeshape.LayoutMode,
) Allocator.Error!void {
    for (choices, 0..) |choice, idx| {
        if (choice_owners) |owners| {
            try syncChoiceOwners(allocator, owners, lines.items.len);
        }
        try appendCodeShapedChoice(
            allocator,
            tmp,
            lines,
            choice_owners,
            idx,
            choice,
            cols,
            color,
            layout_mode,
            "│ ",
            pal.guide ++ "│ " ++ ansi_reset,
        );
    }
}

pub fn renderTranscriptPeekOverlay(
    allocator: Allocator,
    maybe_tr: ?TranscriptSnapshot,
    tp: *TranscriptPeekState,
    rows: usize,
    cols: usize,
    color: bool,
    spaces: SpacesContext,
    layout_mode: codeshape.LayoutMode,
) Allocator.Error!RenderedOverlay {
    const safe_rows = @max(rows, 1);
    const safe_cols = @max(cols, 1);

    var out_rows = try allocator.alloc([]u8, safe_rows);
    var filled: usize = 0;
    errdefer {
        for (out_rows[0..filled]) |r| allocator.free(r);
        allocator.free(out_rows);
    }
    for (0..safe_rows) |idx| {
        out_rows[idx] = try allocator.dupe(u8, "");
        filled += 1;
    }

    var hits: std.ArrayList(OverlayHitRegion) = .empty;
    errdefer {
        for (hits.items) |h| h.deinit(allocator);
        hits.deinit(allocator);
    }

    const back_label = if (tp.return_anchor.from_work_list) "← Back to work list" else "← Back to message";
    try hits.append(allocator, .{
        .row = 0,
        .start_col = 0,
        .end_col = @min(codeshape.displayWidth(back_label), safe_cols),
        .action = .back,
    });

    if (safe_rows >= 2) {
        allocator.free(out_rows[1]);
        if (maybe_tr) |tr| {
            var meta: std.ArrayList(u8) = .empty;
            defer meta.deinit(allocator);
            const st_label = if (tr.state == .ready) "ready to review" else tr.state.shortLabel();
            if (color) try meta.appendSlice(allocator, stateColor(tr.state));
            try meta.print(allocator, "[{s} {s}]", .{ stateGlyph(tr.state), st_label });
            if (color) try meta.appendSlice(allocator, ansi_reset);

            var mt_buf: [128]u8 = undefined;
            const mt = formatModelThinking(&mt_buf, tr.model_name, tr.reasoning_effort);
            if (mt.len > 0) {
                if (color) try meta.appendSlice(allocator, pal.guide);
                try meta.appendSlice(allocator, " · ");
                if (color) try meta.appendSlice(allocator, pal.entity);
                try meta.print(allocator, "[{s}]", .{mt});
                if (color) try meta.appendSlice(allocator, ansi_reset);
            }
            if (tr.branch_name.len > 0) {
                if (color) try meta.appendSlice(allocator, pal.guide);
                try meta.appendSlice(allocator, " · ");
                if (color) try meta.appendSlice(allocator, pal.keyword);
                try meta.print(allocator, "[{s}]", .{tr.branch_name});
                if (color) try meta.appendSlice(allocator, ansi_reset);
            }
            if (color) try meta.appendSlice(allocator, pal.muted);
            try meta.print(allocator, " · For: {s}", .{tr.recipient_label});
            if (color) try meta.appendSlice(allocator, ansi_reset);
            out_rows[1] = try padOrClipRow(allocator, meta.items, safe_cols);
        } else {
            const label = if (color) pal.muted ++ "Delegation unavailable" ++ ansi_reset else "Delegation unavailable";
            out_rows[1] = try padOrClipRow(allocator, label, safe_cols);
        }
    }

    const result = if (maybe_tr) |tr| tr.result else null;
    const recorded_result = if (result != null and result.?.evidence.len > 0) result else null;
    var body_start: usize = @min(2, safe_rows);
    if (maybe_tr) |tr| {
        if (body_start < safe_rows) {
            const provenance = try inspectorProvenance(allocator, tr, safe_cols, spaces);
            defer allocator.free(provenance);
            try writeWorkRow(allocator, out_rows, body_start, provenance, safe_cols, if (color) pal.muted else "");
            body_start += 1;
        }
    }
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    if (maybe_tr) |tr| {
        if (body_start + 4 < safe_rows and try renderLineageLinksRow(allocator, tmp, out_rows, &hits, tr, body_start, safe_cols, color)) {
            body_start += 1;
        }
    }
    const wake_footer_actions = if (tp.work_read_only or tp.input_mode != .none)
        store_mod.WorkActions{}
    else if (tp.work_entry) |entry|
        entry.actions
    else
        store_mod.WorkActions{};
    const has_wake_footer = tp.work_entry != null and (wake_footer_actions.run_now or wake_footer_actions.snooze or wake_footer_actions.cancel or wake_footer_actions.drop);
    const max_wake_rows: usize = if (safe_rows >= 8) 3 else if (safe_rows >= 7) 2 else 1;
    const wake_plan: ?WakeFooterPlan = if (has_wake_footer and safe_rows >= 5)
        planWakeFooter(tp.work_entry.?, tp.evidence_view, safe_cols, max_wake_rows)
    else
        null;
    const action_rows: usize = if (wake_plan) |plan| plan.row_count else if (safe_rows >= 5) 1 else 0;
    const has_banner_row = safe_rows >= 5 + action_rows;
    const footer_rows: usize = action_rows + (if (has_banner_row) @as(usize, 1) else 0);
    const body_end: usize = safe_rows -| footer_rows;
    if (!tp.evidence_view and body_end -| body_start >= 3) {
        if (recorded_result) |r| {
            const summary = try std.fmt.allocPrint(allocator, "Evidence · rev {d} · gen {d} · {d} ref{s}", .{
                r.rev, r.generation, r.evidence.len, if (r.evidence.len == 1) "" else "s",
            });
            defer allocator.free(summary);
            try writeWorkRow(allocator, out_rows, body_start, summary, safe_cols, if (color) pal.muted else "");
            body_start += 1;
        }
    }
    if (body_end -| body_start >= 2) {
        const rule = try makeRuleRow(allocator, safe_cols, color);
        allocator.free(out_rows[body_start]);
        out_rows[body_start] = rule;
        body_start += 1;
    }

    const body_height: usize = body_end -| body_start;

    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| allocator.free(l);
        lines.deinit(allocator);
    }
    var choice_owners: std.ArrayList(?usize) = .empty;
    defer choice_owners.deinit(allocator);

    if (maybe_tr) |tr| {
        if (tp.evidence_view) {
            try appendInspectorLiteral(allocator, &lines, "Recorded evidence · no landing inferred", safe_cols);
            if (recorded_result) |r| {
                const stamp = try std.fmt.allocPrint(allocator, "Result · rev {d} · gen {d}", .{ r.rev, r.generation });
                defer allocator.free(stamp);
                try appendInspectorLiteral(allocator, &lines, stamp, safe_cols);
                for (r.evidence) |reference| {
                    const label = switch (reference) {
                        .git_commit => |commit| try std.fmt.allocPrint(allocator, "Commit: {s}", .{commit}),
                        .patch => |patch| try std.fmt.allocPrint(allocator, "Patch: {s} · base {s}", .{ patch.digest, patch.baseCommit }),
                        .artifact => |id| try std.fmt.allocPrint(allocator, "Artifact: {s}", .{id}),
                    };
                    defer allocator.free(label);
                    try appendInspectorLiteral(allocator, &lines, label, safe_cols);
                }
            }
            var found = recorded_result != null;
            for (tr.events) |event| {
                if (event.kind != .evidence and event.kind != .child_delivered) continue;
                found = true;
                if (isLiteralTranscriptLine(event.text)) {
                    const label = try std.fmt.allocPrint(allocator, "[rev {d}] {s}", .{ event.rev, event.text });
                    defer allocator.free(label);
                    try appendInspectorLiteral(allocator, &lines, label, safe_cols);
                } else {
                    const tag_plain = try std.fmt.allocPrint(tmp, "[rev {d}] ", .{event.rev});
                    const tag_styled = if (color)
                        try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ pal.muted, tag_plain, ansi_reset })
                    else
                        tag_plain;
                    const clean_ev = try store_mod.sanitizePublicText(tmp, event.text);
                    const shaped = try codeshape.formatProseStyled(allocator, clean_ev, @max(safe_cols, 1), .{
                        .color = color,
                        .layout = layout_mode,
                        .first_prefix = tag_styled,
                        .rest_prefix = "  ",
                        .prose_measure = @min(@max(safe_cols, 1), 58),
                    });
                    defer codeshape.freeRows(allocator, shaped);
                    for (shaped) |row| try lines.append(allocator, try allocator.dupe(u8, row));
                }
            }
            if (!found) try appendInspectorLiteral(allocator, &lines, "No separate evidence recorded.", safe_cols);
        } else {
            try appendWorkflowDetails(allocator, tmp, &lines, tp.work_entry, tp.wall_ms, tr, safe_cols, color, layout_mode);

            var has_request_event = false;
            var has_outcome_event = false;
            var has_blocker_event = false;
            for (tr.events) |ev| {
                switch (ev.kind) {
                    .request => has_request_event = true,
                    .outcome => has_outcome_event = true,
                    .question, .failed => has_blocker_event = true,
                    else => {},
                }
            }

            if (tr.goal.len > 0 and !has_request_event) {
                try appendPeekSectionHeader(allocator, &lines, "◆", "Goal", pal.entity, safe_cols, color);
                try appendCodeShapedMixed(
                    allocator,
                    &lines,
                    tr.goal,
                    safe_cols,
                    color,
                    layout_mode,
                    "│ ",
                    pal.guide ++ "│ " ++ ansi_reset,
                );
                try lines.append(allocator, try allocator.dupe(u8, ""));
            }

            if (tr.next_action.len > 0) {
                try appendPeekSectionHeader(allocator, &lines, "▸", "Next action", pal.inline_code, safe_cols, color);
                try appendCodeShapedMixed(
                    allocator,
                    &lines,
                    tr.next_action,
                    safe_cols,
                    color,
                    layout_mode,
                    "│ ",
                    pal.guide ++ "│ " ++ ansi_reset,
                );
                try lines.append(allocator, try allocator.dupe(u8, ""));
            }

            if (tr.worktree_path.len > 0) {
                const wt_val = if (tr.branch_name.len > 0)
                    try std.fmt.allocPrint(tmp, "{s} ({s})", .{ tr.worktree_path, tr.branch_name })
                else
                    tr.worktree_path;
                try appendInspectorStyledLiteral(allocator, &lines, "Worktree", wt_val, safe_cols, color);
                try lines.append(allocator, try allocator.dupe(u8, ""));
            }

            for (tr.events, 0..) |ev, ev_idx| {
                const accent = switch (ev.kind) {
                    .request => pal.entity,
                    .question => pal.number,
                    .outcome, .accepted, .child_delivered => pal.string,
                    .failed => pal.negation,
                    .steer_sent, .steer_ack, .answer => pal.inline_code,
                    .progress => pal.muted,
                    else => pal.default_fg,
                };
                const section_glyph: ?[]const u8 = switch (ev.kind) {
                    .request => "◆",
                    .outcome => "✓",
                    .question => "?",
                    .answer => "›",
                    .failed => "✕",
                    .child_delivered => "↳",
                    .steer_sent => "→",
                    else => null,
                };
                if (section_glyph) |glyph| {
                    try appendPeekSectionHeader(allocator, &lines, glyph, ev.kind.label(), accent, safe_cols, color);
                    try appendCodeShapedMixed(
                        allocator,
                        &lines,
                        ev.text,
                        safe_cols,
                        color,
                        layout_mode,
                        "│ ",
                        pal.guide ++ "│ " ++ ansi_reset,
                    );
                    if (ev.kind == .question and ev.choices.len > 0) {
                        const is_active = tr.state == .needs_you and tp.work_entry != null and tp.work_entry.?.actions.answer and !tp.work_read_only and tp.input_mode == .none and (ev_idx + 1 == tp.work_entry.?.guard.decision_seq);
                        try appendChoiceLines(allocator, tmp, &lines, if (is_active) &choice_owners else null, ev.choices, safe_cols, color, layout_mode);
                    }
                    try lines.append(allocator, try allocator.dupe(u8, ""));
                } else {
                    const is_probe_receipt = ev.workflow != null and ev.workflow.? == .wake_probe;
                    const is_literal_text = is_probe_receipt or isLiteralTranscriptLine(ev.text);
                    if (is_literal_text) {
                        const raw_entry = try formatTranscriptEventEntry(allocator, tmp, ev);
                        defer allocator.free(raw_entry);
                        const wrapped = try codeshape.formatLiteral(allocator, raw_entry, safe_cols);
                        defer codeshape.freeRows(allocator, wrapped);
                        for (wrapped, 0..) |w, wi| {
                            if (color and wi == 0) {
                                try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ accent, w, ansi_reset }));
                            } else {
                                try lines.append(allocator, try allocator.dupe(u8, w));
                            }
                        }
                    } else {
                        const tag_plain = try std.fmt.allocPrint(tmp, "[{s}] ", .{ev.kind.label()});
                        const tag_styled = if (color)
                            try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ accent, tag_plain, ansi_reset })
                        else
                            tag_plain;
                        const clean_ev = try store_mod.sanitizePublicText(tmp, ev.text);
                        const shaped = try codeshape.formatProseStyled(allocator, clean_ev, @max(safe_cols, 1), .{
                            .color = color,
                            .layout = layout_mode,
                            .first_prefix = tag_styled,
                            .rest_prefix = "  ",
                            .prose_measure = @min(@max(safe_cols, 1), 58),
                        });
                        defer codeshape.freeRows(allocator, shaped);
                        for (shaped) |row| {
                            try lines.append(allocator, try allocator.dupe(u8, row));
                        }
                    }
                    if (ev.kind != .progress) {
                        try lines.append(allocator, try allocator.dupe(u8, ""));
                    }
                }
            }

            if (tr.outcome.len > 0 and !has_outcome_event) {
                try appendPeekSectionHeader(allocator, &lines, "✓", "Outcome", pal.string, safe_cols, color);
                try appendCodeShapedMixed(
                    allocator,
                    &lines,
                    tr.outcome,
                    safe_cols,
                    color,
                    layout_mode,
                    "│ ",
                    pal.guide ++ "│ " ++ ansi_reset,
                );
                try lines.append(allocator, try allocator.dupe(u8, ""));
            }

            if (tr.blocker_text.len > 0 and !has_blocker_event) {
                try appendPeekSectionHeader(allocator, &lines, "?", "Blocker", pal.number, safe_cols, color);
                try appendCodeShapedMixed(
                    allocator,
                    &lines,
                    tr.blocker_text,
                    safe_cols,
                    color,
                    layout_mode,
                    "│ ",
                    pal.guide ++ "│ " ++ ansi_reset,
                );
                if (tr.question_choices.len > 0) {
                    const is_active = tr.state == .needs_you and tp.work_entry != null and tp.work_entry.?.actions.answer and !tp.work_read_only and tp.input_mode == .none;
                    try appendChoiceLines(allocator, tmp, &lines, if (is_active) &choice_owners else null, tr.question_choices, safe_cols, color, layout_mode);
                }
                try lines.append(allocator, try allocator.dupe(u8, ""));
            }

            if (tr.last_steer_text.len > 0) {
                const ack_str = if (tr.ack_rev >= tr.rev) "worker acknowledged" else "Sent · not yet acknowledged";
                const receipt = try std.fmt.allocPrint(allocator, "Last instruction: {s} · {s}", .{ tr.last_steer_text, ack_str });
                defer allocator.free(receipt);
                const wrapped = try codeshape.formatLiteral(allocator, receipt, safe_cols);
                defer codeshape.freeRows(allocator, wrapped);
                for (wrapped) |w| {
                    if (color) {
                        try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ pal.inline_code, w, ansi_reset }));
                    } else {
                        try lines.append(allocator, try allocator.dupe(u8, w));
                    }
                }
            }
        }
    } else {
        const wrapped = try codeshape.formatLiteral(allocator, "This delegation is unavailable or access has been revoked.", safe_cols);
        defer codeshape.freeRows(allocator, wrapped);
        for (wrapped) |w| try lines.append(allocator, try allocator.dupe(u8, w));
    }

    const max_scroll = lines.items.len -| body_height;
    if (!tp.initialized_scroll) {
        tp.follow_bottom = if (maybe_tr) |tr| tr.state.isActive() and tr.workflow.handoff_packet == null else false;
        tp.scroll_top = if (tp.follow_bottom) max_scroll else 0;
        tp.initialized_scroll = true;
    } else if (tp.follow_bottom) {
        tp.scroll_top = max_scroll;
    } else if (tp.scroll_top > max_scroll) {
        tp.scroll_top = max_scroll;
    }

    {
        const badge: []const u8 = if (maybe_tr != null and maybe_tr.?.state.isActive() and tp.follow_bottom and lines.items.len > 0)
            "[FOLLOW] "
        else if (lines.items.len > body_height and body_height > 0) blk: {
            const first = @min(tp.scroll_top + 1, lines.items.len);
            const last = @min(tp.scroll_top + body_height, lines.items.len);
            const pct: usize = @min(@as(usize, 100), (last * 100) / lines.items.len);
            break :blk try std.fmt.allocPrint(tmp, "Lines {d}-{d}/{d} ({d}%) ", .{ first, last, lines.items.len, pct });
        } else "";

        const badge_width = codeshape.displayWidth(badge);
        const back_width = codeshape.displayWidth(back_label);
        const show_badge = badge_width > 0 and safe_cols >= back_width + badge_width + 6;
        const left_budget = if (show_badge) safe_cols -| (badge_width + 2) else safe_cols;

        var left_hdr: std.ArrayList(u8) = .empty;
        if (color) try left_hdr.appendSlice(tmp, pal.bold);
        try left_hdr.appendSlice(tmp, back_label);
        if (color) try left_hdr.appendSlice(tmp, pal.normal_weight);
        if (maybe_tr) |tr| {
            try left_hdr.print(tmp, "  ·  #{d} ", .{tr.numeric_id});
            if (color) try left_hdr.appendSlice(tmp, pal.bold);
            try left_hdr.appendSlice(tmp, tr.title);
            if (color) try left_hdr.appendSlice(tmp, pal.normal_weight);
        } else {
            try left_hdr.appendSlice(tmp, "  ·  Delegation unavailable");
        }

        const clipped_left = try padOrClipRow(tmp, left_hdr.items, left_budget);
        var full_hdr: std.ArrayList(u8) = .empty;
        try full_hdr.appendSlice(tmp, clipped_left);
        if (show_badge) {
            const left_vis = codeshape.displayWidth(clipped_left);
            const gap = safe_cols -| (left_vis + badge_width);
            if (gap > 0) try full_hdr.appendNTimes(tmp, ' ', gap);
            try full_hdr.appendSlice(tmp, badge);
        }

        allocator.free(out_rows[0]);
        out_rows[0] = try padStyledCell(allocator, full_hdr.items, safe_cols, if (color) header_bar_style else "", color);
    }

    if (body_height > 0) {
        const active_entry: ?store_mod.WorkEntry = if (!tp.work_read_only and tp.input_mode == .none and tp.work_entry != null and tp.work_entry.?.actions.answer) tp.work_entry.? else null;
        for (0..body_height) |off| {
            const l_idx = tp.scroll_top + off;
            if (l_idx >= lines.items.len) break;
            allocator.free(out_rows[body_start + off]);
            out_rows[body_start + off] = try padOrClipRow(allocator, lines.items[l_idx], safe_cols);
            if (active_entry) |entry| {
                if (!tp.evidence_view and entry.question_choices.len > 0 and l_idx < choice_owners.items.len) {
                    if (choice_owners.items[l_idx]) |opt_idx| {
                        if (opt_idx < entry.question_choices.len) {
                            try hits.append(allocator, .{
                                .row = body_start + off,
                                .start_col = 0,
                                .end_col = safe_cols,
                                .action = .{ .pick_choice = .{ .index = opt_idx, .guard = entry.guard } },
                            });
                        }
                    }
                }
            }
        }
    }

    var cursor_row: ?usize = null;
    var cursor_col: ?usize = null;
    if (has_banner_row) {
        const banner_row = safe_rows - footer_rows;
        allocator.free(out_rows[banner_row]);
        const banner = tp.status_banner orelse "";
        out_rows[banner_row] = if (banner.len > 0)
            try padOrClipRow(allocator, banner, safe_cols)
        else
            try makeRuleRow(allocator, safe_cols, color);
    }
    if (action_rows >= 1) {
        const f_row = safe_rows - action_rows;
        if (tp.input_mode != .none) {
            const label = try std.fmt.allocPrint(tmp, "{s} {s}: ", .{ if (tp.input_mode == .answer) "Answer" else "Steer", tp.target_label orelse tp.delegation_id });
            const laid = try inputLine(tmp, label, tp.input_buf.items, tp.input_cursor, safe_cols);
            const rendered = try padOrClipRow(allocator, laid.text, safe_cols);
            allocator.free(out_rows[f_row]);
            out_rows[f_row] = rendered;
            cursor_row = f_row + 1;
            cursor_col = laid.cursor_col;
        } else if (wake_plan) |plan| {
            try renderWakeFooterButtons(allocator, tmp, out_rows, &hits, tp.work_entry.?, plan, f_row, action_rows, safe_cols, color);
        } else {
            const actions = if (tp.work_read_only) store_mod.WorkActions{} else if (tp.work_entry) |entry| entry.actions else store_mod.WorkActions{};
            const choice_count = if (tp.work_entry) |entry| entry.question_choices.len else 0;
            const footer = try workActionLineWithChoices(allocator, actions, choice_count, if (tp.evidence_view) "v Transcript · y Copy · Esc back" else "v Evidence · y Copy · Esc back");
            defer allocator.free(footer);
            try writeWorkRow(allocator, out_rows, f_row, footer, safe_cols, if (color) pal.inline_code else "");
        }
    }

    return .{
        .rows = out_rows,
        .hits = try hits.toOwnedSlice(allocator),
        .cursor_row = cursor_row,
        .cursor_col = cursor_col,
        .total_content_lines = lines.items.len,
        .viewport_content_lines = body_height,
    };
}

test "preprocessAssistantProse resolves authorized refs only in prose and ignores code blocks, inline code, quotes, and malformed tokens" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();
    store.now_ms_override = 1000;

    const ref = try store.createJob(.{
        .id_override = "dlg_7k2",
        .title = "Diagnose cold starts",
        .goal = "Diagnose cold starts",
    });
    defer ref.deinit(allocator);

    const input =
        "See [[delegation:dlg_7k2]] and [[delegation:dlg_missing]].\n" ++
        "Inline code: `[[delegation:dlg_7k2]]` and malformed [[delegation:../etc/passwd]].\n" ++
        "> Quoted [[delegation:dlg_7k2]]\n" ++
        "    Indented [[delegation:dlg_7k2]]\n" ++
        "```text\n" ++
        "[[delegation:dlg_7k2]]\n" ++
        "```\n" ++
        "Second prose ref: [[delegation:dlg_7k2]].";

    const prep = try preprocessAssistantProse(allocator, input, &store, 80);
    defer prep.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), prep.occurrences.len);
    try std.testing.expectEqualStrings("dlg_7k2", prep.occurrences[0].delegation_id);
    try std.testing.expectEqualStrings("dlg_7k2", prep.occurrences[1].delegation_id);
    try std.testing.expect(std.mem.indexOf(u8, prep.text, "↳ #1 Diagnose cold starts") != null);
    try std.testing.expect(std.mem.indexOf(u8, prep.text, "[delegation unavailable]") != null);
    try std.testing.expect(std.mem.indexOf(u8, prep.text, "`[[delegation:dlg_7k2]]`") != null);
    try std.testing.expect(std.mem.indexOf(u8, prep.text, "[[delegation:../etc/passwd]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, prep.text, "> Quoted [[delegation:dlg_7k2]]") != null);
}

test "Transcript Peek formats Markdown with CodeShape" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const r1 = try store.createJob(.{ .title = "Ready job", .goal = "Ready" });
    defer r1.deinit(allocator);
    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);
    _ = try store.applyStepOutcome(c1.id, c1.rev, .{ .finish = "**Done:** check `src/main.zig`." });

    const r2 = try store.createJob(.{ .title = "Failed job", .goal = "Fail" });
    defer r2.deinit(allocator);
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);
    _ = try store.applyStepOutcome(c2.id, c2.rev, .{ .failed = "Timed out" });

    const r3 = try store.createJob(.{ .title = "Active job", .goal = "Run" });
    defer r3.deinit(allocator);
    const c3 = (try store.claimNextQueued()).?;
    defer c3.deinit(allocator);
    _ = try store.heartbeat(r3.id, "$ zig build test");

    var tp = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, r1.id) };
    defer tp.deinit(allocator);
    const tr = (try store.snapshotTranscript(r1.id)).?;
    defer tr.deinit(allocator);
    const rendered = try renderTranscriptPeekOverlay(allocator, tr, &tp, 16, 60, true, .{}, .codeshape);
    defer rendered.deinit(allocator);

    var saw_done = false;
    var saw_raw_bold = false;
    var saw_ansi_bold = false;
    for (rendered.rows) |line| {
        const plain = try codeshape.stripAnsi(allocator, line);
        defer allocator.free(plain);
        if (std.mem.indexOf(u8, plain, "Done:") != null) saw_done = true;
        if (std.mem.indexOf(u8, plain, "**Done:**") != null) saw_raw_bold = true;
        if (std.mem.indexOf(u8, line, pal.bold) != null) saw_ansi_bold = true;
    }
    try std.testing.expect(saw_done);
    try std.testing.expect(saw_ansi_bold);
    try std.testing.expect(!saw_raw_bold);
}

test "Work inspector pins the target and recorded boundary above a scrolling transcript" {
    const allocator = std.testing.allocator;
    const isolation = @import("../assistant/isolation.zig");
    const cases = [_]struct { boundary: isolation.Boundary.Spec, label: []const u8 }{
        .{ .boundary = .{ .kind = .worktree }, .label = "api · Worktree" },
        .{ .boundary = .{ .kind = .shared }, .label = "api · Shared" },
        .{ .boundary = .{ .kind = .readonly }, .label = "api · Read-only (advisory)" },
        .{ .boundary = .{ .kind = .container, .profile = "linux-build" }, .label = "api · Container / linux-build" },
        .{ .boundary = .{ .kind = .remote, .profile = "team-dev" }, .label = "api · Remote / team-dev" },
    };
    for (cases) |case| {
        var store = Store.initInMemory(allocator, std.testing.io);
        defer store.deinit();
        const job = try store.createJob(.{
            .goal = "Review the public API",
            .target = .{ .repo = "/repos/api", .subdir = "packages/server" },
            .boundary = case.boundary,
        });
        defer job.deinit(allocator);
        const claimed = (try store.claimNextQueued()).?;
        defer claimed.deinit(allocator);
        for (0..8) |_| _ = try store.heartbeat(job.id, "Inspecting public endpoints");
        const tr = (try store.snapshotTranscript(job.id)).?;
        defer tr.deinit(allocator);
        for ([_]usize{ 32, 120 }) |cols| {
            for ([_]bool{ false, true }) |color| {
                var tp = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, job.id), .return_anchor = .{ .from_work_list = true } };
                defer tp.deinit(allocator);
                const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 10, cols, color, .{}, .codeshape);
                defer overlay.deinit(allocator);
                try std.testing.expect(tp.scroll_top > 0);
                const provenance = try codeshape.stripAnsi(allocator, overlay.rows[2]);
                defer allocator.free(provenance);
                try std.testing.expectEqualStrings(case.label, provenance);
                if (color) try std.testing.expect(std.mem.startsWith(u8, overlay.rows[2], pal.muted));
                for (overlay.rows) |row| {
                    try std.testing.expect(codeshape.displayWidth(row) <= cols);
                    try std.testing.expect(std.mem.indexOf(u8, row, "Evidence · rev") == null);
                }
            }
        }
    }
}

test "Work inspector preserves the boundary when clipping a long Unicode repo name" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const job = try store.createJob(.{
        .goal = "Review the public API",
        .target = .{ .repo = "/repos/長長長長長長長長長長長長長長長長長長長長" },
        .boundary = .{ .kind = .readonly },
    });
    defer job.deinit(allocator);
    const tr = (try store.snapshotTranscript(job.id)).?;
    defer tr.deinit(allocator);
    var tp = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, job.id) };
    defer tp.deinit(allocator);
    const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 10, 28, false, .{}, .codeshape);
    defer overlay.deinit(allocator);
    try std.testing.expectEqualStrings("長長… · Read-only (advisory)", overlay.rows[2]);
    try std.testing.expect(codeshape.displayWidth(overlay.rows[2]) <= 28);
}

test "Work inspector summarizes result evidence and details exported references after release" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const job = try store.createJob(.{
        .goal = "Export API changes",
        .target = .{ .repo = "/repos/api" },
        .boundary = .{ .kind = .remote, .profile = "team-dev" },
    });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    const generation = try store.beginBoundaryPrepare(job.id, claimed.rev);
    try store.finishBoundaryPrepare(job.id, generation, .{
        .handle = .{ .remote = "worker-lease-1" },
        .capabilities = .{ .exec = true },
        .enforcement = .enforced,
    });
    _ = try store.applyStepOutcome(job.id, claimed.rev, .{ .finish_with_evidence = .{
        .generation = generation,
        .summary = "Export complete",
        .evidence = &.{
            .{ .git_commit = "1234567890abcdef1234567890abcdef12345678" },
            .{ .patch = .{ .baseCommit = "abcdef1234567890abcdef1234567890abcdef12", .digest = "sha256-a1b2" } },
            .{ .artifact = "build-log" },
        },
    } });
    try store.releaseBoundary(job.id, generation);
    const tr = (try store.snapshotTranscript(job.id)).?;
    defer tr.deinit(allocator);

    for ([_]usize{ 40, 120 }) |cols| {
        var tp = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, job.id) };
        defer tp.deinit(allocator);
        const transcript = try renderTranscriptPeekOverlay(allocator, tr, &tp, 22, cols, false, .{}, .codeshape);
        defer transcript.deinit(allocator);
        try std.testing.expectEqualStrings("Evidence · rev 0 · gen 1 · 3 refs", transcript.rows[3]);

        tp.evidence_view = true;
        tp.scroll_top = 0;
        tp.follow_bottom = false;
        const evidence = try renderTranscriptPeekOverlay(allocator, tr, &tp, 22, cols, false, .{}, .codeshape);
        defer evidence.deinit(allocator);
        try std.testing.expectEqualStrings("api · Remote / team-dev", evidence.rows[2]);
        try std.testing.expectEqualStrings("Recorded evidence · no landing inferred", evidence.rows[4]);
        try std.testing.expectEqualStrings("Result · rev 0 · gen 1", evidence.rows[5]);
        const expected_refs: []const []const u8 = if (cols == 40) &.{
            "Commit:",
            "1234567890abcdef1234567890abcdef12345678",
            "Patch: sha256-a1b2 · base",
            "abcdef1234567890abcdef1234567890abcdef12",
            "Artifact: build-log",
        } else &.{
            "Commit: 1234567890abcdef1234567890abcdef12345678",
            "Patch: sha256-a1b2 · base abcdef1234567890abcdef1234567890abcdef12",
            "Artifact: build-log",
        };
        try std.testing.expectEqual(2 + expected_refs.len, evidence.total_content_lines);
        for (expected_refs, evidence.rows[6 .. 6 + expected_refs.len]) |expected, actual| {
            try std.testing.expectEqualStrings(expected, actual);
        }
        for (evidence.rows) |row| try std.testing.expect(codeshape.displayWidth(row) <= cols);
    }
}

test "Work docks the selected decision below at 56 columns and beside it at 88 without clipping cells" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const job = try store.createJob(.{ .title = "決定 é — a deliberately long title to wrap", .goal = "Review", .repo_root = "/repos/api" });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(job.id, claimed.rev, .{ .question = "Keep v1 opt-in?" });
    var projection = try store.workProjection();
    defer projection.deinit();
    const roots = try buildProjectRoots(allocator, projection);
    defer allocator.free(roots);
    var state: WorkListState = .{};
    defer state.deinit(allocator);
    for ([_]usize{ 56, 87, 88, 104, 120 }) |cols| {
        for ([_]bool{ false, true }) |color| {
            const rendered = try renderWorkLenses(allocator, projection, &state, roots, 26, cols, color, false, .{}, .codeshape);
            defer rendered.deinit(allocator);
            for (rendered.rows) |row| try std.testing.expect(codeshape.displayWidth(row) <= cols);
            const row3_plain = try codeshape.stripAnsi(allocator, rendered.rows[3]);
            defer allocator.free(row3_plain);
            try std.testing.expect(std.mem.indexOf(u8, row3_plain, "#1") != null);
            var saw_question = false;
            var saw_answer_prop = false;
            for (rendered.rows) |row| {
                const plain = try codeshape.stripAnsi(allocator, row);
                defer allocator.free(plain);
                if (std.mem.indexOf(u8, plain, "Keep v1 opt-in?") != null) saw_question = true;
                if (std.mem.indexOf(u8, plain, "◆ Answer") != null) saw_answer_prop = true;
            }
            try std.testing.expect(saw_question);
            try std.testing.expect(saw_answer_prop);
        }
    }
}

test "Recent tab renders wide master-detail CodeShape preview and collapses inline on narrow viewports" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();
    store.now_ms_override = 10_000;

    const done_job = try store.createJob(.{
        .title = "Trim cold-start latency",
        .goal = "Profile startup imports",
        .repo_root = "/repos/simplex",
        .isolation = .worktree,
    });
    defer done_job.deinit(allocator);
    const done_claimed = (try store.claimNextQueued()).?;
    defer done_claimed.deinit(allocator);
    const done_gen = try store.beginBoundaryPrepare(done_claimed.id, done_claimed.rev);
    try store.setJobWorktree(done_claimed.id, done_gen, "/repos/simplex/.worktrees/dlg_1", "simplex/dlg_1");
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(done_claimed.id, done_claimed.rev, .{
        .finish = "**Summary:** The loader skips eager caches because replay needs deterministic startup timings.",
    }));

    const parent_job = try store.createJob(.{
        .title = "Parent release",
        .goal = "Coordinate release checks",
        .repo_root = "/repos/api",
    });
    defer parent_job.deinit(allocator);
    const parent_claimed = (try store.claimNextQueued()).?;
    defer parent_claimed.deinit(allocator);

    store.now_ms_override = 20_000;
    const canceled_job = try store.createJob(.{
        .title = "Old draft benchmark",
        .goal = "Run legacy benchmark",
        .repo_root = "/repos/simplex",
    });
    defer canceled_job.deinit(allocator);
    const canceled_claimed = (try store.claimNextQueued()).?;
    defer canceled_claimed.deinit(allocator);
    _ = try store.applyStepOutcome(canceled_claimed.id, canceled_claimed.rev, .{
        .failed = "Cancelled.",
    });

    store.now_ms_override = 30_000;
    const failed_job = try store.createJob(.{
        .title = "Migrate staging schema",
        .goal = "Apply migration 042",
        .repo_root = "/repos/api",
        .isolation = .readonly,
        .recipient_kind = .delegation,
        .recipient_job_id = parent_job.id,
    });
    defer failed_job.deinit(allocator);
    const failed_claimed = (try store.claimNextQueued()).?;
    defer failed_claimed.deinit(allocator);
    _ = try store.applyStepOutcome(failed_claimed.id, failed_claimed.rev, .{
        .failed = "Migration halted because the staging lock timed out after 30 seconds.",
    });

    store.now_ms_override = 100_000;
    var projection = try store.workProjection();
    defer projection.deinit();
    const roots = try buildProjectRoots(allocator, projection);
    defer allocator.free(roots);

    var wl = WorkListState{ .tab = .recent, .wall_ms = 100_000 };
    defer wl.deinit(allocator);

    const wide_first = try renderWorkLenses(allocator, projection, &wl, roots, 24, 112, true, false, .{}, .codeshape);
    defer wide_first.deinit(allocator);

    var saw_split_divider = false;
    var saw_failed_glyph = false;
    var saw_done_glyph = false;
    var saw_canceled_glyph = false;
    var saw_failed_preview_clause = false;
    for (wide_first.rows) |row| {
        try std.testing.expect(codeshape.displayWidth(row) <= 112);
        const plain = try codeshape.stripAnsi(allocator, row);
        defer allocator.free(plain);
        if (std.mem.indexOf(u8, plain, "│ ") != null) saw_split_divider = true;
        if (std.mem.indexOf(u8, plain, "×") != null) saw_failed_glyph = true;
        if (std.mem.indexOf(u8, plain, "✓") != null) saw_done_glyph = true;
        if (std.mem.indexOf(u8, plain, "⊘") != null) saw_canceled_glyph = true;
        if (std.mem.indexOf(u8, plain, "  because the staging lock") != null) saw_failed_preview_clause = true;
    }
    try std.testing.expect(saw_split_divider);
    try std.testing.expect(saw_failed_glyph);
    try std.testing.expect(saw_done_glyph);
    try std.testing.expect(saw_canceled_glyph);
    try std.testing.expect(saw_failed_preview_clause);

    try wl.mark().select(allocator, done_job.id);
    const wide_second = try renderWorkLenses(allocator, projection, &wl, roots, 24, 112, true, false, .{}, .codeshape);
    defer wide_second.deinit(allocator);

    var saw_summary_bold = false;
    var saw_raw_asterisks = false;
    var saw_indented_because = false;
    for (wide_second.rows) |row| {
        try std.testing.expect(codeshape.displayWidth(row) <= 112);
        const plain = try codeshape.stripAnsi(allocator, row);
        defer allocator.free(plain);
        if (std.mem.indexOf(u8, plain, "Summary:") != null and std.mem.indexOf(u8, row, pal.bold) != null) saw_summary_bold = true;
        if (std.mem.indexOf(u8, plain, "**Summary:**") != null) saw_raw_asterisks = true;
        if (std.mem.indexOf(u8, plain, "  because replay needs") != null) saw_indented_because = true;
    }
    try std.testing.expect(saw_summary_bold);
    try std.testing.expect(!saw_raw_asterisks);
    try std.testing.expect(saw_indented_because);

    const narrow = try renderWorkLenses(allocator, projection, &wl, roots, 24, 64, false, false, .{}, .codeshape);
    defer narrow.deinit(allocator);

    var saw_inline_preview = false;
    var saw_other_entry = false;
    var saw_wide_split = false;
    for (narrow.rows) |row| {
        try std.testing.expect(codeshape.displayWidth(row) <= 64);
        if (std.mem.indexOf(u8, row, "  because replay needs") != null) saw_inline_preview = true;
        if (std.mem.indexOf(u8, row, "Migrate staging schema") != null) saw_other_entry = true;
        if (std.mem.indexOf(u8, row, "│ ") != null) saw_wide_split = true;
    }
    try std.testing.expect(saw_inline_preview);
    try std.testing.expect(saw_other_entry);
    try std.testing.expect(!saw_wide_split);
}

test "Recent tab emits zero ANSI escape sequences when color is false" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();
    store.now_ms_override = 1000;

    {
        var empty_proj = try store.workProjection();
        defer empty_proj.deinit();
        var wl_empty = WorkListState{ .tab = .recent };
        defer wl_empty.deinit(allocator);
        const rendered = try renderWorkLenses(allocator, empty_proj, &wl_empty, &.{}, 18, 100, false, false, .{}, .codeshape);
        defer rendered.deinit(allocator);
        var saw_empty = false;
        for (rendered.rows) |row| {
            try std.testing.expect(std.mem.indexOfScalar(u8, row, 0x1b) == null);
            if (std.mem.indexOf(u8, row, "No recent outcomes") != null) saw_empty = true;
        }
        try std.testing.expect(saw_empty);
    }

    const job = try store.createJob(.{
        .title = "Verify monochrome output",
        .goal = "Check plain rendering",
        .repo_root = "/repos/simplex",
    });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{
        .finish = "**Verified:** plain mode keeps clause breaks because terminals without color still read cleanly.",
    });

    var projection = try store.workProjection();
    defer projection.deinit();
    const roots = try buildProjectRoots(allocator, projection);
    defer allocator.free(roots);

    for ([_]usize{ 58, 104 }) |cols| {
        var wl = WorkListState{ .tab = .recent, .wall_ms = 65_000 };
        defer wl.deinit(allocator);
        const rendered = try renderWorkLenses(allocator, projection, &wl, roots, 20, cols, false, false, .{}, .codeshape);
        defer rendered.deinit(allocator);
        for (rendered.rows) |row| {
            try std.testing.expect(std.mem.indexOfScalar(u8, row, 0x1b) == null);
            try std.testing.expect(codeshape.displayWidth(row) <= cols);
        }
    }
}

test "Transcript Peek CodeShapes prose outcomes and goals while preserving literal shell commands" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const goal_text =
        "Refactor the parser carefully because downstream callers rely on stable tokens.\n" ++
        "$ zig build test --filter parser && echo \"ok because literal\"";
    const outcome_text =
        "**Completed:** Updated the formatter because long clauses read better when indented.\n" ++
        "$ git diff --stat src/tui/delegation_ui.zig";

    const job = try store.createJob(.{
        .title = "CodeShape peek verification",
        .goal = goal_text,
        .next_action = "Review the diff because the formatting rules changed.",
    });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{ .finish = outcome_text });

    const tr = (try store.snapshotTranscript(job.id)).?;
    defer tr.deinit(allocator);

    for ([_]bool{ false, true }) |color| {
        var tp = TranscriptPeekState{
            .delegation_id = try allocator.dupe(u8, job.id),
            .scroll_top = 0,
            .follow_bottom = false,
            .initialized_scroll = true,
        };
        defer tp.deinit(allocator);

        const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 34, 84, color, .{}, .codeshape);
        defer overlay.deinit(allocator);

        var saw_goal_clause = false;
        var saw_outcome_clause = false;
        var saw_literal_zig_cmd = false;
        var saw_literal_git_cmd = false;
        var saw_raw_bold = false;

        for (overlay.rows) |row| {
            try std.testing.expect(codeshape.displayWidth(row) <= 84);
            if (!color) try std.testing.expect(std.mem.indexOfScalar(u8, row, 0x1b) == null);
            const plain = try codeshape.stripAnsi(allocator, row);
            defer allocator.free(plain);

            if (std.mem.indexOf(u8, plain, "│   because downstream callers") != null) saw_goal_clause = true;
            if (std.mem.indexOf(u8, plain, "│   because long clauses read") != null) saw_outcome_clause = true;
            if (std.mem.indexOf(u8, plain, "$ zig build test --filter parser && echo \"ok because literal\"") != null) saw_literal_zig_cmd = true;
            if (std.mem.indexOf(u8, plain, "$ git diff --stat src/tui/delegation_ui.zig") != null) saw_literal_git_cmd = true;
            if (std.mem.indexOf(u8, plain, "**Completed:**") != null) saw_raw_bold = true;
        }

        try std.testing.expect(saw_goal_clause);
        try std.testing.expect(saw_outcome_clause);
        try std.testing.expect(saw_literal_zig_cmd);
        try std.testing.expect(saw_literal_git_cmd);
        if (color) try std.testing.expect(!saw_raw_bold);
    }
}

test "formatWorkCueAt returns null when there is no active work or only recent jobs" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();

    var empty = try store.workProjection();
    defer empty.deinit();
    try std.testing.expectEqual(@as(?[]u8, null), try formatWorkCue(allocator, empty, 80, false));
    try std.testing.expectEqual(@as(?[]u8, null), try formatWorkCue(allocator, empty, 80, true));

    const job = try store.createJob(.{ .title = "Old job", .goal = "Finish quickly" });
    defer job.deinit(allocator);
    const cancelled = try store.cancelJob(job.id);
    defer allocator.free(cancelled);

    var recent_only = try store.workProjection();
    defer recent_only.deinit();
    try std.testing.expectEqual(@as(?[]u8, null), try formatWorkCue(allocator, recent_only, 80, false));
    try std.testing.expectEqual(@as(?[]u8, null), try formatWorkCue(allocator, recent_only, 0, false));
}

test "formatWorkCueAt shows single active job title and degrades gracefully to compact counts at tight widths" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();

    const job = try store.createJob(.{
        .title = "Fix \x1b[31mauth\x1b[0m\n字界👋🏽 flow",
        .goal = "Audit auth flow",
    });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);

    var projection = try store.workProjection();
    defer projection.deinit();

    const wide = (try formatWorkCue(allocator, projection, 60, false)).?;
    defer allocator.free(wide);
    try std.testing.expectEqualStrings(" Work · Fix auth 字界👋🏽 flow · running · Ctrl+T ›", wide);
    try std.testing.expect(std.mem.indexOfScalar(u8, wide, 0x1b) == null);

    const mid = (try formatWorkCue(allocator, projection, 32, false)).?;
    defer allocator.free(mid);
    try std.testing.expect(codeshape.displayWidth(mid) <= 32);
    try std.testing.expect(std.mem.startsWith(u8, mid, " Work · Fix auth "));
    try std.testing.expect(std.mem.endsWith(u8, mid, "… · running ›"));
    try std.testing.expect(std.mem.indexOf(u8, mid, "👋") == null or std.mem.indexOf(u8, mid, "👋🏽") != null);

    const compact = (try formatWorkCue(allocator, projection, 22, false)).?;
    defer allocator.free(compact);
    try std.testing.expectEqualStrings(" Work · 1 running ›", compact);

    const tiny = (try formatWorkCue(allocator, projection, 14, false)).?;
    defer allocator.free(tiny);
    try std.testing.expectEqualStrings(" Work · 1 ›", tiny);

    const micro = (try formatWorkCue(allocator, projection, 8, false)).?;
    defer allocator.free(micro);
    try std.testing.expect(codeshape.displayWidth(micro) <= 8);
    try std.testing.expect(std.mem.endsWith(u8, micro, "…"));

    const colored = (try formatWorkCue(allocator, projection, 60, true)).?;
    defer allocator.free(colored);
    try std.testing.expect(std.mem.indexOf(u8, colored, pal.entity) != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, pal.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, pal.muted) != null);
    try std.testing.expect(codeshape.displayWidth(colored) <= 60);
    const stripped = try codeshape.stripAnsi(allocator, colored);
    defer allocator.free(stripped);
    try std.testing.expectEqualStrings(wide, stripped);
}

test "formatWorkCueAt surfaces counts across need_you, running, waiting, queued, and armed workflows with distinct styling" {
    const allocator = std.testing.allocator;
    var store = Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    store.now_ms_override = 10_000;

    const parent = try store.createJob(.{ .title = "Fanout", .goal = "Split work" });
    defer parent.deinit(allocator);
    const parent_claim = (try store.claimNextQueued()).?;
    defer parent_claim.deinit(allocator);
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(parent.id, parent_claim.rev, .{
        .split = &.{
            .{ .title = "Sub A", .goal = "Part A" },
            .{ .title = "Sub B", .goal = "Part B" },
        },
    }));

    const sub_a = (try store.claimNextQueued()).?;
    defer sub_a.deinit(allocator);
    const sub_b = (try store.claimNextQueued()).?;
    defer sub_b.deinit(allocator);
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(sub_b.id, sub_b.rev, .{
        .question = "Approve rollout window?",
    }));

    const queued_job = try store.createJob(.{ .title = "Follow up", .goal = "Queued check" });
    defer queued_job.deinit(allocator);

    const timer = try store.createJob(.{
        .title = "Nightly check",
        .goal = "Run timer",
        .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 40_000 } } },
    });
    defer timer.deinit(allocator);

    var projection = try store.workProjection();
    defer projection.deinit();

    const full = (try formatWorkCueAt(allocator, projection, 96, false, 10_000)).?;
    defer allocator.free(full);
    try std.testing.expectEqualStrings(
        " Work · 1 need you · 1 running · 1 waiting · 1 queued · 1 armed · ◷ #5 In 30s · Ctrl+T ›",
        full,
    );
    try std.testing.expect(codeshape.displayWidth(full) <= 96);

    const narrow = (try formatWorkCueAt(allocator, projection, 42, false, 10_000)).?;
    defer allocator.free(narrow);
    try std.testing.expectEqualStrings(" Work · 1 need you · +4 · Ctrl+T ›", narrow);
    try std.testing.expect(codeshape.displayWidth(narrow) <= 42);

    const tiny = (try formatWorkCueAt(allocator, projection, 14, false, 10_000)).?;
    defer allocator.free(tiny);
    try std.testing.expectEqualStrings(" Work · 5 ›", tiny);
    try std.testing.expect(codeshape.displayWidth(tiny) <= 14);

    const colored = (try formatWorkCueAt(allocator, projection, 96, true, 10_000)).?;
    defer allocator.free(colored);
    try std.testing.expect(std.mem.indexOf(u8, colored, pal.number ++ pal.bold ++ "1 need you") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, pal.entity ++ "1 running") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, pal.muted ++ "1 waiting") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, pal.muted ++ "1 queued") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, pal.muted ++ "1 armed") != null);
    try std.testing.expect(codeshape.displayWidth(colored) <= 96);
    const stripped = try codeshape.stripAnsi(allocator, colored);
    defer allocator.free(stripped);
    try std.testing.expectEqualStrings(full, stripped);
}

test "Work list and inspector render numbered quick-pick choices with WorkGuard hits and footer hints" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const ref = try store.createJob(.{ .title = "Deploy choice", .goal = "Choose target" });
    defer ref.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{
        .question_with_choices = .{
            .text = "Deploy target?",
            .choices = &.{ "Staging", "Production", "Cancel" },
        },
    });

    var proj = try store.workProjection();
    defer proj.deinit();
    const entry = proj.find(ref.id).?;

    var wl = WorkListState{};
    defer wl.deinit(allocator);
    const list_overlay = try renderWorkLenses(allocator, proj, &wl, &.{}, 18, 100, false, false, .{}, .codeshape);
    defer list_overlay.deinit(allocator);

    const list_joined = try std.mem.join(allocator, "\n", list_overlay.rows);
    defer allocator.free(list_joined);
    try std.testing.expect(std.mem.indexOf(u8, list_joined, "1. Staging") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_joined, "2. Production") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_joined, "3. Cancel") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_joined, "1-3 Pick") != null);

    var list_pick_hits: usize = 0;
    for (list_overlay.hits) |hit| {
        if (hit.action == .pick_choice) {
            try std.testing.expectEqual(entry.guard, hit.action.pick_choice.guard);
            list_pick_hits += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), list_pick_hits);

    const tr = (try store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);
    var tp = TranscriptPeekState{
        .delegation_id = try allocator.dupe(u8, ref.id),
        .work_entry = entry,
    };
    defer tp.deinit(allocator);
    const peek_overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 20, 80, false, .{}, .codeshape);
    defer peek_overlay.deinit(allocator);

    const peek_joined = try std.mem.join(allocator, "\n", peek_overlay.rows);
    defer allocator.free(peek_joined);
    try std.testing.expect(std.mem.indexOf(u8, peek_joined, "1. Staging") != null);
    try std.testing.expect(std.mem.indexOf(u8, peek_joined, "2. Production") != null);
    try std.testing.expect(std.mem.indexOf(u8, peek_joined, "3. Cancel") != null);
    try std.testing.expect(std.mem.indexOf(u8, peek_joined, "1-3 Pick") != null);

    var peek_pick_hits: usize = 0;
    for (peek_overlay.hits) |hit| {
        if (hit.action == .pick_choice) {
            try std.testing.expectEqual(entry.guard, hit.action.pick_choice.guard);
            peek_pick_hits += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), peek_pick_hits);

    tp.work_read_only = true;
    const ro_overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 20, 80, false, .{}, .codeshape);
    defer ro_overlay.deinit(allocator);
    for (ro_overlay.hits) |hit| {
        try std.testing.expect(hit.action != .pick_choice);
    }
}

test "Work overlay uses theme-safe contrast, full-width clickable tabs, and unified 88x14 split" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const active = try store.createJob(.{ .title = "Active job", .goal = "Do active work" });
    defer active.deinit(allocator);
    const recent = try store.createJob(.{ .title = "Finished job", .goal = "Do recent work" });
    defer recent.deinit(allocator);
    const claimed_active = (try store.claimNextQueued()).?;
    defer claimed_active.deinit(allocator);
    const claimed_recent = (try store.claimNextQueued()).?;
    defer claimed_recent.deinit(allocator);
    _ = try store.applyStepOutcome(claimed_recent.id, claimed_recent.rev, .{ .finish = "Done cleanly." });

    var proj = try store.workProjection();
    defer proj.deinit();

    for ([_]WorkTab{ .now, .recent }) |tab| {
        var wl = WorkListState{ .tab = tab };
        defer wl.deinit(allocator);
        const rendered = try renderWorkLenses(allocator, proj, &wl, &.{}, 14, 88, true, false, .{}, .codeshape);
        defer rendered.deinit(allocator);

        for (rendered.rows) |row| {
            try std.testing.expect(std.mem.indexOf(u8, row, "\x1b[48;2;") == null);
            try std.testing.expect(std.mem.indexOf(u8, row, "\x1b[7m") == null);
            try std.testing.expectEqual(@as(usize, 88), codeshape.displayWidth(row));
        }
        try std.testing.expectEqual(@as(usize, 88), codeshape.displayWidth(rendered.rows[0]));
        const plain_hdr = try codeshape.stripAnsi(allocator, rendered.rows[0]);
        defer allocator.free(plain_hdr);
        try std.testing.expect(std.mem.indexOf(u8, plain_hdr, "Active (1)") != null);
        try std.testing.expect(std.mem.indexOf(u8, plain_hdr, "Recent (1)") != null);

        var saw_active_hit = false;
        var saw_recent_hit = false;
        var saw_focus_preview_hit = false;
        for (rendered.hits) |hit| {
            switch (hit.action) {
                .select_tab => |t| {
                    if (t == .now) saw_active_hit = true;
                    if (t == .recent) saw_recent_hit = true;
                },
                .focus_preview => saw_focus_preview_hit = true,
                else => {},
            }
        }
        try std.testing.expect(saw_active_hit);
        try std.testing.expect(saw_recent_hit);
        try std.testing.expect(saw_focus_preview_hit);

        const plain_body = try codeshape.stripAnsi(allocator, rendered.rows[2]);
        defer allocator.free(plain_body);
        try std.testing.expect(std.mem.indexOf(u8, plain_body, "│ ") != null);
    }
}

test "Active Decisions stay un-dimmed and expose clickable choice hits in narrow bottom dock" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const ref = try store.createJob(.{ .title = "Token store choice", .goal = "Choose token store" });
    defer ref.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{
        .question_with_choices = .{
            .text = "Which token store should local dev sessions use?",
            .choices = &.{ "OS Keychain", "Encrypted SQLite", "In-memory" },
        },
    });

    var proj = try store.workProjection();
    defer proj.deinit();
    var wl = WorkListState{ .tab = .now };
    defer wl.deinit(allocator);

    const narrow = try renderWorkLenses(allocator, proj, &wl, &.{}, 20, 64, true, false, .{}, .codeshape);
    defer narrow.deinit(allocator);

    var pick_hits: usize = 0;
    for (narrow.hits) |hit| {
        if (hit.action == .pick_choice) pick_hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), pick_hits);

    var saw_choice_styled = false;
    for (narrow.rows) |row| {
        const plain = try codeshape.stripAnsi(allocator, row);
        defer allocator.free(plain);
        if (std.mem.indexOf(u8, plain, "1. OS Keychain") != null) {
            try std.testing.expect(std.mem.indexOf(u8, row, pal.muted) == null);
            try std.testing.expect(std.mem.indexOf(u8, row, pal.number) != null);
            saw_choice_styled = true;
        }
    }
    try std.testing.expect(saw_choice_styled);
}

test "TranscriptPeek opens finished tasks at top, running tasks at bottom, and wake footer preserves v/y/Esc and status banner" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    var long_body: std.ArrayList(u8) = .empty;
    defer long_body.deinit(allocator);
    for (1..35) |line_no| {
        try long_body.print(allocator, "Line {d}: detailed diagnostic output entry\n", .{line_no});
    }

    const done_ref = try store.createJob(.{ .title = "Long finished task", .goal = "Produce output" });
    defer done_ref.deinit(allocator);
    const done_claimed = (try store.claimNextQueued()).?;
    defer done_claimed.deinit(allocator);
    _ = try store.applyStepOutcome(done_claimed.id, done_claimed.rev, .{ .finish = long_body.items });
    const done_tr = (try store.snapshotTranscript(done_ref.id)).?;
    defer done_tr.deinit(allocator);

    var done_tp = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, done_ref.id) };
    defer done_tp.deinit(allocator);
    const done_overlay = try renderTranscriptPeekOverlay(allocator, done_tr, &done_tp, 14, 80, false, .{}, .codeshape);
    defer done_overlay.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), done_tp.scroll_top);
    try std.testing.expect(!done_tp.follow_bottom);
    try std.testing.expect(std.mem.indexOf(u8, done_overlay.rows[0], "Lines 1-") != null);

    const run_ref = try store.createJob(.{ .title = "Long running task", .goal = "Keep streaming" });
    defer run_ref.deinit(allocator);
    const run_claimed = (try store.claimNextQueued()).?;
    defer run_claimed.deinit(allocator);
    for (1..25) |step| {
        const msg = try std.fmt.allocPrint(allocator, "Progress step {d}", .{step});
        defer allocator.free(msg);
        _ = try store.appendEvent(run_ref.id, .progress, msg);
    }
    const run_tr = (try store.snapshotTranscript(run_ref.id)).?;
    defer run_tr.deinit(allocator);
    var run_tp = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, run_ref.id) };
    defer run_tp.deinit(allocator);
    const run_overlay = try renderTranscriptPeekOverlay(allocator, run_tr, &run_tp, 14, 80, false, .{}, .codeshape);
    defer run_overlay.deinit(allocator);
    try std.testing.expect(run_tp.follow_bottom);
    try std.testing.expect(run_tp.scroll_top > 0);
    try std.testing.expect(std.mem.indexOf(u8, run_overlay.rows[0], "[FOLLOW]") != null);

    const wake_ref = try store.createJob(.{
        .title = "Check staging alerts",
        .goal = "Check staging alerts",
        .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 50_000 } } },
    });
    defer wake_ref.deinit(allocator);
    var proj = try store.workProjection();
    defer proj.deinit();
    const wake_entry = proj.find(wake_ref.id).?;
    const wake_tr = (try store.snapshotTranscript(wake_ref.id)).?;
    defer wake_tr.deinit(allocator);

    var wake_tp = TranscriptPeekState{
        .delegation_id = try allocator.dupe(u8, wake_ref.id),
        .work_entry = wake_entry,
    };
    defer wake_tp.deinit(allocator);
    try wake_tp.setStatusBanner(allocator, "Not run: lineage limit reached.");
    for ([_]usize{ 52, 40 }) |cols| {
        const wake_overlay = try renderTranscriptPeekOverlay(allocator, wake_tr, &wake_tp, 14, cols, false, .{}, .codeshape);
        defer wake_overlay.deinit(allocator);

        var saw_banner = false;
        var saw_v = false;
        var saw_y = false;
        var saw_esc = false;
        for (wake_overlay.rows) |row| {
            try std.testing.expect(codeshape.displayWidth(row) <= cols);
            const is_banner_row = std.mem.indexOf(u8, row, "Not run: lineage limit reached.") != null;
            if (is_banner_row) saw_banner = true;
            if (!is_banner_row and std.mem.indexOf(u8, row, "v · y · Esc") != null) {
                saw_v = true;
                saw_y = true;
                saw_esc = true;
            }
        }
        try std.testing.expect(saw_banner);
        try std.testing.expect(saw_v);
        try std.testing.expect(saw_y);
        try std.testing.expect(saw_esc);

        const expected_actions = side_rail.Actions.init(wake_entry, wake_entry.workflow.handoff_packet != null);
        for (expected_actions.slice()) |expected_action| {
            var found_hit = false;
            var hit_row: usize = 0;
            for (wake_overlay.hits) |hit| {
                if (hit.action == .wake_action and hit.action.wake_action.action == expected_action) {
                    found_hit = true;
                    hit_row = hit.row;
                    try std.testing.expect(hit.start_col < hit.end_col);
                    try std.testing.expect(hit.end_col <= cols);
                    try std.testing.expect(std.mem.indexOf(u8, wake_overlay.rows[hit.row], "Not run: lineage limit reached.") == null);
                    break;
                }
            }
            try std.testing.expect(found_hit);
            const full_label = expected_action.inspectorLabel();
            const compact_label = expected_action.compactInspectorLabel();
            try std.testing.expect(std.mem.indexOf(u8, wake_overlay.rows[hit_row], full_label) != null or
                std.mem.indexOf(u8, wake_overlay.rows[hit_row], compact_label) != null);
        }
    }
}

test "delegation link hit region aligns with rendered cells after a ZWJ emoji" {
    const allocator = std.testing.allocator;
    const emoji = "\u{1F469}\u{200D}\u{1F4BB}";
    const label = "Check build";
    const row_with_markers = emoji ++ link_start_bytes ++ label ++ link_end_bytes ++ "!";

    const occurrences = [_]RefOccurrence{.{
        .occurrence_index = 0,
        .delegation_id = @constCast("dlg_42"),
    }};
    var active_occ: ?usize = null;
    var next_occ: usize = 0;
    var active_unavail = false;
    var links: std.ArrayList(RenderedLinkSpan) = .empty;
    defer {
        for (links.items) |span| span.deinit(allocator);
        links.deinit(allocator);
    }

    const finalized = try finalizeLinkRow(
        allocator,
        row_with_markers,
        row_with_markers,
        0,
        3,
        &occurrences,
        &active_occ,
        &next_occ,
        &active_unavail,
        null,
        false,
        &links,
    );
    defer allocator.free(finalized.text);
    defer allocator.free(finalized.plain);

    try std.testing.expectEqualStrings(emoji ++ label ++ "!", finalized.plain);
    try std.testing.expectEqual(@as(usize, 1), links.items.len);
    const span = links.items[0];
    const first_cell: usize = 2;
    const last_cell: usize = first_cell + label.len - 1;
    try std.testing.expectEqual(first_cell, span.start_col);
    try std.testing.expectEqual(last_cell + 1, span.end_col);
    try std.testing.expect(!span.contains(3, first_cell - 1));
    try std.testing.expect(span.contains(3, first_cell));
    try std.testing.expect(span.contains(3, last_cell));
    try std.testing.expect(!span.contains(3, last_cell + 1));
}

test "inputLine windows and aligns cursor on whole ZWJ emoji graphemes" {
    const allocator = std.testing.allocator;
    const emoji = "\u{1F469}\u{200D}\u{1F4BB}";
    const draft = emoji ++ "abcde";

    const scrolled = try inputLine(allocator, "A: ", draft, draft.len, 9);
    defer allocator.free(scrolled.text);
    try std.testing.expectEqualStrings("A: abcde", scrolled.text);
    try std.testing.expectEqual(@as(usize, 3 + 5 + 1), scrolled.cursor_col);

    const clipped = try inputLine(allocator, "A: ", draft, emoji.len, 9);
    defer allocator.free(clipped.text);
    try std.testing.expectEqualStrings("A: " ++ emoji ++ "abc", clipped.text);
    try std.testing.expectEqual(@as(usize, 3 + 2 + 1), clipped.cursor_col);
}

test "Work v2 exact-cell-grid across 120x34, 90x24, 64x22, and 40x12 with stationary divider and zero inverse slabs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();
    store.now_ms_override = 100_000;

    const j1 = try store.createJob(.{
        .title = "Migrate staging database schema with zero downtime rollout",
        .goal = "Migrate schema",
        .repo_root = "/Users/dev/.simplex/assistant",
        .boundary = .{ .kind = .remote, .profile = "columba" },
    });
    defer j1.deinit(allocator);
    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);
    _ = try store.applyStepOutcome(c1.id, c1.rev, .{
        .question_with_choices = .{
            .text = "Should we pause background workers before running the migration because lock contention may spike?",
            .choices = &.{
                "Pause workers and run migration in 5k batches because replication lag stays below 250ms.",
                "Run online without pausing.",
            },
        },
    });

    const j2 = try store.createJob(.{
        .title = "Compile Linux release binary",
        .goal = "Build release",
        .repo_root = "/repos/simple-agent",
        .boundary = .{ .kind = .container, .profile = "dev" },
    });
    defer j2.deinit(allocator);
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);

    const j3 = try store.createJob(.{
        .title = "Nightly verification sweep",
        .goal = "Verify caches",
        .repo_root = "/repos/homelab",
        .boundary = .{ .kind = .worktree },
        .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 100_000 + 12 * 60 * 1000 } } },
    });
    defer j3.deinit(allocator);

    const deps = [_][]const u8{j2.id};
    const j4 = try store.createJob(.{
        .title = "Publish artifact checksums",
        .goal = "Publish checksums",
        .repo_root = "/repos/simple-agent",
        .workflow = .{ .wake = .{ .trigger = .{ .barrier = .{ .after = &deps } } } },
    });
    defer j4.deinit(allocator);

    store.now_ms_override = 100_000;
    var proj = try store.workProjection();
    defer proj.deinit();
    const roots = try buildProjectRoots(allocator, proj);
    defer allocator.free(roots);

    const split_cases = [_]struct { cols: usize, rows: usize, div_col: usize }{
        .{ .cols = 120, .rows = 34, .div_col = 45 },
        .{ .cols = 90, .rows = 24, .div_col = 34 },
    };
    for (split_cases) |sc| {
        for ([_]bool{ true, false }) |color| {
            var wl = WorkListState{ .tab = .now, .wall_ms = 100_000 };
            defer wl.deinit(allocator);
            const ro = try renderWorkLenses(allocator, proj, &wl, roots, sc.rows, sc.cols, color, false, .{}, .codeshape);
            defer ro.deinit(allocator);

            try std.testing.expectEqual(sc.rows, ro.rows.len);
            try std.testing.expect(ro.allow_quick_pick);

            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(allocator);

            for (ro.rows, 0..) |row, r_idx| {
                try std.testing.expectEqual(sc.cols, codeshape.displayWidth(row));
                if (color) {
                    try std.testing.expect(std.mem.indexOf(u8, row, "\x1b[7m") == null);
                    try std.testing.expect(std.mem.indexOf(u8, row, "\x1b[48;2;") == null);
                } else {
                    try std.testing.expect(std.mem.indexOfScalar(u8, row, 0x1b) == null);
                }
                const plain = try codeshape.stripAnsi(allocator, row);
                defer allocator.free(plain);
                try joined.appendSlice(allocator, plain);
                try joined.append(allocator, '\n');

                if (r_idx >= 2 and r_idx < sc.rows - 1) {
                    const div_byte_off = codeshape.nextColumnEnd(plain, sc.div_col);
                    try std.testing.expect(std.mem.startsWith(u8, plain[div_byte_off..], "│ "));
                }
            }

            try std.testing.expect(std.mem.indexOf(u8, joined.items, "remote:columba") != null);
            try std.testing.expect(std.mem.indexOf(u8, joined.items, "assistant") != null);
            try std.testing.expect(std.mem.indexOf(u8, joined.items, "r:columba") != null);
            try std.testing.expect(std.mem.indexOf(u8, joined.items, "c:dev") != null);
            try std.testing.expect(std.mem.indexOf(u8, joined.items, "wt") != null);
            try std.testing.expect(std.mem.indexOf(u8, joined.items, "in 12m") != null);
            try std.testing.expect(std.mem.indexOf(u8, joined.items, "after 0/1") != null);
            try std.testing.expect(std.mem.indexOf(u8, joined.items, "[List]") != null);
            try std.testing.expect(std.mem.indexOf(u8, joined.items, "[ ] Tab") != null);
            try std.testing.expect(std.mem.indexOf(u8, joined.items, "[/] Tab") == null);
            try std.testing.expect(!containsAsciiIgnoreCase(joined.items, "barrier"));
            if (!color) {
                try std.testing.expect(std.mem.indexOf(u8, joined.items, "› ◆ #1") != null);
            } else {
                try std.testing.expect(std.mem.indexOf(u8, joined.items, "▎ ◆ #1") != null);
            }
        }
    }

    {
        var wl = WorkListState{ .tab = .now, .wall_ms = 100_000 };
        defer wl.deinit(allocator);
        const ro = try renderWorkLenses(allocator, proj, &wl, roots, 22, 64, true, false, .{}, .codeshape);
        defer ro.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 22), ro.rows.len);
        try std.testing.expectEqual(@as(usize, 9), ro.preview_viewport_lines);
        try std.testing.expect(ro.allow_quick_pick);
        for (ro.rows) |row| {
            try std.testing.expectEqual(@as(usize, 64), codeshape.displayWidth(row));
            try std.testing.expect(std.mem.indexOf(u8, row, "\x1b[7m") == null);
        }
        const sep_plain = try codeshape.stripAnsi(allocator, ro.rows[11]);
        defer allocator.free(sep_plain);
        try std.testing.expect(std.mem.indexOf(u8, sep_plain, "#1 Detail") != null);
    }

    {
        var wl = WorkListState{ .tab = .now, .wall_ms = 100_000 };
        defer wl.deinit(allocator);
        const ro = try renderWorkLenses(allocator, proj, &wl, roots, 12, 40, true, false, .{}, .codeshape);
        defer ro.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 12), ro.rows.len);
        try std.testing.expectEqual(@as(usize, 0), ro.preview_viewport_lines);
        try std.testing.expect(!ro.allow_quick_pick);
        for (ro.rows) |row| {
            try std.testing.expectEqual(@as(usize, 40), codeshape.displayWidth(row));
        }
        for (ro.hits) |hit| {
            try std.testing.expect(hit.action != .pick_choice);
        }
        const ftr_plain = try codeshape.stripAnsi(allocator, ro.rows[11]);
        defer allocator.free(ftr_plain);
        try std.testing.expect(std.mem.indexOf(u8, ftr_plain, "Enter Open") != null);
        try std.testing.expect(std.mem.indexOf(u8, ftr_plain, "Pick") == null);
    }
}

test "Work v2 and TranscriptPeek honor CodeShape layout_mode on vs plain off across choices, evidence, and narrative events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const ref = try store.createJob(.{
        .title = "Schema rollout choice",
        .goal = "Coordinate rollout",
        .repo_root = "/repos/simple-agent",
    });
    defer ref.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.appendEvent(ref.id, .progress, "Checked standby replicas carefully because replication lag spikes under heavy DDL load.");
    _ = try store.appendEvent(ref.id, .evidence, "Migration preflight passed cleanly because all indexes fit in memory.\n$ zig build test\n@@ -10,2 +10,2 @@\n-old_call()\n+new_call()");
    _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{
        .question_with_choices = .{
            .text = "Should we throttle batch writes during rollout because staging replicas fall behind on large tables?",
            .choices = &.{
                "Batch writes at five thousand rows because replica lag stays bounded under 250ms.",
                "Run unthrottled.",
            },
        },
    });

    var proj = try store.workProjection();
    defer proj.deinit();
    const entry = proj.find(ref.id).?;

    var wl_cs = WorkListState{ .tab = .now };
    defer wl_cs.deinit(allocator);
    const work_cs = try renderWorkLenses(allocator, proj, &wl_cs, &.{}, 32, 110, false, false, .{}, .codeshape);
    defer work_cs.deinit(allocator);

    var wl_pl = WorkListState{ .tab = .now };
    defer wl_pl.deinit(allocator);
    const work_pl = try renderWorkLenses(allocator, proj, &wl_pl, &.{}, 32, 110, false, false, .{}, .plain);
    defer work_pl.deinit(allocator);

    const cs_joined = try std.mem.join(allocator, "\n", work_cs.rows);
    defer allocator.free(cs_joined);
    const pl_joined = try std.mem.join(allocator, "\n", work_pl.rows);
    defer allocator.free(pl_joined);

    try std.testing.expect(std.mem.indexOf(u8, cs_joined, "  because staging replicas") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_joined, "     because replica lag") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_joined, "  because all indexes") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_joined, "$ zig build test") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_joined, "+new_call()") != null);
    try std.testing.expect(!std.mem.eql(u8, cs_joined, pl_joined));
    try std.testing.expect(std.mem.indexOf(u8, pl_joined, "  because staging replicas") == null);

    var choice0_hits: usize = 0;
    for (work_cs.hits) |hit| {
        if (hit.action == .pick_choice and hit.action.pick_choice.index == 0) {
            try std.testing.expectEqual(entry.guard, hit.action.pick_choice.guard);
            choice0_hits += 1;
        }
    }
    try std.testing.expect(choice0_hits >= 2);

    const tr = (try store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);

    var tp_cs = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, ref.id), .work_entry = entry };
    defer tp_cs.deinit(allocator);
    const peek_cs = try renderTranscriptPeekOverlay(allocator, tr, &tp_cs, 34, 72, false, .{}, .codeshape);
    defer peek_cs.deinit(allocator);

    var tp_pl = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, ref.id), .work_entry = entry };
    defer tp_pl.deinit(allocator);
    const peek_pl = try renderTranscriptPeekOverlay(allocator, tr, &tp_pl, 34, 72, false, .{}, .plain);
    defer peek_pl.deinit(allocator);

    const peek_cs_text = try std.mem.join(allocator, "\n", peek_cs.rows);
    defer allocator.free(peek_cs_text);
    const peek_pl_text = try std.mem.join(allocator, "\n", peek_pl.rows);
    defer allocator.free(peek_pl_text);

    try std.testing.expect(std.mem.indexOf(u8, peek_cs_text, "    because replication lag") != null);
    try std.testing.expect(std.mem.indexOf(u8, peek_pl_text, "    because replication lag") == null);

    var peek_choice0_hits: usize = 0;
    for (peek_cs.hits) |hit| {
        if (hit.action == .pick_choice and hit.action.pick_choice.index == 0) {
            try std.testing.expectEqual(entry.guard, hit.action.pick_choice.guard);
            peek_choice0_hits += 1;
        }
    }
    try std.testing.expect(peek_choice0_hits >= 2);
}

test "Work v2 filter intersection (@space, area:, remote:, container:), zero-match safety, and pinned outside-scope Needs You cue" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const j1 = try store.createJob(.{
        .title = "Migrate homelab backups",
        .goal = "Backups",
        .repo_root = "/repos/homelab",
        .boundary = .{ .kind = .remote, .profile = "columba" },
    });
    defer j1.deinit(allocator);
    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);
    _ = try store.applyStepOutcome(c1.id, c1.rev, .{
        .question_with_choices = .{ .text = "Confirm backup retention?", .choices = &.{ "30d", "90d" } },
    });

    const j2 = try store.createJob(.{
        .title = "Build dev container image",
        .goal = "Container",
        .repo_root = "/Users/dev/.simplex/assistant",
        .boundary = .{ .kind = .container, .profile = "dev" },
    });
    defer j2.deinit(allocator);
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);

    const j3 = try store.createJob(.{
        .title = "Finished audit",
        .goal = "Audit",
        .repo_root = "/repos/simple-agent",
    });
    defer j3.deinit(allocator);
    const c3 = (try store.claimNextQueued()).?;
    defer c3.deinit(allocator);
    _ = try store.applyStepOutcome(c3.id, c3.rev, .{ .finish = "Audit passed." });

    var proj = try store.workProjection();
    defer proj.deinit();
    const roots = try buildProjectRoots(allocator, proj);
    defer allocator.free(roots);

    const m1 = try buildFilteredWorkChoices(allocator, proj, .now, roots, .{}, null, "@homelab remote:columba");
    defer allocator.free(m1);
    try std.testing.expectEqual(@as(usize, 1), m1.len);
    try std.testing.expectEqualStrings(j1.id, m1[0].id);

    const m2 = try buildFilteredWorkChoices(allocator, proj, .now, roots, .{}, null, "area:assistant container:dev");
    defer allocator.free(m2);
    try std.testing.expectEqual(@as(usize, 1), m2.len);
    try std.testing.expectEqualStrings(j2.id, m2[0].id);

    var wl_scoped = WorkListState{ .tab = .now };
    defer wl_scoped.deinit(allocator);
    try wl_scoped.setPlaceScope(allocator, "assistant");
    const scoped_ro = try renderWorkLenses(allocator, proj, &wl_scoped, roots, 20, 100, false, false, .{}, .codeshape);
    defer scoped_ro.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, scoped_ro.rows[2], "◆ 1 need you outside scope") != null);

    var wl_zero = WorkListState{ .tab = .now, .filter_active = true };
    defer wl_zero.deinit(allocator);
    try wl_zero.filter_buf.appendSlice(allocator, "auth");
    wl_zero.filter_cursor = 4;
    const zero_ro = try renderWorkLenses(allocator, proj, &wl_zero, roots, 20, 100, false, false, .{}, .codeshape);
    defer zero_ro.deinit(allocator);
    const zero_text = try std.mem.join(allocator, "\n", zero_ro.rows);
    defer allocator.free(zero_text);
    try std.testing.expect(std.mem.indexOf(u8, zero_ro.rows[2], "◆ 1 need you outside filter") != null);
    try std.testing.expect(std.mem.indexOf(u8, zero_text, "0 of 2 match \"auth\" · Esc clear") != null);
    try std.testing.expect(std.mem.indexOf(u8, zero_text, "No matching entry selected") != null);
    try std.testing.expect(std.mem.indexOf(u8, zero_text, "Confirm backup retention?") == null);
    try std.testing.expect(!zero_ro.allow_quick_pick);
    for (zero_ro.hits) |hit| {
        try std.testing.expect(hit.action != .pick_choice);
        try std.testing.expect(hit.action != .select_work_index);
    }

    var wl_recent = WorkListState{ .tab = .recent };
    defer wl_recent.deinit(allocator);
    const recent_ro = try renderWorkLenses(allocator, proj, &wl_recent, roots, 20, 100, false, false, .{}, .codeshape);
    defer recent_ro.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, recent_ro.rows[2], "◆ 1 need you outside Recent") != null);
}

test "Transcript Peek keeps indented diff lines and repo-relative paths literal under CodeShape" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(isLiteralTranscriptLine("+    return result;"));
    try std.testing.expect(isLiteralTranscriptLine("-    return old;"));
    try std.testing.expect(isLiteralTranscriptLine("+\treturn result;"));
    try std.testing.expect(isLiteralTranscriptLine("+  const x = 1;"));
    try std.testing.expect(isLiteralTranscriptLine("src/tui/app.zig"));
    try std.testing.expect(isLiteralTranscriptLine("src/tui/app.zig:5687-5690"));
    try std.testing.expect(isLiteralTranscriptLine("docs/README.md"));
    try std.testing.expect(isLiteralTranscriptLine(".github/workflows/ci.yml"));
    try std.testing.expect(isLiteralTranscriptLine("src/tui/"));

    try std.testing.expect(!isLiteralTranscriptLine("- Keep bullet lists as prose"));
    try std.testing.expect(!isLiteralTranscriptLine("+ Keep plus bullets as prose"));
    try std.testing.expect(!isLiteralTranscriptLine("---"));
    try std.testing.expect(!isLiteralTranscriptLine("yes/no"));
    try std.testing.expect(!isLiteralTranscriptLine("and/or"));
    try std.testing.expect(!isLiteralTranscriptLine("UI/UX"));
    try std.testing.expect(!isLiteralTranscriptLine("2026/12/08"));
    try std.testing.expect(!isLiteralTranscriptLine("3/5"));
    try std.testing.expect(!isLiteralTranscriptLine("Check src/tui/app.zig for details."));

    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const outcome_text =
        "Updated the stale-guard handler because obsolete actions should clear immediately.\n" ++
        "src/tui/app.zig\n" ++
        "+    return result;\n" ++
        "-    return old;";

    const job = try store.createJob(.{
        .title = "Literal diff and path check",
        .goal = "Verify literal lines stay verbatim.",
    });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{ .finish = outcome_text });

    const tr = (try store.snapshotTranscript(job.id)).?;
    defer tr.deinit(allocator);

    for ([_]bool{ false, true }) |color| {
        var tp = TranscriptPeekState{
            .delegation_id = try allocator.dupe(u8, job.id),
            .scroll_top = 0,
            .follow_bottom = false,
            .initialized_scroll = true,
        };
        defer tp.deinit(allocator);

        const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 34, 88, color, .{}, .codeshape);
        defer overlay.deinit(allocator);

        var saw_prose_clause = false;
        var saw_repo_path = false;
        var saw_diff_add = false;
        var saw_diff_del = false;
        var saw_bulletized_diff = false;

        for (overlay.rows) |row| {
            const plain = try codeshape.stripAnsi(allocator, row);
            defer allocator.free(plain);
            if (std.mem.indexOf(u8, plain, "│   because obsolete actions") != null) saw_prose_clause = true;
            if (std.mem.indexOf(u8, plain, "│ src/tui/app.zig") != null) saw_repo_path = true;
            if (std.mem.indexOf(u8, plain, "+    return result;") != null) saw_diff_add = true;
            if (std.mem.indexOf(u8, plain, "-    return old;") != null) saw_diff_del = true;
            if (std.mem.indexOf(u8, plain, "• return result;") != null) saw_bulletized_diff = true;
        }

        try std.testing.expect(saw_prose_clause);
        try std.testing.expect(saw_repo_path);
        try std.testing.expect(saw_diff_add);
        try std.testing.expect(saw_diff_del);
        try std.testing.expect(!saw_bulletized_diff);
    }
}
