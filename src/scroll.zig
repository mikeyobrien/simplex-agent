const std = @import("std");

pub const ScrollState = union(enum) {
    auto,
    manual: Manual,

    pub const Manual = struct {
        top: usize,
        target: usize,
    };

    pub fn pinAuto(self: *ScrollState) void {
        self.* = .auto;
    }

    pub fn isAnimating(self: ScrollState) bool {
        return switch (self) {
            .auto => false,
            .manual => |state| state.top != state.target,
        };
    }

    pub fn firstVisible(self: ScrollState, total_rows: usize, viewport_rows: usize, anchor_row: ?usize) usize {
        const max_scroll = total_rows -| viewport_rows;
        if (max_scroll == 0) return 0;

        return switch (self) {
            .auto => if (anchor_row) |anchor| @min(anchor, max_scroll) else max_scroll,
            .manual => |state| @min(state.top, max_scroll),
        };
    }

    pub fn jumpBy(
        self: *ScrollState,
        total_rows: usize,
        viewport_rows: usize,
        anchor_row: ?usize,
        delta: isize,
    ) bool {
        const max_scroll = total_rows -| viewport_rows;
        const current = self.firstVisible(total_rows, viewport_rows, anchor_row);
        const next = clampDelta(current, delta, max_scroll);
        self.* = .{ .manual = .{ .top = next, .target = next } };
        return next != current;
    }

    pub fn jumpToBottom(
        self: *ScrollState,
        total_rows: usize,
        viewport_rows: usize,
        anchor_row: ?usize,
    ) bool {
        const max_scroll = total_rows -| viewport_rows;
        const current = self.firstVisible(total_rows, viewport_rows, anchor_row);
        const was_animating = self.isAnimating();
        self.* = .{ .manual = .{ .top = max_scroll, .target = max_scroll } };
        return current != max_scroll or was_animating;
    }

    pub fn jumpToTop(
        self: *ScrollState,
        total_rows: usize,
        viewport_rows: usize,
        anchor_row: ?usize,
    ) bool {
        const current = self.firstVisible(total_rows, viewport_rows, anchor_row);
        const was_animating = self.isAnimating();
        self.* = .{ .manual = .{ .top = 0, .target = 0 } };
        return current != 0 or was_animating;
    }

    pub fn smoothBy(
        self: *ScrollState,
        total_rows: usize,
        viewport_rows: usize,
        anchor_row: ?usize,
        delta: isize,
    ) bool {
        const max_scroll = total_rows -| viewport_rows;
        const current = self.firstVisible(total_rows, viewport_rows, anchor_row);
        const base_target = switch (self.*) {
            .auto => current,
            .manual => |state| @min(state.target, max_scroll),
        };
        const next_target = clampDelta(base_target, delta, max_scroll);
        self.* = .{ .manual = .{ .top = current, .target = next_target } };
        return self.step(total_rows, viewport_rows);
    }

    pub fn step(self: *ScrollState, total_rows: usize, viewport_rows: usize) bool {
        const max_scroll = total_rows -| viewport_rows;
        switch (self.*) {
            .auto => return false,
            .manual => |*state| {
                state.top = @min(state.top, max_scroll);
                state.target = @min(state.target, max_scroll);
                if (state.top == state.target) return false;

                if (state.top < state.target) {
                    const distance = state.target - state.top;
                    const delta = @max((distance + 2) / 3, 1);
                    state.top = @min(state.top + delta, state.target);
                } else {
                    const distance = state.top - state.target;
                    const delta = @max((distance + 2) / 3, 1);
                    state.top = @max(state.top -| delta, state.target);
                }
                return true;
            },
        }
    }
};

fn clampDelta(current: usize, delta: isize, max_scroll: usize) usize {
    if (delta < 0) return current -| @as(usize, @intCast(-delta));
    return @min(current + @as(usize, @intCast(delta)), max_scroll);
}

test "auto mode pins long content to anchor row and falls back to bottom without anchor" {
    const state: ScrollState = .auto;
    try std.testing.expectEqual(@as(usize, 0), state.firstVisible(8, 10, 4));
    try std.testing.expectEqual(@as(usize, 12), state.firstVisible(40, 10, 12));
    try std.testing.expectEqual(@as(usize, 30), state.firstVisible(40, 10, 35));
    try std.testing.expectEqual(@as(usize, 30), state.firstVisible(40, 10, null));
}

test "smooth scroll accumulates burst impulses and eases symmetrically down and up to target" {
    var state: ScrollState = .auto;
    try std.testing.expect(state.smoothBy(50, 10, 0, 6));
    try std.testing.expect(state.smoothBy(50, 10, 0, 6));
    try std.testing.expect(state.isAnimating());

    var down_frames: usize = 0;
    while (state.step(50, 10)) {
        down_frames += 1;
        try std.testing.expect(down_frames < 20);
    }
    try std.testing.expect(!state.isAnimating());
    try std.testing.expectEqual(@as(usize, 12), state.firstVisible(50, 10, 0));

    try std.testing.expect(state.smoothBy(50, 10, 0, -9));
    var up_frames: usize = 0;
    while (state.step(50, 10)) {
        up_frames += 1;
        try std.testing.expect(up_frames < 20);
    }
    try std.testing.expect(!state.isAnimating());
    try std.testing.expectEqual(@as(usize, 3), state.firstVisible(50, 10, 0));
}

test "viewport growth clamps active scroll target and halts animation instead of spinning" {
    var state: ScrollState = .auto;
    try std.testing.expect(state.smoothBy(30, 10, 0, 18));
    try std.testing.expect(state.isAnimating());

    try std.testing.expect(!state.step(30, 28));
    try std.testing.expect(!state.isAnimating());
    try std.testing.expectEqual(@as(usize, 2), state.firstVisible(30, 28, 0));
}

test "jumpToBottom snaps from pinned anchor or upward animation to bottom and is a no-op once there" {
    var state: ScrollState = .auto;
    try std.testing.expectEqual(@as(usize, 6), state.firstVisible(40, 10, 6));
    try std.testing.expect(state.jumpToBottom(40, 10, 6));
    try std.testing.expectEqual(@as(usize, 30), state.firstVisible(40, 10, 6));
    try std.testing.expect(!state.isAnimating());
    try std.testing.expect(!state.jumpToBottom(40, 10, 6));

    try std.testing.expect(state.smoothBy(40, 10, 6, -15));
    try std.testing.expect(state.isAnimating());
    try std.testing.expect(state.jumpToBottom(40, 10, 6));
    try std.testing.expect(!state.isAnimating());
    try std.testing.expectEqual(@as(usize, 30), state.firstVisible(40, 10, 6));

    try std.testing.expect(state.jumpToTop(40, 10, 6));
    try std.testing.expectEqual(@as(usize, 0), state.firstVisible(40, 10, 6));
    try std.testing.expect(!state.jumpToTop(40, 10, 6));
}
