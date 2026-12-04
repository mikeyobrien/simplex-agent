const std = @import("std");

pub const ScrollState = union(enum) {
    auto,
    follow_bottom,
    manual: Manual,

    pub const Manual = struct {
        top: usize,
        target: usize,
    };

    pub fn pinAuto(self: *ScrollState) void {
        self.* = .auto;
    }

    pub fn pinBottom(self: *ScrollState) void {
        self.* = .follow_bottom;
    }

    pub fn isAnimating(self: ScrollState) bool {
        return switch (self) {
            .auto, .follow_bottom => false,
            .manual => |state| state.top != state.target,
        };
    }

    pub fn firstVisible(self: ScrollState, total_rows: usize, viewport_rows: usize, anchor_row: ?usize) usize {
        const max_scroll = total_rows -| viewport_rows;
        if (max_scroll == 0) return 0;

        return switch (self) {
            .auto => if (anchor_row) |anchor| @min(anchor, max_scroll) else max_scroll,
            .follow_bottom => max_scroll,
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
        const was_animating = self.isAnimating();
        if (next == current and !was_animating) {
            if (delta > 0 and max_scroll > 0 and next == max_scroll and self.* == .manual) {
                self.* = bottomStateFor(max_scroll, anchor_row);
            }
            return false;
        }
        if (delta > 0 and next == max_scroll) {
            self.* = bottomStateFor(max_scroll, anchor_row);
        } else {
            self.* = .{ .manual = .{ .top = next, .target = next } };
        }
        return next != current or was_animating;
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
        if (current == max_scroll and !was_animating) {
            if (max_scroll > 0 and self.* == .manual) {
                self.* = bottomStateFor(max_scroll, anchor_row);
            }
            return false;
        }
        self.* = bottomStateFor(max_scroll, anchor_row);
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
        if (current == 0 and !was_animating) return false;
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
            .auto, .follow_bottom => current,
            .manual => |state| @min(state.target, max_scroll),
        };
        const next_target = clampDelta(base_target, delta, max_scroll);
        if (next_target == current and !self.isAnimating()) {
            if (delta > 0 and max_scroll > 0 and next_target == max_scroll and self.* == .manual) {
                self.* = bottomStateFor(max_scroll, anchor_row);
            }
            return false;
        }
        self.* = .{ .manual = .{ .top = current, .target = next_target } };
        return self.step(total_rows, viewport_rows, anchor_row);
    }

    pub fn step(self: *ScrollState, total_rows: usize, viewport_rows: usize, anchor_row: ?usize) bool {
        const max_scroll = total_rows -| viewport_rows;
        switch (self.*) {
            .auto, .follow_bottom => return false,
            .manual => |*state| {
                state.top = @min(state.top, max_scroll);
                state.target = @min(state.target, max_scroll);
                if (state.top == state.target) return false;

                const moving_down = state.top < state.target;
                if (moving_down) {
                    const distance = state.target - state.top;
                    const delta = @max((distance + 2) / 3, 1);
                    state.top = @min(state.top + delta, state.target);
                } else {
                    const distance = state.top - state.target;
                    const delta = @max((distance + 2) / 3, 1);
                    state.top = @max(state.top -| delta, state.target);
                }
                if (moving_down and state.top == state.target and state.top == max_scroll) {
                    self.* = bottomStateFor(max_scroll, anchor_row);
                }
                return true;
            },
        }
    }
};

fn bottomStateFor(max_scroll: usize, anchor_row: ?usize) ScrollState {
    if (canReengageAuto(max_scroll, anchor_row)) return .auto;
    return .follow_bottom;
}

fn canReengageAuto(max_scroll: usize, anchor_row: ?usize) bool {
    return if (anchor_row) |anchor| max_scroll <= anchor else true;
}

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

