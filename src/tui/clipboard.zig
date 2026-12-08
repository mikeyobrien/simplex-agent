const std = @import("std");
const builtin = @import("builtin");
const image = @import("../image.zig");

pub const Reader = struct {
    context: ?*anyopaque = null,
    read: *const fn (?*anyopaque, std.mem.Allocator, std.Io, usize) anyerror!?[]u8 = readSystem,

    pub fn capture(self: Reader, allocator: std.mem.Allocator, io: std.Io, limit: usize) !?image.Attachment {
        const bytes = (try self.read(self.context, allocator, io, limit)) orelse return null;
        errdefer allocator.free(bytes);
        if (bytes.len > limit) return error.ImageTooLarge;
        const format = image.Format.sniff(bytes) orelse {
            allocator.free(bytes);
            return null;
        };
        return .{ .format = format, .bytes = bytes };
    }
};

pub fn capturePath(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, text: []const u8, limit: usize) !?image.Attachment {
    const candidate = std.mem.trim(u8, text, " \t");
    if (candidate.len == 0 or candidate.len > 4096 or std.mem.indexOfAny(u8, candidate, "\x00\r\n") != null) return null;
    if (try readPath(allocator, io, dir, candidate, limit)) |attachment| return attachment;
    var decoded: [4096]u8 = undefined;
    var len: usize = 0;
    var quote: ?u8 = null;
    var index: usize = 0;
    while (index < candidate.len) : (index += 1) {
        const byte = candidate[index];
        if (quote == byte) {
            quote = null;
            continue;
        }
        if (quote == null and (byte == '\'' or byte == '"')) {
            quote = byte;
            continue;
        }
        if (byte == '\\' and quote != '\'') {
            index += 1;
            if (index == candidate.len) return null;
        }
        decoded[len] = candidate[index];
        len += 1;
    }
    const path = decoded[0..len];
    if (quote != null or std.mem.eql(u8, path, candidate)) return null;
    return readPath(allocator, io, dir, path, limit);
}

fn readPath(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, limit: usize) !?image.Attachment {
    const extension = std.Io.Dir.path.extension(path);
    const format: image.Format = if (std.ascii.eqlIgnoreCase(extension, ".png")) .png else if (std.ascii.eqlIgnoreCase(extension, ".jpeg") or std.ascii.eqlIgnoreCase(extension, ".jpg")) .jpeg else if (std.ascii.eqlIgnoreCase(extension, ".webp")) .webp else if (std.ascii.eqlIgnoreCase(extension, ".gif")) .gif else return null;
    const stat = dir.statFile(io, path, .{}) catch return null;
    if (stat.kind != .file) return null;
    const file = dir.openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const open_stat = file.stat(io) catch return null;
    if (open_stat.kind != .file) return null;
    var signature: [12]u8 = undefined;
    const count = file.readPositionalAll(io, &signature, 0) catch return null;
    if (image.Format.sniff(signature[0..count]) != format) return null;
    if (open_stat.size > limit) return error.ImageTooLarge;
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = reader.interface.allocRemaining(allocator, .limited(limit +| 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.ImageTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (bytes.len > limit) {
        allocator.free(bytes);
        return error.ImageTooLarge;
    }
    if (image.Format.sniff(bytes) != format) {
        allocator.free(bytes);
        return null;
    }
    return .{ .format = format, .bytes = bytes };
}

fn command(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, limit: usize) !?[]u8 {
    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    }) catch |err| switch (err) {
        error.StreamTooLong => return error.ImageTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    allocator.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0 and result.stdout.len != 0) return result.stdout;
    allocator.free(result.stdout);
    return null;
}

pub const Delivery = enum {
    copied_native,
    sent_osc52,
    failed,
};

pub const Writer = struct {
    context: ?*anyopaque = null,
    write: *const fn (?*anyopaque, std.mem.Allocator, std.Io, []const u8) anyerror!bool = writeSystem,
    write_osc52: *const fn (?*anyopaque, std.Io, []const u8) anyerror!bool = writeStdoutOsc52,

    pub fn copy(self: Writer, allocator: std.mem.Allocator, io: std.Io, text: []const u8) !bool {
        if (text.len == 0) return false;
        return self.write(self.context, allocator, io, text);
    }

    pub fn sendOsc52(self: Writer, allocator: std.mem.Allocator, io: std.Io, text: []const u8) !bool {
        if (text.len == 0) return false;
        const osc52 = try formatOsc52(allocator, text);
        defer allocator.free(osc52);
        return self.write_osc52(self.context, io, osc52);
    }

    pub fn deliver(self: Writer, allocator: std.mem.Allocator, io: std.Io, text: []const u8, allow_osc52: bool) Delivery {
        const native_ok = self.copy(allocator, io, text) catch false;
        var osc52_ok = false;
        if (allow_osc52) {
            osc52_ok = self.sendOsc52(allocator, io, text) catch false;
        }
        if (native_ok) return .copied_native;
        if (osc52_ok) return .sent_osc52;
        return .failed;
    }
};

