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
const selected_row_style = "\x1b[7m";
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
    pick_choice: struct { index: usize, guard: store_mod.WorkGuard },
    wake_action: struct { action: side_rail.Action, guard: store_mod.WorkGuard },

    pub fn deinit(self: OverlayHitAction, allocator: Allocator) void {
        switch (self) {
            .open_job => |id| allocator.free(id),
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

    pub fn deinit(self: *WorkListState, allocator: Allocator) void {
        for (&self.marks) |*item| item.clear(allocator);
        self.input_buf.deinit(allocator);
        if (self.target_id) |t| allocator.free(t);
        if (self.target_label) |l| allocator.free(l);
        if (self.status_banner) |b| allocator.free(b);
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

pub fn selectedChoice(choices: []const store_mod.WorkEntry, mark: WorkMark) ?usize {
    if (mark.selected) |key| {
        for (choices, 0..) |item, index| if (std.mem.eql(u8, item.id, key)) return index;
    }
    return if (choices.len == 0) null else 0;
}

fn workStatus(entry: store_mod.WorkEntry) []const u8 {
    if (entry.obligation) |kind| return switch (kind) {
        .answer => "Answer",
        .review => "Review",
        .failure => "Failed",
        .overdue_wake => "Overdue wake",
    };
    return switch (entry.guard.state) {
        .ready => "Completed",
        .handled => if (entry.reported) "Reported" else "Handled",
        .failed => "Failed",
        else => entry.guard.state.shortLabel(),
    };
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
    const eligible = entry.guard.state == .failed or (entry.guard.state == .handled and !entry.reported);
    if (!eligible) return false;
    return containsAsciiIgnoreCase(entry.context, "cancel") or
        containsAsciiIgnoreCase(entry.context, "dismissed") or
        containsAsciiIgnoreCase(entry.context, "dropped");
}

fn recentStatus(entry: store_mod.WorkEntry) RecentStatus {
    if (isRecentCanceled(entry)) {
        return .{ .kind = .canceled, .glyph = "⊘", .label = "Canceled", .accent = pal.number };
    }
    if (entry.guard.state == .failed or entry.obligation == .failure) {
        return .{ .kind = .failed, .glyph = "✕", .label = "Failed", .accent = pal.negation };
    }
    if (entry.reported) {
        return .{ .kind = .done, .glyph = "✓", .label = "Reported", .accent = pal.string };
    }
    if (entry.guard.state == .ready) {
        return .{ .kind = .done, .glyph = "✓", .label = "Completed", .accent = pal.string };
    }
    if (entry.guard.state == .handled) {
        return .{ .kind = .done, .glyph = "✓", .label = "Done", .accent = pal.string };
    }
    return .{ .kind = .done, .glyph = "✓", .label = workStatus(entry), .accent = pal.string };
}

fn stateGlyph(state: JobState) []const u8 {
    return switch (state) {
        .ready, .handled => "✓",
        .failed, .contact_lost => "✕",
        .needs_you => "?",
        .running => "●",
        .scheduled, .queued, .waiting, .paused => "○",
    };
}

fn formatRelativeAge(allocator: Allocator, timestamp_ms: i64, now_ms: i64) Allocator.Error![]u8 {
    if (timestamp_ms <= 0 or now_ms <= 0 or now_ms < timestamp_ms) return allocator.dupe(u8, "");
    const secs = @divFloor(now_ms - timestamp_ms, 1000);
    if (secs < 5) return allocator.dupe(u8, "just now");
    if (secs < 60) return std.fmt.allocPrint(allocator, "{d}s ago", .{secs});
    if (secs < 3600) return std.fmt.allocPrint(allocator, "{d}m ago", .{@divFloor(secs, 60)});
    if (secs < 86_400) return std.fmt.allocPrint(allocator, "{d}h ago", .{@divFloor(secs, 3600)});
    return std.fmt.allocPrint(allocator, "{d}d ago", .{@divFloor(secs, 86_400)});
}

fn singleLineClean(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    const safe = try store_mod.sanitizePublicText(allocator, text);
    defer allocator.free(safe);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (safe) |byte| {
        const mapped: u8 = if (byte == '\n' or byte == '\r' or byte == '\t') ' ' else byte;
        try out.append(allocator, mapped);
    }
    const trimmed = std.mem.trim(u8, out.items, " ");
    return allocator.dupe(u8, trimmed);
}

fn recentScopeTag(
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    roots: []const []const u8,
    spaces: SpacesContext,
) Allocator.Error![]const u8 {
    const label = targetScopeLabel(entry.target_root, roots, spaces);
    if (label.len == 0) return "";
    return singleLineClean(tmp, label);
}

fn isLiteralTranscriptLine(raw_line: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw_line, " \t");
    if (trimmed.len == 0) return false;
    if (std.mem.startsWith(u8, trimmed, "$ ")) return true;
    if (trimmed.len >= 2 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') return true;
    const starts_like_path = trimmed[0] == '/' or std.mem.startsWith(u8, trimmed, "./") or std.mem.startsWith(u8, trimmed, "../");
    if (starts_like_path and std.mem.indexOfAny(u8, trimmed, " \t") == null and std.mem.indexOfScalar(u8, trimmed, '/') != null) {
        return true;
    }
    return false;
}

fn flushCodeShapedProse(
    allocator: Allocator,
    out: *std.ArrayList([]u8),
    prose_buf: *std.ArrayList(u8),
    width: usize,
    color: bool,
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
        .layout = .codeshape,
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
            fence = opening;
            if (prose_buf.items.len > 0) try prose_buf.append(allocator, '\n');
            try prose_buf.appendSlice(allocator, line);
            continue;
        }

        if (isLiteralTranscriptLine(line)) {
            const had_trailing_blank = prose_buf.items.len >= 2 and
                prose_buf.items[prose_buf.items.len - 1] == '\n' and
                prose_buf.items[prose_buf.items.len - 2] == '\n';
            const before_len = out.items.len;
            try flushCodeShapedProse(allocator, out, &prose_buf, width, color, prefix);
            if (had_trailing_blank and out.items.len > before_len) {
                try out.append(allocator, try allocator.dupe(u8, prefix));
            }
            const wrapped = try codeshape.formatLiteral(allocator, line, inner_width);
            defer codeshape.freeRows(allocator, wrapped);
            const is_cmd = std.mem.startsWith(u8, trimmed, "$ ");
            for (wrapped) |w| {
                const formatted = if (color and is_cmd)
                    try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ prefix, pal.inline_code, w, ansi_reset })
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

    try flushCodeShapedProse(allocator, out, &prose_buf, width, color, prefix);
}

fn padStyledCell(
    allocator: Allocator,
    text: []const u8,
    width: usize,
    row_bg: []const u8,
    color: bool,
) Allocator.Error![]u8 {
    if (width == 0) return allocator.dupe(u8, "");
    const prefixed = if (color and row_bg.len > 0)
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ row_bg, text })
    else
        try allocator.dupe(u8, text);
    defer allocator.free(prefixed);

    const clipped = try padOrClipRow(allocator, prefixed, width);
    defer allocator.free(clipped);

    const vis = codeshape.displayWidth(clipped);
    const pad_len = width -| vis;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, clipped);
    if (pad_len > 0) {
        if (color and row_bg.len > 0) try out.appendSlice(allocator, row_bg);
        try out.appendNTimes(allocator, ' ', pad_len);
    }
    if (color and (row_bg.len > 0 or std.mem.indexOfScalar(u8, clipped, 0x1b) != null)) {
        try out.appendSlice(allocator, ansi_reset);
    }
    return out.toOwnedSlice(allocator);
}

fn formatRecentPillStrip(
    allocator: Allocator,
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    status: RecentStatus,
    roots: []const []const u8,
    spaces: SpacesContext,
    wall_ms: i64,
    color: bool,
    include_id: bool,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    if (include_id) {
        if (color) try buf.appendSlice(allocator, pal.muted);
        try buf.print(allocator, "#{d}", .{entry.numeric_id});
        if (color) try buf.appendSlice(allocator, ansi_reset);
        try buf.appendSlice(allocator, " ");
    }

    if (color) try buf.appendSlice(allocator, status.accent);
    try buf.print(allocator, "[{s}]", .{status.label});
    if (color) try buf.appendSlice(allocator, ansi_reset);

    const iso = entry.isolation.name();
    if (iso.len > 0) {
        if (color) try buf.appendSlice(allocator, pal.guide);
        try buf.appendSlice(allocator, " · ");
        if (color) try buf.appendSlice(allocator, pal.inline_code);
        if (entry.location != .local) {
            try buf.print(allocator, "[{s}/{s}]", .{ iso, entry.location.describe() });
        } else {
            try buf.print(allocator, "[{s}]", .{iso});
        }
        if (color) try buf.appendSlice(allocator, ansi_reset);
    }

    const scope = try recentScopeTag(tmp, entry, roots, spaces);
    if (scope.len > 0) {
        if (color) try buf.appendSlice(allocator, pal.guide);
        try buf.appendSlice(allocator, " · ");
        if (color) try buf.appendSlice(allocator, pal.entity);
        try buf.print(allocator, "[{s}]", .{scope});
        if (color) try buf.appendSlice(allocator, ansi_reset);
    }

    const age = try formatRelativeAge(tmp, entry.recent_ms, wall_ms);
    if (age.len > 0) {
        if (color) try buf.appendSlice(allocator, pal.guide);
        try buf.appendSlice(allocator, " · ");
        if (color) try buf.appendSlice(allocator, pal.muted);
        try buf.appendSlice(allocator, age);
        if (color) try buf.appendSlice(allocator, ansi_reset);
    }

    return buf.toOwnedSlice(allocator);
}

