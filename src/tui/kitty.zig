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

pub fn fitViewport(width: u32, height: u32, available_cols: usize, available_rows: usize) ?Size {
    if (width == 0 or height == 0 or available_cols == 0 or available_rows == 0) return null;
    if (@as(u64, width) * height > 32_000_000) return null;
    const cols_for_rows = @max(1, @as(u64, width) * @as(u64, available_rows) * 2 / @as(u64, height));
    const cols: u64 = @min(@as(u64, available_cols), cols_for_rows);
    const rows: u64 = @min(
        @as(u64, available_rows),
        @max(1, std.math.divCeil(u64, cols * @as(u64, height), @as(u64, width) * 2) catch unreachable),
    );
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

pub fn appendScreencastFrame(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    id: u32,
    size: Size,
    png: []const u8,
    replace_existing: bool,
) error{OutOfMemory}!void {
    if (replace_existing) {
        try appendDeletePlacement(out, allocator, id);
    }
    try appendPng(out, allocator, id, size, png);
}

test "Kitty uploads non-repeating bytes across APC base64 chunk boundaries and round-trips byte-for-byte" {
    const allocator = std.testing.allocator;
    var payload: [3072 * 2 + 17]u8 = undefined;
    var prng_state: u64 = 0x9e3779b97f4a7c15;
    for (&payload) |*byte| {
        prng_state = prng_state *% 6364136223846793005 +% 1442695040888963407;
        byte.* = @truncate(prng_state >> 32);
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendPng(&out, allocator, 12, .{ .cols = 7, .rows = 3 }, &payload);

    var reassembled: std.ArrayList(u8) = .empty;
    defer reassembled.deinit(allocator);

    var chunks = std.mem.splitSequence(u8, out.items, "\x1b\\");
    var chunk_index: usize = 0;
    var saw_final = false;
    while (chunks.next()) |chunk| {
        if (chunk.len == 0) {
            try std.testing.expect(saw_final);
            try std.testing.expectEqual(@as(?[]const u8, null), chunks.next());
            break;
        }
        try std.testing.expect(!saw_final);

        const semi = std.mem.indexOfScalar(u8, chunk, ';') orelse return error.TestUnexpectedResult;
        const header = chunk[0..semi];
        const b64 = chunk[semi + 1 ..];
        try std.testing.expect(b64.len > 0 and b64.len <= 4096);

        if (chunk_index == 0) {
            try std.testing.expectEqualStrings("\x1b_Ga=T,t=d,f=100,q=2,i=12,c=7,r=3,C=1,m=1", header);
            try std.testing.expectEqual(@as(usize, 4096), b64.len);
        } else if (chunk_index == 1) {
            try std.testing.expectEqualStrings("\x1b_Gm=1", header);
            try std.testing.expectEqual(@as(usize, 4096), b64.len);
        } else {
            try std.testing.expectEqualStrings("\x1b_Gm=0", header);
            saw_final = true;
        }

        const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(b64);
        const start = reassembled.items.len;
        try reassembled.resize(allocator, start + decoded_len);
        try std.base64.standard.Decoder.decode(reassembled.items[start..], b64);
        chunk_index += 1;
    }

    try std.testing.expect(saw_final);
    try std.testing.expectEqual(@as(usize, 3), chunk_index);
    try std.testing.expectEqualSlices(u8, &payload, reassembled.items);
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

test "Kitty fitViewport scales review panes while preserving aspect ratio and replaces screencast frames" {
    const allocator = std.testing.allocator;
    const fitted = fitViewport(1280, 720, 80, 24).?;
    try std.testing.expect(fitted.cols <= 80 and fitted.cols >= 1);
    try std.testing.expect(fitted.rows <= 24 and fitted.rows >= 1);
    try std.testing.expectEqual(@as(?Size, null), fitViewport(0, 720, 80, 24));
    try std.testing.expectEqual(@as(?Size, null), fitViewport(1280, 720, 0, 24));

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendScreencastFrame(&out, allocator, 77, fitted, "\x89PNG\r\n\x1a\n", false);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "a=d,d=i,i=77") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "a=T,t=d,f=100,q=2,i=77") != null);

    out.clearRetainingCapacity();
    try appendScreencastFrame(&out, allocator, 77, fitted, "\x89PNG\r\n\x1a\n", true);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b_Ga=d,d=i,i=77,q=2\x1b\\\x1b_Ga=T,t=d,f=100,q=2,i=77"));
}
