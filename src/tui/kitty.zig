const std = @import("std");
const image = @import("../image.zig");

pub fn supported(env: *const std.process.Environ.Map) bool {
    if (env.get("TMUX") != null or env.get("STY") != null) return false;
    if (env.get("KITTY_WINDOW_ID") != null or env.get("GHOSTTY_RESOURCES_DIR") != null) return true;
    const term = env.get("TERM") orelse "";
    const program = env.get("TERM_PROGRAM") orelse "";
    return std.mem.eql(u8, term, "xterm-kitty") or std.mem.eql(u8, program, "ghostty") or std.mem.eql(u8, program, "WezTerm");
}

pub const Size = struct { cols: usize, rows: usize };

pub fn inlineImageColumn(chat_offset: usize) usize {
    return chat_offset + 2;
}

pub fn thumbnail(attachment: image.Attachment, available_cols: usize) ?Size {
    const dimensions = image.pngDimensions(attachment) orelse return null;
    if (@as(u64, dimensions.width) * dimensions.height > 16_000_000 or available_cols < 12) return null;
    const max_cols = @min(available_cols, 28);
    const max_rows = 6;
    const cols = @min(max_cols, @max(1, @as(u64, dimensions.width) * max_rows * 2 / dimensions.height));
    const rows = @min(max_rows, @max(1, std.math.divCeil(u64, cols * @as(u64, dimensions.height), @as(u64, dimensions.width) * 2) catch unreachable));
    return .{ .cols = @intCast(cols), .rows = @intCast(rows) };
}

pub fn appendPng(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: u32, size: Size, png: []const u8) error{OutOfMemory}!void {
    const encoder = std.base64.standard.Encoder;
    var buffer: [4096]u8 = undefined;
    const decoded_chunk = 3072;
    var remaining = png;
    var first = true;
    while (remaining.len != 0) {
        const count = @min(remaining.len, decoded_chunk);
        const chunk = encoder.encode(&buffer, remaining[0..count]);
        remaining = remaining[count..];
        const more: usize = @intFromBool(remaining.len != 0);
        if (first) {
            try out.print(allocator, "\x1b_Ga=T,t=d,f=100,q=2,i={d},c={d},r={d},C=1,m={d};", .{ id, size.cols, size.rows, more });
            first = false;
        } else {
            try out.print(allocator, "\x1b_Gm={d};", .{more});
        }
        try out.appendSlice(allocator, chunk);
        try out.appendSlice(allocator, "\x1b\\");
    }
}

pub fn appendPlace(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: u32, size: Size) error{OutOfMemory}!void {
    try out.print(allocator, "\x1b_Ga=p,q=2,i={d},c={d},r={d},C=1\x1b\\", .{ id, size.cols, size.rows });
}

pub fn appendDeletePlacement(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: u32) error{OutOfMemory}!void {
    try out.print(allocator, "\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{id});
}

pub fn appendDelete(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: u32) error{OutOfMemory}!void {
    try out.print(allocator, "\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{id});
}

test "Kitty uploads base64 in independently bounded APC chunks" {
    const allocator = std.testing.allocator;
    const bytes: [3075]u8 = @splat('a');
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendPng(&out, allocator, 12, .{ .cols = 7, .rows = 3 }, &bytes);
    var chunks = std.mem.splitSequence(u8, out.items, "\x1b\\");
    const first = chunks.next().?;
    const first_header = "\x1b_Ga=T,t=d,f=100,q=2,i=12,c=7,r=3,C=1,m=1;";
    try std.testing.expect(std.mem.startsWith(u8, first, first_header));
    try std.testing.expectEqual(@as(usize, 4096), first.len - first_header.len);
    try std.testing.expectEqualStrings("\x1b_Gm=0;YWFh", chunks.next().?);
    try std.testing.expectEqualStrings("", chunks.next().?);
}

test "Kitty places existing images and deletes placements without freeing uploaded data" {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendDeletePlacement(&out, allocator, 42);
    try appendPlace(&out, allocator, 42, .{ .cols = 10, .rows = 4 });
    try appendDelete(&out, allocator, 42);
    try std.testing.expectEqualStrings(
        "\x1b_Ga=d,d=i,i=42,q=2\x1b\\\x1b_Ga=p,q=2,i=42,c=10,r=4,C=1\x1b\\\x1b_Ga=d,d=I,i=42,q=2\x1b\\",
        out.items,
    );
}
