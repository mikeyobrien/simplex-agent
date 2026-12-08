const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const File = Io.File;
const Crc32 = std.hash.Crc32;

pub const crc_prefix = "{\"crc32\":\"";
const legacy_crc_prefix = "{\"crc32\":";
const legacy_data_marker = ",\"data\":";
pub const crc_hex_len = 8;
pub const crc_header_len = crc_prefix.len + crc_hex_len + 2;
pub const max_payload = 64 * 1024 * 1024;
pub const max_line_bytes = max_payload + crc_header_len + 1;
pub const read_chunk_size: usize = 128 * 1024;

pub const SerializedLine = struct {
    line: []u8,
    crc32: u32,
};

pub const ScannedLine = struct {
    offset: u64,
    line_len: u32,
    crc32: u32,
};

pub fn encodeLine(allocator: Allocator, record: anytype) !SerializedLine {
    const body = try std.json.Stringify.valueAlloc(allocator, record, .{});
    defer allocator.free(body);
    return frameJsonObject(allocator, body);
}

pub fn frameJsonObject(allocator: Allocator, body: []const u8) !SerializedLine {
    if (body.len > max_payload) return error.RecordTooLarge;
    if (body.len < 2 or body[0] != '{' or body[body.len - 1] != '}') return error.CorruptLog;
    if (std.mem.indexOfScalar(u8, body, '\n') != null) return error.CorruptLog;

    const crc = Crc32.hash(body);
    var crc_hex: [crc_hex_len]u8 = undefined;
    _ = std.fmt.bufPrint(&crc_hex, "{x:0>8}", .{crc}) catch unreachable;

    const line = try allocator.alloc(u8, crc_header_len + (body.len - 1) + 1);
    @memcpy(line[0..crc_prefix.len], crc_prefix);
    @memcpy(line[crc_prefix.len .. crc_prefix.len + crc_hex_len], &crc_hex);
    line[crc_prefix.len + crc_hex_len] = '"';
    line[crc_prefix.len + crc_hex_len + 1] = ',';
    @memcpy(line[crc_header_len .. crc_header_len + body.len - 1], body[1..]);
    line[line.len - 1] = '\n';
    return .{ .line = line, .crc32 = crc };
}

pub fn verifyLine(raw_line: []const u8) !u32 {
    if (raw_line.len < crc_header_len + 1) return error.CorruptLog;
    if (!std.mem.startsWith(u8, raw_line, crc_prefix)) return error.CorruptLog;
    const hex_slice = raw_line[crc_prefix.len .. crc_prefix.len + crc_hex_len];
    if (raw_line[crc_prefix.len + crc_hex_len] != '"' or raw_line[crc_prefix.len + crc_hex_len + 1] != ',') {
        return error.CorruptLog;
    }
    const expected_crc = std.fmt.parseInt(u32, hex_slice, 16) catch return error.CorruptLog;
    if (computePayloadCrc32(raw_line[crc_header_len..]) != expected_crc) return error.CorruptLog;
    return expected_crc;
}

pub fn unwrapVerifiedJson(raw_line: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, raw_line, crc_prefix)) {
        _ = try verifyLine(raw_line);
        return raw_line;
    }
    if (!std.mem.startsWith(u8, raw_line, legacy_crc_prefix) or raw_line.len == 0 or raw_line[raw_line.len - 1] != '}') {
        return error.CorruptLog;
    }
    const marker_pos = std.mem.indexOf(u8, raw_line, legacy_data_marker) orelse return error.CorruptLog;
    const expected_crc = std.fmt.parseInt(u32, raw_line[legacy_crc_prefix.len..marker_pos], 10) catch return error.CorruptLog;
    const data_json = raw_line[marker_pos + legacy_data_marker.len .. raw_line.len - 1];
    if (data_json.len < 2 or data_json[0] != '{') return error.CorruptLog;
    if (Crc32.hash(data_json) != expected_crc) return error.CorruptLog;
    return data_json;
}

fn computePayloadCrc32(body_without_open_brace: []const u8) u32 {
    var hasher = Crc32.init();
    hasher.update("{");
    hasher.update(body_without_open_brace);
    return hasher.final();
}

pub fn decodeVerifiedRecord(
    comptime RecordType: type,
    allocator: Allocator,
    terminated_line: []const u8,
    expected_crc32: u32,
) !std.json.Parsed(RecordType) {
    if (terminated_line.len == 0 or terminated_line[terminated_line.len - 1] != '\n') return error.CorruptLog;
    const body = terminated_line[0 .. terminated_line.len - 1];
    const crc = try verifyLine(body);
    if (crc != expected_crc32) return error.CorruptLog;
    return parseRecordOwned(RecordType, allocator, body);
}

