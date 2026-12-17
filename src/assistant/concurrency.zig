const std = @import("std");
const builtin = @import("builtin");
const config = @import("../config.zig");
const Boundary = @import("isolation.zig").Boundary;

const gib: u64 = 1024 * 1024 * 1024;
const default_profile_workers: usize = 2;
pub const default_ephemeral_workers: usize = 4;

pub fn hostWorkers(cpus: usize, ram_bytes: u64) usize {
    const constrained = @min(cpus / 2, ram_bytes / (4 * gib));
    return @intCast(std.math.clamp(constrained, 2, 8));
}

pub fn detectHostWorkers() usize {
    return hostWorkers(std.Thread.getCpuCount() catch 0, hostMemoryBytes());
}

fn hostMemoryBytes() u64 {
    switch (builtin.os.tag) {
        .macos => {
            var bytes: u64 = 0;
            var size: usize = @sizeOf(u64);
            if (std.c.sysctlbyname("hw.memsize", &bytes, &size, null, 0) == 0 and size == @sizeOf(u64)) return bytes;
        },
        .linux => {
            const linux = std.os.linux;
            var info: linux.Sysinfo = undefined;
            if (linux.sysinfo(&info) == 0) return @as(u64, info.totalram) *| info.mem_unit;
        },
        else => {},
    }
    return 0;
}

pub const Lane = union(enum) {
    host,
    ephemeral,
    container: ?usize,
    remote: ?usize,
};

pub const Budgets = struct {
    host_auto: usize,
    ephemeral_limit: usize = default_ephemeral_workers,
    override: ?usize = null,
    containers: []const config.ContainerProfile = &.{},
    remotes: []const config.RemoteProfile = &.{},
    configured_remotes: []const config.RemoteProfile = &.{},

    pub fn lane(self: Budgets, boundary: Boundary.Spec) Lane {
        return switch (boundary.kind) {
            .shared, .readonly, .worktree => .host,
            .container => .{ .container = profileIndex(self.containers, boundary.profile) },
            .remote => .{ .remote = self.remoteProfileIndex(boundary.profile) },
        };
    }

    fn remoteProfileIndex(self: Budgets, maybe_name: ?[]const u8) ?usize {
        if (profileIndex(self.configured_remotes, maybe_name)) |idx| return idx;
        if (profileIndex(self.remotes, maybe_name)) |idx| return self.configured_remotes.len + idx;
        return null;
    }

    fn remoteProfileAt(self: Budgets, index: usize) config.RemoteProfile {
        if (index < self.configured_remotes.len) return self.configured_remotes[index];
        return self.remotes[index - self.configured_remotes.len];
    }

    pub fn limit(self: Budgets, key: Lane) usize {
        return switch (key) {
            .host => self.override orelse self.host_auto,
            .ephemeral => self.ephemeral_limit,
            .container => |index| if (index) |i| self.profileLimit(self.containers[i].max_workers) else 1,
            .remote => |index| if (index) |i| self.profileLimit(self.remoteProfileAt(i).max_workers) else 1,
        };
    }

    pub fn poolSize(self: Budgets) error{ WorkerPoolTooLarge, InvalidMaxWorkers }!usize {
        if (self.override == 0) return error.InvalidMaxWorkers;
        var count = self.limit(.host);
        count = try addWorkers(count, self.limit(.{ .container = null }));
        count = try addWorkers(count, self.limit(.{ .remote = null }));
        for (self.containers, 0..) |_, index| count = try addWorkers(count, self.limit(.{ .container = index }));
        for (self.configured_remotes, 0..) |_, index| count = try addWorkers(count, self.limit(.{ .remote = index }));
        for (self.remotes, 0..) |_, index| count = try addWorkers(count, self.limit(.{ .remote = self.configured_remotes.len + index }));
        return count;
    }

    fn profileLimit(self: Budgets, configured: ?config.WorkerLimit) usize {
        return self.override orelse if (configured) |limit_value| limit_value.count else default_profile_workers;
    }
};

fn profileIndex(profiles: anytype, maybe_name: ?[]const u8) ?usize {
    const name = maybe_name orelse return null;
    for (profiles, 0..) |profile, index| {
        if (std.mem.eql(u8, name, profile.name)) return index;
    }
    return null;
}

fn addWorkers(current: usize, extra: usize) error{WorkerPoolTooLarge}!usize {
    return std.math.add(usize, current, extra) catch error.WorkerPoolTooLarge;
}

test "host sizing applies both hardware limits and clamps low and high machines" {
    try std.testing.expectEqual(2, hostWorkers(2, 4 * gib));
    try std.testing.expectEqual(2, hostWorkers(0, 0));
    try std.testing.expectEqual(3, hostWorkers(16, 12 * gib));
    try std.testing.expectEqual(7, hostWorkers(14, 36 * gib));
    try std.testing.expectEqual(4, hostWorkers(9, 128 * gib));
    try std.testing.expectEqual(8, hostWorkers(64, 256 * gib));
}

test "profile defaults are independent of host hardware and overridden per lane" {
    var budgets = Budgets{
        .host_auto = 7,
        .containers = &.{.{ .name = "build", .image = "build:latest", .max_workers = .{ .count = 3 } }},
        .remotes = &.{.{ .name = "build" }},
    };
    const container = budgets.lane(.{ .kind = .container, .profile = "build" });
    const remote = budgets.lane(.{ .kind = .remote, .profile = "build" });
    try std.testing.expectEqual(3, budgets.limit(container));
    try std.testing.expectEqual(2, budgets.limit(remote));
    try std.testing.expectEqual(14, try budgets.poolSize());
    budgets.override = 5;
    try std.testing.expectEqual(5, budgets.limit(container));
    try std.testing.expectEqual(5, budgets.limit(remote));
    try std.testing.expectEqual(17, try budgets.poolSize());
    budgets.override = null;
    budgets.configured_remotes = &.{.{ .name = "reef", .host = "dev@reef", .max_workers = .{ .count = 4 } }};
    const reef_lane = budgets.lane(.{ .kind = .remote, .profile = "reef" });
    try std.testing.expectEqual(4, budgets.limit(reef_lane));
    budgets.override = std.math.maxInt(usize);
    try std.testing.expectError(error.WorkerPoolTooLarge, budgets.poolSize());
}

test "ephemeral lane is independent of host and delegation pool budgets" {
    const budgets = Budgets{
        .host_auto = 3,
        .ephemeral_limit = 4,
    };
    try std.testing.expectEqual(@as(usize, 3), budgets.limit(.host));
    try std.testing.expectEqual(@as(usize, 4), budgets.limit(.ephemeral));
    try std.testing.expectEqual(@as(usize, 5), try budgets.poolSize());
}