fn buildRecentPreviewRows(
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    roots: []const []const u8,
    spaces: SpacesContext,
    wall_ms: i64,
    width: usize,
    color: bool,
    compact: bool,
) Allocator.Error!std.ArrayList([]u8) {
    var preview: std.ArrayList([]u8) = .empty;
    const safe_width = @max(width, 1);
    const status = recentStatus(entry);

    if (compact) {
        const pills = try formatRecentPillStrip(tmp, tmp, entry, status, roots, spaces, wall_ms, color, false);
        const pill_line = try std.fmt.allocPrint(tmp, "    {s}", .{pills});
        try preview.append(tmp, try padOrClipRow(tmp, pill_line, safe_width));

        const full_ctx = entry.fullContext();
        const body_src = if (full_ctx.len > 0) full_ctx else entry.title;
        const safe_body = try store_mod.sanitizePublicText(tmp, body_src);
        try appendCodeShapedMixed(
            tmp,
            &preview,
            safe_body,
            safe_width,
            color,
            "    │ ",
            "    " ++ pal.guide ++ "│ " ++ ansi_reset,
        );

        if (entry.evidence.len > 0) {
            const safe_ev = try singleLineClean(tmp, entry.evidence);
            const ev_line = if (color)
                try std.fmt.allocPrint(tmp, "    {s}│ {s}Evidence: {s}{s}", .{ pal.guide, pal.muted, safe_ev, ansi_reset })
            else
                try std.fmt.allocPrint(tmp, "    │ Evidence: {s}", .{safe_ev});
            try preview.append(tmp, try padOrClipRow(tmp, ev_line, safe_width));
        }
        return preview;
    }

    const clean_title = try singleLineClean(tmp, entry.title);
    const title_plain = try std.fmt.allocPrint(tmp, "{s} {s}", .{ status.glyph, clean_title });
    const title_wrapped = try codeshape.formatLiteral(tmp, title_plain, safe_width);
    for (title_wrapped, 0..) |line, idx| {
        const styled_title = if (!color)
            try tmp.dupe(u8, line)
        else if (idx == 0 and std.mem.startsWith(u8, line, status.glyph))
            try std.fmt.allocPrint(tmp, "{s}{s}{s}{s}{s}", .{
                status.accent,
                status.glyph,
                pal.default_fg ++ pal.bold,
                line[status.glyph.len..],
                ansi_reset,
            })
        else
            try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ pal.bold, line, ansi_reset });
        try preview.append(tmp, try padOrClipRow(tmp, styled_title, safe_width));
    }

    const pills = try formatRecentPillStrip(tmp, tmp, entry, status, roots, spaces, wall_ms, color, true);
    try preview.append(tmp, try padOrClipRow(tmp, pills, safe_width));

    const rule_width = @min(safe_width, 58);
    try preview.append(tmp, try makeRuleRow(tmp, rule_width, color));
    try preview.append(tmp, try tmp.dupe(u8, ""));

    const section_title = switch (status.kind) {
        .failed => "Failure",
        .canceled => "Disposition",
        .done => "Outcome",
    };
    const section_hdr = if (color)
        try std.fmt.allocPrint(tmp, "{s}{s}{s}{s}", .{ pal.bold, status.accent, section_title, ansi_reset })
    else
        try tmp.dupe(u8, section_title);
    try preview.append(tmp, try padOrClipRow(tmp, section_hdr, safe_width));

    const full_ctx = entry.fullContext();
    const body_src = if (full_ctx.len > 0) full_ctx else entry.title;
    const safe_body = try store_mod.sanitizePublicText(tmp, body_src);
    try appendCodeShapedMixed(
        tmp,
        &preview,
        safe_body,
        safe_width,
        color,
        "│ ",
        pal.guide ++ "│ " ++ ansi_reset,
    );

    if (entry.evidence.len > 0) {
        try preview.append(tmp, try tmp.dupe(u8, ""));
        const ev_hdr = if (color)
            try std.fmt.allocPrint(tmp, "{s}{s}Evidence{s}", .{ pal.bold, pal.muted, ansi_reset })
        else
            try tmp.dupe(u8, "Evidence");
        try preview.append(tmp, ev_hdr);
        const safe_ev = try store_mod.sanitizePublicText(tmp, entry.evidence);
        const ev_inner = @max(1, safe_width -| 2);
        const ev_rows = try codeshape.formatLiteral(tmp, safe_ev, ev_inner);
        for (ev_rows) |ev_row| {
            const formatted = if (color)
                try std.fmt.allocPrint(tmp, "{s}│ {s}{s}{s}", .{ pal.guide, pal.muted, ev_row, ansi_reset })
            else
                try std.fmt.allocPrint(tmp, "│ {s}", .{ev_row});
            try preview.append(tmp, try padOrClipRow(tmp, formatted, safe_width));
        }
    }

    if (entry.next_action.len > 0) {
        try preview.append(tmp, try tmp.dupe(u8, ""));
        const next_hdr = if (color)
            try std.fmt.allocPrint(tmp, "{s}{s}Next action{s}", .{ pal.bold, pal.entity, ansi_reset })
        else
            try tmp.dupe(u8, "Next action");
        try preview.append(tmp, next_hdr);
        const safe_next = try store_mod.sanitizePublicText(tmp, entry.next_action);
        try appendCodeShapedMixed(
            tmp,
            &preview,
            safe_next,
            safe_width,
            color,
            "│ ",
            pal.guide ++ "│ " ++ ansi_reset,
        );
    }

    if (entry.workflow.handoff_packet) |packet| {
        if (packet.goal.len > 0 and !std.mem.eql(u8, packet.goal, body_src)) {
            try preview.append(tmp, try tmp.dupe(u8, ""));
            const hp_hdr = if (color)
                try std.fmt.allocPrint(tmp, "{s}{s}Handoff{s}", .{ pal.bold, pal.entity, ansi_reset })
            else
                try tmp.dupe(u8, "Handoff");
            try preview.append(tmp, hp_hdr);
            const safe_goal = try store_mod.sanitizePublicText(tmp, packet.goal);
            try appendCodeShapedMixed(
                tmp,
                &preview,
                safe_goal,
                safe_width,
                color,
                "│ ",
                pal.guide ++ "│ " ++ ansi_reset,
            );
        }
    }

    if (entry.parent_id) |parent_id| {
        try preview.append(tmp, try tmp.dupe(u8, ""));
        const safe_parent = try singleLineClean(tmp, parent_id);
        const lineage = if (color)
            try std.fmt.allocPrint(tmp, "{s}Lineage · parent {s}{s}", .{ pal.muted, safe_parent, ansi_reset })
        else
            try std.fmt.allocPrint(tmp, "Lineage · parent {s}", .{safe_parent});
        try preview.append(tmp, try padOrClipRow(tmp, lineage, safe_width));
    }

    return preview;
}

fn workSplitWidth(cols: usize, rows: usize) ?usize {
    if (cols < 88 or rows < 14) return null;
    return std.math.clamp(cols * 42 / 100, 34, 46);
}

const TabCounts = struct {
    active: usize = 0,
    recent: usize = 0,
};

fn countWorkTabs(projection: store_mod.WorkProjection) TabCounts {
    var counts: TabCounts = .{};
    for (projection.entries) |entry| {
        if (entry.recent) counts.recent += 1 else counts.active += 1;
    }
    return counts;
}