fn writeStdoutOsc52(_: ?*anyopaque, io: std.Io, osc52: []const u8) !bool {
    std.Io.File.stdout().writeStreamingAll(io, osc52) catch return false;
    return true;
}

pub fn formatOsc52(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    const encoded_len = std.base64.standard.Encoder.calcSize(text.len);
    const prefix = "\x1b]52;c;";
    const suffix = "\x07";
    const out = try allocator.alloc(u8, prefix.len + encoded_len + suffix.len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len .. prefix.len + encoded_len], text);
    @memcpy(out[prefix.len + encoded_len ..], suffix);
    return out;
}

fn writeCommand(io: std.Io, argv: []const []const u8, text: []const u8) bool {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(io, text) catch {
            stdin_file.close(io);
            child.stdin = null;
            _ = child.wait(io) catch {};
            return false;
        };
        stdin_file.close(io);
        child.stdin = null;
    }
    const term = child.wait(io) catch return false;
    return term == .exited and term.exited == 0;
}

fn writeSystem(_: ?*anyopaque, _: std.mem.Allocator, io: std.Io, text: []const u8) !bool {
    return switch (builtin.os.tag) {
        .macos => writeCommand(io, &.{"/usr/bin/pbcopy"}, text),
        .linux => blk: {
            if (writeCommand(io, &.{"wl-copy"}, text)) break :blk true;
            break :blk writeCommand(io, &.{ "xclip", "-selection", "clipboard", "-in" }, text);
        },
        else => false,
    };
}

pub fn readText(allocator: std.mem.Allocator, io: std.Io, limit: usize) ?[]u8 {
    return switch (builtin.os.tag) {
        .macos => command(allocator, io, &.{"/usr/bin/pbpaste"}, limit) catch null,
        .linux => blk: {
            if (command(allocator, io, &.{ "wl-paste", "--no-newline", "--type", "text" }, limit) catch null) |bytes| break :blk bytes;
            break :blk command(allocator, io, &.{ "xclip", "-selection", "clipboard", "-t", "UTF8_STRING", "-o" }, limit) catch null;
        },
        else => null,
    };
}

fn readSystem(_: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, limit: usize) !?[]u8 {
    switch (builtin.os.tag) {
        .linux => {
            if (try command(allocator, io, &.{ "wl-paste", "--type", "image/png" }, limit)) |bytes| return bytes;
            return command(allocator, io, &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" }, limit);
        },
        .macos => {
            if (try command(allocator, io, &.{ "pngpaste", "-" }, limit)) |bytes| return bytes;
            return command(allocator, io, &.{ "/usr/bin/osascript", "-l", "JavaScript", "-e", mac_script }, limit);
        },
        else => return null,
    }
}

const mac_script =
    \\ObjC.import('AppKit');
    \\ObjC.import('Foundation');
    \\const pasteboard = $.NSPasteboard.generalPasteboard;
    \\let data = pasteboard.dataForType('public.png');
    \\if (data.isNil()) {
    \\  const tiff = pasteboard.dataForType('public.tiff');
    \\  if (!tiff.isNil()) {
    \\    const bitmap = $.NSBitmapImageRep.imageRepWithData(tiff);
    \\    if (!bitmap.isNil()) data = bitmap.representationUsingTypeProperties(4, $.NSDictionary.dictionary);
    \\  }
    \\}
    \\if (!data.isNil()) $.NSFileHandle.fileHandleWithStandardOutput.writeData(data);
;

test "pasted paths attach matching local PNG and JPEG files without swallowing ordinary text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
    const jpeg = "\xff\xd8\xff\xe0\x00\x10JFIF\x00\xff\xd9";
    try tmp.dir.writeFile(io, .{ .sub_path = "sky map.PNG", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "photo's copy.jpeg", .data = jpeg });
    try tmp.dir.writeFile(io, .{ .sub_path = "not-an-image.png", .data = "normal text" });
    for ([_][]const u8{ "sky map.PNG", "sky\\ map.PNG ", "'sky map.PNG'" }) |path| {
        const attachment = (try capturePath(allocator, io, tmp.dir, path, png.len)).?;
        defer allocator.free(attachment.bytes);
        try std.testing.expectEqual(image.Format.png, attachment.format);
        try std.testing.expectEqualStrings(png, attachment.bytes);
    }
    const attachment = (try capturePath(allocator, io, tmp.dir, "\"photo's copy.jpeg\"", jpeg.len)).?;
    defer allocator.free(attachment.bytes);
    try std.testing.expectEqual(image.Format.jpeg, attachment.format);
    try std.testing.expectEqualStrings(jpeg, attachment.bytes);
    for ([_][]const u8{ "See sky map.PNG", "sky map.PNG\nother text", "not-an-image.png", "missing.jpg" }) |text| {
        try std.testing.expect((try capturePath(allocator, io, tmp.dir, text, 100)) == null);
    }
    try std.testing.expectError(error.ImageTooLarge, capturePath(allocator, io, tmp.dir, "sky map.PNG", png.len - 1));
}

