const std = @import("std");

pub const default_editor = "vi";
pub const default_temp_dir = "/tmp";
pub const max_editor_bytes: usize = 256 * 1024;

pub const Error = error{
    TempFileFailed,
    SpawnFailed,
    WaitFailed,
    EditorExitedNonZero,
    ReadFailed,
    OutOfMemory,
};

pub fn resolveEditorCommand(environ_map: ?*const std.process.Environ.Map) []const u8 {
    if (environ_map) |env| {
        if (env.get("VISUAL")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        }
        if (env.get("EDITOR")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        }
    }
    return default_editor;
}

pub fn resolveTempDir(environ_map: ?*const std.process.Environ.Map) []const u8 {
    if (environ_map) |env| {
        if (env.get("TMPDIR")) |raw| {
            const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), "/");
            if (trimmed.len > 0 and trimmed[0] == '/') return trimmed;
        }
    }
    return default_temp_dir;
}

pub fn normalizeEditedText(allocator: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);

    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const b = raw[i];
        if (b == '\r') {
            if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
            try out.append(allocator, '\n');
        } else {
            try out.append(allocator, b);
        }
    }

    if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') {
        out.shrinkRetainingCapacity(out.items.len - 1);
    }

    return out.toOwnedSlice(allocator);
}

pub fn editText(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: ?*const std.process.Environ.Map,
    initial_text: []const u8,
) Error![]u8 {
    return editTextWithCommand(
        allocator,
        io,
        resolveEditorCommand(environ_map),
        resolveTempDir(environ_map),
        initial_text,
    );
}

pub fn editTextWithCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    editor_cmd: []const u8,
    tmp_dir: []const u8,
    initial_text: []const u8,
) Error![]u8 {
    const clean_dir = std.mem.trimEnd(u8, tmp_dir, "/");
    const base_dir = if (clean_dir.len > 0) clean_dir else default_temp_dir;

    var path: ?[]u8 = null;
    var created_file: ?std.Io.File = null;
    for (0..8) |_| {
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const candidate = try std.fmt.allocPrint(allocator, "{s}/simplex-prompt-{s}.md", .{ base_dir, hex });
        if (std.Io.Dir.createFileAbsolute(io, candidate, .{
            .exclusive = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        })) |file| {
            path = candidate;
            created_file = file;
            break;
        } else |err| {
            allocator.free(candidate);
            if (err != error.PathAlreadyExists) return error.TempFileFailed;
        }
    }

    const temp_path = path orelse return error.TempFileFailed;
    defer allocator.free(temp_path);
    defer std.Io.Dir.deleteFileAbsolute(io, temp_path) catch {};

    {
        const file = created_file.?;
        defer file.close(io);
        if (initial_text.len > 0) {
            var write_buf: [4096]u8 = undefined;
            var writer = file.writer(io, &write_buf);
            writer.interface.writeAll(initial_text) catch return error.TempFileFailed;
            writer.interface.flush() catch return error.TempFileFailed;
        }
    }

    const sh_cmd = try std.fmt.allocPrint(allocator, "{s} \"$1\"", .{editor_cmd});
    defer allocator.free(sh_cmd);

    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", sh_cmd, "simplex-editor", temp_path },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return error.SpawnFailed;

    const term = child.wait(io) catch return error.WaitFailed;
    switch (term) {
        .exited => |code| if (code != 0) return error.EditorExitedNonZero,
        else => return error.EditorExitedNonZero,
    }

    const edited_file = std.Io.Dir.openFileAbsolute(io, temp_path, .{}) catch return error.ReadFailed;
    defer edited_file.close(io);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);

    var read_buf: [4096]u8 = undefined;
    var reader = edited_file.reader(io, &read_buf);
    while (raw.items.len < max_editor_bytes) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return error.ReadFailed,
        };
        const take = @min(chunk.len, max_editor_bytes - raw.items.len);
        try raw.appendSlice(allocator, chunk[0..take]);
        reader.interface.toss(take);
    }

    return normalizeEditedText(allocator, raw.items);
}

test "resolveEditorCommand prefers VISUAL over EDITOR and falls back to vi" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();

    try std.testing.expectEqualStrings("vi", resolveEditorCommand(null));
    try std.testing.expectEqualStrings("vi", resolveEditorCommand(&env));

    try env.put("EDITOR", "nano");
    try std.testing.expectEqualStrings("nano", resolveEditorCommand(&env));

    try env.put("VISUAL", "code --wait");
    try std.testing.expectEqualStrings("code --wait", resolveEditorCommand(&env));

    try env.put("VISUAL", "   ");
    try std.testing.expectEqualStrings("nano", resolveEditorCommand(&env));
}

test "normalizeEditedText converts CRLF and strips only a single trailing newline" {
    const allocator = std.testing.allocator;

    const single = try normalizeEditedText(allocator, "hello world\r\n");
    defer allocator.free(single);
    try std.testing.expectEqualStrings("hello world", single);

    const multi = try normalizeEditedText(allocator, "line one\r\nline two\n\n");
    defer allocator.free(multi);
    try std.testing.expectEqualStrings("line one\nline two\n", multi);

    const empty_nl = try normalizeEditedText(allocator, "\n");
    defer allocator.free(empty_nl);
    try std.testing.expectEqualStrings("", empty_nl);
}

test "editTextWithCommand round-trips initial draft through external editor and deletes temp file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const tmp_path = dir_buf[0..dir_len];

    const script = "sh -c 'orig=$(cat \"$1\"); printf \"%s\\nadded line\\r\\n\" \"$orig\" > \"$1\"' _";
    const edited = try editTextWithCommand(allocator, io, script, tmp_path, "draft line");
    defer allocator.free(edited);
    try std.testing.expectEqualStrings("draft line\nadded line", edited);

    var iter = tmp.dir.iterate();
    try std.testing.expect((try iter.next(io)) == null);
}

test "editTextWithCommand returns EditorExitedNonZero and cleans up temp file when editor fails" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const tmp_path = dir_buf[0..dir_len];

    const res = editTextWithCommand(allocator, io, "sh -c 'printf \"discarded\" > \"$1\"; exit 1' _", tmp_path, "keep me");
    try std.testing.expectError(error.EditorExitedNonZero, res);

    var iter = tmp.dir.iterate();
    try std.testing.expect((try iter.next(io)) == null);
}