fn renderWorkHeaderBar(
    allocator: Allocator,
    tmp: Allocator,
    output: [][]u8,
    hits: *std.ArrayList(OverlayHitRegion),
    tab: WorkTab,
    counts: TabCounts,
    cols: usize,
    color: bool,
    allow_clicks: bool,
) Allocator.Error!void {
    if (output.len == 0 or cols == 0) return;

    const active_label = if (tab == .now)
        try std.fmt.allocPrint(tmp, "[Active ({d})]", .{counts.active})
    else
        try std.fmt.allocPrint(tmp, "Active ({d})", .{counts.active});
    const recent_label = if (tab == .recent)
        try std.fmt.allocPrint(tmp, "[Recent ({d})]", .{counts.recent})
    else
        try std.fmt.allocPrint(tmp, "Recent ({d})", .{counts.recent});

    const prefix = " Work   ";
    const gap = "   ";
    const active_start = codeshape.displayWidth(prefix);
    const active_end = active_start + codeshape.displayWidth(active_label);
    const recent_start = active_end + codeshape.displayWidth(gap);
    const recent_end = recent_start + codeshape.displayWidth(recent_label);

    var hdr: std.ArrayList(u8) = .empty;
    if (color) try hdr.appendSlice(tmp, pal.bold);
    try hdr.appendSlice(tmp, prefix);
    if (color and tab != .now) try hdr.appendSlice(tmp, pal.normal_weight);
    try hdr.appendSlice(tmp, active_label);
    if (color and tab == .now) try hdr.appendSlice(tmp, pal.normal_weight);
    try hdr.appendSlice(tmp, gap);
    if (color and tab == .recent) try hdr.appendSlice(tmp, pal.bold);
    try hdr.appendSlice(tmp, recent_label);
    if (color and tab == .recent) try hdr.appendSlice(tmp, pal.normal_weight);

    const hint = "Ctrl+T close · [/] tab ";
    const hint_width = codeshape.displayWidth(hint);
    if (cols >= recent_end + hint_width + 2) {
        const pad = cols - recent_end - hint_width;
        try hdr.appendNTimes(tmp, ' ', pad);
        try hdr.appendSlice(tmp, hint);
    }

    allocator.free(output[0]);
    output[0] = try padStyledCell(allocator, hdr.items, cols, if (color) header_bar_style else "", color);

    if (allow_clicks) {
        if (active_start < cols) {
            try hits.append(allocator, .{
                .row = 0,
                .start_col = active_start,
                .end_col = @min(active_end, cols),
                .action = .{ .select_tab = .now },
            });
        }
        if (recent_start < cols) {
            try hits.append(allocator, .{
                .row = 0,
                .start_col = recent_start,
                .end_col = @min(recent_end, cols),
                .action = .{ .select_tab = .recent },
            });
        }
    }
}

fn formatPreviewOverflowLine(
    tmp: Allocator,
    scroll_top: usize,
    viewport: usize,
    total: usize,
    width: usize,
    focused: bool,
    color: bool,
    indent: []const u8,
) Allocator.Error!?[]u8 {
    if (total <= viewport or viewport == 0) return null;
    const first = @min(scroll_top + 1, total);
    const last = @min(scroll_top + viewport, total);
    const remaining = total -| last;

    const raw = if (remaining > 0) blk: {
        if (width >= 44) {
            break :blk if (focused)
                try std.fmt.allocPrint(tmp, "{s}↓ {d} more lines ({d}-{d}/{d} · j/k · PgDn)", .{ indent, remaining, first, last, total })
            else
                try std.fmt.allocPrint(tmp, "{s}↓ {d} more lines (Tab/→ scroll · Enter full)", .{ indent, remaining });
        }
        break :blk try std.fmt.allocPrint(tmp, "{s}↓ {d} more ({d}-{d}/{d})", .{ indent, remaining, first, last, total });
    } else blk: {
        if (width >= 34) {
            break :blk try std.fmt.allocPrint(tmp, "{s}↑ End ({d}-{d}/{d} · g top)", .{ indent, first, last, total });
        }
        break :blk try std.fmt.allocPrint(tmp, "{s}↑ End ({d}/{d})", .{ indent, total, total });
    };

    const styled = if (!color)
        raw
    else
        try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ if (focused) pal.entity else pal.muted, raw, ansi_reset });
    return try padOrClipRow(tmp, styled, @max(width, 1));
}

fn formatRecentPrimaryRow(
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    status: RecentStatus,
    focused: bool,
    reverse_row: bool,
    color: bool,
    trailing_meta: []const u8,
) Allocator.Error![]u8 {
    const indicator = if (focused) "›" else " ";
    const title = try singleLineClean(tmp, entry.title);
    if (!color) {
        if (title.len > 0 and trailing_meta.len > 0) {
            return std.fmt.allocPrint(tmp, " {s} {s} {s} #{d} · {s} · {s}", .{ status.glyph, indicator, status.label, entry.numeric_id, title, trailing_meta });
        }
        if (title.len > 0) {
            return std.fmt.allocPrint(tmp, " {s} {s} {s} #{d} · {s}", .{ status.glyph, indicator, status.label, entry.numeric_id, title });
        }
        if (trailing_meta.len > 0) {
            return std.fmt.allocPrint(tmp, " {s} {s} {s} #{d} · {s}", .{ status.glyph, indicator, status.label, entry.numeric_id, trailing_meta });
        }
        return std.fmt.allocPrint(tmp, " {s} {s} {s} #{d}", .{ status.glyph, indicator, status.label, entry.numeric_id });
    }
    var buf: std.ArrayList(u8) = .empty;
    if (reverse_row) {
        try buf.appendSlice(tmp, " ");
        try buf.appendSlice(tmp, pal.bold);
        try buf.appendSlice(tmp, status.glyph);
        try buf.appendSlice(tmp, " ");
        try buf.appendSlice(tmp, indicator);
        try buf.appendSlice(tmp, " ");
        try buf.appendSlice(tmp, status.label);
        try buf.appendSlice(tmp, pal.normal_weight);
        try buf.print(tmp, " #{d}", .{entry.numeric_id});
        if (title.len > 0) {
            try buf.appendSlice(tmp, " · ");
            try buf.appendSlice(tmp, pal.bold);
            try buf.appendSlice(tmp, title);
            try buf.appendSlice(tmp, pal.normal_weight);
        }
        if (trailing_meta.len > 0) {
            try buf.print(tmp, " · {s}", .{trailing_meta});
        }
        return buf.toOwnedSlice(tmp);
    }
    try buf.appendSlice(tmp, " ");
    try buf.appendSlice(tmp, status.accent);
    try buf.appendSlice(tmp, status.glyph);
    try buf.appendSlice(tmp, pal.default_fg);
    try buf.appendSlice(tmp, " ");
    if (focused) try buf.appendSlice(tmp, pal.entity ++ pal.bold);
    try buf.appendSlice(tmp, indicator);
    if (focused) try buf.appendSlice(tmp, pal.normal_weight ++ pal.default_fg);
    try buf.appendSlice(tmp, " ");
    try buf.appendSlice(tmp, status.accent);
    try buf.appendSlice(tmp, status.label);
    try buf.appendSlice(tmp, pal.default_fg);
    try buf.appendSlice(tmp, " ");
    try buf.appendSlice(tmp, pal.muted);
    try buf.print(tmp, "#{d}", .{entry.numeric_id});
    if (title.len > 0) {
        try buf.appendSlice(tmp, " · ");
        try buf.appendSlice(tmp, pal.default_fg);
        if (focused) try buf.appendSlice(tmp, pal.bold);
        try buf.appendSlice(tmp, title);
        if (focused) try buf.appendSlice(tmp, pal.normal_weight);
    } else {
        try buf.appendSlice(tmp, pal.default_fg);
    }
    if (trailing_meta.len > 0) {
        try buf.appendSlice(tmp, pal.muted);
        try buf.print(tmp, " · {s}", .{trailing_meta});
        try buf.appendSlice(tmp, pal.default_fg);
    }
    return buf.toOwnedSlice(tmp);
}

fn formatRecentMetaRow(
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    status: RecentStatus,
    roots: []const []const u8,
    spaces: SpacesContext,
    wall_ms: i64,
    reverse_row: bool,
    color: bool,
) Allocator.Error![]u8 {
    const scope = try recentScopeTag(tmp, entry, roots, spaces);
    const iso = entry.isolation.name();
    const age = try formatRelativeAge(tmp, entry.recent_ms, wall_ms);
    var parts: std.ArrayList(u8) = .empty;
    try parts.appendSlice(tmp, "     ");
    if (color and !reverse_row) try parts.appendSlice(tmp, pal.muted);
    var wrote = false;
    if (scope.len > 0) {
        try parts.appendSlice(tmp, scope);
        wrote = true;
    }
    if (iso.len > 0) {
        if (wrote) try parts.appendSlice(tmp, " · ");
        try parts.appendSlice(tmp, iso);
        wrote = true;
    }
    if (age.len > 0) {
        if (wrote) try parts.appendSlice(tmp, " · ");
        try parts.appendSlice(tmp, age);
        wrote = true;
    }
    if (!wrote) {
        try parts.appendSlice(tmp, status.label);
    }
    if (color and !reverse_row) try parts.appendSlice(tmp, pal.default_fg);
    return parts.toOwnedSlice(tmp);
}

