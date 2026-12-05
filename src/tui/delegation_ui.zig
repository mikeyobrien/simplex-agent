const std = @import("std");
const codeshape = @import("../codeshape/codeshape.zig");
const store_mod = @import("../orchestrator/store.zig");

const Allocator = std.mem.Allocator;
const JobState = store_mod.JobState;
const RequestSummary = store_mod.RequestSummary;
const Store = store_mod.Store;
const SummarySnapshot = store_mod.SummarySnapshot;
const TranscriptSnapshot = store_mod.TranscriptSnapshot;
const pal = codeshape.palette;

pub const link_start_bytes = "\u{E000}";
pub const link_end_bytes = "\u{E001}";
pub const unavail_start_bytes = "\u{E002}";
pub const unavail_end_bytes = "\u{E003}";

const focused_link_style = "\x1b[7;1m";
const ansi_reset = "\x1b[0m";
const selected_row_bg = "\x1b[48;2;28;44;62m";
const header_bar_bg = "\x1b[48;2;22;30;38m";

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

pub const WorkListItem = struct {
    id: []u8,
    numeric_id: u64,
    is_child: bool,
    parent_id: ?[]u8 = null,
    expandable: bool = false,
    expanded: bool = false,
    state: JobState,

    pub fn deinit(self: WorkListItem, allocator: Allocator) void {
        allocator.free(self.id);
        if (self.parent_id) |p| allocator.free(p);
    }
};

