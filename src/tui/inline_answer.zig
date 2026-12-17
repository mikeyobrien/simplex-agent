const std = @import("std");
const store = @import("../assistant/store.zig");
const ui = @import("delegation_ui.zig");
const shape = @import("../codeshape/codeshape.zig");
const pal = shape.palette;
const Allocator = std.mem.Allocator;

const Target = struct {
    number: u64,
    guard: store.WorkGuard,

    fn from(entry: store.WorkEntry) Target {
        return .{ .number = entry.numeric_id, .guard = entry.guard };
    }

    fn matches(self: Target, entry: store.WorkEntry) bool {
        return std.meta.eql(self, from(entry));
    }
};

pub const Panel = struct {
    focused: bool = false,
    target: ?Target = null,
    answered: ?Target = null,
    selected: ?usize = null,
    editing: bool = false,
    note: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    failure: ?[]const u8 = null,
    pasting: bool = false,

    pub fn leave(self: *Panel) void {
        self.note.clearRetainingCapacity();
        self.* = .{ .note = self.note, .answered = self.answered };
    }

    pub fn current(self: *const Panel, projection: ?store.WorkProjection) ?store.WorkEntry {
        const p = projection orelse return null;
        for (p.entries[0..p.need_you]) |entry| {
            if (entry.obligation != .answer or !entry.actions.answer) continue;
            if (self.answered) |sent| if (sent.matches(entry)) continue;
            if (self.target) |target| if (!target.matches(entry)) continue;
            return entry;
        }
        return null;
    }

    pub fn abortPaste(self: *Panel) void {
        self.pasting = false;
    }

    pub fn focus(self: *Panel, entry: store.WorkEntry) void {
        self.focused = true;
        self.pasting = false;
        self.target = Target.from(entry);
        self.editing = entry.question_choices.len == 0;
    }

    pub fn pick(self: *Panel, entry: store.WorkEntry, index: usize) void {
        if (index >= entry.question_choices.len) return;
        self.focus(entry);
        self.selected = index;
        self.failure = null;
    }

    pub fn answer(self: *const Panel, allocator: Allocator, entry: store.WorkEntry) !?[]u8 {
        const note = std.mem.trim(u8, self.note.items, " \t");
        if (!std.unicode.utf8ValidateSlice(note)) return null;
        if (self.selected) |i| {
            const choice = entry.question_choices[i];
            return try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ choice, if (note.len > 0) ": " else "", note });
        }
        if (note.len == 0) return null;
        return try allocator.dupe(u8, note);
    }

    pub fn insert(self: *Panel, allocator: Allocator, text: []const u8) !void {
        if (self.editing) _ = try ui.draftInsertTextSingleLine(allocator, &self.note, &self.cursor, text);
    }

    pub fn input(self: *Panel, allocator: Allocator, entry: store.WorkEntry, event: @import("terminal.zig").Event) !void {
        self.failure = null;
        if (!self.editing) {
            if (event != .char or self.pasting) return;
            switch (event.char) {
                '1'...'8' => self.pick(entry, event.char - '1'),
                'n', 'N' => self.editing = true,
                else => {},
            }
            return;
        }
        const buf = &self.note;
        const pos = &self.cursor;
        _ = switch (event) {
            .char => |b| try ui.draftInsertTextSingleLine(allocator, buf, pos, &.{b}),
            .repeated_work_key => |b| try ui.draftInsertByte(allocator, buf, pos, b),
            .backspace => ui.draftBackspace(buf, pos),
            .delete_forward => ui.draftDeleteForward(buf, pos),
            .delete_word, .delete_word_backward => ui.draftDeleteWordBackward(buf, pos),
            .kill_line => ui.draftKillToStart(buf, pos),
            .cursor_left => ui.draftMoveLeft(buf, pos),
            .cursor_right => ui.draftMoveRight(buf, pos),
            .cursor_home => ui.draftMoveHome(pos),
            .cursor_end => ui.draftMoveEnd(buf, pos),
            .tab => if (self.pasting) try ui.draftInsertByte(allocator, buf, pos, ' ') else false,
            else => false,
        };
    }
};

