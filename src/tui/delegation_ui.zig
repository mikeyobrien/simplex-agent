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
        var fence: ?struct { char: u8, len: usize } = null;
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
    const end = codeshape.nextColumnEnd(text, max_cols - 1);
    return std.fmt.allocPrint(allocator, "{s}…", .{text[0..end]});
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

pub fn formatWorkCue(allocator: Allocator, projection: store_mod.WorkProjection, cols: usize, color: bool) Allocator.Error!?[]u8 {
    return formatWorkCueAt(allocator, projection, cols, color, projection.captured_at_ms);
}

pub fn formatWorkCueAt(allocator: Allocator, projection: store_mod.WorkProjection, cols: usize, color: bool, now_ms: i64) Allocator.Error!?[]u8 {
    if (projection.need_you == 0 and projection.ambient == 0) return null;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(tmp, " Work");
    if (projection.need_you != 0) try text.print(tmp, " · {d} need you", .{projection.need_you});
    if (projection.armed_count != 0) {
        try text.print(tmp, " · {d} armed", .{projection.armed_count});
        for (projection.entries) |entry| {
            if (!entry.armed()) continue;
            const detail = (try side_rail.subtitle(tmp, entry, now_ms)) orelse "";
            try text.print(tmp, " · {s} #{d} {s}", .{ side_rail.glyph(entry), entry.numeric_id, try store_mod.sanitizePublicText(tmp, detail) });
        }
    }
    try text.appendSlice(tmp, " ›");
    const clipped = try padOrClipRow(allocator, text.items, cols);
    if (!color) return clipped;
    defer allocator.free(clipped);
    return try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ if (projection.need_you == 0) pal.muted else pal.number, clipped, ansi_reset });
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
    active_focus_path: ?[]const u8 = null,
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