test "clipboard reader identifies actual image MIME and rejects invalid or oversized bytes" {
    const Fake = struct {
        fn read(context: ?*anyopaque, allocator: std.mem.Allocator, _: std.Io, _: usize) !?[]u8 {
            const contents: *[]const u8 = @ptrCast(@alignCast(context.?));
            return try allocator.dupe(u8, contents.*);
        }
    };
    var contents: []const u8 = "RIFF\x04\x00\x00\x00WEBP";
    const reader: Reader = .{ .context = @ptrCast(&contents), .read = Fake.read };
    const allocator = std.testing.allocator;
    const attachment = (try reader.capture(allocator, std.testing.io, 100)).?;
    defer allocator.free(attachment.bytes);
    try std.testing.expectEqualStrings("image/webp", attachment.format.mimeType());
    try std.testing.expectError(error.ImageTooLarge, reader.capture(allocator, std.testing.io, 11));
    contents = "not an image";
    try std.testing.expect((try reader.capture(allocator, std.testing.io, 100)) == null);
}

test "clipboard writer copies text via injectable writer and formats OSC 52 sequence" {
    const allocator = std.testing.allocator;
    const osc = try formatOsc52(allocator, "hello work #42");
    defer allocator.free(osc);
    try std.testing.expectEqualStrings("\x1b]52;c;aGVsbG8gd29yayAjNDI=\x07", osc);

    const Capture = struct {
        copied: ?[]u8 = null,
        fn write(ctx: ?*anyopaque, alloc: std.mem.Allocator, _: std.Io, text: []const u8) !bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.copied) |old| alloc.free(old);
            self.copied = try alloc.dupe(u8, text);
            return true;
        }
    };
    var cap: Capture = .{};
    defer if (cap.copied) |c| allocator.free(c);
    const writer: Writer = .{ .context = @ptrCast(&cap), .write = Capture.write };
    try std.testing.expect(try writer.copy(allocator, std.testing.io, "copied summary"));
    try std.testing.expectEqualStrings("copied summary", cap.copied.?);
    try std.testing.expect(!(try writer.copy(allocator, std.testing.io, "")));
}

test "clipboard writer deliver distinguishes native copy, OSC 52 fallback, and failure" {
    const allocator = std.testing.allocator;
    const Probe = struct {
        native_ok: bool = false,
        osc_ok: bool = false,
        native_calls: usize = 0,
        osc_calls: usize = 0,

        fn writeNative(ctx: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: []const u8) !bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.native_calls += 1;
            return self.native_ok;
        }
        fn writeOsc(ctx: ?*anyopaque, _: std.Io, _: []const u8) !bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.osc_calls += 1;
            return self.osc_ok;
        }
    };

    var probe: Probe = .{ .native_ok = true, .osc_ok = false };
    const writer: Writer = .{ .context = @ptrCast(&probe), .write = Probe.writeNative, .write_osc52 = Probe.writeOsc };
    try std.testing.expectEqual(Delivery.copied_native, writer.deliver(allocator, std.testing.io, "payload", false));
    try std.testing.expectEqual(@as(usize, 1), probe.native_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.osc_calls);

    probe = .{ .native_ok = true, .osc_ok = true };
    try std.testing.expectEqual(Delivery.copied_native, writer.deliver(allocator, std.testing.io, "payload", true));
    try std.testing.expectEqual(@as(usize, 1), probe.native_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.osc_calls);

    probe = .{ .native_ok = false, .osc_ok = true };
    try std.testing.expectEqual(Delivery.sent_osc52, writer.deliver(allocator, std.testing.io, "payload", true));
    try std.testing.expectEqual(@as(usize, 1), probe.native_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.osc_calls);

    probe = .{ .native_ok = false, .osc_ok = true };
    try std.testing.expectEqual(Delivery.failed, writer.deliver(allocator, std.testing.io, "payload", false));
    try std.testing.expectEqual(@as(usize, 0), probe.osc_calls);

    probe = .{ .native_ok = false, .osc_ok = false };
    try std.testing.expectEqual(Delivery.failed, writer.deliver(allocator, std.testing.io, "payload", true));
    try std.testing.expectEqual(Delivery.failed, writer.deliver(allocator, std.testing.io, "", true));
}
