const std = @import("std");

pub const Queued = struct {
    id: []const u8,
    numeric_id: u64,
    title: []const u8,

    pub fn formatLabel(self: Queued, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return std.fmt.allocPrint(allocator, "Queued #{d} · {s}", .{ self.numeric_id, self.title });
    }

    pub fn clone(self: Queued, allocator: std.mem.Allocator) error{OutOfMemory}!Queued {
        const id = try allocator.dupe(u8, self.id);
        errdefer allocator.free(id);
        return .{ .id = id, .numeric_id = self.numeric_id, .title = try allocator.dupe(u8, self.title) };
    }

    pub fn deinit(self: Queued, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
    }
};
