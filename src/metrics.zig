const std = @import("std");

pub var enabled: bool = false;
pub var frame_rows_visited: u64 = 0;
pub var tool_output_bytes_scanned: u64 = 0;

pub fn reset() void {
    frame_rows_visited = 0;
    tool_output_bytes_scanned = 0;
}

pub inline fn recordRowVisited() void {
    if (enabled) frame_rows_visited += 1;
}

pub inline fn recordToolOutputBytesScanned(bytes: usize) void {
    if (enabled) tool_output_bytes_scanned += bytes;
}

test "metrics are disabled by default and ignore updates while disabled" {
    try std.testing.expect(!enabled);
    reset();
    recordRowVisited();
    recordToolOutputBytesScanned(128);
    try std.testing.expectEqual(@as(u64, 0), frame_rows_visited);
    try std.testing.expectEqual(@as(u64, 0), tool_output_bytes_scanned);

    enabled = true;
    defer {
        enabled = false;
        reset();
    }
    recordRowVisited();
    recordToolOutputBytesScanned(64);
    try std.testing.expectEqual(@as(u64, 1), frame_rows_visited);
    try std.testing.expectEqual(@as(u64, 64), tool_output_bytes_scanned);
}
