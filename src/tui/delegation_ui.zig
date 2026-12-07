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

pub const OverlayHitAction = union(enum) {
    none,
    back,
    open_job: []u8,
    select_work_index: usize,
    start_steer,
    start_answer,
    mark_handled,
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
    projects,
    recent,

    pub fn next(self: WorkTab) WorkTab {
        return switch (self) {
            .now => .projects,
            .projects => .recent,
            .recent => .now,
        };
    }
};

pub const WorkKey = union(enum) {
    job: []const u8,
    repo: []const u8,

    fn text(self: WorkKey) []const u8 {
        return switch (self) {
            .job, .repo => |value| value,
        };
    }

    fn eql(self: WorkKey, other: WorkKey) bool {
        return std.meta.activeTag(self) == std.meta.activeTag(other) and std.mem.eql(u8, self.text(), other.text());
    }
};

pub const WorkMark = struct {
    selected: ?WorkKey = null,
    top: usize = 0,
    top_key: ?WorkKey = null,

    pub fn select(self: *WorkMark, allocator: Allocator, key: ?WorkKey) Allocator.Error!void {
        const copy = try cloneKey(allocator, key);
        if (self.selected) |old| allocator.free(old.text());
        self.selected = copy;
    }

    fn cloneKey(allocator: Allocator, key: ?WorkKey) Allocator.Error!?WorkKey {
        return if (key) |value| switch (value) {
            .job => |id| .{ .job = try allocator.dupe(u8, id) },
            .repo => |root| .{ .repo = try allocator.dupe(u8, root) },
        } else null;
    }

    pub fn anchor(self: *WorkMark, allocator: Allocator, key: ?WorkKey) Allocator.Error!void {
        if (self.top_key) |old| {
            if (key != null and old.eql(key.?)) return;
        }
        const copy = try cloneKey(allocator, key);
        if (self.top_key) |old| allocator.free(old.text());
        self.top_key = copy;
    }

    fn clear(self: *WorkMark, allocator: Allocator) void {
        if (self.top_key) |key| allocator.free(key.text());
        self.top_key = null;
        if (self.selected) |key| allocator.free(key.text());
        self.selected = null;
    }
};

pub const ProjectTask = struct {
    title: []const u8,
    check: []const u8 = "",
    heading: []const u8 = "",

    pub fn scan(text: []const u8) ProjectTask {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var fence: ?FenceMarker = null;
        var heading: []const u8 = "";
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (matchFenceMarker(trimmed)) |marker| {
                if (fence) |active| {
                    if (active.char == marker.char and marker.len >= active.len) fence = null;
                } else fence = .{ .char = marker.char, .len = marker.len };
                continue;
            }
            if (fence != null) continue;
            if (trimmed.len != 0 and trimmed[0] == '#') heading = std.mem.trimStart(u8, trimmed, "# ");
            if (!std.mem.startsWith(u8, trimmed, "- [ ] ") and !std.mem.startsWith(u8, trimmed, "* [ ] ")) continue;
            const item = trimmed[6..];
            if (splitTaskCheck(item)) |parts| return .{ .title = parts.title, .check = parts.check, .heading = heading };
            const indent = line.len - std.mem.trimStart(u8, line, " \t").len;
            while (lines.next()) |continuation| {
                const body = std.mem.trim(u8, continuation, " \t\r");
                if (body.len == 0) continue;
                const next_indent = continuation.len - std.mem.trimStart(u8, continuation, " \t").len;
                if (next_indent <= indent or matchFenceMarker(body) != null or body[0] == '-' or body[0] == '*') {
                    if (std.mem.startsWith(u8, body, "**Check:")) return .{ .title = item, .check = std.mem.trim(u8, body[8..], " *"), .heading = heading };
                    if (std.mem.startsWith(u8, body, "**Done when:")) return .{ .title = item, .check = std.mem.trim(u8, body[12..], " *"), .heading = heading };
                    break;
                }
                if (splitTaskCheck(body)) |parts| return .{ .title = item, .check = parts.check, .heading = heading };
            }
            return .{ .title = item, .heading = heading };
        }
        return .{ .title = "No unchecked items in TASKS.md." };
    }
};

fn splitTaskCheck(item: []const u8) ?ProjectTask {
    for ([_][]const u8{ "Check:", "Done when:" }) |label| {
        const index = std.mem.indexOf(u8, item, label) orelse continue;
        return .{
            .title = std.mem.trim(u8, item[0..index], " *\t"),
            .check = std.mem.trim(u8, item[index + label.len ..], " *\t:"),
        };
    }
    return null;
}

pub const WorkChoice = struct {
    key: WorkKey,
    entry: ?store_mod.WorkEntry = null,
};