pub const OverlayHitAction = union(enum) {
    none,
    back,
    open_job: []u8,
    select_work_index: usize,
    start_steer,
    start_answer,
    mark_handled,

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

pub const WorkListState = struct {
    selected_index: usize = 0,
    scroll_top: usize = 0,
    expanded_ids: std.ArrayList([]u8) = .empty,
    input_mode: OverlayInputMode = .none,
    input_buf: std.ArrayList(u8) = .empty,
    target_id: ?[]u8 = null,
    target_label: ?[]u8 = null,
    status_banner: ?[]u8 = null,
    return_anchor: ChatReturnAnchor = .{},

    pub fn deinit(self: *WorkListState, allocator: Allocator) void {
        for (self.expanded_ids.items) |id| allocator.free(id);
        self.expanded_ids.deinit(allocator);
        self.input_buf.deinit(allocator);
        if (self.target_id) |t| allocator.free(t);
        if (self.target_label) |l| allocator.free(l);
        if (self.status_banner) |b| allocator.free(b);
    }

    pub fn isExpanded(self: *const WorkListState, id: []const u8) bool {
        for (self.expanded_ids.items) |item| {
            if (std.mem.eql(u8, item, id)) return true;
        }
        return false;
    }

    pub fn toggleExpanded(self: *WorkListState, allocator: Allocator, id: []const u8) Allocator.Error!void {
        for (self.expanded_ids.items, 0..) |item, idx| {
            if (std.mem.eql(u8, item, id)) {
                allocator.free(self.expanded_ids.orderedRemove(idx));
                return;
            }
        }
        try self.expanded_ids.append(allocator, try allocator.dupe(u8, id));
    }

    pub fn setStatusBanner(self: *WorkListState, allocator: Allocator, text: []const u8) Allocator.Error!void {
        const copy = try allocator.dupe(u8, text);
        if (self.status_banner) |old| allocator.free(old);
        self.status_banner = copy;
    }

    pub fn cancelInput(self: *WorkListState, allocator: Allocator) void {
        self.input_mode = .none;
        self.input_buf.clearRetainingCapacity();
        if (self.target_id) |t| allocator.free(t);
        self.target_id = null;
        if (self.target_label) |l| allocator.free(l);
        self.target_label = null;
    }
};

pub const TranscriptPeekState = struct {
    delegation_id: []u8,
    return_anchor: ChatReturnAnchor = .{},
    scroll_top: usize = 0,
    follow_bottom: bool = true,
    initialized_scroll: bool = false,
    input_mode: OverlayInputMode = .none,
    input_buf: std.ArrayList(u8) = .empty,
    status_banner: ?[]u8 = null,

    pub fn deinit(self: *TranscriptPeekState, allocator: Allocator) void {
        allocator.free(self.delegation_id);
        self.input_buf.deinit(allocator);
        if (self.status_banner) |b| allocator.free(b);
    }

    pub fn setStatusBanner(self: *TranscriptPeekState, allocator: Allocator, text: []const u8) Allocator.Error!void {
        const copy = try allocator.dupe(u8, text);
        if (self.status_banner) |old| allocator.free(old);
        self.status_banner = copy;
    }

    pub fn cancelInput(self: *TranscriptPeekState) void {
        self.input_mode = .none;
        self.input_buf.clearRetainingCapacity();
    }
};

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

fn matchFenceMarker(trimmed: []const u8) ?struct { char: u8, len: usize } {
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
        const seq = codeshape.utf8SequenceLen(plain_in[pi]);
        const end = @min(pi + seq, plain_in.len);
        const w = codeshape.displayWidth(plain_in[pi..end]);
        try out_plain.appendSlice(allocator, plain_in[pi..end]);
        col += w;
        pi = end;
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

pub fn formatElapsedShort(buf: []u8, elapsed_ms: i64) []const u8 {
    if (elapsed_ms <= 0) return "";
    const secs: u64 = @intCast(@divTrunc(elapsed_ms, 1000));
    if (secs < 60) return std.fmt.bufPrint(buf, "{d}s", .{secs}) catch "";
    const mins = secs / 60;
    if (mins < 60) return std.fmt.bufPrint(buf, "{d}m", .{mins}) catch "";
    const hours = mins / 60;
    if (hours < 48) return std.fmt.bufPrint(buf, "{d}h", .{hours}) catch "";
    const days = hours / 24;
    return std.fmt.bufPrint(buf, "{d}d", .{days}) catch "";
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
        .waiting, .queued, .handled => pal.muted,
    };
}

fn truncateToCols(allocator: Allocator, text: []const u8, max_cols: usize) Allocator.Error![]u8 {
    if (max_cols == 0) return allocator.dupe(u8, "");
    if (codeshape.displayWidth(text) <= max_cols) return allocator.dupe(u8, text);
    if (max_cols == 1) return allocator.dupe(u8, "…");
    const end = codeshape.nextColumnEnd(text, max_cols - 1);
    return std.fmt.allocPrint(allocator, "{s}…", .{text[0..end]});
}

fn styleWorkRowParts(
    allocator: Allocator,
    prefix: []const u8,
    primary: []const u8,
    primary_state: JobState,
    secondary: ?[]const u8,
    ticker: ?[]const u8,
    color: bool,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (color) try out.appendSlice(allocator, pal.muted);
    try out.appendSlice(allocator, prefix);
    if (color) try out.appendSlice(allocator, stateColor(primary_state));
    if (color and primary_state == .needs_you) try out.appendSlice(allocator, pal.bold);
    try out.appendSlice(allocator, primary);
    if (color) try out.appendSlice(allocator, ansi_reset);

    if (secondary) |sec| {
        if (color) try out.appendSlice(allocator, pal.muted);
        try out.appendSlice(allocator, " · ");
        if (color) try out.appendSlice(allocator, pal.default_fg);
        try out.appendSlice(allocator, sec);
        if (color) try out.appendSlice(allocator, ansi_reset);
    }

    if (ticker) |tk| {
        if (color) try out.appendSlice(allocator, pal.guide);
        try out.appendSlice(allocator, " │ ");
        if (color) try out.appendSlice(allocator, pal.muted);
        try out.appendSlice(allocator, tk);
        if (color) try out.appendSlice(allocator, ansi_reset);
    }

    if (color) try out.appendSlice(allocator, pal.muted);
    try out.appendSlice(allocator, " ›");
    if (color) try out.appendSlice(allocator, ansi_reset);
    return try out.toOwnedSlice(allocator);
}

fn isUserVisibleWorkBarState(state: JobState) bool {
    return switch (state) {
        .needs_you, .running, .waiting, .queued => true,
        .ready, .failed, .paused, .contact_lost, .handled => false,
    };
}

pub fn formatWorkRow(
    allocator: Allocator,
    snap: SummarySnapshot,
    width: usize,
    color: bool,
    now_ms: i64,
    ticker_index: usize,
    typing_paused: bool,
) Allocator.Error!?[]u8 {
    if (width == 0) return null;

    var visible_total: usize = 0;
    var single_req: ?store_mod.RequestSummary = null;
    for (snap.requests) |req| {
        if (!isUserVisibleWorkBarState(req.effective_state)) continue;
        visible_total += 1;
        if (visible_total == 1) single_req = req;
    }
    if (visible_total == 0) return null;

    if (visible_total == 1) {
        const req = single_req.?;
        var dur_buf: [24]u8 = undefined;
        var state_buf: [48]u8 = undefined;
        const state_str = if (req.effective_state == .running and req.started_at_ms != null) blk: {
            const dur = formatElapsedShort(&dur_buf, now_ms - req.started_at_ms.?);
            if (dur.len > 0) {
                break :blk std.fmt.bufPrint(&state_buf, "running {s}", .{dur}) catch "running";
            }
            break :blk "running";
        } else if (req.effective_state == .needs_you)
            "need you"
        else
            req.effective_state.shortLabel();

        const fixed_cols = codeshape.displayWidth("Work · ") + codeshape.displayWidth(" · ") + codeshape.displayWidth(state_str) + codeshape.displayWidth(" ›");
        if (width >= fixed_cols + 6) {
            const title_room = width - fixed_cols;
            const shown_title = try truncateToCols(allocator, req.title, title_room);
            defer allocator.free(shown_title);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            if (color) try out.appendSlice(allocator, pal.muted);
            try out.appendSlice(allocator, "Work · ");
            if (color) try out.appendSlice(allocator, pal.default_fg);
            try out.appendSlice(allocator, shown_title);
            if (color) try out.appendSlice(allocator, pal.muted);
            try out.appendSlice(allocator, " · ");
            if (color) try out.appendSlice(allocator, stateColor(req.effective_state));
            if (color and req.effective_state == .needs_you) try out.appendSlice(allocator, pal.bold);
            try out.appendSlice(allocator, state_str);
            if (color) try out.appendSlice(allocator, ansi_reset ++ pal.muted);
            try out.appendSlice(allocator, " ›");
            if (color) try out.appendSlice(allocator, ansi_reset);
            return try out.toOwnedSlice(allocator);
        }

        var compact_buf: [64]u8 = undefined;
        const compact_primary = std.fmt.bufPrint(&compact_buf, "1 {s}", .{req.effective_state.shortLabel()}) catch "1";
        if (codeshape.displayWidth("Work · ") + codeshape.displayWidth(compact_primary) + codeshape.displayWidth(" ›") <= width) {
            return try styleWorkRowParts(allocator, "Work · ", compact_primary, req.effective_state, null, null, color);
        }
        return try truncateToCols(allocator, "Work · 1 ›", width);
    }

    const Bucket = struct { count: usize, state: JobState };
    const all_buckets = [_]Bucket{
        .{ .count = snap.counts.needs_you, .state = .needs_you },
        .{ .count = snap.counts.running, .state = .running },
        .{ .count = snap.counts.waiting, .state = .waiting },
        .{ .count = snap.counts.queued, .state = .queued },
    };
    var active: [4]Bucket = undefined;
    var active_len: usize = 0;
    for (all_buckets) |b| {
        if (b.count > 0) {
            active[active_len] = b;
            active_len += 1;
        }
    }
    if (active_len == 0) return null;

    var bucket_bufs: [4][32]u8 = undefined;
    var bucket_labels: [4][]const u8 = undefined;
    for (0..active_len) |idx| {
        bucket_labels[idx] = std.fmt.bufPrint(&bucket_bufs[idx], "{d} {s}", .{ active[idx].count, active[idx].state.shortLabel() }) catch "";
    }

    const prefix_cols = codeshape.displayWidth("Work · ");
    const suffix_cols = codeshape.displayWidth(" ›");
    const sep_cols = codeshape.displayWidth(" · ");

    var fit_count: usize = 0;
    var used_cols: usize = prefix_cols + suffix_cols;
    for (0..active_len) |idx| {
        const extra = (if (fit_count > 0) sep_cols else 0) + codeshape.displayWidth(bucket_labels[idx]);
        if (used_cols + extra <= width) {
            used_cols += extra;
            fit_count += 1;
        } else {
            break;
        }
    }

    if (fit_count == 0) {
        var tiny_buf: [24]u8 = undefined;
        const tiny = std.fmt.bufPrint(&tiny_buf, "Work · {d} ›", .{visible_total}) catch "Work";
        return try truncateToCols(allocator, tiny, width);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (color) try out.appendSlice(allocator, pal.muted);
    try out.appendSlice(allocator, "Work · ");
    for (0..fit_count) |idx| {
        if (idx > 0) {
            if (color) try out.appendSlice(allocator, pal.muted);
            try out.appendSlice(allocator, " · ");
        }
        if (color) {
            try out.appendSlice(allocator, stateColor(active[idx].state));
            if (active[idx].state == .needs_you) try out.appendSlice(allocator, pal.bold);
        }
        try out.appendSlice(allocator, bucket_labels[idx]);
        if (color) try out.appendSlice(allocator, ansi_reset);
    }

    const show_ticker = fit_count == active_len and snap.ticker_items.len > 0 and width >= used_cols + 3 + 18;
    if (show_ticker) {
        const chosen_idx = if (typing_paused) 0 else ticker_index % snap.ticker_items.len;
        const ticker_room = width - used_cols - 3;
        const clipped = try truncateToCols(allocator, snap.ticker_items[chosen_idx], ticker_room);
        defer allocator.free(clipped);
        if (color) try out.appendSlice(allocator, pal.guide);
        try out.appendSlice(allocator, " │ ");
        if (color) try out.appendSlice(allocator, pal.muted);
        try out.appendSlice(allocator, clipped);
        if (color) try out.appendSlice(allocator, ansi_reset);
    }

    if (color) try out.appendSlice(allocator, pal.muted);
    try out.appendSlice(allocator, " ›");
    if (color) try out.appendSlice(allocator, ansi_reset);
    return try out.toOwnedSlice(allocator);
}

pub fn buildWorkListItems(allocator: Allocator, snap: SummarySnapshot, state: *const WorkListState) Allocator.Error![]WorkListItem {
    var items: std.ArrayList(WorkListItem) = .empty;
    errdefer {
        for (items.items) |it| it.deinit(allocator);
        items.deinit(allocator);
    }
    for (snap.requests) |req| {
        const expanded = req.children.len > 0 and state.isExpanded(req.id);
        try items.append(allocator, .{
            .id = try allocator.dupe(u8, req.id),
            .numeric_id = req.numeric_id,
            .is_child = false,
            .expandable = req.children.len > 0,
            .expanded = expanded,
            .state = req.effective_state,
        });
        if (expanded) {
            for (req.children) |child| {
                try items.append(allocator, .{
                    .id = try allocator.dupe(u8, child.id),
                    .numeric_id = child.numeric_id,
                    .is_child = true,
                    .parent_id = try allocator.dupe(u8, req.id),
                    .state = child.state,
                });
            }
        }
    }
    return items.toOwnedSlice(allocator);
}

fn appendRepoLabel(allocator: Allocator, row: *std.ArrayList(u8), root: []const u8) Allocator.Error!void {
    const label = try store_mod.sanitizePublicText(allocator, std.fs.path.basename(root));
    defer allocator.free(label);
    if (label.len > 0) try row.print(allocator, "[{s}] ", .{label});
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
        const seq = codeshape.utf8SequenceLen(line[i]);
        const end = @min(i + seq, line.len);
        const w = codeshape.displayWidth(line[i..end]);
        if (cols + w > width -| 1) {
            if (width >= 1) try out.appendSlice(allocator, "…");
            break;
        }
        try out.appendSlice(allocator, line[i..end]);
        cols += w;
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

pub fn renderWorkListOverlay(
    allocator: Allocator,
    snap: SummarySnapshot,
    wl: *WorkListState,
    rows: usize,
    cols: usize,
    color: bool,
    now_ms: i64,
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

    const items = try buildWorkListItems(allocator, snap, wl);
    defer {
        for (items) |it| it.deinit(allocator);
        allocator.free(items);
    }
    if (items.len > 0 and wl.selected_index >= items.len) {
        wl.selected_index = items.len - 1;
    } else if (items.len == 0) {
        wl.selected_index = 0;
    }

    const back_label = "← Back to chat";
    {
        var hdr: std.ArrayList(u8) = .empty;
        defer hdr.deinit(allocator);
        if (color) try hdr.appendSlice(allocator, header_bar_bg ++ pal.inline_code ++ pal.bold);
        try hdr.appendSlice(allocator, back_label);
        if (color) try hdr.appendSlice(allocator, ansi_reset ++ header_bar_bg ++ pal.muted);
        try hdr.print(allocator, "  ·  Work ({d})", .{snap.requests.len});
        if (color) try hdr.appendSlice(allocator, ansi_reset);
        allocator.free(out_rows[0]);
        out_rows[0] = try padOrClipRow(allocator, hdr.items, safe_cols);
        try hits.append(allocator, .{
            .row = 0,
            .start_col = 0,
            .end_col = @min(codeshape.displayWidth(back_label), safe_cols),
            .action = .back,
        });
    }

    if (safe_rows >= 2) {
        allocator.free(out_rows[1]);
        out_rows[1] = try makeRuleRow(allocator, safe_cols, color);
    }

    const footer_rows: usize = if (safe_rows >= 5) 2 else if (safe_rows >= 4) 1 else 0;
    const body_start: usize = @min(2, safe_rows);
    const body_end: usize = safe_rows -| footer_rows;
    const body_height: usize = body_end -| body_start;

    const ContentLine = struct {
        text: []u8,
        item_index: ?usize = null,
    };
    var content: std.ArrayList(ContentLine) = .empty;
    defer {
        for (content.items) |cl| allocator.free(cl.text);
        content.deinit(allocator);
    }

    if (wl.status_banner) |banner| {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(allocator);
        if (color) try b.appendSlice(allocator, pal.string);
        try b.appendSlice(allocator, "  ");
        try b.appendSlice(allocator, banner);
        if (color) try b.appendSlice(allocator, ansi_reset);
        try content.append(allocator, .{ .text = try padOrClipRow(allocator, b.items, safe_cols) });
    }

    const first_repo = for (snap.requests) |req| {
        if (req.repo_root) |root| break root;
    } else null;
    const show_repo = if (first_repo) |first| blk: {
        for (snap.requests) |req| {
            if (req.repo_root) |root| if (!std.mem.eql(u8, first, root)) break :blk true;
            for (req.children) |child| {
                if (child.repo_root) |root| if (!std.mem.eql(u8, first, root)) break :blk true;
            }
        }
        break :blk false;
    } else false;

    var selected_first_line: usize = 0;
    if (snap.requests.len == 0) {
        const empty_msg = if (color) pal.muted ++ "  No outstanding delegations." ++ ansi_reset else "  No outstanding delegations.";
        try content.append(allocator, .{ .text = try padOrClipRow(allocator, empty_msg, safe_cols) });
    } else {
        var flat_idx: usize = 0;
        for (snap.requests) |req| {
            const is_sel = flat_idx == wl.selected_index;
            if (is_sel) selected_first_line = content.items.len;

            var line1: std.ArrayList(u8) = .empty;
            defer line1.deinit(allocator);
            if (color and is_sel) try line1.appendSlice(allocator, selected_row_bg);
            try line1.appendSlice(allocator, if (is_sel) "▸ " else "  ");
            const seen_mark = if (req.effective_state == .ready and !req.seen) "● " else if (req.effective_state == .needs_you) "! " else "  ";
            if (color) try line1.appendSlice(allocator, stateColor(req.effective_state));
            try line1.appendSlice(allocator, seen_mark);
            if (color) try line1.appendSlice(allocator, if (is_sel) pal.bold else "");
            try line1.print(allocator, "#{d} ", .{req.numeric_id});
            if (show_repo) if (req.repo_root) |root| try appendRepoLabel(allocator, &line1, root);
            try line1.appendSlice(allocator, req.title);
            if (color) try line1.appendSlice(allocator, pal.normal_weight ++ pal.muted);
            try line1.appendSlice(allocator, " · ");
            if (color) try line1.appendSlice(allocator, stateColor(req.effective_state));
            try line1.appendSlice(allocator, if (req.effective_state == .ready) "ready to review" else req.effective_state.shortLabel());
            if (req.children_total > 0) {
                if (color) try line1.appendSlice(allocator, pal.muted);
                try line1.print(allocator, " · {d}/{d} done", .{ req.children_done, req.children_total });
                if (req.children_needs_you > 0) {
                    if (color) try line1.appendSlice(allocator, pal.number);
                    try line1.print(allocator, " · {d} need review", .{req.children_needs_you});
                }
            }
            if (color) try line1.appendSlice(allocator, ansi_reset);
            try content.append(allocator, .{
                .text = try padOrClipRow(allocator, line1.items, safe_cols),
                .item_index = flat_idx,
            });

            var line2: std.ArrayList(u8) = .empty;
            defer line2.deinit(allocator);
            if (color) try line2.appendSlice(allocator, pal.muted);
            var mt_buf: [128]u8 = undefined;
            const mt = formatModelThinking(&mt_buf, req.model_name, req.reasoning_effort);
            if (mt.len > 0) {
                try line2.print(allocator, "    For: {s} · {s} · Next: {s}", .{ req.recipient_label, mt, req.next_action });
            } else {
                try line2.print(allocator, "    For: {s} · Next: {s}", .{ req.recipient_label, req.next_action });
            }
            if (color) try line2.appendSlice(allocator, ansi_reset);
            try content.append(allocator, .{
                .text = try padOrClipRow(allocator, line2.items, safe_cols),
                .item_index = flat_idx,
            });

            var detail_buf: std.ArrayList(u8) = .empty;
            defer detail_buf.deinit(allocator);
            if (req.effective_state == .needs_you and req.blocker_text.len > 0) {
                if (color) try detail_buf.appendSlice(allocator, pal.number);
                try detail_buf.print(allocator, "    Blocker: {s}", .{req.blocker_text});
            } else if (req.waiting_reason.len > 0) {
                if (color) try detail_buf.appendSlice(allocator, pal.muted);
                try detail_buf.print(allocator, "    Waiting: {s}", .{req.waiting_reason});
            } else if (req.effective_state == .ready and req.outcome.len > 0) {
                if (color) try detail_buf.appendSlice(allocator, pal.string);
                try detail_buf.print(allocator, "    Outcome: {s}", .{req.outcome});
            } else if (req.last_progress.len > 0) {
                var ago_buf: [24]u8 = undefined;
                const ago = formatElapsedShort(&ago_buf, now_ms - req.last_contact_ms);
                if (color) try detail_buf.appendSlice(allocator, pal.muted);
                if (ago.len > 0) {
                    try detail_buf.print(allocator, "    Latest ({s} ago): {s}", .{ ago, req.last_progress });
                } else {
                    try detail_buf.print(allocator, "    Latest: {s}", .{req.last_progress});
                }
            }
            if (detail_buf.items.len > 0) {
                if (color) try detail_buf.appendSlice(allocator, ansi_reset);
                try content.append(allocator, .{
                    .text = try padOrClipRow(allocator, detail_buf.items, safe_cols),
                    .item_index = flat_idx,
                });
            }

            flat_idx += 1;

            if (req.children.len > 0 and wl.isExpanded(req.id)) {
                for (req.children) |child| {
                    const c_sel = flat_idx == wl.selected_index;
                    if (c_sel) selected_first_line = content.items.len;
                    var cline: std.ArrayList(u8) = .empty;
                    defer cline.deinit(allocator);
                    if (color and c_sel) try cline.appendSlice(allocator, selected_row_bg);
                    try cline.appendSlice(allocator, if (c_sel) "    ▸ " else "      ");
                    try cline.print(allocator, "#{d} ", .{child.numeric_id});
                    if (show_repo) if (child.repo_root) |root| try appendRepoLabel(allocator, &cline, root);
                    try cline.print(allocator, "{s} · ", .{child.title});
                    if (color) try cline.appendSlice(allocator, stateColor(child.state));
                    try cline.appendSlice(allocator, child.state.shortLabel());
                    if (color) try cline.appendSlice(allocator, ansi_reset);
                    try content.append(allocator, .{
                        .text = try padOrClipRow(allocator, cline.items, safe_cols),
                        .item_index = flat_idx,
                    });
                    flat_idx += 1;
                }
            }
        }
    }

    if (body_height > 0) {
        if (selected_first_line < wl.scroll_top) {
            wl.scroll_top = selected_first_line;
        } else if (selected_first_line >= wl.scroll_top + body_height) {
            wl.scroll_top = selected_first_line - body_height + 1;
        }
        const max_scroll = content.items.len -| body_height;
        if (wl.scroll_top > max_scroll) wl.scroll_top = max_scroll;

        for (0..body_height) |off| {
            const c_idx = wl.scroll_top + off;
            if (c_idx >= content.items.len) break;
            const screen_row = body_start + off;
            allocator.free(out_rows[screen_row]);
            out_rows[screen_row] = try allocator.dupe(u8, content.items[c_idx].text);
            if (content.items[c_idx].item_index) |item_idx| {
                try hits.append(allocator, .{
                    .row = screen_row,
                    .start_col = 0,
                    .end_col = safe_cols,
                    .action = .{ .select_work_index = item_idx },
                });
            }
        }
    }

    var cursor_row: ?usize = null;
    var cursor_col: ?usize = null;
    if (footer_rows >= 2) {
        allocator.free(out_rows[safe_rows - 2]);
        out_rows[safe_rows - 2] = try makeRuleRow(allocator, safe_cols, color);
    }
    if (footer_rows >= 1) {
        const f_row = safe_rows - 1;
        allocator.free(out_rows[f_row]);
        if (wl.input_mode != .none) {
            const action_word = if (wl.input_mode == .answer) "Answer" else "Steer";
            const label = wl.target_label orelse "";
            var prompt_line: std.ArrayList(u8) = .empty;
            defer prompt_line.deinit(allocator);
            try prompt_line.print(allocator, "{s} {s}: {s}", .{ action_word, label, wl.input_buf.items });
            out_rows[f_row] = try padOrClipRow(allocator, prompt_line.items, safe_cols);
            cursor_row = f_row + 1;
            cursor_col = @min(codeshape.displayWidth(prompt_line.items) + 1, safe_cols);
        } else {
            const hint = if (color)
                pal.muted ++ "Enter open · s steer · a answer · d handled · Space expand · Esc back" ++ ansi_reset
            else
                "Enter open · s steer · a answer · d handled · Space expand · Esc back";
            out_rows[f_row] = try padOrClipRow(allocator, hint, safe_cols);
        }
    }

    return .{
        .rows = out_rows,
        .hits = try hits.toOwnedSlice(allocator),
        .cursor_row = cursor_row,
        .cursor_col = cursor_col,
        .total_content_lines = content.items.len,
        .viewport_content_lines = body_height,
    };
}

pub fn renderTranscriptPeekOverlay(
    allocator: Allocator,
    maybe_tr: ?TranscriptSnapshot,
    tp: *TranscriptPeekState,
    rows: usize,
    cols: usize,
    color: bool,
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
    {
        var hdr: std.ArrayList(u8) = .empty;
        defer hdr.deinit(allocator);
        if (color) try hdr.appendSlice(allocator, header_bar_bg ++ pal.inline_code ++ pal.bold);
        try hdr.appendSlice(allocator, back_label);
        if (color) try hdr.appendSlice(allocator, ansi_reset ++ header_bar_bg ++ pal.muted);
        if (maybe_tr) |tr| {
            try hdr.print(allocator, "  ·  #{d} {s}", .{ tr.numeric_id, tr.title });
        } else {
            try hdr.appendSlice(allocator, "  ·  Delegation unavailable");
        }
        if (color) try hdr.appendSlice(allocator, ansi_reset);
        allocator.free(out_rows[0]);
        out_rows[0] = try padOrClipRow(allocator, hdr.items, safe_cols);
        try hits.append(allocator, .{
            .row = 0,
            .start_col = 0,
            .end_col = @min(codeshape.displayWidth(back_label), safe_cols),
            .action = .back,
        });
    }

    if (safe_rows >= 2) {
        allocator.free(out_rows[1]);
        if (maybe_tr) |tr| {
            var meta: std.ArrayList(u8) = .empty;
            defer meta.deinit(allocator);
            if (color) try meta.appendSlice(allocator, stateColor(tr.state));
            try meta.appendSlice(allocator, if (tr.state == .ready) "ready to review" else tr.state.shortLabel());
            if (color) try meta.appendSlice(allocator, pal.muted);
            var mt_buf: [128]u8 = undefined;
            const mt = formatModelThinking(&mt_buf, tr.model_name, tr.reasoning_effort);
            if (mt.len > 0) {
                try meta.print(allocator, " · {s}", .{mt});
            }
            try meta.print(allocator, " · For: {s} · {s}", .{ tr.recipient_label, tr.location.describe() });
            if (tr.branch_name.len > 0) {
                try meta.print(allocator, " · {s}", .{tr.branch_name});
            }
            if (color) try meta.appendSlice(allocator, ansi_reset);
            out_rows[1] = try padOrClipRow(allocator, meta.items, safe_cols);
        } else {
            const label = if (color) pal.muted ++ "Delegation unavailable" ++ ansi_reset else "Delegation unavailable";
            out_rows[1] = try padOrClipRow(allocator, label, safe_cols);
        }
    }

    if (safe_rows >= 3) {
        allocator.free(out_rows[2]);
        out_rows[2] = try makeRuleRow(allocator, safe_cols, color);
    }

    const footer_rows: usize = if (safe_rows >= 6) 2 else if (safe_rows >= 5) 1 else 0;
    const body_start: usize = @min(3, safe_rows);
    const body_end: usize = safe_rows -| footer_rows;
    const body_height: usize = body_end -| body_start;

    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| allocator.free(l);
        lines.deinit(allocator);
    }

    if (maybe_tr) |tr| {
        if (tr.next_action.len > 0) {
            const next_line = try std.fmt.allocPrint(allocator, "Next action: {s}", .{tr.next_action});
            defer allocator.free(next_line);
            const wrapped = try codeshape.formatLiteral(allocator, next_line, safe_cols);
            defer codeshape.freeRows(allocator, wrapped);
            for (wrapped) |w| try lines.append(allocator, try allocator.dupe(u8, w));
            try lines.append(allocator, try allocator.dupe(u8, ""));
        }
        if (tr.worktree_path.len > 0) {
            const wt_line = try std.fmt.allocPrint(allocator, "Worktree: {s} ({s})", .{ tr.worktree_path, tr.branch_name });
            defer allocator.free(wt_line);
            const wrapped = try codeshape.formatLiteral(allocator, wt_line, safe_cols);
            defer codeshape.freeRows(allocator, wrapped);
            for (wrapped) |w| try lines.append(allocator, try allocator.dupe(u8, w));
            try lines.append(allocator, try allocator.dupe(u8, ""));
        }

        for (tr.events) |ev| {
            const accent = switch (ev.kind) {
                .question => pal.number,
                .outcome, .accepted => pal.string,
                .failed => pal.negation,
                .steer_sent, .steer_ack => pal.inline_code,
                .progress => pal.muted,
                else => pal.default_fg,
            };
            const is_rich_prose = switch (ev.kind) {
                .request, .outcome, .question, .child_delivered => true,
                else => false,
            };
            if (is_rich_prose) {
                const heading = if (color)
                    try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ pal.bold, accent, ev.kind.label(), ansi_reset })
                else
                    try allocator.dupe(u8, ev.kind.label());
                defer allocator.free(heading);
                try lines.append(allocator, try padOrClipRow(allocator, heading, safe_cols));

                const shaped = try codeshape.formatProseStyled(allocator, ev.text, safe_cols, .{
                    .color = color,
                    .layout = .codeshape,
                });
                defer codeshape.freeRows(allocator, shaped);
                for (shaped) |s| try lines.append(allocator, try allocator.dupe(u8, s));
                try lines.append(allocator, try allocator.dupe(u8, ""));
            } else {
                const raw_entry = try std.fmt.allocPrint(allocator, "[{s}] {s}", .{ ev.kind.label(), ev.text });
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
    } else {
        const wrapped = try codeshape.formatLiteral(allocator, "This delegation is unavailable or access has been revoked.", safe_cols);
        defer codeshape.freeRows(allocator, wrapped);
        for (wrapped) |w| try lines.append(allocator, try allocator.dupe(u8, w));
    }

    if (tp.status_banner) |banner| {
        const b = if (color)
            try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ pal.string, banner, ansi_reset })
        else
            try allocator.dupe(u8, banner);
        defer allocator.free(b);
        try lines.append(allocator, try padOrClipRow(allocator, b, safe_cols));
    }

    const max_scroll = lines.items.len -| body_height;
    if (!tp.initialized_scroll) {
        tp.scroll_top = max_scroll;
        tp.follow_bottom = true;
        tp.initialized_scroll = true;
    } else if (tp.follow_bottom) {
        tp.scroll_top = max_scroll;
    } else if (tp.scroll_top > max_scroll) {
        tp.scroll_top = max_scroll;
    }

    if (body_height > 0) {
        for (0..body_height) |off| {
            const l_idx = tp.scroll_top + off;
            if (l_idx >= lines.items.len) break;
            allocator.free(out_rows[body_start + off]);
            out_rows[body_start + off] = try padOrClipRow(allocator, lines.items[l_idx], safe_cols);
        }
    }

    var cursor_row: ?usize = null;
    var cursor_col: ?usize = null;
    if (footer_rows >= 2) {
        allocator.free(out_rows[safe_rows - 2]);
        out_rows[safe_rows - 2] = try makeRuleRow(allocator, safe_cols, color);
    }
    if (footer_rows >= 1) {
        const f_row = safe_rows - 1;
        allocator.free(out_rows[f_row]);
        if (maybe_tr) |tr| {
            if (tp.input_mode != .none) {
                const verb = if (tp.input_mode == .answer) "Answer" else "One instruction for";
                var line: std.ArrayList(u8) = .empty;
                defer line.deinit(allocator);
                try line.print(allocator, "{s} #{d}: {s}", .{ verb, tr.numeric_id, tp.input_buf.items });
                out_rows[f_row] = try padOrClipRow(allocator, line.items, safe_cols);
                cursor_row = f_row + 1;
                cursor_col = @min(codeshape.displayWidth(line.items) + 1, safe_cols);
            } else {
                var bar: std.ArrayList(u8) = .empty;
                defer bar.deinit(allocator);
                var col_cursor: usize = 0;

                if (!tr.state.isTerminalOrClosed()) {
                    var sb: [32]u8 = undefined;
                    const steer_btn = std.fmt.bufPrint(&sb, "[Steer #{d}]", .{tr.numeric_id}) catch "[Steer]";
                    const w = codeshape.displayWidth(steer_btn);
                    if (color) try bar.appendSlice(allocator, pal.inline_code ++ pal.bold);
                    try bar.appendSlice(allocator, steer_btn);
                    if (color) try bar.appendSlice(allocator, ansi_reset);
                    try hits.append(allocator, .{
                        .row = f_row,
                        .start_col = col_cursor,
                        .end_col = @min(col_cursor + w, safe_cols),
                        .action = .start_steer,
                    });
                    col_cursor += w;
                }

                if (tr.state == .needs_you) {
                    try bar.appendSlice(allocator, "  ");
                    col_cursor += 2;
                    var ab: [32]u8 = undefined;
                    const ans_btn = std.fmt.bufPrint(&ab, "[Answer #{d}]", .{tr.numeric_id}) catch "[Answer]";
                    const w = codeshape.displayWidth(ans_btn);
                    if (color) try bar.appendSlice(allocator, pal.number ++ pal.bold);
                    try bar.appendSlice(allocator, ans_btn);
                    if (color) try bar.appendSlice(allocator, ansi_reset);
                    try hits.append(allocator, .{
                        .row = f_row,
                        .start_col = col_cursor,
                        .end_col = @min(col_cursor + w, safe_cols),
                        .action = .start_answer,
                    });
                    col_cursor += w;
                } else if ((tr.state == .ready or tr.state == .failed or tr.state == .paused or tr.state == .contact_lost) and tr.parent_id == null) {
                    try bar.appendSlice(allocator, "  ");
                    col_cursor += 2;
                    const done_btn = "[Mark handled]";
                    const w = codeshape.displayWidth(done_btn);
                    if (color) try bar.appendSlice(allocator, pal.string);
                    try bar.appendSlice(allocator, done_btn);
                    if (color) try bar.appendSlice(allocator, ansi_reset);
                    try hits.append(allocator, .{
                        .row = f_row,
                        .start_col = col_cursor,
                        .end_col = @min(col_cursor + w, safe_cols),
                        .action = .mark_handled,
                    });
                    col_cursor += w;
                }

                if (color) try bar.appendSlice(allocator, pal.muted);
                try bar.appendSlice(allocator, "  s steer · ↑/↓ scroll · Esc back");
                if (color) try bar.appendSlice(allocator, ansi_reset);
                out_rows[f_row] = try padOrClipRow(allocator, bar.items, safe_cols);
            }
        } else {
            out_rows[f_row] = try padOrClipRow(allocator, if (color) pal.muted ++ "Esc back" ++ ansi_reset else "Esc back", safe_cols);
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

test "formatWorkRow hides when idle, adapts single/wide/narrow/compact without wrapping, and pauses ticker while typing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();
    store.now_ms_override = 1000;

    const empty_snap = try store.summarySnapshot();
    defer empty_snap.deinit(allocator);
    try std.testing.expect((try formatWorkRow(allocator, empty_snap, 80, false, 1000, 0, false)) == null);

    const j1 = try store.createJob(.{ .title = "Investigating cold starts", .goal = "Cold starts", .now_ms = 1000 });
    defer j1.deinit(allocator);
    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);

    const single_snap = try store.summarySnapshot();
    defer single_snap.deinit(allocator);
    const single_row = (try formatWorkRow(allocator, single_snap, 80, false, 1000 + 2 * 3600 * 1000, 0, false)).?;
    defer allocator.free(single_row);
    try std.testing.expect(std.mem.indexOf(u8, single_row, "Work · Investigating cold starts · running 2h ›") != null);

    const j2 = try store.createJob(.{ .title = "Packages", .goal = "Check packages", .now_ms = 2000 });
    defer j2.deinit(allocator);
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);
    _ = try store.applyStepOutcome(c2.id, c2.rev, .{ .question = "Approve package upgrade?" });
    _ = try store.heartbeat(j1.id, "74/100 checked");

    const multi_snap = try store.summarySnapshot();
    defer multi_snap.deinit(allocator);

    const wide = (try formatWorkRow(allocator, multi_snap, 90, false, 5000, 0, false)).?;
    defer allocator.free(wide);
    try std.testing.expect(std.mem.indexOf(u8, wide, "Work · 1 need you · 1 running │ ") != null);
    try std.testing.expect(codeshape.displayWidth(wide) <= 90);

    const narrow = (try formatWorkRow(allocator, multi_snap, 36, false, 5000, 0, false)).?;
    defer allocator.free(narrow);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "│") == null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "1 need you") != null);
    try std.testing.expect(codeshape.displayWidth(narrow) <= 36);

    const compact = (try formatWorkRow(allocator, multi_snap, 22, false, 5000, 0, false)).?;
    defer allocator.free(compact);
    try std.testing.expect(std.mem.indexOf(u8, compact, "1 need you") != null);
    try std.testing.expect(codeshape.displayWidth(compact) <= 22);

    for ([_]usize{ 12, 16, 20, 24, 32, 48, 80, 120 }) |w| {
        const r = (try formatWorkRow(allocator, multi_snap, w, true, 5000, 1, true)).?;
        defer allocator.free(r);
        try std.testing.expect(codeshape.displayWidth(r) <= w);
    }
}