fn parseRecordOwned(
    comptime RecordType: type,
    allocator: Allocator,
    raw_line: []const u8,
) !std.json.Parsed(RecordType) {
    return std.json.parseFromSlice(RecordType, allocator, raw_line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.CorruptLog,
    };
}

fn parseRecordLeaky(
    comptime RecordType: type,
    arena_allocator: Allocator,
    raw_line: []const u8,
) !RecordType {
    return std.json.parseFromSliceLeaky(RecordType, arena_allocator, raw_line, .{
        .allocate = .alloc_if_needed,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.CorruptLog,
    };
}

pub fn scanFileLines(
    allocator: Allocator,
    io: Io,
    file: File,
    len: u64,
    read_buf: *std.ArrayList(u8),
    ctx: anytype,
    comptime onLine: fn (@TypeOf(ctx), u64, []const u8) anyerror!void,
) !void {
    return scanFileLinesFrom(allocator, io, file, 0, len, read_buf, ctx, onLine);
}

pub fn scanFileLinesFrom(
    allocator: Allocator,
    io: Io,
    file: File,
    start_offset: u64,
    len: u64,
    read_buf: *std.ArrayList(u8),
    ctx: anytype,
    comptime onLine: fn (@TypeOf(ctx), u64, []const u8) anyerror!void,
) !void {
    if (len <= start_offset) return;
    read_buf.clearRetainingCapacity();

    var file_pos: u64 = start_offset;
    var record_offset: u64 = start_offset;
    while (file_pos < len) {
        const got = try readNextChunk(allocator, io, file, file_pos, len, read_buf);
        if (got == 0) break;
        file_pos += got;

        const consumed = try deliverBufferedLines(
            read_buf.items,
            &record_offset,
            ctx,
            onLine,
        );
        compactBuffer(read_buf, consumed);
        if (read_buf.items.len > max_line_bytes) return error.CorruptLog;
    }
}

pub fn scanFileRecords(
    comptime RecordType: type,
    allocator: Allocator,
    io: Io,
    file: File,
    len: u64,
    read_buf: *std.ArrayList(u8),
    line_arena: *std.heap.ArenaAllocator,
    ctx: anytype,
    comptime onRecord: fn (@TypeOf(ctx), ScannedLine, RecordType) anyerror!void,
) !void {
    const Adapter = struct {
        line_arena: *std.heap.ArenaAllocator,
        inner: @TypeOf(ctx),

        fn handleLine(self: *@This(), offset: u64, raw_line: []const u8) anyerror!void {
            if (raw_line.len == 0) return error.CorruptLog;
            const crc = try verifyLine(raw_line);
            const rec = try parseRecordLeaky(RecordType, self.line_arena.allocator(), raw_line);
            try onRecord(self.inner, .{
                .offset = offset,
                .line_len = @intCast(raw_line.len + 1),
                .crc32 = crc,
            }, rec);
            _ = self.line_arena.reset(.retain_capacity);
        }
    };
    var adapter = Adapter{
        .line_arena = line_arena,
        .inner = ctx,
    };
    try scanFileLines(allocator, io, file, len, read_buf, &adapter, Adapter.handleLine);
}

fn readNextChunk(
    allocator: Allocator,
    io: Io,
    file: File,
    file_pos: u64,
    len: u64,
    read_buf: *std.ArrayList(u8),
) !usize {
    const avail_cap = if (read_buf.capacity > read_buf.items.len) read_buf.capacity - read_buf.items.len else 0;
    const desired = if (avail_cap >= 4096) avail_cap else read_chunk_size;
    const to_read: usize = @intCast(@min(len - file_pos, desired));
    try read_buf.ensureUnusedCapacity(allocator, to_read);
    const dest = read_buf.unusedCapacitySlice()[0..to_read];
    const got = try file.readPositionalAll(io, dest, file_pos);
    read_buf.items.len += got;
    return got;
}

fn deliverBufferedLines(
    bytes: []const u8,
    record_offset: *u64,
    ctx: anytype,
    comptime onLine: fn (@TypeOf(ctx), u64, []const u8) anyerror!void,
) !usize {
    var consumed: usize = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, consumed, '\n')) |nl_idx| {
        const raw_line = bytes[consumed..nl_idx];
        const line_len = (nl_idx - consumed) + 1;
        if (line_len > max_line_bytes) return error.CorruptLog;
        try onLine(ctx, record_offset.*, raw_line);
        record_offset.* += line_len;
        consumed = nl_idx + 1;
    }
    return consumed;
}

fn compactBuffer(read_buf: *std.ArrayList(u8), consumed: usize) void {
    if (consumed == 0) return;
    const remaining = read_buf.items.len - consumed;
    if (remaining > 0) {
        std.mem.copyForwards(u8, read_buf.items[0..remaining], read_buf.items[consumed..]);
    }
    read_buf.shrinkRetainingCapacity(remaining);
}
