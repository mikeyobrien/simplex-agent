const kitty = @import("kitty.zig");
const image = @import("../image.zig");
const std = @import("std");
const annotations_mod = @import("annotations.zig");
const clipboard_mod = @import("clipboard.zig");
const codeshape = @import("../codeshape/codeshape.zig");
const composer_mod = @import("composer.zig");
const DelegationQueued = @import("../assistant/queued.zig").Queued;
const inline_answer = @import("inline_answer.zig");
const side_rail = @import("side_rail.zig");
const delegation_ui = @import("delegation_ui.zig");
const assistant_store_mod = @import("../assistant/store.zig");
const places_mod = @import("../assistant/places.zig");
const scroll_mod = @import("scroll.zig");
const slash_menu = @import("slash_menu.zig");
const tool_card_mod = @import("tool_card.zig");
const rex_mod = @import("../rex.zig");
const instructions_mod = @import("../instructions.zig");
const skills_mod = @import("../skills.zig");

const Composer = composer_mod.Composer;
const PromptHistory = composer_mod.PromptHistory;
const ScrollState = scroll_mod.ScrollState;
pub const ToolCard = tool_card_mod.ToolCard;
pub const ToolReasoningMode = tool_card_mod.ToolReasoningMode;
pub const ToolState = tool_card_mod.ToolState;

pub const max_line = 512;
pub const max_pending = composer_mod.max_pending;
pub const max_viewport_rows = 1024;
pub const separator_char = "─";
pub const prompt_prefix = "> ";
pub const assistant_prompt_prefix = "⋔ ";
pub const prompt_prefix_cols: usize = 2;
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
const exit_armed_border_style = "\x1b[2;33m";
const exit_armed_label_style = "\x1b[0;33m";
const failed_border_style = "\x1b[2;31m";
const failed_label_style = "\x1b[0;31m";
const done_border_style = "\x1b[2m" ++ codeshape.palette.string;
const done_label_style = "\x1b[0m" ++ codeshape.palette.string;
pub const user_band_bg = "\x1b[48;2;24;38;54m";
pub const queued_user_band_bg = "\x1b[48;2;56;44;18m";
pub const failed_user_band_bg = "\x1b[48;2;64;24;28m";
const handoff_band_bg = "\x1b[48;2;24;44;30m";
const placeholder_fg = "\x1b[38;2;111;111;111m";
const default_fg = "\x1b[39m";
const ansi_reset = "\x1b[0m";
const right_badge_chrome_cols = 3;
const right_badge_min_leading_cols = 2;
const right_badge_min_overhead = right_badge_chrome_cols + right_badge_min_leading_cols;
const cwd_badge_max_bytes = std.fs.max_path_bytes;
const separator_buffer_capacity = max_line * separator_char.len + cwd_badge_max_bytes + 160;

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
    delegation_queued,
    handoff_sent,
    turn_summary,
};

pub const Entry = struct {
    kind: EntryKind,
    text: []u8,
    queued: bool = false,
    failed_reason: ?[]u8 = null,
    images: []const image.Attachment = &.{},
    image_revision: u64 = 0,
    tool_card: ?ToolCard = null,
    delegation_id: ?[]u8 = null,

    fn isTool(self: Entry) bool {
        return self.kind == .tool_card or self.kind == .delegation_queued;
    }

    fn deinit(self: *const Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        if (self.failed_reason) |reason| allocator.free(reason);
        image.free(allocator, self.images);
        if (self.tool_card) |*card| card.deinit(allocator);
        if (self.delegation_id) |id| allocator.free(id);
    }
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
        started_at_ms: ?i64 = null,
        elapsed_ms: u64 = 0,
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
    work_row: ?usize = null,
    answer_rows: usize = 0,
    slash_rows: usize = 0,
    separator_row: ?usize,
    prompt_start_row: usize,
    prompt_rows: usize,
    bottom_separator_row: ?usize,

    fn messageRowOffset(self: Layout, row: usize) ?usize {
        if (row < self.first_message_row or row >= self.header_rows + self.history_rows) return null;
        return row - self.first_message_row;
    }
};

pub const PendingInputs = struct {
    held: usize = 0,
    parked: usize = 0,
    handoffs: usize = 0,
};

pub const DeepenClick = enum {
    none,
    start,
    cancel,
    undo,
};

const DeepenState = struct {
    available: bool = true,
    running: bool = false,
    frame: usize = 0,
    started_ms: i64 = 0,
    elapsed_ms: u64 = 0,
    tool_count: usize = 0,
    activity: ?[]u8 = null,
    undo_draft: ?[]u8 = null,
    remote_can_undo: bool = false,
    pending_click: DeepenClick = .none,

    fn deinit(self: *DeepenState, allocator: std.mem.Allocator) void {
        if (self.activity) |label| allocator.free(label);
        if (self.undo_draft) |draft| allocator.free(draft);
        self.* = .{};
    }
};

pub const FileLinkAnchor = struct {
    entry_index: usize,
    occurrence_index: usize,

    pub fn eql(self: FileLinkAnchor, other: FileLinkAnchor) bool {
        return self.entry_index == other.entry_index and self.occurrence_index == other.occurrence_index;
    }
};

pub const RenderedFileLinkSpan = struct {
    rendered_row: usize,
    start_col: usize,
    end_col: usize,
    entry_index: usize,
    occurrence_index: usize,
    raw_uri: []u8,
    line: ?usize = null,

    pub fn deinit(self: RenderedFileLinkSpan, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_uri);
    }

    pub fn contains(self: RenderedFileLinkSpan, rendered_row: usize, col: usize) bool {
        return self.rendered_row == rendered_row and col >= self.start_col and col < self.end_col;
    }

    pub fn anchor(self: RenderedFileLinkSpan) FileLinkAnchor {
        return .{ .entry_index = self.entry_index, .occurrence_index = self.occurrence_index };
    }
};

const PendingFileLinkPress = struct {
    anchor: FileLinkAnchor,
    rendered_row: usize,
    press_col: usize,
    layout_version: u64,
    rendered_width: usize,
    first_visible_row: usize,
    window: Window,
    in_thread: bool = false,
};

pub const ToolDisplayMode = enum {
    compact,
    expanded,
    folded,

    pub fn isExpanded(self: ToolDisplayMode) bool {
        return self == .expanded;
    }

    pub fn isFolded(self: ToolDisplayMode) bool {
        return self == .folded;
    }
};

pub const FocusSurface = union(enum) {
    chat,
    inline_answer: struct {
        editing: bool,
    },
    thread: struct {
        accepts_text: bool,
    },
    work_overlay: delegation_ui.WorkModal,
};

pub const FrameStateKey = struct {
    version: u64,
    meta_revision: u64,
    entries_len: usize,
    rendered_rows_len: usize,
    needs_full_layout: bool,
    is_working: bool,
    busy_phase: ?BusyPhase,
    pending_inputs: PendingInputs,
    exit_armed: bool,
    reconnecting: bool = false,
    disconnected: bool = false,
    scroll: ScrollState,
    composer_revision: u64,
    selection: ?DragSelection,
    pending_annotations: usize,
    assistant_mode: bool = false,
    work_store_version: u64 = 0,
    overlay_revision: u64 = 0,
    focused_link: ?delegation_ui.LinkAnchor = null,
    focused_file_link: ?FileLinkAnchor = null,
    rex_file_links_active: bool = false,
    active_thread_revision: u64 = 0,
    active_thread_scroll: ?ScrollState = null,
    active_thread_selection: ?DragSelection = null,
    tool_display_mode: ToolDisplayMode = .compact,
    answer_focused: bool = false,
    answer_editing: bool = false,
    slash_menu_active: bool = false,
    deepen_busy: bool = false,
};

pub const FrameGeometry = struct {
    window: Window,
    layout: Layout,
    dock: side_rail.Dock = .{},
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

const RightBadge = struct {
    text: []const u8,
    cols: usize,
    ellipsis: bool = false,
};

pub const InlineImage = struct {
    attachment: image.Attachment,
    size: kitty.Size,
    entry_revision: u64,
    index: usize,
};

const RenderedRow = struct {
    text: []u8,
    plain: []u8,
    entry_index: ?usize,
    inline_image: ?InlineImage = null,
};

pub const MouseAction = enum {
    press,
    drag,
    release,
};

pub const OverlayKey = union(enum) {
    up,
    down,
    left,
    right,
    tab,
    page_up,
    page_down,
    half_page_up,
    half_page_down,
    top,
    bottom,
    enter,
    escape,
    backspace,
    delete_forward,
    delete_word,
    kill_line,
    char: u8,
};

pub const OverlayActionResult = struct {
    dirty: bool = false,
    mutated_store: bool = false,
};

pub const PendingYank = struct {
    text: []u8,
    label: []u8,

    pub fn deinit(self: PendingYank, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.label);
    }
};

pub const WorkActionBridge = struct {
    ctx: *anyopaque,
    answer: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, rev: u64, answer: []const u8) anyerror![]u8,
    steer: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, rev: u64, instruction: []const u8) anyerror![]u8,
    done: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, rev: u64) anyerror![]u8,
    cancel: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) anyerror![]u8,
    control_wake: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, action: assistant_store_mod.Store.WakeAction) anyerror![]u8 = null,
};

pub const ThreadAction = enum {
    back,
    steer,
    answer,
    pick_choice_0,
    pick_choice_1,
    run_now,
    snooze,
    cancel,
    drop,
    done,
};

pub const ThreadActionHit = struct {
    row: usize,
    start_col: usize,
    end_col: usize,
    action: ThreadAction,
};

pub const ThreadChoiceHit = struct {
    rendered_row: usize,
    start_col: usize,
    end_col: usize,
    choice_index: usize,
};

pub const DelegationThread = struct {
    delegation_id: []u8,
    numeric_id: u64 = 0,
    title: []u8 = &.{},
    state: assistant_store_mod.JobState = .running,
    guard: assistant_store_mod.WorkGuard = .{ .rev = 0, .state = .running, .decision_seq = 0 },
    actions: assistant_store_mod.WorkActions = .{},
    obligation: ?assistant_store_mod.WorkObligation = null,
    question_choices: [][]u8 = &.{},
    work_read_only: bool = false,

    entries: std.ArrayList(Entry) = .empty,
    rendered_rows: std.ArrayList(RenderedRow) = .empty,
    rendered_links: std.ArrayList(delegation_ui.RenderedLinkSpan) = .empty,
    rendered_file_links: std.ArrayList(RenderedFileLinkSpan) = .empty,
    choice_entry_start: ?usize = null,
    choice_hits: std.ArrayList(ThreadChoiceHit) = .empty,
    rendered_width: usize = 0,
    rendered_prose_measure: ?usize = null,
    rendered_color: bool = true,
    rendered_tool_display_mode: ToolDisplayMode = .compact,
    rendered_rex_file_links: bool = false,
    rendered_store_version: u64 = 0,
    rendered_wall_ms: i64 = 0,
    needs_rebuild: bool = true,

    scroll: ScrollState = .auto,
    selection: ?DragSelection = null,
    return_anchor: delegation_ui.ChatReturnAnchor = .{},

    header_rows: [4][]u8 = .{ &.{}, &.{}, &.{}, &.{} },
    header_row_count: usize = 0,
    header_hits: std.ArrayList(ThreadActionHit) = .empty,
    header_width: usize = 0,

    input_mode: delegation_ui.OverlayInputMode = .none,
    input_buf: std.ArrayList(u8) = .empty,
    input_cursor: usize = 0,
    input_guard: ?assistant_store_mod.WorkGuard = null,
    stale_input: bool = false,

    status_banner: ?[]u8 = null,
    revision: u64 = 1,

    pub fn deinit(self: *DelegationThread, allocator: std.mem.Allocator) void {
        allocator.free(self.delegation_id);
        if (self.title.len > 0) allocator.free(self.title);
        self.clearQuestionChoices(allocator);
        self.clearEntries(allocator);
        self.entries.deinit(allocator);
        self.clearRenderedRows(allocator);
        self.rendered_rows.deinit(allocator);
        self.rendered_links.deinit(allocator);
        self.rendered_file_links.deinit(allocator);
        self.choice_hits.deinit(allocator);
        self.clearHeader(allocator);
        self.header_hits.deinit(allocator);
        self.input_buf.deinit(allocator);
        if (self.status_banner) |b| allocator.free(b);
    }

    fn clearQuestionChoices(self: *DelegationThread, allocator: std.mem.Allocator) void {
        for (self.question_choices) |choice| allocator.free(choice);
        if (self.question_choices.len > 0) allocator.free(self.question_choices);
        self.question_choices = &.{};
    }

    fn clearEntries(self: *DelegationThread, allocator: std.mem.Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(allocator);
        self.entries.clearRetainingCapacity();
        self.choice_entry_start = null;
    }

    fn clearRenderedRows(self: *DelegationThread, allocator: std.mem.Allocator) void {
        for (self.rendered_rows.items) |row| {
            allocator.free(row.text);
            allocator.free(row.plain);
        }
        self.rendered_rows.clearRetainingCapacity();
        for (self.rendered_links.items) |span| span.deinit(allocator);
        self.rendered_links.clearRetainingCapacity();
        for (self.rendered_file_links.items) |span| span.deinit(allocator);
        self.rendered_file_links.clearRetainingCapacity();
        self.choice_hits.clearRetainingCapacity();
    }

    fn clearHeader(self: *DelegationThread, allocator: std.mem.Allocator) void {
        for (0..self.header_row_count) |i| {
            if (self.header_rows[i].len > 0) allocator.free(self.header_rows[i]);
            self.header_rows[i] = &.{};
        }
        self.header_row_count = 0;
        self.header_hits.clearRetainingCapacity();
        self.header_width = 0;
    }

    pub fn setStatusBanner(self: *DelegationThread, allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!void {
        if (text.len == 0) {
            self.clearStatusBanner(allocator);
            return;
        }
        const copy = try allocator.dupe(u8, text);
        if (self.status_banner) |old| allocator.free(old);
        self.status_banner = copy;
        self.revision += 1;
    }

    pub fn clearStatusBanner(self: *DelegationThread, allocator: std.mem.Allocator) void {
        if (self.status_banner) |old| {
            allocator.free(old);
            self.status_banner = null;
            self.revision += 1;
        }
    }

    pub fn cancelInput(self: *DelegationThread) void {
        self.input_guard = null;
        self.stale_input = false;
        self.input_mode = .none;
        self.input_buf.clearRetainingCapacity();
        self.input_cursor = 0;
        self.revision += 1;
    }

    pub fn bottomRows(self: *const DelegationThread, available_rows: usize) usize {
        if (self.input_mode != .none) return @min(@as(usize, 2), available_rows);
        if (self.status_banner != null) return @min(@as(usize, 1), available_rows);
        return 0;
    }
};

const StreamBlockCache = struct {
    entry_index: usize = 0,
    width: usize = 0,
    prose_measure: ?usize = null,
    color: bool = true,
    layout_mode: LayoutMode = .codeshape,
    stable_text: []u8 = &.{},
    stable_rows: std.ArrayList([]u8) = .empty,
    rendered_in_place: bool = false,
    rendered_row_start: usize = 0,
    rendered_stable_count: usize = 0,
    rendered_rex_next_occ: usize = 0,
    active: bool = false,

    fn reset(self: *StreamBlockCache, allocator: std.mem.Allocator) void {
        if (self.stable_text.len > 0) allocator.free(self.stable_text);
        self.stable_text = &.{};
        for (self.stable_rows.items) |row| allocator.free(row);
        self.stable_rows.clearRetainingCapacity();
        self.rendered_in_place = false;
        self.rendered_row_start = 0;
        self.rendered_stable_count = 0;
        self.rendered_rex_next_occ = 0;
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

    const SelectionAnchor = struct {
        entry_index: usize,
        quote: []u8,
        occurrence: usize,
        context: ?[]u8 = null,

        fn deinit(self: SelectionAnchor, allocator: std.mem.Allocator) void {
            allocator.free(self.quote);
            if (self.context) |ctx| allocator.free(ctx);
        }
    };

    allocator: std.mem.Allocator,
    separator: [separator_buffer_capacity]u8 = undefined,
    entries: std.ArrayList(Entry) = .empty,
    annotations: std.ArrayList(Annotation) = .empty,
    next_annotation_id: usize = 1,
    selection: ?DragSelection = null,
    selection_anchor: ?SelectionAnchor = null,
    rendered_rows: std.ArrayList(RenderedRow) = .empty,
    rendered_width: usize = 0,
    rendered_prose_measure: ?usize = null,
    rendered_version: u64 = 0,
    rendered_entry_count: usize = 0,
    needs_full_layout: bool = true,
    auto_anchor_entry: ?usize = null,
    auto_anchor_row: ?usize = null,
    auto_anchor_end: ?usize = null,
    last_window: ?Window = null,
    version: u64 = 0,
    scroll: ScrollState = .auto,
    color: bool = true,
    layout_mode: LayoutMode = .codeshape,
    tool_reasoning_mode: ToolReasoningMode = .compact,
    tool_reasoning_lines: ?usize = null,
    show_reasoning: bool = false,
    show_tools: bool = false,
    tool_display_mode: ToolDisplayMode = .compact,
    tool_clock_ms: i64 = 0,
    last_tool_tick_sec: ?u64 = null,
    pending_inputs: PendingInputs = .{},
    exit_armed: bool = false,
    reconnecting: bool = false,
    disconnected: bool = false,
    cwd_path: ?[]u8 = null,
    home_dir: ?[]u8 = null,
    cwd_label: ?[]u8 = null,
    assistant_dir: ?[]u8 = null,
    model_label: ?[]u8 = null,
    effort_label: ?[]u8 = null,
    meta_revision: u64 = 0,
    spinner_revision: u64 = 0,
    composer: Composer = .{},
    pending_images: std.ArrayList(image.Attachment) = .empty,
    inline_images: bool = false,
    slash_commands: slash_menu.Menu = .{},
    slash_skills: SlashSkillSnapshot = .{},
    slash_menu_dismissed_revision: ?u64 = null,
    prompt_history: PromptHistory = .{},
    stream_cache: StreamBlockCache = .{},
    pending_viewport_anchor: ?ViewportAnchor = null,
    activity: Activity = .idle,
    deepen: DeepenState = .{},
    scratch: [max_line]u8 = undefined,
    scratch_len: usize = 0,
    highlight_scratch: std.ArrayList(u8) = .empty,
    assistant_mode: bool = false,
    attached_daemon_mode: bool = false,
    delegation_store: ?*assistant_store_mod.Store = null,
    work_action_bridge: ?WorkActionBridge = null,
    rendered_links: std.ArrayList(delegation_ui.RenderedLinkSpan) = .empty,
    focused_link: ?delegation_ui.LinkAnchor = null,
    rendered_file_links: std.ArrayList(RenderedFileLinkSpan) = .empty,
    focused_file_link: ?FileLinkAnchor = null,
    pending_file_link_press: ?PendingFileLinkPress = null,
    pending_open_file_uri: ?[]u8 = null,
    rex_file_links_active: bool = false,
    rex_io: ?std.Io = null,
    rex_workspace_root: ?[]u8 = null,
    saw_file_uri: bool = false,
    overlay: delegation_ui.Overlay = .none,
    rendered_overlay: ?delegation_ui.RenderedOverlay = null,
    rail: side_rail.State = .{},
    work_wall_ms: i64 = 0,
    active_thread: ?DelegationThread = null,
    answer_panel: inline_answer.Panel = .{},
    answer_view: ?inline_answer.View = null,
    away: bool = false,
    away_guards: std.AutoHashMapUnmanaged(u64, assistant_store_mod.WorkGuard) = .empty,
    work_row_text: ?[]u8 = null,
    work_row_width: usize = 0,
    work_cue_revision: u64 = 0,
    work_row_store_version: u64 = 0,
    work_projection: ?assistant_store_mod.WorkProjection = null,
    work_roots: []const []const u8 = &.{},
    places_catalog: places_mod.PlaceCatalog = .{},
    work_undo: ?assistant_store_mod.HandleReceipt = null,
    work_overlay_geometry: ?struct { window: Window, revision: u64, color: bool, layout_mode: LayoutMode } = null,
    work_now_ms: i64 = 0,
    overlay_revision: u64 = 0,
    pending_yank: ?PendingYank = null,

    pub fn init(allocator: std.mem.Allocator) App {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *App) void {
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        for (self.annotations.items) |*annotation| {
            annotation.deinit(self.allocator);
        }
        self.annotations.deinit(self.allocator);
        self.clearSelectionAnchor();
        self.clearRenderedRows();
        self.rendered_rows.deinit(self.allocator);
        self.rendered_links.deinit(self.allocator);
        self.rendered_file_links.deinit(self.allocator);
        if (self.pending_open_file_uri) |uri| self.allocator.free(uri);
        if (self.pending_yank) |yank| yank.deinit(self.allocator);
        if (self.rex_workspace_root) |ws| self.allocator.free(ws);
        self.overlay.deinit(self.allocator);
        if (self.rendered_overlay) |ro| ro.deinit(self.allocator);
        if (self.active_thread) |*thread| thread.deinit(self.allocator);
        self.clearWorkUndo();
        self.clearWorkProjection();
        self.places_catalog.deinit(self.allocator);
        self.answer_panel.note.deinit(self.allocator);
        if (self.answer_view) |*view| view.deinit();
        self.away_guards.deinit(self.allocator);
        if (self.work_row_text) |wr| self.allocator.free(wr);
        if (self.cwd_path) |path| self.allocator.free(path);
        if (self.home_dir) |home| self.allocator.free(home);
        if (self.cwd_label) |label| self.allocator.free(label);
        if (self.assistant_dir) |dir| self.allocator.free(dir);
        if (self.model_label) |label| self.allocator.free(label);
        if (self.effort_label) |label| self.allocator.free(label);
        self.clearImages();
        self.pending_images.deinit(self.allocator);
        self.deepen.deinit(self.allocator);
        self.clearSlashSkills();
        self.composer.deinit(self.allocator);
        self.prompt_history.deinit(self.allocator);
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
        var idx = self.entries.items.len;
        while (idx > 0) {
            idx -= 1;
            if (self.entries.items[idx].kind != .turn_summary) {
                return self.entries.items[idx].text;
            }
        }
        return null;
    }

    pub fn pendingText(self: *const App) []const u8 {
        return self.composer.text();
    }

    pub fn setRexFileLinks(
        self: *App,
        io: ?std.Io,
        workspace_root: ?[]const u8,
        active: bool,
    ) error{OutOfMemory}!void {
        const ws_changed = if (self.rex_workspace_root) |existing|
            if (workspace_root) |next| !std.mem.eql(u8, existing, next) else true
        else
            workspace_root != null;
        if (ws_changed) {
            if (self.rex_workspace_root) |old| self.allocator.free(old);
            self.rex_workspace_root = if (workspace_root) |next| try self.allocator.dupe(u8, next) else null;
        }
        self.rex_io = io;
        const effective_active = active and io != null and self.rex_workspace_root != null;
        if (self.rex_file_links_active != effective_active or (effective_active and ws_changed)) {
            self.rex_file_links_active = effective_active;
            self.pending_file_link_press = null;
            if (!effective_active) {
                self.focused_file_link = null;
            }
            if (self.active_thread) |*thread| {
                thread.needs_rebuild = true;
                thread.revision += 1;
            }
            self.needs_full_layout = true;
            self.version += 1;
        }
    }

    pub fn takePendingFileOpen(self: *App) ?[]u8 {
        const uri = self.pending_open_file_uri orelse return null;
        self.pending_open_file_uri = null;
        return uri;
    }

    pub fn hasFileUriCandidate(self: *const App) bool {
        return self.saw_file_uri;
    }

    fn queueFileOpen(self: *App, raw_uri: []const u8) error{OutOfMemory}!void {
        const copy = try self.allocator.dupe(u8, raw_uri);
        if (self.pending_open_file_uri) |old| self.allocator.free(old);
        self.pending_open_file_uri = copy;
    }

    fn invalidatePendingFilePress(self: *App) void {
        self.pending_file_link_press = null;
    }

    fn activeRenderedFileLinksConst(self: *const App) []const RenderedFileLinkSpan {
        return if (self.active_thread) |*thread| thread.rendered_file_links.items else self.rendered_file_links.items;
    }

    fn fileLinkSpanAt(self: *const App, rendered_row: usize, col: usize) ?RenderedFileLinkSpan {
        for (self.activeRenderedFileLinksConst()) |span| {
            if (span.contains(rendered_row, col)) return span;
        }
        return null;
    }

    pub fn setColor(self: *App, enabled: bool) void {
        if (self.color != enabled) {
            self.color = enabled;
            self.work_row_width = 0;
            self.needs_full_layout = true;
            self.version += 1;
        }
    }

    pub fn setLayoutMode(self: *App, mode: LayoutMode) void {
        if (self.layout_mode != mode) {
            const anchor = self.captureLastViewportAnchor();
            self.layout_mode = mode;
            self.work_overlay_geometry = null;
            self.overlay_revision += 1;
            self.needs_full_layout = true;
            self.version += 1;
            self.restoreLastViewportAnchor(anchor);
        }
    }

    pub fn setToolReasoningMode(self: *App, mode: ToolReasoningMode) void {
        if (self.tool_reasoning_mode != mode) {
            const anchor = self.captureLastViewportAnchor();
            self.tool_reasoning_mode = mode;
            self.needs_full_layout = true;
            self.version += 1;
            self.restoreLastViewportAnchor(anchor);
        }
    }

    pub fn setToolReasoningLines(self: *App, limit: ?usize) void {
        const normalized: ?usize = if (limit) |n| (if (n > 0) n else null) else null;
        if (self.tool_reasoning_lines != normalized) {
            const anchor = self.captureLastViewportAnchor();
            self.tool_reasoning_lines = normalized;
            self.needs_full_layout = true;
            self.version += 1;
            self.restoreLastViewportAnchor(anchor);
        }
    }

    pub fn setShowReasoning(self: *App, show: bool) void {
        if (self.show_reasoning != show) {
            const anchor = self.captureLastViewportAnchor();
            self.show_reasoning = show;
            self.needs_full_layout = true;
            self.version += 1;
            self.restoreLastViewportAnchor(anchor);
        }
    }

    pub fn setShowTools(self: *App, show: bool) void {
        if (self.show_tools != show) {
            const anchor = self.captureLastViewportAnchor();
            self.show_tools = show;
            self.resetSelection();
            self.last_tool_tick_sec = null;
            self.needs_full_layout = true;
            self.version += 1;
            self.restoreLastViewportAnchor(anchor);
        }
    }

    pub fn setBusy(self: *App, is_busy: bool) void {
        if (!is_busy) {
            self.activity = .idle;
            self.pending_inputs = .{};
        } else if (self.activity == .idle) {
            self.activity = .{ .working = .{} };
            self.exit_armed = false;
        }
    }

    pub fn setExitArmed(self: *App, armed: bool) bool {
        const next = armed and self.activity == .idle;
        if (self.exit_armed == next) return false;
        self.exit_armed = next;
        return true;
    }

    pub fn isExitArmed(self: *const App) bool {
        return self.exit_armed;
    }

    pub fn setReconnecting(self: *App, active: bool) bool {
        if (self.reconnecting == active) return false;
        self.reconnecting = active;
        return true;
    }

    pub fn isReconnecting(self: *const App) bool {
        return self.reconnecting;
    }

    pub fn setDisconnected(self: *App, active: bool) bool {
        if (self.disconnected == active) return false;
        self.disconnected = active;
        return true;
    }

    pub fn isDisconnected(self: *const App) bool {
        return self.disconnected;
    }

    pub fn isBusy(self: *const App) bool {
        return self.activity != .idle;
    }

    pub fn busyPhase(self: *const App) ?BusyPhase {
        return switch (self.activity) {
            .idle => null,
            .working => |state| state.phase,
        };
    }

    pub fn setAttachedDaemonMode(self: *App, attached: bool) void {
        self.attached_daemon_mode = attached;
    }

    pub fn setWorkActionBridge(self: *App, bridge: ?WorkActionBridge) void {
        self.work_action_bridge = bridge;
    }

    pub fn setBusyPhase(self: *App, phase: BusyPhase) void {
        switch (self.activity) {
            .idle => {},
            .working => |*state| state.phase = phase,
        }
    }

    pub fn setAssistantDir(self: *App, path: ?[]const u8) error{OutOfMemory}!void {
        const trimmed: ?[]const u8 = if (path) |p| blk: {
            const t = std.mem.trimEnd(u8, p, "/");
            break :blk if (t.len > 0) t else null;
        } else null;
        const same = (self.assistant_dir == null and trimmed == null) or
            (self.assistant_dir != null and trimmed != null and std.mem.eql(u8, self.assistant_dir.?, trimmed.?));
        if (same) return;

        const next = if (trimmed) |t| try self.allocator.dupe(u8, t) else null;
        if (self.assistant_dir) |old| self.allocator.free(old);
        self.assistant_dir = next;
        self.work_overlay_geometry = null;
        self.overlay_revision += 1;
        try self.refreshCwdLabel();
    }

    pub fn setWorkingDirectory(self: *App, path: []const u8, home: ?[]const u8) error{OutOfMemory}!void {
        const next_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(next_path);
        const next_home = if (home) |h| try self.allocator.dupe(u8, h) else null;
        errdefer if (next_home) |h| self.allocator.free(h);

        if (self.cwd_path) |old| self.allocator.free(old);
        if (self.home_dir) |old| self.allocator.free(old);
        self.cwd_path = next_path;
        self.home_dir = next_home;
        self.work_overlay_geometry = null;
        self.overlay_revision += 1;
        try self.refreshCwdLabel();
    }

    fn refreshCwdLabel(self: *App) error{OutOfMemory}!void {
        const path = self.cwd_path orelse return;
        const next = if (self.assistant_mode and delegation_ui.isAssistantStateDir(path, self.home_dir, self.assistant_dir))
            try self.allocator.dupe(u8, "assistant")
        else if (delegation_ui.homeRelativeSuffix(path, self.home_dir)) |suffix|
            try std.fmt.allocPrint(self.allocator, "~{s}", .{suffix})
        else
            try self.allocator.dupe(u8, path);

        var index: usize = 0;
        while (index < next.len) {
            const len = std.unicode.utf8ByteSequenceLength(next[index]) catch 0;
            const codepoint = if (len > 0 and index + len <= next.len)
                std.unicode.utf8Decode(next[index .. index + len]) catch null
            else
                null;
            if (codepoint) |cp| {
                if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) @memset(next[index .. index + len], '?');
                index += len;
            } else {
                next[index] = '?';
                index += 1;
            }
        }

        if (self.cwd_label) |old| {
            if (std.mem.eql(u8, old, next)) {
                self.allocator.free(next);
                return;
            }
            self.allocator.free(old);
        }
        self.cwd_label = next;
        self.meta_revision += 1;
    }

    pub fn setPlacesCatalog(self: *App, catalog: places_mod.PlaceCatalog) error{OutOfMemory}!void {
        self.allocator.free(self.work_roots);
        self.work_roots = &.{};
        self.places_catalog.deinit(self.allocator);
        self.places_catalog = catalog;
        if (self.work_projection) |projection| {
            self.work_roots = try delegation_ui.buildProjectRoots(self.allocator, projection);
        }
        self.work_overlay_geometry = null;
        self.overlay_revision += 1;
    }

    fn spacesContext(self: *const App) delegation_ui.SpacesContext {
        return .{
            .catalog = self.places_catalog,
            .assistant_mode = self.assistant_mode,
            .assistant_dir = self.assistant_dir,
            .home_dir = self.home_dir,
        };
    }

    pub fn setModelLabel(self: *App, model: ?[]const u8) error{OutOfMemory}!void {
        const normalized: ?[]const u8 = if (model) |m| (if (m.len > 0) m else null) else null;
        if (self.model_label == null and normalized == null) return;
        if (self.model_label != null and normalized != null and std.mem.eql(u8, self.model_label.?, normalized.?)) return;
        const next = if (normalized) |m| try self.allocator.dupe(u8, m) else null;
        if (self.model_label) |old| self.allocator.free(old);
        self.model_label = next;
        self.meta_revision += 1;
    }

    pub fn setEffortLabel(self: *App, effort: ?[]const u8) void {
        const next: ?[]const u8 = if (effort) |e|
            (if (e.len > 0 and !std.ascii.eqlIgnoreCase(e, "default")) e else null)
        else
            null;
        if (self.effort_label == null and next == null) return;
        if (self.effort_label != null and next != null and std.mem.eql(u8, self.effort_label.?, next.?)) return;
        const owned = if (next) |label| self.allocator.dupe(u8, label) catch return else null;
        if (self.effort_label) |old| self.allocator.free(old);
        self.effort_label = owned;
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

    pub fn startBusyClock(self: *App, now_ms: i64) void {
        switch (self.activity) {
            .idle => {},
            .working => |*state| {
                state.started_at_ms = now_ms;
                state.elapsed_ms = 0;
                self.spinner_revision += 1;
            },
        }
    }

    pub fn tickBusyClock(self: *App, now_ms: i64) bool {
        switch (self.activity) {
            .idle => return false,
            .working => |*state| {
                const start_ms = state.started_at_ms orelse {
                    state.started_at_ms = now_ms;
                    return false;
                };
                const next_ms: u64 = if (now_ms > start_ms) @intCast(now_ms - start_ms) else 0;
                const prev_sec = state.elapsed_ms / 1000;
                const next_sec = next_ms / 1000;
                state.elapsed_ms = next_ms;
                if (next_sec == prev_sec) return false;
                self.spinner_revision += 1;
                return true;
            },
        }
    }

    pub fn setBusyElapsedMs(self: *App, elapsed_ms: u64) void {
        switch (self.activity) {
            .idle => {},
            .working => |*state| {
                state.elapsed_ms = elapsed_ms;
                self.spinner_revision += 1;
            },
        }
    }

    pub fn isDeepenAvailable(self: *const App) bool {
        return self.deepen.available;
    }

    pub fn setDeepenAvailable(self: *App, available: bool) void {
        if (self.deepen.available == available) return;
        self.deepen.available = available;
        if (!available) {
            self.deepen.remote_can_undo = false;
        }
        self.meta_revision += 1;
    }

    pub fn isDeepening(self: *const App) bool {
        return self.deepen.running;
    }

    pub fn hasDeepenUndo(self: *const App) bool {
        return self.deepen.undo_draft != null or self.deepen.remote_can_undo;
    }

    pub fn canDeepenDraft(self: *const App) bool {
        if (!self.deepen.available or self.deepen.running or self.composer.isEmpty()) return false;
        const trimmed = std.mem.trim(u8, self.composer.text(), " \t\r\n");
        return trimmed.len > 0 and trimmed[0] != '/';
    }

    pub fn beginDeepen(self: *App, now_ms: i64) void {
        if (self.deepen.activity) |old| self.allocator.free(old);
        self.deepen.activity = null;
        self.deepen.running = true;
        self.deepen.remote_can_undo = false;
        self.deepen.frame = 0;
        self.deepen.started_ms = now_ms;
        self.deepen.elapsed_ms = 0;
        self.deepen.tool_count = 0;
        self.deepen.pending_click = .none;
        self.meta_revision += 1;
        self.spinner_revision += 1;
    }

    pub fn applyRemoteDeepenState(
        self: *App,
        available: bool,
        running: bool,
        activity: ?[]const u8,
        tool_count: usize,
        can_undo: bool,
        now_ms: i64,
    ) error{OutOfMemory}!void {
        self.deepen.available = available;
        if (running) {
            if (!self.deepen.running) {
                self.beginDeepen(now_ms);
            }
            self.deepen.remote_can_undo = false;
            try self.updateDeepenProgress(activity, tool_count);
            self.meta_revision += 1;
            return;
        }
        if (self.deepen.activity) |old| self.allocator.free(old);
        self.deepen.activity = null;
        self.deepen.running = false;
        self.deepen.elapsed_ms = 0;
        self.deepen.tool_count = 0;
        self.deepen.pending_click = .none;
        self.deepen.remote_can_undo = available and can_undo;
        self.meta_revision += 1;
    }

    pub fn updateDeepenProgress(self: *App, activity: ?[]const u8, tool_count: usize) error{OutOfMemory}!void {
        if (!self.deepen.running) return;
        const copy = if (activity) |label| try self.allocator.dupe(u8, label) else null;
        if (self.deepen.activity) |old| self.allocator.free(old);
        self.deepen.activity = copy;
        self.deepen.tool_count = tool_count;
        self.spinner_revision += 1;
    }

    pub fn advanceDeepenSpinner(self: *App) void {
        if (!self.deepen.running) return;
        self.deepen.frame = (self.deepen.frame + 1) % spinner_frames.len;
        self.spinner_revision += 1;
    }

    pub fn tickDeepenClock(self: *App, now_ms: i64) bool {
        if (!self.deepen.running) return false;
        const next_elapsed: u64 = if (now_ms > self.deepen.started_ms)
            @intCast(now_ms - self.deepen.started_ms)
        else
            0;
        if (self.deepen.elapsed_ms / 1000 == next_elapsed / 1000) {
            self.deepen.elapsed_ms = next_elapsed;
            return false;
        }
        self.deepen.elapsed_ms = next_elapsed;
        self.spinner_revision += 1;
        return true;
    }

    pub fn finishDeepenWithPrompt(self: *App, rewritten: []const u8, original_draft: []const u8) error{OutOfMemory}!void {
        const undo_copy = try self.allocator.dupe(u8, original_draft);
        if (self.deepen.undo_draft) |old| self.allocator.free(old);
        self.deepen.undo_draft = undo_copy;
        if (self.deepen.activity) |old| self.allocator.free(old);
        self.deepen.activity = null;
        self.deepen.running = false;
        self.deepen.elapsed_ms = 0;
        self.deepen.tool_count = 0;
        self.deepen.pending_click = .none;
        self.replacePendingText(rewritten);
        self.refreshSlashMenu();
        self.meta_revision += 1;
    }

    pub fn abortDeepenAndRestore(self: *App, original_draft: []const u8) void {
        if (self.deepen.activity) |old| self.allocator.free(old);
        self.deepen.activity = null;
        self.deepen.running = false;
        self.deepen.elapsed_ms = 0;
        self.deepen.tool_count = 0;
        self.deepen.pending_click = .none;
        self.replacePendingText(original_draft);
        self.refreshSlashMenu();
        self.meta_revision += 1;
    }

    pub fn undoDeepen(self: *App) bool {
        const original = self.deepen.undo_draft orelse return false;
        self.deepen.undo_draft = null;
        defer self.allocator.free(original);
        self.replacePendingText(original);
        self.refreshSlashMenu();
        self.meta_revision += 1;
        return true;
    }

    pub fn clearDeepenUndo(self: *App) void {
        var changed = false;
        if (self.deepen.undo_draft) |old| {
            self.allocator.free(old);
            self.deepen.undo_draft = null;
            changed = true;
        }
        if (self.deepen.remote_can_undo) {
            self.deepen.remote_can_undo = false;
            changed = true;
        }
        if (changed) self.meta_revision += 1;
    }

    pub fn takePendingDeepenClick(self: *App) DeepenClick {
        const click = self.deepen.pending_click;
        self.deepen.pending_click = .none;
        return click;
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
            .pending_inputs = self.pending_inputs,
            .exit_armed = self.exit_armed,
            .reconnecting = self.reconnecting,
            .disconnected = self.disconnected,
            .scroll = self.scroll,
            .composer_revision = self.composer.revision,
            .selection = self.selection,
            .pending_annotations = self.pendingAnnotationCount(),
            .assistant_mode = self.assistant_mode,
            .work_store_version = self.work_cue_revision,
            .overlay_revision = self.overlay_revision,
            .focused_link = self.focused_link,
            .focused_file_link = self.focused_file_link,
            .rex_file_links_active = self.rex_file_links_active,
            .active_thread_revision = if (self.active_thread) |t| t.revision else 0,
            .active_thread_scroll = if (self.active_thread) |t| t.scroll else null,
            .active_thread_selection = if (self.active_thread) |t| t.selection else null,
            .tool_display_mode = self.tool_display_mode,
            .answer_focused = self.answer_panel.focused,
            .answer_editing = self.answer_panel.editing,
            .slash_menu_active = self.hasCurrentSlashMenu(),
            .deepen_busy = self.deepen.running,
        };
    }

    pub fn separatorLineInFrame(self: *App, geom: FrameGeometry) []const u8 {
        return self.separatorLineWithScroll(geom.window.cols, geom.rows_below_viewport);
    }

    pub fn hasActiveThread(self: *const App) bool {
        return self.active_thread != null;
    }

    pub fn activeThreadAcceptsText(self: *const App) bool {
        return if (self.active_thread) |thread| thread.input_mode != .none else false;
    }

    pub fn focusSurface(self: *const App) FocusSurface {
        switch (self.overlay) {
            .work_list => |wl| return .{ .work_overlay = wl.activeModal() },
            .none => {},
        }
        if (self.active_thread) |thread| {
            return .{ .thread = .{ .accepts_text = thread.input_mode != .none } };
        }
        if (self.answer_panel.focused) {
            return .{ .inline_answer = .{ .editing = self.answer_panel.editing } };
        }
        return .chat;
    }

    pub fn shouldHideCursor(self: *const App) bool {
        return switch (self.focusSurface()) {
            .chat, .work_overlay => false,
            .inline_answer => true,
            .thread => |t| !t.accepts_text,
        };
    }

    pub fn activeThreadId(self: *const App) ?[]const u8 {
        return if (self.active_thread) |thread| thread.delegation_id else null;
    }

    pub fn activeThreadNeedsLayout(self: *const App, terminal_cols: usize) bool {
        const thread = self.active_thread orelse return false;
        const safe_width = self.chatWindow(.{ .cols = terminal_cols }).cols;
        const prose_measure: ?usize = if (self.assistant_mode and terminal_cols >= side_rail.compact_min) side_rail.prose_measure else null;
        const store_version = if (self.delegation_store) |store| store.currentVersion() else 0;
        return thread.needs_rebuild or
            thread.rendered_width != safe_width or
            thread.rendered_prose_measure != prose_measure or
            thread.rendered_color != self.color or
            thread.rendered_tool_display_mode != self.tool_display_mode or
            thread.rendered_rex_file_links != self.rex_file_links_active or
            thread.rendered_store_version != store_version or
            thread.header_width != safe_width;
    }

    fn activeRenderedRowsConst(self: *const App) []const RenderedRow {
        return if (self.active_thread) |*thread| thread.rendered_rows.items else self.rendered_rows.items;
    }

    fn activeSelectionConst(self: *const App) ?DragSelection {
        return if (self.active_thread) |thread| thread.selection else self.selection;
    }

    fn activeSelectionPtr(self: *App) *?DragSelection {
        return if (self.active_thread) |*thread| &thread.selection else &self.selection;
    }

    fn activeScrollConst(self: *const App) ScrollState {
        return if (self.active_thread) |thread| thread.scroll else self.scroll;
    }

    fn activeScrollPtr(self: *App) *ScrollState {
        return if (self.active_thread) |*thread| &thread.scroll else &self.scroll;
    }

    fn activeAutoAnchorRow(self: *const App, history_rows: usize) ?usize {
        if (self.active_thread != null) return null;
        return self.effectiveAutoAnchorRow(history_rows);
    }

    pub fn hasSelection(self: *const App) bool {
        const sel = self.activeSelectionConst() orelse return false;
        return !sel.isCollapsed();
    }

    fn clearSelectionAnchor(self: *App) void {
        if (self.selection_anchor) |anchor| {
            anchor.deinit(self.allocator);
            self.selection_anchor = null;
        }
    }

    fn resetSelection(self: *App) void {
        self.activeSelectionPtr().* = null;
        if (self.active_thread == null) {
            self.clearSelectionAnchor();
        }
    }

    pub fn clearSelection(self: *App) bool {
        const slot = self.activeSelectionPtr();
        if (self.active_thread == null) {
            if (slot.* == null and self.selection_anchor == null) return false;
            slot.* = null;
            self.clearSelectionAnchor();
            return true;
        }
        if (slot.* == null) return false;
        slot.* = null;
        return true;
    }

    pub fn pendingAnnotationCount(self: *const App) usize {
        var count: usize = 0;
        for (self.annotations.items) |*annotation| {
            if (!annotation.submitted) count += 1;
        }
        return count;
    }

    pub fn discardPendingAnnotations(self: *App) bool {
        const anchor = self.captureLastViewportAnchor();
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
            self.restoreLastViewportAnchor(anchor);
        }
        return removed;
    }

    pub fn handleMouse(self: *App, window: Window, action: MouseAction, row: usize, col: usize) bool {
        return self.handleMouseAt(window, action, row, col, self.work_wall_ms);
    }

    const PrePressThreadState = struct {
        guard: assistant_store_mod.WorkGuard,
        actions: assistant_store_mod.WorkActions,
        obligation: ?assistant_store_mod.WorkObligation,
        work_read_only: bool,
        header_action: ?ThreadAction = null,
        choice_index: ?usize = null,
    };

    pub fn handleMouseAt(self: *App, window: Window, action: MouseAction, row: usize, col: usize, now_ms: i64) bool {
        self.last_window = window;
        var pre_thread_state: ?PrePressThreadState = null;
        if (action == .press) {
            if (self.active_thread) |thread| {
                const store_stale = !self.workProjectionCurrent() or
                    (if (self.delegation_store) |store| thread.rendered_store_version != store.currentVersion() else false);
                if (store_stale) {
                    var pre: PrePressThreadState = .{
                        .guard = thread.guard,
                        .actions = thread.actions,
                        .obligation = thread.obligation,
                        .work_read_only = thread.work_read_only,
                    };
                    const pre_offset = self.workDock(window.cols).chatOffset();
                    if (col >= pre_offset) {
                        const pre_chat_col = col -| pre_offset;
                        const pre_layout = self.layoutFor(window);
                        if (row < pre_layout.header_rows) {
                            for (thread.header_hits.items) |hit| {
                                if (hit.row == row and pre_chat_col >= hit.start_col and pre_chat_col < hit.end_col) {
                                    pre.header_action = hit.action;
                                    break;
                                }
                            }
                        } else if (row < pre_layout.prompt_start_row) {
                            if (self.renderedIndexAt(window, row)) |pre_rendered_idx| {
                                for (thread.choice_hits.items) |choice_hit| {
                                    if (choice_hit.rendered_row == pre_rendered_idx and pre_chat_col >= choice_hit.start_col and pre_chat_col < choice_hit.end_col) {
                                        pre.choice_index = choice_hit.choice_index;
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    pre_thread_state = pre;
                }
            }
        }
        const refreshed_stale = pre_thread_state != null;
        const is_rail_drag = !self.overlay.isActive() and self.rail.resizing and action == .drag;
        if (!is_rail_drag) {
            self.prepareLayout(window.cols) catch {};
        }

        if (self.overlay.isActive()) {
            self.invalidatePendingFilePress();
            self.rail.resizing = false;
            self.rail.resize_dragged = false;
            if (action != .press) return false;
            return self.handleOverlayClick(window, row, col) or refreshed_stale;
        }

        const dock = self.workDock(window.cols);
        if (action == .press and self.active_thread == null) {
            const layout = self.layoutFor(window);
            const panel_start = (layout.separator_row orelse 0) - layout.answer_rows;
            if (layout.answer_rows > 0 and row >= panel_start and row < layout.separator_row.? and col >= dock.chatOffset()) {
                if (layout.answer_rows == 1) {
                    if (self.answer_panel.focused) self.leaveAnswer() else self.openWorkList(window) catch return false;
                    return true;
                }
                const offset = row - panel_start;
                const view = &self.answer_view.?;
                if (self.answer_panel.current(self.work_projection)) |entry| {
                    if (offset >= view.choices_start and offset < view.choices_end) {
                        self.answer_panel.pick(entry, offset - view.choices_start);
                    } else if (!self.answer_panel.focused) self.answer_panel.focus(entry);
                    self.work_cue_revision += 1;
                }
                return true;
            }
            if (self.answer_panel.focused) {
                self.leaveAnswer();
                if (col >= dock.chatOffset() and row >= layout.prompt_start_row) return true;
            }
        }
        if (self.rail.resizing) {
            if (dock.cols == 0) {
                self.rail.resizing = false;
                self.rail.resize_dragged = false;
                self.work_cue_revision += 1;
                return true;
            }
            switch (action) {
                .drag => {
                    const clamped = side_rail.clampWidth(col, window.cols);
                    if (clamped == dock.cols) return false;
                    self.rail.resize_dragged = true;
                    self.rail.last_divider_click = null;
                    return self.setWorkRailPreferredWidth(window, clamped, true);
                },
                .release => {
                    const clamped = side_rail.clampWidth(col, window.cols);
                    if (clamped != dock.cols) {
                        self.rail.resize_dragged = true;
                        self.rail.last_divider_click = null;
                        _ = self.setWorkRailPreferredWidth(window, clamped, false);
                    }
                    self.rail.resizing = false;
                    if (!self.rail.resize_dragged) {
                        self.rail.last_divider_click = .{
                            .at_ms = self.rail.resize_press_ms,
                            .row = self.rail.resize_press_row,
                        };
                    }
                    self.rail.resize_dragged = false;
                    self.work_cue_revision += 1;
                    return true;
                },
                .press => {
                    self.rail.resizing = false;
                    self.rail.resize_dragged = false;
                    self.work_cue_revision += 1;
                },
            }
        }

        const offset = dock.chatOffset();
        if (action == .press) {
            if (dock.cols > 0 and col == dock.cols) {
                const cleared_sel = self.clearSelection();
                if (self.rail.last_divider_click) |prev| {
                    const elapsed = now_ms -| prev.at_ms;
                    const row_delta = @max(row, prev.row) - @min(row, prev.row);
                    if (now_ms >= prev.at_ms and elapsed <= side_rail.double_click_ms and row_delta <= 1) {
                        self.rail.last_divider_click = null;
                        const reset_changed = self.setWorkRailPreferredWidth(window, null, false);
                        return reset_changed or cleared_sel or refreshed_stale;
                    }
                }
                self.rail.last_divider_click = null;
                self.rail.resizing = true;
                self.rail.resize_dragged = false;
                self.rail.resize_press_ms = now_ms;
                self.rail.resize_press_row = row;
                self.work_cue_revision += 1;
                return true;
            }
            self.rail.last_divider_click = null;
            if (col < offset) {
                const view = side_rail.View.init(dock.mode, window.rows, self.work_projection, self.railContext());
                const handled = switch (view.rowAt(self.rail, row)) {
                    .assistant => self.closeDelegationThread(window) or self.clearSelection(),
                    .job => |job| self.selectRailJob(window, job.entry) catch false,
                    .footer => switch (side_rail.footerActionAt(dock.cols, col)) {
                        .open_work => blk: {
                            self.openWorkList(window) catch break :blk false;
                            break :blk true;
                        },
                        .hide_rail => self.toggleWorkRail(window),
                    },
                    else => self.clearSelection(),
                };
                return handled or refreshed_stale;
            }
        }
        if (col < offset and action != .release) return false;
        const chat_col = col -| offset;
        switch (action) {
            .press => {
                self.invalidatePendingFilePress();
                const layout = self.layoutFor(window);
                if (self.active_thread) |*thread| {
                    if (row < layout.header_rows) {
                        for (thread.header_hits.items) |hit| {
                            if (hit.row == row and chat_col >= hit.start_col and chat_col < hit.end_col) {
                                if (hit.action != .back) {
                                    if (pre_thread_state) |pre| {
                                        const same_target = std.meta.eql(thread.guard, pre.guard) and
                                            std.meta.eql(thread.actions, pre.actions) and
                                            std.meta.eql(thread.obligation, pre.obligation) and
                                            thread.work_read_only == pre.work_read_only and
                                            pre.header_action == hit.action;
                                        if (!same_target) return true;
                                    }
                                }
                                const res = self.applyThreadAction(window, hit.action) catch return refreshed_stale;
                                return res.dirty or refreshed_stale;
                            }
                        }
                        return self.clearSelection() or refreshed_stale;
                    }
                    if (row >= layout.prompt_start_row) return refreshed_stale;
                    const clicked_index = self.renderedIndexAt(window, row);
                    if (clicked_index) |rendered_index| {
                        for (thread.rendered_links.items) |span| {
                            if (span.contains(rendered_index, chat_col)) {
                                const id_copy = self.allocator.dupe(u8, span.delegation_id) catch return refreshed_stale;
                                defer self.allocator.free(id_copy);
                                _ = self.openDelegationThread(window, id_copy, null) catch return refreshed_stale;
                                return true;
                            }
                        }
                        if (!thread.work_read_only and thread.input_mode == .none and thread.actions.answer) {
                            for (thread.choice_hits.items) |choice_hit| {
                                if (choice_hit.rendered_row == rendered_index and chat_col >= choice_hit.start_col and chat_col < choice_hit.end_col) {
                                    if (pre_thread_state) |pre| {
                                        const same_target = std.meta.eql(thread.guard, pre.guard) and
                                            std.meta.eql(thread.actions, pre.actions) and
                                            std.meta.eql(thread.obligation, pre.obligation) and
                                            thread.work_read_only == pre.work_read_only and
                                            pre.choice_index == choice_hit.choice_index;
                                        if (!same_target) return true;
                                    }
                                    const res = self.submitThreadQuickPick(window, choice_hit.choice_index) catch return refreshed_stale;
                                    return res.dirty or refreshed_stale;
                                }
                            }
                        }
                        if (pre_thread_state) |pre| {
                            if (pre.choice_index != null) return true;
                        }
                        if (self.rex_file_links_active) {
                            if (self.fileLinkSpanAt(rendered_index, chat_col)) |file_span| {
                                self.pending_file_link_press = .{
                                    .anchor = file_span.anchor(),
                                    .rendered_row = rendered_index,
                                    .press_col = chat_col,
                                    .layout_version = thread.revision,
                                    .rendered_width = thread.rendered_width,
                                    .first_visible_row = self.firstVisibleRow(layout.history_rows),
                                    .window = window,
                                    .in_thread = true,
                                };
                            }
                        }
                    }
                    const rendered_index = clicked_index orelse return self.clearSelection() or refreshed_stale;
                    const target = &thread.rendered_rows.items[rendered_index];
                    const entry_index = target.entry_index orelse return self.clearSelection() or refreshed_stale;
                    const plain_cols = displayWidth(target.plain);
                    if (plain_cols == 0) return self.clearSelection() or refreshed_stale;
                    const clamped_col = @min(chat_col, plain_cols - 1);
                    thread.selection = .{
                        .entry_index = entry_index,
                        .anchor_row = rendered_index,
                        .anchor_col = clamped_col,
                        .focus_row = rendered_index,
                        .focus_col = clamped_col,
                        .dragging = true,
                    };
                    return true;
                }
                if (layout.work_row) |wr| {
                    if (row == wr) {
                        self.openWorkList(window) catch return false;
                        return true;
                    }
                }
                const chat_cols = chatWindowForDock(window, dock).cols;
                if (layout.separator_row) |sep_row| {
                    if (row == sep_row) {
                        const below = self.rowsBelowViewport(window);
                        if (self.deepenSeparatorClickTarget(chat_cols, below, chat_col)) |click| {
                            self.deepen.pending_click = click;
                            return true;
                        }
                        const allow_sep_jump = (self.activity != .idle or self.pendingAnnotationCount() == 0) and below > 0;
                        if (allow_sep_jump) {
                            _ = self.clearSelection();
                            return self.scrollToBottom(window);
                        }
                    }
                }
                if (layout.bottom_separator_row) |bot_row| {
                    if (row == bot_row) {
                        if (self.deepenBottomSeparatorClickTarget(chat_cols, chat_col)) |click| {
                            self.deepen.pending_click = click;
                            return true;
                        }
                    }
                }
                const clicked_index = self.renderedIndexAt(window, row);
                if (clicked_index) |rendered_index| {
                    for (self.rendered_links.items) |span| {
                        if (span.contains(rendered_index, chat_col)) {
                            const id_copy = self.allocator.dupe(u8, span.delegation_id) catch return false;
                            defer self.allocator.free(id_copy);
                            const anchor = self.captureChatReturnAnchorForLink(window, span.entry_index, span.occurrence_index, rendered_index);
                            self.focused_link = .{
                                .entry_index = span.entry_index,
                                .occurrence_index = span.occurrence_index,
                            };
                            self.focused_file_link = null;
                            _ = self.openDelegationThread(window, id_copy, anchor) catch return false;
                            return true;
                        }
                    }
                    if (self.rex_file_links_active) {
                        if (self.fileLinkSpanAt(rendered_index, chat_col)) |file_span| {
                            self.pending_file_link_press = .{
                                .anchor = file_span.anchor(),
                                .rendered_row = rendered_index,
                                .press_col = chat_col,
                                .layout_version = self.rendered_version,
                                .rendered_width = self.rendered_width,
                                .first_visible_row = self.firstVisibleRow(layout.history_rows),
                                .window = window,
                            };
                        }
                    }
                }
                const rendered_index = clicked_index orelse return self.clearSelection();
                const target = &self.rendered_rows.items[rendered_index];
                const entry_index = target.entry_index orelse return self.clearSelection();
                const plain_cols = displayWidth(target.plain);
                if (plain_cols == 0) return self.clearSelection();
                const clamped_col = @min(chat_col, plain_cols - 1);

                _ = self.dismissSlashMenu();
                self.clearSelectionAnchor();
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
                self.invalidatePendingFilePress();
                const sel_slot = self.activeSelectionPtr();
                var sel = sel_slot.* orelse return false;
                if (!sel.dragging) return false;
                const rendered_index = self.renderedIndexAt(window, row) orelse return false;
                const rows = self.activeRenderedRowsConst();
                const target = &rows[rendered_index];
                if (target.entry_index != sel.entry_index) return false;

                const plain_cols = displayWidth(target.plain);
                const clamped_col = if (plain_cols > 0) @min(chat_col, plain_cols - 1) else 0;
                if (sel.focus_row == rendered_index and sel.focus_col == clamped_col) return false;

                sel.focus_row = rendered_index;
                sel.focus_col = clamped_col;
                sel_slot.* = sel;
                return true;
            },
            .release => {
                const pending_press = self.pending_file_link_press;
                self.pending_file_link_press = null;

                var selection_changed = false;
                var collapsed_or_none = true;
                const sel_slot = self.activeSelectionPtr();
                if (sel_slot.*) |active_sel| {
                    if (active_sel.dragging) {
                        var sel = active_sel;
                        if (self.renderedIndexAt(window, row)) |rendered_index| {
                            const rows = self.activeRenderedRowsConst();
                            const target = &rows[rendered_index];
                            if (target.entry_index == sel.entry_index) {
                                const plain_cols = displayWidth(target.plain);
                                sel.focus_row = rendered_index;
                                sel.focus_col = if (plain_cols > 0) @min(chat_col, plain_cols - 1) else 0;
                            }
                        }
                        sel.dragging = false;
                        sel_slot.* = sel;
                        selection_changed = true;

                        if (sel.isCollapsed()) {
                            self.resetSelection();
                        } else {
                            collapsed_or_none = false;
                            const excerpt = self.extractSelectedExcerpt(self.allocator) catch null;
                            if (excerpt) |text| {
                                defer self.allocator.free(text);
                                if (text.len == 0) {
                                    self.resetSelection();
                                } else if (self.active_thread != null) {
                                    self.queueYank(text, "selection") catch {};
                                } else {
                                    self.clearSelectionAnchor();
                                    self.selection_anchor = self.captureSelectionAnchor(sel, text) catch null;
                                }
                            } else {
                                self.resetSelection();
                            }
                        }
                    }
                }

                if (collapsed_or_none and self.rex_file_links_active and col >= offset) {
                    if (pending_press) |press| {
                        const layout = self.layoutFor(window);
                        const in_thread = self.active_thread != null;
                        const active_width = if (self.active_thread) |thread| thread.rendered_width else self.rendered_width;
                        const active_version = if (self.active_thread) |thread| thread.revision else self.rendered_version;
                        const not_stale = press.in_thread == in_thread and
                            press.window.eql(window) and
                            press.rendered_width == active_width and
                            press.layout_version == active_version and
                            press.first_visible_row == self.firstVisibleRow(layout.history_rows);
                        if (not_stale) {
                            if (self.renderedIndexAt(window, row)) |rendered_index| {
                                if (self.fileLinkSpanAt(rendered_index, chat_col)) |release_span| {
                                    if (release_span.anchor().eql(press.anchor)) {
                                        self.queueFileOpen(release_span.raw_uri) catch return selection_changed;
                                        return true;
                                    }
                                }
                            }
                        }
                    }
                }

                return selection_changed;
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

        const layout_fresh = self.rendered_version == self.version and !self.needs_full_layout;
        const quote = if (!layout_fresh and self.selection_anchor != null)
            try self.allocator.dupe(u8, self.selection_anchor.?.quote)
        else
            (try self.extractSelectedExcerpt(self.allocator)) orelse return false;
        errdefer self.allocator.free(quote);
        if (quote.len == 0) {
            self.allocator.free(quote);
            return false;
        }

        var occurrence: usize = 0;
        var owned_context: ?[]u8 = null;
        errdefer if (owned_context) |ctx| self.allocator.free(ctx);

        if (layout_fresh) {
            const map = try self.buildEntryFlatMap(self.allocator, sel.entry_index);
            defer map.deinit(self.allocator);
            const total_matches = map.countMatches(quote);
            if (self.selection_anchor) |anchor| {
                occurrence = anchor.occurrence;
                if (total_matches > 1 or occurrence > 0) {
                    if (map.findNthMatch(quote, occurrence)) |match_start| {
                        const ctx_slice = map.contextSlice(match_start, match_start + quote.len);
                        if (ctx_slice.len > quote.len) {
                            owned_context = try self.allocator.dupe(u8, ctx_slice);
                        }
                    } else if (anchor.context) |ctx| {
                        owned_context = try self.allocator.dupe(u8, ctx);
                    }
                }
            } else if (self.selectionFlatBounds(map, sel)) |span| {
                occurrence = map.countMatchesBefore(quote, span.start);
                if (total_matches > 1 or occurrence > 0) {
                    const ctx_slice = map.contextSlice(span.start, span.end);
                    if (ctx_slice.len > quote.len) {
                        owned_context = try self.allocator.dupe(u8, ctx_slice);
                    }
                }
            }
        } else if (self.selection_anchor) |anchor| {
            occurrence = anchor.occurrence;
            const entry_text = if (anchor.entry_index < self.entries.items.len) self.entries.items[anchor.entry_index].text else "";
            var raw_count: usize = 0;
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, entry_text, pos, quote)) |found| {
                raw_count += 1;
                pos = found + 1;
            }
            if (raw_count > 1 or occurrence > 0) {
                if (anchor.context) |ctx| {
                    owned_context = try self.allocator.dupe(u8, ctx);
                }
            }
        }

        const owned_note = try self.allocator.dupe(u8, note_text);
        errdefer self.allocator.free(owned_note);

        try self.annotations.append(self.allocator, .{
            .id = self.next_annotation_id,
            .entry_index = sel.entry_index,
            .quote = quote,
            .note = owned_note,
            .occurrence = occurrence,
            .context = owned_context,
            .submitted = false,
        });
        self.next_annotation_id += 1;
        self.resetSelection();
        self.clearPending();
        const anchor = self.captureLastViewportAnchor();
        self.needs_full_layout = true;
        self.version += 1;
        self.restoreLastViewportAnchor(anchor);
        return true;
    }

    pub fn previewPendingReview(self: *const App, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        if (self.pendingAnnotationCount() == 0) return null;
        const expanded = try self.expandPendingText(allocator);
        defer allocator.free(expanded);
        return try annotations_mod.formatReviewPrompt(allocator, self.annotations.items, expanded);
    }

    pub fn commitPendingReview(self: *App) void {
        for (self.annotations.items) |*annotation| {
            if (!annotation.submitted) annotation.submitted = true;
        }
        self.resetSelection();
        self.clearPending();
        self.needs_full_layout = true;
        self.version += 1;
    }

    pub fn takePendingReview(self: *App, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const prompt = (try self.previewPendingReview(allocator)) orelse return null;
        self.commitPendingReview();
        return prompt;
    }

    fn buildEntryFlatMap(
        self: *const App,
        allocator: std.mem.Allocator,
        entry_index: usize,
    ) error{OutOfMemory}!annotations_mod.EntryFlatMap {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);
        var pos: std.ArrayList(?annotations_mod.FlatPos) = .empty;
        errdefer pos.deinit(allocator);

        for (self.rendered_rows.items, 0..) |*row, row_index| {
            if (row.entry_index != entry_index) continue;
            try annotations_mod.appendRowToFlatMap(allocator, &text, &pos, row_index, row.plain);
        }

        return .{
            .text = try text.toOwnedSlice(allocator),
            .pos = try pos.toOwnedSlice(allocator),
        };
    }

    fn selectionFlatBounds(
        self: *const App,
        map: annotations_mod.EntryFlatMap,
        sel: DragSelection,
    ) ?struct { start: usize, end: usize } {
        var sel_start: ?usize = null;
        var sel_end: usize = 0;

        for (map.pos, 0..) |maybe_pos, idx| {
            const p = maybe_pos orelse continue;
            if (p.row >= self.rendered_rows.items.len) continue;
            const plain_cols = displayWidth(self.rendered_rows.items[p.row].plain);
            const range = sel.rangeForRow(p.row, plain_cols) orelse continue;
            if (p.end_col >= range.start_col and p.start_col < range.end_col) {
                if (sel_start == null) sel_start = idx;
                sel_end = idx + 1;
            }
        }

        var start = sel_start orelse return null;
        var end = sel_end;
        while (start < end and (map.text[start] == ' ' or map.text[start] == '\t' or map.text[start] == '\n')) : (start += 1) {}
        while (end > start and (map.text[end - 1] == ' ' or map.text[end - 1] == '\t' or map.text[end - 1] == '\n')) : (end -= 1) {}
        if (start >= end) return null;
        return .{ .start = start, .end = end };
    }

    fn captureSelectionAnchor(
        self: *const App,
        sel: DragSelection,
        quote: []const u8,
    ) error{OutOfMemory}!?SelectionAnchor {
        if (sel.isCollapsed() or quote.len == 0) return null;
        const map = try self.buildEntryFlatMap(self.allocator, sel.entry_index);
        defer map.deinit(self.allocator);

        const span = self.selectionFlatBounds(map, sel) orelse return null;
        const occurrence = map.countMatchesBefore(quote, span.start);
        const ctx_slice = map.contextSlice(span.start, span.end);

        const owned_quote = try self.allocator.dupe(u8, quote);
        errdefer self.allocator.free(owned_quote);

        const owned_ctx: ?[]u8 = if (ctx_slice.len > quote.len)
            try self.allocator.dupe(u8, ctx_slice)
        else
            null;

        return .{
            .entry_index = sel.entry_index,
            .quote = owned_quote,
            .occurrence = occurrence,
            .context = owned_ctx,
        };
    }

    fn reanchorSelection(self: *App) error{OutOfMemory}!void {
        const sel = self.selection orelse return;
        if (sel.dragging) return;
        const anchor = self.selection_anchor orelse return;
        if (anchor.entry_index >= self.entries.items.len) {
            self.resetSelection();
            return;
        }

        const map = try self.buildEntryFlatMap(self.allocator, anchor.entry_index);
        defer map.deinit(self.allocator);

        const match_start = map.findNthMatch(anchor.quote, anchor.occurrence) orelse {
            self.resetSelection();
            return;
        };
        const match_end = match_start + anchor.quote.len;

        var first_pos: ?annotations_mod.FlatPos = null;
        var last_pos: ?annotations_mod.FlatPos = null;
        var idx = match_start;
        while (idx < match_end) : (idx += 1) {
            if (map.pos[idx]) |p| {
                if (first_pos == null) first_pos = p;
                last_pos = p;
            }
        }

        const start_p = first_pos orelse {
            self.resetSelection();
            return;
        };
        const end_p = last_pos orelse {
            self.resetSelection();
            return;
        };

        self.selection = .{
            .entry_index = anchor.entry_index,
            .anchor_row = start_p.row,
            .anchor_col = start_p.start_col,
            .focus_row = end_p.row,
            .focus_col = end_p.end_col,
            .dragging = false,
        };
    }

    fn extractSelectedExcerpt(self: *const App, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const sel = self.activeSelectionConst() orelse return null;
        if (sel.isCollapsed()) return null;
        const rows = self.activeRenderedRowsConst();

        const bounds = sel.normalized();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var row = bounds.start_row;
        while (row <= bounds.end_row and row < rows.len) : (row += 1) {
            const rendered = &rows[row];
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

    fn entryVisible(self: *const App, entry: *const Entry) bool {
        if (self.assistant_mode and self.delegation_store != null and entry.kind == .literal and
            std.mem.startsWith(u8, entry.text, "Worker #") and std.mem.endsWith(u8, entry.text, " <your decision>") and
            std.mem.indexOf(u8, entry.text, " needs your decision:\n") != null) return false;
        return switch (entry.kind) {
            .assistant_reasoning => self.show_reasoning,
            .tool_card => if (entry.tool_card) |*card| self.show_tools or !card.isNested() else true,
            else => true,
        };
    }

    pub fn prepareLayout(self: *App, width: usize) error{OutOfMemory}!void {
        _ = try self.updateWorkCue(@max(width, 1));
        const safe_width = self.chatWindow(.{ .cols = width }).cols;
        const prose_measure: ?usize = if (self.assistant_mode and width >= side_rail.compact_min) side_rail.prose_measure else null;
        if (self.active_thread != null) {
            try self.prepareActiveThreadLayout(safe_width, prose_measure);
            return;
        }
        const measure_changed = self.rendered_prose_measure != prose_measure;
        if (self.rendered_width == safe_width and !measure_changed and self.rendered_version == self.version and !self.needs_full_layout) {
            self.flushPendingViewportAnchor(width);
            return;
        }

        const full_rebuild = self.needs_full_layout or measure_changed or
            self.rendered_width != safe_width or
            self.rendered_entry_count > self.entries.items.len or
            (self.tool_display_mode.isFolded() and self.rendered_entry_count < self.entries.items.len);

        self.invalidatePendingFilePress();
        if (full_rebuild) {
            if (self.rendered_width != safe_width or measure_changed) {
                if (self.selection) |sel| {
                    if (sel.dragging or self.selection_anchor == null) {
                        self.resetSelection();
                    }
                }
            }
            self.clearRenderedRows();
            self.rendered_entry_count = 0;
            self.auto_anchor_row = null;
            self.auto_anchor_end = null;
        }

        self.rendered_prose_measure = prose_measure;

        var entry_notes: std.ArrayList(Annotation) = .empty;
        defer entry_notes.deinit(self.allocator);

        var entry_index = self.rendered_entry_count;
        while (entry_index < self.entries.items.len) : (entry_index += 1) {
            const entry = &self.entries.items[entry_index];
            if (!self.entryVisible(entry)) continue;

            if (self.tool_display_mode.isFolded()) {
                if (self.findFoldableToolRun(self.entries.items, entry_index)) |run| {
                    const prev_is_tool = self.rendered_rows.items.len > 0 and blk: {
                        const last_entry_idx = self.rendered_rows.items[self.rendered_rows.items.len - 1].entry_index orelse break :blk false;
                        break :blk self.entries.items[last_entry_idx].isTool();
                    };
                    if (self.rendered_rows.items.len > 0 and !prev_is_tool) {
                        try self.rendered_rows.ensureUnusedCapacity(self.allocator, 1);
                        const empty_text = try self.allocator.dupe(u8, "");
                        errdefer self.allocator.free(empty_text);
                        const empty_plain = try self.allocator.dupe(u8, "");
                        self.rendered_rows.appendAssumeCapacity(.{
                            .text = empty_text,
                            .plain = empty_plain,
                            .entry_index = null,
                        });
                    }
                    const fold_rows = try self.formatFoldedToolGroupRows(run, safe_width);
                    defer codeshape.freeRows(self.allocator, fold_rows);
                    for (fold_rows) |row| {
                        const plain = try codeshape.stripAnsi(self.allocator, row);
                        errdefer self.allocator.free(plain);
                        const owned = try self.allocator.dupe(u8, row);
                        errdefer self.allocator.free(owned);
                        try self.rendered_rows.append(self.allocator, .{
                            .text = owned,
                            .plain = plain,
                            .entry_index = entry_index,
                        });
                    }
                    entry_index = run.last_idx;
                    continue;
                }
            }
            if ((entry.kind == .assistant_prose or entry.kind == .user_prose) and !self.saw_file_uri) {
                if (rex_mod.containsIgnoreCase(entry.text, "file://")) {
                    self.saw_file_uri = true;
                }
            }

            entry_notes.clearRetainingCapacity();
            for (self.annotations.items) |*annotation| {
                if (annotation.entry_index == entry_index) {
                    try entry_notes.append(self.allocator, annotation.*);
                }
            }

            const process_rex_files = self.rex_file_links_active and
                self.rex_io != null and
                self.rex_workspace_root != null and
                (entry.kind == .assistant_prose or entry.kind == .user_prose);

            const is_plain_streaming_prose = entry.kind == .assistant_prose and
                entry_notes.items.len == 0 and
                std.mem.indexOf(u8, entry.text, "[[delegation:") == null;

            const resume_in_place = is_plain_streaming_prose and
                self.stream_cache.active and
                self.stream_cache.rendered_in_place and
                self.stream_cache.entry_index == entry_index and
                self.stream_cache.width == safe_width and
                self.stream_cache.prose_measure == prose_measure and
                self.stream_cache.color == self.color and
                self.stream_cache.layout_mode == self.layout_mode and
                self.stream_cache.rendered_stable_count == self.stream_cache.stable_rows.items.len and
                self.stream_cache.rendered_row_start + self.stream_cache.rendered_stable_count == self.rendered_rows.items.len and
                self.stream_cache.stable_text.len <= entry.text.len and
                std.mem.eql(u8, entry.text[0..self.stream_cache.stable_text.len], self.stream_cache.stable_text);

            if (!resume_in_place and self.stream_cache.rendered_in_place and self.stream_cache.entry_index == entry_index) {
                self.truncateRenderedFromEntry(entry_index);
            }

            if (!resume_in_place) {
                const prev_is_tool = self.rendered_rows.items.len > 0 and blk: {
                    const last_entry_idx = self.rendered_rows.items[self.rendered_rows.items.len - 1].entry_index orelse break :blk false;
                    break :blk self.entries.items[last_entry_idx].isTool();
                };
                const tight_tools = prev_is_tool and entry.isTool();
                const needs_gap = self.rendered_rows.items.len > 0 and !tight_tools;
                if (needs_gap) {
                    try self.rendered_rows.ensureUnusedCapacity(self.allocator, 1);
                    const empty_text = try self.allocator.dupe(u8, "");
                    errdefer self.allocator.free(empty_text);
                    const empty_plain = try self.allocator.dupe(u8, "");
                    self.rendered_rows.appendAssumeCapacity(.{
                        .text = empty_text,
                        .plain = empty_plain,
                        .entry_index = null,
                    });
                }

                if (self.auto_anchor_entry) |anchor_entry| {
                    if (entry_index == anchor_entry) {
                        self.auto_anchor_row = self.rendered_rows.items.len;
                    }
                }
            }

            if (is_plain_streaming_prose) {
                const entry_row_start = if (resume_in_place) self.stream_cache.rendered_row_start else self.rendered_rows.items.len;
                const prev_stable_count = if (resume_in_place) self.stream_cache.rendered_stable_count else 0;
                const parts = try self.updateStreamCache(entry_index, entry.text, safe_width);
                defer codeshape.freeRows(self.allocator, parts.tail_rows);

                const stable_rows = parts.stable_rows;
                const start_stable = if (resume_in_place and prev_stable_count <= stable_rows.len) prev_stable_count else 0;
                const new_stable_rows = stable_rows[start_stable..];
                const need_tail_sep = stable_rows.len > 0 and parts.tail_rows.len > 0;
                const add_count = new_stable_rows.len + (if (need_tail_sep) @as(usize, 1) else 0) + parts.tail_rows.len;
                const saved_rows_len = self.rendered_rows.items.len;
                errdefer {
                    if (stable_rows.len != prev_stable_count) {
                        self.truncateRenderedFromEntry(entry_index);
                    } else {
                        self.truncateRenderedRowsFrom(saved_rows_len);
                    }
                }

                try self.rendered_rows.ensureUnusedCapacity(self.allocator, add_count);
                var rex_state: RexFileRowState = .{
                    .next_occurrence = if (resume_in_place) self.stream_cache.rendered_rex_next_occ else 0,
                };
                defer rex_state.deinit(self.allocator);

                for (new_stable_rows) |styled_row| {
                    try self.appendRenderedProseRow(styled_row, entry_index, process_rex_files, &rex_state);
                }
                const stable_rex_next_occ = rex_state.next_occurrence;
                if (need_tail_sep) {
                    try self.appendRenderedProseRow("", entry_index, false, &rex_state);
                }
                for (parts.tail_rows) |styled_row| {
                    try self.appendRenderedProseRow(styled_row, entry_index, process_rex_files, &rex_state);
                }

                if (self.stream_cache.active and self.stream_cache.entry_index == entry_index and stable_rows.len > 0) {
                    self.stream_cache.rendered_in_place = true;
                    self.stream_cache.rendered_row_start = entry_row_start;
                    self.stream_cache.rendered_stable_count = stable_rows.len;
                    self.stream_cache.rendered_rex_next_occ = stable_rex_next_occ;
                }
                if (self.auto_anchor_entry) |anchor_entry| {
                    if (entry_index == anchor_entry) {
                        self.auto_anchor_end = self.rendered_rows.items.len;
                    }
                }
                continue;
            }

            var maybe_prep: ?delegation_ui.PreprocessedProse = null;
            defer if (maybe_prep) |p| p.deinit(self.allocator);

            const queued_link = if (entry.delegation_id) |id| try self.queuedLinkAuthorized(id) else false;
            const base_rows = if (entry.kind == .delegation_queued)
                try self.formatDelegationQueued(entry_index, entry.text, queued_link, safe_width)
            else if (entry.kind == .assistant_prose and std.mem.indexOf(u8, entry.text, "[[delegation:") != null) blk: {
                maybe_prep = try delegation_ui.preprocessAssistantProse(self.allocator, entry.text, self.delegation_store, @min(safe_width, prose_measure orelse safe_width));
                break :blk try codeshape.formatProseStyled(self.allocator, maybe_prep.?.text, safe_width, .{
                    .color = self.color,
                    .layout = self.layout_mode,
                    .prose_measure = prose_measure,
                });
            } else try self.formatEntry(entry_index, &self.entries.items[entry_index], safe_width);
            defer codeshape.freeRows(self.allocator, base_rows);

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
            var rex_state: RexFileRowState = .{};
            defer rex_state.deinit(self.allocator);

            if (maybe_prep) |prep| {
                var active_occ: ?usize = null;
                var next_occ: usize = 0;
                var active_unavail: bool = false;
                for (composed) |row| {
                    const row_idx = self.rendered_rows.items.len;
                    var fin = try delegation_ui.finalizeLinkRow(
                        self.allocator,
                        row.text,
                        row.plain,
                        entry_index,
                        row_idx,
                        prep.occurrences,
                        &active_occ,
                        &next_occ,
                        &active_unavail,
                        self.focused_link,
                        self.color,
                        &self.rendered_links,
                    );
                    self.allocator.free(row.text);
                    self.allocator.free(row.plain);
                    if (process_rex_files) {
                        const rewritten = try self.processRexFileLinksRow(
                            fin.text,
                            entry_index,
                            row_idx,
                            &rex_state,
                            &self.rendered_file_links,
                            self.focused_file_link,
                        );
                        self.allocator.free(fin.text);
                        fin.text = rewritten;
                    }
                    self.rendered_rows.appendAssumeCapacity(.{
                        .text = fin.text,
                        .plain = fin.plain,
                        .entry_index = entry_index,
                    });
                }
            } else {
                if (queued_link) {
                    var spans: std.ArrayList(delegation_ui.RenderedLinkSpan) = .empty;
                    defer spans.deinit(self.allocator);
                    errdefer for (spans.items) |span| span.deinit(self.allocator);
                    for (base_rows, 0..) |row, row_index| {
                        const cols = displayWidth(row);
                        if (cols == 0) continue;
                        try spans.ensureUnusedCapacity(self.allocator, 1);
                        spans.appendAssumeCapacity(.{
                            .rendered_row = self.rendered_rows.items.len + row_index,
                            .start_col = 0,
                            .end_col = cols,
                            .entry_index = entry_index,
                            .occurrence_index = 0,
                            .delegation_id = try self.allocator.dupe(u8, entry.delegation_id.?),
                        });
                    }
                    try self.rendered_links.appendSlice(self.allocator, spans.items);
                }
                var image_row: usize = 0;
                var next_image: usize = 0;
                for (composed, 0..) |row, row_index| {
                    const rendered_row_idx = self.rendered_rows.items.len;
                    const preview = if (row_index == image_row) self.nextInlineImage(entry, safe_width, &next_image, &image_row) else null;
                    var final_text = row.text;
                    if (process_rex_files) {
                        final_text = try self.processRexFileLinksRow(
                            row.text,
                            entry_index,
                            rendered_row_idx,
                            &rex_state,
                            &self.rendered_file_links,
                            self.focused_file_link,
                        );
                        self.allocator.free(row.text);
                    }
                    self.rendered_rows.appendAssumeCapacity(.{
                        .inline_image = preview,
                        .text = final_text,
                        .plain = row.plain,
                        .entry_index = entry_index,
                    });
                }
            }
            if (self.auto_anchor_entry) |anchor_entry| {
                if (entry_index == anchor_entry) {
                    self.auto_anchor_end = self.rendered_rows.items.len;
                }
            }
            self.allocator.free(composed);
        }

        if (self.focused_file_link) |focused| {
            var still_present = false;
            for (self.rendered_file_links.items) |span| {
                if (span.anchor().eql(focused)) {
                    still_present = true;
                    break;
                }
            }
            if (!still_present) self.focused_file_link = null;
        }
        try self.reanchorSelection();
        self.rendered_entry_count = self.entries.items.len;
        self.rendered_width = safe_width;
        self.rendered_version = self.version;
        self.needs_full_layout = false;
        self.flushPendingViewportAnchor(width);
    }

    fn appendRenderedProseRow(
        self: *App,
        styled_row: []const u8,
        entry_index: usize,
        process_rex_files: bool,
        rex_state: *RexFileRowState,
    ) error{OutOfMemory}!void {
        const plain = try codeshape.stripAnsi(self.allocator, styled_row);
        errdefer self.allocator.free(plain);
        const row_idx = self.rendered_rows.items.len;
        const text = if (process_rex_files)
            try self.processRexFileLinksRow(styled_row, entry_index, row_idx, rex_state, &self.rendered_file_links, self.focused_file_link)
        else
            try self.allocator.dupe(u8, styled_row);
        self.rendered_rows.appendAssumeCapacity(.{
            .text = text,
            .plain = plain,
            .entry_index = entry_index,
        });
    }

    const RexFileRowState = struct {
        next_occurrence: usize = 0,
        continued_uri: ?[]u8 = null,
        continued_occurrence: usize = 0,

        fn deinit(self: *RexFileRowState, allocator: std.mem.Allocator) void {
            if (self.continued_uri) |uri| allocator.free(uri);
            self.continued_uri = null;
        }
    };

    fn processRexFileLinksRow(
        self: *App,
        styled_in: []const u8,
        entry_index: usize,
        rendered_row: usize,
        state: *RexFileRowState,
        out_links: *std.ArrayList(RenderedFileLinkSpan),
        focused_file_link: ?FileLinkAnchor,
    ) error{OutOfMemory}![]u8 {
        if (std.mem.indexOf(u8, styled_in, "\x1b]8;") == null) {
            state.deinit(self.allocator);
            return self.allocator.dupe(u8, styled_in);
        }

        const io = self.rex_io orelse return self.allocator.dupe(u8, styled_in);
        const workspace_root = self.rex_workspace_root orelse return self.allocator.dupe(u8, styled_in);

        const ActiveFileSpan = struct {
            start_col: usize,
            occurrence: usize,
            uri: []const u8,
            line: ?usize,
            focused: bool,
            last_was_no_underline: bool = false,
        };

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        try out.ensureTotalCapacity(self.allocator, styled_in.len);

        var col: usize = 0;
        var saw_non_space = false;
        var active: ?ActiveFileSpan = null;
        var next_continued_uri: ?[]u8 = null;
        errdefer if (next_continued_uri) |u| self.allocator.free(u);
        var next_continued_occ: usize = 0;

        var index: usize = 0;
        while (index < styled_in.len) {
            const esc_len = codeshape.escapeSequenceLen(styled_in, index);
            if (esc_len > 0) {
                const seq = styled_in[index .. index + esc_len];
                switch (codeshape.classifyOsc8(seq)) {
                    .open => {
                        const uri = codeshape.extractOsc8Uri(seq) orelse "";
                        const validated = rex_mod.validateWorkspaceFileUri(self.allocator, io, workspace_root, uri) catch null;
                        if (validated) |target| {
                            defer target.deinit(self.allocator);
                            const occ: usize = blk: {
                                if (!saw_non_space) {
                                    if (state.continued_uri) |prev_uri| {
                                        if (std.mem.eql(u8, prev_uri, uri)) {
                                            const reused = state.continued_occurrence;
                                            state.deinit(self.allocator);
                                            break :blk reused;
                                        }
                                    }
                                }
                                state.deinit(self.allocator);
                                const fresh = state.next_occurrence;
                                state.next_occurrence += 1;
                                break :blk fresh;
                            };
                            const is_focused = if (focused_file_link) |focused|
                                focused.eql(.{ .entry_index = entry_index, .occurrence_index = occ })
                            else
                                false;
                            active = .{
                                .start_col = col,
                                .occurrence = occ,
                                .uri = uri,
                                .line = target.line,
                                .focused = is_focused,
                            };
                            if (is_focused and self.color) {
                                try out.appendSlice(self.allocator, "\x1b[7;1m");
                            }
                            index += esc_len;
                            continue;
                        }
                        try out.appendSlice(self.allocator, seq);
                        index += esc_len;
                        continue;
                    },
                    .close => {
                        if (active) |span| {
                            if (col > span.start_col) {
                                try out_links.ensureUnusedCapacity(self.allocator, 1);
                                out_links.appendAssumeCapacity(.{
                                    .rendered_row = rendered_row,
                                    .start_col = span.start_col,
                                    .end_col = col,
                                    .entry_index = entry_index,
                                    .occurrence_index = span.occurrence,
                                    .raw_uri = try self.allocator.dupe(u8, span.uri),
                                    .line = span.line,
                                });
                            }
                            if (span.focused and self.color) {
                                try out.appendSlice(self.allocator, "\x1b[0m");
                            }
                            const rest = styled_in[index + esc_len ..];
                            if (!span.last_was_no_underline and std.mem.startsWith(u8, rest, "\x1b[0m")) {
                                if (next_continued_uri) |old| self.allocator.free(old);
                                next_continued_uri = try self.allocator.dupe(u8, span.uri);
                                next_continued_occ = span.occurrence;
                            }
                            active = null;
                            index += esc_len;
                            continue;
                        }
                        try out.appendSlice(self.allocator, seq);
                        index += esc_len;
                        continue;
                    },
                    .none => {
                        if (active) |*span| {
                            if (std.mem.eql(u8, seq, codeshape.palette.no_underline)) {
                                span.last_was_no_underline = true;
                            }
                            if (!span.focused) {
                                try out.appendSlice(self.allocator, seq);
                            }
                        } else {
                            try out.appendSlice(self.allocator, seq);
                        }
                        index += esc_len;
                        continue;
                    },
                }
            }

            const g = codeshape.nextGrapheme(styled_in, index);
            const slice = styled_in[index .. index + g.len];
            if (slice.len != 1 or slice[0] != ' ') {
                saw_non_space = true;
            }
            try out.appendSlice(self.allocator, slice);
            col += g.width;
            index += g.len;
        }

        if (active) |span| {
            if (col > span.start_col) {
                try out_links.ensureUnusedCapacity(self.allocator, 1);
                out_links.appendAssumeCapacity(.{
                    .rendered_row = rendered_row,
                    .start_col = span.start_col,
                    .end_col = col,
                    .entry_index = entry_index,
                    .occurrence_index = span.occurrence,
                    .raw_uri = try self.allocator.dupe(u8, span.uri),
                    .line = span.line,
                });
            }
            if (span.focused and self.color) {
                try out.appendSlice(self.allocator, "\x1b[0m");
            }
        }

        state.deinit(self.allocator);
        state.continued_uri = next_continued_uri;
        state.continued_occurrence = next_continued_occ;
        return out.toOwnedSlice(self.allocator);
    }

    fn formatEntry(self: *App, entry_index: usize, entry: *Entry, width: usize) error{OutOfMemory}![][]u8 {
        return switch (entry.kind) {
            .user_prose => self.formatUserWithImages(entry, width),
            .assistant_prose => self.formatStreamingProse(entry_index, entry.text, width),
            .assistant_reasoning => self.formatReasoningEntry(entry.text, width),
            .literal => codeshape.formatLiteral(self.allocator, entry.text, width),
            .delegation_queued => unreachable,
            .handoff_sent => self.formatHandoffEntry(entry.text, width),
            .turn_summary => self.formatTurnSummaryEntry(entry.text, width),
            .tool_card => tool_card_mod.renderCardMut(
                self.allocator,
                &entry.tool_card.?,
                width,
                self.color,
                self.tool_display_mode.isExpanded(),
                self.tool_clock_ms,
                self.tool_reasoning_mode,
                self.tool_reasoning_lines,
            ),
        };
    }

    fn queuedLinkAuthorized(self: *App, id: []const u8) error{OutOfMemory}!bool {
        const store = self.delegation_store orelse return false;
        const auth = (try store.lookupAuthorized(id)) orelse return false;
        auth.deinit(store.allocator);
        return true;
    }

    fn formatDelegationQueued(self: *App, entry_index: usize, text: []const u8, authorized: bool, width: usize) error{OutOfMemory}![][]u8 {
        if (!authorized) return codeshape.formatLiteral(self.allocator, "Queued · [delegation unavailable]", width);
        const rows = try codeshape.formatLiteral(self.allocator, text, width);
        errdefer codeshape.freeRows(self.allocator, rows);
        if (self.color) {
            const focused = if (self.focused_link) |link| link.eql(.{ .entry_index = entry_index, .occurrence_index = 0 }) else false;
            for (rows) |*row| {
                const styled = try delegation_ui.styleLinkLabel(self.allocator, row.*, focused);
                self.allocator.free(row.*);
                row.* = styled;
            }
        }
        return rows;
    }

    const StreamProseParts = struct {
        stable_rows: []const []u8,
        tail_rows: [][]u8,
    };

    fn updateStreamCache(self: *App, entry_index: usize, text: []const u8, width: usize) error{OutOfMemory}!StreamProseParts {
        const stable_end = codeshape.stableMarkdownPrefixLen(text);
        if (stable_end == 0) {
            if (self.stream_cache.active and self.stream_cache.entry_index == entry_index) {
                self.stream_cache.reset(self.allocator);
            }
            const tail_rows = try codeshape.formatProseStyled(self.allocator, text, width, .{
                .color = self.color,
                .layout = self.layout_mode,
                .prose_measure = self.rendered_prose_measure,
            });
            return .{ .stable_rows = &.{}, .tail_rows = tail_rows };
        }

        const cache_matches = self.stream_cache.active and
            self.stream_cache.entry_index == entry_index and
            self.stream_cache.width == width and
            self.stream_cache.prose_measure == self.rendered_prose_measure and
            self.stream_cache.color == self.color and
            self.stream_cache.layout_mode == self.layout_mode and
            self.stream_cache.stable_text.len <= stable_end and
            std.mem.eql(u8, text[0..self.stream_cache.stable_text.len], self.stream_cache.stable_text);

        if (!cache_matches) {
            self.stream_cache.reset(self.allocator);
            self.stream_cache.entry_index = entry_index;
            self.stream_cache.width = width;
            self.stream_cache.prose_measure = self.rendered_prose_measure;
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
                .prose_measure = self.rendered_prose_measure,
            });
            errdefer codeshape.freeRows(self.allocator, delta_rows);

            const need_sep = delta_rows.len > 0 and self.stream_cache.stable_rows.items.len > 0;
            const sep_row: ?[]u8 = if (need_sep) try self.allocator.dupe(u8, "") else null;
            errdefer if (sep_row) |row| self.allocator.free(row);

            if (delta_rows.len > 0) {
                try self.stream_cache.stable_rows.ensureUnusedCapacity(
                    self.allocator,
                    delta_rows.len + @as(usize, if (need_sep) 1 else 0),
                );
            }

            const new_prefix = try self.allocator.dupe(u8, text[0..stable_end]);
            if (sep_row) |row| {
                self.stream_cache.stable_rows.appendAssumeCapacity(row);
            }
            for (delta_rows) |row| {
                self.stream_cache.stable_rows.appendAssumeCapacity(row);
            }
            self.allocator.free(delta_rows);

            if (self.stream_cache.stable_text.len > 0) self.allocator.free(self.stream_cache.stable_text);
            self.stream_cache.stable_text = new_prefix;
        }

        const tail_text = text[self.stream_cache.stable_text.len..];
        const tail_rows = if (std.mem.trim(u8, tail_text, " \t\r\n").len > 0)
            try codeshape.formatProseStyled(self.allocator, tail_text, width, .{
                .color = self.color,
                .layout = self.layout_mode,
                .prose_measure = self.rendered_prose_measure,
            })
        else
            try self.allocator.alloc([]u8, 0);

        return .{
            .stable_rows = self.stream_cache.stable_rows.items,
            .tail_rows = tail_rows,
        };
    }

    fn formatStreamingProse(self: *App, entry_index: usize, text: []const u8, width: usize) error{OutOfMemory}![][]u8 {
        const parts = try self.updateStreamCache(entry_index, text, width);
        defer codeshape.freeRows(self.allocator, parts.tail_rows);

        const need_sep = parts.stable_rows.len > 0 and parts.tail_rows.len > 0;
        const total = parts.stable_rows.len + (if (need_sep) @as(usize, 1) else 0) + parts.tail_rows.len;
        var out = try self.allocator.alloc([]u8, total);
        var written: usize = 0;
        errdefer {
            for (out[0..written]) |r| self.allocator.free(r);
            self.allocator.free(out);
        }

        for (parts.stable_rows) |row| {
            out[written] = try self.allocator.dupe(u8, row);
            written += 1;
        }
        if (need_sep) {
            out[written] = try self.allocator.dupe(u8, "");
            written += 1;
        }
        for (parts.tail_rows) |row| {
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
            .prose_measure = self.rendered_prose_measure,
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

    fn imagePreviewSize(self: *const App, attachment: image.Attachment, width: usize) ?kitty.Size {
        if (!self.inline_images) return null;
        return kitty.thumbnail(attachment, width -| 2);
    }

    fn nextInlineImage(self: *const App, entry: *const Entry, width: usize, next: *usize, row: *usize) ?InlineImage {
        while (next.* < entry.images.len) {
            const index = next.*;
            const attachment = entry.images[index];
            next.* += 1;
            if (self.imagePreviewSize(attachment, width)) |size| {
                row.* += size.rows;
                return .{ .attachment = attachment, .size = size, .entry_revision = entry.image_revision, .index = index };
            }
        }
        return null;
    }

    fn formatUserWithImages(self: *App, entry: *const Entry, width: usize) error{OutOfMemory}![][]u8 {
        const band_bg = if (entry.failed_reason != null)
            failed_user_band_bg
        else if (entry.queued)
            queued_user_band_bg
        else
            user_band_bg;
        if (entry.images.len == 0 and entry.failed_reason == null) {
            return self.formatUserEntry(entry.text, width, band_bg);
        }
        var rows: std.ArrayList([]u8) = .empty;
        errdefer {
            for (rows.items) |row| self.allocator.free(row);
            rows.deinit(self.allocator);
        }
        for (entry.images) |attachment| {
            const size = self.imagePreviewSize(attachment, width) orelse continue;
            try rows.ensureUnusedCapacity(self.allocator, size.rows);
            for (0..size.rows) |_| rows.appendAssumeCapacity(try self.allocator.dupe(u8, ""));
        }
        for (entry.images, 1..) |attachment, index| {
            var buffer: [80]u8 = undefined;
            const label = image.badge(&buffer, attachment, index);
            const clipped = label[0..codeshape.nextColumnEnd(label, width)];
            try rows.ensureUnusedCapacity(self.allocator, 1);
            const row = if (self.color)
                try styleBandRow(self.allocator, clipped, width, band_bg)
            else
                try self.allocator.dupe(u8, clipped);
            rows.appendAssumeCapacity(row);
        }
        if (entry.text.len != 0) {
            const prose = try self.formatUserEntry(entry.text, width, band_bg);
            errdefer codeshape.freeRows(self.allocator, prose);
            try rows.appendSlice(self.allocator, prose);
            self.allocator.free(prose);
        }
        if (entry.failed_reason) |reason| {
            const status = try std.fmt.allocPrint(
                self.allocator,
                "✕ Not sent: {s} (/retry or /retry edit)",
                .{reason},
            );
            defer self.allocator.free(status);
            const status_rows = try self.formatUserEntry(status, width, band_bg);
            errdefer codeshape.freeRows(self.allocator, status_rows);
            try rows.appendSlice(self.allocator, status_rows);
            self.allocator.free(status_rows);
        }
        return rows.toOwnedSlice(self.allocator);
    }

    fn formatUserEntry(self: *App, text: []const u8, width: usize, band_bg: []const u8) error{OutOfMemory}![][]u8 {
        const plain_rows = try codeshape.formatProseStyled(self.allocator, text, width, .{
            .color = self.color,
            .layout = self.layout_mode,
            .prose_measure = self.rendered_prose_measure,
            .first_prefix = user_gutter,
            .rest_prefix = user_gutter,
        });
        if (!self.color) return plain_rows;
        defer codeshape.freeRows(self.allocator, plain_rows);

        const styled_rows = try self.allocator.alloc([]u8, plain_rows.len);
        var built: usize = 0;
        errdefer {
            for (styled_rows[0..built]) |row| self.allocator.free(row);
            self.allocator.free(styled_rows);
        }

        for (plain_rows, 0..) |plain, index| {
            styled_rows[index] = try styleBandRow(self.allocator, plain, width, band_bg);
            built += 1;
        }
        return styled_rows;
    }

    fn formatHandoffEntry(self: *App, text: []const u8, width: usize) error{OutOfMemory}![][]u8 {
        const rows = try codeshape.formatLiteral(self.allocator, text, width);
        errdefer codeshape.freeRows(self.allocator, rows);
        if (self.color) {
            for (rows) |*row| {
                const styled = try styleBandRow(self.allocator, row.*, width, handoff_band_bg);
                self.allocator.free(row.*);
                row.* = styled;
            }
        }
        return rows;
    }

    const ViewportAnchor = struct {
        was_at_bottom: bool,
        was_auto: bool,
        entry_index: ?usize,
        row_offset: usize,
    };

    fn captureViewportAnchor(self: *App, window: Window) ViewportAnchor {
        self.prepareLayout(window.cols) catch {};
        return self.capturePreparedViewportAnchor(window);
    }

    fn capturePreparedViewportAnchor(self: *const App, window: Window) ViewportAnchor {
        const layout = self.layoutFor(window);
        const rows = self.activeRenderedRowsConst();
        const total = rows.len;
        const first = self.firstVisibleRow(layout.history_rows);
        const scroll = self.activeScrollConst();
        const was_at_bottom = total <= first + layout.history_rows;
        const was_auto = scroll == .auto;

        var anchor_entry: ?usize = null;
        var anchor_offset: usize = 0;
        if (!was_at_bottom and !was_auto and scroll != .follow_bottom and first < total) {
            var row_idx = first;
            while (row_idx < total) : (row_idx += 1) {
                if (rows[row_idx].entry_index) |entry_idx| {
                    anchor_entry = entry_idx;
                    var start_idx = row_idx;
                    while (start_idx > 0 and rows[start_idx - 1].entry_index == entry_idx) {
                        start_idx -= 1;
                    }
                    anchor_offset = if (row_idx == first) first - start_idx else 0;
                    break;
                }
            }
        }
        return .{
            .was_at_bottom = was_at_bottom,
            .was_auto = was_auto,
            .entry_index = anchor_entry,
            .row_offset = anchor_offset,
        };
    }

    fn restoreViewportAnchor(self: *App, window: Window, anchor: ViewportAnchor) void {
        self.last_window = window;
        self.pending_viewport_anchor = null;
        self.prepareLayout(window.cols) catch {};
        self.applyViewportAnchor(window, anchor);
    }

    fn flushPendingViewportAnchor(self: *App, width: usize) void {
        const anchor = self.pending_viewport_anchor orelse return;
        self.pending_viewport_anchor = null;
        const win = self.last_window orelse return;
        self.applyViewportAnchor(.{ .rows = win.rows, .cols = width }, anchor);
    }

    fn applyViewportAnchor(self: *App, window: Window, anchor: ViewportAnchor) void {
        const layout = self.layoutFor(window);
        const rows = self.activeRenderedRowsConst();
        const total = rows.len;
        const max_scroll = total -| layout.history_rows;
        const scroll = self.activeScrollPtr();

        if (scroll.* == .follow_bottom) {
            return;
        }
        if (anchor.was_at_bottom) {
            const eff_anchor = self.activeAutoAnchorRow(layout.history_rows);
            if (max_scroll == 0 or (anchor.was_auto and (eff_anchor == null or max_scroll <= eff_anchor.?))) {
                scroll.pinAuto();
            } else {
                scroll.pinBottom();
            }
        } else if (anchor.entry_index) |entry_idx| {
            var entry_start: ?usize = null;
            for (rows, 0..) |*row, row_idx| {
                if (row.entry_index == entry_idx) {
                    entry_start = row_idx;
                    break;
                }
            }
            if (entry_start) |start| {
                var entry_len: usize = 1;
                while (start + entry_len < total and
                    rows[start + entry_len].entry_index == entry_idx)
                {
                    entry_len += 1;
                }
                const clamped_offset = @min(anchor.row_offset, entry_len - 1);
                const target = @min(start + clamped_offset, max_scroll);
                scroll.* = .{ .manual = .{ .top = target, .target = target } };
            }
        }
    }

    fn captureLastViewportAnchor(self: *App) ?ViewportAnchor {
        const window = self.last_window orelse return null;
        return self.captureViewportAnchor(window);
    }

    fn restoreLastViewportAnchor(self: *App, maybe_anchor: ?ViewportAnchor) void {
        const anchor = maybe_anchor orelse return;
        const window = self.last_window orelse return;
        self.restoreViewportAnchor(window, anchor);
    }

    pub fn resize(self: *App, old_window: Window, new_window: Window) void {
        self.invalidatePendingFilePress();
        if (self.workDock(new_window.cols).cols == 0) {
            self.rail.resizing = false;
            self.rail.resize_dragged = false;
            self.rail.last_divider_click = null;
        }
        if (self.active_thread) |*thread| {
            self.last_window = new_window;
            thread.selection = null;
            thread.header_width = 0;
            self.prepareLayout(new_window.cols) catch {};
            const layout = self.layoutFor(new_window);
            switch (thread.scroll) {
                .manual => |*m| {
                    const max_scroll = thread.rendered_rows.items.len -| layout.history_rows;
                    m.top = @min(m.top, max_scroll);
                    m.target = @min(m.target, max_scroll);
                },
                else => {},
            }
            thread.revision += 1;
            return;
        }
        const anchor = self.captureViewportAnchor(old_window);
        self.restoreViewportAnchor(new_window, anchor);
    }

    fn effectiveAutoAnchorRow(self: *const App, history_rows: usize) ?usize {
        const start = self.auto_anchor_row orelse return null;
        const anchor_entry = self.auto_anchor_entry orelse return start;
        if (anchor_entry >= self.entries.items.len) return start;
        if (self.entries.items[anchor_entry].kind != .user_prose) return start;
        const end = self.auto_anchor_end orelse return start;
        if (end <= start or self.rendered_rows.items.len <= end) return start;

        const prompt_rows = end - start;
        const min_reply_rows = @min(history_rows / 2, 4);
        const max_visible_prompt_rows = @max(history_rows -| min_reply_rows, 1);
        if (prompt_rows <= max_visible_prompt_rows) return start;
        return end - max_visible_prompt_rows;
    }

    pub fn scrollBy(self: *App, window: Window, delta: isize) bool {
        self.invalidatePendingFilePress();
        self.last_window = window;
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        const total = self.activeRenderedRowsConst().len;
        const anchor = self.activeAutoAnchorRow(layout.history_rows);
        return self.activeScrollPtr().jumpBy(total, layout.history_rows, anchor, delta);
    }

    pub fn smoothScrollBy(self: *App, window: Window, delta: isize) bool {
        self.invalidatePendingFilePress();
        self.last_window = window;
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        const total = self.activeRenderedRowsConst().len;
        const anchor = self.activeAutoAnchorRow(layout.history_rows);
        return self.activeScrollPtr().smoothBy(total, layout.history_rows, anchor, delta);
    }

    pub fn scrollPage(self: *App, window: Window, down: bool) bool {
        self.last_window = window;
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        const step: isize = @intCast(@max(layout.history_rows / 2, 1));
        return self.smoothScrollBy(window, if (down) step else -step);
    }

    pub fn scrollToBottom(self: *App, window: Window) bool {
        self.invalidatePendingFilePress();
        self.last_window = window;
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        const total = self.activeRenderedRowsConst().len;
        const anchor = self.activeAutoAnchorRow(layout.history_rows);
        return self.activeScrollPtr().jumpToBottom(total, layout.history_rows, anchor);
    }

    pub fn scrollToTop(self: *App, window: Window) bool {
        self.invalidatePendingFilePress();
        self.last_window = window;
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        const total = self.activeRenderedRowsConst().len;
        const anchor = self.activeAutoAnchorRow(layout.history_rows);
        return self.activeScrollPtr().jumpToTop(total, layout.history_rows, anchor);
    }

    pub fn isScrolling(self: *const App) bool {
        return self.activeScrollConst().isAnimating();
    }

    pub fn stepScroll(self: *App, window: Window) bool {
        if (!self.activeScrollConst().isAnimating()) return false;
        self.invalidatePendingFilePress();
        self.last_window = window;
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        const total = self.activeRenderedRowsConst().len;
        const anchor = self.activeAutoAnchorRow(layout.history_rows);
        return self.activeScrollPtr().step(total, layout.history_rows, anchor);
    }

    fn firstVisibleRow(self: *const App, history_rows: usize) usize {
        return self.activeScrollConst().firstVisible(self.activeRenderedRowsConst().len, history_rows, self.activeAutoAnchorRow(history_rows));
    }

    pub fn rowsBelowViewport(self: *const App, window: Window) usize {
        const layout = self.layoutFor(window);
        const total = self.activeRenderedRowsConst().len;
        const first = self.firstVisibleRow(layout.history_rows);
        return total -| (first + layout.history_rows);
    }

    pub fn rowsAboveViewport(self: *const App, window: Window) usize {
        const layout = self.layoutFor(window);
        return self.firstVisibleRow(layout.history_rows);
    }

    pub fn frameGeometry(self: *App, terminal: Window) FrameGeometry {
        self.last_window = terminal;
        if (self.overlay.isActive()) {
            self.prepareOverlay(terminal) catch {};
            return .{
                .window = terminal,
                .layout = self.layoutFor(terminal),
                .first_visible_row = 0,
                .rows_below_viewport = 0,
            };
        }
        const dock = self.workDock(terminal.cols);
        const window = chatWindowForDock(terminal, dock);
        const composer_layout = if (self.active_thread != null)
            null
        else if (self.chatPromptRowCap(window.rows)) |cap|
            self.composer.layoutFrame(chatPromptAvailableCols(window.cols), cap)
        else
            null;
        const prompt_rows = if (composer_layout) |fl| fl.visible_rows else 1;
        const layout = self.layoutForWithPromptRows(window, dock, prompt_rows);
        const first_visible = self.firstVisibleRow(layout.history_rows);
        const total = self.activeRenderedRowsConst().len;
        const rows_below = total -| (first_visible + layout.history_rows);
        return .{
            .window = window,
            .layout = layout,
            .dock = dock,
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

    pub fn hasImage(self: *const App, entry_revision: u64, image_index: usize) bool {
        for (self.entries.items) |entry| {
            if (entry.image_revision == entry_revision and image_index < entry.images.len) {
                return true;
            }
        }
        return false;
    }

    pub fn inlineImageAt(self: *const App, geom: FrameGeometry, row: usize) ?InlineImage {
        if (!self.inline_images or self.hasOverlay() or self.hasActiveThread() or self.hasSelection()) return null;
        const layout = geom.layout;
        const offset = layout.messageRowOffset(row) orelse return null;
        const index = geom.first_visible_row + offset;
        if (index >= self.rendered_rows.items.len) return null;
        const preview = self.rendered_rows.items[index].inline_image orelse return null;
        if (preview.size.rows > layout.header_rows + layout.history_rows - row) return null;
        return preview;
    }

    pub fn rowTextInFrame(self: *App, geom: FrameGeometry, row: usize) []const u8 {
        const window = geom.window;
        if (window.rows == 0 or row >= window.rows) return "";

        if (self.overlay.isActive()) {
            if (self.rendered_overlay) |ro| {
                if (row < ro.rows.len) return ro.rows[row];
            }
            return "";
        }

        const layout = geom.layout;
        if (self.active_thread) |*thread| {
            if (row < layout.header_rows) {
                return if (row < thread.header_row_count) thread.header_rows[row] else "";
            }
            if (row >= layout.prompt_start_row) {
                return self.threadBottomRow(thread, window.cols, layout.prompt_rows, row - layout.prompt_start_row);
            }
            if (row < layout.first_message_row) return "";
            const visual_offset = row - layout.first_message_row;
            return self.visibleRenderedRowAt(geom.first_visible_row, visual_offset);
        }

        if (layout.bottom_separator_row) |bottom_row| {
            if (row == bottom_row) return self.bottomSeparatorLine(window.cols);
        }
        if (row >= layout.prompt_start_row) return self.promptRowLineInFrame(geom, row - layout.prompt_start_row);
        if (layout.separator_row) |separator_row| {
            if (row == separator_row) return self.separatorLineWithScroll(window.cols, geom.rows_below_viewport);
        }
        if (layout.answer_rows > 0) {
            const start = layout.separator_row.? - layout.answer_rows;
            if (row >= start) {
                if (layout.answer_rows == 1 and self.answer_view.?.rows.items.len > 1) {
                    const hint = if (self.answer_panel.focused) "Esc Chat · Ctrl+T Work" else "Ctrl+T Work · Needs you";
                    return hint[0..codeshape.nextColumnEnd(hint, window.cols)];
                }
                return self.answer_view.?.rows.items[row - start];
            }
        }
        if (layout.work_row) |work_row| {
            if (row == work_row) return self.work_row_text orelse "";
        }
        if (layout.slash_rows > 0) {
            const end = layout.work_row orelse layout.separator_row.?;
            const start = end - layout.slash_rows;
            if (row >= start) return self.slashMenuRow(window.cols, layout.slash_rows, row - start);
        }
        if (row < layout.header_rows) return if (layout.header_rows == 1) self.headerLabel(window.cols) else header[row];
        if (row < layout.first_message_row) return "";

        const visual_offset = row - layout.first_message_row;
        return self.visibleRenderedRowAt(geom.first_visible_row, visual_offset);
    }

    fn slashMenuRow(self: *App, width: usize, rows: usize, row: usize) []const u8 {
        const menu = &self.slash_commands;
        const cols = @min(width, max_line - 32);
        const overflow = menu.len > rows;
        const visible = rows - @intFromBool(overflow and rows > 1);
        var line = FixedLine{ .buf = &self.scratch };
        if (row == visible) {
            var buf: [32]u8 = undefined;
            const count = std.fmt.bufPrint(&buf, "  ({d}/{d})", .{ menu.selected + 1, menu.len }) catch unreachable;
            self.appendPlaceholder(&line, count, cols);
        } else {
            const index = menu.firstVisible(visible) + row;
            const item = menu.matches[index];
            const selected = index == menu.selected;
            if (self.color and selected) line.append("\x1b[7m");
            if (cols > 2) line.append(if (selected) "→ " else "  ");
            if (cols > 0) line.append("/");
            const used_prefix: usize = if (cols > 2) 3 else 1;
            const name = item.name[0..codeshape.nextColumnEnd(item.name, cols -| used_prefix)];
            line.append(name);
            const name_cols = used_prefix + displayWidth(name);
            if (cols > 40 and name_cols + 2 < cols) {
                const desc_col = @max(name_cols + 2, 16);
                if (desc_col < cols) {
                    if (self.color and !selected) line.append(placeholder_fg);
                    line.appendRepeat(" ", desc_col - name_cols);
                    const desc = item.description[0..codeshape.nextColumnEnd(item.description, cols -| desc_col)];
                    line.append(desc);
                }
            }
            if (self.color) line.append(ansi_reset);
        }
        return line.written();
    }

    pub fn separatorLine(self: *App, width: usize) []const u8 {
        return self.separatorLineWithScroll(width, 0);
    }

    pub fn bottomSeparatorLine(self: *App, width: usize) []const u8 {
        const cols = @min(width, max_line);
        var right_buf: [128]u8 = undefined;
        const right = self.selectModelBadge(&right_buf, cols);

        var line = FixedLine{ .buf = &self.separator };
        const border_style: ?[]const u8 = if (!self.color)
            null
        else if (self.disconnected and !self.exit_armed)
            failed_border_style
        else if (self.activity == .working or self.deepen.running or self.pendingAnnotationCount() > 0)
            working_border_style
        else if (self.exit_armed or self.reconnecting)
            exit_armed_border_style
        else
            null;
        if (border_style) |style| line.append(style);
        if (self.selectBottomDeepenLabel(cols, right)) |label| {
            const left_total = 3 + displayWidth(label);
            line.append(separator_char);
            line.append(" ");
            if (self.color) line.append(working_label_style);
            line.append(label);
            if (self.color) line.append(if (border_style) |style| style else ansi_reset);
            line.append(" ");
            appendRightBadge(&line, cols - left_total, right, self.color and border_style == null);
        } else {
            appendRightBadge(&line, cols, right, self.color and border_style == null);
        }
        if (border_style != null) line.append(ansi_reset);
        return line.written();
    }

    fn selectBottomDeepenLabel(self: *const App, cols: usize, right: ?RightBadge) ?[]const u8 {
        if (self.activity != .idle or self.deepen.running or self.hasDeepenUndo() or self.exit_armed or self.reconnecting or self.disconnected or self.pendingAnnotationCount() > 0) return null;
        if (!self.canDeepenDraft()) return null;
        const right_used = if (right) |badge| badge.cols + right_badge_chrome_cols else 0;
        const min_gap: usize = 6;
        for ([_][]const u8{ "✦ Deepen · Ctrl+D", "✦ Deepen" }) |label| {
            const needed = 3 + displayWidth(label) + min_gap + right_used;
            if (cols >= needed and cols >= 26) return label;
        }
        return null;
    }

    fn separatorLineFor(self: *App, window: Window) []const u8 {
        return self.separatorLineWithScroll(
            window.cols,
            self.rowsBelowViewport(window),
        );
    }

    fn separatorLineWithScroll(self: *App, width: usize, below: usize) []const u8 {
        const cols = @min(width, max_line);
        if (self.disconnected and !self.exit_armed) {
            return self.disconnectedSeparatorLine(cols);
        }
        if (self.reconnecting and !self.exit_armed) {
            return self.reconnectingSeparatorLine(cols);
        }
        if (self.deepen.running) {
            return self.deepenRunningSeparatorLine(cols);
        }
        return switch (self.activity) {
            .idle => blk: {
                if (self.exit_armed) {
                    break :blk self.exitArmedSeparatorLine(cols);
                }
                const pending_notes = self.pendingAnnotationCount();
                if (pending_notes > 0) {
                    break :blk self.notesSeparatorLine(cols, pending_notes);
                }
                if (below > 0) {
                    if (self.hasCompletedPinnedTurn()) {
                        break :blk self.doneScrollSeparatorLine(cols, below);
                    }
                    break :blk self.scrollSeparatorLine(cols, below);
                }
                if (self.hasDeepenUndo()) {
                    break :blk self.deepenUndoSeparatorLine(cols);
                }
                break :blk self.plainSeparatorLine(cols, null);
            },
            .working => |state| self.workingSeparatorLine(cols, if (self.assistant_mode) "●" else spinner_frames[state.frame], state.phase, state.elapsed_ms, below),
        };
    }

    fn selectDeepenRunningLabel(self: *const App, buf: []u8, cols: usize) ?[]const u8 {
        const spinner = spinner_frames[self.deepen.frame];
        var elapsed_buf: [24]u8 = undefined;
        const elapsed = formatLiveElapsed(&elapsed_buf, self.deepen.elapsed_ms);

        if (self.deepen.activity) |act| {
            if (act.len > 0) {
                if (std.fmt.bufPrint(buf, "{s} Deepening · {s} ({s}) · Esc cancels", .{ spinner, act, elapsed })) |full| {
                    if (fitsLabeledSeparator(cols, full)) return full;
                } else |_| {}
                if (std.fmt.bufPrint(buf, "{s} Deepening · {s} ({s})", .{ spinner, act, elapsed })) |mid| {
                    if (fitsLabeledSeparator(cols, mid)) return mid;
                } else |_| {}
            }
        }
        if (std.fmt.bufPrint(buf, "{s} Deepening ({s}) · Esc cancels", .{ spinner, elapsed })) |with_esc| {
            if (fitsLabeledSeparator(cols, with_esc)) return with_esc;
        } else |_| {}
        if (std.fmt.bufPrint(buf, "{s} Deepening ({s}) · Esc", .{ spinner, elapsed })) |short_esc| {
            if (fitsLabeledSeparator(cols, short_esc)) return short_esc;
        } else |_| {}
        if (std.fmt.bufPrint(buf, "{s} Deepening", .{spinner})) |minimal| {
            if (fitsLabeledSeparator(cols, minimal)) return minimal;
        } else |_| {}
        return null;
    }

    fn deepenRunningSeparatorLine(self: *App, cols: usize) []const u8 {
        var buf: [192]u8 = undefined;
        if (self.selectDeepenRunningLabel(&buf, cols)) |label| {
            return self.renderLabeledSeparator(cols, label, self.color);
        }
        return self.compactWorkingSeparatorLine(cols, spinner_frames[self.deepen.frame], "Deepening");
    }

    fn selectDeepenUndoLabel(cols: usize) ?[]const u8 {
        for ([_][]const u8{ "✦ Deepened · Ctrl+Z undo", "✦ Ctrl+Z undo", "Ctrl+Z undo" }) |label| {
            if (fitsLabeledSeparator(cols, label)) return label;
        }
        return null;
    }

    fn deepenUndoSeparatorLine(self: *App, cols: usize) []const u8 {
        if (selectDeepenUndoLabel(cols)) |label| {
            return self.renderStyledLabeledSeparator(cols, label, self.color, done_border_style, done_label_style);
        }
        return self.plainSeparatorLine(cols, null);
    }

    fn deepenSeparatorClickTarget(self: *const App, width: usize, below: usize, chat_col: usize) ?DeepenClick {
        const cols = @min(width, max_line);
        if (self.deepen.running) {
            var buf: [192]u8 = undefined;
            const label = self.selectDeepenRunningLabel(&buf, cols) orelse return null;
            if (chat_col >= 1 and chat_col < 3 + displayWidth(label)) return .cancel;
            return null;
        }
        if (self.activity != .idle or self.exit_armed or self.pendingAnnotationCount() > 0 or below > 0) return null;
        if (self.hasDeepenUndo()) {
            const label = selectDeepenUndoLabel(cols) orelse return null;
            if (chat_col >= 1 and chat_col < 3 + displayWidth(label)) return .undo;
            return null;
        }
        return null;
    }

    fn deepenBottomSeparatorClickTarget(self: *const App, width: usize, chat_col: usize) ?DeepenClick {
        const cols = @min(width, max_line);
        var right_buf: [128]u8 = undefined;
        const right = self.selectModelBadge(&right_buf, cols);
        const label = self.selectBottomDeepenLabel(cols, right) orelse return null;
        if (chat_col >= 1 and chat_col < 3 + displayWidth(label)) return .start;
        return null;
    }

    fn fitsLabeledSeparator(cols: usize, label: []const u8) bool {
        return cols >= 1 + 1 + displayWidth(label) + 1;
    }

    fn hasCompletedPinnedTurn(self: *const App) bool {
        if (self.scroll != .auto) return false;
        var idx = self.entries.items.len;
        var saw_response = false;
        while (idx > 0) {
            idx -= 1;
            if (self.entries.items[idx].kind == .user_prose) {
                return saw_response;
            }
            saw_response = true;
        }
        return false;
    }

    fn doneScrollSeparatorLine(self: *App, cols: usize, below: usize) []const u8 {
        var label_buf: [80]u8 = undefined;
        const full_label = std.fmt.bufPrint(&label_buf, "● Done · ↓ {d} more · click or End", .{below}) catch "● Done · ↓ more";
        if (fitsLabeledSeparator(cols, full_label)) {
            return self.renderStyledLabeledSeparator(cols, full_label, self.color, done_border_style, done_label_style);
        }

        const short_label = std.fmt.bufPrint(&label_buf, "● Done · ↓ {d} more · End", .{below}) catch "● Done · ↓ more";
        if (fitsLabeledSeparator(cols, short_label)) {
            return self.renderStyledLabeledSeparator(cols, short_label, self.color, done_border_style, done_label_style);
        }

        const compact_label = std.fmt.bufPrint(&label_buf, "● Done · ↓ {d} more", .{below}) catch "● Done";
        if (fitsLabeledSeparator(cols, compact_label)) {
            return self.renderStyledLabeledSeparator(cols, compact_label, self.color, done_border_style, done_label_style);
        }

        const minimal_label = std.fmt.bufPrint(&label_buf, "● Done · ↓ {d}", .{below}) catch "● Done";
        if (fitsLabeledSeparator(cols, minimal_label)) {
            return self.renderStyledLabeledSeparator(cols, minimal_label, self.color, done_border_style, done_label_style);
        }

        return self.scrollSeparatorLine(cols, below);
    }

    fn scrollSeparatorLine(self: *App, cols: usize, below: usize) []const u8 {
        var label_buf: [64]u8 = undefined;
        const full_label = std.fmt.bufPrint(&label_buf, "↓ {d} more · click or End", .{below}) catch "↓ more · End";
        if (fitsLabeledSeparator(cols, full_label)) {
            return self.labeledSeparatorLine(cols, full_label);
        }

        const short_label = std.fmt.bufPrint(&label_buf, "↓ {d} more · End", .{below}) catch "↓ more";
        if (fitsLabeledSeparator(cols, short_label)) {
            return self.labeledSeparatorLine(cols, short_label);
        }

        const compact_label = std.fmt.bufPrint(&label_buf, "↓ {d} more", .{below}) catch "↓ more";
        return self.labeledSeparatorLine(cols, compact_label);
    }

    fn labeledSeparatorLine(self: *App, cols: usize, label: []const u8) []const u8 {
        if (!fitsLabeledSeparator(cols, label)) {
            return self.plainSeparatorLine(cols, null);
        }
        return self.renderLabeledSeparator(cols, label, self.color);
    }

    fn selectModelBadge(self: *const App, buf: []u8, available_cols: usize) ?RightBadge {
        const model = self.model_label orelse return null;
        if (model.len == 0) return null;

        if (self.effort_label) |effort| {
            if (effort.len > 0) {
                if (std.fmt.bufPrint(buf, "{s} · {s}", .{ model, effort })) |full| {
                    const full_cols = displayWidth(full);
                    if (full_cols + right_badge_min_overhead <= available_cols) return .{ .text = full, .cols = full_cols };
                } else |_| {}
            }
        }

        const model_cols = displayWidth(model);
        if (model_cols + right_badge_min_overhead <= available_cols) return .{ .text = model, .cols = model_cols };
        return null;
    }

    fn selectCwdBadge(self: *const App, available_cols: usize) ?RightBadge {
        var text = self.cwd_label orelse return null;
        const max_cols = available_cols -| right_badge_min_overhead;
        if (max_cols == 0 or text.len == 0) return null;

        var cols = displayWidth(text);
        if (cols <= max_cols and text.len <= cwd_badge_max_bytes) return .{ .text = text, .cols = cols };

        while (text.len > 0 and (cols + 1 > max_cols or text.len + "…".len > cwd_badge_max_bytes)) {
            const grapheme = codeshape.nextGrapheme(text, 0);
            cols -|= displayWidth(text[0..grapheme.len]);
            text = text[grapheme.len..];
        }
        cols = displayWidth(text);
        if (cols == 0 or cols + 1 > max_cols) return null;
        return .{ .text = text, .cols = cols + 1, .ellipsis = true };
    }

    fn appendRightBadge(line: *FixedLine, cols: usize, right: ?RightBadge, muted: bool) void {
        const badge = right orelse {
            line.appendRepeat(separator_char, cols);
            return;
        };
        line.appendRepeat(separator_char, cols - (badge.cols + right_badge_chrome_cols));
        line.append(" ");
        if (muted) line.append(placeholder_fg);
        if (badge.ellipsis) line.append("…");
        line.append(badge.text);
        if (muted) line.append(default_fg);
        line.append(" ");
        line.append(separator_char);
    }

    fn reconnectingSeparatorLine(self: *App, cols: usize) []const u8 {
        const candidates = [_][]const u8{
            "◌ Reconnecting to daemon…",
            "◌ Reconnecting…",
            "Reconnecting…",
        };
        for (candidates) |label| {
            if (fitsLabeledSeparator(cols, label)) {
                return self.renderStyledLabeledSeparator(cols, label, self.color, exit_armed_border_style, exit_armed_label_style);
            }
        }
        return self.plainSeparatorLine(cols, if (self.color) exit_armed_border_style else null);
    }

    fn disconnectedSeparatorLine(self: *App, cols: usize) []const u8 {
        const candidates = [_][]const u8{
            "✕ Disconnected from daemon · /retry to reconnect",
            "✕ Disconnected · /retry",
            "✕ Disconnected",
        };
        for (candidates) |label| {
            if (fitsLabeledSeparator(cols, label)) {
                return self.renderStyledLabeledSeparator(cols, label, self.color, failed_border_style, failed_label_style);
            }
        }
        return self.plainSeparatorLine(cols, if (self.color) failed_border_style else null);
    }

    fn exitArmedSeparatorLine(self: *App, cols: usize) []const u8 {
        const candidates = if (self.attached_daemon_mode) [_][]const u8{
            "Press Ctrl+C again to detach",
            "Ctrl+C again to detach",
            "Ctrl+C to detach",
        } else [_][]const u8{
            "Press Ctrl+C again to exit",
            "Ctrl+C again to exit",
            "Ctrl+C to exit",
        };
        for (candidates) |label| {
            if (fitsLabeledSeparator(cols, label)) {
                return self.renderStyledLabeledSeparator(cols, label, self.color, exit_armed_border_style, exit_armed_label_style);
            }
        }
        return self.plainSeparatorLine(cols, if (self.color) exit_armed_border_style else null);
    }

    fn renderLabeledSeparator(self: *App, cols: usize, label: []const u8, use_color: bool) []const u8 {
        return self.renderStyledLabeledSeparator(cols, label, use_color, working_border_style, working_label_style);
    }

    fn renderStyledLabeledSeparator(
        self: *App,
        cols: usize,
        label: []const u8,
        use_color: bool,
        border_style: []const u8,
        label_style: []const u8,
    ) []const u8 {
        const left_total = 1 + 1 + displayWidth(label) + 1;
        const remaining = cols - left_total;

        var line = FixedLine{ .buf = &self.separator };
        if (use_color) line.append(border_style);
        line.append(separator_char);
        line.append(" ");
        if (use_color) line.append(label_style);
        line.append(label);
        if (use_color) line.append(border_style);
        line.append(" ");
        appendRightBadge(&line, remaining, self.selectCwdBadge(remaining), false);
        if (use_color) line.append(ansi_reset);
        return line.written();
    }

    fn notesSeparatorLine(self: *App, cols: usize, note_count: usize) []const u8 {
        var label_buf: [40]u8 = undefined;
        const suffix = if (note_count == 1) "note" else "notes";
        const label = std.fmt.bufPrint(&label_buf, "{d} {s} · Enter sends", .{ note_count, suffix }) catch "notes";
        return self.labeledSeparatorLine(cols, label);
    }

    fn plainSeparatorLine(self: *App, cols: usize, border_style: ?[]const u8) []const u8 {
        var line = FixedLine{ .buf = &self.separator };
        if (border_style) |style| line.append(style);
        appendRightBadge(&line, cols, self.selectCwdBadge(cols), self.color and border_style == null);
        if (border_style != null) line.append(ansi_reset);
        return line.written();
    }

    fn formatLiveElapsed(buf: []u8, elapsed_ms: u64) []const u8 {
        const seconds = elapsed_ms / 1000;
        if (seconds < 60) {
            return std.fmt.bufPrint(buf, "{d}s", .{seconds}) catch "0s";
        }
        const minutes = seconds / 60;
        const rem_sec = seconds % 60;
        if (minutes < 60) {
            return std.fmt.bufPrint(buf, "{d}m {d:0>2}s", .{ minutes, rem_sec }) catch "0s";
        }
        const hours = minutes / 60;
        const rem_min = minutes % 60;
        return std.fmt.bufPrint(buf, "{d}h {d:0>2}m", .{ hours, rem_min }) catch "0s";
    }

    fn workingSeparatorLine(self: *App, cols: usize, spinner: []const u8, phase: BusyPhase, elapsed_ms: u64, below: usize) []const u8 {
        const status_word = if (phase == .thinking) thinking_label else working_label;
        var elapsed_buf: [24]u8 = undefined;
        const elapsed = formatLiveElapsed(&elapsed_buf, elapsed_ms);
        var status_buf: [48]u8 = undefined;
        const status_with_elapsed = if (self.assistant_mode) status_word else std.fmt.bufPrint(&status_buf, "{s} ({s})", .{ status_word, elapsed }) catch status_word;

        var held_buf: [40]u8 = undefined;
        const held = if (self.pending_inputs.held > 0)
            std.fmt.bufPrint(&held_buf, " · {d} held", .{self.pending_inputs.held}) catch unreachable
        else
            "";
        var parked_buf: [40]u8 = undefined;
        const parked = if (self.pending_inputs.parked > 0)
            std.fmt.bufPrint(&parked_buf, " · {d} parked", .{self.pending_inputs.parked}) catch unreachable
        else
            "";
        var handoff_buf: [48]u8 = undefined;
        const handoffs = if (self.pending_inputs.handoffs > 0)
            std.fmt.bufPrint(&handoff_buf, " · {d} handoff{s} held", .{
                self.pending_inputs.handoffs,
                if (self.pending_inputs.handoffs == 1) "" else "s",
            }) catch unreachable
        else
            "";
        var label_buf: [224]u8 = undefined;

        if (below > 0) {
            const full_label = std.fmt.bufPrint(&label_buf, "{s} {s}{s}{s}{s} · ↓ {d} more", .{
                spinner, status_with_elapsed, held, parked, handoffs, below,
            }) catch unreachable;
            if (fitsLabeledSeparator(cols, full_label)) {
                return self.renderLabeledSeparator(cols, full_label, true);
            }

            for ([_][]const u8{ status_with_elapsed, status_word }) |status| {
                const label = std.fmt.bufPrint(&label_buf, "{s} {s} · ↓ {d} more", .{ spinner, status, below }) catch unreachable;
                if (fitsLabeledSeparator(cols, label)) {
                    return self.renderLabeledSeparator(cols, label, true);
                }
            }
        }

        if (held.len > 0 or parked.len > 0 or handoffs.len > 0) {
            for ([_][]const u8{ status_with_elapsed, status_word }) |status| {
                const label = std.fmt.bufPrint(&label_buf, "{s} {s}{s}{s}{s}", .{ spinner, status, held, parked, handoffs }) catch unreachable;
                if (fitsLabeledSeparator(cols, label)) {
                    return self.renderLabeledSeparator(cols, label, true);
                }
            }
            if (held.len > 0 and parked.len > 0 and handoffs.len > 0) {
                const held_and_parked = std.fmt.bufPrint(&label_buf, "{s} {s}{s}{s}", .{ spinner, status_word, held, parked }) catch unreachable;
                if (fitsLabeledSeparator(cols, held_and_parked)) {
                    return self.renderLabeledSeparator(cols, held_and_parked, true);
                }
            }
            for ([_][]const u8{ held, parked, handoffs }) |suffix| {
                if (suffix.len == 0) continue;
                const label = std.fmt.bufPrint(&label_buf, "{s} {s}{s}", .{ spinner, status_word, suffix }) catch unreachable;
                if (fitsLabeledSeparator(cols, label)) {
                    return self.renderLabeledSeparator(cols, label, true);
                }
            }
        }

        const elapsed_label = std.fmt.bufPrint(&label_buf, "{s} {s}", .{ spinner, status_with_elapsed }) catch status_with_elapsed;
        if (fitsLabeledSeparator(cols, elapsed_label)) {
            return self.renderLabeledSeparator(cols, elapsed_label, true);
        }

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
        return self.composer.visualLineCount(chatPromptAvailableCols(self.chatWindow(window).cols)) > 1;
    }

    fn chatPromptRowCap(self: *const App, rows: usize) ?usize {
        if (rows <= 3 or self.hasSelection() or self.composer.isEmpty()) return null;
        return @min(max_prompt_rows, @min(rows / 3, rows - 3));
    }

    fn showsAttachmentLine(self: *const App, window: Window) bool {
        return window.rows >= 4 and !self.hasSelection() and self.pendingImages().len != 0;
    }

    pub fn promptCursorPos(self: *App, window: Window) CursorPos {
        if (window.rows == 0) return .{ .row = 1, .col = 1 };
        const geom = self.frameGeometry(window);
        var cursor = self.promptCursorPosInFrame(geom);
        cursor.col += geom.dock.chatOffset();
        return cursor;
    }

    fn activePromptPrefix(self: *const App) []const u8 {
        return if (self.assistant_mode) assistant_prompt_prefix else prompt_prefix;
    }

    fn activePromptPrefixCols(self: *const App) usize {
        return if (self.hasSelection()) note_prompt_prefix.len else prompt_prefix_cols;
    }

    pub fn promptCursorPosInFrame(self: *App, geom: FrameGeometry) CursorPos {
        const window = geom.window;
        if (window.rows == 0) return .{ .row = 1, .col = 1 };
        if (self.overlay.isActive()) {
            if (self.rendered_overlay) |ro| {
                if (ro.cursor_row != null and ro.cursor_col != null) {
                    return .{ .row = ro.cursor_row.?, .col = ro.cursor_col.? };
                }
            }
            return .{ .row = window.rows, .col = 1 };
        }
        if (self.active_thread) |*thread| {
            if (thread.input_mode != .none and geom.layout.prompt_rows > 0) {
                const input_row = geom.layout.prompt_start_row + geom.layout.prompt_rows - 1;
                const col = self.threadInputCursorCol(thread, window.cols);
                return .{ .row = input_row + 1, .col = col };
            }
            return .{ .row = window.rows, .col = 1 };
        }
        const layout = geom.layout;
        if (self.hasSelection() or self.composer.isEmpty()) {
            return .{
                .row = layout.prompt_start_row + 1,
                .col = self.promptCursorCol(window.cols),
            };
        }

        const capped_width = @min(@max(window.cols, 1), max_line);
        const max_row = layout.prompt_start_row + layout.prompt_rows;
        if (capped_width <= prompt_prefix_cols) {
            return .{ .row = max_row, .col = capped_width };
        }
        const avail = capped_width - prompt_prefix_cols;
        const scroll_top, const cursor = if (geom.composer_layout) |fl|
            .{ fl.scroll_top, composer_mod.CursorLineCol{ .line = fl.cursor_line, .col = fl.cursor_col } }
        else
            .{ self.composer.syncScroll(avail, layout.prompt_rows), self.composer.cursorPosition(avail) };
        const rel_row = cursor.line -| scroll_top;
        return .{
            .row = @min(layout.prompt_start_row + rel_row + 1, max_row),
            .col = @min(prompt_prefix_cols + cursor.col + 1, capped_width),
        };
    }

    pub fn promptCursorCol(self: *const App, width: usize) usize {
        const prefix_cols = self.activePromptPrefixCols();
        const capped_width = @min(@max(width, 1), max_line);
        if (capped_width <= prefix_cols) return capped_width;

        const available_cols = capped_width - prefix_cols;
        if (self.hasSelection() or self.composer.isEmpty()) {
            const tail = self.composer.visibleTail(available_cols);
            return @min(prefix_cols + tail.cols + 1, capped_width);
        }
        const cur = self.composer.cursorPosition(available_cols);
        return @min(prefix_cols + cur.col + 1, capped_width);
    }

    fn promptRowLineInFrame(self: *App, geom: FrameGeometry, offset: usize) []const u8 {
        const window = geom.window;
        if (self.showsAttachmentLine(window) and offset + 1 == geom.layout.prompt_rows) {
            return self.attachmentLine(window.cols);
        }
        if (self.hasSelection() or self.composer.isEmpty()) {
            return self.pendingLine(window.cols);
        }
        const capped_width = @min(window.cols, max_line);
        if (capped_width <= prompt_prefix_cols) {
            const prefix = if (offset == 0) self.activePromptPrefix() else prompt_cont_prefix;
            return prefix[0..codeshape.nextColumnEnd(prefix, capped_width)];
        }

        const avail = capped_width - prompt_prefix_cols;
        const scroll_top = if (geom.composer_layout) |fl| fl.scroll_top else self.composer.syncScroll(avail, geom.layout.prompt_rows);
        const visual_index = scroll_top + offset;
        const visual_line = if (geom.composer_layout) |fl|
            (if (offset < fl.visible_count) fl.visible_lines[offset] else null)
        else
            self.composer.visualLineAt(avail, visual_index);

        var line = FixedLine{ .buf = &self.scratch };
        line.append(if (visual_index == 0) self.activePromptPrefix() else prompt_cont_prefix);
        if (visual_line) |vis| {
            line.len += self.composer.writeDisplayRange(vis.start, vis.end, line.buf[line.len..]);
        }
        self.scratch_len = line.len;
        return line.written();
    }

    fn attachmentLine(self: *App, width: usize) []const u8 {
        var line = FixedLine{ .buf = &self.scratch };
        for (self.pendingImages(), 1..) |attachment, index| {
            var buffer: [80]u8 = undefined;
            const label = image.badge(&buffer, attachment, index);
            if (index != 1) line.append(" ");
            line.append(label);
        }
        const text = line.written();
        return text[0..codeshape.nextColumnEnd(text, width)];
    }

    pub fn pendingLine(self: *App, width: usize) []const u8 {
        const prefix = if (self.hasSelection()) note_prompt_prefix else self.activePromptPrefix();
        const prefix_cols = self.activePromptPrefixCols();
        const capped_width = @min(width, max_line);
        if (capped_width <= prefix_cols) return prefix[0..codeshape.nextColumnEnd(prefix, capped_width)];

        const available_cols = capped_width - prefix_cols;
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

    const max_slash_skill_description_bytes: usize = 160;

    const OwnedSlashSkill = struct {
        command_name: []u8,
        description: []u8,

        fn deinit(self: OwnedSlashSkill, allocator: std.mem.Allocator) void {
            allocator.free(self.command_name);
            allocator.free(self.description);
        }
    };

    pub const SlashSkillSnapshot = struct {
        owned: []OwnedSlashSkill = &.{},
        entries: []slash_menu.SkillEntry = &.{},

        pub fn fromCatalog(allocator: std.mem.Allocator, catalog: skills_mod.Catalog) error{OutOfMemory}!SlashSkillSnapshot {
            var invocable_count: usize = 0;
            for (catalog.items) |skill| {
                if (skill.user_invocable) invocable_count += 1;
            }
            if (invocable_count == 0) return .{};

            const owned = try allocator.alloc(OwnedSlashSkill, invocable_count);
            var built: usize = 0;
            errdefer {
                for (owned[0..built]) |skill| skill.deinit(allocator);
                allocator.free(owned);
            }

            const entries = try allocator.alloc(slash_menu.SkillEntry, invocable_count);
            errdefer allocator.free(entries);

            for (catalog.items) |skill| {
                if (!skill.user_invocable) continue;
                const command_name = try std.fmt.allocPrint(allocator, "skill:{s}", .{skill.name});
                errdefer allocator.free(command_name);
                const clipped_desc = instructions_mod.truncateUtf8(skill.description, max_slash_skill_description_bytes);
                const description = try allocator.dupe(u8, clipped_desc);
                owned[built] = .{
                    .command_name = command_name,
                    .description = description,
                };
                entries[built] = .{
                    .command_name = command_name,
                    .skill_name = command_name["skill:".len..],
                    .description = description,
                };
                built += 1;
            }

            return .{
                .owned = owned,
                .entries = entries,
            };
        }

        pub fn deinit(self: SlashSkillSnapshot, allocator: std.mem.Allocator) void {
            for (self.owned) |skill| skill.deinit(allocator);
            if (self.owned.len > 0) allocator.free(self.owned);
            if (self.entries.len > 0) allocator.free(self.entries);
        }
    };

    fn clearSlashSkills(self: *App) void {
        self.slash_commands.len = 0;
        self.slash_skills.deinit(self.allocator);
        self.slash_skills = .{};
    }

    pub fn applySlashSkillSnapshot(self: *App, snapshot: SlashSkillSnapshot) bool {
        const was_open = self.hasCurrentSlashMenu();
        self.clearSlashSkills();
        self.slash_skills = snapshot;

        const dismissed = self.slash_menu_dismissed_revision != null and
            self.slash_menu_dismissed_revision.? == self.composer.revision;
        const active_slash_query = self.slash_commands.draft_revision == self.composer.revision and
            !dismissed and
            slash_menu.isSlashQuery(self.pendingText(), self.composer.cursor);
        if (active_slash_query) {
            self.refreshSlashMenu();
        }
        const is_open = self.hasCurrentSlashMenu();
        if (was_open or is_open) {
            self.meta_revision += 1;
            return true;
        }
        return false;
    }

    pub fn setSlashSkillsFromCatalog(self: *App, catalog: skills_mod.Catalog) error{OutOfMemory}!bool {
        const snapshot = try SlashSkillSnapshot.fromCatalog(self.allocator, catalog);
        return self.applySlashSkillSnapshot(snapshot);
    }

    pub fn isSlashQueryActive(self: *const App) bool {
        return !self.composer.paste_active and !self.hasOverlay() and !self.hasSelection() and
            slash_menu.isSlashQuery(self.pendingText(), self.composer.cursor);
    }

    fn refreshSlashMenu(self: *App) void {
        if (self.composer.paste_active or self.hasOverlay() or self.hasSelection()) return;
        self.slash_commands.refresh(
            self.pendingText(),
            self.composer.cursor,
            self.composer.revision,
            self.assistant_mode,
            self.slash_skills.entries,
        );
    }

    fn hasCurrentSlashMenu(self: *const App) bool {
        return self.slash_commands.len != 0 and self.slash_commands.draft_revision == self.composer.revision and
            !self.composer.paste_active and !self.hasOverlay() and !self.hasSelection();
    }

    pub fn dismissSlashMenu(self: *App) bool {
        const was_active = self.hasCurrentSlashMenu();
        self.slash_commands.len = 0;
        self.slash_menu_dismissed_revision = self.composer.revision;
        if (was_active) self.meta_revision += 1;
        return was_active;
    }

    pub fn hasVisibleSlashMenu(self: *const App, window: Window) bool {
        return self.hasCurrentSlashMenu() and self.layoutFor(window).slash_rows != 0;
    }

    pub fn moveSlashSelection(self: *App, window: Window, up: bool) bool {
        if (!self.hasVisibleSlashMenu(window)) return false;
        self.slash_commands.move(up);
        self.meta_revision += 1;
        return true;
    }

    pub fn completeSlashCommand(self: *App, window: Window) bool {
        if (!self.hasVisibleSlashMenu(window)) return false;
        const menu = &self.slash_commands;
        const name = menu.matches[menu.selected].name;
        var buf: [max_line]u8 = undefined;
        const replacement = std.fmt.bufPrint(&buf, "/{s} ", .{name}) catch return false;
        const end = menu.token_end + @as(usize, @intFromBool(menu.token_end < self.pendingText().len));
        if (!self.composer.replaceRange(menu.token_start, end, replacement)) return false;
        self.prompt_history.onEdit();
        _ = self.dismissSlashMenu();
        return true;
    }

    pub fn addPendingByte(self: *App, byte: u8) void {
        if (self.hasSelection() and byte == '\n') return;
        if (!self.hasSelection()) self.prompt_history.onEdit();
        const revision = self.composer.revision;
        self.composer.addByte(self.allocator, byte);
        if (self.composer.revision != revision) self.refreshSlashMenu();
    }

    pub fn moveCursorLeft(self: *App) bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        const was_open = self.hasCurrentSlashMenu();
        if (!self.composer.moveLeft()) return false;
        if (was_open) self.refreshSlashMenu();
        return true;
    }

    pub fn moveCursorRight(self: *App) bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        const was_open = self.hasCurrentSlashMenu();
        if (!self.composer.moveRight()) return false;
        if (was_open) self.refreshSlashMenu();
        return true;
    }

    pub fn moveCursorLineStart(self: *App) bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        const was_open = self.hasCurrentSlashMenu();
        if (!self.composer.moveLineStart()) return false;
        if (was_open) self.refreshSlashMenu();
        return true;
    }

    pub fn moveCursorLineEnd(self: *App) bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        const was_open = self.hasCurrentSlashMenu();
        if (!self.composer.moveLineEnd()) return false;
        if (was_open) self.refreshSlashMenu();
        return true;
    }

    pub fn moveCursorVertical(self: *App, window: Window, delta: isize) bool {
        if (self.hasSelection()) return false;
        return self.composer.moveVertical(chatPromptAvailableCols(self.chatWindow(window).cols), delta);
    }

    pub fn recordPromptHistory(self: *App, text: []const u8) error{OutOfMemory}!bool {
        return self.prompt_history.record(self.allocator, text);
    }

    pub fn cursorUp(self: *App, window: Window) error{OutOfMemory}!bool {
        if (self.hasSelection()) return false;
        if (!self.prompt_history.browsing and self.moveCursorVertical(window, -1)) return true;
        const draft = try self.expandPendingText(self.allocator);
        defer self.allocator.free(draft);
        const entry = (try self.prompt_history.prev(self.allocator, draft)) orelse return false;
        self.composer.setText(self.allocator, entry);
        return true;
    }

    pub fn cursorDown(self: *App, window: Window) bool {
        if (self.hasSelection()) return false;
        if (!self.prompt_history.browsing and self.moveCursorVertical(window, 1)) return true;
        const entry = self.prompt_history.next() orelse return false;
        self.composer.setText(self.allocator, entry);
        return true;
    }

    pub fn deleteForward(self: *App) bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        if (!self.composer.deleteForward(self.allocator)) return false;
        self.refreshSlashMenu();
        return true;
    }

    pub fn deleteWordBackward(self: *App) bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        if (!self.composer.deleteWordBackward(self.allocator)) return false;
        self.refreshSlashMenu();
        return true;
    }

    pub fn killToLineStart(self: *App) bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        if (!self.composer.killToLineStart(self.allocator)) return false;
        self.refreshSlashMenu();
        return true;
    }

    pub fn replaceTrailingBackslashWithNewline(self: *App) bool {
        if (self.hasSelection()) return false;
        self.prompt_history.onEdit();
        return self.composer.replaceTrailingBackslashWithNewline();
    }

    pub fn beginPaste(self: *App) bool {
        const dismissed = self.dismissSlashMenu();
        self.composer.beginPaste();
        return dismissed;
    }

    pub fn finishPaste(self: *App) error{OutOfMemory}!bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        return self.composer.finishPaste(self.allocator);
    }

    pub fn pendingImages(self: *const App) []const image.Attachment {
        return self.pending_images.items;
    }

    pub fn attachImage(self: *App, attachment: image.Attachment) error{ OutOfMemory, ImageTooLarge }!void {
        var total = attachment.bytes.len;
        for (self.pendingImages()) |existing| total += existing.bytes.len;
        if (total > image.max_bytes or self.pending_images.items.len >= image.max_attachments) return error.ImageTooLarge;
        try self.pending_images.append(self.allocator, attachment);
        _ = self.dismissSlashMenu();
        self.composer.revision += 1;
    }

    fn clearImages(self: *App) void {
        if (self.pending_images.items.len == 0) return;
        for (self.pendingImages()) |attachment| self.allocator.free(attachment.bytes);
        self.pending_images.clearRetainingCapacity();
        self.composer.revision += 1;
    }

    pub fn addPastedText(self: *App, text: []const u8) error{OutOfMemory}!bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        return self.composer.addPastedText(self.allocator, text);
    }

    pub fn expandPendingText(self: *const App, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return self.composer.expandText(allocator);
    }

    pub fn addPendingSlice(self: *App, text: []const u8) bool {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        return self.composer.addSlice(self.allocator, text);
    }

    pub fn backspace(self: *App) void {
        if (!self.hasSelection() and self.composer.isEmpty()) {
            if (self.pending_images.pop()) |removed| {
                self.allocator.free(removed.bytes);
                self.composer.revision += 1;
                return;
            }
        }
        if (!self.hasSelection()) self.prompt_history.onEdit();
        const revision = self.composer.revision;
        self.composer.backspace(self.allocator);
        if (self.composer.revision != revision) self.refreshSlashMenu();
    }

    pub fn clearPending(self: *App) void {
        if (!self.hasSelection()) self.prompt_history.resetNavigation(self.allocator);
        self.composer.clear(self.allocator);
        self.clearImages();
        self.clearDeepenUndo();
    }

    pub fn replacePendingText(self: *App, text: []const u8) void {
        if (!self.hasSelection()) self.prompt_history.onEdit();
        self.composer.setText(self.allocator, text);
    }

    pub fn setComposerDraftAndCursor(self: *App, text: []const u8, cursor: usize) void {
        self.composer.setTextAndCursor(self.allocator, text, cursor);
        self.refreshSlashMenu();
    }

    pub fn clearTranscript(self: *App) void {
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        for (self.annotations.items) |*annotation| {
            annotation.deinit(self.allocator);
        }
        self.annotations.clearRetainingCapacity();
        self.next_annotation_id = 1;
        self.resetSelection();
        self.last_tool_tick_sec = null;
        self.clearRenderedRows();
        self.rendered_entry_count = 0;
        self.auto_anchor_entry = null;
        self.auto_anchor_row = null;
        self.auto_anchor_end = null;
        self.scroll.pinAuto();
        self.stream_cache.reset(self.allocator);
        self.pending_viewport_anchor = null;
        self.needs_full_layout = true;
        self.version += 1;
    }

    const tool_fold_threshold: usize = 3;

    const FoldableToolRun = struct {
        last_idx: usize,
        count: usize,
        total_ms: u64,
    };

    fn isFoldableCompletedTool(self: *const App, entry: *const Entry) bool {
        if (entry.kind != .tool_card) return false;
        if (!self.entryVisible(entry)) return false;
        const card = entry.tool_card orelse return false;
        return card.state == .success;
    }

    fn findFoldableToolRun(self: *const App, entries: []const Entry, start_idx: usize) ?FoldableToolRun {
        if (start_idx >= entries.len) return null;
        if (!self.isFoldableCompletedTool(&entries[start_idx])) return null;

        var count: usize = 0;
        var total_ms: u64 = 0;
        var last_idx: usize = start_idx;
        var idx = start_idx;
        while (idx < entries.len) : (idx += 1) {
            const e = &entries[idx];
            if (!self.entryVisible(e)) continue;
            if (!self.isFoldableCompletedTool(e)) break;
            count += 1;
            last_idx = idx;
            if (e.tool_card) |card| {
                total_ms += card.elapsed_ms;
            }
        }
        if (count < tool_fold_threshold) return null;
        return .{
            .last_idx = last_idx,
            .count = count,
            .total_ms = total_ms,
        };
    }

    fn hasFoldableToolRun(self: *const App, entries: []const Entry) bool {
        var idx: usize = 0;
        while (idx < entries.len) : (idx += 1) {
            if (self.findFoldableToolRun(entries, idx)) |_| return true;
        }
        return false;
    }

    fn formatFoldedToolGroupRows(self: *const App, run: FoldableToolRun, width: usize) error{OutOfMemory}![][]u8 {
        var elapsed_buf: [32]u8 = undefined;
        const label = if (run.total_ms > 0) blk: {
            const elapsed = tool_card_mod.formatElapsed(&elapsed_buf, run.total_ms, false);
            break :blk try std.fmt.allocPrint(
                self.allocator,
                "▸ {d} completed steps · {s} · 0 errors (Ctrl+O)",
                .{ run.count, elapsed },
            );
        } else try std.fmt.allocPrint(
            self.allocator,
            "▸ {d} completed steps · 0 errors (Ctrl+O)",
            .{run.count},
        );
        defer self.allocator.free(label);

        const rows = try codeshape.formatLiteral(self.allocator, label, width);
        errdefer codeshape.freeRows(self.allocator, rows);
        if (self.color) {
            for (rows) |*row| {
                const styled = try std.fmt.allocPrint(self.allocator, "\x1b[2m{s}\x1b[0m", .{row.*});
                self.allocator.free(row.*);
                row.* = styled;
            }
        }
        return rows;
    }

    pub fn toggleToolsExpanded(self: *App) bool {
        const has_foldable = if (self.active_thread) |*thread|
            self.hasFoldableToolRun(thread.entries.items)
        else
            self.hasFoldableToolRun(self.entries.items);

        self.tool_display_mode = switch (self.tool_display_mode) {
            .compact => .expanded,
            .expanded => if (has_foldable) .folded else .compact,
            .folded => .compact,
        };

        var has_main_tool = false;
        for (self.entries.items) |*entry| {
            if (entry.kind == .tool_card and self.entryVisible(entry)) {
                has_main_tool = true;
                break;
            }
        }
        if (has_main_tool) {
            self.selection = null;
            self.needs_full_layout = true;
            self.version += 1;
        }
        if (self.active_thread) |*thread| {
            var has_thread_tool = false;
            for (thread.entries.items) |*entry| {
                if (entry.kind == .tool_card) {
                    has_thread_tool = true;
                    break;
                }
            }
            if (has_thread_tool) {
                thread.selection = null;
                thread.revision += 1;
                return true;
            }
            return false;
        }
        return has_main_tool;
    }

    pub fn toggleToolsExpandedInWindow(self: *App, window: Window) bool {
        const anchor = self.captureViewportAnchor(window);
        if (!self.toggleToolsExpanded()) return false;
        self.restoreViewportAnchor(window, anchor);
        return true;
    }

    pub fn upsertToolCard(self: *App, existing_index: ?usize, card: ToolCard) error{OutOfMemory}!usize {
        var owned_card = card;
        errdefer owned_card.deinit(self.allocator);

        const summary = try owned_card.plainSummary(self.allocator);
        errdefer self.allocator.free(summary);

        const entry: Entry = .{ .kind = .tool_card, .text = summary, .tool_card = owned_card };
        const visible = self.entryVisible(&entry);
        if (visible) {
            if (owned_card.state == .running) {
                self.tool_clock_ms = owned_card.started_at_ms;
                self.last_tool_tick_sec = 0;
            } else {
                self.last_tool_tick_sec = null;
            }
        }

        if (existing_index) |index| {
            if (index < self.entries.items.len) {
                const was_visible = self.entryVisible(&self.entries.items[index]);
                self.entries.items[index].deinit(self.allocator);
                self.entries.items[index] = entry;
                if (visible or was_visible) {
                    self.version += 1;
                    self.invalidateEntryLayout(index);
                }
                return index;
            }
        }

        try self.entries.append(self.allocator, entry);
        if (visible) {
            self.version += 1;
        } else if (!self.needs_full_layout and self.rendered_entry_count + 1 == self.entries.items.len) {
            self.rendered_entry_count = self.entries.items.len;
        }
        return self.entries.items.len - 1;
    }

    pub fn findRunningToolCard(self: *const App, tool_name: []const u8, depth: u8) ?usize {
        var idx = self.entries.items.len;
        while (idx > 0) {
            idx -= 1;
            const entry = &self.entries.items[idx];
            if (entry.kind == .tool_card) {
                if (entry.tool_card) |*card| {
                    if (card.state == .running and card.depth == depth and std.mem.eql(u8, card.tool_name, tool_name)) {
                        return idx;
                    }
                }
            }
        }
        return null;
    }

    pub fn finalizeRunningToolCards(self: *App, failed: bool) void {
        var first_changed: ?usize = null;
        for (self.entries.items, 0..) |*entry, idx| {
            if (entry.kind != .tool_card) continue;
            if (entry.tool_card) |*card| {
                if (card.state != .running) continue;
                card.state = if (failed) .failed else .success;
                card.elapsed_ms = card.effectiveElapsedMs(self.tool_clock_ms);
                if (first_changed == null and self.entryVisible(entry)) first_changed = idx;
            }
        }
        self.last_tool_tick_sec = null;
        if (first_changed) |idx| {
            self.version += 1;
            self.invalidateEntryLayout(idx);
        }
    }

    pub fn tickToolCards(self: *App, now_ms: i64) bool {
        if (self.activity == .idle) return false;
        var running_index: ?usize = null;
        var idx = self.entries.items.len;
        while (idx > 0) {
            idx -= 1;
            const entry = &self.entries.items[idx];
            if (entry.kind == .tool_card and self.entryVisible(entry)) {
                if (entry.tool_card) |*card| {
                    if (card.state == .running) {
                        running_index = idx;
                        break;
                    }
                }
            }
        }
        self.tool_clock_ms = now_ms;
        const active_idx = running_index orelse return false;
        const card = &self.entries.items[active_idx].tool_card.?;
        const elapsed_sec = card.effectiveElapsedMs(now_ms) / 1000;
        if (self.last_tool_tick_sec == elapsed_sec) return false;

        self.last_tool_tick_sec = elapsed_sec;
        self.version += 1;
        self.invalidateEntryLayout(active_idx);
        return true;
    }

    pub fn send(self: *App) error{OutOfMemory}!void {
        return self.sendWithQueued(false);
    }

    pub fn sendQueued(self: *App) error{OutOfMemory}!void {
        return self.sendWithQueued(true);
    }

    fn sendWithQueued(self: *App, queued: bool) error{OutOfMemory}!void {
        if (self.composer.isEmpty() and self.pendingImages().len == 0) return;
        const expanded = try self.expandPendingText(self.allocator);
        defer self.allocator.free(expanded);
        _ = try self.recordPromptHistory(expanded);
        try self.appendUserWithImagesQueued(expanded, self.pendingImages(), queued);
        self.clearPending();
    }

    pub fn anchorAutoScrollAt(self: *App, entry_index: usize) void {
        if (entry_index >= self.entries.items.len) return;
        self.auto_anchor_entry = entry_index;
        self.auto_anchor_row = null;
        self.auto_anchor_end = null;
        if (!self.needs_full_layout and entry_index < self.rendered_entry_count) {
            for (self.rendered_rows.items, 0..) |*row, row_idx| {
                if (row.entry_index == entry_index) {
                    self.auto_anchor_row = row_idx;
                    var end_idx = row_idx + 1;
                    while (end_idx < self.rendered_rows.items.len and
                        self.rendered_rows.items[end_idx].entry_index == entry_index)
                    {
                        end_idx += 1;
                    }
                    self.auto_anchor_end = end_idx;
                    break;
                }
            }
        }
        self.scroll.pinAuto();
    }

    fn formatTurnSummaryEntry(self: *App, text: []const u8, width: usize) error{OutOfMemory}![][]u8 {
        const safe_width = @max(width, 1);
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(self.allocator);

        if (self.color) try line.appendSlice(self.allocator, "\x1b[2m");

        const text_cols = displayWidth(text);
        if (text_cols + 3 <= safe_width) {
            try line.appendSlice(self.allocator, separator_char);
            try line.appendSlice(self.allocator, separator_char);
            try line.append(self.allocator, ' ');
            try line.appendSlice(self.allocator, text);
        } else {
            var cols: usize = 0;
            var i: usize = 0;
            while (i < text.len) {
                const step = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
                const end = @min(i + step, text.len);
                const w = displayWidth(text[i..end]);
                if (cols + w > safe_width) break;
                try line.appendSlice(self.allocator, text[i..end]);
                cols += w;
                i = end;
            }
        }

        if (self.color) try line.appendSlice(self.allocator, ansi_reset);

        const rows = try self.allocator.alloc([]u8, 1);
        rows[0] = try line.toOwnedSlice(self.allocator);
        return rows;
    }

    pub fn appendNotice(self: *App, text: []const u8) error{OutOfMemory}!void {
        const entry_index = self.entries.items.len;
        try self.appendEntry(.literal, text);
        if (self.entryVisible(&self.entries.items[entry_index])) self.anchorAutoScrollAt(entry_index);
    }

    pub fn appendHandoffSent(self: *App, id: []const u8, title: []const u8) error{OutOfMemory}!void {
        const text = try std.fmt.allocPrint(self.allocator, assistant_prompt_prefix ++ "Handoff · {s} · {s}", .{ id, title });
        errdefer self.allocator.free(text);
        const entry_index = self.entries.items.len;
        try self.entries.append(self.allocator, .{ .kind = .handoff_sent, .text = text });
        if (self.scroll == .auto) self.anchorAutoScrollAt(entry_index);
        self.version += 1;
    }

    pub fn appendHandoffSentRaw(self: *App, raw_text: []const u8) error{OutOfMemory}!void {
        const text = try self.allocator.dupe(u8, raw_text);
        errdefer self.allocator.free(text);
        const entry_index = self.entries.items.len;
        try self.entries.append(self.allocator, .{ .kind = .handoff_sent, .text = text });
        if (self.scroll == .auto) self.anchorAutoScrollAt(entry_index);
        self.version += 1;
    }

    pub fn appendDelegationQueuedRaw(self: *App, raw_text: []const u8, delegation_id: ?[]const u8) error{OutOfMemory}!void {
        if (delegation_id) |target_id| {
            for (self.entries.items) |entry| {
                if (entry.delegation_id) |id| {
                    if (std.mem.eql(u8, id, target_id)) return;
                }
            }
        }
        const text = try self.allocator.dupe(u8, raw_text);
        errdefer self.allocator.free(text);
        const id: ?[]u8 = if (delegation_id) |did| try self.allocator.dupe(u8, did) else null;
        errdefer if (id) |did| self.allocator.free(did);
        try self.entries.append(self.allocator, .{ .kind = .delegation_queued, .text = text, .delegation_id = id });
        self.version += 1;
    }

    pub fn appendTurnSummary(self: *App, elapsed_ms: u64) error{OutOfMemory}!void {
        var elapsed_buf: [24]u8 = undefined;
        const elapsed = tool_card_mod.formatElapsed(&elapsed_buf, elapsed_ms, true);
        const label = try std.fmt.allocPrint(self.allocator, "Worked for {s}", .{elapsed});
        defer self.allocator.free(label);
        try self.appendEntry(.turn_summary, label);
    }

    pub fn appendDelegationQueued(self: *App, queued: DelegationQueued) error{OutOfMemory}!void {
        for (self.entries.items) |entry| {
            if (entry.delegation_id) |id| {
                if (std.mem.eql(u8, id, queued.id)) return;
            }
        }
        const text = try queued.formatLabel(self.allocator);
        errdefer self.allocator.free(text);
        const id = try self.allocator.dupe(u8, queued.id);
        errdefer self.allocator.free(id);
        try self.entries.append(self.allocator, .{ .kind = .delegation_queued, .text = text, .delegation_id = id });
        self.version += 1;
    }

    pub fn appendUserWithImages(self: *App, text: []const u8, images: []const image.Attachment) error{OutOfMemory}!void {
        return self.appendUserWithImagesQueued(text, images, false);
    }

    pub fn appendQueuedUserWithImages(self: *App, text: []const u8, images: []const image.Attachment) error{OutOfMemory}!void {
        return self.appendUserWithImagesQueued(text, images, true);
    }

    fn appendUserWithImagesQueued(self: *App, text: []const u8, images: []const image.Attachment, queued: bool) error{OutOfMemory}!void {
        if (images.len == 0) {
            try self.appendEntry(.user_prose, text);
            self.entries.items[self.entries.items.len - 1].queued = queued;
            return;
        }
        const owned = if (images.ptr == self.pendingImages().ptr)
            try self.allocator.dupe(image.Attachment, images)
        else
            try image.clone(self.allocator, images);
        const from_draft = images.ptr == self.pendingImages().ptr;
        errdefer if (from_draft) self.allocator.free(owned) else image.free(self.allocator, owned);
        try self.appendEntry(.user_prose, text);
        const entry = &self.entries.items[self.entries.items.len - 1];
        entry.queued = queued;
        entry.images = owned;
        entry.image_revision = self.version;
        if (from_draft) self.pending_images.clearRetainingCapacity();
    }

    pub fn markQueuedUsersProcessed(self: *App, count: usize) bool {
        if (count == 0) return false;
        var remaining = count;
        var first_changed: ?usize = null;
        for (self.entries.items, 0..) |*entry, idx| {
            if (entry.kind != .user_prose or !entry.queued) continue;
            entry.queued = false;
            if (first_changed == null) first_changed = idx;
            remaining -= 1;
            if (remaining == 0) break;
        }
        if (first_changed) |idx| {
            self.version += 1;
            self.invalidateEntryLayout(idx);
            return true;
        }
        return false;
    }

    pub fn clearQueuedUsers(self: *App) void {
        var first_changed: ?usize = null;
        for (self.entries.items, 0..) |*entry, idx| {
            if (entry.kind != .user_prose or !entry.queued) continue;
            entry.queued = false;
            if (first_changed == null) first_changed = idx;
        }
        if (first_changed) |idx| {
            self.version += 1;
            self.invalidateEntryLayout(idx);
        }
    }

    pub fn appendEntry(self: *App, kind: EntryKind, text: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        const entry_index = self.entries.items.len;
        try self.entries.append(self.allocator, .{
            .kind = kind,
            .text = owned,
        });
        if (kind == .user_prose) {
            self.auto_anchor_entry = entry_index;
            self.auto_anchor_row = null;
            self.auto_anchor_end = null;
            self.scroll.pinAuto();
        }
        self.version += 1;
    }

    pub fn appendPendingUserEntry(self: *App, text: []const u8) error{OutOfMemory}!usize {
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        const entry_index = self.entries.items.len;
        try self.entries.append(self.allocator, .{
            .kind = .user_prose,
            .text = owned,
            .queued = true,
        });
        self.auto_anchor_entry = entry_index;
        self.auto_anchor_row = null;
        self.auto_anchor_end = null;
        self.scroll.pinAuto();
        self.version += 1;
        return entry_index;
    }

    pub fn setEntryQueued(self: *App, index: usize, queued: bool) void {
        if (index >= self.entries.items.len) return;
        if (self.entries.items[index].queued == queued) return;
        self.entries.items[index].queued = queued;
        self.version += 1;
        self.invalidateEntryLayout(index);
    }

    pub fn markEntryFailed(self: *App, index: usize, reason: []const u8) error{OutOfMemory}!void {
        if (index >= self.entries.items.len) return;
        const owned_reason = try self.allocator.dupe(u8, reason);
        var entry = &self.entries.items[index];
        if (entry.failed_reason) |prev| self.allocator.free(prev);
        entry.failed_reason = owned_reason;
        entry.queued = false;
        self.version += 1;
        self.invalidateEntryLayout(index);
    }

    pub fn appendFailedUserEntry(self: *App, text: []const u8, reason: []const u8) error{OutOfMemory}!usize {
        const owned_text = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned_text);
        const owned_reason = try self.allocator.dupe(u8, reason);
        errdefer self.allocator.free(owned_reason);
        const entry_index = self.entries.items.len;
        try self.entries.append(self.allocator, .{
            .kind = .user_prose,
            .text = owned_text,
            .queued = false,
            .failed_reason = owned_reason,
        });
        self.auto_anchor_entry = entry_index;
        self.auto_anchor_row = null;
        self.auto_anchor_end = null;
        self.scroll.pinAuto();
        self.version += 1;
        return entry_index;
    }

    pub fn isEntryFailed(self: *const App, index: usize) bool {
        if (index >= self.entries.items.len) return false;
        return self.entries.items[index].failed_reason != null;
    }

    pub fn removeEntry(self: *App, index: usize) void {
        if (index >= self.entries.items.len) return;
        const removed = self.entries.orderedRemove(index);
        removed.deinit(self.allocator);
        if (self.auto_anchor_entry) |anchor_entry| {
            if (anchor_entry == index) {
                self.auto_anchor_entry = null;
                self.auto_anchor_row = null;
                self.auto_anchor_end = null;
            } else if (anchor_entry > index) {
                self.auto_anchor_entry = anchor_entry - 1;
            }
        }
        self.needs_full_layout = true;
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
        if (kind == .assistant_reasoning and !self.show_reasoning) {
            if (!self.needs_full_layout and self.rendered_entry_count + 1 == self.entries.items.len) {
                self.rendered_entry_count = self.entries.items.len;
            }
            return self.entries.items.len - 1;
        }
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
        if (self.entries.items[index].kind == .assistant_reasoning and !self.show_reasoning) return;
        self.version += 1;
        if (self.tryTruncateStreamingTail(index, owned)) return;
        self.invalidateEntryLayout(index);
    }

    fn tryTruncateStreamingTail(self: *App, index: usize, text: []const u8) bool {
        if (self.needs_full_layout) return false;
        if (!self.stream_cache.active or !self.stream_cache.rendered_in_place) return false;
        if (self.stream_cache.entry_index != index) return false;
        if (index + 1 != self.entries.items.len) return false;
        if (index > self.rendered_entry_count) return false;
        if (self.entries.items[index].kind != .assistant_prose) return false;
        if (std.mem.indexOf(u8, text, "[[delegation:") != null) return false;
        for (self.annotations.items) |annotation| {
            if (annotation.entry_index == index) return false;
        }
        const stable_len = self.stream_cache.stable_text.len;
        if (stable_len == 0 or stable_len > text.len) return false;
        if (!std.mem.eql(u8, text[0..stable_len], self.stream_cache.stable_text)) return false;
        if (codeshape.stableMarkdownPrefixLen(text) < stable_len) return false;

        const first_unstable_row = self.stream_cache.rendered_row_start + self.stream_cache.rendered_stable_count;
        if (first_unstable_row > self.rendered_rows.items.len) return false;

        self.truncateRenderedRowsFrom(first_unstable_row);
        if (self.auto_anchor_entry) |anchor_entry| {
            if (anchor_entry == index) {
                self.auto_anchor_end = null;
            }
        }
        self.rendered_entry_count = @min(self.rendered_entry_count, index);
        return true;
    }

    fn invalidateEntryLayout(self: *App, index: usize) void {
        if (self.needs_full_layout) return;
        const has_in_place = self.stream_cache.active and
            self.stream_cache.rendered_in_place and
            self.stream_cache.entry_index >= index;
        if (index >= self.rendered_entry_count and !has_in_place) return;
        self.truncateRenderedFromEntry(index);
    }

    fn truncateRenderedRowsFrom(self: *App, row_start: usize) void {
        while (self.rendered_rows.items.len > row_start) {
            const popped = self.rendered_rows.pop().?;
            self.allocator.free(popped.text);
            self.allocator.free(popped.plain);
        }
        while (self.rendered_links.items.len > 0) {
            const last_link = self.rendered_links.items[self.rendered_links.items.len - 1];
            if (last_link.rendered_row < row_start) break;
            const popped_link = self.rendered_links.pop().?;
            popped_link.deinit(self.allocator);
        }
        while (self.rendered_file_links.items.len > 0) {
            const last_link = self.rendered_file_links.items[self.rendered_file_links.items.len - 1];
            if (last_link.rendered_row < row_start) break;
            const popped_link = self.rendered_file_links.pop().?;
            popped_link.deinit(self.allocator);
        }
        self.invalidatePendingFilePress();
    }

    fn truncateRenderedFromEntry(self: *App, entry_index: usize) void {
        while (self.rendered_rows.items.len > 0) {
            const last = &self.rendered_rows.items[self.rendered_rows.items.len - 1];
            if (last.entry_index) |row_entry| {
                if (row_entry < entry_index) break;
            }
            const popped = self.rendered_rows.pop().?;
            self.allocator.free(popped.text);
            self.allocator.free(popped.plain);
        }
        if (self.stream_cache.active and self.stream_cache.entry_index >= entry_index) {
            if (self.stream_cache.entry_index > entry_index) {
                self.stream_cache.reset(self.allocator);
            } else {
                self.stream_cache.rendered_in_place = false;
            }
        }
        if (self.auto_anchor_entry) |anchor_entry| {
            if (anchor_entry >= entry_index) {
                self.auto_anchor_row = null;
                self.auto_anchor_end = null;
            }
        }
        while (self.rendered_links.items.len > 0) {
            const last_link = self.rendered_links.items[self.rendered_links.items.len - 1];
            if (last_link.entry_index < entry_index) break;
            const popped_link = self.rendered_links.pop().?;
            popped_link.deinit(self.allocator);
        }
        while (self.rendered_file_links.items.len > 0) {
            const last_link = self.rendered_file_links.items[self.rendered_file_links.items.len - 1];
            if (last_link.entry_index < entry_index) break;
            const popped_link = self.rendered_file_links.pop().?;
            popped_link.deinit(self.allocator);
        }
        self.invalidatePendingFilePress();
        self.rendered_entry_count = @min(self.rendered_entry_count, entry_index);
    }

    fn clearRenderedRows(self: *App) void {
        for (self.rendered_rows.items) |*row| {
            self.allocator.free(row.text);
            self.allocator.free(row.plain);
        }
        self.rendered_rows.clearRetainingCapacity();
        self.stream_cache.rendered_in_place = false;
        for (self.rendered_links.items) |link| link.deinit(self.allocator);
        self.rendered_links.clearRetainingCapacity();
        for (self.rendered_file_links.items) |link| link.deinit(self.allocator);
        self.rendered_file_links.clearRetainingCapacity();
        self.invalidatePendingFilePress();
    }

    fn renderedIndexAt(self: *const App, window: Window, viewport_row: usize) ?usize {
        if (window.rows == 0 or viewport_row >= window.rows) return null;
        const layout = self.layoutFor(window);
        const offset = layout.messageRowOffset(viewport_row) orelse return null;
        const index = self.firstVisibleRow(layout.history_rows) + offset;
        if (index >= self.activeRenderedRowsConst().len) return null;
        return index;
    }

    fn layoutFor(self: *const App, terminal: Window) Layout {
        const dock = self.workDock(terminal.cols);
        const window = chatWindowForDock(terminal, dock);
        const prompt_rows = if (self.chatPromptRowCap(window.rows)) |cap|
            @min(self.composer.visualLineCount(chatPromptAvailableCols(window.cols)), cap)
        else
            1;
        return self.layoutForWithPromptRows(window, dock, prompt_rows);
    }

    fn menuRowCount(matches: usize, available: usize) usize {
        const visible = @min(matches, slash_menu.max_visible);
        if (matches == visible and available >= visible) return visible;
        return @min(available, visible + 1);
    }

    fn layoutForWithPromptRows(self: *const App, window: Window, dock: side_rail.Dock, chat_prompt_rows: usize) Layout {
        if (self.active_thread) |*thread| {
            const raw_header = if (thread.header_row_count > 0) thread.header_row_count else 3;
            const header_rows = @min(raw_header, window.rows);
            const remaining = window.rows -| header_rows;
            const bottom_rows = thread.bottomRows(remaining);
            const history_rows = remaining -| bottom_rows;
            return .{
                .header_rows = header_rows,
                .history_rows = history_rows,
                .first_message_row = header_rows,
                .work_row = null,
                .slash_rows = 0,
                .separator_row = null,
                .prompt_start_row = header_rows + history_rows,
                .prompt_rows = bottom_rows,
                .bottom_separator_row = null,
            };
        }

        const bottom_separator_row: ?usize = if (window.rows >= 3) window.rows - 1 else null;
        const prompt_end_row = bottom_separator_row orelse window.rows;
        const attachment_rows: usize = @intFromBool(self.showsAttachmentLine(window));
        const prompt_rows = @min(chat_prompt_rows + attachment_rows, prompt_end_row);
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
        const answer_rows: usize = if (self.answer_view != null and separator_row > 0 and (!self.hasCurrentSlashMenu() or self.answer_panel.focused)) blk: {
            const count = self.answer_view.?.rows.items.len;
            break :blk if (count < separator_row and window.cols >= 22) count else 1;
        } else 0;
        const panel_start = separator_row - answer_rows;
        const show_work = answer_rows == 0 or (self.work_projection != null and self.work_projection.?.entries.len > 1);
        const work_row: ?usize = if (show_work and dock.mode == .hidden and self.work_row_text != null and panel_start > 0) panel_start - 1 else null;
        const menu_end = work_row orelse panel_start;
        const menu_rows = if (answer_rows == 0 and self.hasCurrentSlashMenu()) menuRowCount(self.slash_commands.len, menu_end -| 1) else 0;
        const content_rows = menu_end - menu_rows;
        const total_visual_rows = self.rendered_rows.items.len;
        const spare_rows = content_rows -| total_visual_rows;
        const header_rows: usize = if (!self.assistant_mode and window.cols >= header_width and spare_rows >= header.len)
            header.len
        else if (window.cols >= self.headerLabel(window.cols).len and spare_rows > 0)
            1
        else
            0;
        const history_rows = content_rows - header_rows;
        const visible_rows = @min(history_rows, total_visual_rows);

        return .{
            .header_rows = header_rows,
            .history_rows = history_rows,
            .first_message_row = header_rows + history_rows - visible_rows,
            .work_row = work_row,
            .answer_rows = answer_rows,
            .slash_rows = menu_rows,
            .separator_row = separator_row,
            .prompt_start_row = prompt_start_row,
            .prompt_rows = prompt_rows,
            .bottom_separator_row = bottom_separator_row,
        };
    }

    fn visibleRenderedRowAt(self: *App, first_visible: usize, offset: usize) []const u8 {
        const rows = self.activeRenderedRowsConst();
        const total = rows.len;
        const index = first_visible + offset;
        if (index >= total) return "";

        const rendered = &rows[index];
        if (self.activeSelectionConst()) |sel| {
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

    fn headerLabel(self: *const App, cols: usize) []const u8 {
        if (!self.assistant_mode) return compact_header;
        return if (cols >= "Simplex Assistant".len) "Simplex Assistant" else "Assistant";
    }

    pub fn setAssistantMode(self: *App, enabled: bool) void {
        if (self.assistant_mode != enabled) {
            _ = self.dismissSlashMenu();
            self.assistant_mode = enabled;
            if (!enabled) {
                self.leaveAnswer();
                if (self.active_thread) |*thread| thread.deinit(self.allocator);
                self.active_thread = null;
                self.rail.selected = null;
            }
            self.work_overlay_geometry = null;
            self.overlay_revision += 1;
            self.meta_revision += 1;
            self.refreshCwdLabel() catch {};
        }
    }

    pub fn attachDelegationStore(self: *App, store: ?*assistant_store_mod.Store) void {
        self.clearWorkProjection();
        self.leaveAnswer();
        self.answer_panel.answered = null;
        self.away = false;
        self.clearWorkUndo();
        if (self.active_thread) |*thread| thread.deinit(self.allocator);
        self.active_thread = null;
        self.delegation_store = store;
        self.rail.selected = null;
        self.work_row_store_version = 0;
        self.work_row_width = 0;
        self.needs_full_layout = true;
        self.version += 1;
    }

    pub fn overlayAcceptsText(self: *const App) bool {
        return switch (self.overlay) {
            .none => false,
            .work_list => |state| state.isEditing(),
        };
    }

    pub fn isAssistant(self: *const App) bool {
        return self.assistant_mode;
    }

    pub fn hasOverlay(self: *const App) bool {
        return self.overlay.isActive();
    }

    pub fn hasFocusedLink(self: *const App) bool {
        return self.focused_link != null or self.focused_file_link != null;
    }

    pub fn clearFocusedLinkState(self: *App) bool {
        if (!self.hasFocusedLink()) return false;
        self.focused_link = null;
        self.focused_file_link = null;
        self.needs_full_layout = true;
        self.version += 1;
        return true;
    }

    fn clearWorkUndo(self: *App) void {
        if (self.work_undo) |receipt| receipt.deinit(self.allocator);
        self.work_undo = null;
    }

    pub fn workDock(self: *const App, cols: usize) side_rail.Dock {
        return side_rail.dock(cols, self.assistant_mode, self.rail.visibility, self.work_projection, self.rail.preferred_width);
    }

    pub fn railContext(self: *const App) side_rail.Context {
        return .{
            .work_roots = self.work_roots,
            .selected = self.rail.selected,
        };
    }

    fn setWorkRailPreferredWidth(self: *App, window: Window, preferred: ?usize, defer_reflow: bool) bool {
        const before_cols = self.workDock(window.cols).cols;
        if (self.rail.preferred_width == preferred) return false;
        const anchor = self.pending_viewport_anchor orelse self.captureViewportAnchor(window);
        self.rail.preferred_width = preferred;
        const after_cols = self.workDock(window.cols).cols;
        if (after_cols != before_cols) {
            self.needs_full_layout = true;
        }
        self.work_cue_revision += 1;
        if (defer_reflow) {
            self.last_window = window;
            self.pending_viewport_anchor = anchor;
        } else {
            self.restoreViewportAnchor(window, anchor);
        }
        return after_cols != before_cols;
    }

    pub fn workProjectionCurrent(self: *const App) bool {
        const store = self.delegation_store orelse return true;
        const projection = self.work_projection orelse return false;
        return projection.version == store.currentVersion();
    }

    fn chatWindow(self: *const App, terminal: Window) Window {
        return chatWindowForDock(terminal, self.workDock(terminal.cols));
    }

    fn chatWindowForDock(terminal: Window, dock: side_rail.Dock) Window {
        return .{ .rows = terminal.rows, .cols = @max(1, terminal.cols -| dock.chatOffset()) };
    }

    pub fn toggleWorkRail(self: *App, window: Window) bool {
        if (!self.assistant_mode) return false;
        const dock = self.workDock(window.cols);
        const before_cols = dock.cols;
        const was_thread = self.active_thread != null;
        const anchor = if (!was_thread) self.captureViewportAnchor(window) else null;
        self.rail.visibility = if (dock.mode != .hidden or self.rail.visibility == .pinned) .collapsed else .pinned;
        const after_cols = self.workDock(window.cols).cols;
        if (after_cols != before_cols) {
            self.needs_full_layout = true;
        }
        self.rail.resizing = false;
        self.rail.resize_dragged = false;
        self.rail.last_divider_click = null;
        self.rail.selected = if (self.active_thread) |thread| (if (thread.numeric_id != 0) thread.numeric_id else null) else null;
        self.work_cue_revision += 1;
        if (self.active_thread) |*thread| {
            thread.header_width = 0;
            thread.revision += 1;
            self.prepareLayout(window.cols) catch {};
            const layout = self.layoutFor(window);
            switch (thread.scroll) {
                .manual => |*m| {
                    const max_scroll = thread.rendered_rows.items.len -| layout.history_rows;
                    m.top = @min(m.top, max_scroll);
                    m.target = @min(m.target, max_scroll);
                },
                else => {},
            }
        } else if (anchor) |a| {
            self.restoreViewportAnchor(window, a);
        }
        return true;
    }

    pub fn scrollWorkRail(self: *App, window: Window, row: usize, col: usize, delta: isize) ?bool {
        if (self.hasOverlay()) return null;
        const dock = self.workDock(window.cols);
        if (col >= dock.chatOffset()) return null;
        if (col == dock.cols) return false;
        const view = side_rail.View.init(dock.mode, window.rows, self.work_projection, self.railContext());
        if (!view.scroll(&self.rail, row, delta)) return false;
        self.work_cue_revision += 1;
        return true;
    }

    fn selectRailJob(self: *App, window: Window, entry: assistant_store_mod.WorkEntry) error{OutOfMemory}!bool {
        const id = try self.allocator.dupe(u8, entry.id);
        defer self.allocator.free(id);
        if (self.active_thread) |*thread| {
            if (std.mem.eql(u8, thread.delegation_id, id)) {
                if (thread.numeric_id == 0 and entry.numeric_id != 0) {
                    thread.numeric_id = entry.numeric_id;
                }
                self.rail.selected = if (thread.numeric_id != 0) thread.numeric_id else null;
                return false;
            }
        }
        _ = try self.openDelegationThreadWithNumericId(window, id, null, entry.numeric_id);
        return true;
    }

    pub fn countdownPollMs(self: *const App, window: Window, wall_ms: i64) ?i32 {
        const projection = self.work_projection orelse return null;
        const dock = self.workDock(window.cols);
        var timeout: ?i32 = null;
        if (self.active_thread) |thread| {
            if (projection.find(thread.delegation_id)) |entry| {
                timeout = earliestCountdownTimeout(timeout, entry, wall_ms);
            }
        }
        if (!self.hasOverlay() and dock.mode != .hidden) {
            const view = side_rail.View.init(dock.mode, window.rows, projection, self.railContext());
            for (0..window.rows) |row| switch (view.rowAt(self.rail, row)) {
                .job => |job| {
                    timeout = earliestCountdownTimeout(timeout, job.entry, wall_ms);
                },
                else => {},
            };
            return timeout;
        }
        if (self.overlay == .work_list or dock.mode == .hidden) {
            for (projection.entries) |entry| {
                timeout = earliestCountdownTimeout(timeout, entry, wall_ms);
            }
            return timeout;
        }
        return timeout;
    }

    fn earliestCountdownTimeout(current: ?i32, entry: assistant_store_mod.WorkEntry, wall_ms: i64) ?i32 {
        const ms = countdownTimeout(entry, wall_ms) orelse return current;
        return @min(current orelse ms, ms);
    }

    fn countdownTimeout(entry: assistant_store_mod.WorkEntry, wall_ms: i64) ?i32 {
        const deadline = side_rail.countdownDeadline(entry) orelse return null;
        const remaining = deadline -| wall_ms;
        if (remaining < -1000) return null;
        return if (remaining <= 120_000) 1000 else @intCast(@min(15_000, remaining - 120_000));
    }

    pub fn tickWorkCountdown(self: *App, window: Window, wall_ms: i64) bool {
        const interval = self.countdownPollMs(window, self.work_wall_ms) orelse {
            self.work_wall_ms = wall_ms;
            return false;
        };
        if (wall_ms -| self.work_wall_ms < interval) return false;
        self.work_wall_ms = wall_ms;
        self.work_row_width = 0;
        _ = self.updateWorkCue(window.cols) catch {};
        self.work_cue_revision += 1;
        if (self.active_thread) |*thread| {
            thread.header_width = 0;
            thread.needs_rebuild = true;
            thread.revision += 1;
        }
        if (self.hasOverlay()) self.overlay_revision += 1;
        return true;
    }

    pub fn workUndoDeadline(self: *const App) ?i64 {
        return if (self.work_undo) |receipt| receipt.deadline_ms else null;
    }

    pub fn expireWorkUndo(self: *App, now_ms: i64) bool {
        self.work_now_ms = now_ms;
        const deadline = self.workUndoDeadline() orelse return false;
        if (now_ms < deadline) return false;
        self.clearWorkUndo();
        if (self.overlay == .work_list) {
            self.overlay_revision += 1;
            return true;
        }
        return false;
    }

    fn clearWorkProjection(self: *App) void {
        self.allocator.free(self.work_roots);
        self.work_roots = &.{};
        if (self.work_projection) |*projection| projection.deinit();
        self.work_projection = null;
    }

    pub fn applyWorkProjection(
        self: *App,
        projection: assistant_store_mod.WorkProjection,
        roots: []const []const u8,
    ) void {
        self.clearWorkProjection();
        if (self.work_wall_ms == 0) self.work_wall_ms = projection.captured_at_ms;
        self.work_projection = projection;
        self.work_roots = roots;
    }

    pub fn refreshWorkProjection(self: *App) error{OutOfMemory}!void {
        const store = self.delegation_store orelse return;
        if (self.work_projection) |projection| {
            if (projection.version == store.currentVersion()) return;
        }
        var projection = try store.workProjection();
        errdefer projection.deinit();
        const roots = try delegation_ui.buildProjectRoots(self.allocator, projection);
        self.applyWorkProjection(projection, roots);
    }

    pub fn refreshDelegations(self: *App, now_ms: i64) bool {
        const expired = self.expireWorkUndo(now_ms);
        const window = self.last_window orelse Window{};
        const prior_offset = self.workDock(window.cols).chatOffset();
        const anchor = if (self.active_thread == null) self.capturePreparedViewportAnchor(window) else null;
        const changed = self.updateWorkCue(window.cols) catch return expired;
        if (prior_offset != self.workDock(window.cols).chatOffset()) {
            if (self.workDock(window.cols).cols == 0) {
                self.rail.resizing = false;
                self.rail.resize_dragged = false;
                self.rail.last_divider_click = null;
            }
            if (self.active_thread) |*thread| {
                thread.header_width = 0;
                thread.revision += 1;
            } else if (anchor) |a| {
                self.restoreViewportAnchor(window, a);
            }
        }
        return expired or changed;
    }

    fn updateWorkCue(self: *App, width: usize) error{OutOfMemory}!bool {
        const changed = try self.updateWorkRow(width);
        const panel = &self.answer_panel;
        const entry = if (self.assistant_mode) panel.current(self.work_projection) else null;
        if (entry == null and !panel.focused) {
            if (self.answer_view) |*old| {
                old.deinit();
                self.answer_view = null;
                self.work_cue_revision += 1;
                return true;
            }
            return changed;
        }
        const cols = self.chatWindow(.{ .cols = width }).cols;
        if (self.answer_view) |*view| {
            if (view.width == cols and view.color == self.color and view.revision == self.work_cue_revision) return changed;
        }
        const next = try inline_answer.View.build(self.allocator, panel, entry, cols, self.color, self.work_cue_revision);
        if (self.answer_view) |*old| old.deinit();
        self.answer_view = next;
        return true;
    }

    pub fn leaveAnswer(self: *App) void {
        self.answer_panel.leave();
        self.work_cue_revision += 1;
    }

    pub fn focusAnswer(self: *App, window: Window) !bool {
        if (!self.assistant_mode or self.hasCurrentSlashMenu() or self.composer.paste_active) return false;
        _ = try self.updateWorkCue(window.cols);
        if (self.layoutFor(window).answer_rows <= 1) return false;
        const panel = &self.answer_panel;
        const entry = panel.current(self.work_projection) orelse return false;
        if (panel.focused) {
            if (entry.question_choices.len != 0) panel.editing = false;
        } else panel.focus(entry);
        self.work_cue_revision += 1;
        return true;
    }

    pub fn submitAnswer(self: *App, window: Window) !bool {
        const panel = &self.answer_panel;
        if (!panel.focused or panel.pasting) return false;
        _ = try self.updateWorkCue(window.cols);
        const entry = panel.current(self.work_projection) orelse return false;
        if (self.layoutFor(window).answer_rows <= 1) return false;
        const a = self.allocator;
        const answer = try panel.answer(a, entry) orelse return false;
        defer a.free(answer);
        const choice = if (panel.selected) |i| entry.question_choices[i] else "";
        const clean = try delegation_ui.singleLineClean(a, choice);
        defer a.free(clean);
        const short = try delegation_ui.truncateToCols(a, clean, 48);
        defer a.free(short);
        const message = try std.fmt.allocPrint(a, "✓ #{d}{s}{s} · Answered", .{ entry.numeric_id, if (short.len > 0) " · " else "", short });
        defer a.free(message);
        self.sendAnswer(entry, answer) catch |err| {
            panel.failure = switch (err) {
                error.StaleWorkTarget, error.DelegationUnavailable, error.StaleRevision => "Question changed · Esc Chat",
                else => "Send failed · Enter Retry · Esc Chat",
            };
            self.work_cue_revision += 1;
            return false;
        };
        panel.answered = panel.target;
        self.leaveAnswer();
        try self.appendEntry(.literal, message);
        return true;
    }

    fn sendAnswer(self: *App, entry: assistant_store_mod.WorkEntry, answer: []const u8) !void {
        if (self.work_action_bridge) |bridge| {
            const message = try bridge.answer(bridge.ctx, self.allocator, entry.id, entry.guard.rev, answer);
            self.allocator.free(message);
        } else {
            const store = self.delegation_store orelse return error.DelegationUnavailable;
            const receipt = try store.answerDecision(entry.id, entry.guard, answer);
            receipt.deinit(self.allocator);
        }
    }

    pub fn terminalFocus(self: *App, focused: bool) !bool {
        if (!self.assistant_mode or focused != self.away) return false;
        try self.refreshWorkProjection();
        const projection = self.work_projection orelse return false;
        self.away = !focused;
        if (!focused) {
            self.away_guards.clearRetainingCapacity();
            for (projection.entries) |entry| try self.away_guards.put(self.allocator, entry.numeric_id, entry.guard);
            return false;
        }
        defer self.away_guards.clearRetainingCapacity();
        var ready: usize = 0;
        var needs: usize = 0;
        for (projection.entries) |entry| {
            if (self.away_guards.get(entry.numeric_id)) |prior| {
                if (prior.state == entry.guard.state and prior.decision_seq == entry.guard.decision_seq) continue;
            }
            if (entry.guard.state == .ready or entry.guard.state == .handled) {
                ready += 1;
            } else if (entry.obligation != null) needs += 1;
        }
        if (ready + needs == 0) return false;
        var buf: [128]u8 = undefined;
        const summary = if (needs == 0)
            std.fmt.bufPrint(&buf, "While away · {d} finished", .{ready}) catch unreachable
        else if (ready == 0)
            std.fmt.bufPrint(&buf, "While away · {d} pending", .{needs}) catch unreachable
        else
            std.fmt.bufPrint(&buf, "While away · {d} finished · {d} pending", .{ ready, needs }) catch unreachable;
        try self.appendEntry(.literal, summary);
        return true;
    }

    fn updateWorkRow(self: *App, width: usize) error{OutOfMemory}!bool {
        try self.refreshWorkProjection();
        const version = if (self.work_projection) |projection| projection.version else 0;
        const thread_stale = if (self.active_thread) |thread| thread.rendered_store_version != version else false;
        if (self.work_row_store_version == version and self.work_row_width == width and !thread_stale) return false;
        const version_changed = self.work_row_store_version != version or thread_stale;
        const rail_changed = version_changed and (self.workDock(width).mode != .hidden or self.answer_view != null);
        const overlay_changed = version_changed and self.hasOverlay();
        const thread_changed = version_changed and self.active_thread != null;
        const next = if (self.work_projection) |projection| try delegation_ui.formatWorkCueAt(self.allocator, projection, width, self.color, self.work_wall_ms) else null;
        self.work_row_width = width;
        self.work_row_store_version = version;
        if (overlay_changed) self.overlay_revision += 1;
        if (thread_changed) {
            if (self.active_thread) |*thread| {
                thread.needs_rebuild = true;
                thread.revision += 1;
            }
        }
        const same_text = (self.work_row_text == null and next == null) or
            (self.work_row_text != null and next != null and std.mem.eql(u8, self.work_row_text.?, next.?));
        if (same_text) {
            if (next) |row| self.allocator.free(row);
            if (rail_changed) self.work_cue_revision += 1;
            return rail_changed or overlay_changed or thread_changed;
        }
        if (self.work_row_text) |old| self.allocator.free(old);
        self.work_row_text = next;
        self.work_cue_revision += 1;
        return true;
    }

    fn prepareOverlay(self: *App, window: Window) error{OutOfMemory}!void {
        if (!self.overlay.isActive()) return;
        if (self.delegation_store == null) return;
        _ = try self.updateWorkCue(window.cols);
        if (self.work_overlay_geometry) |cache| {
            if (std.meta.eql(cache.window, window) and cache.revision == self.overlay_revision and cache.color == self.color and cache.layout_mode == self.layout_mode) return;
        }
        if (self.rendered_overlay) |old| {
            old.deinit(self.allocator);
            self.rendered_overlay = null;
        }
        switch (self.overlay) {
            .none => {},
            .work_list => |*wl| {
                const projection = self.work_projection orelse return;
                wl.wall_ms = self.work_wall_ms;
                self.rendered_overlay = try delegation_ui.renderWorkLenses(
                    self.allocator,
                    projection,
                    wl,
                    self.work_roots,
                    window.rows,
                    window.cols,
                    self.color,
                    self.work_undo != null,
                    self.spacesContext(),
                    self.layout_mode,
                );
            },
        }
        self.work_overlay_geometry = .{ .window = window, .revision = self.overlay_revision, .color = self.color, .layout_mode = self.layout_mode };
    }

    fn captureChatReturnAnchorForLink(
        self: *App,
        window: Window,
        entry_index: usize,
        occurrence_index: usize,
        rendered_row: usize,
    ) delegation_ui.ChatReturnAnchor {
        const layout = self.layoutFor(window);
        const first = self.firstVisibleRow(layout.history_rows);
        const rel_off = rendered_row -| first;
        return .{
            .entry_index = entry_index,
            .occurrence_index = occurrence_index,
            .relative_row_offset = rel_off,
            .was_at_bottom = self.rendered_rows.items.len <= first + layout.history_rows,
            .was_auto = self.scroll == .auto,
            .from_work_list = false,
        };
    }

    fn captureChatReturnAnchorGeneral(self: *App, window: Window) delegation_ui.ChatReturnAnchor {
        const vp = self.captureViewportAnchor(window);
        return .{
            .entry_index = vp.entry_index,
            .occurrence_index = null,
            .relative_row_offset = vp.row_offset,
            .was_at_bottom = vp.was_at_bottom,
            .was_auto = vp.was_auto,
            .from_work_list = false,
        };
    }

    pub fn takePendingYank(self: *App) ?PendingYank {
        const pending = self.pending_yank orelse return null;
        self.pending_yank = null;
        return pending;
    }

    fn queueYank(self: *App, text: []const u8, label: []const u8) error{OutOfMemory}!void {
        const text_copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(text_copy);
        const label_copy = try self.allocator.dupe(u8, label);
        if (self.pending_yank) |old| old.deinit(self.allocator);
        self.pending_yank = .{ .text = text_copy, .label = label_copy };
    }

    pub fn reportYankResult(self: *App, label: []const u8, delivery: clipboard_mod.Delivery) error{OutOfMemory}!bool {
        const msg = switch (delivery) {
            .copied_native => try std.fmt.allocPrint(self.allocator, "Copied {s}.", .{label}),
            .sent_osc52 => try std.fmt.allocPrint(self.allocator, "Sent {s} to terminal (OSC 52; unconfirmed).", .{label}),
            .failed => try std.fmt.allocPrint(self.allocator, "Could not copy {s}: clipboard unavailable.", .{label}),
        };
        defer self.allocator.free(msg);
        switch (self.overlay) {
            .work_list => |*wl| {
                try wl.setStatusBanner(self.allocator, msg);
                self.overlay_revision += 1;
                return true;
            },
            .none => {
                if (self.active_thread) |*thread| {
                    try thread.setStatusBanner(self.allocator, msg);
                    return true;
                }
                return false;
            },
        }
    }

    pub fn pasteOverlayDraftText(self: *App, window: Window, text: []const u8) error{OutOfMemory}!bool {
        _ = window;
        switch (self.overlay) {
            .work_list => |*wl| {
                if (wl.input_mode != .none) {
                    if (try delegation_ui.draftInsertTextSingleLine(self.allocator, &wl.input_buf, &wl.input_cursor, text)) {
                        self.overlay_revision += 1;
                        return true;
                    }
                    return false;
                }
                if (wl.place_picker_active) {
                    if (try delegation_ui.draftInsertTextSingleLine(self.allocator, &wl.place_query_buf, &wl.place_query_cursor, text)) {
                        wl.place_selected = 0;
                        self.overlay_revision += 1;
                        return true;
                    }
                    return false;
                }
                if (wl.filter_active) {
                    if (try delegation_ui.draftInsertTextSingleLine(self.allocator, &wl.filter_buf, &wl.filter_cursor, text)) {
                        wl.preview_scroll = 0;
                        self.overlay_revision += 1;
                        return true;
                    }
                    return false;
                }
                return false;
            },
            .none => return false,
        }
    }

    pub fn openWorkList(self: *App, window: Window) error{OutOfMemory}!void {
        _ = self.dismissSlashMenu();
        self.composer.abortPaste();
        self.answer_panel.abortPaste();
        if (self.overlay.isActive()) {
            if (self.overlayAcceptsText()) return;
            if (self.overlay == .work_list) {
                _ = self.closeOverlay(window);
                return;
            }
            _ = try self.handleOverlayKey(window, .escape);
            return;
        }
        if (self.delegation_store != null and !self.workProjectionCurrent()) {
            try self.refreshWorkProjection();
        }
        var initial_tab: delegation_ui.WorkTab = .now;
        if (self.work_projection) |projection| {
            var active_count: usize = 0;
            var recent_count: usize = 0;
            for (projection.entries) |entry| {
                if (entry.recent) recent_count += 1 else active_count += 1;
            }
            if (active_count == 0 and recent_count > 0) initial_tab = .recent;
        }
        const anchor = if (self.active_thread) |thread|
            thread.return_anchor
        else
            self.captureChatReturnAnchorGeneral(window);
        self.overlay = .{ .work_list = .{ .tab = initial_tab, .return_anchor = anchor } };
        self.overlay_revision += 1;
        try self.prepareOverlay(window);
    }

    pub fn closeOverlay(self: *App, window: Window) bool {
        return self.closeOverlayMode(window, false);
    }

    pub fn closeAllOverlays(self: *App, window: Window) bool {
        return self.closeOverlayMode(window, true);
    }

    fn closeOverlayMode(self: *App, window: Window, close_all: bool) bool {
        _ = close_all;
        const return_anchor = switch (self.overlay) {
            .none => return false,
            .work_list => |wl| wl.return_anchor,
        };

        self.overlay.deinit(self.allocator);
        if (self.rendered_overlay) |ro| {
            ro.deinit(self.allocator);
            self.rendered_overlay = null;
        }

        self.overlay_revision += 1;
        if (self.active_thread == null) {
            self.restoreChatReturnAnchor(window, return_anchor);
        }
        return true;
    }

    fn restoreChatReturnAnchor(self: *App, window: Window, anchor: delegation_ui.ChatReturnAnchor) void {
        self.last_window = window;
        self.prepareLayout(window.cols) catch {};
        const layout = self.layoutFor(window);
        const total = self.rendered_rows.items.len;
        const max_scroll = total -| layout.history_rows;

        if (anchor.entry_index) |entry_idx| {
            if (anchor.occurrence_index) |occ_idx| {
                self.focused_link = .{ .entry_index = entry_idx, .occurrence_index = occ_idx };
                self.needs_full_layout = true;
                self.version += 1;
                self.prepareLayout(window.cols) catch {};
                const relayout = self.layoutFor(window);
                const new_total = self.rendered_rows.items.len;
                const new_max_scroll = new_total -| relayout.history_rows;

                for (self.rendered_links.items) |span| {
                    if (span.entry_index == entry_idx and span.occurrence_index == occ_idx) {
                        const desired_top = span.rendered_row -| @min(anchor.relative_row_offset, relayout.history_rows -| 1);
                        const clamped = @min(desired_top, new_max_scroll);
                        self.scroll = .{ .manual = .{ .top = clamped, .target = clamped } };
                        return;
                    }
                }
            }
            if (entry_idx < self.entries.items.len) {
                self.restoreViewportAnchor(window, .{
                    .was_at_bottom = anchor.was_at_bottom,
                    .was_auto = anchor.was_auto,
                    .entry_index = entry_idx,
                    .row_offset = anchor.relative_row_offset,
                });
                return;
            }
        }
        if (anchor.was_at_bottom) {
            if (max_scroll == 0 or anchor.was_auto) {
                self.scroll.pinAuto();
            } else {
                self.scroll.pinBottom();
            }
        }
    }

    pub fn cycleFocusedLink(self: *App, window: Window, forward: bool) bool {
        if (self.overlay.isActive()) return false;
        self.prepareLayout(window.cols) catch {};
        if (self.rendered_links.items.len == 0 and self.rendered_file_links.items.len == 0) return false;

        const FocusItem = struct {
            target: union(enum) {
                delegation: delegation_ui.LinkAnchor,
                file: FileLinkAnchor,
            },
            first_row: usize,
            first_col: usize,

            fn sameTarget(a: @This(), b: @This()) bool {
                return switch (a.target) {
                    .delegation => |da| switch (b.target) {
                        .delegation => |db| da.eql(db),
                        .file => false,
                    },
                    .file => |fa| switch (b.target) {
                        .file => |fb| fa.eql(fb),
                        .delegation => false,
                    },
                };
            }

            fn lessThan(_: void, a: @This(), b: @This()) bool {
                if (a.first_row != b.first_row) return a.first_row < b.first_row;
                return a.first_col < b.first_col;
            }
        };

        var unique: std.ArrayList(FocusItem) = .empty;
        defer unique.deinit(self.allocator);

        for (self.rendered_links.items) |span| {
            const item: FocusItem = .{
                .target = .{ .delegation = .{ .entry_index = span.entry_index, .occurrence_index = span.occurrence_index } },
                .first_row = span.rendered_row,
                .first_col = span.start_col,
            };
            var dup = false;
            for (unique.items) |existing| {
                if (existing.sameTarget(item)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) unique.append(self.allocator, item) catch return false;
        }
        for (self.rendered_file_links.items) |span| {
            const item: FocusItem = .{
                .target = .{ .file = span.anchor() },
                .first_row = span.rendered_row,
                .first_col = span.start_col,
            };
            var dup = false;
            for (unique.items) |existing| {
                if (existing.sameTarget(item)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) unique.append(self.allocator, item) catch return false;
        }
        if (unique.items.len == 0) return false;
        std.mem.sort(FocusItem, unique.items, {}, FocusItem.lessThan);

        const cur_item: ?FocusItem = if (self.focused_link) |cur|
            .{ .target = .{ .delegation = cur }, .first_row = 0, .first_col = 0 }
        else if (self.focused_file_link) |cur|
            .{ .target = .{ .file = cur }, .first_row = 0, .first_col = 0 }
        else
            null;

        const next_idx: usize = if (cur_item) |cur| blk: {
            var pos: ?usize = null;
            for (unique.items, 0..) |u, idx| {
                if (u.sameTarget(cur)) {
                    pos = idx;
                    break;
                }
            }
            if (pos) |p| {
                break :blk if (forward) (p + 1) % unique.items.len else (p + unique.items.len - 1) % unique.items.len;
            }
            break :blk if (forward) 0 else unique.items.len - 1;
        } else if (forward) 0 else unique.items.len - 1;

        switch (unique.items[next_idx].target) {
            .delegation => |a| {
                self.focused_link = a;
                self.focused_file_link = null;
            },
            .file => |a| {
                self.focused_file_link = a;
                self.focused_link = null;
            },
        }
        self.needs_full_layout = true;
        self.version += 1;
        self.prepareLayout(window.cols) catch {};

        const layout = self.layoutFor(window);
        const first = self.firstVisibleRow(layout.history_rows);
        const target_row: ?usize = blk: {
            if (self.focused_link) |focused| {
                for (self.rendered_links.items) |span| {
                    if (span.entry_index == focused.entry_index and span.occurrence_index == focused.occurrence_index) {
                        break :blk span.rendered_row;
                    }
                }
            } else if (self.focused_file_link) |focused| {
                for (self.rendered_file_links.items) |span| {
                    if (span.anchor().eql(focused)) {
                        break :blk span.rendered_row;
                    }
                }
            }
            break :blk null;
        };
        if (target_row) |row_idx| {
            if (row_idx < first or row_idx >= first + layout.history_rows) {
                const max_scroll = self.rendered_rows.items.len -| layout.history_rows;
                const target = @min(row_idx -| (layout.history_rows / 2), max_scroll);
                self.scroll = .{ .manual = .{ .top = target, .target = target } };
            }
        }
        return true;
    }

    pub fn openFocusedLink(self: *App, window: Window) error{OutOfMemory}!bool {
        if (self.overlay.isActive()) return false;
        try self.prepareLayout(window.cols);
        if (self.focused_link) |focused| {
            for (self.rendered_links.items) |span| {
                if (span.entry_index == focused.entry_index and span.occurrence_index == focused.occurrence_index) {
                    const id_copy = try self.allocator.dupe(u8, span.delegation_id);
                    defer self.allocator.free(id_copy);
                    const anchor = self.captureChatReturnAnchorForLink(window, span.entry_index, span.occurrence_index, span.rendered_row);
                    _ = try self.openDelegationThread(window, id_copy, anchor);
                    return true;
                }
            }
        }
        if (self.focused_file_link) |focused| {
            if (!self.rex_file_links_active) return false;
            for (self.rendered_file_links.items) |span| {
                if (span.anchor().eql(focused)) {
                    try self.queueFileOpen(span.raw_uri);
                    return true;
                }
            }
        }
        return false;
    }

    fn handleOverlayClick(self: *App, window: Window, row: usize, col: usize) bool {
        self.prepareOverlay(window) catch return false;
        const ro = self.rendered_overlay orelse return false;
        var matched: ?delegation_ui.OverlayHitAction = null;
        for (ro.hits) |h| {
            if (h.row == row and col >= h.start_col and col < h.end_col) {
                matched = h.action;
                break;
            }
        }
        const action = matched orelse return false;
        switch (action) {
            .none => return false,
            .back => return self.closeOverlay(window),
            .select_place => |maybe_slug| {
                switch (self.overlay) {
                    .work_list => |*wl| {
                        if (wl.activeModal() != .place_picker) return false;
                        wl.setPlaceScope(self.allocator, maybe_slug) catch return false;
                        wl.closePlacePicker();
                        wl.focus = .list;
                        wl.preview_scroll = 0;
                        wl.clearStatusBanner(self.allocator);
                        self.overlay_revision += 1;
                        return true;
                    },
                    else => return false,
                }
            },
            .select_tab => |tab| {
                switch (self.overlay) {
                    .work_list => |*wl| {
                        if (wl.hasModalPrompt()) return false;
                        if (wl.tab == tab and wl.focus == .list) return false;
                        wl.tab = tab;
                        wl.focus = .list;
                        wl.preview_scroll = 0;
                        wl.clearStatusBanner(self.allocator);
                        self.overlay_revision += 1;
                        return true;
                    },
                    else => return false,
                }
            },
            .focus_preview => {
                switch (self.overlay) {
                    .work_list => |*wl| {
                        if (wl.hasModalPrompt() or wl.focus == .preview or ro.preview_viewport_lines == 0) return false;
                        wl.focus = .preview;
                        self.overlay_revision += 1;
                        return true;
                    },
                    else => return false,
                }
            },
            .select_work_index => |idx| {
                switch (self.overlay) {
                    .work_list => |*wl| {
                        if (wl.hasModalPrompt()) return false;
                        const projection = self.work_projection orelse return false;
                        const choices = self.buildCurrentWorkChoices(self.allocator, projection, wl) catch return false;
                        defer self.allocator.free(choices);
                        if (idx >= choices.len) return false;
                        const mark = wl.mark();
                        if (delegation_ui.selectedChoice(choices, mark.*) == idx) {
                            if (wl.focus == .preview) {
                                wl.focus = .list;
                                self.overlay_revision += 1;
                                return true;
                            }
                            const res = self.handleOverlayKey(window, .enter) catch return false;
                            return res.dirty;
                        }
                        mark.select(self.allocator, choices[idx].id) catch return false;
                        wl.focus = .list;
                        wl.preview_scroll = 0;
                        self.overlay_revision += 1;
                        return true;
                    },
                    else => return false,
                }
            },
            .open_job => |id| {
                if (self.overlay == .work_list and self.overlay.work_list.hasModalPrompt()) return false;
                const id_copy = self.allocator.dupe(u8, id) catch return false;
                defer self.allocator.free(id_copy);
                _ = self.openDelegationThread(window, id_copy, null) catch return false;
                return true;
            },
            .start_steer => {
                if (self.overlay == .work_list and self.overlay.work_list.hasModalPrompt()) return false;
                const res = self.handleOverlayKey(window, .{ .char = 's' }) catch return false;
                return res.dirty;
            },
            .start_answer => {
                if (self.overlay == .work_list and self.overlay.work_list.hasModalPrompt()) return false;
                const res = self.handleOverlayKey(window, .{ .char = 'a' }) catch return false;
                return res.dirty;
            },
            .mark_handled => {
                if (self.overlay == .work_list and self.overlay.work_list.hasModalPrompt()) return false;
                const res = self.handleOverlayKey(window, .{ .char = 'd' }) catch return false;
                return res.dirty;
            },
            .pick_choice => |pick| {
                const store = self.delegation_store orelse return false;
                switch (self.overlay) {
                    .work_list => |*wl| {
                        if (wl.hasModalPrompt() or wl.tab == .recent or !ro.allow_quick_pick) return false;
                        const projection = self.work_projection orelse return false;
                        const choices = self.buildCurrentWorkChoices(self.allocator, projection, wl) catch return false;
                        defer self.allocator.free(choices);
                        const selected = delegation_ui.selectedChoice(choices, wl.mark().*) orelse return false;
                        if (!std.meta.eql(choices[selected].guard, pick.guard)) return false;
                        const res = self.submitQuickPickWorkList(store, wl, choices, selected, pick.index) catch return false;
                        return res.dirty;
                    },
                    .none => return false,
                }
            },
        }
    }

    fn buildCurrentWorkChoices(
        self: *const App,
        allocator: std.mem.Allocator,
        projection: assistant_store_mod.WorkProjection,
        wl: *const delegation_ui.WorkListState,
    ) error{OutOfMemory}![]assistant_store_mod.WorkEntry {
        return delegation_ui.buildFilteredWorkChoices(
            allocator,
            projection,
            wl.tab,
            self.work_roots,
            self.spacesContext(),
            wl.place_scope,
            wl.filter_buf.items,
        );
    }

    pub fn handleOverlayScroll(self: *App, window: Window, delta: isize) bool {
        return self.handleOverlayScrollAt(window, delta, null, null);
    }

    pub fn handleOverlayScrollAt(self: *App, window: Window, delta: isize, row: ?usize, col: ?usize) bool {
        if (!self.overlay.isActive() or delta == 0) return false;
        self.prepareOverlay(window) catch return false;
        const ro = self.rendered_overlay orelse return false;

        switch (self.overlay) {
            .none => return false,
            .work_list => |*wl| {
                if (wl.hasModalPrompt()) return false;
                const preview_visible = ro.preview_viewport_lines > 0;
                const target_preview = preview_visible and (if (row != null and col != null)
                    ro.isInPreview(row.?, col.?)
                else
                    (wl.focus == .preview or (ro.total_content_lines <= 1 and ro.preview_total_lines > ro.preview_viewport_lines)));

                if (target_preview) {
                    const max_scroll = ro.preview_total_lines -| ro.preview_viewport_lines;
                    const next = if (delta < 0)
                        wl.preview_scroll -| @as(usize, @intCast(-delta))
                    else
                        @min(wl.preview_scroll + @as(usize, @intCast(delta)), max_scroll);
                    if (next == wl.preview_scroll) return false;
                    wl.preview_scroll = next;
                    self.overlay_revision += 1;
                    return true;
                }

                const projection = self.work_projection orelse return false;
                const choices = self.buildCurrentWorkChoices(self.allocator, projection, wl) catch return false;
                defer self.allocator.free(choices);
                if (choices.len == 0) return false;
                const mark = wl.mark();
                const index = delegation_ui.selectedChoice(choices, mark.*) orelse return false;
                const abs_delta: usize = @intCast(if (delta < 0) -delta else delta);
                const step: usize = if (abs_delta <= 3) 1 else abs_delta;
                const next = if (delta < 0)
                    index -| step
                else
                    @min(index + step, choices.len - 1);
                if (next == index) return false;
                mark.select(self.allocator, choices[next].id) catch return false;
                wl.preview_scroll = 0;
                self.overlay_revision += 1;
                return true;
            },
        }
    }

    fn workDirty(self: *App, mutated: bool) OverlayActionResult {
        self.overlay_revision += 1;
        return .{ .dirty = true, .mutated_store = mutated };
    }

    const AdvanceOutcome = struct {
        advanced_to_obligation: bool = false,
        next_numeric_id: ?u64 = null,
    };

    fn advanceAfterResolution(
        self: *App,
        wl: *delegation_ui.WorkListState,
        old: []const assistant_store_mod.WorkEntry,
        resolved_index: usize,
        prefer_obligation: bool,
    ) error{OutOfMemory}!AdvanceOutcome {
        const allocator = self.allocator;
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();

        const resolved_id = try tmp.dupe(u8, old[resolved_index].id);
        var after_ids: std.ArrayList([]const u8) = .empty;
        for (old[resolved_index + 1 ..]) |entry| {
            try after_ids.ensureUnusedCapacity(tmp, 1);
            after_ids.appendAssumeCapacity(try tmp.dupe(u8, entry.id));
        }
        var before_ids: std.ArrayList([]const u8) = .empty;
        for (old[0..resolved_index]) |entry| {
            try before_ids.ensureUnusedCapacity(tmp, 1);
            before_ids.appendAssumeCapacity(try tmp.dupe(u8, entry.id));
        }

        try self.refreshWorkProjection();
        const projection = self.work_projection orelse return .{};
        const choices = try self.buildCurrentWorkChoices(tmp, projection, wl);
        const mark = wl.mark();
        wl.focus = .list;
        wl.preview_scroll = 0;

        if (prefer_obligation and wl.tab == .now) {
            for (after_ids.items) |id| {
                for (choices) |choice| {
                    if (choice.obligation != null and std.mem.eql(u8, id, choice.id)) {
                        try mark.select(allocator, choice.id);
                        return .{ .advanced_to_obligation = true, .next_numeric_id = choice.numeric_id };
                    }
                }
            }
            for (before_ids.items) |id| {
                for (choices) |choice| {
                    if (choice.obligation != null and std.mem.eql(u8, id, choice.id)) {
                        try mark.select(allocator, choice.id);
                        return .{ .advanced_to_obligation = true, .next_numeric_id = choice.numeric_id };
                    }
                }
            }
            for (choices) |choice| {
                if (choice.obligation != null and !std.mem.eql(u8, resolved_id, choice.id)) {
                    try mark.select(allocator, choice.id);
                    return .{ .advanced_to_obligation = true, .next_numeric_id = choice.numeric_id };
                }
            }
        }

        for (after_ids.items) |id| {
            for (choices) |choice| {
                if (std.mem.eql(u8, id, choice.id)) {
                    try mark.select(allocator, choice.id);
                    return .{ .advanced_to_obligation = choice.obligation != null, .next_numeric_id = choice.numeric_id };
                }
            }
        }
        var prev_i = before_ids.items.len;
        while (prev_i > 0) {
            prev_i -= 1;
            const id = before_ids.items[prev_i];
            for (choices) |choice| {
                if (std.mem.eql(u8, id, choice.id)) {
                    try mark.select(allocator, choice.id);
                    return .{ .advanced_to_obligation = choice.obligation != null, .next_numeric_id = choice.numeric_id };
                }
            }
        }
        if (choices.len != 0) {
            try mark.select(allocator, choices[0].id);
            return .{ .advanced_to_obligation = choices[0].obligation != null, .next_numeric_id = choices[0].numeric_id };
        }
        try mark.select(allocator, null);
        return .{};
    }

    fn submitQuickPickWorkList(
        self: *App,
        store: *assistant_store_mod.Store,
        wl: *delegation_ui.WorkListState,
        choices: []const assistant_store_mod.WorkEntry,
        selected_index: usize,
        choice_index: usize,
    ) error{OutOfMemory}!OverlayActionResult {
        if (wl.tab == .recent or selected_index >= choices.len) return .{};
        const entry = choices[selected_index];
        if (entry.obligation != .answer or !entry.actions.answer or choice_index >= entry.question_choices.len) return .{};
        const allocator = self.allocator;
        const picked_text = try allocator.dupe(u8, entry.question_choices[choice_index]);
        defer allocator.free(picked_text);
        const resolved_num = entry.numeric_id;
        if (self.work_action_bridge) |bridge| {
            const message = bridge.answer(bridge.ctx, allocator, entry.id, entry.guard.rev, picked_text) catch |err| {
                const stale = err == error.StaleWorkTarget or err == error.DelegationUnavailable or err == error.StaleRevision;
                if (stale) try self.refreshWorkProjection();
                try wl.setStatusBanner(allocator, if (stale) "Target changed. Nothing sent. Review updated choices." else "Not sent.");
                return self.workDirty(false);
            };
            defer allocator.free(message);
            const outcome = try self.advanceAfterResolution(wl, choices, selected_index, true);
            if (outcome.advanced_to_obligation) {
                if (outcome.next_numeric_id) |next_num| {
                    const banner = try std.fmt.allocPrint(allocator, "✓ Answered #{d} ({d}) · advanced to #{d}", .{ resolved_num, choice_index + 1, next_num });
                    defer allocator.free(banner);
                    try wl.setStatusBanner(allocator, banner);
                } else {
                    try wl.setStatusBanner(allocator, message);
                }
            } else {
                try wl.setStatusBanner(allocator, if (wl.hasLockedFilterOrScope()) "No more matches need you" else "All caught up");
            }
            return self.workDirty(true);
        }
        const receipt = store.answerDecision(entry.id, entry.guard, picked_text) catch |err| {
            const stale = err == error.StaleWorkTarget or err == error.DelegationUnavailable;
            if (stale) try self.refreshWorkProjection();
            try wl.setStatusBanner(allocator, if (stale) "Target changed. Nothing sent. Review updated choices." else "Not sent.");
            return self.workDirty(false);
        };
        defer receipt.deinit(allocator);
        const outcome = try self.advanceAfterResolution(wl, choices, selected_index, true);
        if (outcome.advanced_to_obligation) {
            const banner = if (outcome.next_numeric_id) |next_num|
                try std.fmt.allocPrint(allocator, "✓ Answered #{d} ({d}) · advanced to #{d}", .{ receipt.numeric_id, choice_index + 1, next_num })
            else
                try std.fmt.allocPrint(allocator, "✓ Answered #{d}", .{receipt.numeric_id});
            defer allocator.free(banner);
            try wl.setStatusBanner(allocator, banner);
        } else {
            try wl.setStatusBanner(allocator, if (wl.hasLockedFilterOrScope()) "No more matches need you" else "All caught up");
        }
        return self.workDirty(true);
    }

    fn buildWorkEntryYankText(allocator: std.mem.Allocator, entry: assistant_store_mod.WorkEntry) error{OutOfMemory}![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const full_ctx = entry.fullContext();
        const primary_src = if (full_ctx.len > 0) full_ctx else entry.title;
        const clean_primary = try assistant_store_mod.sanitizePublicText(allocator, primary_src);
        defer allocator.free(clean_primary);
        try out.appendSlice(allocator, clean_primary);
        if (entry.evidence.len > 0) {
            const clean_ev = try assistant_store_mod.sanitizePublicText(allocator, entry.evidence);
            defer allocator.free(clean_ev);
            if (out.items.len > 0) try out.appendSlice(allocator, "\n\n");
            try out.appendSlice(allocator, clean_ev);
        }
        return out.toOwnedSlice(allocator);
    }

    fn buildTranscriptYankText(allocator: std.mem.Allocator, tr: assistant_store_mod.TranscriptSnapshot, evidence_view: bool) error{OutOfMemory}![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (evidence_view) {
            if (tr.result) |r| {
                for (r.evidence) |reference| {
                    if (out.items.len > 0) try out.append(allocator, '\n');
                    switch (reference) {
                        .git_commit => |commit| try out.print(allocator, "Commit: {s}", .{commit}),
                        .patch => |patch| try out.print(allocator, "Patch: {s} · base {s}", .{ patch.digest, patch.baseCommit }),
                        .artifact => |id| try out.print(allocator, "Artifact: {s}", .{id}),
                    }
                }
            }
            for (tr.events) |ev| {
                if (ev.kind != .evidence and ev.kind != .child_delivered) continue;
                if (out.items.len > 0) try out.append(allocator, '\n');
                try out.appendSlice(allocator, ev.text);
            }
            return out.toOwnedSlice(allocator);
        }

        var last_outcome: ?[]const u8 = null;
        for (tr.events) |ev| {
            if (ev.kind == .outcome or ev.kind == .failed or ev.kind == .question) {
                last_outcome = ev.text;
            }
        }
        if (last_outcome) |text| {
            return assistant_store_mod.sanitizePublicText(allocator, text);
        }
        if (tr.events.len > 0) {
            for (tr.events) |ev| {
                if (out.items.len > 0) try out.append(allocator, '\n');
                const clean = try assistant_store_mod.sanitizePublicText(allocator, ev.text);
                defer allocator.free(clean);
                try out.appendSlice(allocator, clean);
            }
            return out.toOwnedSlice(allocator);
        }
        return assistant_store_mod.sanitizePublicText(allocator, if (tr.goal.len > 0) tr.goal else tr.title);
    }

    fn handleWorkKey(self: *App, window: Window, store: *assistant_store_mod.Store, wl: *delegation_ui.WorkListState, key: OverlayKey) error{OutOfMemory}!OverlayActionResult {
        const allocator = self.allocator;

        if (wl.confirm_cancel_id != null) {
            switch (key) {
                .escape => {
                    wl.clearCancelConfirm(allocator);
                    wl.clearStatusBanner(allocator);
                    return self.workDirty(false);
                },
                .char => |byte| switch (byte) {
                    'n', 'N' => {
                        wl.clearCancelConfirm(allocator);
                        wl.clearStatusBanner(allocator);
                        return self.workDirty(false);
                    },
                    'y', 'Y' => {},
                    else => return .{},
                },
                .enter => {},
                else => return .{},
            }
            if (self.work_projection == null) try self.refreshWorkProjection();
            const projection = self.work_projection orelse {
                wl.clearCancelConfirm(allocator);
                return self.workDirty(false);
            };
            const target_id = try allocator.dupe(u8, wl.confirm_cancel_id.?);
            defer allocator.free(target_id);
            const expected_guard = wl.confirm_cancel_guard.?;
            const choices = try self.buildCurrentWorkChoices(allocator, projection, wl);
            defer allocator.free(choices);

            var found_idx: ?usize = null;
            for (choices, 0..) |entry, idx| {
                if (std.mem.eql(u8, entry.id, target_id)) {
                    found_idx = idx;
                    break;
                }
            }
            wl.clearCancelConfirm(allocator);
            const idx = found_idx orelse {
                try self.refreshWorkProjection();
                try wl.setStatusBanner(allocator, "Target changed. Nothing canceled.");
                return self.workDirty(false);
            };
            const entry = choices[idx];
            if (!std.meta.eql(entry.guard, expected_guard) or !delegation_ui.canCancelWorkEntry(entry)) {
                try self.refreshWorkProjection();
                try wl.setStatusBanner(allocator, "Target changed. Nothing canceled.");
                return self.workDirty(false);
            }
            const is_wake_drop = entry.actions.cancel or entry.actions.drop;
            if (self.work_action_bridge) |bridge| {
                const msg = (if (is_wake_drop and bridge.control_wake != null)
                    bridge.control_wake.?(bridge.ctx, allocator, target_id, .drop)
                else
                    bridge.cancel(bridge.ctx, allocator, target_id)) catch {
                    try self.refreshWorkProjection();
                    try wl.setStatusBanner(allocator, "Could not cancel. Nothing changed.");
                    return self.workDirty(false);
                };
                defer allocator.free(msg);
                _ = try self.advanceAfterResolution(wl, choices, idx, entry.obligation != null);
                try wl.setStatusBanner(allocator, msg);
                return self.workDirty(true);
            }
            if (is_wake_drop) {
                const upd = store.controlWakeUpdate(target_id, expected_guard, .drop, null) catch {
                    try self.refreshWorkProjection();
                    try wl.setStatusBanner(allocator, "Target changed. Nothing canceled.");
                    return self.workDirty(false);
                };
                allocator.free(upd.id);
            } else {
                const canceled_id = store.cancelJob(target_id) catch {
                    try self.refreshWorkProjection();
                    try wl.setStatusBanner(allocator, "Could not cancel. Nothing changed.");
                    return self.workDirty(false);
                };
                allocator.free(canceled_id);
            }
            const had_obligation = entry.obligation != null;
            const outcome = try self.advanceAfterResolution(wl, choices, idx, had_obligation);
            if (had_obligation and !outcome.advanced_to_obligation) {
                try wl.setStatusBanner(allocator, if (wl.hasLockedFilterOrScope()) "No more matches need you" else "All caught up");
            } else {
                const banner = try std.fmt.allocPrint(allocator, "Canceled #{d}", .{entry.numeric_id});
                defer allocator.free(banner);
                try wl.setStatusBanner(allocator, banner);
            }
            return self.workDirty(true);
        }

        if (wl.input_mode != .none) {
            switch (key) {
                .escape => {
                    wl.cancelInput(allocator);
                    wl.clearStatusBanner(allocator);
                    return self.workDirty(false);
                },
                .backspace => return if (delegation_ui.draftBackspace(&wl.input_buf, &wl.input_cursor)) self.workDirty(false) else .{},
                .delete_forward => return if (delegation_ui.draftDeleteForward(&wl.input_buf, &wl.input_cursor)) self.workDirty(false) else .{},
                .delete_word => return if (delegation_ui.draftDeleteWordBackward(&wl.input_buf, &wl.input_cursor)) self.workDirty(false) else .{},
                .kill_line => return if (delegation_ui.draftKillToStart(&wl.input_buf, &wl.input_cursor)) self.workDirty(false) else .{},
                .left => return if (delegation_ui.draftMoveLeft(&wl.input_buf, &wl.input_cursor)) self.workDirty(false) else .{},
                .right => return if (delegation_ui.draftMoveRight(&wl.input_buf, &wl.input_cursor)) self.workDirty(false) else .{},
                .top => return if (delegation_ui.draftMoveHome(&wl.input_cursor)) self.workDirty(false) else .{},
                .bottom => return if (delegation_ui.draftMoveEnd(&wl.input_buf, &wl.input_cursor)) self.workDirty(false) else .{},
                .char => |byte| return if (try delegation_ui.draftInsertByte(allocator, &wl.input_buf, &wl.input_cursor, byte)) self.workDirty(false) else .{},
                .enter => {},
                else => return .{},
            }
            if (wl.stale_input or std.mem.trim(u8, wl.input_buf.items, " \t\r\n").len == 0) return .{};
            if (self.work_projection == null) try self.refreshWorkProjection();
            const projection = self.work_projection orelse return .{};
            const choices = try self.buildCurrentWorkChoices(allocator, projection, wl);
            defer allocator.free(choices);
            const target = wl.target_id.?;
            const guard = wl.guard.?;
            const answering = wl.input_mode == .answer;
            if (self.work_action_bridge) |bridge| {
                const message = (if (answering)
                    bridge.answer(bridge.ctx, allocator, target, guard.rev, wl.input_buf.items)
                else
                    bridge.steer(bridge.ctx, allocator, target, guard.rev, wl.input_buf.items)) catch |err| {
                    wl.stale_input = err == error.StaleWorkTarget or err == error.DelegationUnavailable or err == error.StaleRevision;
                    try wl.setStatusBanner(allocator, if (wl.stale_input) "Target changed. Nothing sent. Esc to reread." else "Not sent. Draft kept.");
                    return self.workDirty(false);
                };
                defer allocator.free(message);
                var cleared = false;
                for (choices, 0..) |entry, index| {
                    if (std.mem.eql(u8, entry.id, target)) {
                        const outcome = try self.advanceAfterResolution(wl, choices, index, answering);
                        cleared = answering and !outcome.advanced_to_obligation;
                        break;
                    }
                }
                if (cleared) {
                    try wl.setStatusBanner(allocator, if (wl.hasLockedFilterOrScope()) "No more matches need you" else "All caught up");
                } else {
                    try wl.setStatusBanner(allocator, message);
                }
                wl.cancelInput(allocator);
                return self.workDirty(true);
            }
            const receipt = (if (answering) store.answerDecision(target, guard, wl.input_buf.items) else store.steerAtRevisionAs(target, guard, wl.input_buf.items, .user)) catch |err| {
                wl.stale_input = err == error.StaleWorkTarget or err == error.DelegationUnavailable;
                try wl.setStatusBanner(allocator, if (wl.stale_input) "Target changed. Nothing sent. Esc to reread." else if (err == error.WorktreeReworkUnsafe) assistant_store_mod.Store.worktree_rework_refusal else "Not sent. Draft kept.");
                return self.workDirty(false);
            };
            defer receipt.deinit(allocator);
            var cleared = false;
            var next_num: ?u64 = null;
            for (choices, 0..) |entry, index| {
                if (std.mem.eql(u8, entry.id, target)) {
                    const outcome = try self.advanceAfterResolution(wl, choices, index, answering);
                    cleared = answering and !outcome.advanced_to_obligation;
                    next_num = outcome.next_numeric_id;
                    break;
                }
            }
            if (cleared) {
                try wl.setStatusBanner(allocator, if (wl.hasLockedFilterOrScope()) "No more matches need you" else "All caught up");
            } else if (answering and next_num != null) {
                const banner = try std.fmt.allocPrint(allocator, "✓ Answered #{d} · advanced to #{d}", .{ receipt.numeric_id, next_num.? });
                defer allocator.free(banner);
                try wl.setStatusBanner(allocator, banner);
            } else {
                const message = try std.fmt.allocPrint(allocator, "{s} #{d}", .{ if (answering) "Answered" else "Steered", receipt.numeric_id });
                defer allocator.free(message);
                try wl.setStatusBanner(allocator, message);
            }
            wl.cancelInput(allocator);
            return self.workDirty(true);
        }

        if (wl.place_picker_active) {
            switch (key) {
                .escape => {
                    wl.closePlacePicker();
                    return self.workDirty(false);
                },
                .backspace => {
                    if (delegation_ui.draftBackspace(&wl.place_query_buf, &wl.place_query_cursor)) {
                        wl.place_selected = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                .delete_forward => {
                    if (delegation_ui.draftDeleteForward(&wl.place_query_buf, &wl.place_query_cursor)) {
                        wl.place_selected = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                .delete_word => {
                    if (delegation_ui.draftDeleteWordBackward(&wl.place_query_buf, &wl.place_query_cursor)) {
                        wl.place_selected = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                .kill_line => {
                    if (delegation_ui.draftKillToStart(&wl.place_query_buf, &wl.place_query_cursor)) {
                        wl.place_selected = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                .left => return if (delegation_ui.draftMoveLeft(&wl.place_query_buf, &wl.place_query_cursor)) self.workDirty(false) else .{},
                .right => return if (delegation_ui.draftMoveRight(&wl.place_query_buf, &wl.place_query_cursor)) self.workDirty(false) else .{},
                .top => return if (delegation_ui.draftMoveHome(&wl.place_query_cursor)) self.workDirty(false) else .{},
                .bottom => return if (delegation_ui.draftMoveEnd(&wl.place_query_buf, &wl.place_query_cursor)) self.workDirty(false) else .{},
                .char => |byte| {
                    if (try delegation_ui.draftInsertByte(allocator, &wl.place_query_buf, &wl.place_query_cursor, byte)) {
                        wl.place_selected = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                .up, .down, .enter => {
                    if (self.work_projection == null) try self.refreshWorkProjection();
                    const projection = self.work_projection orelse return .{};
                    const opts = try delegation_ui.buildPlaceOptions(allocator, projection, self.work_roots, self.spacesContext(), wl.place_query_buf.items);
                    defer allocator.free(opts);
                    if (opts.len == 0) {
                        if (key == .enter) {
                            wl.closePlacePicker();
                            return self.workDirty(false);
                        }
                        return .{};
                    }
                    if (wl.place_selected >= opts.len) wl.place_selected = opts.len - 1;
                    switch (key) {
                        .up => {
                            if (wl.place_selected == 0) return .{};
                            wl.place_selected -= 1;
                            return self.workDirty(false);
                        },
                        .down => {
                            if (wl.place_selected + 1 >= opts.len) return .{};
                            wl.place_selected += 1;
                            return self.workDirty(false);
                        },
                        .enter => {
                            try wl.setPlaceScope(allocator, opts[wl.place_selected].slug);
                            wl.closePlacePicker();
                            wl.focus = .list;
                            wl.preview_scroll = 0;
                            wl.clearStatusBanner(allocator);
                            return self.workDirty(false);
                        },
                        else => unreachable,
                    }
                },
                else => return .{},
            }
        }

        if (wl.filter_active) {
            switch (key) {
                .escape => {
                    wl.clearFilter();
                    wl.preview_scroll = 0;
                    return self.workDirty(false);
                },
                .enter => {
                    wl.filter_active = false;
                    wl.focus = .list;
                    wl.preview_scroll = 0;
                    return self.workDirty(false);
                },
                .backspace => {
                    if (delegation_ui.draftBackspace(&wl.filter_buf, &wl.filter_cursor)) {
                        wl.preview_scroll = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                .delete_forward => {
                    if (delegation_ui.draftDeleteForward(&wl.filter_buf, &wl.filter_cursor)) {
                        wl.preview_scroll = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                .delete_word => {
                    if (delegation_ui.draftDeleteWordBackward(&wl.filter_buf, &wl.filter_cursor)) {
                        wl.preview_scroll = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                .kill_line => {
                    if (delegation_ui.draftKillToStart(&wl.filter_buf, &wl.filter_cursor)) {
                        wl.preview_scroll = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                .left => return if (delegation_ui.draftMoveLeft(&wl.filter_buf, &wl.filter_cursor)) self.workDirty(false) else .{},
                .right => return if (delegation_ui.draftMoveRight(&wl.filter_buf, &wl.filter_cursor)) self.workDirty(false) else .{},
                .top => return if (delegation_ui.draftMoveHome(&wl.filter_cursor)) self.workDirty(false) else .{},
                .bottom => return if (delegation_ui.draftMoveEnd(&wl.filter_buf, &wl.filter_cursor)) self.workDirty(false) else .{},
                .char => |byte| {
                    if (try delegation_ui.draftInsertByte(allocator, &wl.filter_buf, &wl.filter_cursor, byte)) {
                        wl.preview_scroll = 0;
                        return self.workDirty(false);
                    }
                    return .{};
                },
                else => return .{},
            }
        }

        const nav_key: OverlayKey = if (key == .char) switch (key.char) {
            'j' => .down,
            'k' => .up,
            'h' => .left,
            'l' => .right,
            'g' => .top,
            'G' => .bottom,
            else => key,
        } else key;

        switch (nav_key) {
            .escape => {
                if (wl.show_help) {
                    wl.show_help = false;
                    return self.workDirty(false);
                }
                if (wl.filter_buf.items.len > 0) {
                    wl.clearFilter();
                    wl.preview_scroll = 0;
                    return self.workDirty(false);
                }
                if (wl.place_scope != null) {
                    try wl.setPlaceScope(allocator, null);
                    wl.preview_scroll = 0;
                    return self.workDirty(false);
                }
                if (wl.focus == .preview) {
                    wl.focus = .list;
                    return self.workDirty(false);
                }
                return .{ .dirty = self.closeOverlay(window) };
            },
            .left => {
                if (wl.focus == .list) return .{};
                wl.focus = .list;
                return self.workDirty(false);
            },
            .tab, .right => {
                if (nav_key == .tab and wl.focus == .preview) {
                    wl.focus = .list;
                    return self.workDirty(false);
                }
                if (wl.focus == .preview) return .{};
                self.prepareOverlay(window) catch {};
                const ro = self.rendered_overlay orelse return .{};
                if (ro.preview_viewport_lines == 0) return .{};
                const fresh_projection = self.work_projection orelse return .{};
                const nav_choices = try self.buildCurrentWorkChoices(allocator, fresh_projection, wl);
                defer allocator.free(nav_choices);
                if (delegation_ui.selectedChoice(nav_choices, wl.mark().*) == null) return .{};
                wl.focus = .preview;
                return self.workDirty(false);
            },
            .up, .down, .page_up, .page_down, .top, .bottom => {
                self.prepareOverlay(window) catch {};
                const ro_preview_total = if (self.rendered_overlay) |ro| ro.preview_total_lines else 0;
                const ro_preview_viewport = if (self.rendered_overlay) |ro| ro.preview_viewport_lines else 0;
                const ro_list_viewport = if (self.rendered_overlay) |ro| ro.viewport_content_lines else 0;
                const fresh_projection = self.work_projection orelse return .{};
                const nav_choices = try self.buildCurrentWorkChoices(allocator, fresh_projection, wl);
                defer allocator.free(nav_choices);
                const nav_mark = wl.mark();
                const nav_selected = delegation_ui.selectedChoice(nav_choices, nav_mark.*);
                const preview_visible = ro_preview_viewport > 0;
                if (!preview_visible and wl.focus == .preview) {
                    wl.focus = .list;
                }
                const scroll_preview = preview_visible and (wl.focus == .preview or
                    (nav_choices.len <= 1 and ro_preview_total > ro_preview_viewport));

                if (scroll_preview) {
                    const max_scroll = ro_preview_total -| ro_preview_viewport;
                    const page_step = @max(@as(usize, 1), ro_preview_viewport -| 2);
                    const next = switch (nav_key) {
                        .up => wl.preview_scroll -| 1,
                        .down => @min(wl.preview_scroll + 1, max_scroll),
                        .page_up => wl.preview_scroll -| page_step,
                        .page_down => @min(wl.preview_scroll + page_step, max_scroll),
                        .top => 0,
                        .bottom => max_scroll,
                        else => unreachable,
                    };
                    if (next == wl.preview_scroll) return .{};
                    wl.preview_scroll = next;
                    return self.workDirty(false);
                }

                const index = nav_selected orelse return .{};
                const list_page = if (ro_list_viewport > 1) ro_list_viewport - 1 else 5;
                const next = switch (nav_key) {
                    .up => index -| 1,
                    .down => @min(index + 1, nav_choices.len - 1),
                    .page_up => index -| list_page,
                    .page_down => @min(index + list_page, nav_choices.len - 1),
                    .top => 0,
                    .bottom => nav_choices.len - 1,
                    else => unreachable,
                };
                if (index == next) return .{};
                try nav_mark.select(allocator, nav_choices[next].id);
                wl.preview_scroll = 0;
                return self.workDirty(false);
            },
            else => {},
        }

        if (self.work_projection == null) try self.refreshWorkProjection();
        const projection = self.work_projection orelse return .{};
        const choices = try self.buildCurrentWorkChoices(allocator, projection, wl);
        defer allocator.free(choices);
        const mark = wl.mark();
        const selected = delegation_ui.selectedChoice(choices, mark.*);

        switch (key) {
            .enter => {
                const entry = choices[selected orelse return .{}];
                const id_copy = try allocator.dupe(u8, entry.id);
                defer allocator.free(id_copy);
                const anchor = wl.return_anchor;
                _ = try self.openDelegationThreadWithNumericId(window, id_copy, anchor, entry.numeric_id);
                return .{ .dirty = true };
            },
            .char => |byte| switch (byte) {
                'q' => return .{ .dirty = self.closeOverlay(window) },
                '?' => {
                    wl.show_help = !wl.show_help;
                    return self.workDirty(false);
                },
                '/' => {
                    wl.filter_active = true;
                    wl.filter_cursor = wl.filter_buf.items.len;
                    wl.show_help = false;
                    wl.focus = .list;
                    return self.workDirty(false);
                },
                'p' => {
                    wl.place_picker_active = true;
                    wl.place_query_buf.clearRetainingCapacity();
                    wl.place_query_cursor = 0;
                    wl.place_selected = 0;
                    if (wl.place_scope) |scope| {
                        const opts = try delegation_ui.buildPlaceOptions(allocator, projection, self.work_roots, self.spacesContext(), "");
                        defer allocator.free(opts);
                        for (opts, 0..) |opt, idx| {
                            if (opt.slug != null and std.ascii.eqlIgnoreCase(opt.slug.?, scope)) {
                                wl.place_selected = idx;
                                break;
                            }
                        }
                    }
                    wl.show_help = false;
                    wl.focus = .list;
                    return self.workDirty(false);
                },
                '[' => {
                    if (wl.tab == .now) return .{};
                    wl.tab = .now;
                    wl.focus = .list;
                    wl.preview_scroll = 0;
                    wl.clearStatusBanner(allocator);
                    return self.workDirty(false);
                },
                ']' => {
                    if (wl.tab == .recent) return .{};
                    wl.tab = .recent;
                    wl.focus = .list;
                    wl.preview_scroll = 0;
                    wl.clearStatusBanner(allocator);
                    return self.workDirty(false);
                },
                'v' => {
                    const entry = choices[selected orelse return .{}];
                    const id_copy = try allocator.dupe(u8, entry.id);
                    defer allocator.free(id_copy);
                    const anchor = wl.return_anchor;
                    _ = try self.openDelegationThreadWithNumericId(window, id_copy, anchor, entry.numeric_id);
                    return .{ .dirty = true };
                },
                'y' => {
                    const entry = choices[selected orelse return .{}];
                    const yanked = try buildWorkEntryYankText(allocator, entry);
                    defer allocator.free(yanked);
                    if (yanked.len == 0) {
                        try wl.setStatusBanner(allocator, "Nothing to copy.");
                        return self.workDirty(false);
                    }
                    const label = try std.fmt.allocPrint(allocator, "output (#{d})", .{entry.numeric_id});
                    defer allocator.free(label);
                    try self.queueYank(yanked, label);
                    return .{};
                },
                'u' => {
                    if (wl.tab == .recent) return .{};
                    const receipt = self.work_undo orelse return .{};
                    store.undoHandle(receipt, self.work_now_ms) catch {
                        self.clearWorkUndo();
                        try wl.setStatusBanner(allocator, "Nothing restored: Undo expired or the target changed.");
                        return self.workDirty(false);
                    };
                    try mark.select(allocator, receipt.id);
                    wl.preview_scroll = 0;
                    self.clearWorkUndo();
                    try wl.setStatusBanner(allocator, "Restored. No worker restarted.");
                    return self.workDirty(true);
                },
                '1'...'8' => {
                    if (wl.tab == .recent) return .{};
                    if (window.cols < 56 or window.rows < 14) return .{};
                    const index = selected orelse return .{};
                    const choice_index: usize = byte - '1';
                    return self.submitQuickPickWorkList(store, wl, choices, index, choice_index);
                },
                'x' => {
                    if (wl.tab == .recent) return .{};
                    const index = selected orelse return .{};
                    const entry = choices[index];
                    if (!delegation_ui.canCancelWorkEntry(entry)) return .{};
                    try wl.startCancelConfirm(allocator, entry);
                    wl.show_help = false;
                    return self.workDirty(false);
                },
                'a', 's', 'd' => {
                    if (wl.tab == .recent) return .{};
                    const index = selected orelse return .{};
                    const entry = choices[index];
                    if (byte == 'd' and entry.actions.handle) {
                        if (self.work_action_bridge) |bridge| {
                            const message = bridge.done(bridge.ctx, allocator, entry.id, entry.guard.rev) catch |err| {
                                const stale = err == error.StaleWorkTarget or err == error.DelegationUnavailable or err == error.StaleRevision;
                                if (stale) try self.refreshWorkProjection();
                                try wl.setStatusBanner(allocator, if (stale) "Target changed. Nothing changed." else "Could not handle. Nothing changed.");
                                return self.workDirty(false);
                            };
                            defer allocator.free(message);
                            const outcome = try self.advanceAfterResolution(wl, choices, index, true);
                            if (!outcome.advanced_to_obligation) {
                                try wl.setStatusBanner(allocator, if (wl.hasLockedFilterOrScope()) "No more matches need you" else "All caught up");
                            } else {
                                try wl.setStatusBanner(allocator, message);
                            }
                            return self.workDirty(true);
                        }
                        const receipt = store.handleAtRevision(entry.id, entry.guard, self.work_now_ms) catch |err| {
                            const stale = err == error.StaleWorkTarget or err == error.DelegationUnavailable;
                            if (stale) try self.refreshWorkProjection();
                            try wl.setStatusBanner(allocator, if (stale) "Target changed. Nothing changed." else "Could not handle. Nothing changed.");
                            return self.workDirty(false);
                        };
                        self.clearWorkUndo();
                        self.work_undo = receipt;
                        const outcome = try self.advanceAfterResolution(wl, choices, index, true);
                        if (!outcome.advanced_to_obligation) {
                            try wl.setStatusBanner(allocator, if (wl.hasLockedFilterOrScope()) "No more matches need you" else "All caught up");
                        } else {
                            try wl.setStatusBanner(allocator, "Handled. No changes applied.");
                        }
                        return self.workDirty(true);
                    }
                    if ((byte == 'a' and entry.actions.answer) or (byte == 's' and entry.actions.steer)) {
                        wl.cancelInput(allocator);
                        wl.show_help = false;
                        wl.target_id = try allocator.dupe(u8, entry.id);
                        wl.target_label = try self.formatWorkTargetLabel(entry);
                        wl.guard = entry.guard;
                        wl.input_mode = if (byte == 'a') .answer else .steer;
                        try wl.setStatusBanner(allocator, "Enter sends · Esc cancels");
                        return self.workDirty(false);
                    }
                },
                else => {},
            },
            else => {},
        }
        return .{};
    }

    pub fn handleOverlayKey(self: *App, window: Window, key: OverlayKey) error{OutOfMemory}!OverlayActionResult {
        if (!self.overlay.isActive()) return .{};
        const store = self.delegation_store orelse return .{};

        return switch (self.overlay) {
            .none => .{},
            .work_list => |*wl| self.handleWorkKey(window, store, wl, key),
        };
    }

    fn formatWorkTargetLabel(self: *const App, entry: assistant_store_mod.WorkEntry) error{OutOfMemory}![]u8 {
        const scope = delegation_ui.targetScopeLabel(entry.target_root, self.work_roots, self.spacesContext());
        const root = try assistant_store_mod.sanitizePublicText(self.allocator, if (scope.len > 0) scope else "Unknown project");
        defer self.allocator.free(root);
        return std.fmt.allocPrint(self.allocator, "#{d} · {s}", .{ entry.numeric_id, root });
    }

    pub fn openDelegationThread(
        self: *App,
        window: Window,
        id_or_handle: []const u8,
        anchor_override: ?delegation_ui.ChatReturnAnchor,
    ) error{OutOfMemory}!bool {
        return self.openDelegationThreadWithNumericId(window, id_or_handle, anchor_override, null);
    }

    fn openDelegationThreadWithNumericId(
        self: *App,
        window: Window,
        id_or_handle: []const u8,
        anchor_override: ?delegation_ui.ChatReturnAnchor,
        fallback_numeric_id: ?u64,
    ) error{OutOfMemory}!bool {
        const store = self.delegation_store orelse return false;
        const maybe_tr = try store.snapshotTranscript(id_or_handle);
        defer if (maybe_tr) |tr| tr.deinit(self.allocator);

        _ = self.dismissSlashMenu();
        _ = self.clearSelection();
        self.invalidatePendingFilePress();
        if (self.answer_panel.focused or self.answer_panel.pasting) self.leaveAnswer();
        self.composer.abortPaste();

        const canonical_id = if (maybe_tr) |tr| blk: {
            _ = store.markSeen(tr.id) catch {};
            break :blk try self.allocator.dupe(u8, tr.id);
        } else try self.allocator.dupe(u8, id_or_handle);
        errdefer self.allocator.free(canonical_id);

        const resolved_numeric_id: ?u64 = if (maybe_tr) |tr|
            (if (tr.numeric_id != 0) tr.numeric_id else null)
        else if (fallback_numeric_id) |num|
            (if (num != 0) num else null)
        else if (self.work_projection) |projection|
            if (projection.find(canonical_id)) |entry|
                (if (entry.numeric_id != 0) entry.numeric_id else null)
            else
                null
        else
            null;

        if (self.active_thread) |*existing| {
            if (std.mem.eql(u8, existing.delegation_id, canonical_id)) {
                self.allocator.free(canonical_id);
                if (self.overlay.isActive()) {
                    self.overlay.deinit(self.allocator);
                    if (self.rendered_overlay) |ro| {
                        ro.deinit(self.allocator);
                        self.rendered_overlay = null;
                    }
                    self.overlay_revision += 1;
                }
                if (resolved_numeric_id) |num| existing.numeric_id = num;
                self.rail.selected = if (existing.numeric_id != 0) existing.numeric_id else null;
                return maybe_tr != null;
            }
        }

        const anchor = anchor_override orelse if (self.active_thread) |existing|
            existing.return_anchor
        else switch (self.overlay) {
            .work_list => |wl| wl.return_anchor,
            .none => self.captureChatReturnAnchorGeneral(window),
        };

        if (self.overlay.isActive()) {
            self.overlay.deinit(self.allocator);
            if (self.rendered_overlay) |ro| {
                ro.deinit(self.allocator);
                self.rendered_overlay = null;
            }
            self.overlay_revision += 1;
        }

        const initial_scroll: ScrollState = if (maybe_tr) |tr| switch (tr.state) {
            .ready, .failed, .delivery_blocked, .handled => .{ .manual = .{ .top = 0, .target = 0 } },
            else => .auto,
        } else .{ .manual = .{ .top = 0, .target = 0 } };

        const next_rev: u64 = if (self.active_thread) |existing| existing.revision + 1 else 1;
        if (self.active_thread) |*old| old.deinit(self.allocator);
        const numeric_id: u64 = resolved_numeric_id orelse 0;
        self.active_thread = .{
            .delegation_id = canonical_id,
            .numeric_id = numeric_id,
            .scroll = initial_scroll,
            .return_anchor = anchor,
            .revision = next_rev,
        };
        self.rail.selected = if (numeric_id != 0) numeric_id else null;
        self.work_cue_revision += 1;
        try self.prepareLayout(window.cols);
        return maybe_tr != null;
    }

    pub fn closeDelegationThread(self: *App, window: Window) bool {
        var thread = self.active_thread orelse return false;
        const anchor = thread.return_anchor;
        self.invalidatePendingFilePress();
        thread.deinit(self.allocator);
        self.active_thread = null;
        self.rail.selected = null;
        self.work_cue_revision += 1;
        self.restoreChatReturnAnchor(window, anchor);
        return true;
    }

    pub fn pasteThreadDraftText(self: *App, window: Window, text: []const u8) error{OutOfMemory}!bool {
        _ = window;
        const thread = &(self.active_thread orelse return false);
        if (thread.input_mode == .none) return false;
        if (try delegation_ui.draftInsertTextSingleLine(self.allocator, &thread.input_buf, &thread.input_cursor, text)) {
            thread.revision += 1;
            return true;
        }
        return false;
    }

    fn prepareActiveThreadLayout(self: *App, safe_width: usize, prose_measure: ?usize) error{OutOfMemory}!void {
        const thread = &(self.active_thread orelse return);
        const store = self.delegation_store orelse return;
        const store_version = store.currentVersion();
        const needs_entries = thread.needs_rebuild or
            thread.rendered_store_version != store_version or
            thread.rendered_wall_ms != self.work_wall_ms;
        const needs_rows = needs_entries or
            thread.rendered_width != safe_width or
            thread.rendered_prose_measure != prose_measure or
            thread.rendered_color != self.color or
            thread.rendered_tool_display_mode != self.tool_display_mode or
            thread.rendered_rex_file_links != self.rex_file_links_active;
        const needs_header = needs_entries or thread.header_width != safe_width or thread.rendered_color != self.color;

        if (!needs_entries and !needs_rows and !needs_header) return;

        const maybe_tr = try store.snapshotTranscript(thread.delegation_id);
        defer if (maybe_tr) |tr| tr.deinit(self.allocator);
        const work_entry = if (self.work_projection) |projection| projection.find(thread.delegation_id) else null;

        if (needs_entries) {
            try self.rebuildThreadEntries(thread, maybe_tr, work_entry);
            thread.rendered_store_version = store_version;
            thread.rendered_wall_ms = self.work_wall_ms;
            if (maybe_tr) |tr| {
                if (tr.numeric_id != 0) {
                    thread.numeric_id = tr.numeric_id;
                    self.rail.selected = tr.numeric_id;
                }
            } else if (work_entry) |entry| {
                if (entry.numeric_id != 0) {
                    thread.numeric_id = entry.numeric_id;
                    self.rail.selected = entry.numeric_id;
                }
            } else if (thread.numeric_id != 0) {
                self.rail.selected = thread.numeric_id;
            }
        }
        if (needs_header) {
            try self.rebuildThreadHeader(thread, maybe_tr, work_entry, safe_width);
        }
        if (needs_rows) {
            self.invalidatePendingFilePress();
            if (needs_entries or
                thread.rendered_width != safe_width or
                thread.rendered_prose_measure != prose_measure or
                thread.rendered_tool_display_mode != self.tool_display_mode)
            {
                thread.selection = null;
            }
            try self.renderThreadEntries(thread, safe_width, prose_measure);
            thread.rendered_width = safe_width;
            thread.rendered_prose_measure = prose_measure;
            thread.rendered_color = self.color;
            thread.rendered_tool_display_mode = self.tool_display_mode;
            thread.rendered_rex_file_links = self.rex_file_links_active;
        }
        thread.needs_rebuild = false;
    }

    fn rebuildThreadEntries(
        self: *App,
        thread: *DelegationThread,
        maybe_tr: ?assistant_store_mod.TranscriptSnapshot,
        work_entry: ?assistant_store_mod.WorkEntry,
    ) error{OutOfMemory}!void {
        const allocator = self.allocator;
        thread.clearEntries(allocator);
        thread.clearQuestionChoices(allocator);

        const tr = maybe_tr orelse {
            thread.work_read_only = true;
            thread.actions = .{};
            thread.obligation = null;
            try thread.entries.ensureUnusedCapacity(allocator, 1);
            thread.entries.appendAssumeCapacity(.{
                .kind = .literal,
                .text = try allocator.dupe(u8, "Delegation unavailable."),
            });
            return;
        };

        thread.numeric_id = tr.numeric_id;
        const new_title = try assistant_store_mod.sanitizePublicText(allocator, tr.title);
        if (thread.title.len > 0) allocator.free(thread.title);
        thread.title = new_title;
        thread.state = tr.state;
        thread.work_read_only = tr.state == .handled;

        if (work_entry) |entry| {
            thread.guard = entry.guard;
            thread.actions = entry.actions;
            thread.obligation = entry.obligation;
            if (entry.question_choices.len > 0) {
                const choices = try allocator.alloc([]u8, entry.question_choices.len);
                var copied: usize = 0;
                errdefer {
                    for (choices[0..copied]) |c| allocator.free(c);
                    allocator.free(choices);
                }
                for (entry.question_choices, 0..) |opt, idx| {
                    choices[idx] = try assistant_store_mod.sanitizePublicText(allocator, opt);
                    copied += 1;
                }
                thread.question_choices = choices;
            }
        } else {
            thread.guard = .{ .rev = tr.rev, .state = tr.state, .decision_seq = 0 };
            thread.actions = .{};
            thread.obligation = null;
        }

        var has_request_event = false;
        var last_question_idx: ?usize = null;
        for (tr.events, 0..) |ev, idx| {
            if (ev.kind == .request) has_request_event = true;
            if (ev.kind == .question) last_question_idx = idx;
        }
        if (!has_request_event and tr.goal.len > 0) {
            const safe_goal = try assistant_store_mod.sanitizePublicText(allocator, tr.goal);
            try thread.entries.append(allocator, .{ .kind = .user_prose, .text = safe_goal });
        }

        if (tr.workflow.wake) |wake| {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);
            const trigger = wake.trigger;
            if (trigger.watch) |probe| {
                const safe_cmd = try assistant_store_mod.sanitizePublicText(allocator, probe.cmd);
                defer allocator.free(safe_cmd);
                try buf.print(allocator, "**Watching** `{s}`", .{safe_cmd});
            } else if (trigger.barrier) |wait_spec| {
                const joined = try std.mem.join(allocator, ", ", wait_spec.after);
                defer allocator.free(joined);
                const safe_ids = try assistant_store_mod.sanitizePublicText(allocator, joined);
                defer allocator.free(safe_ids);
                try buf.print(allocator, "**Waiting** ({s}): {s}", .{ @tagName(wait_spec.mode), safe_ids });
            } else if (trigger.every_ms) |every_ms| {
                try buf.print(allocator, "**Recurring** (`every {f}`)", .{assistant_store_mod.wakeDuration(every_ms)});
            } else if (trigger.cron) |expr| {
                const safe_expr = try assistant_store_mod.sanitizePublicText(allocator, expr);
                defer allocator.free(safe_expr);
                try buf.print(allocator, "**Recurring** (`cron {s}`)", .{safe_expr});
            } else if (trigger.run_after_ms != null) {
                try buf.appendSlice(allocator, "**Scheduled**");
            }
            if (work_entry) |entry| {
                var sub_arena = std.heap.ArenaAllocator.init(allocator);
                defer sub_arena.deinit();
                if (try side_rail.subtitle(sub_arena.allocator(), entry, self.work_wall_ms)) |sub| {
                    const safe_sub = try assistant_store_mod.sanitizePublicText(sub_arena.allocator(), sub);
                    if (buf.items.len > 0) try buf.appendSlice(allocator, " · ");
                    try buf.appendSlice(allocator, safe_sub);
                }
            }
            if (buf.items.len > 0) {
                try thread.entries.ensureUnusedCapacity(allocator, 1);
                thread.entries.appendAssumeCapacity(.{ .kind = .assistant_prose, .text = try buf.toOwnedSlice(allocator) });
            } else {
                buf.deinit(allocator);
            }
        }

        if (tr.workflow.handoff_packet) |packet| {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);
            try buf.appendSlice(allocator, "### Handoff packet");
            const safe_goal = try assistant_store_mod.sanitizePublicText(allocator, packet.goal);
            defer allocator.free(safe_goal);
            if (safe_goal.len > 0) try buf.print(allocator, "\n\n**Goal:** {s}", .{safe_goal});
            if (packet.context) |ctx| {
                const safe_ctx = try assistant_store_mod.sanitizePublicText(allocator, ctx);
                defer allocator.free(safe_ctx);
                if (safe_ctx.len > 0) try buf.print(allocator, "\n\n**Context:** {s}", .{safe_ctx});
            }
            for (packet.refs) |ref| {
                const safe_ref = try assistant_store_mod.sanitizePublicText(allocator, ref);
                defer allocator.free(safe_ref);
                try buf.print(allocator, "\n- Ref: `{s}`", .{safe_ref});
            }
            if (packet.stop_condition.len > 0) {
                const safe_stop = try assistant_store_mod.sanitizePublicText(allocator, packet.stop_condition);
                defer allocator.free(safe_stop);
                try buf.print(allocator, "\n\n**Stop condition:** {s}", .{safe_stop});
            }
            if (packet.state_file) |sf| {
                const safe_sf = try assistant_store_mod.sanitizePublicText(allocator, sf);
                defer allocator.free(safe_sf);
                try buf.print(allocator, "\n- State file: `{s}`", .{safe_sf});
            }
            try thread.entries.ensureUnusedCapacity(allocator, 1);
            thread.entries.appendAssumeCapacity(.{ .kind = .assistant_prose, .text = try buf.toOwnedSlice(allocator) });
        }

        {
            var lineage: std.ArrayList(u8) = .empty;
            errdefer lineage.deinit(allocator);
            if (tr.parent_id) |parent_id| {
                try lineage.print(allocator, "Parent: [[delegation:{s}]]", .{parent_id});
            }
            if (tr.lineage_root_id) |root_id| {
                const same_as_parent = if (tr.parent_id) |pid| std.mem.eql(u8, pid, root_id) else false;
                if (!same_as_parent and !std.mem.eql(u8, root_id, tr.id)) {
                    if (lineage.items.len > 0) try lineage.appendSlice(allocator, " · ");
                    try lineage.print(allocator, "Root: [[delegation:{s}]]", .{root_id});
                }
            }
            if (self.work_projection) |projection| {
                var child_count: usize = 0;
                for (projection.entries) |entry| {
                    if (entry.parent_id) |pid| {
                        if (std.mem.eql(u8, pid, tr.id)) {
                            if (child_count == 0) {
                                if (lineage.items.len > 0) try lineage.appendSlice(allocator, " · ");
                                try lineage.appendSlice(allocator, "Children: ");
                            } else {
                                try lineage.appendSlice(allocator, ", ");
                            }
                            try lineage.print(allocator, "[[delegation:{s}]]", .{entry.id});
                            child_count += 1;
                        }
                    }
                }
            }
            if (lineage.items.len > 0) {
                try thread.entries.ensureUnusedCapacity(allocator, 1);
                thread.entries.appendAssumeCapacity(.{ .kind = .assistant_prose, .text = try lineage.toOwnedSlice(allocator) });
            } else {
                lineage.deinit(allocator);
            }
        }

        var last_progress_text: ?[]const u8 = null;
        for (tr.events, 0..) |ev, ev_idx| {
            const clean = try assistant_store_mod.sanitizePublicText(allocator, ev.text);
            errdefer allocator.free(clean);
            switch (ev.kind) {
                .request => {
                    try thread.entries.append(allocator, .{ .kind = .user_prose, .text = clean });
                },
                .steer_sent => {
                    defer allocator.free(clean);
                    const text = try std.fmt.allocPrint(allocator, "Steer: {s}", .{clean});
                    try thread.entries.append(allocator, .{ .kind = .user_prose, .text = text });
                },
                .answer => {
                    defer allocator.free(clean);
                    const text = try std.fmt.allocPrint(allocator, "Answer: {s}", .{clean});
                    try thread.entries.append(allocator, .{ .kind = .user_prose, .text = text });
                },
                .progress => {
                    last_progress_text = ev.text;
                    if (try parseProgressToolCard(allocator, clean, false)) |card| {
                        allocator.free(clean);
                        var owned_card = card;
                        errdefer owned_card.deinit(allocator);
                        const summary = try owned_card.plainSummary(allocator);
                        try thread.entries.append(allocator, .{
                            .kind = .tool_card,
                            .text = summary,
                            .tool_card = owned_card,
                        });
                    } else if (clean.len > 0) {
                        try thread.entries.append(allocator, .{ .kind = .assistant_prose, .text = clean });
                    } else {
                        allocator.free(clean);
                    }
                },
                .question => {
                    defer allocator.free(clean);
                    const text = try std.fmt.allocPrint(allocator, "**Needs you**\n\n{s}", .{clean});
                    try thread.entries.append(allocator, .{ .kind = .assistant_prose, .text = text });
                    const is_active_q = last_question_idx != null and ev_idx == last_question_idx.? and thread.actions.answer and thread.question_choices.len > 0;
                    if (is_active_q) {
                        thread.choice_entry_start = thread.entries.items.len;
                        for (thread.question_choices, 0..) |choice, idx| {
                            const line = try std.fmt.allocPrint(allocator, "  [{d}] {s}", .{ idx + 1, choice });
                            try thread.entries.append(allocator, .{ .kind = .literal, .text = line });
                        }
                    } else if (ev.choices.len > 0) {
                        for (ev.choices, 0..) |choice, idx| {
                            const safe_choice = try assistant_store_mod.sanitizePublicText(allocator, choice);
                            defer allocator.free(safe_choice);
                            const line = try std.fmt.allocPrint(allocator, "  {d}. {s}", .{ idx + 1, safe_choice });
                            try thread.entries.append(allocator, .{ .kind = .literal, .text = line });
                        }
                    }
                },
                .outcome, .reported, .child_delivered, .evidence => {
                    if (clean.len > 0) {
                        try thread.entries.append(allocator, .{ .kind = .assistant_prose, .text = clean });
                    } else {
                        allocator.free(clean);
                    }
                },
                .failed => {
                    defer allocator.free(clean);
                    const text = try std.fmt.allocPrint(allocator, "**Failed:** {s}", .{clean});
                    try thread.entries.append(allocator, .{ .kind = .assistant_prose, .text = text });
                },
                .wake_probe => {
                    defer allocator.free(clean);
                    const text = if (ev.workflow) |wf| switch (wf) {
                        .wake_probe => |probe| try std.fmt.allocPrint(allocator, "Wake probe #{d} · exit {?d}{s}", .{
                            probe.probe_count,
                            probe.exit_code,
                            if (probe.timed_out) " · timed out" else "",
                        }),
                        else => try std.fmt.allocPrint(allocator, "{s}: {s}", .{ ev.kind.label(), clean }),
                    } else try std.fmt.allocPrint(allocator, "{s}: {s}", .{ ev.kind.label(), clean });
                    try thread.entries.append(allocator, .{ .kind = .turn_summary, .text = text });
                },
                else => {
                    defer allocator.free(clean);
                    const text = if (clean.len > 0)
                        try std.fmt.allocPrint(allocator, "{s} · {s}", .{ ev.kind.label(), clean })
                    else
                        try allocator.dupe(u8, ev.kind.label());
                    try thread.entries.append(allocator, .{ .kind = .turn_summary, .text = text });
                },
            }
        }

        if (tr.state == .running and tr.last_progress.len > 0 and (last_progress_text == null or !std.mem.eql(u8, last_progress_text.?, tr.last_progress))) {
            const clean = try assistant_store_mod.sanitizePublicText(allocator, tr.last_progress);
            errdefer allocator.free(clean);
            if (try parseProgressToolCard(allocator, clean, true)) |card| {
                allocator.free(clean);
                var owned_card = card;
                errdefer owned_card.deinit(allocator);
                const summary = try owned_card.plainSummary(allocator);
                try thread.entries.append(allocator, .{
                    .kind = .tool_card,
                    .text = summary,
                    .tool_card = owned_card,
                });
            } else if (clean.len > 0) {
                try thread.entries.append(allocator, .{ .kind = .turn_summary, .text = clean });
            } else {
                allocator.free(clean);
            }
        }

        if (tr.result) |res| {
            if (res.evidence.len > 0) {
                var buf: std.ArrayList(u8) = .empty;
                errdefer buf.deinit(allocator);
                try buf.print(allocator, "### Evidence (rev {d} · gen {d})", .{ res.rev, res.generation });
                for (res.evidence) |reference| {
                    switch (reference) {
                        .git_commit => |commit| try buf.print(allocator, "\n- Commit: `{s}`", .{commit}),
                        .patch => |patch| try buf.print(allocator, "\n- Patch: `{s}` (base `{s}`)", .{ patch.digest, patch.baseCommit }),
                        .artifact => |id| try buf.print(allocator, "\n- Artifact: `{s}`", .{id}),
                    }
                }
                try thread.entries.ensureUnusedCapacity(allocator, 1);
                thread.entries.appendAssumeCapacity(.{ .kind = .assistant_prose, .text = try buf.toOwnedSlice(allocator) });
            }
        }

        if (thread.entries.items.len == 0) {
            try thread.entries.ensureUnusedCapacity(allocator, 1);
            thread.entries.appendAssumeCapacity(.{
                .kind = .literal,
                .text = try allocator.dupe(u8, "No transcript events yet."),
            });
        }
    }

    fn parseProgressToolCard(allocator: std.mem.Allocator, text: []const u8, running: bool) error{OutOfMemory}!?ToolCard {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const tool_name: []const u8, const rest_start: usize = if (std.mem.startsWith(u8, trimmed, "λ "))
            .{ "codemode", "λ ".len }
        else if (std.mem.startsWith(u8, trimmed, "$ "))
            .{ "bash", "$ ".len }
        else if (std.mem.startsWith(u8, trimmed, "? "))
            .{ "recall", "? ".len }
        else if (std.mem.startsWith(u8, trimmed, "◇ "))
            .{ "mcp", "◇ ".len }
        else
            return null;

        var body = std.mem.trim(u8, trimmed[rest_start..], " \t");
        if (body.len == 0) return null;

        var state: ToolState = if (running) .running else .success;
        var exit_code: ?i32 = null;
        var elapsed_ms: u64 = 0;
        var detail: []const u8 = "";

        if (!running and std.mem.endsWith(u8, body, ")")) {
            if (std.mem.lastIndexOf(u8, body, " (")) |open_idx| {
                const meta = body[open_idx + 2 .. body.len - 1];
                if (std.mem.startsWith(u8, meta, "exit ") or std.mem.startsWith(u8, meta, "ok · ") or std.mem.startsWith(u8, meta, "failed · ")) {
                    body = std.mem.trimEnd(u8, body[0..open_idx], " \t");
                    detail = meta;
                    if (std.mem.startsWith(u8, meta, "failed")) {
                        state = .failed;
                    } else if (std.mem.startsWith(u8, meta, "exit ")) {
                        const after_exit = meta["exit ".len..];
                        const code_end = std.mem.indexOfAny(u8, after_exit, " ·") orelse after_exit.len;
                        if (std.fmt.parseInt(i32, after_exit[0..code_end], 10)) |rc| {
                            exit_code = rc;
                            if (rc != 0) state = .failed;
                        } else |_| {}
                    }
                    if (std.mem.lastIndexOf(u8, meta, "· ")) |dot_idx| {
                        const dur = std.mem.trim(u8, meta[dot_idx + "· ".len ..], " \t");
                        if (std.mem.endsWith(u8, dur, "ms")) {
                            elapsed_ms = std.fmt.parseInt(u64, dur[0 .. dur.len - 2], 10) catch 0;
                        }
                    }
                }
            }
        }

        const owned_name = try allocator.dupe(u8, tool_name);
        errdefer allocator.free(owned_name);
        const owned_reasoning = try allocator.dupe(u8, if (std.mem.eql(u8, tool_name, "codemode")) body else "");
        errdefer allocator.free(owned_reasoning);
        const owned_command = try allocator.dupe(u8, body);
        errdefer allocator.free(owned_command);
        const owned_output = try allocator.dupe(u8, detail);
        return .{
            .tool_name = owned_name,
            .reasoning = owned_reasoning,
            .command = owned_command,
            .output = owned_output,
            .state = state,
            .exit_code = exit_code,
            .elapsed_ms = elapsed_ms,
        };
    }

    fn renderThreadEntries(self: *App, thread: *DelegationThread, safe_width: usize, prose_measure: ?usize) error{OutOfMemory}!void {
        thread.clearRenderedRows(self.allocator);

        var entry_index: usize = 0;
        while (entry_index < thread.entries.items.len) : (entry_index += 1) {
            const entry = &thread.entries.items[entry_index];
            if (self.tool_display_mode.isFolded()) {
                if (self.findFoldableToolRun(thread.entries.items, entry_index)) |run| {
                    const prev_is_tool = thread.rendered_rows.items.len > 0 and blk: {
                        const last_entry_idx = thread.rendered_rows.items[thread.rendered_rows.items.len - 1].entry_index orelse break :blk false;
                        break :blk thread.entries.items[last_entry_idx].isTool();
                    };
                    if (thread.rendered_rows.items.len > 0 and !prev_is_tool) {
                        try thread.rendered_rows.ensureUnusedCapacity(self.allocator, 1);
                        const empty_text = try self.allocator.dupe(u8, "");
                        errdefer self.allocator.free(empty_text);
                        const empty_plain = try self.allocator.dupe(u8, "");
                        thread.rendered_rows.appendAssumeCapacity(.{
                            .text = empty_text,
                            .plain = empty_plain,
                            .entry_index = null,
                        });
                    }
                    const fold_rows = try self.formatFoldedToolGroupRows(run, safe_width);
                    defer codeshape.freeRows(self.allocator, fold_rows);
                    for (fold_rows) |row| {
                        const plain = try codeshape.stripAnsi(self.allocator, row);
                        errdefer self.allocator.free(plain);
                        const owned = try self.allocator.dupe(u8, row);
                        errdefer self.allocator.free(owned);
                        try thread.rendered_rows.append(self.allocator, .{
                            .text = owned,
                            .plain = plain,
                            .entry_index = entry_index,
                        });
                    }
                    entry_index = run.last_idx;
                    continue;
                }
            }
            const prev_is_tool = thread.rendered_rows.items.len > 0 and blk: {
                const last_entry_idx = thread.rendered_rows.items[thread.rendered_rows.items.len - 1].entry_index orelse break :blk false;
                break :blk thread.entries.items[last_entry_idx].isTool();
            };
            const is_choice_row = if (thread.choice_entry_start) |start|
                entry_index >= start and entry_index < start + thread.question_choices.len
            else
                false;
            const prev_is_choice = if (thread.choice_entry_start) |start|
                entry_index > start and entry_index <= start + thread.question_choices.len
            else
                false;
            const tight = (prev_is_tool and entry.isTool()) or (prev_is_choice and is_choice_row);
            if (thread.rendered_rows.items.len > 0 and !tight) {
                try thread.rendered_rows.ensureUnusedCapacity(self.allocator, 1);
                const empty_text = try self.allocator.dupe(u8, "");
                errdefer self.allocator.free(empty_text);
                const empty_plain = try self.allocator.dupe(u8, "");
                thread.rendered_rows.appendAssumeCapacity(.{
                    .text = empty_text,
                    .plain = empty_plain,
                    .entry_index = null,
                });
            }

            var maybe_prep: ?delegation_ui.PreprocessedProse = null;
            defer if (maybe_prep) |p| p.deinit(self.allocator);

            const base_rows = switch (entry.kind) {
                .user_prose => try self.formatUserWithImages(entry, safe_width),
                .assistant_prose => if (std.mem.indexOf(u8, entry.text, "[[delegation:") != null) blk: {
                    maybe_prep = try delegation_ui.preprocessAssistantProse(self.allocator, entry.text, self.delegation_store, @min(safe_width, prose_measure orelse safe_width));
                    break :blk try codeshape.formatProseStyled(self.allocator, maybe_prep.?.text, safe_width, .{
                        .color = self.color,
                        .layout = self.layout_mode,
                        .prose_measure = prose_measure,
                    });
                } else try codeshape.formatProseStyled(self.allocator, entry.text, safe_width, .{
                    .color = self.color,
                    .layout = self.layout_mode,
                    .prose_measure = prose_measure,
                }),
                .tool_card => try tool_card_mod.renderCardMut(
                    self.allocator,
                    &entry.tool_card.?,
                    safe_width,
                    self.color,
                    self.tool_display_mode.isExpanded(),
                    self.tool_clock_ms,
                    self.tool_reasoning_mode,
                    self.tool_reasoning_lines,
                ),
                .turn_summary => try self.formatTurnSummaryEntry(entry.text, safe_width),
                else => try codeshape.formatLiteral(self.allocator, entry.text, safe_width),
            };
            defer codeshape.freeRows(self.allocator, base_rows);

            const composed = try annotations_mod.composeEntryWithAnnotations(
                self.allocator,
                base_rows,
                &.{},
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

            if ((entry.kind == .assistant_prose or entry.kind == .user_prose) and !self.saw_file_uri) {
                if (rex_mod.containsIgnoreCase(entry.text, "file://")) {
                    self.saw_file_uri = true;
                }
            }

            try thread.rendered_rows.ensureUnusedCapacity(self.allocator, composed.len);
            const process_rex_files = self.rex_file_links_active and
                self.rex_io != null and
                self.rex_workspace_root != null and
                (entry.kind == .assistant_prose or entry.kind == .user_prose);
            var rex_state: RexFileRowState = .{};
            defer rex_state.deinit(self.allocator);

            if (maybe_prep) |prep| {
                var active_occ: ?usize = null;
                var next_occ: usize = 0;
                var active_unavail = false;
                for (composed) |row| {
                    const row_idx = thread.rendered_rows.items.len;
                    var fin = try delegation_ui.finalizeLinkRow(
                        self.allocator,
                        row.text,
                        row.plain,
                        entry_index,
                        row_idx,
                        prep.occurrences,
                        &active_occ,
                        &next_occ,
                        &active_unavail,
                        null,
                        self.color,
                        &thread.rendered_links,
                    );
                    self.allocator.free(row.text);
                    self.allocator.free(row.plain);
                    if (process_rex_files) {
                        const rewritten = try self.processRexFileLinksRow(
                            fin.text,
                            entry_index,
                            row_idx,
                            &rex_state,
                            &thread.rendered_file_links,
                            null,
                        );
                        self.allocator.free(fin.text);
                        fin.text = rewritten;
                    }
                    thread.rendered_rows.appendAssumeCapacity(.{
                        .text = fin.text,
                        .plain = fin.plain,
                        .entry_index = entry_index,
                    });
                }
            } else {
                for (composed) |row| {
                    const row_idx = thread.rendered_rows.items.len;
                    var final_text = row.text;
                    if (is_choice_row) {
                        const choice_idx = entry_index - thread.choice_entry_start.?;
                        const cols = displayWidth(row.plain);
                        if (cols > 2) {
                            try thread.choice_hits.append(self.allocator, .{
                                .rendered_row = row_idx,
                                .start_col = 2,
                                .end_col = cols,
                                .choice_index = choice_idx,
                            });
                        }
                        if (self.color) {
                            const styled = try std.mem.concat(self.allocator, u8, &.{ codeshape.palette.entity, row.text, ansi_reset });
                            self.allocator.free(row.text);
                            final_text = styled;
                        }
                    } else if (process_rex_files) {
                        const rewritten = try self.processRexFileLinksRow(
                            final_text,
                            entry_index,
                            row_idx,
                            &rex_state,
                            &thread.rendered_file_links,
                            null,
                        );
                        self.allocator.free(final_text);
                        final_text = rewritten;
                    }
                    thread.rendered_rows.appendAssumeCapacity(.{
                        .text = final_text,
                        .plain = row.plain,
                        .entry_index = entry_index,
                    });
                }
            }
            self.allocator.free(composed);
        }
    }

    fn formatThreadBoundary(
        self: *const App,
        allocator: std.mem.Allocator,
        tr: assistant_store_mod.TranscriptSnapshot,
    ) error{OutOfMemory}![]u8 {
        const boundary_part = switch (tr.boundary.kind) {
            .remote => if (tr.boundary.profile) |profile|
                try std.fmt.allocPrint(allocator, "remote:{s}", .{profile})
            else
                try allocator.dupe(u8, "remote"),
            .container => if (tr.boundary.profile) |profile|
                try std.fmt.allocPrint(allocator, "container:{s}", .{profile})
            else
                try allocator.dupe(u8, "container"),
            .worktree, .shared, .readonly => try std.fmt.allocPrint(allocator, "{s} · {s}", .{
                if (tr.location == .remote) "remote" else "local",
                tr.boundary.kind.name(),
            }),
        };
        defer allocator.free(boundary_part);

        const target = tr.target orelse return allocator.dupe(u8, boundary_part);
        const spaces = self.spacesContext();
        const raw_space = if (delegation_ui.isAssistantDirTarget(target.repo, spaces))
            "assistant"
        else if (spaces.catalog.findByPath(target.repo)) |place|
            place.slug
        else blk: {
            const base = std.fs.path.basename(target.repo);
            break :blk if (base.len > 0) base else target.repo;
        };
        const safe_space = try assistant_store_mod.sanitizePublicText(allocator, raw_space);
        defer allocator.free(safe_space);
        std.mem.replaceScalar(u8, safe_space, '\n', ' ');
        if (safe_space.len == 0) return allocator.dupe(u8, boundary_part);
        return std.fmt.allocPrint(allocator, "{s} · {s}", .{ boundary_part, safe_space });
    }

    fn formatThreadStatus(
        self: *const App,
        allocator: std.mem.Allocator,
        tr: assistant_store_mod.TranscriptSnapshot,
        work_entry: ?assistant_store_mod.WorkEntry,
    ) error{OutOfMemory}![]const u8 {
        if (work_entry) |entry| {
            if (entry.overdue_ms != null) {
                if (try side_rail.subtitle(allocator, entry, self.work_wall_ms)) |sub| return sub;
                return allocator.dupe(u8, "Overdue");
            }
            if (tr.state == .scheduled) {
                if (tr.workflow.wake) |wake| {
                    const kind_label = if (wake.trigger.watch != null)
                        "Watching"
                    else if (wake.trigger.barrier != null)
                        "Waiting"
                    else if (wake.trigger.isRecurring())
                        "Recurring"
                    else
                        "Scheduled";
                    if (try side_rail.subtitle(allocator, entry, self.work_wall_ms)) |sub| {
                        if (std.mem.startsWith(u8, sub, kind_label)) return allocator.dupe(u8, sub);
                        return std.fmt.allocPrint(allocator, "{s} · {s}", .{ kind_label, sub });
                    }
                    return allocator.dupe(u8, kind_label);
                }
            }
        }
        return allocator.dupe(u8, switch (tr.state) {
            .running => "Running",
            .queued => "Queued",
            .waiting => "Waiting",
            .scheduled => "Scheduled",
            .needs_you => "Needs you",
            .ready => "Ready",
            .paused => "Paused",
            .contact_lost => "Contact lost",
            .failed => "Failed",
            .delivery_blocked => "Delivery blocked",
            .handled => "Handled",
        });
    }

    const HeaderChip = struct {
        label: []const u8,
        style: []const u8,
        action: ThreadAction,
    };

    fn rebuildThreadHeader(
        self: *App,
        thread: *DelegationThread,
        maybe_tr: ?assistant_store_mod.TranscriptSnapshot,
        work_entry: ?assistant_store_mod.WorkEntry,
        safe_width: usize,
    ) error{OutOfMemory}!void {
        const allocator = self.allocator;
        thread.clearHeader(allocator);
        thread.header_width = safe_width;
        const cols = @max(safe_width, 1);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const tmp = arena.allocator();

        {
            var r0: std.ArrayList(u8) = .empty;
            errdefer r0.deinit(allocator);
            const back_label = "← Main chat";
            const back_cols = displayWidth(back_label);
            try r0.append(allocator, ' ');
            const back_clip = try delegation_ui.truncateToCols(tmp, back_label, cols -| 1);
            if (self.color) try r0.appendSlice(allocator, codeshape.palette.entity ++ codeshape.palette.bold);
            try r0.appendSlice(allocator, back_clip);
            if (self.color) try r0.appendSlice(allocator, ansi_reset);
            try thread.header_hits.append(allocator, .{
                .row = 0,
                .start_col = 0,
                .end_col = @min(1 + back_cols, cols),
                .action = .back,
            });
            var used = 1 + displayWidth(back_clip);

            if (maybe_tr) |tr| {
                if (used + 4 < cols) {
                    if (self.color) try r0.appendSlice(allocator, codeshape.palette.guide);
                    try r0.appendSlice(allocator, " · ");
                    if (self.color) try r0.appendSlice(allocator, ansi_reset);
                    used += 3;

                    const glyph = if (work_entry) |entry| side_rail.glyph(entry) else delegation_ui.stateGlyph(tr.state);
                    const id_title = if (thread.title.len > 0)
                        try std.fmt.allocPrint(tmp, "{s} #{d} · {s}", .{ glyph, tr.numeric_id, thread.title })
                    else
                        try std.fmt.allocPrint(tmp, "{s} #{d}", .{ glyph, tr.numeric_id });
                    const clipped = try delegation_ui.truncateToCols(tmp, id_title, cols -| used);
                    if (self.color) try r0.appendSlice(allocator, codeshape.palette.bold);
                    try r0.appendSlice(allocator, clipped);
                    if (self.color) try r0.appendSlice(allocator, ansi_reset);
                }
            } else if (used + 4 < cols) {
                const msg = try delegation_ui.truncateToCols(tmp, " · Delegation unavailable", cols -| used);
                if (self.color) try r0.appendSlice(allocator, codeshape.palette.muted);
                try r0.appendSlice(allocator, msg);
                if (self.color) try r0.appendSlice(allocator, ansi_reset);
            }
            thread.header_rows[0] = try r0.toOwnedSlice(allocator);
        }

        var chips: [5]HeaderChip = undefined;
        var chip_count: usize = 0;
        if (maybe_tr != null and !thread.work_read_only) {
            if (thread.obligation == .answer and thread.actions.answer) {
                if (thread.question_choices.len == 2) {
                    const c0 = try std.fmt.allocPrint(tmp, "[1] {s}", .{try delegation_ui.truncateToCols(tmp, thread.question_choices[0], 14)});
                    const c1 = try std.fmt.allocPrint(tmp, "[2] {s}", .{try delegation_ui.truncateToCols(tmp, thread.question_choices[1], 14)});
                    chips[chip_count] = .{ .label = c0, .style = codeshape.palette.string, .action = .pick_choice_0 };
                    chip_count += 1;
                    chips[chip_count] = .{ .label = c1, .style = codeshape.palette.number, .action = .pick_choice_1 };
                    chip_count += 1;
                }
                chips[chip_count] = .{ .label = "[a] Answer", .style = codeshape.palette.entity, .action = .answer };
                chip_count += 1;
                chips[chip_count] = .{ .label = "[c] Cancel", .style = codeshape.palette.negation, .action = .cancel };
                chip_count += 1;
            } else if (thread.actions.run_now) {
                chips[chip_count] = .{ .label = "[r] Run now", .style = codeshape.palette.string, .action = .run_now };
                chip_count += 1;
                if (thread.actions.snooze) {
                    chips[chip_count] = .{ .label = "[z] Snooze", .style = codeshape.palette.number, .action = .snooze };
                    chip_count += 1;
                }
                if (thread.actions.steer) {
                    chips[chip_count] = .{ .label = "[s] Steer", .style = codeshape.palette.entity, .action = .steer };
                    chip_count += 1;
                }
                if (thread.actions.drop) {
                    chips[chip_count] = .{ .label = "[c] Drop", .style = codeshape.palette.negation, .action = .drop };
                    chip_count += 1;
                } else if (thread.actions.cancel) {
                    chips[chip_count] = .{ .label = "[c] Cancel", .style = codeshape.palette.negation, .action = .cancel };
                    chip_count += 1;
                }
            } else if (thread.state == .running or thread.state == .queued or thread.state == .waiting) {
                if (thread.actions.steer) {
                    chips[chip_count] = .{ .label = "[s] Steer", .style = codeshape.palette.entity, .action = .steer };
                    chip_count += 1;
                }
                chips[chip_count] = .{ .label = "[c] Cancel", .style = codeshape.palette.negation, .action = .cancel };
                chip_count += 1;
            } else if (thread.state == .ready) {
                if (thread.actions.handle) {
                    chips[chip_count] = .{ .label = "[d] Done", .style = codeshape.palette.string, .action = .done };
                    chip_count += 1;
                }
                if (thread.actions.steer) {
                    chips[chip_count] = .{ .label = "[s] Steer", .style = codeshape.palette.entity, .action = .steer };
                    chip_count += 1;
                }
            } else if (thread.state.isFailure() or thread.state == .paused or thread.state == .contact_lost) {
                if (thread.actions.handle) {
                    chips[chip_count] = .{ .label = "[d] Done", .style = codeshape.palette.string, .action = .done };
                    chip_count += 1;
                }
                if (thread.actions.steer) {
                    chips[chip_count] = .{ .label = "[s] Steer", .style = codeshape.palette.entity, .action = .steer };
                    chip_count += 1;
                }
                if (thread.state == .paused or thread.state == .contact_lost) {
                    chips[chip_count] = .{ .label = "[c] Cancel", .style = codeshape.palette.negation, .action = .cancel };
                    chip_count += 1;
                }
            }
        }

        const meta_text: []const u8 = if (maybe_tr) |tr| blk: {
            const st = try self.formatThreadStatus(tmp, tr, work_entry);
            const boundary = try self.formatThreadBoundary(tmp, tr);
            var mt_buf: [128]u8 = undefined;
            const mt = delegation_ui.formatModelThinking(&mt_buf, tr.model_name, tr.reasoning_effort);
            if (mt.len > 0) {
                break :blk try std.fmt.allocPrint(tmp, "{s} · {s} · {s}", .{ st, boundary, mt });
            }
            break :blk try std.fmt.allocPrint(tmp, "{s} · {s}", .{ st, boundary });
        } else "Unavailable";

        var chips_width: usize = 0;
        for (chips[0..chip_count], 0..) |chip, idx| {
            if (idx > 0) chips_width += 2;
            chips_width += displayWidth(chip.label);
        }

        const meta_cols = 2 + displayWidth(meta_text);
        const inline_chips = chip_count > 0 and meta_cols + 2 + chips_width <= cols;

        {
            var r1: std.ArrayList(u8) = .empty;
            errdefer r1.deinit(allocator);
            try r1.appendSlice(allocator, "  ");
            const meta_budget = if (inline_chips) cols -| (chips_width + 4) else cols -| 2;
            const clipped_meta = try delegation_ui.truncateToCols(tmp, meta_text, meta_budget);
            if (self.color) try r1.appendSlice(allocator, codeshape.palette.muted);
            try r1.appendSlice(allocator, clipped_meta);
            if (self.color) try r1.appendSlice(allocator, ansi_reset);
            var col_cursor = 2 + displayWidth(clipped_meta);

            if (inline_chips) {
                const start_x = cols -| chips_width;
                if (start_x > col_cursor) {
                    try r1.appendNTimes(allocator, ' ', start_x - col_cursor);
                    col_cursor = start_x;
                }
                for (chips[0..chip_count], 0..) |chip, idx| {
                    if (idx > 0) {
                        try r1.appendSlice(allocator, "  ");
                        col_cursor += 2;
                    }
                    const w = displayWidth(chip.label);
                    if (self.color) try r1.appendSlice(allocator, chip.style);
                    try r1.appendSlice(allocator, chip.label);
                    if (self.color) try r1.appendSlice(allocator, ansi_reset);
                    try thread.header_hits.append(allocator, .{
                        .row = 1,
                        .start_col = col_cursor,
                        .end_col = @min(col_cursor + w, cols),
                        .action = chip.action,
                    });
                    col_cursor += w;
                }
            }
            thread.header_rows[1] = try r1.toOwnedSlice(allocator);
        }

        var next_row: usize = 2;
        if (chip_count > 0 and !inline_chips) {
            var r2: std.ArrayList(u8) = .empty;
            errdefer r2.deinit(allocator);
            try r2.appendSlice(allocator, "  ");
            var col_cursor: usize = 2;
            for (chips[0..chip_count], 0..) |chip, idx| {
                if (idx > 0) {
                    if (col_cursor + 2 >= cols) break;
                    try r2.appendSlice(allocator, "  ");
                    col_cursor += 2;
                }
                const rem = cols -| col_cursor;
                if (rem == 0) break;
                const clipped = try delegation_ui.truncateToCols(tmp, chip.label, rem);
                const w = displayWidth(clipped);
                if (w == 0) break;
                if (self.color) try r2.appendSlice(allocator, chip.style);
                try r2.appendSlice(allocator, clipped);
                if (self.color) try r2.appendSlice(allocator, ansi_reset);
                try thread.header_hits.append(allocator, .{
                    .row = 2,
                    .start_col = col_cursor,
                    .end_col = col_cursor + w,
                    .action = chip.action,
                });
                col_cursor += w;
            }
            thread.header_rows[2] = try r2.toOwnedSlice(allocator);
            next_row = 3;
        }

        {
            var rule: std.ArrayList(u8) = .empty;
            errdefer rule.deinit(allocator);
            if (self.color) try rule.appendSlice(allocator, codeshape.palette.guide);
            for (0..cols) |_| try rule.appendSlice(allocator, separator_char);
            if (self.color) try rule.appendSlice(allocator, ansi_reset);
            thread.header_rows[next_row] = try rule.toOwnedSlice(allocator);
            next_row += 1;
        }

        thread.header_row_count = next_row;
    }

    fn threadInputPrefix(thread: *const DelegationThread, buf: *[48]u8) []const u8 {
        const verb: []const u8 = if (thread.input_mode == .answer) "Answer" else "Steer";
        return std.fmt.bufPrint(buf, " {s} #{d} ▸ ", .{ verb, thread.numeric_id }) catch " Steer ▸ ";
    }

    fn threadInputCursorCol(self: *const App, thread: *const DelegationThread, width: usize) usize {
        _ = self;
        const cols = @max(width, 1);
        var pbuf: [48]u8 = undefined;
        const prefix = threadInputPrefix(thread, &pbuf);
        const prefix_cols = displayWidth(prefix);
        if (prefix_cols >= cols) return cols;
        const avail = cols - prefix_cols;
        const before_cursor = thread.input_buf.items[0..@min(thread.input_cursor, thread.input_buf.items.len)];
        const cursor_cols = displayWidth(before_cursor);
        const visible_col = if (cursor_cols >= avail) avail -| 1 else cursor_cols;
        return @min(prefix_cols + visible_col + 1, cols);
    }

    fn threadBottomRow(self: *App, thread: *const DelegationThread, width: usize, rows: usize, offset: usize) []const u8 {
        const cols = @min(@max(width, 1), max_line - 64);
        var line = FixedLine{ .buf = &self.scratch };
        if (thread.input_mode != .none) {
            if (rows >= 2 and offset == 0) {
                const hint = if (thread.stale_input) " Target changed · Esc to cancel " else " Enter send · Esc cancel ";
                const hint_w = displayWidth(hint);
                if (self.color) line.append(codeshape.palette.guide);
                if (cols > hint_w + 4) {
                    const left_n = cols - hint_w;
                    line.appendRepeat(separator_char, left_n);
                    if (self.color) line.append(if (thread.stale_input) codeshape.palette.negation else codeshape.palette.muted);
                    line.append(hint);
                } else {
                    line.appendRepeat(separator_char, cols);
                }
                if (self.color) line.append(ansi_reset);
                return line.written();
            }
            var pbuf: [48]u8 = undefined;
            const prefix = threadInputPrefix(thread, &pbuf);
            const prefix_cols = displayWidth(prefix);
            if (self.color) line.append(codeshape.palette.keyword ++ codeshape.palette.bold);
            const clipped_prefix = prefix[0..codeshape.nextColumnEnd(prefix, cols)];
            line.append(clipped_prefix);
            if (self.color) line.append(ansi_reset);
            if (cols > prefix_cols) {
                const avail = cols - prefix_cols;
                const draft = thread.input_buf.items;
                const cursor = @min(thread.input_cursor, draft.len);
                const before_cols = displayWidth(draft[0..cursor]);
                var start: usize = 0;
                if (before_cols >= avail) {
                    var drop = before_cols - avail + 1;
                    while (start < cursor and drop > 0) {
                        const g = codeshape.nextGrapheme(draft, start);
                        start += g.len;
                        drop -|= g.width;
                    }
                }
                const visible = draft[start..];
                const end = codeshape.nextColumnEnd(visible, avail);
                line.append(visible[0..end]);
            }
            return line.written();
        }
        if (thread.status_banner) |banner| {
            if (self.color) line.append(codeshape.palette.muted);
            line.append("  ");
            const end = codeshape.nextColumnEnd(banner, cols -| 2);
            line.append(banner[0..end]);
            if (self.color) line.append(ansi_reset);
            return line.written();
        }
        return "";
    }

    pub fn handleThreadKey(self: *App, window: Window, key: OverlayKey) error{OutOfMemory}!OverlayActionResult {
        const thread = &(self.active_thread orelse return .{});
        if (thread.input_mode != .none) {
            return self.handleThreadDraftKey(window, key);
        }
        switch (key) {
            .escape => return .{ .dirty = self.closeDelegationThread(window) },
            .up => return .{ .dirty = self.scrollBy(window, -1) },
            .down => return .{ .dirty = self.scrollBy(window, 1) },
            .page_up => {
                self.prepareLayout(window.cols) catch {};
                const layout = self.layoutFor(window);
                const step: isize = @intCast(@max(layout.history_rows -| 2, 1));
                return .{ .dirty = self.scrollBy(window, -step) };
            },
            .page_down => {
                self.prepareLayout(window.cols) catch {};
                const layout = self.layoutFor(window);
                const step: isize = @intCast(@max(layout.history_rows -| 2, 1));
                return .{ .dirty = self.scrollBy(window, step) };
            },
            .half_page_up => {
                self.prepareLayout(window.cols) catch {};
                const layout = self.layoutFor(window);
                const step: isize = @intCast(@max(layout.history_rows / 2, 1));
                return .{ .dirty = self.scrollBy(window, -step) };
            },
            .half_page_down => {
                self.prepareLayout(window.cols) catch {};
                const layout = self.layoutFor(window);
                const step: isize = @intCast(@max(layout.history_rows / 2, 1));
                return .{ .dirty = self.scrollBy(window, step) };
            },
            .top => return .{ .dirty = self.scrollToTop(window) },
            .bottom => return .{ .dirty = self.scrollToBottom(window) },
            .char => |byte| switch (byte) {
                'q' => return .{ .dirty = self.closeDelegationThread(window) },
                'j' => return .{ .dirty = self.scrollBy(window, 1) },
                'k' => return .{ .dirty = self.scrollBy(window, -1) },
                ' ' => return self.handleThreadKey(window, .page_down),
                'g' => return .{ .dirty = self.scrollToTop(window) },
                'G' => return .{ .dirty = self.scrollToBottom(window) },
                'y' => {
                    if (try self.extractSelectedExcerpt(self.allocator)) |excerpt| {
                        defer self.allocator.free(excerpt);
                        try self.queueYank(excerpt, "selection");
                        return .{};
                    }
                    const store = self.delegation_store orelse return .{};
                    const maybe_tr = try store.snapshotTranscript(thread.delegation_id);
                    defer if (maybe_tr) |tr| tr.deinit(self.allocator);
                    const tr = maybe_tr orelse return .{};
                    const yanked = try buildTranscriptYankText(self.allocator, tr, false);
                    defer self.allocator.free(yanked);
                    if (yanked.len == 0) {
                        try thread.setStatusBanner(self.allocator, "Nothing to copy.");
                        return .{ .dirty = true };
                    }
                    const label = try std.fmt.allocPrint(self.allocator, "output (#{d})", .{tr.numeric_id});
                    defer self.allocator.free(label);
                    try self.queueYank(yanked, label);
                    return .{};
                },
                's' => return if (!thread.work_read_only and thread.actions.steer)
                    self.applyThreadAction(window, .steer)
                else
                    .{},
                'a' => return if (!thread.work_read_only and thread.actions.answer)
                    self.applyThreadAction(window, .answer)
                else
                    .{},
                'r', 'n' => return if (!thread.work_read_only and thread.actions.run_now)
                    self.applyThreadAction(window, .run_now)
                else
                    .{},
                'z' => return if (!thread.work_read_only and thread.actions.snooze)
                    self.applyThreadAction(window, .snooze)
                else
                    .{},
                'c' => {
                    if (thread.work_read_only) return .{};
                    if (thread.actions.drop) return self.applyThreadAction(window, .drop);
                    if (thread.actions.cancel or thread.state == .running or thread.state == .queued or thread.state == .waiting or thread.state == .paused or thread.state == .contact_lost or thread.state == .needs_you) {
                        return self.applyThreadAction(window, .cancel);
                    }
                    return .{};
                },
                'd' => return if (!thread.work_read_only and thread.actions.handle)
                    self.applyThreadAction(window, .done)
                else
                    .{},
                '1'...'8' => {
                    if (thread.work_read_only or !thread.actions.answer) return .{};
                    const idx: usize = byte - '1';
                    if (idx < thread.question_choices.len) {
                        return self.submitThreadQuickPick(window, idx);
                    }
                    return .{};
                },
                else => return .{},
            },
            else => return .{},
        }
    }

    fn handleThreadDraftKey(self: *App, window: Window, key: OverlayKey) error{OutOfMemory}!OverlayActionResult {
        const thread = &(self.active_thread orelse return .{});
        const store = self.delegation_store orelse return .{};
        switch (key) {
            .escape => {
                thread.cancelInput();
                thread.clearStatusBanner(self.allocator);
                return .{ .dirty = true };
            },
            .backspace => {
                if (!delegation_ui.draftBackspace(&thread.input_buf, &thread.input_cursor)) return .{};
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .delete_forward => {
                if (!delegation_ui.draftDeleteForward(&thread.input_buf, &thread.input_cursor)) return .{};
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .delete_word => {
                if (!delegation_ui.draftDeleteWordBackward(&thread.input_buf, &thread.input_cursor)) return .{};
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .kill_line => {
                if (!delegation_ui.draftKillToStart(&thread.input_buf, &thread.input_cursor)) return .{};
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .left => {
                if (!delegation_ui.draftMoveLeft(&thread.input_buf, &thread.input_cursor)) return .{};
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .right => {
                if (!delegation_ui.draftMoveRight(&thread.input_buf, &thread.input_cursor)) return .{};
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .top => {
                if (!delegation_ui.draftMoveHome(&thread.input_cursor)) return .{};
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .bottom => {
                if (!delegation_ui.draftMoveEnd(&thread.input_buf, &thread.input_cursor)) return .{};
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .char => |byte| {
                if (!try delegation_ui.draftInsertByte(self.allocator, &thread.input_buf, &thread.input_cursor, byte)) return .{};
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .enter => {
                const text = std.mem.trim(u8, thread.input_buf.items, " \t\r\n");
                if (text.len == 0 or thread.stale_input) return .{};
                const guard = thread.input_guard orelse thread.guard;
                const mode = thread.input_mode;
                if (self.work_action_bridge) |bridge| {
                    const message = (if (mode == .answer)
                        bridge.answer(bridge.ctx, self.allocator, thread.delegation_id, guard.rev, text)
                    else
                        bridge.steer(bridge.ctx, self.allocator, thread.delegation_id, guard.rev, text)) catch |err| {
                        thread.stale_input = err == error.StaleWorkTarget or err == error.DelegationUnavailable or err == error.StaleRevision;
                        try thread.setStatusBanner(self.allocator, if (thread.stale_input) "Target changed. Nothing sent. Esc to cancel." else "Not sent. Draft kept.");
                        return .{ .dirty = true };
                    };
                    defer self.allocator.free(message);
                    thread.cancelInput();
                    thread.needs_rebuild = true;
                    try thread.setStatusBanner(self.allocator, message);
                    _ = store.refreshObserver() catch false;
                    _ = self.refreshDelegations(self.work_now_ms);
                    try self.prepareLayout(window.cols);
                    return .{ .dirty = true, .mutated_store = true };
                }
                const receipt = (if (mode == .answer)
                    store.answerDecision(thread.delegation_id, guard, text)
                else
                    store.steerAtRevisionAs(thread.delegation_id, guard, text, .user)) catch |err| {
                    thread.stale_input = err == error.StaleWorkTarget or err == error.DelegationUnavailable;
                    try thread.setStatusBanner(self.allocator, if (thread.stale_input) "Target changed. Nothing sent. Esc to cancel." else if (err == error.WorktreeReworkUnsafe) assistant_store_mod.Store.worktree_rework_refusal else "Not sent. Draft kept.");
                    return .{ .dirty = true };
                };
                defer receipt.deinit(self.allocator);
                const formatted = try receipt.formatAlloc(self.allocator);
                defer self.allocator.free(formatted);
                thread.cancelInput();
                thread.needs_rebuild = true;
                try thread.setStatusBanner(self.allocator, formatted);
                _ = self.refreshDelegations(self.work_now_ms);
                try self.prepareLayout(window.cols);
                return .{ .dirty = true, .mutated_store = true };
            },
            else => return .{},
        }
    }

    fn submitThreadQuickPick(self: *App, window: Window, choice_index: usize) error{OutOfMemory}!OverlayActionResult {
        const thread = &(self.active_thread orelse return .{});
        const store = self.delegation_store orelse return .{};
        if (thread.work_read_only or thread.input_mode != .none or !thread.actions.answer) return .{};
        if (choice_index >= thread.question_choices.len) return .{};

        const picked = try self.allocator.dupe(u8, thread.question_choices[choice_index]);
        defer self.allocator.free(picked);
        const guard = thread.guard;

        if (self.work_action_bridge) |bridge| {
            const message = bridge.answer(bridge.ctx, self.allocator, thread.delegation_id, guard.rev, picked) catch |err| {
                const stale = err == error.StaleWorkTarget or err == error.DelegationUnavailable or err == error.StaleRevision;
                if (stale) {
                    thread.needs_rebuild = true;
                    _ = self.refreshDelegations(self.work_now_ms);
                    try self.prepareLayout(window.cols);
                }
                try thread.setStatusBanner(self.allocator, if (stale) "Target changed. Nothing sent." else "Not sent.");
                return .{ .dirty = true };
            };
            defer self.allocator.free(message);
            thread.needs_rebuild = true;
            try thread.setStatusBanner(self.allocator, message);
            _ = store.refreshObserver() catch false;
            _ = self.refreshDelegations(self.work_now_ms);
            try self.prepareLayout(window.cols);
            return .{ .dirty = true, .mutated_store = true };
        }
        const receipt = store.answerDecision(thread.delegation_id, guard, picked) catch |err| {
            const stale = err == error.StaleWorkTarget or err == error.DelegationUnavailable;
            if (stale) {
                thread.needs_rebuild = true;
                _ = self.refreshDelegations(self.work_now_ms);
                try self.prepareLayout(window.cols);
            }
            try thread.setStatusBanner(self.allocator, if (stale) "Target changed. Nothing sent." else "Not sent.");
            return .{ .dirty = true };
        };
        defer receipt.deinit(self.allocator);
        const formatted = try receipt.formatAlloc(self.allocator);
        defer self.allocator.free(formatted);
        thread.needs_rebuild = true;
        try thread.setStatusBanner(self.allocator, formatted);
        _ = self.refreshDelegations(self.work_now_ms);
        try self.prepareLayout(window.cols);
        return .{ .dirty = true, .mutated_store = true };
    }

    fn applyThreadAction(self: *App, window: Window, action: ThreadAction) error{OutOfMemory}!OverlayActionResult {
        if (action == .back) return .{ .dirty = self.closeDelegationThread(window) };
        const thread = &(self.active_thread orelse return .{});
        const store = self.delegation_store orelse return .{};
        if (thread.work_read_only) return .{};

        switch (action) {
            .back => unreachable,
            .pick_choice_0 => return self.submitThreadQuickPick(window, 0),
            .pick_choice_1 => return self.submitThreadQuickPick(window, 1),
            .steer, .answer => {
                thread.cancelInput();
                thread.clearStatusBanner(self.allocator);
                thread.input_guard = thread.guard;
                thread.input_mode = if (action == .steer) .steer else .answer;
                thread.revision += 1;
                return .{ .dirty = true };
            },
            .run_now, .snooze, .drop => {
                const control: assistant_store_mod.Store.WakeAction = switch (action) {
                    .run_now => .run_now,
                    .snooze => .{ .snooze = 30 * 60_000 },
                    .drop => .drop,
                    else => unreachable,
                };
                if (self.work_action_bridge) |bridge| {
                    const msg_res = if (bridge.control_wake) |cw|
                        cw(bridge.ctx, self.allocator, thread.delegation_id, control)
                    else
                        error.Unsupported;
                    const message = msg_res catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        try thread.setStatusBanner(self.allocator, if (err == error.LineageCapReached) "Not run: lineage limit reached." else "Wake changed or is unavailable.");
                        return .{ .dirty = true };
                    };
                    defer self.allocator.free(message);
                    thread.needs_rebuild = true;
                    try thread.setStatusBanner(self.allocator, message);
                    _ = store.refreshObserver() catch false;
                    _ = self.refreshDelegations(self.work_now_ms);
                    try self.prepareLayout(window.cols);
                    return .{ .dirty = true, .mutated_store = true };
                }
                store.controlWake(thread.delegation_id, thread.guard, control) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try thread.setStatusBanner(self.allocator, if (err == error.LineageCapReached) "Not run: lineage limit reached." else "Wake changed or is unavailable.");
                    return .{ .dirty = true };
                };
                thread.needs_rebuild = true;
                try thread.setStatusBanner(self.allocator, switch (control) {
                    .run_now => "Wake released to run.",
                    .snooze => "Snoozed for 30 minutes.",
                    .drop => "Wake dismissed.",
                });
                _ = self.refreshDelegations(self.work_now_ms);
                try self.prepareLayout(window.cols);
                return .{ .dirty = true, .mutated_store = true };
            },
            .cancel => {
                if (self.work_action_bridge) |bridge| {
                    const message = bridge.cancel(bridge.ctx, self.allocator, thread.delegation_id) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        try thread.setStatusBanner(self.allocator, "Could not cancel delegation.");
                        return .{ .dirty = true };
                    };
                    defer self.allocator.free(message);
                    thread.needs_rebuild = true;
                    try thread.setStatusBanner(self.allocator, message);
                    _ = store.refreshObserver() catch false;
                    _ = self.refreshDelegations(self.work_now_ms);
                    try self.prepareLayout(window.cols);
                    return .{ .dirty = true, .mutated_store = true };
                }
                if (thread.state == .scheduled) {
                    store.controlWake(thread.delegation_id, thread.guard, .drop) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        try thread.setStatusBanner(self.allocator, "Could not cancel wake.");
                        return .{ .dirty = true };
                    };
                } else {
                    const cancelled_id = store.cancelJob(thread.delegation_id) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        try thread.setStatusBanner(self.allocator, "Could not cancel delegation.");
                        return .{ .dirty = true };
                    };
                    self.allocator.free(cancelled_id);
                }
                thread.needs_rebuild = true;
                try thread.setStatusBanner(self.allocator, "Cancelled.");
                _ = self.refreshDelegations(self.work_now_ms);
                try self.prepareLayout(window.cols);
                return .{ .dirty = true, .mutated_store = true };
            },
            .done => {
                if (self.work_action_bridge) |bridge| {
                    const message = bridge.done(bridge.ctx, self.allocator, thread.delegation_id, thread.guard.rev) catch {
                        try thread.setStatusBanner(self.allocator, "Could not handle. Nothing changed.");
                        return .{ .dirty = true };
                    };
                    defer self.allocator.free(message);
                    thread.needs_rebuild = true;
                    try thread.setStatusBanner(self.allocator, message);
                    _ = store.refreshObserver() catch false;
                    _ = self.refreshDelegations(self.work_now_ms);
                    try self.prepareLayout(window.cols);
                    return .{ .dirty = true, .mutated_store = true };
                }
                const receipt = store.handleAtRevision(thread.delegation_id, thread.guard, self.work_now_ms) catch {
                    try thread.setStatusBanner(self.allocator, "Could not handle. Nothing changed.");
                    return .{ .dirty = true };
                };
                self.clearWorkUndo();
                self.work_undo = receipt;
                thread.needs_rebuild = true;
                try thread.setStatusBanner(self.allocator, "Handled. No changes applied.");
                _ = self.refreshDelegations(self.work_now_ms);
                try self.prepareLayout(window.cols);
                return .{ .dirty = true, .mutated_store = true };
            },
        }
    }
};

fn styleBandRow(allocator: std.mem.Allocator, plain_row: []const u8, width: usize, background: []const u8) error{OutOfMemory}![]u8 {
    const visible_cols = displayWidth(plain_row);
    const pad_cols = width -| visible_cols;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, background);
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

test "sent handoff renders a green transcript band with the Assistant glyph and worker identity" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try app.appendHandoffSent("dlg_12", "Verify cache warmup");

    const window = Window{ .rows = 8, .cols = 60 };
    const label = "⋔ Handoff · dlg_12 · Verify cache warmup";
    try app.prepareLayout(window.cols);
    const row = app.rowText(window, app.frameGeometry(window).layout.first_message_row);
    try std.testing.expect(std.mem.startsWith(u8, row, "\x1b[48;2;24;44;30m" ++ label));
    try std.testing.expect(std.mem.endsWith(u8, row, "\x1b[0m"));
    try std.testing.expectEqual(window.cols, displayWidth(row));

    const narrow = Window{ .rows = 8, .cols = 26 };
    try app.prepareLayout(narrow.cols);
    const continuation = app.rowText(narrow, app.frameGeometry(narrow).layout.first_message_row + 1);
    try std.testing.expect(std.mem.startsWith(u8, continuation, handoff_band_bg ++ "Verify cache warmup"));
    try std.testing.expectEqual(narrow.cols, displayWidth(continuation));

    app.setColor(false);
    try app.prepareLayout(window.cols);
    try std.testing.expectEqualStrings(label, app.rowText(window, app.frameGeometry(window).layout.first_message_row));
}

test "busy separator distinguishes held inbox follow-ups, parked items, and held handoffs" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setBusy(true);

    app.pending_inputs = .{ .handoffs = 1 };
    const handoff_only = app.separatorLine(80);
    try std.testing.expect(std.mem.indexOf(u8, handoff_only, "1 handoff held") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, handoff_only, "held"));
    try std.testing.expect(std.mem.indexOf(u8, handoff_only, "parked") == null);

    app.pending_inputs = .{ .held = 1 };
    const held_only = app.separatorLine(80);
    try std.testing.expect(std.mem.indexOf(u8, held_only, "1 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, held_only, "handoff") == null);
    try std.testing.expect(std.mem.indexOf(u8, held_only, "parked") == null);

    app.pending_inputs = .{ .parked = 2 };
    const parked_only = app.separatorLine(80);
    try std.testing.expect(std.mem.indexOf(u8, parked_only, "2 parked") != null);
    try std.testing.expect(std.mem.indexOf(u8, parked_only, "held") == null);

    app.pending_inputs = .{ .held = 1, .parked = 1 };
    const held_and_parked = app.separatorLine(80);
    try std.testing.expect(std.mem.indexOf(u8, held_and_parked, "1 held · 1 parked") != null);

    app.pending_inputs = .{ .held = 1, .parked = 1, .handoffs = 2 };
    const all_three = app.separatorLine(80);
    try std.testing.expect(std.mem.indexOf(u8, all_three, "1 held · 1 parked · 2 handoffs held") != null);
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

test "a pending attachment gets its own row only when the composer has room" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    const attachment = try allocator.dupe(u8, "image bytes");
    app.attachImage(.{ .format = .png, .bytes = attachment }) catch |err| {
        allocator.free(attachment);
        return err;
    };
    try std.testing.expect(app.addPendingSlice("first\nsecond"));

    const short = Window{ .rows = 3, .cols = 32 };
    try std.testing.expectEqualStrings("  second", app.rowText(short, 1));
    try std.testing.expectEqual(CursorPos{ .row = 2, .col = 9 }, app.promptCursorPos(short));

    const at_cutoff = Window{ .rows = 4, .cols = 32 };
    try std.testing.expectEqualStrings("  second", app.rowText(at_cutoff, 1));
    try std.testing.expectEqualStrings("[image #1 · png · 1 KiB]", app.rowText(at_cutoff, 2));
    try std.testing.expectEqual(CursorPos{ .row = 2, .col = 9 }, app.promptCursorPos(at_cutoff));

    const taller = Window{ .rows = 6, .cols = 32 };
    try std.testing.expectEqualStrings("> first", app.rowText(taller, 2));
    try std.testing.expectEqualStrings("  second", app.rowText(taller, 3));
    try std.testing.expectEqualStrings("[image #1 · png · 1 KiB]", app.rowText(taller, 4));
    try std.testing.expectEqual(CursorPos{ .row = 4, .col = 9 }, app.promptCursorPos(taller));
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
    _ = app.beginPaste();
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

test "separator advertises click or End when rows lie below and clicking it jumps to bottom" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);

    try sendText(&app, "long block");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\n```");

    const window = Window{ .rows = 8, .cols = 50 };
    try app.prepareLayout(window.cols);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "click or End") != null);

    try std.testing.expect(app.handleMouse(window, .press, window.rows - 3, 10));
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(window, window.rows - 3), "click or End") == null);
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
    var expected1: [48]u8 = undefined;
    const expected1_str = try std.fmt.bufPrint(&expected1, "Working (0s) · ↓ {d} more", .{below1});
    try std.testing.expect(std.mem.indexOf(u8, sep_after_block1, expected1_str) != null);

    _ = try app.upsertStreamingAssistant(idx, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\n13\n14\n```");

    const sep_after_block2 = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, window.rows - 3));
    defer std.testing.allocator.free(sep_after_block2);
    const below2 = app.rowsBelowViewport(window);
    try std.testing.expect(below2 > below1);
    var expected2: [48]u8 = undefined;
    const expected2_str = try std.fmt.bufPrint(&expected2, "Working (0s) · ↓ {d} more", .{below2});
    try std.testing.expect(std.mem.indexOf(u8, sep_after_block2, expected2_str) != null);
}

test "separator shows live Working and Thinking elapsed time and ticks once per second" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);

    app.setBusy(true);
    app.startBusyClock(10_000);
    const rev0 = app.spinner_revision;

    try std.testing.expect(std.mem.indexOf(u8, app.separatorLine(60), "Working (0s)") != null);
    try std.testing.expect(!app.tickBusyClock(10_500));
    try std.testing.expectEqual(rev0, app.spinner_revision);

    try std.testing.expect(app.tickBusyClock(14_200));
    try std.testing.expect(app.spinner_revision > rev0);
    try std.testing.expect(std.mem.indexOf(u8, app.separatorLine(60), "Working (4s)") != null);

    app.setBusyPhase(.thinking);
    try std.testing.expect(app.tickBusyClock(75_000));
    try std.testing.expect(std.mem.indexOf(u8, app.separatorLine(60), "Thinking (1m 05s)") != null);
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
    try app.annotations.ensureUnusedCapacity(allocator, 1);
    const quote = try allocator.dupe(u8, "The template is");
    errdefer allocator.free(quote);
    const note = try allocator.dupe(u8, "Check https://example.com/very/long/margin/annotation/url/that/exceeds/margin/width");
    app.annotations.appendAssumeCapacity(.{
        .id = 1,
        .entry_index = 3,
        .quote = quote,
        .note = note,
    });
    for ("typing a very long prompt line with https://example.com/prompt/overflow/check/path/file.zig") |b| {
        app.addPendingByte(b);
    }

    const widths = [_]usize{ 1, 2, 3, 4, 8, 20, 40, 56, 80, 108 };
    for ([_]bool{ true, false }) |color| {
        app.setColor(color);
        for ([_]ToolDisplayMode{ .compact, .expanded }) |display_mode| {
            app.tool_display_mode = display_mode;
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

test "top composer separator displays the working directory in the model badge style" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    try app.setWorkingDirectory("/var/projects/simplex", null);
    try app.setModelLabel("gpt-6.2-sol");
    app.setEffortLabel("high");

    const window = Window{ .rows = 12, .cols = 40 };
    const top = app.rowText(window, window.rows - 3);
    try std.testing.expectEqual(window.cols, displayWidth(top));
    try std.testing.expect(std.mem.endsWith(u8, top, " " ++ placeholder_fg ++ "/var/projects/simplex" ++ default_fg ++ " ─"));

    const bottom = app.rowText(window, window.rows - 1);
    try std.testing.expect(std.mem.endsWith(u8, bottom, " " ++ placeholder_fg ++ "gpt-6.2-sol · high" ++ default_fg ++ " ─"));
}

test "working directory badge abbreviates HOME only on a path boundary" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);

    for ([_]struct { path: []const u8, home: []const u8, badge: []const u8 }{
        .{ .path = "/home/ana", .home = "/home/ana", .badge = " ~ ─" },
        .{ .path = "/home/ana/src/simplex", .home = "/home/ana/", .badge = " ~/src/simplex ─" },
        .{ .path = "/home/anabelle/src", .home = "/home/ana", .badge = " /home/anabelle/src ─" },
        .{ .path = "/home/ana/src/simplex", .home = "", .badge = " /home/ana/src/simplex ─" },
    }) |example| {
        try app.setWorkingDirectory(example.path, example.home);
        try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(40), example.badge));
    }
}

test "working directory badge truncates at grapheme boundaries and yields to Thinking on narrow rows" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    try app.setWorkingDirectory("/var/somewhere/界x", null);
    app.setBusy(true);
    app.setBusyPhase(.thinking);

    const narrow = try codeshape.stripAnsi(allocator, app.separatorLine(28));
    defer allocator.free(narrow);
    try std.testing.expectEqualStrings("─ ⠋ Thinking (0s) ── …/界x ─", narrow);
    try std.testing.expectEqual(@as(usize, 28), displayWidth(narrow));

    const wide_char_clipped = try codeshape.stripAnsi(allocator, app.separatorLine(26));
    defer allocator.free(wide_char_clipped);
    try std.testing.expectEqualStrings("─ ⠋ Thinking (0s) ─── …x ─", wide_char_clipped);
    try std.testing.expectEqual(@as(usize, 26), displayWidth(wide_char_clipped));

    const tiny = try codeshape.stripAnsi(allocator, app.separatorLine(24));
    defer allocator.free(tiny);
    try std.testing.expectEqualStrings("─ ⠋ Thinking (0s) ──────", tiny);
    try std.testing.expectEqual(@as(usize, 24), displayWidth(tiny));
}

test "working directory badge renders unusual path bytes as single-line text" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);
    try app.setWorkingDirectory("/var/line\n\x1b[D\xff", null);
    const row = app.separatorLine(30);
    try std.testing.expect(std.mem.endsWith(u8, row, " /var/line??[D? ─"));
    try std.testing.expectEqual(@as(usize, 30), displayWidth(row));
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

    for ([_]ToolReasoningMode{ .compact, .codeshape }) |mode| {
        app.setToolReasoningMode(mode);
        for ([_]ToolDisplayMode{ .compact, .expanded }) |display_mode| {
            app.tool_display_mode = display_mode;
            app.needs_full_layout = true;
            try app.prepareLayout(60);
            for (app.rendered_rows.items) |row| {
                try std.testing.expect(row.entry_index != null);
            }
        }
    }
}

test "exit-armed separator shows double Ctrl+C hint with graceful narrow-width fallbacks" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);

    try std.testing.expect(app.setExitArmed(true));
    try std.testing.expect(!app.setExitArmed(true));

    try std.testing.expect(std.mem.indexOf(u8, app.separatorLine(60), "Press Ctrl+C again to exit") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.separatorLine(26), "Ctrl+C again to exit") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.separatorLine(18), "Ctrl+C to exit") != null);
    try std.testing.expectEqual(@as(usize, 10), displayWidth(app.separatorLine(10)));

    app.setBusy(true);
    try std.testing.expect(!app.isExitArmed());
    try std.testing.expect(!app.setExitArmed(true));
}

test "updating a non-last tool card truncates layout from that entry instead of triggering a full rebuild" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setToolReasoningMode(.codeshape);

    try app.appendEntry(.user_prose, "first question");
    try app.appendEntry(.assistant_prose, "first answer");
    const parent_idx = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "codemode"),
        .reasoning = try allocator.dupe(u8, "Run workspace checks"),
        .command = try allocator.dupe(u8, "return bash('echo ok');"),
        .output = try allocator.dupe(u8, ""),
        .state = .running,
        .started_at_ms = 1000,
        .depth = 0,
    });
    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, "echo ok"),
        .command = try allocator.dupe(u8, "echo ok"),
        .output = try allocator.dupe(u8, "ok"),
        .state = .success,
        .exit_code = 0,
        .elapsed_ms = 5,
        .depth = 1,
    });

    try app.prepareLayout(60);
    const preserved_first_ptr = app.rendered_rows.items[0].text.ptr;

    app.setBusy(true);
    try std.testing.expect(app.tickToolCards(3000));
    try std.testing.expect(!app.needs_full_layout);
    try std.testing.expectEqual(parent_idx, app.rendered_entry_count);
    try std.testing.expectEqual(preserved_first_ptr, app.rendered_rows.items[0].text.ptr);

    try app.prepareLayout(60);
    try std.testing.expectEqual(preserved_first_ptr, app.rendered_rows.items[0].text.ptr);

    _ = try app.upsertToolCard(parent_idx, .{
        .tool_name = try allocator.dupe(u8, "codemode"),
        .reasoning = try allocator.dupe(u8, "Run workspace checks"),
        .command = try allocator.dupe(u8, "return bash('echo ok');"),
        .output = try allocator.dupe(u8, "ok"),
        .state = .success,
        .elapsed_ms = 2100,
        .depth = 0,
    });
    try std.testing.expect(!app.needs_full_layout);
    try std.testing.expectEqual(parent_idx, app.rendered_entry_count);
    try app.prepareLayout(60);
    try std.testing.expectEqual(preserved_first_ptr, app.rendered_rows.items[0].text.ptr);
}

test "nested cards stream through visibility toggles without changing top-level or standalone rows" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    const parent: ToolCard = .{
        .tool_name = @constCast("codemode"),
        .reasoning = @constCast("Run checks"),
        .command = @constCast("Run workspace checks"),
        .output = @constCast(""),
        .state = .running,
        .started_at_ms = 1000,
    };
    const standalone: ToolCard = .{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast("Standalone check"),
        .command = @constCast("echo standalone"),
        .output = @constCast("standalone"),
        .state = .success,
    };
    var child: ToolCard = .{
        .tool_name = @constCast("bash"),
        .reasoning = @constCast(""),
        .command = @constCast("echo nested"),
        .output = @constCast(""),
        .state = .running,
        .started_at_ms = 1500,
        .depth = 1,
    };

    _ = try app.upsertToolCard(null, try parent.clone(allocator));
    try app.prepareLayout(80);
    const child_idx = try app.upsertToolCard(null, try child.clone(allocator));
    _ = try app.upsertToolCard(null, try standalone.clone(allocator));
    try app.prepareLayout(80);
    try std.testing.expectEqual(@as(usize, 2), app.rendered_rows.items.len);
    try std.testing.expect(std.mem.startsWith(u8, app.rendered_rows.items[0].plain, "λ Run checks"));
    try std.testing.expect(std.mem.startsWith(u8, app.rendered_rows.items[1].plain, "$ Standalone check"));

    app.setBusy(true);
    app.setShowTools(true);
    try app.prepareLayout(80);
    try std.testing.expectEqual(@as(usize, 3), app.rendered_rows.items.len);
    try std.testing.expect(std.mem.startsWith(u8, app.rendered_rows.items[1].plain, "  ○ echo nested"));

    app.setShowTools(false);
    try app.prepareLayout(80);
    const hidden_version = app.version;
    child.state = .failed;
    child.exit_code = 3;
    _ = try app.upsertToolCard(child_idx, try child.clone(allocator));
    try std.testing.expectEqual(hidden_version, app.version);
    try app.prepareLayout(80);
    try std.testing.expectEqual(@as(usize, 2), app.rendered_rows.items.len);

    app.setShowTools(true);
    try app.prepareLayout(80);
    try std.testing.expectEqual(@as(usize, 3), app.rendered_rows.items.len);
    try std.testing.expect(std.mem.startsWith(u8, app.rendered_rows.items[1].plain, "  ● echo nested"));
    try std.testing.expect(std.mem.indexOf(u8, app.rendered_rows.items[1].plain, "exit 3") != null);
    try std.testing.expect(std.mem.startsWith(u8, app.rendered_rows.items[0].plain, "λ Run checks"));
    try std.testing.expect(std.mem.startsWith(u8, app.rendered_rows.items[2].plain, "$ Standalone check"));

    child.state = .running;
    child.exit_code = null;
    child.command = @constCast("echo another nested call");
    _ = try app.upsertToolCard(null, try child.clone(allocator));
    try app.prepareLayout(80);
    try std.testing.expectEqual(@as(usize, 4), app.rendered_rows.items.len);
    try std.testing.expect(std.mem.startsWith(u8, app.rendered_rows.items[3].plain, "  ○ echo another nested call"));
}

test "hidden reasoning updates and unchanged model/effort labels do not invalidate layout or meta_revision" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    try app.appendEntry(.user_prose, "hello");
    try app.prepareLayout(60);

    try app.setModelLabel("gemini-4-neon");
    app.setEffortLabel("high");
    const rev_after_set = app.meta_revision;
    try app.setModelLabel("gemini-4-neon");
    app.setEffortLabel("high");
    try std.testing.expectEqual(rev_after_set, app.meta_revision);

    const version_before_reasoning = app.version;
    const r_idx = try app.upsertStreamingReasoning(null, "thinking step 1");
    _ = try app.upsertStreamingReasoning(r_idx, "thinking step 1\nthinking step 2");
    try std.testing.expectEqual(version_before_reasoning, app.version);
    try std.testing.expect(!app.needs_full_layout);

    app.setShowReasoning(true);
    try std.testing.expect(app.needs_full_layout);
    try app.prepareLayout(60);
    var saw_thought = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.plain, "thinking step 2") != null) saw_thought = true;
    }
    try std.testing.expect(saw_thought);
}

test "finalizeRunningToolCards closes orphaned running cards and stops tickToolCards" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setBusy(true);

    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "codemode"),
        .reasoning = try allocator.dupe(u8, "first running tool"),
        .command = try allocator.dupe(u8, "return 1;"),
        .output = try allocator.dupe(u8, ""),
        .state = .running,
        .started_at_ms = 1000,
        .depth = 0,
    });
    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "codemode"),
        .reasoning = try allocator.dupe(u8, "second tool"),
        .command = try allocator.dupe(u8, "return 2;"),
        .output = try allocator.dupe(u8, "2"),
        .state = .success,
        .elapsed_ms = 10,
        .depth = 0,
    });

    app.finalizeRunningToolCards(false);
    try std.testing.expectEqual(@FieldType(ToolCard, "state").success, app.entries.items[0].tool_card.?.state);
    try std.testing.expect(!app.tickToolCards(5000));
}

test "auto-scroll advances while response streams until user prompt reaches row 0 even after no-op or round-trip scroll" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try sendText(&app, "turn 1");
    try app.appendEntry(.assistant_prose, "```text\nold 01\nold 02\nold 03\nold 04\nold 05\nold 06\nold 07\nold 08\n```");

    const window = Window{ .rows = 8, .cols = 60 };
    try app.prepareLayout(window.cols);
    _ = app.scrollToBottom(window);

    try sendText(&app, "turn 2 prompt");
    try app.prepareLayout(window.cols);
    const bottom_row = try codeshape.stripAnsi(allocator, app.rowText(window, 4));
    defer allocator.free(bottom_row);
    try std.testing.expect(std.mem.indexOf(u8, bottom_row, "turn 2 prompt") != null);

    try std.testing.expect(!app.smoothScrollBy(window, 3));

    const stream_idx = try app.upsertStreamingAssistant(null, "```text\nnew 01\n```");
    try app.prepareLayout(window.cols);
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));

    try std.testing.expect(app.scrollBy(window, -2));
    try std.testing.expect(app.scrollBy(window, 5));

    _ = try app.upsertStreamingAssistant(stream_idx, "```text\nnew 01\nnew 02\nnew 03\nnew 04\nnew 05\nnew 06\nnew 07\nnew 08\n```");
    try app.prepareLayout(window.cols);
    const top_row = try codeshape.stripAnsi(allocator, app.rowText(window, 0));
    defer allocator.free(top_row);
    try std.testing.expect(std.mem.indexOf(u8, top_row, "turn 2 prompt") != null);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);
}

test "anchorAutoScrollAt keeps slash command output visible after scrolling down a long turn" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try sendText(&app, "old prompt");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n```");
    const window = Window{ .rows = 8, .cols = 60 };
    try app.prepareLayout(window.cols);
    _ = app.scrollToBottom(window);

    const before = app.entryCount();
    try app.appendEntry(.literal, "COMMAND OUTPUT LINE");
    app.anchorAutoScrollAt(before);
    try app.prepareLayout(window.cols);

    var found = false;
    for (0..5) |r| {
        const plain = try codeshape.stripAnsi(allocator, app.rowText(window, r));
        defer allocator.free(plain);
        if (std.mem.indexOf(u8, plain, "COMMAND OUTPUT LINE") != null) found = true;
    }
    try std.testing.expect(found);
}

test "cursorUp and cursorDown browse prompt history across multiline entries and switch to line motion on edit" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    const window = Window{ .rows = 12, .cols = 60 };

    try sendText(&app, "first");
    try sendText(&app, "multi line 1\nmulti line 2\nmulti line 3");
    try sendText(&app, "third");

    _ = app.addPendingSlice("live draft");

    try std.testing.expect(try app.cursorUp(window));
    try std.testing.expectEqualStrings("third", app.pendingText());
    try std.testing.expect(try app.cursorUp(window));
    try std.testing.expectEqualStrings("multi line 1\nmulti line 2\nmulti line 3", app.pendingText());
    try std.testing.expect(try app.cursorUp(window));
    try std.testing.expectEqualStrings("first", app.pendingText());
    try std.testing.expect(!try app.cursorUp(window));

    try std.testing.expect(app.cursorDown(window));
    try std.testing.expectEqualStrings("multi line 1\nmulti line 2\nmulti line 3", app.pendingText());
    try std.testing.expect(app.moveCursorLeft());
    try std.testing.expect(try app.cursorUp(window));
    try std.testing.expectEqualStrings("multi line 1\nmulti line 2\nmulti line 3", app.pendingText());
    try std.testing.expect(try app.cursorUp(window));
    try std.testing.expectEqualStrings("multi line 1\nmulti line 2\nmulti line 3", app.pendingText());
    try std.testing.expect(try app.cursorUp(window));
    try std.testing.expectEqualStrings("first", app.pendingText());

    try std.testing.expect(app.cursorDown(window));
    try std.testing.expect(app.cursorDown(window));
    try std.testing.expectEqualStrings("third", app.pendingText());
    try std.testing.expect(app.cursorDown(window));
    try std.testing.expectEqualStrings("live draft", app.pendingText());
    try std.testing.expect(!app.cursorDown(window));
}

test "toggleToolsExpandedInWindow keeps viewport at bottom instead of jumping to top when expanding and collapsing" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try sendText(&app, "first turn");
    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "codemode"),
        .reasoning = try allocator.dupe(u8, "early tool"),
        .command = try allocator.dupe(u8, "bash('cmd1')"),
        .output = try allocator.dupe(u8, "out1\nout2\nout3\nout4\nout5\nout6\nout7\nout8\nout9\nout10"),
        .state = .success,
        .elapsed_ms = 10,
        .depth = 0,
    });
    try app.appendEntry(.assistant_prose, "first answer");

    try sendText(&app, "latest turn");
    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "codemode"),
        .reasoning = try allocator.dupe(u8, "latest tool"),
        .command = try allocator.dupe(u8, "bash('cmd2')"),
        .output = try allocator.dupe(u8, "latest-a\nlatest-b\nlatest-c\nlatest-d\nlatest-e"),
        .state = .success,
        .elapsed_ms = 10,
        .depth = 0,
    });
    try app.appendEntry(.assistant_prose, "FINAL ANSWER LINE");

    const window = Window{ .rows = 8, .cols = 60 };
    try app.prepareLayout(window.cols);
    _ = app.scrollToBottom(window);
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));

    try std.testing.expect(app.toggleToolsExpandedInWindow(window));
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));
    const last_visible = try codeshape.stripAnsi(allocator, app.rowText(window, 4));
    defer allocator.free(last_visible);
    try std.testing.expectEqualStrings("FINAL ANSWER LINE", last_visible);

    try std.testing.expect(app.toggleToolsExpandedInWindow(window));
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));
}

test "clicking the separator while busy jumps to bottom without starting a text selection" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try sendText(&app, "busy prompt");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n```");
    app.setBusy(true);

    const window = Window{ .rows = 8, .cols = 60 };
    try app.prepareLayout(window.cols);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);
    try std.testing.expect(app.handleMouse(window, .press, window.rows - 3, 5));
    try std.testing.expect(!app.hasSelection());
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));
}

test "resize preserves bottom follow and mid-transcript entry anchor when pane narrows" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try sendText(&app, "turn 1");
    try app.appendEntry(.assistant_prose, "first reply with several words that wrap when the terminal narrows significantly");
    try sendText(&app, "turn 2");
    try app.appendEntry(.assistant_prose, "ANCHOR_ENTRY_TEXT with extra words");
    try sendText(&app, "turn 3");
    try app.appendEntry(.assistant_prose, "FINAL_TAIL_LINE");

    const wide = Window{ .rows = 7, .cols = 80 };
    const narrow = Window{ .rows = 7, .cols = 24 };
    try app.prepareLayout(wide.cols);
    _ = app.scrollToBottom(wide);
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(wide));

    app.resize(wide, narrow);
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(narrow));

    _ = app.scrollToTop(wide);
    app.resize(narrow, wide);
    try std.testing.expect(app.scrollBy(wide, 2));
    const before_top = try codeshape.stripAnsi(allocator, app.rowText(wide, 0));
    defer allocator.free(before_top);
    app.resize(wide, narrow);
    const after_top = try codeshape.stripAnsi(allocator, app.rowText(narrow, 0));
    defer allocator.free(after_top);
    try std.testing.expect(std.mem.startsWith(u8, before_top, after_top[0..@min(after_top.len, 6)]));
}

test "multiline composer growth keeps bottom visible when following bottom" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try sendText(&app, "long prompt");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n```");

    const window = Window{ .rows = 12, .cols = 60 };
    try app.prepareLayout(window.cols);
    try std.testing.expect(app.scrollToBottom(window));
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));

    _ = app.addPendingSlice("line 1\nline 2\nline 3\nline 4");
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));
}

test "oversized user prompt taller than viewport still reveals initial assistant response lines" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try sendText(&app, "p1\np2\np3\np4\np5\np6\np7\np8\np9\np10");
    try app.appendEntry(.assistant_prose, "ASSISTANT_REPLY_VISIBLE");

    const window = Window{ .rows = 10, .cols = 60 };
    try app.prepareLayout(window.cols);

    var saw_reply = false;
    for (0..7) |r| {
        const plain = try codeshape.stripAnsi(allocator, app.rowText(window, r));
        defer allocator.free(plain);
        if (std.mem.indexOf(u8, plain, "ASSISTANT_REPLY_VISIBLE") != null) saw_reply = true;
    }
    try std.testing.expect(saw_reply);
}

test "appendNotice scrolls into view when user was scrolled up mid-transcript" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try sendText(&app, "turn 1");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n```");
    const window = Window{ .rows = 8, .cols = 60 };
    try app.prepareLayout(window.cols);
    _ = app.scrollToTop(window);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);

    try app.appendNotice("[cancelled]");
    try app.prepareLayout(window.cols);
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));
    const last_row = try codeshape.stripAnsi(allocator, app.rowText(window, 4));
    defer allocator.free(last_row);
    try std.testing.expectEqualStrings("[cancelled]", last_row);
}

test "setShowReasoning preserves bottom position after full relayout" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try sendText(&app, "turn 1");
    try app.appendEntry(.assistant_reasoning, "thought 1\nthought 2\nthought 3\nthought 4\nthought 5\nthought 6");
    try app.appendEntry(.assistant_prose, "FINAL_PROSE");

    const window = Window{ .rows = 8, .cols = 60 };
    _ = app.frameGeometry(window);
    try app.prepareLayout(window.cols);
    _ = app.scrollToBottom(window);

    app.setShowReasoning(true);
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));
    const bottom = try codeshape.stripAnsi(allocator, app.rowText(window, 4));
    defer allocator.free(bottom);
    try std.testing.expectEqualStrings("FINAL_PROSE", bottom);
}

test "appendTurnSummary renders left-anchored worked-for line, stays within narrow widths, and is skipped by copyLatest" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);

    try app.appendEntry(.assistant_prose, "All done.");
    try app.appendTurnSummary(12_400);

    try std.testing.expectEqualStrings("All done.", app.copyLatest().?);

    try app.prepareLayout(40);
    const last_row = app.rendered_rows.items[app.rendered_rows.items.len - 1].text;
    try std.testing.expectEqualStrings("── Worked for 12s", last_row);

    for ([_]usize{ 1, 4, 12, 20 }) |narrow| {
        app.needs_full_layout = true;
        try app.prepareLayout(narrow);
        for (app.rendered_rows.items) |row| {
            try std.testing.expect(displayWidth(row.text) <= narrow);
        }
    }
}

test "auto-pinned completed turn embeds green Done before remaining lines and omits it during manual scroll" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();

    try sendText(&app, "line 1\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8");
    const window = Window{ .rows = 8, .cols = 56 };
    try app.prepareLayout(window.cols);
    const before_reply = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, window.rows - 3));
    defer std.testing.allocator.free(before_reply);
    try std.testing.expect(std.mem.indexOf(u8, before_reply, "Done") == null);

    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n```");
    try app.prepareLayout(window.cols);
    const below = app.rowsBelowViewport(window);
    try std.testing.expect(below > 0);

    const done_sep_ansi = app.rowText(window, window.rows - 3);
    try std.testing.expect(std.mem.indexOf(u8, done_sep_ansi, done_label_style) != null);
    const done_sep = try codeshape.stripAnsi(std.testing.allocator, done_sep_ansi);
    defer std.testing.allocator.free(done_sep);
    var expected_buf: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "● Done · ↓ {d} more · click or End", .{below});
    try std.testing.expect(std.mem.indexOf(u8, done_sep, expected) != null);

    _ = app.scrollBy(window, 2);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);
    const manual_sep = try codeshape.stripAnsi(std.testing.allocator, app.rowText(window, window.rows - 3));
    defer std.testing.allocator.free(manual_sep);
    try std.testing.expect(std.mem.indexOf(u8, manual_sep, "Done") == null);
    try std.testing.expect(std.mem.indexOf(u8, manual_sep, "↓ ") != null);
}

test "slash picker hides for no match, a missing slash, non-slash input, and a cursor past the token" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    const window: Window = .{ .rows = 14, .cols = 72 };

    app.addPendingByte('/');
    try std.testing.expect(app.hasVisibleSlashMenu(window));
    app.addPendingByte('z');
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
    app.backspace();
    try std.testing.expect(app.hasVisibleSlashMenu(window));
    app.backspace();
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
    for ("say /help") |byte| app.addPendingByte(byte);
    try std.testing.expect(!app.hasVisibleSlashMenu(window));

    app.replacePendingText("/mode chosen-model");
    try std.testing.expect(app.moveCursorLineStart());
    try std.testing.expect(app.moveCursorRight());
    try std.testing.expect(app.deleteForward());
    try std.testing.expect(app.hasVisibleSlashMenu(window));
    try std.testing.expect(app.moveCursorLineEnd());
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
}

test "slash completion keeps arguments and does not take over pasted or multiline drafts" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    const window: Window = .{ .rows = 14, .cols = 72 };
    app.addPendingByte('/');
    _ = app.beginPaste();
    for ("model chosen-model\t") |byte| app.addPendingByte(byte);
    try std.testing.expect(try app.finishPaste());
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
    try std.testing.expectEqualStrings("/model chosen-model\t", app.pendingText());

    try std.testing.expect(app.moveCursorLineStart());
    for (0..4) |_| try std.testing.expect(app.moveCursorRight());
    app.backspace();
    try std.testing.expect(app.completeSlashCommand(window));
    try std.testing.expectEqualStrings("/model chosen-model\t", app.pendingText());

    app.clearPending();
    for ("/model\nlocal notes") |byte| app.addPendingByte(byte);
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
    try std.testing.expectEqualStrings("/model\nlocal notes", app.pendingText());
}

test "narrow slash menu clips names, scrolls to the selection, and leaves transcript and dividers intact" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.color = false;
    const window: Window = .{ .rows = 6, .cols = 9 };
    try app.appendEntry(.literal, "Prior");
    app.addPendingByte('/');
    try std.testing.expectEqualStrings("Prior", app.rowText(window, 0));
    try std.testing.expectEqualStrings("→ /help", app.rowText(window, 1));
    try std.testing.expect(std.mem.startsWith(u8, app.rowText(window, 2), "  (1/"));
    try std.testing.expect(app.moveSlashSelection(window, true));
    try std.testing.expectEqualStrings("→ /quit", app.rowText(window, 1));
    try std.testing.expectEqualStrings("  (25/25)", app.rowText(window, 2));
    try std.testing.expectEqualStrings("─────────", app.rowText(window, 3));
    try std.testing.expectEqualStrings("> /", app.rowText(window, 4));
    try std.testing.expectEqualStrings("─────────", app.rowText(window, 5));

    app.clearPending();
    for ("/show-t") |byte| app.addPendingByte(byte);
    try std.testing.expectEqualStrings("→ /show-t", app.rowText(window, 2));
    app.clearPending();
    for ("/show_t") |byte| app.addPendingByte(byte);
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
}

test "delegation suggestions require Assistant mode and stay closed after leaving Work" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.color = false;
    const window: Window = .{ .rows = 12, .cols = 64 };
    for ("/work") |byte| app.addPendingByte(byte);
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
    app.setAssistantMode(true);
    app.backspace();
    app.addPendingByte('k');
    try std.testing.expect(app.hasVisibleSlashMenu(window));
    try std.testing.expect(std.mem.startsWith(u8, app.rowText(window, 8), "→ /work "));
    try app.openWorkList(window);
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
    try std.testing.expect(app.closeOverlay(window));
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
    try std.testing.expectEqualStrings("/work", app.pendingText());
}

test "Now stays on the selected review after a new blocker arrives and advances in prior order" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    for ([_][]const u8{ "First review", "Second review", "Third review" }) |title| {
        const job = try store.createJob(.{ .goal = title, .recipient_kind = .user });
        defer job.deinit(allocator);
        const claimed = (try store.claimNextQueued()).?;
        defer claimed.deinit(allocator);
        _ = try store.applyStepOutcome(job.id, claimed.rev, .{ .finish = title });
    }
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);
    const window: Window = .{ .cols = 56, .rows = 26 };
    try app.openWorkList(window);
    _ = try app.handleOverlayKey(window, .down);
    const question = try store.createJob(.{ .goal = "New blocker" });
    defer question.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(question.id, claimed.rev, .{ .question = "Proceed?" });
    _ = app.refreshDelegations(1000);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 5), "› ◆ #2") != null);
    try std.testing.expect((try app.handleOverlayKey(window, .{ .char = 'd' })).mutated_store);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 5), "› ◆ #3") != null);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 25), "u Undo") != null);
    try std.testing.expect((try app.handleOverlayKey(window, .{ .char = 'u' })).mutated_store);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 5), "› ◆ #2") != null);
    try std.testing.expect((try app.handleOverlayKey(window, .{ .char = 'd' })).mutated_store);
    try std.testing.expect(!app.expireWorkUndo(8999));
    try std.testing.expect(app.expireWorkUndo(9000));
    try std.testing.expect(!(try app.handleOverlayKey(window, .{ .char = 'u' })).mutated_store);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 25), "Undo") == null);
    _ = try app.handleOverlayKey(window, .{ .char = 'd' });
    _ = try app.handleOverlayKey(window, .{ .char = 'a' });
    _ = try app.handleOverlayKey(window, .{ .char = 'y' });
    try std.testing.expect((try app.handleOverlayKey(window, .enter)).mutated_store);
    try std.testing.expect((try app.handleOverlayKey(window, .{ .char = 'd' })).mutated_store);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 25), "All caught up") != null);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 3), "#4") != null);
}

test "a replacement child question keeps an unsent answer draft and never retargets it" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const parent = try store.createJob(.{ .goal = "Parent" });
    defer parent.deinit(allocator);
    const child = try store.createJob(.{ .goal = "Child", .parent_id = parent.id, .recipient_kind = .delegation, .recipient_job_id = parent.id });
    defer child.deinit(allocator);
    const first = (try store.claimNextQueued()).?;
    defer first.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(child.id, claimed.rev, .{ .question = "Old question?" });
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);
    const window: Window = .{ .cols = 56, .rows = 26 };
    _ = app.addPendingSlice("chat draft");
    _ = app.moveCursorLeft();
    const caret = app.composer.cursor;
    try app.openWorkList(window);
    _ = try app.handleOverlayKey(window, .{ .char = 'a' });
    for ("old answer") |byte| _ = try app.handleOverlayKey(window, .{ .char = byte });
    _ = try store.appendEvent(child.id, .question, "New question?");
    _ = app.refreshDelegations(1000);
    try std.testing.expect(!(try app.handleOverlayKey(window, .enter)).mutated_store);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 25), "Answer #2") != null);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 25), "old answer") != null);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 24), "Nothing sent") != null);
    _ = try app.handleOverlayKey(window, .escape);
    _ = try app.handleOverlayKey(window, .{ .char = 'a' });
    for ("new answer") |byte| _ = try app.handleOverlayKey(window, .{ .char = byte });
    try std.testing.expect((try app.handleOverlayKey(window, .enter)).mutated_store);
    _ = try app.handleOverlayKey(window, .escape);
    try std.testing.expectEqualStrings("chat draft", app.pendingText());
    try std.testing.expectEqual(caret, app.composer.cursor);
    const transcript = (try store.snapshotTranscript(child.id)).?;
    defer transcript.deinit(allocator);
    var answers: usize = 0;
    for (transcript.events) |event| {
        if (event.kind != .answer) continue;
        answers += 1;
        try std.testing.expectEqualStrings("new answer", event.text);
    }
    try std.testing.expectEqual(@as(usize, 1), answers);
}

test "Work Active tab shows running jobs across repos and Recent tab remains read only" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const control_dir = try tmp.dir.createDirPathOpen(io, "control", .{});
    var store = try assistant_store_mod.Store.open(allocator, io, control_dir);
    defer store.deinit();
    const active = try store.createJob(.{ .goal = "API work", .repo_root = "/example/api" });
    defer active.deinit(allocator);
    const other = try store.createJob(.{ .goal = "Frontend work", .repo_root = "/example/web", .location = .remote });
    defer other.deinit(allocator);
    const done = try store.createJob(.{ .goal = "Historical result", .repo_root = "/example/web" });
    defer done.deinit(allocator);
    for (0..3) |_| {
        const claimed = (try store.claimNextQueued()).?;
        defer claimed.deinit(allocator);
    }
    _ = try store.applyStepOutcome(done.id, 0, .{ .finish = "Complete" });
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);
    const window: Window = .{ .cols = 104, .rows = 26 };
    try app.openWorkList(window);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 3), "API work") != null);
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 4), "Frontend work") != null);
    _ = try app.handleOverlayKey(window, .{ .char = ']' });
    try std.testing.expect(std.mem.find(u8, app.rowText(window, 2), "Historical result") != null);
    try std.testing.expect(!app.overlayAcceptsText());
    try std.testing.expect(!(try app.handleOverlayKey(window, .{ .char = 's' })).dirty);
    try std.testing.expect(!(try app.handleOverlayKey(window, .{ .char = 'd' })).mutated_store);
    _ = try app.handleOverlayKey(window, .enter);
    try std.testing.expect(!app.hasOverlay());
    try std.testing.expect(app.active_thread != null);
    try std.testing.expectEqualStrings(done.id, app.active_thread.?.delegation_id);
    try std.testing.expect(!(try app.handleThreadKey(window, .{ .char = 's' })).dirty);
    try std.testing.expect(!(try app.handleThreadKey(window, .{ .char = 'd' })).mutated_store);
    _ = try app.handleThreadKey(window, .escape);
    try std.testing.expect(app.active_thread == null);
}

test "Assistant caps prose without narrowing code and diffs in docked and idle wide chat" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setAssistantMode(true);
    app.setColor(false);
    app.setLayoutMode(.plain);
    const prose = "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMN";
    const code = "987654321098765432109876543210987654321098765432109876543210987654321098765432109876543210";
    try app.appendEntry(.assistant_prose, prose ++ "\n\n\x60\x60\x60zig\n" ++ code ++ "\n\x60\x60\x60\n\n\x60\x60\x60diff\n+" ++ code ++ "\n\x60\x60\x60");
    const window: Window = .{ .cols = 132, .rows = 20 };
    for (0..2) |index| {
        if (index == 1) try std.testing.expect(app.toggleWorkRail(window));
        try app.prepareLayout(window.cols);
        var fenced_lines: usize = 0;
        var prose_lines: usize = 0;
        for (app.rendered_rows.items) |row| {
            if (std.mem.find(u8, row.plain, code) != null) fenced_lines += 1;
            if (row.plain.len > 0 and std.ascii.isUpper(row.plain[0])) {
                prose_lines += 1;
                try std.testing.expect(displayWidth(row.plain) <= 76);
            }
        }
        try std.testing.expectEqual(@as(usize, 2), fenced_lines);
        try std.testing.expectEqual(@as(usize, 2), prose_lines);
    }
}

test "armed timers, watches, barriers and loops stay visible at all rail breakpoints" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    store.now_ms_override = 10_000;
    const timer = try store.createJob(.{ .goal = "Timer", .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 40_000 } } } });
    defer timer.deinit(allocator);
    const watch = try store.createJob(.{ .goal = "Watch", .workflow = .{ .wake = .{ .trigger = .{ .watch = .{
        .cmd = "status",
        .interval_ms = 5_000,
        .timeout_ms = 30_000,
    } } } } });
    defer watch.deinit(allocator);
    try std.testing.expect(try store.recordWorkflowEvent(watch.id, 0, .{ .wake_probe = .{
        .exit_code = 0,
        .output_hash = "stable",
        .changed = false,
        .next_probe_ms = 15_000,
    } }));
    const barrier = try store.createJob(.{ .goal = "Barrier", .workflow = .{ .wake = .{ .trigger = .{ .barrier = .{ .after = &.{timer.id} } } } } });
    defer barrier.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    for ([_]usize{ 97, 98, 117, 118, 136 }, [_]side_rail.Mode{ .hidden, .compact, .compact, .wide, .wide }) |cols, mode| {
        const window: Window = .{ .rows = 26, .cols = cols };
        try app.prepareLayout(cols);
        const dock = app.workDock(cols);
        try std.testing.expectEqual(mode, dock.mode);
        var rendered: std.ArrayList(u8) = .empty;
        if (mode == .hidden) {
            const cue = app.work_row_text.?;
            try std.testing.expect(std.mem.indexOf(u8, cue, "3 armed") != null);
            try std.testing.expect(codeshape.displayWidth(cue) <= cols);
            try app.openWorkList(window);
            for (app.rendered_overlay.?.rows) |line| {
                try std.testing.expect(codeshape.displayWidth(line) <= cols);
                try rendered.appendSlice(tmp, line);
            }
            _ = app.closeOverlay(window);
            for ([_][]const u8{ "◷ #1", "◎ #2", "⫘ #3", "in 30s", "in 5s", "after 0/1" }) |label| {
                try std.testing.expect(std.mem.indexOf(u8, rendered.items, label) != null);
            }
        } else {
            const view = side_rail.View.init(mode, window.rows, app.work_projection, app.railContext());
            for (0..window.rows) |row| {
                const line = try side_rail.renderRow(tmp, view.rowAt(app.rail, row), dock.cols, null, false, 10_000);
                try std.testing.expect(codeshape.displayWidth(line) <= dock.cols - 1);
                try rendered.appendSlice(tmp, line);
            }
            for ([_][]const u8{ "◷ Timer", "◎ Watch", "◷ Barrier" }) |label| {
                try std.testing.expect(std.mem.indexOf(u8, rendered.items, label) != null);
            }
            try std.testing.expect(std.mem.indexOf(u8, rendered.items, "⫘") == null);
            if (mode == .wide) {
                for ([_][]const u8{ "30s", "5s", "0/1" }) |badge| {
                    try std.testing.expect(std.mem.indexOf(u8, rendered.items, badge) != null);
                }
            }
        }
    }
    const window: Window = .{ .rows = 26, .cols = 118 };
    try std.testing.expectEqual(@as(?i32, 1000), app.countdownPollMs(window, 10_000));
    try std.testing.expect(app.tickWorkCountdown(window, 11_000));
    try std.testing.expect(std.mem.indexOf(u8, app.work_row_text.?, "In 29s") != null);

    const view = side_rail.View.init(.wide, window.rows, app.work_projection, app.railContext());
    for (0..window.rows) |row| {
        const item = view.rowAt(app.rail, row);
        if (item != .job or item.job.entry.numeric_id != timer.numeric_id) continue;
        try std.testing.expect(app.handleMouse(window, .press, row, 0));
        break;
    }
    try std.testing.expect(app.hasActiveThread());
    try std.testing.expectEqualStrings(timer.id, app.activeThreadId().?);
    const thread = &app.active_thread.?;
    var header_joined: std.ArrayList(u8) = .empty;
    for (0..thread.header_row_count) |r| {
        try header_joined.appendSlice(tmp, thread.header_rows[r]);
        try header_joined.append(tmp, '\n');
    }
    for ([_][]const u8{ "← Main chat", "[r] Run now", "[z] Snooze", "[s] Steer", "[c] Cancel" }) |label| {
        try std.testing.expect(std.mem.indexOf(u8, header_joined.items, label) != null);
    }
    var snooze_hit: ?ThreadActionHit = null;
    for (thread.header_hits.items) |hit| {
        if (hit.action == .snooze) {
            snooze_hit = hit;
            break;
        }
    }
    try std.testing.expect(snooze_hit != null);
    const snooze_col = snooze_hit.?.start_col + app.workDock(window.cols).chatOffset();
    try std.testing.expect(app.handleMouse(window, .press, snooze_hit.?.row, snooze_col));
    const snoozed = (try store.snapshotTranscript(timer.id)).?;
    defer snoozed.deinit(allocator);
    try std.testing.expectEqual(.scheduled, snoozed.state);
    try std.testing.expectEqual(@as(i64, 1_810_000), snoozed.workflow.wake.?.trigger.run_after_ms.?);
}

test "opening a wake shows its packet and follows the recorded parent and root" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const root = try store.createJob(.{ .title = "Original audit", .goal = "Audit cache" });
    defer root.deinit(allocator);
    const parent = try store.createJob(.{ .title = "Follow-up", .goal = "Inspect cache", .parent_id = root.id });
    defer parent.deinit(allocator);
    const job = try store.createJob(.{ .parent_id = parent.id, .goal = "Unused original goal", .workflow = .{
        .wake = .{},
        .handoff_packet = .{ .goal = "Check hit rate", .refs = &.{"notes/cache.md"}, .stop_condition = "Hit rate recorded", .state_file = "state.json" },
    } });
    defer job.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);
    const window: Window = .{ .rows = 16, .cols = 65 };
    try std.testing.expect(try app.openDelegationThread(window, "#3", null));
    const geom = app.frameGeometry(window);
    for ([_][]const u8{ "Handoff packet", "Check hit rate", "notes/cache.md", "Hit rate recorded", "state.json", "Follow-up", "Original audit" }) |text| {
        var found = false;
        for (app.active_thread.?.rendered_rows.items) |row| {
            if (std.mem.indexOf(u8, row.plain, text) != null) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }
    const chat_off = geom.dock.chatOffset();
    for ([_][]const u8{ parent.id, root.id }) |target| {
        const cur_geom = app.frameGeometry(window);
        var clicked = false;
        for (app.active_thread.?.rendered_links.items) |span| {
            if (!std.mem.eql(u8, span.delegation_id, target)) continue;
            const screen_row = cur_geom.layout.first_message_row + (span.rendered_row - cur_geom.first_visible_row);
            try std.testing.expect(app.handleMouse(window, .press, screen_row, chat_off + span.start_col));
            clicked = true;
            break;
        }
        try std.testing.expect(clicked);
        try std.testing.expectEqualStrings(target, app.activeThreadId().?);
    }
}

test {
    std.testing.refAllDecls(side_rail);
}

test "rail row 0 returns to main assistant chat and rail footer clicks open work list or hide rail" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const job = try store.createJob(.{ .goal = "Inspect rail", .title = "Inspect rail footer" });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);

    const window: Window = .{ .rows = 24, .cols = 132 };
    try app.prepareLayout(window.cols);

    const view = side_rail.View.init(.wide, window.rows, app.work_projection, app.railContext());
    try std.testing.expect(view.rowAt(app.rail, 0) == .assistant);
    try std.testing.expect(view.rowAt(app.rail, 1) == .rule);
    try std.testing.expect(view.rowAt(app.rail, 2) == .section);
    try std.testing.expect(view.rowAt(app.rail, 3) == .job);

    try std.testing.expect(app.handleMouse(window, .press, 3, 4));
    try std.testing.expect(app.hasActiveThread());
    try std.testing.expectEqual(@as(?u64, job.numeric_id), app.rail.selected);

    try std.testing.expect(app.handleMouse(window, .press, 0, 4));
    try std.testing.expect(!app.hasActiveThread());
    try std.testing.expectEqual(@as(?u64, null), app.rail.selected);

    const footer_row = window.rows - 1;
    try std.testing.expect(app.handleMouse(window, .press, footer_row, 4));
    try std.testing.expect(app.overlay == .work_list);
    _ = app.closeOverlay(window);

    try std.testing.expect(app.handleMouse(window, .press, footer_row, 20));
    try std.testing.expectEqual(side_rail.Override.collapsed, app.rail.visibility);
    try std.testing.expectEqual(side_rail.Mode.hidden, app.workDock(window.cols).mode);
}

test "dragging the Work rail divider resizes rail and chat width, enforces bounds, preserves width across resize, and double-click resets to auto" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const job = try store.createJob(.{ .goal = "Trace layout", .title = "Long worker title that reveals more text when widened" });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);
    try app.appendEntry(
        .assistant_prose,
        \\A detailed paragraph that wraps smoothly whenever the chat pane narrows or widens during a live sidebar drag.
        \\
        \\```zig
        \\const very_long_identifier_for_wrapping_check = "012345678901234567890123456789012345678901234567890123456789";
        \\```
        ,
    );

    const wide: Window = .{ .rows = 24, .cols = 132 };
    try app.prepareLayout(wide.cols);
    try std.testing.expectEqual(@as(usize, 33), app.workDock(wide.cols).cols);
    try std.testing.expectEqual(@as(usize, 98), app.rendered_width);

    try std.testing.expect(app.handleMouseAt(wide, .press, 4, 33, 1000));
    try std.testing.expect(app.rail.resizing);
    try std.testing.expect(app.rail.selected == null);
    try std.testing.expect(!app.hasSelection());

    try std.testing.expect(app.handleMouseAt(wide, .drag, 4, 58, 1020));
    try std.testing.expectEqual(@as(?usize, 58), app.rail.preferred_width);
    try std.testing.expectEqual(@as(usize, 58), app.workDock(wide.cols).cols);
    try app.prepareLayout(wide.cols);
    try std.testing.expectEqual(@as(usize, 73), app.rendered_width);
    for (app.rendered_rows.items) |row| {
        try std.testing.expect(displayWidth(row.plain) <= 73);
    }

    try std.testing.expect(app.handleMouseAt(wide, .drag, 4, 120, 1040));
    try std.testing.expectEqual(@as(usize, 66), app.workDock(wide.cols).cols);
    try app.prepareLayout(wide.cols);
    try std.testing.expectEqual(@as(usize, 65), app.rendered_width);
    try std.testing.expect(!app.handleMouseAt(wide, .drag, 4, 125, 1050));

    try std.testing.expect(app.handleMouseAt(wide, .drag, 4, 4, 1060));
    try std.testing.expectEqual(side_rail.min_width, app.workDock(wide.cols).cols);
    try std.testing.expectEqual(side_rail.Mode.compact, app.workDock(wide.cols).mode);
    try app.prepareLayout(wide.cols);
    try std.testing.expectEqual(@as(usize, 132 - side_rail.min_width - 1), app.rendered_width);

    try std.testing.expect(app.handleMouseAt(wide, .drag, 4, 58, 1080));
    try std.testing.expect(app.handleMouseAt(wide, .release, 4, 58, 1100));
    try std.testing.expect(!app.rail.resizing);
    try std.testing.expectEqual(@as(?usize, 58), app.rail.preferred_width);

    const compact: Window = .{ .rows = 24, .cols = 104 };
    app.resize(wide, compact);
    try std.testing.expectEqual(@as(usize, 52), app.workDock(compact.cols).cols);
    try std.testing.expectEqual(@as(?usize, 58), app.rail.preferred_width);

    const narrow: Window = .{ .rows = 24, .cols = 84 };
    app.resize(compact, narrow);
    try std.testing.expectEqual(@as(usize, 0), app.workDock(narrow.cols).cols);
    try std.testing.expectEqual(@as(?usize, 58), app.rail.preferred_width);

    app.resize(narrow, wide);
    try std.testing.expectEqual(@as(usize, 58), app.workDock(wide.cols).cols);
    try std.testing.expectEqual(@as(usize, 73), app.rendered_width);

    try std.testing.expect(app.handleMouseAt(wide, .press, 5, 58, 2000));
    try std.testing.expect(app.handleMouseAt(wide, .release, 5, 58, 2040));
    try std.testing.expect(app.handleMouseAt(wide, .press, 5, 58, 2600));
    try std.testing.expect(app.handleMouseAt(wide, .release, 5, 58, 2640));
    try std.testing.expectEqual(@as(?usize, 58), app.rail.preferred_width);

    try std.testing.expect(app.handleMouseAt(wide, .press, 5, 58, 2800));
    try std.testing.expect(!app.rail.resizing);
    try std.testing.expectEqual(@as(?usize, null), app.rail.preferred_width);
    try std.testing.expectEqual(@as(usize, 33), app.workDock(wide.cols).cols);
    try std.testing.expectEqual(@as(usize, 98), app.rendered_width);
    try std.testing.expect(!app.handleMouseAt(wide, .release, 5, 58, 2840));
}

test "narrow-screen work_row refreshes live counts and title across delegation lifecycle transitions" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    store.now_ms_override = 10_000;

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);

    const narrow: Window = .{ .rows = 24, .cols = 80 };
    app.last_window = narrow;
    try app.prepareLayout(narrow.cols);
    try std.testing.expectEqual(side_rail.Mode.hidden, app.workDock(narrow.cols).mode);
    try std.testing.expectEqual(@as(?usize, null), app.layoutFor(narrow).work_row);
    try std.testing.expect(app.work_row_text == null);

    const first = try store.createJob(.{ .title = "Audit cache", .goal = "Inspect cache hit rate" });
    defer first.deinit(allocator);
    try std.testing.expect(app.refreshDelegations(10_000));
    try std.testing.expect(app.layoutFor(narrow).work_row != null);
    try std.testing.expectEqualStrings(" Work · Audit cache · queued · Ctrl+T ›", app.work_row_text.?);

    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    try std.testing.expect(app.refreshDelegations(10_000));
    try std.testing.expectEqualStrings(" Work · Audit cache · running · Ctrl+T ›", app.work_row_text.?);

    const second = try store.createJob(.{ .title = "Check deploy", .goal = "Verify rollout" });
    defer second.deinit(allocator);
    try std.testing.expect(app.refreshDelegations(10_000));
    try std.testing.expectEqualStrings(" Work · 1 running · 1 queued · Ctrl+T ›", app.work_row_text.?);

    const timer = try store.createJob(.{
        .title = "Timer",
        .goal = "Check later",
        .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 40_000 } } },
    });
    defer timer.deinit(allocator);
    try std.testing.expect(app.refreshDelegations(10_000));
    try std.testing.expectEqualStrings(" Work · 1 running · 1 queued · 1 armed · ◷ #3 In 30s · Ctrl+T ›", app.work_row_text.?);

    try std.testing.expectEqual(.applied, try store.applyStepOutcome(first.id, claimed.rev, .{
        .question = "Keep existing cache TTL?",
    }));
    try std.testing.expect(app.refreshDelegations(10_000));
    try std.testing.expectEqualStrings(" Work · 1 need you · 1 queued · 1 armed · ◷ #3 In 30s · Ctrl+T ›", app.work_row_text.?);

    const c1 = try store.cancelJob(first.id);
    defer allocator.free(c1);
    const c2 = try store.cancelJob(second.id);
    defer allocator.free(c2);
    const c3 = try store.cancelJob(timer.id);
    defer allocator.free(c3);
    try std.testing.expect(app.refreshDelegations(10_000));
    try std.testing.expect(app.work_row_text == null);
    try std.testing.expectEqual(@as(?usize, null), app.layoutFor(narrow).work_row);
}

test "Rex file links suppress OSC 8 only on eligible workspace files while preserving web links and non-Rex OSC 8" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "pub fn main() void {}\n" });

    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_path = ws_buf[0..try tmp.dir.realPath(io, &ws_buf)];
    const msg = try std.fmt.allocPrint(
        allocator,
        "Check [main.zig](file://{s}/main.zig#L12) and [docs](https://example.com/docs) and [missing](file://{s}/nope.zig).",
        .{ ws_path, ws_path },
    );
    defer allocator.free(msg);

    const window: Window = .{ .rows = 24, .cols = 80 };

    var app = App.init(allocator);
    defer app.deinit();
    try app.appendEntry(.assistant_prose, msg);
    try app.prepareLayout(window.cols);

    try std.testing.expectEqual(@as(usize, 0), app.rendered_file_links.items.len);
    var saw_non_rex_file = false;
    var saw_non_rex_web = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.text, "\x1b]8;;file://") != null) saw_non_rex_file = true;
        if (std.mem.indexOf(u8, row.text, "\x1b]8;;https://example.com/docs\x1b\\") != null) saw_non_rex_web = true;
    }
    try std.testing.expect(saw_non_rex_file);
    try std.testing.expect(saw_non_rex_web);

    try app.setRexFileLinks(io, ws_path, true);
    try app.prepareLayout(window.cols);

    try std.testing.expectEqual(@as(usize, 1), app.rendered_file_links.items.len);
    const span = app.rendered_file_links.items[0];
    try std.testing.expectEqual(@as(?usize, 12), span.line);

    const eligible_osc = try std.fmt.allocPrint(allocator, "\x1b]8;;file://{s}/main.zig#L12\x1b\\", .{ws_path});
    defer allocator.free(eligible_osc);
    var saw_rex_web = false;
    var docs_row_idx: ?usize = null;
    var docs_col: usize = 0;
    for (app.rendered_rows.items, 0..) |row, r_idx| {
        try std.testing.expect(std.mem.indexOf(u8, row.text, eligible_osc) == null);
        if (std.mem.indexOf(u8, row.text, "\x1b]8;;https://example.com/docs\x1b\\") != null) {
            saw_rex_web = true;
            if (std.mem.indexOf(u8, row.plain, "docs")) |pos| {
                docs_row_idx = r_idx;
                docs_col = displayWidth(row.plain[0..pos]);
            }
        }
    }
    try std.testing.expect(saw_rex_web);
    const layout = app.layoutFor(window);
    const vrow = layout.first_message_row + docs_row_idx.?;
    const docs_pos = docs_col;
    _ = app.handleMouse(window, .press, vrow, docs_pos);
    _ = app.handleMouse(window, .release, vrow, docs_pos);
    try std.testing.expect(app.takePendingFileOpen() == null);
}

test "Rex file links track wrapped labels and wide Unicode display columns for click vs drag, scroll, resize, and keyboard activation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "guide.md", .data = "# guide\n" });

    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_path = ws_buf[0..try tmp.dir.realPath(io, &ws_buf)];
    const uri = try std.fmt.allocPrint(allocator, "file://{s}/guide.md#L3", .{ws_path});
    defer allocator.free(uri);

    const msg = try std.fmt.allocPrint(
        allocator,
        "日本語 [長いリンク]({s})\n\n[日本語の長いファイルリンクlabel_end]({s})",
        .{ uri, uri },
    );
    defer allocator.free(msg);

    var app = App.init(allocator);
    defer app.deinit();
    try app.setRexFileLinks(io, ws_path, true);
    try app.appendEntry(.assistant_prose, msg);

    const narrow: Window = .{ .rows = 24, .cols = 22 };
    try app.prepareLayout(narrow.cols);

    try std.testing.expect(app.rendered_file_links.items.len >= 3);
    const wide_prefix_span = app.rendered_file_links.items[0];
    try std.testing.expectEqual(@as(usize, 7), wide_prefix_span.start_col);
    try std.testing.expectEqual(@as(usize, 17), wide_prefix_span.end_col);

    const first_span = app.rendered_file_links.items[1];
    const second_span = app.rendered_file_links.items[2];
    try std.testing.expect(first_span.rendered_row < second_span.rendered_row);
    try std.testing.expect(first_span.anchor().eql(second_span.anchor()));
    for (app.rendered_rows.items) |row| {
        try std.testing.expect(std.mem.indexOf(u8, row.text, "\x1b]8;") == null);
    }

    const layout = app.layoutFor(narrow);
    const wide_vrow = layout.first_message_row + wide_prefix_span.rendered_row;
    const row0 = layout.first_message_row + first_span.rendered_row;
    const row1 = layout.first_message_row + second_span.rendered_row;

    _ = app.handleMouse(narrow, .press, wide_vrow, 6);
    _ = app.handleMouse(narrow, .release, wide_vrow, 6);
    try std.testing.expect(app.takePendingFileOpen() == null);

    _ = app.handleMouse(narrow, .press, wide_vrow, 17);
    _ = app.handleMouse(narrow, .release, wide_vrow, 17);
    try std.testing.expect(app.takePendingFileOpen() == null);

    _ = app.handleMouse(narrow, .press, row1, second_span.start_col);
    _ = app.handleMouse(narrow, .release, row1, second_span.start_col);
    const clicked_uri = app.takePendingFileOpen() orelse return error.TestUnexpectedResult;
    defer allocator.free(clicked_uri);
    try std.testing.expectEqualStrings(uri, clicked_uri);

    _ = app.handleMouse(narrow, .press, row0, first_span.start_col);
    _ = app.handleMouse(narrow, .drag, row0, first_span.start_col + 2);
    _ = app.handleMouse(narrow, .release, row0, first_span.start_col + 2);
    try std.testing.expect(app.takePendingFileOpen() == null);
    try std.testing.expect(app.hasSelection());
    _ = app.clearSelection();

    _ = app.handleMouse(narrow, .press, row0, first_span.start_col);
    const wider: Window = .{ .rows = 24, .cols = 60 };
    app.resize(narrow, wider);
    _ = app.handleMouse(wider, .release, row0, first_span.start_col);
    try std.testing.expect(app.takePendingFileOpen() == null);

    for (0..25) |_| {
        try app.appendEntry(.assistant_prose, "filler line for scrolling");
    }
    const tall_win: Window = .{ .rows = 12, .cols = 40 };
    try app.prepareLayout(tall_win.cols);
    _ = app.scrollToTop(tall_win);
    const top_layout = app.layoutFor(tall_win);
    const top_first = app.firstVisibleRow(top_layout.history_rows);
    const link_span = app.rendered_file_links.items[0];
    const link_vrow = top_layout.first_message_row + (link_span.rendered_row - top_first);
    _ = app.handleMouse(tall_win, .press, link_vrow, link_span.start_col);
    _ = app.scrollBy(tall_win, 2);
    _ = app.handleMouse(tall_win, .release, link_vrow, link_span.start_col);
    try std.testing.expect(app.takePendingFileOpen() == null);

    try std.testing.expect(app.cycleFocusedLink(tall_win, true));
    try std.testing.expect(app.hasFocusedLink());
    try std.testing.expect(try app.openFocusedLink(tall_win));
    const kb_uri = app.takePendingFileOpen() orelse return error.TestUnexpectedResult;
    defer allocator.free(kb_uri);
    try std.testing.expectEqualStrings(uri, kb_uri);
}

test "Work inspector quick-pick answers via Store.answerDecision and rejects stale WorkGuard when question changes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    const ref = try store.createJob(.{ .title = "Approval gate", .goal = "Decide next step" });
    defer ref.deinit(allocator);
    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);
    _ = try store.applyStepOutcome(c1.id, c1.rev, .{
        .question_with_choices = .{
            .text = "Approve staging deploy?",
            .choices = &.{ "Approve staging", "Abort" },
        },
    });

    var app = App.init(allocator);
    defer app.deinit();
    app.delegation_store = &store;
    const win: Window = .{ .rows = 24, .cols = 100 };

    try std.testing.expect(try app.openDelegationThread(win, ref.id, null));

    {
        var proj = try store.workProjection();
        defer proj.deinit();
        const old_entry = proj.find(ref.id).?;
        const r = try store.answerDecision(ref.id, old_entry.guard, "Abort");
        defer r.deinit(allocator);
        const c2 = (try store.claimNextQueued()).?;
        defer c2.deinit(allocator);
        _ = try store.applyStepOutcome(c2.id, c2.rev, .{
            .question_with_choices = .{
                .text = "Drop production database?",
                .choices = &.{ "Delete DB", "Keep DB" },
            },
        });
    }

    const stale_res = try app.handleThreadKey(win, .{ .char = '1' });
    try std.testing.expect(stale_res.dirty);
    try std.testing.expect(!stale_res.mutated_store);
    {
        const tr = (try store.snapshotTranscript(ref.id)).?;
        defer tr.deinit(allocator);
        try std.testing.expectEqual(assistant_store_mod.JobState.needs_you, tr.state);
        try std.testing.expectEqualStrings("Drop production database?", tr.blocker_text);
    }

    const ok_res = try app.handleThreadKey(win, .{ .char = '2' });
    try std.testing.expect(ok_res.dirty);
    try std.testing.expect(ok_res.mutated_store);
    {
        const tr = (try store.snapshotTranscript(ref.id)).?;
        defer tr.deinit(allocator);
        try std.testing.expectEqual(assistant_store_mod.JobState.queued, tr.state);
        try std.testing.expectEqual(@as(usize, 0), tr.question_choices.len);
        const last = tr.events[tr.events.len - 1];
        try std.testing.expectEqual(assistant_store_mod.EventKind.answer, last.kind);
        try std.testing.expectEqualStrings("Keep DB", last.text);
    }
}

test "queued user entry renders warm amber band until processed and emits no ANSI when color is disabled" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try std.testing.expect(!std.mem.eql(u8, user_band_bg, queued_user_band_bg));

    try sendText(&app, "processed msg");
    for ("queued follow-up") |byte| app.addPendingByte(byte);
    try app.sendQueued();

    try std.testing.expect(!app.entries.items[0].queued);
    try std.testing.expect(app.entries.items[1].queued);

    const window = Window{ .rows = 10, .cols = 32 };
    try app.prepareLayout(window.cols);
    const first_row = app.frameGeometry(window).layout.first_message_row;
    const processed_row = app.rowText(window, first_row);
    const queued_row = app.rowText(window, first_row + 2);

    try std.testing.expect(std.mem.startsWith(u8, processed_row, user_band_bg ++ " processed msg"));
    try std.testing.expect(std.mem.endsWith(u8, processed_row, ansi_reset));
    try std.testing.expect(std.mem.startsWith(u8, queued_row, queued_user_band_bg ++ " queued follow-up"));
    try std.testing.expect(std.mem.endsWith(u8, queued_row, ansi_reset));
    try std.testing.expectEqual(window.cols, displayWidth(queued_row));

    const version_before = app.version;
    try std.testing.expect(app.markQueuedUsersProcessed(1));
    try std.testing.expect(!app.entries.items[1].queued);
    try std.testing.expect(app.version > version_before);

    try app.prepareLayout(window.cols);
    const flipped_row = app.rowText(window, first_row + 2);
    try std.testing.expect(std.mem.startsWith(u8, flipped_row, user_band_bg ++ " queued follow-up"));
    try std.testing.expect(std.mem.endsWith(u8, flipped_row, ansi_reset));

    const png = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };
    try app.appendQueuedUserWithImages("mono queued", &.{.{ .format = .png, .bytes = &png }});
    app.setColor(false);
    try app.prepareLayout(window.cols);
    for (app.rendered_rows.items) |row| {
        try std.testing.expect(std.mem.indexOfScalar(u8, row.text, 0x1b) == null);
    }
    var saw_mono = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.text, "mono queued") != null) saw_mono = true;
    }
    try std.testing.expect(saw_mono);
}

test "Work Recent preview scrolls with Tab/j/k/PgDn/g/G, hover wheel, resets on item switch, and yanks clean output" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    var long_out: std.ArrayList(u8) = .empty;
    defer long_out.deinit(allocator);
    for (1..40) |n| {
        try long_out.print(allocator, "Output row {d}: verification details for audit\n", .{n});
    }

    store.now_ms_override = 10_000;
    const first = try store.createJob(.{ .title = "First completed", .goal = "First" });
    defer first.deinit(allocator);
    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);
    _ = try store.applyStepOutcome(c1.id, c1.rev, .{ .finish = "Short summary" });

    store.now_ms_override = 20_000;
    const second = try store.createJob(.{ .title = "Second completed", .goal = "Second" });
    defer second.deinit(allocator);
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);
    _ = try store.applyStepOutcome(c2.id, c2.rev, .{ .finish = long_out.items });

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);

    const win: Window = .{ .rows = 18, .cols = 104 };
    try app.openWorkList(win);
    try std.testing.expectEqual(delegation_ui.WorkTab.recent, app.overlay.work_list.tab);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.list, app.overlay.work_list.focus);

    try std.testing.expect((try app.handleOverlayKey(win, .tab)).dirty);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.preview, app.overlay.work_list.focus);
    try std.testing.expect((try app.handleOverlayKey(win, .{ .char = 'j' })).dirty);
    try std.testing.expectEqual(@as(usize, 1), app.overlay.work_list.preview_scroll);
    try std.testing.expect((try app.handleOverlayKey(win, .page_down)).dirty);
    try std.testing.expect(app.overlay.work_list.preview_scroll > 1);
    try std.testing.expect((try app.handleOverlayKey(win, .{ .char = 'g' })).dirty);
    try std.testing.expectEqual(@as(usize, 0), app.overlay.work_list.preview_scroll);

    try std.testing.expect((try app.handleOverlayKey(win, .escape)).dirty);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.list, app.overlay.work_list.focus);
    try std.testing.expect(app.hasOverlay());
    try std.testing.expect(app.handleOverlayScrollAt(win, 3, 5, 70));
    try std.testing.expectEqual(@as(usize, 3), app.overlay.work_list.preview_scroll);

    try std.testing.expect(app.handleOverlayScrollAt(win, 3, 5, 10));
    try std.testing.expectEqual(@as(usize, 0), app.overlay.work_list.preview_scroll);
    try std.testing.expectEqualStrings(first.id, app.overlay.work_list.mark().selected.?);

    _ = try app.handleOverlayKey(win, .{ .char = 'y' });
    try std.testing.expect(app.overlay.work_list.status_banner == null);
    const yanked = app.takePendingYank().?;
    defer yanked.deinit(allocator);
    try std.testing.expectEqualStrings("Short summary", yanked.text);
    try std.testing.expect(try app.reportYankResult(yanked.label, .copied_native));
    try std.testing.expect(std.mem.indexOf(u8, app.overlay.work_list.status_banner.?, "Copied output") != null);

    try std.testing.expect((try app.handleOverlayKey(win, .{ .char = '[' })).dirty);
    try std.testing.expectEqual(delegation_ui.WorkTab.now, app.overlay.work_list.tab);
    try std.testing.expect(app.overlay.work_list.status_banner == null);
    try std.testing.expect((try app.handleOverlayKey(win, .{ .char = ']' })).dirty);
    try std.testing.expectEqual(delegation_ui.WorkTab.recent, app.overlay.work_list.tab);
}

test "TranscriptPeek pages by viewport height, blocks 1-8 in evidence_view, and supports draft cursor editing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    var long_body: std.ArrayList(u8) = .empty;
    defer long_body.deinit(allocator);
    for (1..60) |n| {
        try long_body.print(allocator, "Diagnostic line {d} with details\n", .{n});
    }

    const ref = try store.createJob(.{ .title = "Approve rollout", .goal = long_body.items });
    defer ref.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{
        .question_with_choices = .{
            .text = "Approve staging rollout?",
            .choices = &.{ "Approve", "Hold" },
        },
    });

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);

    const tall: Window = .{ .rows = 28, .cols = 90 };
    try std.testing.expect(try app.openDelegationThread(tall, ref.id, null));

    _ = try app.handleThreadKey(tall, .top);
    try std.testing.expectEqual(@as(usize, 0), app.active_thread.?.scroll.manual.top);
    _ = try app.handleThreadKey(tall, .page_down);
    try std.testing.expect(app.active_thread.?.scroll.manual.top > 10);

    _ = try app.handleThreadKey(tall, .{ .char = 'a' });
    try std.testing.expect(app.activeThreadAcceptsText());
    try std.testing.expect(try app.pasteThreadDraftText(tall, "hello\nworld\r\nagain"));
    try std.testing.expectEqualStrings("hello world again", app.active_thread.?.input_buf.items);
    _ = try app.handleThreadKey(tall, .delete_word);
    try std.testing.expectEqualStrings("hello world ", app.active_thread.?.input_buf.items);
    _ = try app.handleThreadKey(tall, .top);
    _ = try app.handleThreadKey(tall, .right);
    _ = try app.handleThreadKey(tall, .delete_forward);
    try std.testing.expectEqualStrings("hllo world ", app.active_thread.?.input_buf.items);
}

test "Work list navigation after store version change refreshes projection without use-after-free" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    const first = try store.createJob(.{ .title = "First active job", .goal = "Do first" });
    defer first.deinit(allocator);
    const second = try store.createJob(.{ .title = "Second active job", .goal = "Do second" });
    defer second.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);

    const win: Window = .{ .rows = 20, .cols = 100 };
    try app.openWorkList(win);
    const initial_version = app.work_projection.?.version;

    const third = try store.createJob(.{ .title = "Third active job", .goal = "Do third" });
    defer third.deinit(allocator);
    try std.testing.expect(store.currentVersion() != initial_version);

    const down_res = try app.handleOverlayKey(win, .down);
    try std.testing.expect(down_res.dirty);
    try std.testing.expectEqual(store.currentVersion(), app.work_projection.?.version);
    try std.testing.expectEqualStrings(second.id, app.overlay.work_list.mark().selected.?);

    const fourth = try store.createJob(.{ .title = "Fourth active job", .goal = "Do fourth" });
    defer fourth.deinit(allocator);
    const j_res = try app.handleOverlayKey(win, .{ .char = 'j' });
    try std.testing.expect(j_res.dirty);
    try std.testing.expectEqualStrings(third.id, app.overlay.work_list.mark().selected.?);

    const bottom_res = try app.handleOverlayKey(win, .{ .char = 'G' });
    try std.testing.expect(bottom_res.dirty);
    try std.testing.expectEqualStrings(fourth.id, app.overlay.work_list.mark().selected.?);
}

test "Recent preview and yank expose full outcome past 2048 bytes while keeping compact context bounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    const sentinel = "SENTINEL_FINAL_LINE_PAST_2048_BYTES";
    var long_outcome: std.ArrayList(u8) = .empty;
    defer long_outcome.deinit(allocator);
    for (1..75) |line_no| {
        try long_outcome.print(allocator, "Outcome detail line {d:0>3}: verifying full output scroll and yank past 2048 bytes.\n", .{line_no});
    }
    try long_outcome.appendSlice(allocator, sentinel);
    try std.testing.expect(long_outcome.items.len > 2048);

    const job = try store.createJob(.{ .title = "Long audit", .goal = "Produce long report" });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(claimed.id, claimed.rev, .{ .finish = long_outcome.items });
    {
        var proj = try store.workProjection();
        defer proj.deinit();
        const entry = proj.find(job.id).?;
        try std.testing.expect(entry.recent);
        try std.testing.expect(entry.context.len <= 2048);
        try std.testing.expect(std.mem.indexOf(u8, entry.fullContext(), sentinel) != null);
    }

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);

    const win: Window = .{ .rows = 18, .cols = 104 };
    try app.openWorkList(win);
    try std.testing.expectEqual(delegation_ui.WorkTab.recent, app.overlay.work_list.tab);

    try std.testing.expect((try app.handleOverlayKey(win, .tab)).dirty);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.preview, app.overlay.work_list.focus);
    try std.testing.expect((try app.handleOverlayKey(win, .{ .char = 'G' })).dirty);
    try app.prepareOverlay(win);

    var saw_sentinel = false;
    for (app.rendered_overlay.?.rows) |row| {
        if (std.mem.indexOf(u8, row, sentinel) != null) {
            saw_sentinel = true;
            break;
        }
    }
    try std.testing.expect(saw_sentinel);

    _ = try app.handleOverlayKey(win, .{ .char = 'y' });
    const yanked = app.takePendingYank().?;
    defer yanked.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, yanked.text, sentinel) != null);
    try std.testing.expectEqualStrings(long_outcome.items, yanked.text);
}

test "Active tab at 40x10 refuses preview focus trap and keeps decisions answerable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    const dec_job = try store.createJob(.{ .title = "Approve deploy", .goal = "Decide rollout" });
    defer dec_job.deinit(allocator);
    const other_job = try store.createJob(.{ .title = "Background lint", .goal = "Run linter" });
    defer other_job.deinit(allocator);

    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);
    _ = try store.applyStepOutcome(c1.id, c1.rev, .{
        .question_with_choices = .{
            .text = "Deploy to staging?",
            .choices = &.{ "Ship now", "Hold" },
        },
    });
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);

    const tiny: Window = .{ .rows = 10, .cols = 40 };
    try app.openWorkList(tiny);
    try std.testing.expectEqual(delegation_ui.WorkTab.now, app.overlay.work_list.tab);
    try std.testing.expectEqual(@as(usize, 0), app.rendered_overlay.?.preview_viewport_lines);

    try std.testing.expect(!(try app.handleOverlayKey(tiny, .tab)).dirty);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.list, app.overlay.work_list.focus);
    try std.testing.expect(!(try app.handleOverlayKey(tiny, .right)).dirty);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.list, app.overlay.work_list.focus);

    try std.testing.expect((try app.handleOverlayKey(tiny, .{ .char = 'j' })).dirty);
    try std.testing.expectEqualStrings(other_job.id, app.overlay.work_list.mark().selected.?);
    try std.testing.expect((try app.handleOverlayKey(tiny, .{ .char = 'k' })).dirty);
    try std.testing.expectEqualStrings(dec_job.id, app.overlay.work_list.mark().selected.?);

    const wide: Window = .{ .rows = 20, .cols = 104 };
    try std.testing.expect((try app.handleOverlayKey(wide, .tab)).dirty);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.preview, app.overlay.work_list.focus);
    try std.testing.expect((try app.handleOverlayKey(tiny, .{ .char = 'j' })).dirty);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.list, app.overlay.work_list.focus);
    try std.testing.expectEqualStrings(other_job.id, app.overlay.work_list.mark().selected.?);

    try std.testing.expect((try app.handleOverlayKey(tiny, .{ .char = 'k' })).dirty);
    const blind_res = try app.handleOverlayKey(tiny, .{ .char = '1' });
    try std.testing.expect(!blind_res.mutated_store);
    try std.testing.expect((try app.handleOverlayKey(tiny, .enter)).dirty);
    try std.testing.expect(!app.hasOverlay());
    try std.testing.expect(app.active_thread != null);
    const pick_res = try app.handleThreadKey(tiny, .{ .char = '1' });
    try std.testing.expect(pick_res.mutated_store);
    const tr = (try store.snapshotTranscript(dec_job.id)).?;
    defer tr.deinit(allocator);
    try std.testing.expectEqualStrings("Ship now", tr.events[tr.events.len - 1].text);
}

test "slash autocomplete lists user-invocable /skill:<name> entries, omits hidden skills, and completes cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "home/.agents/skills/codexbar-usage");
    try tmp.dir.createDirPath(io, "repo/.agents/skills/private-bg");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.agents/skills/codexbar-usage/SKILL.md",
        .data = "---\n" ++
            "name: codexbar-usage\n" ++
            "description: Reports remaining AI usage — quotas and reset windows.\n" ++
            "---\n" ++
            "Run codexbar.\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.agents/skills/private-bg/SKILL.md",
        .data = "---\n" ++
            "name: private-bg\n" ++
            "description: Background only skill.\n" ++
            "user-invocable: false\n" ++
            "---\n" ++
            "Never show in slash menu.\n",
    });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const repo_dir = try std.fs.path.join(allocator, &.{ root_buf[0..root_len], "repo" });
    defer allocator.free(repo_dir);
    const home_dir = try std.fs.path.join(allocator, &.{ root_buf[0..root_len], "home" });
    defer allocator.free(home_dir);

    const catalog = try skills_mod.discover(allocator, io, .{ .cwd = repo_dir, .home_dir = home_dir });
    defer catalog.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.color = false;
    try std.testing.expect(!(try app.setSlashSkillsFromCatalog(catalog)));
    const window: Window = .{ .rows = 14, .cols = 72 };

    for ("/skill:") |byte| app.addPendingByte(byte);
    try std.testing.expect(app.hasVisibleSlashMenu(window));
    try std.testing.expectEqual(@as(usize, 1), app.slash_commands.len);
    try std.testing.expectEqualStrings("skill:codexbar-usage", app.slash_commands.matches[0].name);
    try std.testing.expect(app.completeSlashCommand(window));
    try std.testing.expectEqualStrings("/skill:codexbar-usage ", app.pendingText());

    app.clearPending();
    for ("/codex") |byte| app.addPendingByte(byte);
    try std.testing.expect(app.hasVisibleSlashMenu(window));
    try std.testing.expectEqualStrings("skill:codexbar-usage", app.slash_commands.matches[0].name);
    try std.testing.expect(app.completeSlashCommand(window));
    try std.testing.expectEqualStrings("/skill:codexbar-usage ", app.pendingText());

    app.clearPending();
    for ("/private-bg") |byte| app.addPendingByte(byte);
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
}

test "applying a new slash skill snapshot refreshes an open /skill: menu in place and respects explicit dismissal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.agents/skills/live-lint");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.agents/skills/live-lint/SKILL.md",
        .data = "---\n" ++
            "name: live-lint\n" ++
            "description: Freshly learned lint workflow.\n" ++
            "---\n" ++
            "Run zig build lint-check.\n",
    });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const repo_dir = try std.fs.path.join(allocator, &.{ root_buf[0..root_len], "repo" });
    defer allocator.free(repo_dir);

    var app = App.init(allocator);
    defer app.deinit();
    app.color = false;
    const window: Window = .{ .rows = 14, .cols = 72 };

    for ("/skill:") |byte| app.addPendingByte(byte);
    try std.testing.expect(!app.hasVisibleSlashMenu(window));

    const catalog = try skills_mod.discover(allocator, io, .{ .cwd = repo_dir });
    defer catalog.deinit(allocator);
    const meta_before = app.meta_revision;
    try std.testing.expect(try app.setSlashSkillsFromCatalog(catalog));
    try std.testing.expect(app.meta_revision > meta_before);
    try std.testing.expect(app.hasVisibleSlashMenu(window));
    try std.testing.expectEqualStrings("skill:live-lint", app.slash_commands.matches[0].name);

    try std.testing.expect(app.dismissSlashMenu());
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
    try std.testing.expect(!(try app.setSlashSkillsFromCatalog(catalog)));
    try std.testing.expect(!app.hasVisibleSlashMenu(window));
}

test "working directory badge displays assistant only in Assistant Mode for the assistant state dir" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.setColor(false);
    try app.setWorkingDirectory("/home/ana/.simplex/assistant", "/home/ana");
    try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(48), " ~/.simplex/assistant ─"));
    try app.setWorkingDirectory("/home/ana/projects/simple-agent", "/home/ana");
    try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(48), " ~/projects/simple-agent ─"));
    app.setAssistantMode(true);
    try app.setWorkingDirectory("/home/ana/.simplex/assistant", "/home/ana");
    try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(48), " assistant ─"));

    try app.setWorkingDirectory("/home/ana/.simplex/assistant/", "/home/ana");
    try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(48), " assistant ─"));

    try app.setAssistantDir("/tmp/custom-simplex-state");
    try app.setWorkingDirectory("/tmp/custom-simplex-state", "/home/ana");
    try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(48), " assistant ─"));
    try app.setWorkingDirectory("/home/ana/projects/simple-agent", "/home/ana");
    try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(48), " ~/projects/simple-agent ─"));

    try app.setWorkingDirectory("/home/ana/.simplex/assistant/spaces/ops", "/home/ana");
    try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(60), " ~/.simplex/assistant/spaces/ops ─"));
    try app.setWorkingDirectory("/home/ana/.simplex/assistant", "/home/ana");
    try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(48), " assistant ─"));
    app.setAssistantMode(false);
    try std.testing.expect(std.mem.endsWith(u8, app.separatorLine(48), " ~/.simplex/assistant ─"));
}

test "Work overlay, transcript inspector, and target labels render assistant for assistant dir jobs in Assistant Mode only" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    const asst_job = try store.createJob(.{
        .title = "Organize inbox",
        .goal = "Tidy assistant notes",
        .repo_root = "/home/ana/.simplex/assistant",
    });
    defer asst_job.deinit(allocator);

    const project_job = try store.createJob(.{
        .title = "Fix build",
        .goal = "Repair zig build",
        .repo_root = "/home/ana/projects/simple-agent",
    });
    defer project_job.deinit(allocator);

    const custom_job = try store.createJob(.{
        .title = "Custom dir task",
        .goal = "Check custom state dir",
        .repo_root = "/tmp/custom-simplex-state",
    });
    defer custom_job.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    try app.setAssistantDir("/tmp/custom-simplex-state");
    try app.setWorkingDirectory("/home/ana/.simplex/assistant", "/home/ana");
    app.attachDelegationStore(&store);

    const window = Window{ .rows = 24, .cols = 112 };
    try app.openWorkList(window);
    const work_rows = app.rendered_overlay.?.rows;
    var joined_work: std.ArrayList(u8) = .empty;
    defer joined_work.deinit(allocator);
    for (work_rows) |row| {
        try joined_work.appendSlice(allocator, row);
        try joined_work.append(allocator, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, joined_work.items, "Organize inbox") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined_work.items, "Fix build") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined_work.items, "Custom dir task") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined_work.items, "@assistant") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined_work.items, "@simple-age…") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined_work.items, ".simplex/assistant") == null);
    try std.testing.expect(std.mem.indexOf(u8, joined_work.items, "custom-simplex-state") == null);
    const proj = app.work_projection.?;
    const asst_label = try app.formatWorkTargetLabel(proj.find(asst_job.id).?);
    defer allocator.free(asst_label);
    try std.testing.expectEqualStrings("#1 · assistant", asst_label);

    const project_label = try app.formatWorkTargetLabel(proj.find(project_job.id).?);
    defer allocator.free(project_label);
    try std.testing.expectEqualStrings("#2 · simple-agent", project_label);

    const custom_label = try app.formatWorkTargetLabel(proj.find(custom_job.id).?);
    defer allocator.free(custom_label);
    try std.testing.expectEqualStrings("#3 · assistant", custom_label);
    try std.testing.expect(try app.openDelegationThread(window, asst_job.id, null));
    try std.testing.expect(std.mem.indexOf(u8, app.active_thread.?.header_rows[1], "assistant") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.active_thread.?.header_rows[1], ".simplex") == null);

    try std.testing.expect(try app.openDelegationThread(window, custom_job.id, null));
    try std.testing.expect(std.mem.indexOf(u8, app.active_thread.?.header_rows[1], "assistant") != null);

    try std.testing.expect(try app.openDelegationThread(window, project_job.id, null));
    try std.testing.expect(std.mem.indexOf(u8, app.active_thread.?.header_rows[1], "simple-agent") != null);
    const disambig_roots = [_][]const u8{ "/home/ana/.simplex/assistant", "/home/ana/projects/assistant", "/tmp/custom-simplex-state" };
    try std.testing.expectEqualStrings(
        ".simplex/assistant",
        delegation_ui.targetScopeLabel("/home/ana/.simplex/assistant", &disambig_roots, .{
            .assistant_mode = false,
            .home_dir = "/home/ana",
        }),
    );
    try std.testing.expectEqualStrings(
        "custom-simplex-state",
        delegation_ui.targetScopeLabel("/tmp/custom-simplex-state", &disambig_roots, .{
            .assistant_mode = false,
            .assistant_dir = "/tmp/custom-simplex-state",
            .home_dir = "/home/ana",
        }),
    );
    try std.testing.expectEqualStrings(
        "assistant",
        delegation_ui.targetScopeLabel("/home/ana/.simplex/assistant", &disambig_roots, .{
            .assistant_mode = true,
            .home_dir = "/home/ana",
        }),
    );
}

test "Ctrl+B and Hide rail footer collapse and restore the rail even when an armed scheduled delegation exists" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    store.now_ms_override = 10_000;

    const timer = try store.createJob(.{
        .goal = "Scheduled check",
        .title = "Scheduled check",
        .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = 40_000 } } },
    });
    defer timer.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);
    try app.appendEntry(.assistant_prose, "Check that collapsing the rail reflows chat back to full width.");

    const window: Window = .{ .rows = 24, .cols = 132 };
    try app.prepareLayout(window.cols);
    const initial_dock = app.workDock(window.cols);
    try std.testing.expectEqual(side_rail.Mode.wide, initial_dock.mode);
    try std.testing.expectEqual(@as(usize, 1), app.work_projection.?.armed_count);
    try std.testing.expectEqual(window.cols - initial_dock.chatOffset(), app.rendered_width);

    const view = side_rail.View.init(initial_dock.mode, window.rows, app.work_projection, app.railContext());
    for (0..window.rows) |row| {
        const item = view.rowAt(app.rail, row);
        if (item == .job and item.job.entry.numeric_id == timer.numeric_id) {
            try std.testing.expect(app.handleMouse(window, .press, row, 2));
            break;
        }
    }
    try std.testing.expect(app.active_thread != null);
    try std.testing.expectEqual(@as(?u64, timer.numeric_id), app.rail.selected);

    try std.testing.expect(app.toggleWorkRail(window));
    try std.testing.expectEqual(side_rail.Override.collapsed, app.rail.visibility);
    try std.testing.expectEqual(side_rail.Mode.hidden, app.workDock(window.cols).mode);
    try std.testing.expectEqual(@as(usize, 0), app.workDock(window.cols).cols);
    try std.testing.expect(app.active_thread != null);
    try std.testing.expectEqual(window.cols, app.active_thread.?.rendered_width);
    try std.testing.expectEqual(@as(?u64, timer.numeric_id), app.rail.selected);

    try std.testing.expect(app.toggleWorkRail(window));
    const restored_dock = app.workDock(window.cols);
    try std.testing.expectEqual(side_rail.Override.pinned, app.rail.visibility);
    try std.testing.expectEqual(side_rail.Mode.wide, restored_dock.mode);
    try std.testing.expectEqual(initial_dock.cols, restored_dock.cols);
    try std.testing.expectEqual(window.cols - restored_dock.chatOffset(), app.active_thread.?.rendered_width);

    const footer_row = window.rows - 1;
    try std.testing.expect(app.handleMouse(window, .press, footer_row, restored_dock.cols - 4));
    try std.testing.expectEqual(side_rail.Override.collapsed, app.rail.visibility);
    try std.testing.expectEqual(side_rail.Mode.hidden, app.workDock(window.cols).mode);
    try std.testing.expectEqual(window.cols, app.active_thread.?.rendered_width);

    _ = try app.handleThreadKey(window, .escape);
    try std.testing.expect(app.active_thread == null);
    try app.prepareLayout(window.cols);
    try std.testing.expectEqual(window.cols, app.rendered_width);
}

test "streaming markdown cache does not double-free or corrupt state when new_prefix allocation fails" {
    const first_doc = "First paragraph.\n\nTail";
    const grown_doc = "First paragraph.\n\nSecond paragraph.\n\nMore tail";

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var app = App.init(failing.allocator());
    defer app.deinit();

    const idx = try app.upsertStreamingAssistant(null, first_doc);
    try app.prepareLayout(40);
    try std.testing.expect(app.stream_cache.active);
    const initial_stable_len = app.stream_cache.stable_text.len;
    const initial_stable_rows = app.stream_cache.stable_rows.items.len;
    try std.testing.expect(initial_stable_len > 0);
    try std.testing.expect(initial_stable_rows > 0);

    const new_stable_end = codeshape.stableMarkdownPrefixLen(grown_doc);
    try std.testing.expect(new_stable_end > initial_stable_len);
    const delta_text = grown_doc[initial_stable_len..new_stable_end];

    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const probe_rows = try codeshape.formatProseStyled(counter.allocator(), delta_text, 40, .{
        .color = app.color,
        .layout = app.layout_mode,
        .prose_measure = app.rendered_prose_measure,
    });
    const delta_allocs = counter.alloc_index;
    codeshape.freeRows(counter.allocator(), probe_rows);

    try app.stream_cache.stable_rows.ensureUnusedCapacity(failing.allocator(), 8);
    _ = try app.upsertStreamingAssistant(idx, grown_doc);

    const expected_fail_index = failing.alloc_index + delta_allocs;
    failing.fail_index = expected_fail_index;
    failing.resize_fail_index = std.math.maxInt(usize);
    try std.testing.expectError(error.OutOfMemory, app.updateStreamCache(idx, grown_doc, 40));
    try std.testing.expectEqual(expected_fail_index, failing.alloc_index);
    try std.testing.expectEqual(initial_stable_len, app.stream_cache.stable_text.len);
    try std.testing.expectEqual(initial_stable_rows, app.stream_cache.stable_rows.items.len);

    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try app.prepareLayout(40);
    try std.testing.expectEqual(new_stable_end, app.stream_cache.stable_text.len);
    try std.testing.expect(app.stream_cache.stable_rows.items.len > initial_stable_rows);
}

test "streaming prose keeps already-rendered stable rows in place across token deltas" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    const base = "First stable paragraph.\n\nSecond stable paragraph.\n\n";
    const idx = try app.upsertStreamingAssistant(null, base ++ "tail");
    try app.prepareLayout(40);

    try std.testing.expect(app.stream_cache.rendered_in_place);
    const stable_count = app.stream_cache.rendered_stable_count;
    try std.testing.expect(stable_count >= 3);

    var saved_ptrs = try allocator.alloc([*]const u8, stable_count);
    defer allocator.free(saved_ptrs);
    for (0..stable_count) |i| {
        saved_ptrs[i] = app.rendered_rows.items[i].text.ptr;
    }

    _ = try app.upsertStreamingAssistant(idx, base ++ "tail growing");
    try app.prepareLayout(40);
    for (0..stable_count) |i| {
        try std.testing.expectEqual(saved_ptrs[i], app.rendered_rows.items[i].text.ptr);
    }

    _ = try app.upsertStreamingAssistant(idx, base ++ "Third stable paragraph.\n\nNew tail");
    try app.prepareLayout(40);
    try std.testing.expect(app.stream_cache.rendered_stable_count > stable_count);
    for (0..stable_count) |i| {
        try std.testing.expectEqual(saved_ptrs[i], app.rendered_rows.items[i].text.ptr);
    }
}

test "rail divider drag coalesces intermediate reflows until layout prepares at the final width" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const job = try store.createJob(.{ .goal = "Keep rail visible" });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);
    for (0..30) |i| {
        const msg = try std.fmt.allocPrint(allocator, "Entry {d}: paragraph text that wraps when the divider drags.", .{i});
        defer allocator.free(msg);
        try app.appendEntry(.assistant_prose, msg);
    }

    const wide: Window = .{ .rows = 16, .cols = 132 };
    try app.prepareLayout(wide.cols);
    _ = app.scrollBy(wide, -10);
    const before_rendered_width = app.rendered_width;
    const before_anchor = app.capturePreparedViewportAnchor(wide);
    try std.testing.expect(before_anchor.entry_index != null);

    try std.testing.expect(app.handleMouseAt(wide, .press, 4, 33, 1000));
    try std.testing.expect(app.handleMouseAt(wide, .drag, 4, 42, 1010));
    try std.testing.expect(app.handleMouseAt(wide, .drag, 4, 50, 1020));
    try std.testing.expect(app.handleMouseAt(wide, .drag, 4, 60, 1030));

    try std.testing.expect(app.needs_full_layout);
    try std.testing.expectEqual(before_rendered_width, app.rendered_width);
    try std.testing.expect(app.pending_viewport_anchor != null);
    try std.testing.expectEqual(before_anchor.entry_index, app.pending_viewport_anchor.?.entry_index);

    try app.prepareLayout(wide.cols);
    try std.testing.expect(!app.needs_full_layout);
    try std.testing.expectEqual(@as(usize, 132 - 60 - 1), app.rendered_width);
    try std.testing.expect(app.pending_viewport_anchor == null);
    const after_anchor = app.capturePreparedViewportAnchor(wide);
    try std.testing.expectEqual(before_anchor.entry_index, after_anchor.entry_index);
}

test "Work v2 post-decision auto-advance across concurrent refresh, Inbox Zero status, and stale-guard draft preservation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    const j1 = try store.createJob(.{ .title = "First obligation", .goal = "First", .repo_root = "/repos/simple-agent" });
    defer j1.deinit(allocator);
    const j2 = try store.createJob(.{ .title = "Second obligation", .goal = "Second", .repo_root = "/repos/simple-agent" });
    defer j2.deinit(allocator);
    const j3 = try store.createJob(.{ .title = "Background worker", .goal = "Run", .repo_root = "/repos/simple-agent" });
    defer j3.deinit(allocator);

    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);
    _ = try store.applyStepOutcome(c1.id, c1.rev, .{
        .question_with_choices = .{ .text = "Choose option for #1?", .choices = &.{ "Approve #1", "Reject #1" } },
    });
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);
    _ = try store.applyStepOutcome(c2.id, c2.rev, .{
        .question_with_choices = .{ .text = "Choose option for #2?", .choices = &.{ "Approve #2", "Reject #2" } },
    });
    const c3 = (try store.claimNextQueued()).?;
    defer c3.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);

    const win: Window = .{ .rows = 24, .cols = 120 };
    try app.openWorkList(win);
    try std.testing.expectEqualStrings(j1.id, app.overlay.work_list.mark().selected.?);

    _ = try app.handleOverlayKey(win, .tab);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.preview, app.overlay.work_list.focus);
    app.overlay.work_list.preview_scroll = 2;

    const j4 = try store.createJob(.{ .title = "Newly arrived obligation", .goal = "Fourth", .repo_root = "/repos/simple-agent" });
    defer j4.deinit(allocator);
    const c4 = (try store.claimNextQueued()).?;
    defer c4.deinit(allocator);
    _ = try store.applyStepOutcome(c4.id, c4.rev, .{
        .question_with_choices = .{ .text = "Approve #4?", .choices = &.{ "Yes #4", "No #4" } },
    });

    const pick1 = try app.handleOverlayKey(win, .{ .char = '1' });
    try std.testing.expect(pick1.mutated_store);
    try std.testing.expectEqual(delegation_ui.WorkTab.now, app.overlay.work_list.tab);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.list, app.overlay.work_list.focus);
    try std.testing.expectEqual(@as(usize, 0), app.overlay.work_list.preview_scroll);
    try std.testing.expectEqualStrings(j2.id, app.overlay.work_list.mark().selected.?);

    const pick2 = try app.handleOverlayKey(win, .{ .char = '1' });
    try std.testing.expect(pick2.mutated_store);
    try std.testing.expectEqualStrings(j4.id, app.overlay.work_list.mark().selected.?);

    _ = try app.handleOverlayKey(win, .{ .char = 'a' });
    try std.testing.expect(app.overlayAcceptsText());
    try std.testing.expect(try app.pasteOverlayDraftText(win, "keep my draft"));
    _ = try store.appendEvent(j4.id, .question, "Updated question on #4?");
    const stale_submit = try app.handleOverlayKey(win, .enter);
    try std.testing.expect(!stale_submit.mutated_store);
    try std.testing.expectEqualStrings("keep my draft", app.overlay.work_list.input_buf.items);
    try std.testing.expectEqualStrings(j4.id, app.overlay.work_list.mark().selected.?);

    _ = try app.handleOverlayKey(win, .escape);
    try app.refreshWorkProjection();
    const pick4 = try app.handleOverlayKey(win, .{ .char = '1' });
    try std.testing.expect(pick4.mutated_store);
    try std.testing.expectEqual(delegation_ui.WorkTab.now, app.overlay.work_list.tab);
    try std.testing.expectEqualStrings("All caught up", app.overlay.work_list.status_banner.?);

    try std.testing.expect(!(try app.handleOverlayKey(win, .{ .char = '1' })).mutated_store);
    try std.testing.expect(!(try app.handleOverlayKey(win, .{ .char = 'd' })).mutated_store);
}

test "Work v2 single-owner key routing, searchable p Place picker, / filter paste safety, x cancel confirm, Peek round-trip, and layout_mode propagation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = assistant_store_mod.Store.initInMemory(allocator, io);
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
    var long_ev: std.ArrayList(u8) = .empty;
    defer long_ev.deinit(allocator);
    for (1..26) |line_no| {
        try long_ev.print(allocator, "$ check-backup-pool --shard {d}\n", .{line_no});
    }
    _ = try store.appendEvent(j1.id, .evidence, long_ev.items);
    _ = try store.applyStepOutcome(c1.id, c1.rev, .{
        .question_with_choices = .{
            .text = "Should we keep thirty day retention because cold backups saturate the NAS pool?",
            .choices = &.{ "Keep 30d retention", "Keep 90d retention" },
        },
    });

    const j2 = try store.createJob(.{
        .title = "Build dev container",
        .goal = "Container build",
        .repo_root = "/Users/dev/.simplex/assistant",
        .boundary = .{ .kind = .container, .profile = "dev" },
    });
    defer j2.deinit(allocator);
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);

    _ = app.addPendingSlice("composer draft");
    const win: Window = .{ .rows = 24, .cols = 120 };
    try app.openWorkList(win);

    try std.testing.expect((try app.handleOverlayKey(win, .{ .char = 'p' })).dirty);
    try std.testing.expect(app.overlay.work_list.place_picker_active);
    try std.testing.expect(app.overlayAcceptsText());
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(win, 0), "[Place:]") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.rowText(win, 3), "All Spaces") != null);

    try std.testing.expect(try app.pasteOverlayDraftText(win, "hom"));
    try std.testing.expect((try app.handleOverlayKey(win, .enter)).dirty);
    try std.testing.expect(!app.overlay.work_list.place_picker_active);
    try std.testing.expectEqualStrings("homelab", app.overlay.work_list.place_scope.?);

    try std.testing.expect((try app.handleOverlayKey(win, .{ .char = '/' })).dirty);
    try std.testing.expect(app.overlay.work_list.filter_active);
    try std.testing.expect(app.overlayAcceptsText());
    try std.testing.expect(try app.pasteOverlayDraftText(win, "12dxj/[]p"));
    try std.testing.expectEqualStrings("12dxj/[]p", app.overlay.work_list.filter_buf.items);
    try std.testing.expectEqual(delegation_ui.WorkTab.now, app.overlay.work_list.tab);

    try std.testing.expect((try app.handleOverlayKey(win, .enter)).dirty);
    try std.testing.expect(!app.overlay.work_list.filter_active);
    try std.testing.expect(!(try app.handleOverlayKey(win, .{ .char = '1' })).mutated_store);
    try std.testing.expect(!(try app.handleOverlayKey(win, .{ .char = 'x' })).dirty);
    try std.testing.expect(!(try app.handleOverlayKey(win, .enter)).dirty);
    try std.testing.expectEqual(delegation_ui.Overlay.work_list, std.meta.activeTag(app.overlay));

    _ = try app.handleOverlayKey(win, .{ .char = '/' });
    _ = try app.handleOverlayKey(win, .kill_line);
    try std.testing.expect(try app.pasteOverlayDraftText(win, "remote:columba"));
    _ = try app.handleOverlayKey(win, .enter);
    try std.testing.expectEqualStrings(j1.id, app.overlay.work_list.mark().selected.?);

    try app.prepareOverlay(win);
    const cs_joined = try std.mem.join(allocator, "\n", app.rendered_overlay.?.rows);
    defer allocator.free(cs_joined);
    try std.testing.expect(std.mem.indexOf(u8, cs_joined, "  because cold backups") != null);

    app.setLayoutMode(.plain);
    try app.prepareOverlay(win);
    const pl_joined = try std.mem.join(allocator, "\n", app.rendered_overlay.?.rows);
    defer allocator.free(pl_joined);
    try std.testing.expect(std.mem.indexOf(u8, pl_joined, "  because cold backups") == null);

    _ = try app.handleOverlayKey(win, .{ .char = 'y' });
    const yanked = app.takePendingYank().?;
    defer yanked.deinit(allocator);
    try std.testing.expect(std.mem.indexOfScalar(u8, yanked.text, 0x1b) == null);
    try std.testing.expect(std.mem.indexOf(u8, yanked.text, "cold backups saturate the NAS pool") != null);

    _ = try app.handleOverlayKey(win, .tab);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.preview, app.overlay.work_list.focus);
    app.overlay.work_list.preview_scroll = 1;

    _ = try app.handleOverlayKey(win, .escape);
    try std.testing.expectEqual(@as(usize, 0), app.overlay.work_list.filter_buf.items.len);
    try std.testing.expect(app.overlay.work_list.place_scope != null);
    _ = try app.handleOverlayKey(win, .escape);
    try std.testing.expect(app.overlay.work_list.place_scope == null);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.preview, app.overlay.work_list.focus);
    _ = try app.handleOverlayKey(win, .escape);
    try std.testing.expectEqual(delegation_ui.WorkPaneFocus.list, app.overlay.work_list.focus);
    try std.testing.expect(app.hasOverlay());

    try std.testing.expect((try app.handleOverlayKey(win, .{ .char = 'v' })).dirty);
    try std.testing.expect(!app.hasOverlay());
    try std.testing.expect(app.active_thread != null);
    try std.testing.expectEqualStrings(j1.id, app.active_thread.?.delegation_id);
    _ = try app.handleThreadKey(win, .escape);
    try std.testing.expect(app.active_thread == null);
    try app.openWorkList(win);
    try std.testing.expect(app.hasOverlay());
    try std.testing.expectEqualStrings(j1.id, app.overlay.work_list.mark().selected.?);

    _ = try app.handleOverlayKey(win, .{ .char = 'j' });
    try std.testing.expectEqualStrings(j2.id, app.overlay.work_list.mark().selected.?);
    _ = try app.handleOverlayKey(win, .{ .char = 'x' });
    try std.testing.expectEqualStrings(j2.id, app.overlay.work_list.confirm_cancel_id.?);
    _ = try app.handleOverlayKey(win, .{ .char = 'n' });
    try std.testing.expect(app.overlay.work_list.confirm_cancel_id == null);
    try std.testing.expect(!store.isJobCancelledOrClosed(j2.id));

    _ = try app.handleOverlayKey(win, .{ .char = 'x' });
    const cancel_res = try app.handleOverlayKey(win, .{ .char = 'y' });
    try std.testing.expect(cancel_res.mutated_store);
    try std.testing.expect(store.isJobCancelledOrClosed(j2.id));

    _ = try app.handleOverlayKey(win, .escape);
    try std.testing.expect(!app.hasOverlay());
    try std.testing.expectEqualStrings("composer draft", app.pendingText());
}

test "Work v2 pressing d on a stale entry refreshes projection and clears obsolete action" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();

    const j1 = try store.createJob(.{ .title = "Review report", .goal = "Generate report", .repo_root = "/repos/simple-agent", .recipient_kind = .user });
    defer j1.deinit(allocator);
    const c1 = (try store.claimNextQueued()).?;
    defer c1.deinit(allocator);
    _ = try store.applyStepOutcome(c1.id, c1.rev, .{ .finish = "Report ready for review." });

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&store);

    const win: Window = .{ .rows = 24, .cols = 120 };
    try app.openWorkList(win);
    try std.testing.expectEqualStrings(j1.id, app.overlay.work_list.mark().selected.?);
    try std.testing.expect(app.work_projection.?.find(j1.id).?.actions.handle);

    {
        var fresh = try store.workProjection();
        defer fresh.deinit();
        const entry = fresh.find(j1.id).?;
        const receipt = try store.handleAtRevision(j1.id, entry.guard, 1_000);
        receipt.deinit(allocator);
    }

    const stale_store_res = try app.handleOverlayKey(win, .{ .char = 'd' });
    try std.testing.expect(stale_store_res.dirty);
    try std.testing.expect(!stale_store_res.mutated_store);
    try std.testing.expectEqual(store.currentVersion(), app.work_projection.?.version);
    try std.testing.expectEqualStrings("Target changed. Nothing changed.", app.overlay.work_list.status_banner.?);
    try std.testing.expect(!app.work_projection.?.find(j1.id).?.actions.handle);
    try std.testing.expect(app.work_projection.?.find(j1.id).?.recent);

    const j2 = try store.createJob(.{ .title = "Bridge review", .goal = "Inspect patch", .repo_root = "/repos/simple-agent", .recipient_kind = .user });
    defer j2.deinit(allocator);
    const c2 = (try store.claimNextQueued()).?;
    defer c2.deinit(allocator);
    _ = try store.applyStepOutcome(c2.id, c2.rev, .{ .finish = "Patch verified." });
    _ = try app.handleOverlayKey(win, .escape);
    try app.openWorkList(win);
    try std.testing.expectEqualStrings(j2.id, app.overlay.work_list.mark().selected.?);

    const BridgeCtx = struct {
        store: *assistant_store_mod.Store,
        allocator: std.mem.Allocator,
        fn noopAnswer(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: u64, _: []const u8) anyerror![]u8 {
            return error.DelegationUnavailable;
        }
        fn noopSteer(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: u64, _: []const u8) anyerror![]u8 {
            return error.DelegationUnavailable;
        }
        fn staleDone(raw: *anyopaque, alloc: std.mem.Allocator, id: []const u8, _: u64) anyerror![]u8 {
            const ctx: *@This() = @ptrCast(@alignCast(raw));
            var fresh = try ctx.store.workProjection();
            defer fresh.deinit();
            const entry = fresh.find(id).?;
            const receipt = try ctx.store.handleAtRevision(id, entry.guard, 2_000);
            receipt.deinit(alloc);
            return error.StaleRevision;
        }
        fn noopCancel(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror![]u8 {
            return error.DelegationUnavailable;
        }
    };
    var bctx = BridgeCtx{ .store = &store, .allocator = allocator };
    app.work_action_bridge = .{
        .ctx = &bctx,
        .answer = BridgeCtx.noopAnswer,
        .steer = BridgeCtx.noopSteer,
        .done = BridgeCtx.staleDone,
        .cancel = BridgeCtx.noopCancel,
    };

    const stale_bridge_res = try app.handleOverlayKey(win, .{ .char = 'd' });
    try std.testing.expect(stale_bridge_res.dirty);
    try std.testing.expect(!stale_bridge_res.mutated_store);
    try std.testing.expectEqual(store.currentVersion(), app.work_projection.?.version);
    try std.testing.expectEqualStrings("Target changed. Nothing changed.", app.overlay.work_list.status_banner.?);
    try std.testing.expect(!app.work_projection.?.find(j2.id).?.actions.handle);
    try std.testing.expect(app.work_projection.?.find(j2.id).?.recent);
}

test "Main-pane thread swap reuses main-chat Markdown and collapsible tool cards without composer, supports contextual actions, and restores chat draft" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    store.now_ms_override = 10_000;

    const job1 = try store.createJob(.{
        .title = "Implement Alternate A",
        .goal = "Audit `side_rail.zig` and swap main pane",
        .isolation = .worktree,
        .target = .{ .repo = "/Users/dev/projects/simple-agent" },
    });
    defer job1.deinit(allocator);
    const claimed1 = (try store.claimNextQueued()).?;
    defer claimed1.deinit(allocator);
    _ = try store.appendEvent(job1.id, .progress, "λ Inspect side_rail.zig and app.zig");
    _ = try store.appendEvent(job1.id, .progress, "$ zig build test (exit 0 · 42ms)");
    _ = try store.appendEvent(job1.id, .progress, "Found **2** rendering paths to unify.");

    const job2 = try store.createJob(.{
        .title = "Verify remote rollout",
        .goal = "Check remote node health",
        .boundary = .{ .kind = .remote, .profile = "columba" },
        .target = .{ .repo = "/Users/dev/projects/simple-agent" },
        .workflow = .{ .wake = .{ .trigger = .{ .barrier = .{ .after = &.{job1.id} } } } },
    });
    defer job2.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);
    try app.appendEntry(.user_prose, "Main chat question");
    try app.appendEntry(.assistant_prose, "Main chat answer referencing [[delegation:dlg_1]]");
    _ = app.addPendingSlice("preserve my exact draft");
    _ = app.moveCursorLeft();
    const saved_cursor = app.composer.cursor;

    const window: Window = .{ .rows = 24, .cols = 124 };
    try app.prepareLayout(window.cols);
    const view = side_rail.View.init(.wide, window.rows, app.work_projection, app.railContext());

    var job1_row: ?usize = null;
    var job2_row: ?usize = null;
    var assistant_row: ?usize = null;
    for (0..window.rows) |r| {
        switch (view.rowAt(app.rail, r)) {
            .assistant => assistant_row = r,
            .job => |j| {
                if (j.detail) continue;
                if (j.entry.numeric_id == job1.numeric_id) job1_row = r;
                if (j.entry.numeric_id == job2.numeric_id) job2_row = r;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(?usize, 0), assistant_row);
    try std.testing.expect(job1_row != null);
    try std.testing.expect(job2_row != null);

    try std.testing.expect(app.handleMouse(window, .press, job1_row.?, 3));
    try std.testing.expect(app.hasActiveThread());
    try std.testing.expect(!app.hasOverlay());
    try std.testing.expectEqualStrings(job1.id, app.activeThreadId().?);
    try std.testing.expectEqual(@as(?u64, job1.numeric_id), app.rail.selected);
    try std.testing.expect(app.shouldHideCursor());

    try std.testing.expect(!app.handleMouse(window, .press, job1_row.?, 3));

    const geom1 = app.frameGeometry(window);
    try std.testing.expect(geom1.layout.separator_row == null);
    try std.testing.expectEqual(@as(usize, 0), geom1.layout.prompt_rows);

    var frame1: std.ArrayList(u8) = .empty;
    defer frame1.deinit(allocator);
    for (0..window.rows) |r| {
        try frame1.appendSlice(allocator, app.rowTextInFrame(geom1, r));
        try frame1.append(allocator, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, frame1.items, "← Main chat") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1.items, "#1 · Implement Alternate A") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1.items, "Running · local · worktree · simple-agent") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1.items, "[s] Steer") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1.items, "[c] Cancel") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1.items, "λ Inspect side_rail.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1.items, "$ zig build test") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1.items, "preserve my exact draft") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame1.items, "exit 0 · 42ms") == null);

    try std.testing.expect(app.toggleToolsExpandedInWindow(window));
    var saw_expanded = false;
    for (app.active_thread.?.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.plain, "exit 0 · 42ms") != null) saw_expanded = true;
    }
    try std.testing.expect(saw_expanded);
    try std.testing.expect(app.toggleToolsExpandedInWindow(window));

    const open_steer = try app.handleThreadKey(window, .{ .char = 's' });
    try std.testing.expect(open_steer.dirty);
    try std.testing.expect(app.activeThreadAcceptsText());
    try std.testing.expect(!app.shouldHideCursor());
    try std.testing.expectEqual(@as(usize, 2), app.frameGeometry(window).layout.prompt_rows);
    const esc_steer = try app.handleThreadKey(window, .escape);
    try std.testing.expect(esc_steer.dirty);
    try std.testing.expect(!app.activeThreadAcceptsText());
    try std.testing.expect(app.hasActiveThread());

    _ = try app.handleThreadKey(window, .{ .char = 's' });
    for ("Check narrow widths") |b| _ = try app.handleThreadKey(window, .{ .char = b });
    const steer_submit = try app.handleThreadKey(window, .enter);
    try std.testing.expect(steer_submit.mutated_store);
    try std.testing.expect(!app.activeThreadAcceptsText());
    try std.testing.expect(app.shouldHideCursor());

    const view2 = side_rail.View.init(.wide, window.rows, app.work_projection, app.railContext());
    var cur_job2_row: ?usize = null;
    for (0..window.rows) |r| {
        switch (view2.rowAt(app.rail, r)) {
            .job => |j| if (!j.detail and j.entry.numeric_id == job2.numeric_id) {
                cur_job2_row = r;
                break;
            },
            else => {},
        }
    }
    try std.testing.expect(app.handleMouse(window, .press, cur_job2_row.?, 3));
    try std.testing.expectEqualStrings(job2.id, app.activeThreadId().?);

    const geom2 = app.frameGeometry(window);
    var frame2: std.ArrayList(u8) = .empty;
    defer frame2.deinit(allocator);
    for (0..window.rows) |r| {
        try frame2.appendSlice(allocator, app.rowTextInFrame(geom2, r));
        try frame2.append(allocator, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, frame2.items, "remote:columba") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items, "Waiting") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items, "barrier") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items, "Barrier") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items, "[r] Run now") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items, "[z] Snooze") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items, "[c] Cancel") != null);

    const run_res = try app.handleThreadKey(window, .{ .char = 'r' });
    try std.testing.expect(run_res.mutated_store);
    const snap2 = (try store.snapshotTranscript(job2.id)).?;
    defer snap2.deinit(allocator);
    try std.testing.expectEqual(assistant_store_mod.JobState.queued, snap2.state);

    const cancel_res = try app.handleThreadKey(window, .{ .char = 'c' });
    try std.testing.expect(cancel_res.mutated_store);
    const snap2_after = (try store.snapshotTranscript(job2.id)).?;
    defer snap2_after.deinit(allocator);
    try std.testing.expectEqual(assistant_store_mod.JobState.failed, snap2_after.state);

    try std.testing.expect(app.handleMouse(window, .press, assistant_row.?, 3));
    try std.testing.expect(!app.hasActiveThread());
    try std.testing.expectEqual(@as(?u64, null), app.rail.selected);
    try std.testing.expectEqualStrings("preserve my exact draft", app.pendingText());
    try std.testing.expectEqual(saved_cursor, app.composer.cursor);
}

test "live store refresh before mouse press still processes navigation clicks while ignoring stale contextual actions" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    store.now_ms_override = 10_000;

    const job1 = try store.createJob(.{ .title = "Worker one", .goal = "First job" });
    defer job1.deinit(allocator);
    const claimed1 = (try store.claimNextQueued()).?;
    defer claimed1.deinit(allocator);

    const job2 = try store.createJob(.{ .title = "Worker two", .goal = "Second job" });
    defer job2.deinit(allocator);
    const claimed2 = (try store.claimNextQueued()).?;
    defer claimed2.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);

    const window: Window = .{ .rows = 24, .cols = 124 };
    try app.prepareLayout(window.cols);
    const dock = app.workDock(window.cols);
    const offset = dock.chatOffset();

    const findRailRows = struct {
        fn call(a: *const App, win: Window, n1: u64, n2: u64) struct { asst: usize, j1: usize, j2: usize } {
            const view = side_rail.View.init(.wide, win.rows, a.work_projection, a.railContext());
            var asst: ?usize = null;
            var j1: ?usize = null;
            var j2: ?usize = null;
            for (0..win.rows) |r| {
                switch (view.rowAt(a.rail, r)) {
                    .assistant => asst = r,
                    .job => |j| {
                        if (j.detail) continue;
                        if (j.entry.numeric_id == n1) j1 = r;
                        if (j.entry.numeric_id == n2) j2 = r;
                    },
                    else => {},
                }
            }
            return .{ .asst = asst.?, .j1 = j1.?, .j2 = j2.? };
        }
    }.call;

    const rows0 = findRailRows(&app, window, job1.numeric_id, job2.numeric_id);
    try std.testing.expect(app.handleMouse(window, .press, rows0.j1, 3));
    try std.testing.expectEqualStrings(job1.id, app.activeThreadId().?);

    _ = try store.appendEvent(job2.id, .progress, "Live update on job2");
    try std.testing.expect(!app.workProjectionCurrent());
    try std.testing.expect(app.handleMouse(window, .press, rows0.asst, 3));
    try std.testing.expect(!app.hasActiveThread());
    try std.testing.expectEqual(@as(?u64, null), app.rail.selected);

    const rows1 = findRailRows(&app, window, job1.numeric_id, job2.numeric_id);
    try std.testing.expect(app.handleMouse(window, .press, rows1.j1, 3));
    try std.testing.expectEqualStrings(job1.id, app.activeThreadId().?);
    const rows1_open = findRailRows(&app, window, job1.numeric_id, job2.numeric_id);
    _ = try store.appendEvent(job1.id, .progress, "Live update on job1");
    try std.testing.expect(!app.workProjectionCurrent());
    try std.testing.expect(app.handleMouse(window, .press, rows1_open.j2, 3));
    try std.testing.expectEqualStrings(job2.id, app.activeThreadId().?);
    try std.testing.expectEqual(@as(?u64, job2.numeric_id), app.rail.selected);

    var back_hit: ?ThreadActionHit = null;
    for (app.active_thread.?.header_hits.items) |hit| {
        if (hit.action == .back) {
            back_hit = hit;
            break;
        }
    }
    try std.testing.expect(back_hit != null);
    _ = try store.appendEvent(job2.id, .progress, "Another live update");
    try std.testing.expect(!app.workProjectionCurrent());
    try std.testing.expect(app.handleMouse(window, .press, back_hit.?.row, offset + back_hit.?.start_col + 1));
    try std.testing.expect(!app.hasActiveThread());
    try std.testing.expectEqual(@as(?u64, null), app.rail.selected);

    const rows2 = findRailRows(&app, window, job1.numeric_id, job2.numeric_id);
    try std.testing.expect(app.handleMouse(window, .press, rows2.j2, 3));
    var steer_hit_job2: ?ThreadActionHit = null;
    for (app.active_thread.?.header_hits.items) |hit| {
        if (hit.action == .steer) {
            steer_hit_job2 = hit;
            break;
        }
    }
    try std.testing.expect(steer_hit_job2 != null);
    _ = try store.appendEvent(job1.id, .progress, "Unrelated job1 update");
    try std.testing.expect(!app.workProjectionCurrent());
    try std.testing.expect(app.handleMouse(window, .press, steer_hit_job2.?.row, offset + steer_hit_job2.?.start_col + 1));
    try std.testing.expect(app.activeThreadAcceptsText());
    _ = try app.handleThreadKey(window, .escape);
    try std.testing.expect(!app.activeThreadAcceptsText());

    const rows3 = findRailRows(&app, window, job1.numeric_id, job2.numeric_id);
    try std.testing.expect(app.handleMouse(window, .press, rows3.j1, 3));
    var steer_hit_job1: ?ThreadActionHit = null;
    for (app.active_thread.?.header_hits.items) |hit| {
        if (hit.action == .steer) {
            steer_hit_job1 = hit;
            break;
        }
    }
    try std.testing.expect(steer_hit_job1 != null);
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(job1.id, claimed1.rev, .{
        .finish = "Completed cleanly",
    }));
    try std.testing.expect(!app.workProjectionCurrent());
    try std.testing.expect(app.handleMouse(window, .press, steer_hit_job1.?.row, offset + steer_hit_job1.?.start_col + 1));
    try std.testing.expect(!app.activeThreadAcceptsText());
    const snap1 = (try store.snapshotTranscript(job1.id)).?;
    defer snap1.deinit(allocator);
    try std.testing.expectEqual(assistant_store_mod.JobState.ready, snap1.state);
}

test "clicking a rail row retains numeric_id highlight when transcript snapshot is absent" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();

    const job1 = try store.createJob(.{ .title = "First job", .goal = "First goal" });
    defer job1.deinit(allocator);
    const job2 = try store.createJob(.{ .title = "Second job", .goal = "Second goal" });
    defer job2.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);

    const window: Window = .{ .rows = 24, .cols = 124 };
    try app.prepareLayout(window.cols);
    const view = side_rail.View.init(.wide, window.rows, app.work_projection, app.railContext());
    var job2_row: ?usize = null;
    for (0..window.rows) |r| {
        switch (view.rowAt(app.rail, r)) {
            .job => |j| if (!j.detail and j.entry.numeric_id == job2.numeric_id) {
                job2_row = r;
                break;
            },
            else => {},
        }
    }
    try std.testing.expect(job2_row != null);

    for (store.jobs.items) |*j| {
        if (std.mem.eql(u8, j.id, job2.id)) {
            j.authorized = false;
            break;
        }
    }
    try std.testing.expect((try store.snapshotTranscript(job2.id)) == null);

    try std.testing.expect(app.handleMouse(window, .press, job2_row.?, 3));
    try std.testing.expect(app.hasActiveThread());
    try std.testing.expectEqualStrings(job2.id, app.activeThreadId().?);
    try std.testing.expectEqual(job2.numeric_id, app.active_thread.?.numeric_id);
    try std.testing.expectEqual(@as(?u64, job2.numeric_id), app.rail.selected);

    try std.testing.expect(!app.handleMouse(window, .press, job2_row.?, 3));
    try std.testing.expectEqual(@as(?u64, job2.numeric_id), app.rail.selected);
    try std.testing.expect(app.toggleWorkRail(window));
    try std.testing.expectEqual(@as(?u64, job2.numeric_id), app.rail.selected);
    try std.testing.expect(app.toggleWorkRail(window));
    try std.testing.expectEqual(@as(?u64, job2.numeric_id), app.rail.selected);
}

test "swapped thread tool card expand preserves manual viewport anchor, clears stale selection, and supports Rex file links" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.zig", .data = "pub const ok = true;\n" });
    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_path = ws_buf[0..try tmp.dir.realPath(io, &ws_buf)];

    var store = assistant_store_mod.Store.initInMemory(allocator, io);
    defer store.deinit();
    const job = try store.createJob(.{ .title = "Audit cards", .goal = "Inspect tool card expansion" });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);

    _ = try store.appendEvent(job.id, .progress, "λ Inspect first module (exit 0 · 12ms)");
    _ = try store.appendEvent(job.id, .progress, "λ Inspect second module (exit 0 · 24ms)");
    _ = try store.appendEvent(job.id, .progress, "$ zig build test (exit 0 · 88ms)");
    _ = try store.appendEvent(job.id, .progress, "Paragraph one before anchor.");
    _ = try store.appendEvent(job.id, .progress, "Paragraph two before anchor.");
    _ = try store.appendEvent(job.id, .progress, "ANCHOR_SENTINEL_ROW stays pinned.");
    const link_msg = try std.fmt.allocPrint(allocator, "See [notes.zig](file://{s}/notes.zig#L1) for details.", .{ws_path});
    defer allocator.free(link_msg);
    _ = try store.appendEvent(job.id, .progress, link_msg);
    _ = try store.appendEvent(job.id, .progress, "Tail line 1.");
    _ = try store.appendEvent(job.id, .progress, "Tail line 2.");
    _ = try store.appendEvent(job.id, .progress, "Tail line 3.");
    _ = try store.appendEvent(job.id, .progress, "Tail line 4.");
    _ = try store.appendEvent(job.id, .progress, "Tail line 5.");
    try std.testing.expectEqual(.applied, try store.applyStepOutcome(job.id, claimed.rev, .{
        .finish = "Final tail summary.",
    }));

    var app = App.init(allocator);
    defer app.deinit();
    app.setAssistantMode(true);
    try app.setRexFileLinks(io, ws_path, true);
    app.attachDelegationStore(&store);

    const window: Window = .{ .rows = 12, .cols = 112 };
    try std.testing.expect(try app.openDelegationThread(window, job.id, null));
    try app.prepareLayout(window.cols);

    const layout = app.layoutFor(window);
    const thread = &app.active_thread.?;
    var anchor_row_idx: ?usize = null;
    for (thread.rendered_rows.items, 0..) |row, idx| {
        if (std.mem.indexOf(u8, row.plain, "ANCHOR_SENTINEL_ROW") != null) {
            anchor_row_idx = idx;
            break;
        }
    }
    try std.testing.expect(anchor_row_idx != null);
    try std.testing.expect(anchor_row_idx.? > 0);
    try std.testing.expect(thread.rendered_rows.items.len > anchor_row_idx.? + layout.history_rows);

    thread.scroll = .{ .manual = .{ .top = anchor_row_idx.?, .target = anchor_row_idx.? } };
    try std.testing.expect(app.rowsBelowViewport(window) > 0);

    const offset = app.workDock(window.cols).chatOffset();
    const anchor_screen_row = layout.first_message_row;
    try std.testing.expect(app.handleMouse(window, .press, anchor_screen_row, offset + 1));
    try std.testing.expect(app.handleMouse(window, .drag, anchor_screen_row, offset + 10));
    try std.testing.expect(app.handleMouse(window, .release, anchor_screen_row, offset + 10));
    try std.testing.expect(app.hasSelection());

    const rows_before_expand = thread.rendered_rows.items.len;
    try std.testing.expect(app.toggleToolsExpandedInWindow(window));
    try std.testing.expect(app.active_thread.?.rendered_rows.items.len > rows_before_expand);
    try std.testing.expect(!app.hasSelection());
    try std.testing.expect(app.active_thread.?.selection == null);

    const top_after_expand = app.firstVisibleRow(app.layoutFor(window).history_rows);
    try std.testing.expect(top_after_expand > anchor_row_idx.?);
    try std.testing.expect(std.mem.indexOf(u8, app.active_thread.?.rendered_rows.items[top_after_expand].plain, "ANCHOR_SENTINEL_ROW") != null);

    try std.testing.expect(app.toggleToolsExpandedInWindow(window));
    try std.testing.expectEqual(ToolDisplayMode.folded, app.tool_display_mode);
    const top_after_fold = app.firstVisibleRow(app.layoutFor(window).history_rows);
    try std.testing.expect(top_after_fold < anchor_row_idx.?);
    try std.testing.expect(std.mem.indexOf(u8, app.active_thread.?.rendered_rows.items[top_after_fold].plain, "ANCHOR_SENTINEL_ROW") != null);

    try std.testing.expect(app.toggleToolsExpandedInWindow(window));
    try std.testing.expectEqual(ToolDisplayMode.compact, app.tool_display_mode);
    const top_after_collapse = app.firstVisibleRow(app.layoutFor(window).history_rows);
    try std.testing.expectEqual(anchor_row_idx.?, top_after_collapse);
    try std.testing.expect(std.mem.indexOf(u8, app.active_thread.?.rendered_rows.items[top_after_collapse].plain, "ANCHOR_SENTINEL_ROW") != null);

    try std.testing.expectEqual(@as(usize, 1), app.active_thread.?.rendered_file_links.items.len);
    const link_span = app.active_thread.?.rendered_file_links.items[0];
    const visible_first = app.firstVisibleRow(app.layoutFor(window).history_rows);
    try std.testing.expect(link_span.rendered_row >= visible_first);
    const link_screen_row = app.layoutFor(window).first_message_row + (link_span.rendered_row - visible_first);
    const link_screen_col = offset + link_span.start_col;
    try std.testing.expect(app.handleMouse(window, .press, link_screen_row, link_screen_col));
    try std.testing.expect(app.handleMouse(window, .release, link_screen_row, link_screen_col));
    const opened = app.takePendingFileOpen() orelse return error.TestUnexpectedResult;
    defer allocator.free(opened);
    const expected_uri = try std.fmt.allocPrint(allocator, "file://{s}/notes.zig#L1", .{ws_path});
    defer allocator.free(expected_uri);
    try std.testing.expectEqualStrings(expected_uri, opened);
}

test "opt-in Ctrl+O tool step folding collapses >=3 completed tool cards while keeping running and failed cards visible" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.color = false;

    try sendText(&app, "inspect repo");
    for (0..3) |i| {
        const cmd = try std.fmt.allocPrint(allocator, "step-{d}", .{i + 1});
        _ = try app.upsertToolCard(null, .{
            .tool_name = try allocator.dupe(u8, "bash"),
            .reasoning = try allocator.dupe(u8, ""),
            .command = cmd,
            .output = try allocator.dupe(u8, "ok"),
            .state = .success,
            .elapsed_ms = 250,
            .depth = 0,
        });
    }
    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, ""),
        .command = try allocator.dupe(u8, "failing-step"),
        .output = try allocator.dupe(u8, "boom"),
        .state = .failed,
        .exit_code = 1,
        .elapsed_ms = 100,
        .depth = 0,
    });
    _ = try app.upsertToolCard(null, .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, ""),
        .command = try allocator.dupe(u8, "live-step"),
        .output = try allocator.dupe(u8, ""),
        .state = .running,
        .depth = 0,
    });

    const window = Window{ .rows = 24, .cols = 80 };
    try app.prepareLayout(window.cols);

    try std.testing.expectEqual(ToolDisplayMode.compact, app.tool_display_mode);
    var saw_step1_default = false;
    var saw_fold_default = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.plain, "step-1") != null) saw_step1_default = true;
        if (std.mem.indexOf(u8, row.plain, "3 completed steps") != null) saw_fold_default = true;
    }
    try std.testing.expect(saw_step1_default);
    try std.testing.expect(!saw_fold_default);

    try std.testing.expect(app.toggleToolsExpandedInWindow(window));
    try std.testing.expectEqual(ToolDisplayMode.expanded, app.tool_display_mode);

    try std.testing.expect(app.toggleToolsExpandedInWindow(window));
    try std.testing.expectEqual(ToolDisplayMode.folded, app.tool_display_mode);
    try app.prepareLayout(window.cols);

    var saw_fold_row = false;
    var saw_step1_folded = false;
    var saw_failed_folded = false;
    var saw_live_folded = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.plain, "3 completed steps") != null) saw_fold_row = true;
        if (std.mem.indexOf(u8, row.plain, "step-1") != null) saw_step1_folded = true;
        if (std.mem.indexOf(u8, row.plain, "failing-step") != null) saw_failed_folded = true;
        if (std.mem.indexOf(u8, row.plain, "live-step") != null) saw_live_folded = true;
    }
    try std.testing.expect(saw_fold_row);
    try std.testing.expect(!saw_step1_folded);
    try std.testing.expect(saw_failed_folded);
    try std.testing.expect(saw_live_folded);

    try std.testing.expect(app.toggleToolsExpandedInWindow(window));
    try std.testing.expectEqual(ToolDisplayMode.compact, app.tool_display_mode);
}

test "clicking a choice beside the rail never answers a replacement question, even after resizing" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();
    const ref = try store.createJob(.{ .title = "Review", .goal = "Choose a release" });
    defer ref.deinit(allocator);
    const job = (try store.claimNextQueued()).?;
    defer job.deinit(allocator);
    _ = try store.applyStepOutcome(job.id, job.rev, .{ .question_with_choices = .{
        .text = "Choose a release",
        .choices = &.{ "Staging", "Production" },
    } });
    var app = App.init(allocator);
    defer app.deinit();
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);
    app.setComposerDraftAndCursor("draft", 2);
    const wide: Window = .{ .cols = 132, .rows = 18 };
    const tiny: Window = .{ .cols = 30, .rows = 6 };
    try app.prepareLayout(wide.cols);
    const dock = app.workDock(wide.cols);
    try std.testing.expect(dock.chatOffset() > 0);
    for (0..wide.rows) |row| {
        if (std.mem.find(u8, app.rowText(wide, row), "Staging") == null) continue;
        try std.testing.expect(app.handleMouse(wide, .press, row, dock.chatOffset() + 5));
        break;
    } else return error.ChoiceNotVisible;
    try std.testing.expect(app.shouldHideCursor());
    try std.testing.expect(!try app.submitAnswer(tiny));
    const projection = app.work_projection.?;
    const other = try store.answerDecision(ref.id, projection.find(ref.id).?.guard, "Production");
    defer other.deinit(allocator);
    const next = (try store.claimNextQueued()).?;
    defer next.deinit(allocator);
    _ = try store.applyStepOutcome(next.id, next.rev, .{ .question = "Which region?" });
    try std.testing.expect(!try app.submitAnswer(wide));
    const snap = (try store.snapshotTranscript(ref.id)).?;
    defer snap.deinit(allocator);
    try std.testing.expectEqual(.needs_you, snap.state);
    try std.testing.expectEqual(@as(usize, 0), app.entryCount());
    app.leaveAnswer();
    try std.testing.expect(try app.focusAnswer(wide));
    try app.answer_panel.insert(allocator, "London");
    try std.testing.expect(try app.submitAnswer(wide));
    const done = (try store.snapshotTranscript(ref.id)).?;
    defer done.deinit(allocator);
    try std.testing.expectEqualStrings("London", done.events[done.events.len - 1].text);
    try std.testing.expectEqualStrings("draft", app.pendingText());
    try std.testing.expectEqual(@as(usize, 2), app.composer.cursor);
}

test "openDelegationThreadWithNumericId leaves answer panel, aborts composer paste, and keeps thread cursor visible when editing" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();

    const job = try store.createJob(.{ .goal = "Audit state machines" });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(job.id, claimed.rev, .{ .question_with_choices = .{ .text = "Proceed?", .choices = &.{ "Yes", "No" } } });

    var app = App.init(allocator);
    defer app.deinit();
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);

    const window = Window{ .rows = 24, .cols = 100 };
    _ = app.refreshDelegations(1000);
    try std.testing.expect(try app.focusAnswer(window));
    try std.testing.expect(app.answer_panel.focused);
    try std.testing.expect(app.shouldHideCursor());

    app.composer.beginPaste();
    app.composer.addByte(allocator, 'x');
    try std.testing.expect(app.composer.paste_active);
    app.answer_panel.pasting = true;

    try std.testing.expect(try app.openDelegationThread(window, job.id, null));
    try std.testing.expect(!app.answer_panel.focused);
    try std.testing.expect(!app.answer_panel.pasting);
    try std.testing.expect(!app.composer.paste_active);
    try std.testing.expect(app.active_thread != null);
    try std.testing.expect(app.shouldHideCursor());

    app.active_thread.?.input_mode = .steer;
    try std.testing.expect(!app.shouldHideCursor());
    try std.testing.expectEqual(FocusSurface{ .thread = .{ .accepts_text = true } }, app.focusSurface());
}

test "handleOverlayClick enforces WorkListState.hasModalPrompt before opening job or mutating steer/answer" {
    const allocator = std.testing.allocator;
    var store = assistant_store_mod.Store.initInMemory(allocator, std.testing.io);
    defer store.deinit();

    const job = try store.createJob(.{ .goal = "Background check" });
    defer job.deinit(allocator);
    const claimed = (try store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    _ = try store.applyStepOutcome(job.id, claimed.rev, .{ .question_with_choices = .{ .text = "Choose?", .choices = &.{ "A", "B" } } });

    var app = App.init(allocator);
    defer app.deinit();
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);

    const window = Window{ .rows = 28, .cols = 100 };
    _ = app.refreshDelegations(1000);
    try app.openWorkList(window);
    try std.testing.expect(app.overlay == .work_list);

    const wl = &app.overlay.work_list;
    const projection = app.work_projection.?;
    try wl.startCancelConfirm(allocator, projection.entries[0]);
    try std.testing.expect(wl.hasModalPrompt());
    try std.testing.expectEqual(delegation_ui.WorkModal.confirm_cancel, wl.activeModal());
    try std.testing.expectEqual(FocusSurface{ .work_overlay = .confirm_cancel }, app.focusSurface());

    try app.prepareOverlay(window);
    const ro = app.rendered_overlay.?;
    for (ro.hits) |h| {
        switch (h.action) {
            .open_job, .start_steer, .start_answer, .mark_handled, .select_work_index, .select_tab => {
                try std.testing.expect(!app.handleOverlayClick(window, h.row, h.start_col));
            },
            else => {},
        }
    }
    try std.testing.expect(app.active_thread == null);
    try std.testing.expect(app.overlay == .work_list);
    try std.testing.expect(app.overlay.work_list.confirm_cancel_id != null);
}