const ActivePreview = struct {
    rows: std.ArrayList([]u8) = .empty,
    choice_owners: std.ArrayList(?usize) = .empty,
};

fn buildActivePreviewRows(
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    roots: []const []const u8,
    spaces: SpacesContext,
    wall_ms: i64,
    width: usize,
    color: bool,
) Allocator.Error!ActivePreview {
    var result: ActivePreview = .{};
    const safe_width = @max(width, 1);

    const pushRow = struct {
        fn add(a: Allocator, res: *ActivePreview, line: []u8, owner: ?usize) Allocator.Error!void {
            try res.rows.append(a, line);
            try res.choice_owners.append(a, owner);
        }
    }.add;

    if (try side_rail.subtitle(tmp, entry, wall_ms)) |detail| {
        const clean = try store_mod.sanitizePublicText(tmp, detail);
        const wrapped = try codeshape.formatLiteral(tmp, clean, safe_width);
        const accent = if (entry.obligation == .answer or entry.overdue_ms != null)
            pal.number
        else if (entry.obligation == .failure)
            pal.negation
        else
            pal.entity;
        for (wrapped) |line| {
            const styled = if (color)
                try std.fmt.allocPrint(tmp, "{s}{s}{s}{s}", .{ pal.bold, accent, line, ansi_reset })
            else
                try tmp.dupe(u8, line);
            try pushRow(tmp, &result, try padOrClipRow(tmp, styled, safe_width), null);
        }
    }

    const section_title = if (entry.obligation == .answer)
        "Decision"
    else if (entry.obligation == .failure)
        "Failure"
    else
        "Context";
    const section_accent = if (entry.obligation == .answer)
        pal.number
    else if (entry.obligation == .failure)
        pal.negation
    else
        pal.entity;
    const section_hdr = if (color)
        try std.fmt.allocPrint(tmp, "{s}{s}{s}{s}", .{ pal.bold, section_accent, section_title, ansi_reset })
    else
        try tmp.dupe(u8, section_title);
    try pushRow(tmp, &result, try padOrClipRow(tmp, section_hdr, safe_width), null);

    const full_ctx = entry.fullContext();
    const body_src = if (full_ctx.len == 0) entry.title else full_ctx;
    const safe_body = try store_mod.sanitizePublicText(tmp, body_src);
    const body_start_len = result.rows.items.len;
    try appendCodeShapedMixed(
        tmp,
        &result.rows,
        safe_body,
        safe_width,
        color,
        "│ ",
        pal.guide ++ "│ " ++ ansi_reset,
    );
    while (result.choice_owners.items.len < result.rows.items.len) {
        try result.choice_owners.append(tmp, null);
    }
    _ = body_start_len;

    if (entry.obligation == .answer and entry.question_choices.len > 0) {
        const inner_width = @max(@as(usize, 1), safe_width -| 2);
        for (entry.question_choices, 0..) |option, opt_idx| {
            const numbered = try std.fmt.allocPrint(tmp, "{d}. {s}", .{ opt_idx + 1, option });
            const wrapped = try codeshape.formatLiteral(tmp, numbered, inner_width);
            for (wrapped, 0..) |row, ri| {
                const line = if (color) blk: {
                    if (ri == 0) {
                        const dot_end = std.mem.indexOf(u8, row, ". ") orelse 0;
                        if (dot_end > 0) {
                            break :blk try std.fmt.allocPrint(tmp, "{s}│ {s}{s}{s}{s}{s}{s}{s}", .{
                                pal.guide,
                                ansi_reset,
                                pal.number,
                                pal.bold,
                                row[0 .. dot_end + 1],
                                ansi_reset,
                                row[dot_end + 1 ..],
                                ansi_reset,
                            });
                        }
                    }
                    break :blk try std.fmt.allocPrint(tmp, "{s}│ {s}{s}{s}", .{ pal.guide, ansi_reset, row, ansi_reset });
                } else try std.fmt.allocPrint(tmp, "│ {s}", .{row});
                const owner: ?usize = if (opt_idx < store_mod.max_question_choices) opt_idx else null;
                try pushRow(tmp, &result, try padOrClipRow(tmp, line, safe_width), owner);
            }
        }
    }

    if (entry.evidence.len > 0) {
        const ev_plain = try std.fmt.allocPrint(tmp, "Recorded evidence: {s}", .{try store_mod.sanitizePublicText(tmp, entry.evidence)});
        const wrapped = try codeshape.formatLiteral(tmp, ev_plain, safe_width);
        for (wrapped) |w| {
            const line = if (color)
                try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ pal.muted, w, ansi_reset })
            else
                try tmp.dupe(u8, w);
            try pushRow(tmp, &result, try padOrClipRow(tmp, line, safe_width), null);
        }
    }

    if (entry.obligation != .answer and entry.next_action.len > 0) {
        const safe_next = try store_mod.sanitizePublicText(tmp, entry.next_action);
        try appendCodeShapedMixed(
            tmp,
            &result.rows,
            safe_next,
            safe_width,
            color,
            "│ ",
            pal.guide ++ "│ " ++ ansi_reset,
        );
        while (result.choice_owners.items.len < result.rows.items.len) {
            try result.choice_owners.append(tmp, null);
        }
    }

    try pushRow(tmp, &result, try tmp.dupe(u8, ""), null);
    const scope = try recentScopeTag(tmp, entry, roots, spaces);
    const meta_plain = try std.fmt.allocPrint(tmp, "{s} · {s} / {s}", .{ scope, entry.location.describe(), entry.isolation.name() });
    const meta_wrapped = try codeshape.formatLiteral(tmp, meta_plain, safe_width);
    for (meta_wrapped) |w| {
        const line = if (color)
            try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ pal.muted, w, ansi_reset })
        else
            try tmp.dupe(u8, w);
        try pushRow(tmp, &result, try padOrClipRow(tmp, line, safe_width), null);
    }

    return result;
}

