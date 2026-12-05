const std = @import("std");

pub const max_attachments = 8;
pub const max_bytes = 20 * 1024 * 1024;
pub const Format = enum {
    png,
    jpeg,
    webp,
    gif,

    pub fn mimeType(self: Format) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .webp => "image/webp",
            .gif => "image/gif",
        };
    }

    pub fn sniff(bytes: []const u8) ?Format {
        if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
        if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return .jpeg;
        if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) return .gif;
        if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
        return null;
    }
};

pub const Attachment = struct {
    format: Format,
    bytes: []const u8,
};

pub fn clone(allocator: std.mem.Allocator, images: []const Attachment) ![]Attachment {
    const copies = try allocator.alloc(Attachment, images.len);
    var count: usize = 0;
    errdefer {
        for (copies[0..count]) |attachment| allocator.free(attachment.bytes);
        allocator.free(copies);
    }
    for (images, copies) |source, *destination| {
        destination.* = .{ .format = source.format, .bytes = try allocator.dupe(u8, source.bytes) };
        count += 1;
    }
    return copies;
}

pub fn free(allocator: std.mem.Allocator, images: []const Attachment) void {
    for (images) |attachment| allocator.free(attachment.bytes);
    allocator.free(images);
}

pub const Dimensions = struct { width: u32, height: u32 };

pub fn pngDimensions(attachment: Attachment) ?Dimensions {
    const bytes = attachment.bytes;
    if (attachment.format != .png or bytes.len < 24 or !std.mem.eql(u8, bytes[8..16], "\x00\x00\x00\x0dIHDR")) return null;
    const width = std.mem.readInt(u32, bytes[16..20], .big);
    const height = std.mem.readInt(u32, bytes[20..24], .big);
    if (width == 0 or height == 0) return null;
    return .{ .width = width, .height = height };
}

pub fn badge(buffer: []u8, attachment: Attachment, index: usize) []const u8 {
    const kib = (attachment.bytes.len + 1023) / 1024;
    return std.fmt.bufPrint(buffer, "[image #{d} · {s} · {d} KiB]", .{ index, @tagName(attachment.format), kib }) catch "[image]";
}