test "no-op scrolls keep auto mode active so streaming keeps auto-scrolling until anchor reaches row 0" {
    var state: ScrollState = .auto;

    try std.testing.expect(!state.smoothBy(8, 10, 6, -3));
    try std.testing.expect(!state.smoothBy(8, 10, 6, 3));
    try std.testing.expect(!state.jumpBy(8, 10, 6, -1));
    try std.testing.expect(!state.jumpToBottom(8, 10, 6));
    try std.testing.expect(!state.jumpToTop(8, 10, 6));
    try std.testing.expectEqual(ScrollState.auto, state);

    try std.testing.expectEqual(@as(usize, 5), state.firstVisible(15, 10, 12));
    try std.testing.expect(!state.smoothBy(15, 10, 12, 3));
    try std.testing.expect(!state.jumpBy(15, 10, 12, 1));
    try std.testing.expect(!state.jumpToBottom(15, 10, 12));
    try std.testing.expectEqual(ScrollState.auto, state);

    try std.testing.expectEqual(@as(usize, 12), state.firstVisible(22, 10, 12));
    try std.testing.expectEqual(@as(usize, 12), state.firstVisible(40, 10, 12));
}

test "scrolling back down to bottom before prompt reaches row 0 re-engages auto-scroll" {
    var state: ScrollState = .auto;

    try std.testing.expectEqual(@as(usize, 15), state.firstVisible(25, 10, 20));
    try std.testing.expect(state.jumpBy(25, 10, 20, -5));
    try std.testing.expectEqual(@as(usize, 10), state.firstVisible(25, 10, 20));

    try std.testing.expect(state.smoothBy(25, 10, 20, 10));
    while (state.step(25, 10, 20)) {}
    try std.testing.expectEqual(ScrollState.auto, state);

    try std.testing.expectEqual(@as(usize, 18), state.firstVisible(28, 10, 20));
    try std.testing.expectEqual(@as(usize, 20), state.firstVisible(35, 10, 20));
}

test "jumping or scrolling to bottom past prompt-top engages live follow_bottom until user scrolls up" {
    var state: ScrollState = .auto;

    try std.testing.expectEqual(@as(usize, 6), state.firstVisible(40, 10, 6));
    try std.testing.expect(state.jumpToBottom(40, 10, 6));
    try std.testing.expectEqual(ScrollState.follow_bottom, state);
    try std.testing.expectEqual(@as(usize, 30), state.firstVisible(40, 10, 6));

    try std.testing.expectEqual(@as(usize, 45), state.firstVisible(55, 10, 6));
    try std.testing.expectEqual(@as(usize, 49), state.firstVisible(55, 6, 6));

    try std.testing.expect(state.jumpBy(55, 10, 6, -4));
    try std.testing.expectEqual(@as(usize, 41), state.firstVisible(55, 10, 6));
    try std.testing.expectEqual(@as(usize, 41), state.firstVisible(70, 10, 6));

    try std.testing.expect(state.smoothBy(70, 10, 6, 40));
    while (state.step(70, 10, 6)) {}
    try std.testing.expectEqual(ScrollState.follow_bottom, state);
    try std.testing.expectEqual(@as(usize, 70), state.firstVisible(80, 10, 6));
}

test "smooth scroll accumulates burst impulses and eases symmetrically down and up to target" {
    var state: ScrollState = .auto;
    try std.testing.expect(state.smoothBy(50, 10, 0, 6));
    try std.testing.expect(state.smoothBy(50, 10, 0, 6));
    try std.testing.expect(state.isAnimating());

    var down_frames: usize = 0;
    while (state.step(50, 10, 0)) {
        down_frames += 1;
        try std.testing.expect(down_frames < 20);
    }
    try std.testing.expect(!state.isAnimating());
    try std.testing.expectEqual(@as(usize, 12), state.firstVisible(50, 10, 0));

    try std.testing.expect(state.smoothBy(50, 10, 0, -9));
    var up_frames: usize = 0;
    while (state.step(50, 10, 0)) {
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

    try std.testing.expect(!state.step(30, 28, 0));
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