fn renderRecentWorkOverlay(
    allocator: Allocator,
    tmp: Allocator,
    projection: store_mod.WorkProjection,
    wl: *WorkListState,
    roots: []const []const u8,
    choices: []const store_mod.WorkEntry,
    selected: ?usize,
    rows: usize,
    cols: usize,
    color: bool,
    spaces: SpacesContext,
) Allocator.Error!RenderedOverlay {
    const output = try allocator.alloc([]u8, rows);
    var initialized: usize = 0;
    errdefer {
        for (output[0..initialized]) |row| allocator.free(row);
        allocator.free(output);
    }
    for (output) |*row| {
        row.* = try allocator.dupe(u8, "");
        initialized += 1;
    }
    var hits: std.ArrayList(OverlayHitRegion) = .empty;
    errdefer hits.deinit(allocator);

    const mark = wl.mark();
    const counts = countWorkTabs(projection);
    const header: usize = 3;
    const footer_rows: usize = if (rows >= 6) 2 else if (rows >= 5) 1 else 0;
    const body_end: usize = rows -| footer_rows;
    const body_height: usize = body_end -| header;

    if (rows > 0) {
        try renderWorkHeaderBar(allocator, tmp, output, &hits, .recent, counts, cols, color, wl.input_mode == .none);
    }
    if (rows >= header) {
        const rule = try makeRuleRow(allocator, cols, color);
        allocator.free(output[2]);
        output[2] = rule;
    }

    const wall_ms = wl.wall_ms orelse projection.captured_at_ms;
    var visible_entries: usize = 0;
    var preview_total: usize = 0;
    var preview_viewport: usize = 0;
    var preview_start_row: usize = 0;
    var preview_end_row: usize = 0;
    var preview_start_col: usize = 0;
    var preview_end_col: usize = 0;

    if (choices.len == 0) {
        wl.focus = .list;
        wl.preview_scroll = 0;
        try mark.anchor(allocator, null);
        if (body_height > 0) {
            const top_pad: usize = if (body_height >= 6) 1 else 0;
            const heading_row = header + top_pad;
            if (heading_row < body_end) {
                try writeWorkRow(allocator, output, heading_row, "  No recent outcomes yet.", cols, if (color) pal.bold else "");
            }
            if (heading_row + 1 < body_end) {
                const hint_width = @max(1, cols -| 2);
                const hint_text = "Completed, failed, and canceled delegations appear here with a live CodeShape preview.";
                const shaped = try codeshape.formatProseStyled(tmp, hint_text, hint_width, .{
                    .color = false,
                    .layout = .codeshape,
                    .first_prefix = "  ",
                    .rest_prefix = "  ",
                    .prose_measure = @min(hint_width, 56),
                });
                for (shaped, 0..) |line, idx| {
                    if (heading_row + 1 + idx >= body_end) break;
                    try writeWorkRow(allocator, output, heading_row + 1 + idx, line, cols, if (color) pal.muted else "");
                }
            }
        }
    } else if (workSplitWidth(cols, rows)) |left_width| {
        if (body_height > 0) {
            const divider_width: usize = 3;
            const right_width = cols -| (left_width + divider_width);
            const rows_per_entry: usize = if (body_height >= 4) 2 else 1;
            visible_entries = @max(1, body_height / rows_per_entry);

            if (mark.top_key) |key| {
                for (choices, 0..) |item, idx| {
                    if (std.mem.eql(u8, item.id, key)) {
                        mark.top = idx;
                        break;
                    }
                }
            }
            mark.top = @min(mark.top, choices.len -| visible_entries);
            if (selected) |idx| {
                if (idx < mark.top) mark.top = idx;
                if (idx >= mark.top + visible_entries) mark.top = idx + 1 - visible_entries;
            }
            try mark.anchor(allocator, if (mark.top < choices.len) choices[mark.top].id else null);

            const selected_entry: ?store_mod.WorkEntry = if (selected) |idx| choices[idx] else null;
            const preview: std.ArrayList([]u8) = if (selected_entry) |entry|
                try buildRecentPreviewRows(tmp, entry, roots, spaces, wall_ms, right_width, color, false)
            else
                .empty;

            preview_total = preview.items.len;
            const has_overflow = preview_total > body_height and body_height >= 3;
            preview_viewport = if (has_overflow) body_height - 1 else body_height;
            if (preview_viewport == 0 and wl.focus == .preview) wl.focus = .list;
            const max_preview_scroll = preview_total -| preview_viewport;
            if (wl.preview_scroll > max_preview_scroll) wl.preview_scroll = max_preview_scroll;

            preview_start_row = header;
            preview_end_row = header + body_height;
            preview_start_col = left_width + divider_width;
            preview_end_col = cols;

            const overflow_cue = if (has_overflow)
                try formatPreviewOverflowLine(tmp, wl.preview_scroll, preview_viewport, preview_total, right_width, wl.focus == .preview, color, "")
            else
                null;

            const divider_color = if (wl.focus == .preview) pal.entity else pal.guide;
            const divider = if (color) try std.fmt.allocPrint(tmp, "{s} │ {s}", .{ divider_color, ansi_reset }) else " │ ";

            for (0..body_height) |offset| {
                const slot = offset / rows_per_entry;
                const sub_row = offset % rows_per_entry;
                const index = mark.top + slot;
                const has_item = slot < visible_entries and index < choices.len;
                const focused = has_item and selected != null and selected.? == index;
                const reverse_row = focused and wl.focus == .list;

                const left_cell = if (has_item) blk: {
                    const entry = choices[index];
                    const status = recentStatus(entry);
                    const raw_left = if (sub_row == 0)
                        try formatRecentPrimaryRow(tmp, entry, status, focused, reverse_row, color, if (rows_per_entry == 1) try formatRelativeAge(tmp, entry.recent_ms, wall_ms) else "")
                    else
                        try formatRecentMetaRow(tmp, entry, status, roots, spaces, wall_ms, reverse_row, color);
                    break :blk try padStyledCell(tmp, raw_left, left_width, if (reverse_row) selected_row_style else "", color);
                } else try padStyledCell(tmp, "", left_width, "", false);

                const right_raw: []const u8 = if (has_overflow and offset == preview_viewport)
                    (overflow_cue orelse "")
                else if (offset < preview_viewport and wl.preview_scroll + offset < preview.items.len)
                    preview.items[wl.preview_scroll + offset]
                else
                    "";
                const right_cell = try padOrClipRow(tmp, right_raw, right_width);
                const combined = try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ left_cell, divider, right_cell });
                allocator.free(output[header + offset]);
                output[header + offset] = try padOrClipRow(allocator, combined, cols);

                if (wl.input_mode == .none) {
                    if (has_item) {
                        try hits.append(allocator, .{
                            .row = header + offset,
                            .start_col = 0,
                            .end_col = left_width,
                            .action = .{ .select_work_index = index },
                        });
                    }
                    if (preview_start_col < cols) {
                        try hits.append(allocator, .{
                            .row = header + offset,
                            .start_col = preview_start_col,
                            .end_col = cols,
                            .action = .focus_preview,
                        });
                    }
                }
            }
        }
    } else if (body_height > 0) {
        const sel_idx = selected orelse 0;
        const sel_entry = choices[sel_idx];
        const full_inline = try buildRecentPreviewRows(tmp, sel_entry, roots, spaces, wall_ms, cols, color, true);
        const max_inline: usize = if (body_height >= 10)
            @min(body_height / 2, 7)
        else if (body_height >= 5)
            body_height -| 3
        else
            body_height -| 1;
        preview_total = full_inline.items.len;
        const truncated_inline = full_inline.items.len > max_inline and max_inline >= 2;
        preview_viewport = if (truncated_inline) max_inline - 1 else @min(full_inline.items.len, max_inline);
        if (preview_viewport == 0 and wl.focus == .preview) wl.focus = .list;
        const max_preview_scroll = preview_total -| preview_viewport;
        if (wl.preview_scroll > max_preview_scroll) wl.preview_scroll = max_preview_scroll;

        const shown_inline_len: usize = @min(full_inline.items.len -| wl.preview_scroll, preview_viewport);
        const sel_block_rows: usize = 1 + shown_inline_len + (if (truncated_inline) @as(usize, 1) else 0);

        if (mark.top_key) |key| {
            for (choices, 0..) |item, idx| {
                if (std.mem.eql(u8, item.id, key)) {
                    mark.top = idx;
                    break;
                }
            }
        }
        if (sel_idx < mark.top) mark.top = sel_idx;
        if (sel_idx >= mark.top) {
            const rows_needed = (sel_idx - mark.top) + sel_block_rows;
            if (rows_needed > body_height) {
                mark.top += rows_needed - body_height;
            }
        }
        mark.top = @min(mark.top, sel_idx);
        try mark.anchor(allocator, if (mark.top < choices.len) choices[mark.top].id else null);

        var row_cursor: usize = 0;
        var idx: usize = mark.top;
        while (idx < choices.len and row_cursor < body_height) : (idx += 1) {
            const entry = choices[idx];
            const focused = idx == sel_idx;
            const reverse_row = focused and wl.focus == .list;
            const status = recentStatus(entry);
            const age = try formatRelativeAge(tmp, entry.recent_ms, wall_ms);
            const trailing = if (focused) "" else if (age.len > 0) age else status.label;
            const primary = try formatRecentPrimaryRow(tmp, entry, status, focused, reverse_row, color, trailing);
            const rendered_primary = try padStyledCell(allocator, primary, cols, if (reverse_row) selected_row_style else "", color);
            allocator.free(output[header + row_cursor]);
            output[header + row_cursor] = rendered_primary;
            if (wl.input_mode == .none) {
                try hits.append(allocator, .{
                    .row = header + row_cursor,
                    .start_col = 0,
                    .end_col = cols,
                    .action = .{ .select_work_index = idx },
                });
            }
            row_cursor += 1;
            visible_entries += 1;

            if (focused) {
                preview_start_row = header + row_cursor;
                preview_start_col = 0;
                preview_end_col = cols;
                const slice_start = @min(wl.preview_scroll, full_inline.items.len);
                const slice_end = @min(slice_start + shown_inline_len, full_inline.items.len);
                for (full_inline.items[slice_start..slice_end]) |line| {
                    if (row_cursor >= body_height) break;
                    allocator.free(output[header + row_cursor]);
                    output[header + row_cursor] = try padOrClipRow(allocator, line, cols);
                    if (wl.input_mode == .none) {
                        try hits.append(allocator, .{
                            .row = header + row_cursor,
                            .start_col = 0,
                            .end_col = cols,
                            .action = .focus_preview,
                        });
                    }
                    row_cursor += 1;
                }
                if (truncated_inline and row_cursor < body_height) {
                    const cue = (try formatPreviewOverflowLine(
                        tmp,
                        wl.preview_scroll,
                        preview_viewport,
                        preview_total,
                        cols,
                        wl.focus == .preview,
                        color,
                        "    │ ",
                    )) orelse "";
                    allocator.free(output[header + row_cursor]);
                    output[header + row_cursor] = try padOrClipRow(allocator, cue, cols);
                    if (wl.input_mode == .none) {
                        try hits.append(allocator, .{
                            .row = header + row_cursor,
                            .start_col = 0,
                            .end_col = cols,
                            .action = .focus_preview,
                        });
                    }
                    row_cursor += 1;
                }
                preview_end_row = header + row_cursor;
            }
        }
    }

    if (rows > 1) {
        const subhead = if (choices.len == 0)
            " Outcomes · read only"
        else if (wl.focus == .preview and preview_total > 0) blk: {
            const first = @min(wl.preview_scroll + 1, preview_total);
            const last = @min(wl.preview_scroll + @max(preview_viewport, 1), preview_total);
            break :blk try std.fmt.allocPrint(tmp, " {d} recent outcome{s} · Output focused (lines {d}-{d}/{d})", .{
                choices.len,
                if (choices.len == 1) "" else "s",
                first,
                last,
                preview_total,
            });
        } else if (preview_total > preview_viewport and preview_viewport > 0)
            try std.fmt.allocPrint(tmp, " {d} recent outcome{s} · read only · Tab/→ scroll output ({d} lines)", .{
                choices.len,
                if (choices.len == 1) "" else "s",
                preview_total,
            })
        else
            try std.fmt.allocPrint(tmp, " {d} recent outcome{s} · read only", .{
                choices.len,
                if (choices.len == 1) "" else "s",
            });
        const sub_style = if (!color) "" else if (wl.focus == .preview) pal.entity else pal.muted;
        try writeWorkRow(allocator, output, 1, subhead, cols, sub_style);
    }

    if (footer_rows >= 2) {
        if (wl.status_banner) |banner| {
            if (banner.len > 0) {
                const toast = try std.fmt.allocPrint(tmp, " {s}", .{banner});
                try writeWorkRow(allocator, output, rows - 2, toast, cols, if (color) pal.muted else "");
            } else {
                const rule = try makeRuleRow(allocator, cols, color);
                allocator.free(output[rows - 2]);
                output[rows - 2] = rule;
            }
        } else {
            const rule = try makeRuleRow(allocator, cols, color);
            allocator.free(output[rows - 2]);
            output[rows - 2] = rule;
        }
    }
    if (footer_rows >= 1) {
        const footer_text = if (choices.len == 0)
            " [/] Tab · Esc Close"
        else if (wl.focus == .preview)
            " j/k Scroll · ←/Tab List · Enter Full · y Copy · [/] Tab · Esc Back"
        else if (preview_viewport > 0)
            " j/k Browse · Tab/→ Output · Enter Full · y Copy · [/] Tab · Esc Close"
        else
            " j/k Browse · Enter Full · y Copy · [/] Tab · Esc Close";
        try writeWorkRow(allocator, output, rows - 1, footer_text, cols, if (color) pal.inline_code else "");
    }

    return .{
        .rows = output,
        .hits = try hits.toOwnedSlice(allocator),
        .cursor_row = null,
        .cursor_col = null,
        .total_content_lines = choices.len,
        .viewport_content_lines = visible_entries,
        .preview_total_lines = preview_total,
        .preview_viewport_lines = preview_viewport,
        .preview_start_row = preview_start_row,
        .preview_end_row = preview_end_row,
        .preview_start_col = preview_start_col,
        .preview_end_col = preview_end_col,
    };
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
) Allocator.Error!RenderedOverlay {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const choices = try buildWorkChoices(tmp, projection, wl.tab);
    const mark = wl.mark();
    const selected = selectedChoice(choices, mark.*);
    if (selected) |index| {
        if (mark.selected == null or !std.mem.eql(u8, mark.selected.?, choices[index].id)) {
            try mark.select(allocator, choices[index].id);
            wl.preview_scroll = 0;
        }
    }
    if (wl.tab == .recent) {
        return renderRecentWorkOverlay(allocator, tmp, projection, wl, roots, choices, selected, rows, cols, color, spaces);
    }

    const counts = countWorkTabs(projection);
    const choice: ?store_mod.WorkEntry = if (selected) |index| choices[index] else null;
    if (choice == null) {
        wl.focus = .list;
        wl.preview_scroll = 0;
    }

    const maybe_split = workSplitWidth(cols, rows);
    const wide = maybe_split != null;
    const divider_width: usize = 3;
    const footer_rows: usize = if (rows >= 6) 2 else if (rows >= 5) 1 else 0;
    const header: usize = 3;
    const body_end = rows -| footer_rows;
    const dock: usize = if (wide or rows < 14 or choice == null) 0 else @min(9, rows -| 10);
    const left_width = maybe_split orelse cols;
    const preview_width = if (wide) cols -| (left_width + divider_width) else cols -| 2;
    const list_end = body_end -| dock;
    const list_height = list_end -| header;

    if (mark.top_key) |key| {
        for (choices, 0..) |item, index| {
            if (std.mem.eql(u8, item.id, key)) {
                mark.top = index;
                break;
            }
        }
    }
    mark.top = @min(mark.top, choices.len -| list_height);
    if (selected) |index| {
        if (index < mark.top) mark.top = index;
        if (list_height > 0 and index >= mark.top + list_height) mark.top = index + 1 - list_height;
    }
    try mark.anchor(allocator, if (mark.top < choices.len) choices[mark.top].id else null);

    const output = try allocator.alloc([]u8, rows);
    var initialized: usize = 0;
    errdefer {
        for (output[0..initialized]) |row| allocator.free(row);
        allocator.free(output);
    }
    for (output) |*row| {
        row.* = try allocator.dupe(u8, "");
        initialized += 1;
    }
    var hits: std.ArrayList(OverlayHitRegion) = .empty;
    errdefer hits.deinit(allocator);

    if (rows > 0) {
        try renderWorkHeaderBar(allocator, tmp, output, &hits, .now, counts, cols, color, wl.input_mode == .none);
    }
    var cursor_col: ?usize = null;
    var cursor_row: ?usize = null;
    if (rows >= header) {
        const rule = try makeRuleRow(allocator, cols, color);
        allocator.free(output[2]);
        output[2] = rule;
    }

    const wall_ms = wl.wall_ms orelse projection.captured_at_ms;
    const preview: ActivePreview = if ((wide or dock > 0) and choice != null)
        try buildActivePreviewRows(tmp, choice.?, roots, spaces, wall_ms, preview_width, color)
    else
        .{};

    const preview_total = preview.rows.items.len;
    const avail_preview_rows: usize = if (wide) list_height else if (dock > 0) dock -| 1 else 0;
    const has_overflow = preview_total > avail_preview_rows and avail_preview_rows >= 3;
    const preview_viewport: usize = if (has_overflow) avail_preview_rows - 1 else avail_preview_rows;
    if (preview_viewport == 0 and wl.focus == .preview) wl.focus = .list;
    const max_preview_scroll = preview_total -| preview_viewport;
    if (wl.preview_scroll > max_preview_scroll) wl.preview_scroll = max_preview_scroll;

    const preview_start_row: usize = if (wide) header else if (dock > 0) list_end + 1 else 0;
    const preview_end_row: usize = if (wide) header + list_height else if (dock > 0) list_end + dock else 0;
    const preview_start_col: usize = if (wide) left_width + divider_width else 0;
    const preview_end_col: usize = if (wide or dock > 0) cols else 0;

    const overflow_cue = if (has_overflow)
        try formatPreviewOverflowLine(tmp, wl.preview_scroll, preview_viewport, preview_total, preview_width, wl.focus == .preview, color, if (wide) "" else " ")
    else
        null;

    if (rows > 1) {
        var sub_buf: std.ArrayList(u8) = .empty;
        if (projection.need_you == 0) {
            try sub_buf.appendSlice(tmp, " Nothing needs you.");
        } else {
            try sub_buf.print(tmp, " {d} need you", .{projection.need_you});
        }
        if (projection.ambient > 0) {
            try sub_buf.print(tmp, " · {d} in background", .{projection.ambient});
        }
        if (wl.focus == .preview and preview_total > 0) {
            const first = @min(wl.preview_scroll + 1, preview_total);
            const last = @min(wl.preview_scroll + @max(preview_viewport, 1), preview_total);
            try sub_buf.print(tmp, " · Preview focused ({d}-{d}/{d})", .{ first, last, preview_total });
        } else if (has_overflow) {
            try sub_buf.appendSlice(tmp, " · Tab/→ scroll preview");
        }
        const sub_style = if (!color) "" else if (wl.focus == .preview) pal.entity else pal.muted;
        try writeWorkRow(allocator, output, 1, sub_buf.items, cols, sub_style);
    }

    const divider_color = if (wl.focus == .preview) pal.entity else pal.guide;
    const divider = if (color) try std.fmt.allocPrint(tmp, "{s} │ {s}", .{ divider_color, ansi_reset }) else " │ ";

    for (0..list_height) |offset| {
        const index = mark.top + offset;
        const item: ?store_mod.WorkEntry = if (index < choices.len) choices[index] else null;
        const focused = selected != null and selected.? == index;
        const reverse_row = focused and wl.focus == .list;
        const left = if (item) |entry| blk: {
            const indicator = if (focused) "›" else " ";
            if (entry.armed() or entry.overdue_ms != null) {
                const detail = (try side_rail.subtitle(tmp, entry, wall_ms)) orelse "";
                break :blk try std.fmt.allocPrint(tmp, " {s} {s} #{d} {s} · {s}", .{
                    indicator, side_rail.glyph(entry), entry.numeric_id, try store_mod.sanitizePublicText(tmp, detail), entry.title,
                });
            }
            const show_scope = roots.len > 1 or spaces.catalog.findByPath(entry.target_root) != null or isAssistantDirTarget(entry.target_root, spaces);
            const scope = if (show_scope) try recentScopeTag(tmp, entry, roots, spaces) else "";
            break :blk try std.fmt.allocPrint(tmp, " {s} {s} #{d} {s}{s}{s}", .{
                indicator,   workStatus(entry), entry.numeric_id, scope,
                if (scope.len > 0) " · " else "",
                entry.title,
            });
        } else if (offset == 0 and choices.len == 0) " All clear" else "";

        const left_styled_raw = if (!color)
            left
        else if (reverse_row)
            try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ pal.bold, left, pal.normal_weight })
        else if (focused)
            try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ pal.bold, left, ansi_reset })
        else if (item != null and item.?.obligation == .answer)
            try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ pal.number, left, ansi_reset })
        else
            left;

        if (wide) {
            const left_cell = try padStyledCell(tmp, left_styled_raw, left_width, if (reverse_row) selected_row_style else "", color);
            const right_raw: []const u8 = if (has_overflow and offset == preview_viewport)
                (overflow_cue orelse "")
            else if (offset < preview_viewport and wl.preview_scroll + offset < preview.rows.items.len)
                preview.rows.items[wl.preview_scroll + offset]
            else
                "";
            const right_cell = try padOrClipRow(tmp, right_raw, preview_width);
            const combined = try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ left_cell, divider, right_cell });
            allocator.free(output[header + offset]);
            output[header + offset] = try padOrClipRow(allocator, combined, cols);
        } else {
            allocator.free(output[header + offset]);
            output[header + offset] = try padStyledCell(allocator, left_styled_raw, cols, if (reverse_row) selected_row_style else "", color);
        }

        if (item != null and wl.input_mode == .none) try hits.append(allocator, .{
            .row = header + offset,
            .start_col = 0,
            .end_col = left_width,
            .action = .{ .select_work_index = index },
        });
        if (wide and wl.input_mode == .none and preview_start_col < cols) {
            var added_choice_hit = false;
            if (choice) |active_entry| {
                if (active_entry.actions.answer and offset < preview_viewport and wl.preview_scroll + offset < preview.choice_owners.items.len) {
                    if (preview.choice_owners.items[wl.preview_scroll + offset]) |opt_idx| {
                        try hits.append(allocator, .{
                            .row = header + offset,
                            .start_col = preview_start_col,
                            .end_col = cols,
                            .action = .{ .pick_choice = .{ .index = opt_idx, .guard = active_entry.guard } },
                        });
                        added_choice_hit = true;
                    }
                }
            }
            if (!added_choice_hit) {
                try hits.append(allocator, .{
                    .row = header + offset,
                    .start_col = preview_start_col,
                    .end_col = cols,
                    .action = .focus_preview,
                });
            }
        }
    }

    if (dock > 0) {
        const dock_rule = if (color and wl.focus == .preview) blk: {
            var rbuf: std.ArrayList(u8) = .empty;
            try rbuf.appendSlice(allocator, pal.entity);
            for (0..cols) |_| try rbuf.appendSlice(allocator, "─");
            try rbuf.appendSlice(allocator, ansi_reset);
            break :blk try rbuf.toOwnedSlice(allocator);
        } else try makeRuleRow(allocator, cols, color);
        allocator.free(output[list_end]);
        output[list_end] = dock_rule;

        const dock_body = dock -| 1;
        for (0..dock_body) |offset| {
            const target_row = list_end + offset + 1;
            const line_raw: []const u8 = if (has_overflow and offset == preview_viewport)
                (overflow_cue orelse "")
            else if (offset < preview_viewport and wl.preview_scroll + offset < preview.rows.items.len)
                try std.fmt.allocPrint(tmp, " {s}", .{preview.rows.items[wl.preview_scroll + offset]})
            else
                "";
            allocator.free(output[target_row]);
            output[target_row] = try padOrClipRow(allocator, line_raw, cols);

            if (wl.input_mode == .none) {
                var added_choice_hit = false;
                if (choice) |active_entry| {
                    if (active_entry.actions.answer and offset < preview_viewport and wl.preview_scroll + offset < preview.choice_owners.items.len) {
                        if (preview.choice_owners.items[wl.preview_scroll + offset]) |opt_idx| {
                            try hits.append(allocator, .{
                                .row = target_row,
                                .start_col = 0,
                                .end_col = cols,
                                .action = .{ .pick_choice = .{ .index = opt_idx, .guard = active_entry.guard } },
                            });
                            added_choice_hit = true;
                        }
                    }
                }
                if (!added_choice_hit) {
                    try hits.append(allocator, .{
                        .row = target_row,
                        .start_col = 0,
                        .end_col = cols,
                        .action = .focus_preview,
                    });
                }
            }
        }
    }

    if (footer_rows >= 2) {
        const banner = wl.status_banner orelse "";
        const show_undo = can_undo and wl.input_mode == .none;
        if (banner.len > 0 or show_undo) {
            const toast = if (banner.len > 0 and show_undo)
                try std.fmt.allocPrint(tmp, " {s} · u Undo", .{banner})
            else if (banner.len > 0)
                try std.fmt.allocPrint(tmp, " {s}", .{banner})
            else
                " u Undo";
            try writeWorkRow(allocator, output, rows - 2, toast, cols, if (color) pal.muted else "");
        } else {
            const rule = try makeRuleRow(allocator, cols, color);
            allocator.free(output[rows - 2]);
            output[rows - 2] = rule;
        }
    }
    if (footer_rows >= 1) {
        if (wl.input_mode != .none) {
            const label = try std.fmt.allocPrint(tmp, " {s} {s}: ", .{ if (wl.input_mode == .answer) "Answer" else "Steer", wl.target_label orelse "" });
            const laid = try inputLine(tmp, label, wl.input_buf.items, wl.input_cursor, cols);
            try writeWorkRow(allocator, output, rows - 1, laid.text, cols, "");
            cursor_row = rows;
            cursor_col = laid.cursor_col;
        } else {
            const actions = if (choice) |entry| entry.actions else store_mod.WorkActions{};
            const choice_count = if (choice) |entry| entry.question_choices.len else 0;
            const tail = if (wl.focus == .preview)
                "j/k Scroll · ←/Tab List · Enter Open · y Copy · [/] Tab · Esc"
            else if (preview_viewport > 0)
                "Enter Open · Tab Preview · y Copy · [/] Tab · Esc"
            else
                "Enter Open · y Copy · [/] Tab · Esc";
            const footer = try workActionLineWithChoices(tmp, actions, choice_count, tail);
            try writeWorkRow(allocator, output, rows - 1, footer, cols, if (color) pal.inline_code else "");
        }
    }

    return .{
        .rows = output,
        .hits = try hits.toOwnedSlice(allocator),
        .cursor_row = cursor_row,
        .cursor_col = cursor_col,
        .total_content_lines = choices.len,
        .viewport_content_lines = list_height,
        .preview_total_lines = preview_total,
        .preview_viewport_lines = preview_viewport,
        .preview_start_row = preview_start_row,
        .preview_end_row = preview_end_row,
        .preview_start_col = preview_start_col,
        .preview_end_col = preview_end_col,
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
        .layout = .codeshape,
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
            try appendLabeledCodeShapedProse(allocator, tmp, lines, "Goal", safe_goal, safe_cols, color);
        }
        if (packet.context) |context| {
            const safe_ctx = try store_mod.sanitizePublicText(tmp, context);
            if (safe_ctx.len > 0) {
                try appendLabeledCodeShapedProse(allocator, tmp, lines, "Context", safe_ctx, safe_cols, color);
            }
        }
        for (packet.refs) |ref| {
            try appendInspectorStyledLiteral(allocator, lines, "Ref", try store_mod.sanitizePublicText(tmp, ref), safe_cols, color);
        }
        const stop_text = if (packet.stop_condition.len == 0) "Not set" else try store_mod.sanitizePublicText(tmp, packet.stop_condition);
        if (packet.stop_condition.len == 0) {
            try appendInspectorStyledLiteral(allocator, lines, "Stop condition", stop_text, safe_cols, color);
        } else {
            try appendLabeledCodeShapedProse(allocator, tmp, lines, "Stop condition", stop_text, safe_cols, color);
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

fn appendChoiceLines(
    allocator: Allocator,
    tmp: Allocator,
    lines: *std.ArrayList([]u8),
    choices: []const []const u8,
    cols: usize,
    color: bool,
    line_map: ?*[store_mod.max_question_choices]?usize,
) Allocator.Error!void {
    const inner_width = @max(@as(usize, 1), cols -| 2);
    for (choices, 0..) |choice, idx| {
        if (line_map) |map| {
            if (idx < store_mod.max_question_choices) map[idx] = lines.items.len;
        }
        const numbered = try std.fmt.allocPrint(tmp, "{d}. {s}", .{ idx + 1, choice });
        const wrapped = try codeshape.formatLiteral(allocator, numbered, inner_width);
        defer codeshape.freeRows(allocator, wrapped);
        for (wrapped, 0..) |row, ri| {
            if (color) {
                const body_style = if (ri == 0) pal.number else pal.default_fg;
                try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}│ {s}{s}{s}{s}", .{ pal.guide, ansi_reset, body_style, row, ansi_reset }));
            } else {
                try lines.append(allocator, try std.fmt.allocPrint(allocator, "│ {s}", .{row}));
            }
        }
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
    var choice_line_map: [store_mod.max_question_choices]?usize = @splat(null);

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
                const label = try std.fmt.allocPrint(allocator, "[rev {d}] {s}", .{ event.rev, event.text });
                defer allocator.free(label);
                try appendInspectorLiteral(allocator, &lines, label, safe_cols);
            }
            if (!found) try appendInspectorLiteral(allocator, &lines, "No separate evidence recorded.", safe_cols);
        } else {
            try appendWorkflowDetails(allocator, tmp, &lines, tp.work_entry, tp.wall_ms, tr, safe_cols, color);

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
                        "│ ",
                        pal.guide ++ "│ " ++ ansi_reset,
                    );
                    if (ev.kind == .question and ev.choices.len > 0) {
                        const is_active = tr.state == .needs_you and tp.work_entry != null and tp.work_entry.?.actions.answer and !tp.work_read_only and tp.input_mode == .none and (ev_idx + 1 == tp.work_entry.?.guard.decision_seq);
                        try appendChoiceLines(allocator, tmp, &lines, ev.choices, safe_cols, color, if (is_active) &choice_line_map else null);
                    }
                    try lines.append(allocator, try allocator.dupe(u8, ""));
                } else {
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
                    "│ ",
                    pal.guide ++ "│ " ++ ansi_reset,
                );
                if (tr.question_choices.len > 0) {
                    const is_active = tr.state == .needs_you and tp.work_entry != null and tp.work_entry.?.actions.answer and !tp.work_read_only and tp.input_mode == .none;
                    try appendChoiceLines(allocator, tmp, &lines, tr.question_choices, safe_cols, color, if (is_active) &choice_line_map else null);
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
                if (!tp.evidence_view and entry.question_choices.len > 0) {
                    for (choice_line_map[0..@min(entry.question_choices.len, store_mod.max_question_choices)], 0..) |maybe_line, opt_idx| {
                        if (maybe_line == l_idx) {
                            try hits.append(allocator, .{
                                .row = body_start + off,
                                .start_col = 0,
                                .end_col = safe_cols,
                                .action = .{ .pick_choice = .{ .index = opt_idx, .guard = entry.guard } },
                            });
                            break;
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
    const rendered = try renderTranscriptPeekOverlay(allocator, tr, &tp, 16, 60, true, .{});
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
                const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 10, cols, color, .{});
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
    const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 10, 28, false, .{});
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
        const transcript = try renderTranscriptPeekOverlay(allocator, tr, &tp, 22, cols, false, .{});
        defer transcript.deinit(allocator);
        try std.testing.expectEqualStrings("Evidence · rev 0 · gen 1 · 3 refs", transcript.rows[3]);

        tp.evidence_view = true;
        tp.scroll_top = 0;
        tp.follow_bottom = false;
        const evidence = try renderTranscriptPeekOverlay(allocator, tr, &tp, 22, cols, false, .{});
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
            const rendered = try renderWorkLenses(allocator, projection, &state, roots, 26, cols, color, false, .{});
            defer rendered.deinit(allocator);
            for (rendered.rows) |row| try std.testing.expect(codeshape.displayWidth(row) <= cols);
            try std.testing.expect(std.mem.indexOf(u8, rendered.rows[3], "Answer #1") != null);
            const preview_row: usize = if (cols < 88) 17 else 4;
            const preview_plain = try codeshape.stripAnsi(allocator, rendered.rows[preview_row]);
            defer allocator.free(preview_plain);
            try std.testing.expect(std.mem.indexOf(u8, preview_plain, "Keep v1 opt-in?") != null);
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

    const wide_first = try renderWorkLenses(allocator, projection, &wl, roots, 24, 112, true, false, .{});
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
        if (std.mem.indexOf(u8, plain, " │ ") != null) saw_split_divider = true;
        if (std.mem.indexOf(u8, plain, "✕") != null) saw_failed_glyph = true;
        if (std.mem.indexOf(u8, plain, "✓") != null) saw_done_glyph = true;
        if (std.mem.indexOf(u8, plain, "⊘") != null) saw_canceled_glyph = true;
        if (std.mem.indexOf(u8, plain, "│   because the staging lock") != null) saw_failed_preview_clause = true;
    }
    try std.testing.expect(saw_split_divider);
    try std.testing.expect(saw_failed_glyph);
    try std.testing.expect(saw_done_glyph);
    try std.testing.expect(saw_canceled_glyph);
    try std.testing.expect(saw_failed_preview_clause);

    try wl.mark().select(allocator, done_job.id);
    const wide_second = try renderWorkLenses(allocator, projection, &wl, roots, 24, 112, true, false, .{});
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
        if (std.mem.indexOf(u8, plain, "│   because replay needs") != null) saw_indented_because = true;
    }
    try std.testing.expect(saw_summary_bold);
    try std.testing.expect(!saw_raw_asterisks);
    try std.testing.expect(saw_indented_because);

    const narrow = try renderWorkLenses(allocator, projection, &wl, roots, 24, 64, false, false, .{});
    defer narrow.deinit(allocator);

    var saw_inline_preview = false;
    var saw_other_entry = false;
    var saw_wide_split = false;
    for (narrow.rows) |row| {
        try std.testing.expect(codeshape.displayWidth(row) <= 64);
        if (std.mem.indexOf(u8, row, "    │   because replay needs") != null) saw_inline_preview = true;
        if (std.mem.indexOf(u8, row, "Migrate staging schema") != null) saw_other_entry = true;
        if (std.mem.indexOf(u8, row, " │ ") != null and !std.mem.startsWith(u8, row, "    │ ")) saw_wide_split = true;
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
        const rendered = try renderWorkLenses(allocator, empty_proj, &wl_empty, &.{}, 18, 100, false, false, .{});
        defer rendered.deinit(allocator);
        var saw_empty = false;
        for (rendered.rows) |row| {
            try std.testing.expect(std.mem.indexOfScalar(u8, row, 0x1b) == null);
            if (std.mem.indexOf(u8, row, "No recent outcomes yet.") != null) saw_empty = true;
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
        const rendered = try renderWorkLenses(allocator, projection, &wl, roots, 20, cols, false, false, .{});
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

        const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 34, 84, color, .{});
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
    const list_overlay = try renderWorkLenses(allocator, proj, &wl, &.{}, 18, 100, false, false, .{});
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
    const peek_overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 20, 80, false, .{});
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
    const ro_overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 20, 80, false, .{});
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
        const rendered = try renderWorkLenses(allocator, proj, &wl, &.{}, 14, 88, true, false, .{});
        defer rendered.deinit(allocator);

        for (rendered.rows) |row| {
            try std.testing.expect(std.mem.indexOf(u8, row, "\x1b[48;2;") == null);
            try std.testing.expect(codeshape.displayWidth(row) <= 88);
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

        const plain_body = try codeshape.stripAnsi(allocator, rendered.rows[3]);
        defer allocator.free(plain_body);
        try std.testing.expect(std.mem.indexOf(u8, plain_body, " │ ") != null);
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

    const narrow = try renderWorkLenses(allocator, proj, &wl, &.{}, 20, 64, true, false, .{});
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
    const done_overlay = try renderTranscriptPeekOverlay(allocator, done_tr, &done_tp, 14, 80, false, .{});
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
    const run_overlay = try renderTranscriptPeekOverlay(allocator, run_tr, &run_tp, 14, 80, false, .{});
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
        const wake_overlay = try renderTranscriptPeekOverlay(allocator, wake_tr, &wake_tp, 14, cols, false, .{});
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