fn isFocusedPath(active_focus_path: ?[]const u8, root: []const u8) bool {
    const focus = active_focus_path orelse return false;
    return std.mem.eql(u8, std.mem.trimEnd(u8, focus, "/"), std.mem.trimEnd(u8, root, "/"));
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
    const focused_marker = if (isFocusedPath(spaces.active_focus_path, root)) "* " else "";
    if (place_opt) |place| {
        const tag = if (place.kind == .area) "[area]" else "[proj]";
        const act = spaceActivity(projection, root);
        const safe_slug = try store_mod.sanitizePublicText(allocator, place.slug);
        if (act.needs_you > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s}{s} · {d} need you", .{ indicator, tag, focused_marker, safe_slug, act.needs_you });
        }
        if (act.running > 0 and act.scheduled > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s}{s} · {d} running · {d} wakes", .{ indicator, tag, focused_marker, safe_slug, act.running, act.scheduled });
        }
        if (act.running > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s}{s} · {d} running", .{ indicator, tag, focused_marker, safe_slug, act.running });
        }
        if (act.scheduled > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s}{s} · {d} wakes", .{ indicator, tag, focused_marker, safe_slug, act.scheduled });
        }
        if (place.skills.len > 0) {
            return std.fmt.allocPrint(allocator, " {s} {s} {s}{s} · {d} {s}", .{
                indicator,
                tag,
                focused_marker,
                safe_slug,
                place.skills.len,
                if (place.skills.len == 1) "skill" else "skills",
            });
        }
        return std.fmt.allocPrint(allocator, " {s} {s} {s}{s}", .{ indicator, tag, focused_marker, safe_slug });
    }
    return std.fmt.allocPrint(allocator, " {s} {s}{s}", .{ indicator, focused_marker, try store_mod.sanitizePublicText(allocator, repoLabel(root, roots)) });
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
        try appendContext(allocator, preview, "Enter to open space · f to toggle focus lens", width);
        return;
    };

    const focused = isFocusedPath(spaces.active_focus_path, place.path);
    const title = try std.fmt.allocPrint(allocator, "{s} · {s}{s}", .{
        try store_mod.sanitizePublicText(allocator, place.slug),
        place.kind.label(),
        if (focused) " · focus lens" else "",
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
    try appendContext(allocator, preview, if (focused) "Enter open work · f clear focus lens" else "Enter open work · f set focus lens", width);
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
            const tail = if (wl.jumping)
                "Enter jump · Esc cancel"
            else if (spaces.catalog.places.len > 0 and wl.tab != .recent and choice != null)
                "Enter open · f focus · p lens · r jump · Esc"
            else
                "Enter open · p lens · r jump · Esc";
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

fn appendWorkflowDetails(
    allocator: Allocator,
    tmp: Allocator,
    lines: *std.ArrayList([]u8),
    work_entry: ?store_mod.WorkEntry,
    wall_ms: i64,
    tr: TranscriptSnapshot,
    safe_cols: usize,
) Allocator.Error!void {
    if (work_entry) |entry| if (try side_rail.subtitle(tmp, entry, wall_ms)) |detail| {
        try appendInspectorLiteral(allocator, lines, try store_mod.sanitizePublicText(tmp, detail), safe_cols);
    };
    if (tr.workflow.wake) |wake| {
        const trigger = wake.trigger;
        if (trigger.watch) |probe| {
            const cmd = try store_mod.sanitizePublicText(tmp, probe.cmd);
            try appendInspectorLiteral(allocator, lines, try std.fmt.allocPrint(tmp, "Watch: {s}", .{cmd}), safe_cols);
        }
        if (trigger.barrier) |barrier| {
            const ids = try std.mem.join(tmp, ", ", barrier.after);
            const safe = try store_mod.sanitizePublicText(tmp, ids);
            try appendInspectorLiteral(allocator, lines, try std.fmt.allocPrint(tmp, "Barrier ({s}): {s}", .{ @tagName(barrier.mode), safe }), safe_cols);
        }
        if (trigger.idle_policy != .any) {
            try appendInspectorLiteral(allocator, lines, if (trigger.idle_policy == .when_idle) "Trigger: when idle" else "Trigger: on return", safe_cols);
        }
    }
    if (tr.workflow.loop_spec) |loop| {
        const label = try store_mod.sanitizePublicText(tmp, loop.preset orelse "custom");
        try appendInspectorLiteral(allocator, lines, try std.fmt.allocPrint(tmp, "Loop: {s}", .{label}), safe_cols);
        try appendInspectorLiteral(allocator, lines, try std.fmt.allocPrint(tmp, "State file: {s}", .{loop.state_file}), safe_cols);
    }
    if (tr.workflow.handoff_packet) |packet| {
        try appendInspectorLiteral(allocator, lines, "Handoff packet", safe_cols);
        try appendInspectorLiteral(allocator, lines, try std.fmt.allocPrint(tmp, "Goal: {s}", .{try store_mod.sanitizePublicText(tmp, packet.goal)}), safe_cols);
        if (packet.context) |context| {
            const safe = try store_mod.sanitizePublicText(tmp, context);
            try appendInspectorLiteral(allocator, lines, try std.fmt.allocPrint(tmp, "Context: {s}", .{safe}), safe_cols);
        }
        for (packet.refs) |ref| {
            try appendInspectorLiteral(allocator, lines, try std.fmt.allocPrint(tmp, "Ref: {s}", .{try store_mod.sanitizePublicText(tmp, ref)}), safe_cols);
        }
        const stop_text = if (packet.stop_condition.len == 0) "Not set" else try store_mod.sanitizePublicText(tmp, packet.stop_condition);
        try appendInspectorLiteral(allocator, lines, try std.fmt.allocPrint(tmp, "Stop condition: {s}", .{stop_text}), safe_cols);
        try appendInspectorLiteral(allocator, lines, try std.fmt.allocPrint(tmp, "State file: {s}", .{try store_mod.sanitizePublicText(tmp, packet.state_file orelse "Not set")}), safe_cols);
        try appendInspectorLiteral(allocator, lines, "", safe_cols);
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
            try appendWorkflowDetails(allocator, tmp, &lines, tp.work_entry, tp.wall_ms, tr, safe_cols);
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
                const rendered = try padOrClipRow(allocator, footer, safe_cols);
                allocator.free(out_rows[f_row]);
                out_rows[f_row] = rendered;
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

test "Spaces view renders Areas and Projects with Zero-Hop Place Inspector and focus marker" {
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
        .{ .catalog = catalog, .active_focus_path = "/tmp/assistant/areas/homelab" },
    );
    defer rendered.deinit(allocator);

    const joined = try std.mem.join(allocator, "\n", rendered.rows);
    defer allocator.free(joined);

    try std.testing.expect(std.mem.indexOf(u8, joined, "[Spaces]") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "[area] * homelab") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "[proj] simple-agent") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "homelab · area · focus lens") != null);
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