test "formatWorkRow hides orchestrator-only ready and failed states and Transcript Peek formats Markdown with CodeShape" {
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

    const hidden_snap = try store.summarySnapshot();
    defer hidden_snap.deinit(allocator);
    try std.testing.expect((try formatWorkRow(allocator, hidden_snap, 80, false, 1000, 0, false)) == null);

    const r3 = try store.createJob(.{ .title = "Active job", .goal = "Run" });
    defer r3.deinit(allocator);
    const c3 = (try store.claimNextQueued()).?;
    defer c3.deinit(allocator);
    _ = try store.heartbeat(r3.id, "$ zig build test");

    const snap = try store.summarySnapshot();
    defer snap.deinit(allocator);

    const row = (try formatWorkRow(allocator, snap, 80, false, 1000, 0, false)).?;
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "Work · Active job · running") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "ready") == null);
    try std.testing.expect(std.mem.indexOf(u8, row, "failed") == null);

    var tp = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, r1.id) };
    defer tp.deinit(allocator);
    const tr = (try store.snapshotTranscript(r1.id)).?;
    defer tr.deinit(allocator);
    const rendered = try renderTranscriptPeekOverlay(allocator, tr, &tp, 16, 60, true);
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

test "Work List and Transcript Peek surface the delegation model and thinking effort" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const ref = try store.createJob(.{ .title = "Audit cache", .goal = "Inspect cache" });
    defer ref.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    try std.testing.expect(try store.setJobModel(ref.id, "gpt-5.4", "high"));

    const snap = try store.summarySnapshot();
    defer snap.deinit(allocator);
    var wl = WorkListState{};
    defer wl.deinit(allocator);
    const wl_rendered = try renderWorkListOverlay(allocator, snap, &wl, 12, 90, false, 2000);
    defer wl_rendered.deinit(allocator);

    var wl_saw_model = false;
    for (wl_rendered.rows) |row| {
        if (std.mem.indexOf(u8, row, "gpt-5.4 · thinking: high") != null) wl_saw_model = true;
    }
    try std.testing.expect(wl_saw_model);

    const tr = (try store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);
    var tp = TranscriptPeekState{ .delegation_id = try allocator.dupe(u8, ref.id) };
    defer tp.deinit(allocator);
    const tp_rendered = try renderTranscriptPeekOverlay(allocator, tr, &tp, 12, 90, false);
    defer tp_rendered.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, tp_rendered.rows[1], "gpt-5.4 · thinking: high") != null);
}