pub const WorkListState = struct {
    wall_ms: ?i64 = null,
    tab: WorkTab = .now,
    marks: [3]WorkMark = @splat(.{}),
    repo_mark: WorkMark = .{},
    jump_mark: WorkMark = .{},
    project_root: ?[]u8 = null,
    jumping: bool = false,
    query: std.ArrayList(u8) = .empty,
    guard: ?store_mod.WorkGuard = null,
    stale_input: bool = false,

    input_mode: OverlayInputMode = .none,
    input_buf: std.ArrayList(u8) = .empty,
    target_id: ?[]u8 = null,
    target_label: ?[]u8 = null,
    status_banner: ?[]u8 = null,
    return_anchor: ChatReturnAnchor = .{},

    pub fn mark(self: *WorkListState, repo_index: bool) *WorkMark {
        if (self.jumping) return &self.jump_mark;
        if (repo_index) return &self.repo_mark;
        return &self.marks[@backingInt(self.tab)];
    }

    pub fn openRepo(self: *WorkListState, allocator: Allocator, root: []const u8) Allocator.Error!void {
        const copy = try allocator.dupe(u8, root);
        if (self.project_root) |old| allocator.free(old);
        self.project_root = copy;
    }

    pub fn closeRepo(self: *WorkListState, allocator: Allocator) void {
        if (self.project_root) |root| allocator.free(root);
        self.project_root = null;
    }

    pub fn resetJump(self: *WorkListState, allocator: Allocator) void {
        self.jumping = false;
        self.query.clearRetainingCapacity();
        self.jump_mark.clear(allocator);
        self.jump_mark.top = 0;
    }

    pub fn deinit(self: *WorkListState, allocator: Allocator) void {
        for (&self.marks) |*item| item.clear(allocator);
        self.repo_mark.clear(allocator);
        self.resetJump(allocator);
        self.query.deinit(allocator);
        self.closeRepo(allocator);
        self.input_buf.deinit(allocator);
        if (self.target_id) |t| allocator.free(t);
        if (self.target_label) |l| allocator.free(l);
        if (self.status_banner) |b| allocator.free(b);
    }

    pub fn setStatusBanner(self: *WorkListState, allocator: Allocator, text: []const u8) Allocator.Error!void {
        const copy = try allocator.dupe(u8, text);
        if (self.status_banner) |old| allocator.free(old);
        self.status_banner = copy;
    }

    pub fn cancelInput(self: *WorkListState, allocator: Allocator) void {
        self.input_mode = .none;
        self.guard = null;
        self.stale_input = false;
        self.input_buf.clearRetainingCapacity();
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
    status_banner: ?[]u8 = null,

    pub fn deinit(self: *TranscriptPeekState, allocator: Allocator) void {
        allocator.free(self.delegation_id);
        if (self.target_label) |label| allocator.free(label);
        self.input_buf.deinit(allocator);
        if (self.status_banner) |b| allocator.free(b);
    }

    pub fn setStatusBanner(self: *TranscriptPeekState, allocator: Allocator, text: []const u8) Allocator.Error!void {
        const copy = try allocator.dupe(u8, text);
        if (self.status_banner) |old| allocator.free(old);
        self.status_banner = copy;
    }

    pub fn cancelInput(self: *TranscriptPeekState) void {
        self.guard = null;
        self.stale_input = false;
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

const CuePart = struct {
    text: []const u8,
    style: []const u8,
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
    cols: usize,
    color: bool,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendCueSegment(&out, tmp, pal.muted, work_cue_prefix, color);
    for (parts, 0..) |part, idx| {
        if (idx > 0) try appendCueSegment(&out, tmp, pal.muted, work_cue_sep, color);
        try appendCueSegment(&out, tmp, part.style, part.text, color);
    }
    try appendCueSegment(&out, tmp, pal.muted, work_cue_suffix, color);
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
    const sep_cols = codeshape.displayWidth(work_cue_sep);
    const need_you_style = pal.number ++ pal.bold;

    if (summary.single_entry) |entry| {
        const is_need_you = entry.obligation != null;
        const status_label = if (is_need_you) "need you" else entry.guard.state.shortLabel();
        const status_style = if (is_need_you) need_you_style else stateColor(entry.guard.state);
        const safe_title = try singleLineClean(tmp, entry.title);
        const fixed_cols = chrome_cols + sep_cols + codeshape.displayWidth(status_label);

        if (safe_title.len > 0 and cols >= fixed_cols + 6) {
            const shown_title = try truncateToCols(tmp, safe_title, cols - fixed_cols);
            return try renderWorkCueParts(allocator, tmp, &.{
                .{ .text = shown_title, .style = pal.default_fg },
                .{ .text = status_label, .style = status_style },
            }, cols, color);
        }

        const compact_label = try std.fmt.allocPrint(tmp, "1 {s}", .{status_label});
        const compact_text = if (chrome_cols + codeshape.displayWidth(compact_label) <= cols) compact_label else "1";
        return try renderWorkCueParts(allocator, tmp, &.{
            .{ .text = compact_text, .style = status_style },
        }, cols, color);
    }

    const BucketSpec = struct {
        count: usize,
        noun: []const u8,
        style: []const u8,
    };
    var parts: std.ArrayList(CuePart) = .empty;
    var used_cols = chrome_cols;
    var primary_style: []const u8 = pal.muted;
    var saw_bucket = false;
    var overflowed = false;
    var shown_count: usize = 0;

    for ([_]BucketSpec{
        .{ .count = summary.need_you, .noun = "need you", .style = need_you_style },
        .{ .count = summary.running, .noun = "running", .style = stateColor(.running) },
        .{ .count = summary.waiting, .noun = "waiting", .style = stateColor(.waiting) },
        .{ .count = summary.queued, .noun = "queued", .style = stateColor(.queued) },
        .{ .count = summary.paused, .noun = "paused", .style = stateColor(.paused) },
        .{ .count = summary.contact_lost, .noun = "contact lost", .style = stateColor(.contact_lost) },
        .{ .count = summary.other, .noun = "active", .style = pal.muted },
        .{ .count = summary.armed, .noun = "armed", .style = pal.muted },
    }) |spec| {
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
        try parts.append(tmp, .{ .text = label, .style = spec.style });
        used_cols += extra;
        shown_count += spec.count;
    }

    if (parts.items.len == 0) {
        const total_label = try std.fmt.allocPrint(tmp, "{d}", .{summary.active_total});
        return try renderWorkCueParts(allocator, tmp, &.{
            .{ .text = total_label, .style = primary_style },
        }, cols, color);
    }

    if (overflowed) {
        const hidden_count = summary.active_total -| shown_count;
        if (hidden_count > 0) {
            const more_label = try std.fmt.allocPrint(tmp, "+{d}", .{hidden_count});
            if (used_cols + sep_cols + codeshape.displayWidth(more_label) <= cols) {
                try parts.append(tmp, .{ .text = more_label, .style = pal.muted });
            }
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

    return try renderWorkCueParts(allocator, tmp, parts.items, cols, color);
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
};

pub fn buildSpaceRoots(
    allocator: Allocator,
    projection: store_mod.WorkProjection,
    catalog: places_mod.PlaceCatalog,
) Allocator.Error![]const []const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var roots: std.ArrayList([]const u8) = .empty;
    errdefer roots.deinit(allocator);

    for (catalog.places) |place| {
        const slot = try seen.getOrPut(allocator, place.path);
        if (!slot.found_existing) try roots.append(allocator, place.path);
    }

    var extra: std.ArrayList([]const u8) = .empty;
    defer extra.deinit(allocator);
    for (projection.entries) |entry| {
        if (entry.recent) continue;
        const slot = try seen.getOrPut(allocator, entry.target_root);
        if (!slot.found_existing) try extra.append(allocator, entry.target_root);
    }
    std.mem.sort([]const u8, extra.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    try roots.appendSlice(allocator, extra.items);
    return roots.toOwnedSlice(allocator);
}

pub fn activeProject(wl: *const WorkListState, roots: []const []const u8) ?[]const u8 {
    return activeProjectWithSpaces(wl, roots, .{});
}

pub fn activeProjectWithSpaces(wl: *const WorkListState, roots: []const []const u8, spaces: SpacesContext) ?[]const u8 {
    if (spaces.catalog.places.len == 0 and roots.len == 1) return roots[0];
    const selected = wl.project_root orelse return null;
    for (roots) |root| if (std.mem.eql(u8, root, selected)) return root;
    return null;
}

pub fn isRepoIndex(wl: *const WorkListState, roots: []const []const u8) bool {
    return isRepoIndexWithSpaces(wl, roots, .{});
}

pub fn isRepoIndexWithSpaces(wl: *const WorkListState, roots: []const []const u8, spaces: SpacesContext) bool {
    if (wl.tab != .projects or wl.jumping) return false;
    if (activeProjectWithSpaces(wl, roots, spaces) != null) return false;
    return spaces.catalog.places.len > 0 or roots.len > 1;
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

fn matchesQuery(entry: store_mod.WorkEntry, query: []const u8) bool {
    var buffer: [32]u8 = undefined;
    const number = std.fmt.bufPrint(&buffer, "#{d}", .{entry.numeric_id}) catch unreachable;
    for ([_][]const u8{ entry.title, entry.id, entry.target_root, number }) |field| {
        if (std.ascii.findIgnoreCase(field, query) != null) return true;
    }
    return false;
}

pub fn buildWorkChoices(allocator: Allocator, projection: store_mod.WorkProjection, wl: *const WorkListState, roots: []const []const u8) Allocator.Error![]WorkChoice {
    return buildWorkChoicesWithSpaces(allocator, projection, wl, roots, .{});
}

pub fn buildWorkChoicesWithSpaces(
    allocator: Allocator,
    projection: store_mod.WorkProjection,
    wl: *const WorkListState,
    roots: []const []const u8,
    spaces: SpacesContext,
) Allocator.Error![]WorkChoice {
    var choices: std.ArrayList(WorkChoice) = .empty;
    errdefer choices.deinit(allocator);
    const index = isRepoIndexWithSpaces(wl, roots, spaces);
    const project = activeProjectWithSpaces(wl, roots, spaces);
    if (index or wl.jumping) {
        for (roots) |root| {
            if (wl.jumping) {
                const place = spaces.catalog.findByPath(root);
                const matches_slug = if (place) |p| std.ascii.findIgnoreCase(p.slug, wl.query.items) != null or std.ascii.findIgnoreCase(p.summary, wl.query.items) != null else false;
                if (!matches_slug and std.ascii.findIgnoreCase(repoLabel(root, roots), wl.query.items) == null and
                    std.ascii.findIgnoreCase(root, wl.query.items) == null) continue;
            }
            try choices.append(allocator, .{ .key = .{ .repo = root } });
        }
    }
    if (!index) for (projection.entries) |entry| {
        const show = if (wl.jumping) matchesQuery(entry, wl.query.items) else switch (wl.tab) {
            .now => entry.obligation != null or entry.armed(),
            .recent => entry.recent,
            .projects => !entry.recent and project != null and std.mem.eql(u8, project.?, entry.target_root),
        };
        if (show) try choices.append(allocator, .{ .key = .{ .job = entry.id }, .entry = entry });
    };
    return choices.toOwnedSlice(allocator);
}

pub fn selectedChoice(choices: []const WorkChoice, mark: WorkMark) ?usize {
    if (mark.selected) |key| {
        for (choices, 0..) |item, index| if (item.key.eql(key)) return index;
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

fn appendContext(allocator: Allocator, lines: *std.ArrayList([]const u8), text: []const u8, width: usize) Allocator.Error!void {
    if (text.len == 0) return;
    const wrapped = try codeshape.formatLiteral(allocator, text, @max(width, 1));
    try lines.appendSlice(allocator, wrapped);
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
    return std.fmt.allocPrint(allocator, " {s}{s}{s}{s}", .{
        if (actions.answer) "a Answer · " else "",
        if (actions.steer) "s Steer · " else "",
        if (actions.handle) "d Handle · " else "",
        tail,
    });
}

pub fn renderWorkLenses(
    allocator: Allocator,
    projection: store_mod.WorkProjection,
    wl: *WorkListState,
    roots: []const []const u8,
    task: ?ProjectTask,
    rows: usize,
    cols: usize,
    color: bool,
    can_undo: bool,
) Allocator.Error!RenderedOverlay {
    return renderWorkLensesWithSpaces(allocator, projection, wl, roots, task, rows, cols, color, can_undo, .{});
}

const SpaceActivity = struct {
    needs_you: usize = 0,
    running: usize = 0,
    scheduled: usize = 0,
};

fn spaceActivity(projection: store_mod.WorkProjection, root: []const u8) SpaceActivity {
    var counts: SpaceActivity = .{};
    for (projection.entries) |entry| {
        if (entry.recent) continue;
        if (!std.mem.eql(u8, entry.target_root, root)) continue;
        if (entry.obligation != null) {
            counts.needs_you += 1;
        } else if (entry.armed()) {
            counts.scheduled += 1;
        } else {
            counts.running += 1;
        }
    }
    return counts;
}

fn formatSpaceRowLabel(
    allocator: Allocator,
    indicator: []const u8,
    root: []const u8,
    roots: []const []const u8,
    projection: store_mod.WorkProjection,
    spaces: SpacesContext,
) Allocator.Error![]u8 {
    const place_opt = spaces.catalog.findByPath(root);
    if (place_opt) |place| {
        const tag = if (place.kind == .area) "[area]" else "[proj]";
        const act = spaceActivity(projection, root);
        const safe_slug = try store_mod.sanitizePublicText(allocator, place.slug);
        if (act.needs_you > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s} · {d} need you", .{ indicator, tag, safe_slug, act.needs_you });
        }
        if (act.running > 0 and act.scheduled > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s} · {d} running · {d} wakes", .{ indicator, tag, safe_slug, act.running, act.scheduled });
        }
        if (act.running > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s} · {d} running", .{ indicator, tag, safe_slug, act.running });
        }
        if (act.scheduled > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s} · {d} wakes", .{ indicator, tag, safe_slug, act.scheduled });
        }
        if (place.skills.len > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s} · {d} {s}", .{
                indicator,
                tag,
                safe_slug,
                place.skills.len,
                if (place.skills.len == 1) "skill" else "skills",
            });
        }
        return std.fmt.allocPrint(allocator, " {s} {s} {s}", .{ indicator, tag, safe_slug });
    }
    return std.fmt.allocPrint(allocator, " {s} {s}", .{ indicator, try store_mod.sanitizePublicText(allocator, repoLabel(root, roots)) });
}

fn appendPlaceInspector(
    allocator: Allocator,
    preview: *std.ArrayList([]const u8),
    root: []const u8,
    projection: store_mod.WorkProjection,
    spaces: SpacesContext,
    width: usize,
) Allocator.Error!void {
    const place = spaces.catalog.findByPath(root) orelse {
        try appendContext(allocator, preview, try store_mod.sanitizePublicText(allocator, root), width);
        try appendContext(allocator, preview, "Enter to open space", width);
        return;
    };

    const title = try std.fmt.allocPrint(allocator, "{s} · {s}", .{
        try store_mod.sanitizePublicText(allocator, place.slug),
        place.kind.label(),
    });
    try appendContext(allocator, preview, title, width);
    try appendContext(allocator, preview, try store_mod.sanitizePublicText(allocator, place.path), width);

    const act = spaceActivity(projection, place.path);
    if (act.needs_you > 0 or act.running > 0 or act.scheduled > 0) {
        try appendContext(allocator, preview, try std.fmt.allocPrint(
            allocator,
            "Activity: {d} need you · {d} running · {d} scheduled",
            .{ act.needs_you, act.running, act.scheduled },
        ), width);
    } else {
        try appendContext(allocator, preview, "Activity: idle", width);
    }

    if (place.skills.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        for (place.skills, 0..) |skill, i| {
            if (i > 0) try names.appendSlice(allocator, ", ");
            try names.appendSlice(allocator, try store_mod.sanitizePublicText(allocator, skill.name));
        }
        try appendContext(allocator, preview, try std.fmt.allocPrint(allocator, "Skills (lazy): {s}", .{names.items}), width);
    } else {
        try appendContext(allocator, preview, "Skills: none yet (/learn to add)", width);
    }

    try preview.append(allocator, "");
    if (place.has_agents_md and place.briefing_preview.len > 0) {
        try appendContext(allocator, preview, "Briefing (AGENTS.md)", width);
        try appendContext(allocator, preview, try store_mod.sanitizePublicText(allocator, place.briefing_preview), width);
    } else if (place.has_agents_md) {
        try appendContext(allocator, preview, "Briefing: AGENTS.md present", width);
    } else {
        try appendContext(allocator, preview, "Briefing: no AGENTS.md yet", width);
    }

    var recent_shown: usize = 0;
    for (projection.entries) |entry| {
        if (!entry.recent) continue;
        if (!std.mem.eql(u8, entry.target_root, place.path)) continue;
        if (recent_shown == 0) {
            try preview.append(allocator, "");
            try appendContext(allocator, preview, "Recent outcomes", width);
        }
        const glyph: []const u8 = if (entry.guard.state == .failed or entry.obligation == .failure) "✗" else "✓";
        const line = try std.fmt.allocPrint(allocator, "{s} {s}", .{
            glyph,
            try store_mod.sanitizePublicText(allocator, entry.title),
        });
        try appendContext(allocator, preview, line, width);
        recent_shown += 1;
        if (recent_shown >= 3) break;
    }

    try preview.append(allocator, "");
    try appendContext(allocator, preview, "Enter open space work", width);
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
    if (entry.target_root.len == 0) return "";
    if (spaces.catalog.findByPath(entry.target_root)) |place| {
        return singleLineClean(tmp, place.slug);
    }
    return singleLineClean(tmp, repoLabel(entry.target_root, roots));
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

    if (entry.hat_name) |hat| {
        const safe_hat = try singleLineClean(tmp, hat);
        if (safe_hat.len > 0) {
            if (color) try buf.appendSlice(allocator, pal.guide);
            try buf.appendSlice(allocator, " · ");
            if (color) try buf.appendSlice(allocator, pal.keyword);
            try buf.print(allocator, "[{s}]", .{safe_hat});
            if (color) try buf.appendSlice(allocator, ansi_reset);
        }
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

        const body_src = if (entry.context.len > 0) entry.context else entry.title;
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

    const body_src = if (entry.context.len > 0) entry.context else entry.title;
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

fn formatRecentPrimaryRow(
    tmp: Allocator,
    entry: store_mod.WorkEntry,
    status: RecentStatus,
    focused: bool,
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
    color: bool,
) Allocator.Error![]u8 {
    const scope = try recentScopeTag(tmp, entry, roots, spaces);
    const iso = entry.isolation.name();
    const age = try formatRelativeAge(tmp, entry.recent_ms, wall_ms);
    var parts: std.ArrayList(u8) = .empty;
    try parts.appendSlice(tmp, "     ");
    if (color) try parts.appendSlice(tmp, pal.muted);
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
    if (color) try parts.appendSlice(tmp, pal.default_fg);
    return parts.toOwnedSlice(tmp);
}

fn renderRecentWorkOverlay(
    allocator: Allocator,
    tmp: Allocator,
    projection: store_mod.WorkProjection,
    wl: *WorkListState,
    roots: []const []const u8,
    choices: []const WorkChoice,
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

    const mark = wl.mark(false);
    const header: usize = 3;
    const footer_rows: usize = if (rows >= 6) 2 else if (rows >= 5) 1 else 0;
    const body_end: usize = rows -| footer_rows;
    const body_height: usize = body_end -| header;

    if (rows > 0) {
        const has_spaces = spaces.catalog.places.len > 0;
        const title = if (has_spaces) " Work    Now    Spaces  [Recent]" else " Work    Now    Projects  [Recent]";
        try writeWorkRow(allocator, output, 0, title, cols, if (color) header_bar_bg ++ pal.bold else "");
    }
    if (rows > 1) {
        const subhead = if (choices.len == 0)
            " Outcomes · read only"
        else
            try std.fmt.allocPrint(tmp, " {d} recent outcome{s} · read only", .{
                choices.len,
                if (choices.len == 1) "" else "s",
            });
        try writeWorkRow(allocator, output, 1, subhead, cols, if (color) pal.muted else "");
    }
    if (rows >= header) {
        const rule = try makeRuleRow(allocator, cols, color);
        allocator.free(output[2]);
        output[2] = rule;
    }

    const wall_ms = wl.wall_ms orelse projection.captured_at_ms;
    var visible_entries: usize = 0;

    if (choices.len == 0) {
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
    } else if (cols >= 96 and rows >= 14 and body_height > 0) {
        const left_width = std.math.clamp(cols * 40 / 100, 36, 48);
        const divider_width: usize = 3;
        const right_width = cols -| (left_width + divider_width);
        const rows_per_entry: usize = if (body_height >= 4) 2 else 1;
        visible_entries = @max(1, body_height / rows_per_entry);

        if (mark.top_key) |key| {
            for (choices, 0..) |item, idx| {
                if (item.key.eql(key)) {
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
        try mark.anchor(allocator, if (mark.top < choices.len) choices[mark.top].key else null);

        const selected_entry = if (selected) |idx| choices[idx].entry else null;
        const preview: std.ArrayList([]u8) = if (selected_entry) |entry|
            try buildRecentPreviewRows(tmp, entry, roots, spaces, wall_ms, right_width, color, false)
        else
            .empty;

        const divider = if (color) pal.guide ++ " │ " ++ ansi_reset else " │ ";

        for (0..body_height) |offset| {
            const slot = offset / rows_per_entry;
            const sub_row = offset % rows_per_entry;
            const index = mark.top + slot;
            const has_item = slot < visible_entries and index < choices.len and choices[index].entry != null;
            const focused = has_item and selected != null and selected.? == index;

            const left_cell = if (has_item) blk: {
                const entry = choices[index].entry.?;
                const status = recentStatus(entry);
                const raw_left = if (sub_row == 0)
                    try formatRecentPrimaryRow(tmp, entry, status, focused, color, if (rows_per_entry == 1) try formatRelativeAge(tmp, entry.recent_ms, wall_ms) else "")
                else
                    try formatRecentMetaRow(tmp, entry, status, roots, spaces, wall_ms, color);
                break :blk try padStyledCell(tmp, raw_left, left_width, if (focused) selected_row_bg else "", color);
            } else try padStyledCell(tmp, "", left_width, "", false);

            const right_raw = if (offset < preview.items.len) preview.items[offset] else "";
            const right_cell = try padOrClipRow(tmp, right_raw, right_width);
            const combined = try std.fmt.allocPrint(tmp, "{s}{s}{s}", .{ left_cell, divider, right_cell });
            allocator.free(output[header + offset]);
            output[header + offset] = try padOrClipRow(allocator, combined, cols);

            if (has_item and wl.input_mode == .none) {
                try hits.append(allocator, .{
                    .row = header + offset,
                    .start_col = 0,
                    .end_col = left_width,
                    .action = .{ .select_work_index = index },
                });
            }
        }
    } else if (body_height > 0) {
        const sel_idx = selected orelse 0;
        const sel_entry = choices[sel_idx].entry.?;
        const full_inline = try buildRecentPreviewRows(tmp, sel_entry, roots, spaces, wall_ms, cols, color, true);
        const max_inline: usize = if (body_height >= 10)
            @min(body_height / 2, 7)
        else if (body_height >= 5)
            body_height -| 3
        else
            body_height -| 1;
        const truncated_inline = full_inline.items.len > max_inline and max_inline >= 2;
        const shown_inline_len: usize = if (truncated_inline) max_inline - 1 else @min(full_inline.items.len, max_inline);
        const sel_block_rows: usize = 1 + shown_inline_len + (if (truncated_inline) @as(usize, 1) else 0);

        if (mark.top_key) |key| {
            for (choices, 0..) |item, idx| {
                if (item.key.eql(key)) {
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
        try mark.anchor(allocator, if (mark.top < choices.len) choices[mark.top].key else null);

        var row_cursor: usize = 0;
        var idx: usize = mark.top;
        while (idx < choices.len and row_cursor < body_height) : (idx += 1) {
            const entry = choices[idx].entry orelse continue;
            const focused = idx == sel_idx;
            const status = recentStatus(entry);
            const age = try formatRelativeAge(tmp, entry.recent_ms, wall_ms);
            const trailing = if (focused) "" else if (age.len > 0) age else status.label;
            const primary = try formatRecentPrimaryRow(tmp, entry, status, focused, color, trailing);
            const rendered_primary = try padStyledCell(allocator, primary, cols, if (focused) selected_row_bg else "", color);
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
                for (full_inline.items[0..shown_inline_len]) |line| {
                    if (row_cursor >= body_height) break;
                    allocator.free(output[header + row_cursor]);
                    output[header + row_cursor] = try padOrClipRow(allocator, line, cols);
                    if (wl.input_mode == .none) {
                        try hits.append(allocator, .{
                            .row = header + row_cursor,
                            .start_col = 0,
                            .end_col = cols,
                            .action = .{ .select_work_index = idx },
                        });
                    }
                    row_cursor += 1;
                }
                if (truncated_inline and row_cursor < body_height) {
                    const more = if (color)
                        "    " ++ pal.guide ++ "│ " ++ pal.muted ++ "… (Enter to open full)" ++ ansi_reset
                    else
                        "    │ … (Enter to open full)";
                    allocator.free(output[header + row_cursor]);
                    output[header + row_cursor] = try padOrClipRow(allocator, more, cols);
                    row_cursor += 1;
                }
            }
        }
    }

    if (footer_rows >= 2) {
        if (wl.status_banner) |banner| {
            const toast = try std.fmt.allocPrint(tmp, " {s}", .{banner});
            try writeWorkRow(allocator, output, rows - 2, toast, cols, if (color) pal.muted else "");
        } else {
            const rule = try makeRuleRow(allocator, cols, color);
            allocator.free(output[rows - 2]);
            output[rows - 2] = rule;
        }
    }
    if (footer_rows >= 1) {
        const footer_text = if (choices.len == 0)
            " p Switch · / Find · Esc Close"
        else
            " Enter Open full · ↑/↓ Browse · p Switch · / Find · Esc Close";
        try writeWorkRow(allocator, output, rows - 1, footer_text, cols, if (color) pal.inline_code else "");
    }

    return .{
        .rows = output,
        .hits = try hits.toOwnedSlice(allocator),
        .cursor_row = null,
        .cursor_col = null,
        .total_content_lines = choices.len,
        .viewport_content_lines = visible_entries,
    };
}

pub fn renderWorkLensesWithSpaces(
    allocator: Allocator,
    projection: store_mod.WorkProjection,
    wl: *WorkListState,
    roots: []const []const u8,
    task: ?ProjectTask,
    rows: usize,
    cols: usize,
    color: bool,
    can_undo: bool,
    spaces: SpacesContext,
) Allocator.Error!RenderedOverlay {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const choices = try buildWorkChoicesWithSpaces(tmp, projection, wl, roots, spaces);
    const mark = wl.mark(isRepoIndexWithSpaces(wl, roots, spaces));
    const selected = selectedChoice(choices, mark.*);
    if (selected) |index| {
        if (mark.selected == null or !mark.selected.?.eql(choices[index].key)) try mark.select(allocator, choices[index].key);
    }
    if (wl.tab == .recent and !wl.jumping) {
        return renderRecentWorkOverlay(allocator, tmp, projection, wl, roots, choices, selected, rows, cols, color, spaces);
    }
    const choice = if (selected) |index| choices[index] else null;
    const wide = cols >= 88 and rows >= 16;
    const dock: usize = if (wide or rows < 14 or (choice == null and task == null)) 0 else @min(9, rows - 11);
    const split = if (wide) std.math.clamp(cols * 54 / 100, 45, 64) else cols;
    const preview_width = if (wide) cols - split - 4 else cols -| 2;
    const header: usize = 3;
    const body_end = rows -| 3;
    const list_end = body_end -| dock;
    const list_height = list_end -| header;
    if (mark.top_key) |key| {
        for (choices, 0..) |item, index| {
            if (item.key.eql(key)) {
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
    try mark.anchor(allocator, if (mark.top < choices.len) choices[mark.top].key else null);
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
        const has_spaces = spaces.catalog.places.len > 0;
        const title = if (wl.jumping) " Work  /  Quick-Jump" else if (has_spaces) switch (wl.tab) {
            .now => " Work   [Now]   Spaces   Recent",
            .projects => " Work    Now   [Spaces]  Recent",
            .recent => " Work    Now    Spaces  [Recent]",
        } else switch (wl.tab) {
            .now => " Work   [Now]   Projects   Recent",
            .projects => " Work    Now   [Projects]  Recent",
            .recent => " Work    Now    Projects  [Recent]",
        };
        try writeWorkRow(allocator, output, 0, title, cols, if (color) header_bar_bg ++ pal.bold else "");
    }
    var cursor_col: ?usize = null;
    var cursor_row: ?usize = null;
    if (rows > 1) {
        const subhead = if (wl.jumping)
            try inputLine(tmp, " Find: ", wl.query.items, cols)
        else switch (wl.tab) {
            .now => if (projection.need_you == 0) " Nothing needs you." else try std.fmt.allocPrint(tmp, " {d} need you", .{projection.need_you}),
            .projects => if (activeProjectWithSpaces(wl, roots, spaces)) |root| blk: {
                if (spaces.catalog.findByPath(root)) |place| {
                    break :blk try std.fmt.allocPrint(tmp, " {s} ({s})", .{
                        try store_mod.sanitizePublicText(tmp, place.slug),
                        place.kind.label(),
                    });
                }
                break :blk try std.fmt.allocPrint(tmp, " {s}", .{try store_mod.sanitizePublicText(tmp, repoLabel(root, roots))});
            } else if (spaces.catalog.places.len > 0) blk: {
                const area_count = spaces.catalog.countKind(.area);
                const proj_count = spaces.catalog.countKind(.project);
                break :blk try std.fmt.allocPrint(tmp, " Spaces ({d} {s} · {d} {s}) · /area new to add", .{
                    area_count,
                    if (area_count == 1) "area" else "areas",
                    proj_count,
                    if (proj_count == 1) "project" else "projects",
                });
            } else " Projects by target",
            .recent => " Outcomes · read only",
        };
        try writeWorkRow(allocator, output, 1, subhead, cols, if (color) pal.muted else "");
        if (wl.jumping and cols != 0) {
            cursor_row = 2;
            cursor_col = @min(cols, codeshape.displayWidth(subhead) + 1);
        }
    }
    if (rows >= header) {
        const rule = try makeRuleRow(allocator, cols, color);
        allocator.free(output[2]);
        output[2] = rule;
    }

    const wall_ms = wl.wall_ms orelse projection.captured_at_ms;
    var preview: std.ArrayList([]const u8) = .empty;
    if (wide or dock > 0) {
        if (task) |milestone| {
            const milestone_label = if (milestone.heading.len == 0) "Next in TASKS.md" else try std.fmt.allocPrint(tmp, "Next · {s}", .{milestone.heading});
            try appendContext(tmp, &preview, milestone_label, preview_width);
            try appendContext(tmp, &preview, milestone.title, preview_width);
            if (milestone.check.len > 0) try appendContext(tmp, &preview, try std.fmt.allocPrint(tmp, "Check: {s}", .{milestone.check}), preview_width);
            try preview.append(tmp, "");
        }
        if (choice != null and choice.?.entry != null) {
            const entry = choice.?.entry.?;
            if (try side_rail.subtitle(tmp, entry, wall_ms)) |detail| {
                try appendContext(tmp, &preview, try store_mod.sanitizePublicText(tmp, detail), preview_width);
            }
            try appendContext(tmp, &preview, if (entry.obligation == .answer) "Decision" else "Context", preview_width);
            try appendContext(tmp, &preview, if (entry.context.len == 0) entry.title else entry.context, preview_width);
            if (entry.evidence.len > 0) try appendContext(tmp, &preview, try std.fmt.allocPrint(tmp, "Recorded evidence: {s}", .{entry.evidence}), preview_width);
            if (!entry.recent and entry.obligation != .answer) try appendContext(tmp, &preview, entry.next_action, preview_width);
            try preview.append(tmp, "");
            const root = try store_mod.sanitizePublicText(tmp, repoLabel(entry.target_root, roots));
            try appendContext(tmp, &preview, try std.fmt.allocPrint(tmp, "{s} · {s} / {s}", .{ root, entry.location.describe(), entry.isolation.name() }), preview_width);
        } else if (choice != null and choice.?.key == .repo) {
            try appendPlaceInspector(tmp, &preview, choice.?.key.repo, projection, spaces, preview_width);
        } else if (wl.tab == .projects and !wl.jumping) {
            if (activeProjectWithSpaces(wl, roots, spaces)) |active_root| {
                try appendPlaceInspector(tmp, &preview, active_root, projection, spaces, preview_width);
            }
        }
    }

    for (0..list_height) |offset| {
        const index = mark.top + offset;
        const item: ?WorkChoice = if (index < choices.len) choices[index] else null;
        const focused = selected != null and selected.? == index;
        const left = if (item) |value| blk: {
            const indicator = if (focused) "›" else " ";
            if (value.entry) |entry| {
                const repo = if (wl.jumping or ((wl.tab == .now or wl.tab == .recent) and roots.len > 1)) try store_mod.sanitizePublicText(tmp, repoLabel(entry.target_root, roots)) else "";
                if (entry.armed() or entry.overdue_ms != null) {
                    const detail = (try side_rail.subtitle(tmp, entry, wall_ms)) orelse "";
                    break :blk try std.fmt.allocPrint(tmp, " {s} {s} #{d} {s} · {s}", .{
                        indicator, side_rail.glyph(entry), entry.numeric_id, try store_mod.sanitizePublicText(tmp, detail), entry.title,
                    });
                }
                break :blk try std.fmt.allocPrint(tmp, " {s} {s} #{d} {s}{s}{s}", .{ indicator, workStatus(entry), entry.numeric_id, repo, if (repo.len > 0) " · " else "", entry.title });
            }
            break :blk try formatSpaceRowLabel(tmp, indicator, value.key.repo, roots, projection, spaces);
        } else if (offset == 0 and choices.len == 0) (if (wl.jumping) " No matches." else switch (wl.tab) {
            .now => " All clear",
            .projects => if (spaces.catalog.places.len > 0) " No active work in this space." else " No active projects.",
            .recent => " No recorded outcomes yet.",
        }) else "";
        const style = if (!color) "" else if (focused) selected_row_bg else if (item != null and item.?.entry != null and item.?.entry.?.obligation == .answer) pal.number else "";
        const left_clipped = try padOrClipRow(tmp, left, split -| 1);
        if (wide) {
            const right = if (offset < preview.items.len) preview.items[offset] else "";
            const right_clipped = try padOrClipRow(tmp, right, preview_width);
            const padding = try tmp.alloc(u8, split - codeshape.displayWidth(left_clipped));
            @memset(padding, ' ');
            const combined = try std.fmt.allocPrint(tmp, "{s}{s}{s}{s}{s} │ {s}{s}{s}{s}", .{
                style,                         left_clipped,                                 padding,       if (color) ansi_reset else "", if (color) pal.guide else "",
                if (color) ansi_reset else "", if (color and offset != 0) pal.muted else "", right_clipped, if (color) ansi_reset else "",
            });
            try writeWorkRow(allocator, output, header + offset, combined, cols, "");
        } else try writeWorkRow(allocator, output, header + offset, left_clipped, cols, style);
        if (item != null and wl.input_mode == .none) try hits.append(allocator, .{
            .row = header + offset,
            .start_col = 0,
            .end_col = split,
            .action = .{ .select_work_index = index },
        });
    }
    if (dock > 0) {
        const rule = try makeRuleRow(allocator, cols, color);
        allocator.free(output[list_end]);
        output[list_end] = rule;
        for (preview.items[0..@min(dock - 1, preview.items.len)], 0..) |line, index| {
            try writeWorkRow(allocator, output, list_end + index + 1, try std.fmt.allocPrint(tmp, " {s}", .{line}), cols, if (color and index > 0) pal.muted else "");
        }
    }
    if (rows >= 6) {
        const ambient = if (wl.tab == .now and !wl.jumping and projection.ambient > 0)
            try std.fmt.allocPrint(tmp, " {d} in background", .{projection.ambient})
        else
            "";
        try writeWorkRow(allocator, output, rows - 3, ambient, cols, if (color) pal.muted else "");
        if (wl.input_mode != .none) {
            const label = try std.fmt.allocPrint(tmp, " {s} {s}: ", .{ if (wl.input_mode == .answer) "Answer" else "Steer", wl.target_label orelse "" });
            const line = try inputLine(tmp, label, wl.input_buf.items, cols);
            try writeWorkRow(allocator, output, rows - 1, line, cols, "");
            cursor_row = rows;
            cursor_col = @min(cols, codeshape.displayWidth(line) + 1);
        } else {
            const actions = if (wl.tab != .recent and !wl.jumping and choice != null and choice.?.entry != null) choice.?.entry.?.actions else store_mod.WorkActions{};
            const tail = if (wl.jumping) "Enter jump · Esc cancel" else "Enter open · p lens · r jump · Esc";
            const footer = try workActionLine(tmp, actions, tail);
            try writeWorkRow(allocator, output, rows - 1, footer, cols, if (color) pal.inline_code else "");
        }
        const toast = try std.fmt.allocPrint(tmp, " {s}{s}", .{ wl.status_banner orelse "", if (can_undo and wl.tab != .recent and !wl.jumping and wl.input_mode == .none) " · u Undo" else "" });
        try writeWorkRow(allocator, output, rows - 2, toast, cols, if (color) pal.muted else "");
    }
    return .{
        .rows = output,
        .hits = try hits.toOwnedSlice(allocator),
        .cursor_row = cursor_row,
        .cursor_col = cursor_col,
        .total_content_lines = choices.len,
        .viewport_content_lines = list_height,
    };
}

fn inputLine(allocator: Allocator, label: []const u8, text: []const u8, cols: usize) Allocator.Error![]const u8 {
    const prefix = try padOrClipRow(allocator, label, cols -| @min(cols / 3, 14) -| 1);
    const available = cols -| codeshape.displayWidth(prefix) -| 1;
    var start: usize = 0;
    var width = codeshape.displayWidth(text);
    while (start < text.len and width > available) {
        const end = @min(text.len, start + codeshape.utf8SequenceLen(text[start]));
        width -|= codeshape.displayWidth(text[start..end]);
        start = end;
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, text[start..] });
}

fn inspectorProvenance(allocator: Allocator, tr: TranscriptSnapshot, cols: usize) Allocator.Error![]u8 {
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
    const basename = std.fs.path.basename(target.repo);
    const repo = try store_mod.sanitizePublicText(allocator, if (basename.len == 0) target.repo else basename);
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
            try appendInspectorStyledLiteral(allocator, lines, "Watch", cmd, safe_cols, color);
        }
        if (trigger.barrier) |barrier| {
            const ids = try std.mem.join(tmp, ", ", barrier.after);
            const safe = try store_mod.sanitizePublicText(tmp, ids);
            const lbl = try std.fmt.allocPrint(tmp, "Barrier ({s})", .{@tagName(barrier.mode)});
            try appendInspectorStyledLiteral(allocator, lines, lbl, safe, safe_cols, color);
        }
        if (trigger.idle_policy != .any) {
            try appendInspectorStyledLiteral(
                allocator,
                lines,
                "Trigger",
                if (trigger.idle_policy == .when_idle) "when idle" else "on return",
                safe_cols,
                color,
            );
        }
    }
    if (tr.workflow.loop_spec) |loop| {
        const label = try store_mod.sanitizePublicText(tmp, loop.preset orelse "custom");
        try appendInspectorStyledLiteral(allocator, lines, "Loop", label, safe_cols, color);
        try appendInspectorStyledLiteral(allocator, lines, "State file", loop.state_file, safe_cols, color);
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
    if (ev.workflow) |workflow| switch (workflow) {
        .wake_probe => |probe| return std.fmt.allocPrint(allocator, "[{s}] #{d} · exit {?d}{s}", .{
            ev.kind.label(),
            probe.probe_count,
            probe.exit_code,
            if (probe.timed_out) " · timed out" else "",
        }),
        .hat_transition => |transition| return std.fmt.allocPrint(allocator, "[{s}] {s} · {s}", .{
            ev.kind.label(),
            try store_mod.sanitizePublicText(tmp, transition.event),
            ev.text,
        }),
        else => {},
    };
    return std.fmt.allocPrint(allocator, "[{s}] {s}", .{ ev.kind.label(), ev.text });
}

fn renderWakeFooterButtons(
    allocator: Allocator,
    tmp: Allocator,
    out_rows: [][]u8,
    hits: *std.ArrayList(OverlayHitRegion),
    entry: store_mod.WorkEntry,
    f_row: usize,
    footer_rows: usize,
    safe_cols: usize,
) Allocator.Error!void {
    const buttons = side_rail.Actions.init(entry, entry.workflow.handoff_packet != null);
    var footer: std.ArrayList(u8) = .empty;
    var row = f_row;
    for (buttons.slice()) |action| {
        const label = action.inspectorLabel();
        if (footer.items.len > 0 and footer.items.len + label.len > safe_cols and row == f_row and footer_rows == 2) {
            const rendered = try padOrClipRow(allocator, footer.items, safe_cols);
            allocator.free(out_rows[row]);
            out_rows[row] = rendered;
            footer.clearRetainingCapacity();
            row -= 1;
        }
        const start = footer.items.len;
        try footer.appendSlice(tmp, label);
        if (footer.items.len <= safe_cols) try hits.append(allocator, .{
            .row = row,
            .start_col = start,
            .end_col = footer.items.len,
            .action = .{ .wake_action = .{ .action = action, .guard = entry.guard } },
        });
        try footer.appendSlice(tmp, " ");
    }
    const rendered = try padOrClipRow(allocator, footer.items, safe_cols);
    allocator.free(out_rows[row]);
    out_rows[row] = rendered;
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
        if (color) try hdr.appendSlice(allocator, pal.normal_weight ++ pal.muted);
        if (maybe_tr) |tr| {
            try hdr.print(allocator, "  ·  #{d} ", .{tr.numeric_id});
            if (color) try hdr.appendSlice(allocator, pal.default_fg ++ pal.bold);
            try hdr.appendSlice(allocator, tr.title);
        } else {
            try hdr.appendSlice(allocator, "  ·  Delegation unavailable");
        }
        if (color) try hdr.appendSlice(allocator, ansi_reset);
        allocator.free(out_rows[0]);
        out_rows[0] = try padStyledCell(allocator, hdr.items, safe_cols, if (color) header_bar_bg else "", color);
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
            const provenance = try inspectorProvenance(allocator, tr, safe_cols);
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
    const footer_rows: usize = if (safe_rows >= 6) 2 else if (safe_rows >= 5) 1 else 0;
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

            for (tr.events) |ev| {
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
        tp.follow_bottom = if (maybe_tr) |tr| tr.workflow.handoff_packet == null else true;
        tp.scroll_top = if (tp.follow_bottom) max_scroll else 0;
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
        out_rows[safe_rows - 2] = if (tp.status_banner != null)
            try padOrClipRow(allocator, tp.status_banner.?, safe_cols)
        else
            try makeRuleRow(allocator, safe_cols, color);
    }
    if (footer_rows >= 1) {
        const f_row = safe_rows - 1;
        if (tp.input_mode != .none) {
            const label = try std.fmt.allocPrint(tmp, "{s} {s}: ", .{ if (tp.input_mode == .answer) "Answer" else "Steer", tp.target_label orelse tp.delegation_id });
            const line = try inputLine(tmp, label, tp.input_buf.items, safe_cols);
            const rendered = try padOrClipRow(allocator, line, safe_cols);
            allocator.free(out_rows[f_row]);
            out_rows[f_row] = rendered;
            cursor_row = f_row + 1;
            cursor_col = @min(codeshape.displayWidth(line) + 1, safe_cols);
        } else {
            const actions = if (tp.work_read_only) store_mod.WorkActions{} else if (tp.work_entry) |entry| entry.actions else store_mod.WorkActions{};
            if (tp.work_entry != null and (actions.run_now or actions.snooze or actions.cancel or actions.drop)) {
                try renderWakeFooterButtons(allocator, tmp, out_rows, &hits, tp.work_entry.?, f_row, footer_rows, safe_cols);
            } else {
                const footer = try workActionLine(allocator, actions, if (tp.evidence_view) "v Transcript · Esc back" else "v Evidence · Esc back");
                defer allocator.free(footer);
                try writeWorkRow(allocator, out_rows, f_row, footer, safe_cols, if (color) pal.inline_code else "");
            }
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
                const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 10, cols, color);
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
    const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 10, 28, false);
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
        const transcript = try renderTranscriptPeekOverlay(allocator, tr, &tp, 22, cols, false);
        defer transcript.deinit(allocator);
        try std.testing.expectEqualStrings("Evidence · rev 0 · gen 1 · 3 refs", transcript.rows[3]);

        tp.evidence_view = true;
        tp.scroll_top = 0;
        tp.follow_bottom = false;
        const evidence = try renderTranscriptPeekOverlay(allocator, tr, &tp, 22, cols, false);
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
            const rendered = try renderWorkLenses(allocator, projection, &state, roots, null, 26, cols, color, false);
            defer rendered.deinit(allocator);
            for (rendered.rows) |row| try std.testing.expect(codeshape.displayWidth(row) <= cols);
            try std.testing.expect(std.mem.indexOf(u8, rendered.rows[3], "Answer #1") != null);
            const preview_row: usize = if (cols < 88) 16 else 4;
            try std.testing.expect(std.mem.indexOf(u8, rendered.rows[preview_row], "Keep v1 opt-in?") != null);
        }
    }
}

test "Projects finds the next unchecked item and its own verification criterion" {
    const task = ProjectTask.scan("# Release\n```md\n- [ ] Not a task\n```\n- [x] Done\n- [ ] **Ship API.** **Check:** Run the fixture.\n- [ ] Another item\n");
    try std.testing.expectEqualStrings("Release", task.heading);
    try std.testing.expectEqualStrings("Ship API.", task.title);
    try std.testing.expectEqualStrings("Run the fixture.", task.check);
}

test "Spaces view renders Areas and Projects with Zero-Hop Place Inspector" {
    const allocator = std.testing.allocator;
    var skill = places_mod.PlaceSkill{
        .name = try allocator.dupe(u8, "backup-check"),
        .description = try allocator.dupe(u8, "Verify nightly PBS snapshots"),
    };
    const skills_slice = try allocator.alloc(places_mod.PlaceSkill, 1);
    skills_slice[0] = skill;
    skill = undefined;

    const places = try allocator.alloc(places_mod.Place, 2);
    places[0] = .{
        .slug = try allocator.dupe(u8, "homelab"),
        .kind = .area,
        .path = try allocator.dupe(u8, "/tmp/assistant/areas/homelab"),
        .summary = try allocator.dupe(u8, "Proxmox cluster and backups"),
        .briefing_preview = try allocator.dupe(u8, "Proxmox 3-node cluster and Tailscale mesh."),
        .skills = skills_slice,
        .has_agents_md = true,
        .has_tasks_md = false,
    };
    places[1] = .{
        .slug = try allocator.dupe(u8, "simple-agent"),
        .kind = .project,
        .path = try allocator.dupe(u8, "/tmp/repos/simple-agent"),
        .summary = try allocator.dupe(u8, "Zig coding agent"),
        .briefing_preview = try allocator.dupe(u8, "Lean Zig terminal agent."),
        .has_agents_md = true,
        .has_tasks_md = true,
    };
    const catalog: places_mod.PlaceCatalog = .{ .places = places };
    defer catalog.deinit(allocator);

    var store = store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    var projection = try store.workProjection();
    defer projection.deinit();

    const roots = try buildSpaceRoots(allocator, projection, catalog);
    defer allocator.free(roots);

    var wl = WorkListState{ .tab = .projects };
    defer wl.deinit(allocator);

    const rendered = try renderWorkLensesWithSpaces(
        allocator,
        projection,
        &wl,
        roots,
        null,
        24,
        110,
        false,
        false,
        .{ .catalog = catalog },
    );
    defer rendered.deinit(allocator);

    const joined = try std.mem.join(allocator, "\n", rendered.rows);
    defer allocator.free(joined);

    try std.testing.expect(std.mem.indexOf(u8, joined, "[Spaces]") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "[area] homelab") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "[proj] simple-agent") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "homelab · area") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "Briefing (AGENTS.md)") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "backup-check") != null);
}

test "Spaces inspector surfaces recent outcomes for the selected Space without cross-space bleed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const places = try allocator.alloc(places_mod.Place, 2);
    places[0] = .{
        .slug = try allocator.dupe(u8, "homelab"),
        .kind = .area,
        .path = try allocator.dupe(u8, "/tmp/assistant/areas/homelab"),
        .summary = try allocator.dupe(u8, "Proxmox cluster"),
        .briefing_preview = try allocator.dupe(u8, "Proxmox cluster."),
        .has_agents_md = true,
    };
    places[1] = .{
        .slug = try allocator.dupe(u8, "home"),
        .kind = .area,
        .path = try allocator.dupe(u8, "/tmp/assistant/areas/home"),
        .summary = try allocator.dupe(u8, "House maintenance"),
        .briefing_preview = try allocator.dupe(u8, "House maintenance."),
        .has_agents_md = true,
    };
    const catalog: places_mod.PlaceCatalog = .{ .places = places };
    defer catalog.deinit(allocator);

    var store = store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    const ref1 = try store.createJob(.{
        .title = "Upgrade Tailscale on pve-02",
        .goal = "Upgrade Tailscale",
        .cwd = "/tmp/assistant/areas/homelab",
        .repo_root = "/tmp/assistant/areas/homelab",
        .recipient_kind = .user,
    });
    defer ref1.deinit(allocator);
    if (try store.claimNextQueued()) |claimed| {
        defer claimed.deinit(allocator);
        _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{ .finish = "Upgraded cleanly" });
        var before = try store.workProjection();
        defer before.deinit();
        const receipt = try store.handleAtRevision(claimed.id, before.find(claimed.id).?.guard, 1000);
        receipt.deinit(allocator);
    }

    const ref2 = try store.createJob(.{
        .title = "Order HVAC filters",
        .goal = "Order filters",
        .cwd = "/tmp/assistant/areas/home",
        .repo_root = "/tmp/assistant/areas/home",
        .recipient_kind = .user,
    });
    defer ref2.deinit(allocator);
    if (try store.claimNextQueued()) |claimed| {
        defer claimed.deinit(allocator);
        _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{ .finish = "Ordered" });
        var before = try store.workProjection();
        defer before.deinit();
        const receipt = try store.handleAtRevision(claimed.id, before.find(claimed.id).?.guard, 1000);
        receipt.deinit(allocator);
    }

    var projection = try store.workProjection();
    defer projection.deinit();
    const roots = try buildSpaceRoots(allocator, projection, catalog);
    defer allocator.free(roots);

    var wl = WorkListState{ .tab = .projects };
    defer wl.deinit(allocator);
    try wl.mark(true).select(allocator, .{ .repo = "/tmp/assistant/areas/homelab" });

    const rendered = try renderWorkLensesWithSpaces(
        allocator,
        projection,
        &wl,
        roots,
        null,
        28,
        110,
        false,
        false,
        .{ .catalog = catalog },
    );
    defer rendered.deinit(allocator);

    const joined = try std.mem.join(allocator, "\n", rendered.rows);
    defer allocator.free(joined);

    try std.testing.expect(std.mem.indexOf(u8, joined, "Recent outcomes") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "Upgrade Tailscale on pve-02") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "Order HVAC filters") == null);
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

    const wide_first = try renderWorkLenses(allocator, projection, &wl, roots, null, 24, 112, true, false);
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

    try wl.mark(false).select(allocator, .{ .job = done_job.id });
    const wide_second = try renderWorkLenses(allocator, projection, &wl, roots, null, 24, 112, true, false);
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

    const narrow = try renderWorkLenses(allocator, projection, &wl, roots, null, 24, 64, false, false);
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
        const rendered = try renderWorkLenses(allocator, empty_proj, &wl_empty, &.{}, null, 18, 100, false, false);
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
        const rendered = try renderWorkLenses(allocator, projection, &wl, roots, null, 20, cols, false, false);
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

        const overlay = try renderTranscriptPeekOverlay(allocator, tr, &tp, 34, 84, color);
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
    try std.testing.expectEqualStrings(" Work · Fix auth 字界👋🏽 flow · running ›", wide);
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
        " Work · 1 need you · 1 running · 1 waiting · 1 queued · 1 armed · ◷ #5 In 30s ›",
        full,
    );
    try std.testing.expect(codeshape.displayWidth(full) <= 96);

    const narrow = (try formatWorkCueAt(allocator, projection, 42, false, 10_000)).?;
    defer allocator.free(narrow);
    try std.testing.expectEqualStrings(" Work · 1 need you · 1 running · +3 ›", narrow);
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