pub const View = struct {
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList([]const u8) = .empty,
    choices_start: usize = 0,
    choices_end: usize = 0,
    width: usize = 0,
    color: bool = false,
    revision: u64 = 0,

    pub fn deinit(self: *View) void {
        self.arena.deinit();
    }

    fn row(self: *View, style: []const u8, text: []const u8) !void {
        const a = self.arena.allocator();
        const clipped = try ui.truncateToCols(a, text, self.width -| 2);
        const line = if (self.color)
            try std.fmt.allocPrint(a, pal.number ++ "▎ \x1b[0m{s}{s}\x1b[0m", .{ style, clipped })
        else
            try std.fmt.allocPrint(a, "▎ {s}", .{clipped});
        try self.rows.append(a, line);
    }

    pub fn build(allocator: Allocator, panel: *const Panel, entry: ?store.WorkEntry, width: usize, color: bool, revision: u64) !View {
        var view = View{ .arena = std.heap.ArenaAllocator.init(allocator), .width = width, .color = color, .revision = revision };
        errdefer view.deinit();
        const e = entry orelse {
            try view.row(pal.number, "Question changed · Esc Chat");
            return view;
        };
        const a = view.arena.allocator();
        const choices = e.question_choices;
        const status = if (!panel.focused) "Needs you" else if (panel.editing) "Answering" else try std.fmt.allocPrint(a, "1–{d} Select", .{choices.len});
        const title = try ui.singleLineClean(a, e.title);
        const label = try std.fmt.allocPrint(a, "#{d} {s}", .{ e.numeric_id, title });
        const room = width -| (shape.displayWidth(status) + 5);
        try view.row(pal.number, if (room >= 8) try std.fmt.allocPrint(a, "{s} · {s}", .{ try ui.truncateToCols(a, label, room), status }) else label);
        var question: []const u8 = try ui.singleLineClean(a, e.context);
        for (0..3) |i| {
            const end = shape.nextColumnEnd(question, width -| 2);
            if (end == question.len or end == 0 or i == 2) {
                try view.row(pal.bold, question);
                break;
            }
            const split = std.mem.lastIndexOfScalar(u8, question[0..end], ' ') orelse end;
            try view.row(pal.bold, question[0..split]);
            question = std.mem.trimStart(u8, question[split..], " ");
        }
        view.choices_start = view.rows.items.len;
        for (choices, 0..) |choice, i| {
            const picked = panel.selected == i;
            const line = try std.fmt.allocPrint(a, "{s}{d}  {s}", .{ if (picked) "› " else "  ", i + 1, try ui.singleLineClean(a, choice) });
            try view.row(if (picked) pal.string ++ pal.bold else "", line);
        }
        view.choices_end = view.rows.items.len;
        if (panel.editing or panel.note.items.len > 0) {
            const prefix = if (panel.selected != null) "Note    " else "Answer  ";
            const before = panel.note.items[0..panel.cursor];
            const after = panel.note.items[panel.cursor..];
            var drop = shape.displayWidth(before) -| (width -| (prefix.len + 4));
            var start: usize = 0;
            while (start < before.len and drop > 0) {
                const g = shape.nextGrapheme(before, start);
                start += g.len;
                drop -|= g.width;
            }
            try view.row("", try std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{ prefix, before[start..], if (panel.editing) "▏" else "", after }));
        }
        const hint = if (!panel.focused)
            (if (width >= 34) "Alt+A Answer · Ctrl+T Work" else "Alt+A Answer")
        else if (panel.editing)
            "Enter Send · Esc Chat"
        else if (width < 36)
            "Enter Send  N Note  Esc"
        else
            "Enter Send · N Note · Esc Chat";
        try view.row(if (panel.failure != null or !panel.focused) pal.number else "\x1b[2m", panel.failure orelse hint);
        return view;
    }
};
