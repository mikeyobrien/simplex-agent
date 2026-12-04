const std = @import("std");

const max_source_bytes = 10 * 1024 * 1024;
const skipped_directories = [_][]const u8{ ".git", ".zig-cache", "zig-out" };

const Mode = enum {
    strip,
    check,
};

const StripResult = struct {
    output: []u8,
    had_comments: bool,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var mode: Mode = .strip;
    var targets: std.ArrayList([]const u8) = .empty;
    defer targets.deinit(gpa);

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--check")) {
            mode = .check;
        } else {
            try targets.append(gpa, arg);
        }
    }

    if (targets.items.len == 0) {
        try targets.append(gpa, ".");
    }

    const cwd = std.Io.Dir.cwd();
    var files_with_comments: usize = 0;

    for (targets.items) |target| {
        files_with_comments += try processTarget(gpa, io, cwd, target, mode);
    }

    if (mode == .check and files_with_comments > 0) {
        std.process.exit(1);
    }
}

fn processTarget(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    path: []const u8,
    mode: Mode,
) !usize {
    var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => {
            if (!isZigFile(path)) return 0;
            return if (try processFile(gpa, io, cwd, path, mode)) 1 else 0;
        },
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var flagged: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory and isSkippedDirectory(entry.basename)) {
            walker.leave(io);
            continue;
        }
        if (entry.kind != .file or !isZigFile(entry.path)) continue;

        const full_path = if (std.mem.eql(u8, path, "."))
            try gpa.dupe(u8, entry.path)
        else
            try std.fs.path.join(gpa, &.{ path, entry.path });
        defer gpa.free(full_path);

        if (try processFile(gpa, io, cwd, full_path, mode)) {
            flagged += 1;
        }
    }

    return flagged;
}

fn processFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    path: []const u8,
    mode: Mode,
) !bool {
    const source = try cwd.readFileAllocOptions(
        io,
        path,
        gpa,
        .limited(max_source_bytes),
        .of(u8),
        0,
    );
    defer gpa.free(source);

    const result = try stripComments(gpa, source);
    defer gpa.free(result.output);

    if (!result.had_comments) return false;

    switch (mode) {
        .strip => {
            try cwd.writeFile(io, .{
                .sub_path = path,
                .data = result.output,
            });
        },
        .check => {
            var line_buf: [512]u8 = undefined;
            const message = std.fmt.bufPrint(&line_buf, "comment found in {s}\n", .{path}) catch "comment found\n";
            try writeStderr(io, message);
        },
    }

    return true;
}

fn writeStderr(io: std.Io, bytes: []const u8) !void {
    const stderr = std.Io.File.stderr();
    var written: usize = 0;
    while (written < bytes.len) {
        written += try stderr.writeStreaming(io, &.{}, &.{bytes[written..]}, 1);
    }
}

fn isZigFile(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zig");
}

fn isSkippedDirectory(name: []const u8) bool {
    for (skipped_directories) |skipped| {
        if (std.mem.eql(u8, name, skipped)) return true;
    }
    return false;
}

pub fn stripComments(gpa: std.mem.Allocator, source: [:0]const u8) !StripResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var tokenizer = std.zig.Tokenizer.init(source);
    var code_cursor: usize = 0;
    var at_line_start = true;
    var had_comments = false;

    while (true) {
        const token = tokenizer.next();
        if (token.tag == .doc_comment or token.tag == .container_doc_comment) {
            continue;
        }

        const non_code_span = source[code_cursor..token.loc.start];
        if (try appendSpanWithoutComments(gpa, &out, non_code_span, &at_line_start)) {
            had_comments = true;
        }

        if (token.tag == .eof) break;

        const token_bytes = source[token.loc.start..token.loc.end];
        try out.appendSlice(gpa, token_bytes);
        at_line_start = false;
        code_cursor = token.loc.end;
    }

    return .{
        .output = try out.toOwnedSlice(gpa),
        .had_comments = had_comments,
    };
}

fn appendSpanWithoutComments(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    span: []const u8,
    at_line_start: *bool,
) !bool {
    var index: usize = 0;
    var found_comment = false;

    while (index < span.len) {
        const line_start = index;
        var comment_start: ?usize = null;

        while (index < span.len and span[index] != '\n') {
            if (comment_start == null and index + 1 < span.len and span[index] == '/' and span[index + 1] == '/') {
                comment_start = index;
            }
            index += 1;
        }

        const has_newline = index < span.len and span[index] == '\n';
        const line_end = index;
        if (has_newline) index += 1;

        if (comment_start) |c_start| {
            found_comment = true;
            if (!at_line_start.*) {
                const before_comment = trimTrailingHorizontalSpace(span[line_start..c_start]);
                try out.appendSlice(gpa, before_comment);
                if (has_newline) {
                    if (line_end > line_start and span[line_end - 1] == '\r') {
                        try out.appendSlice(gpa, "\r\n");
                    } else {
                        try out.append(gpa, '\n');
                    }
                    at_line_start.* = true;
                }
            }
        } else {
            try out.appendSlice(gpa, span[line_start..index]);
            if (has_newline) {
                at_line_start.* = true;
            }
        }
    }

    return found_comment;
}

fn trimTrailingHorizontalSpace(slice: []const u8) []const u8 {
    var end = slice.len;
    while (end > 0 and (slice[end - 1] == ' ' or slice[end - 1] == '\t')) {
        end -= 1;
    }
    return slice[0..end];
}

test "strips line, doc, container doc, and inline comments" {
    const input: [:0]const u8 =
        \\//! container doc
        \\const std = @import("std");
        \\
        \\/// doc comment
        \\pub fn add(a: i32, b: i32) i32 {
        \\    // whole line comment
        \\    return a + b; // trailing comment
        \\}
        \\
    ;
    const expected =
        \\const std = @import("std");
        \\
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
    ;

    const result = try stripComments(std.testing.allocator, input);
    defer std.testing.allocator.free(result.output);

    try std.testing.expect(result.had_comments);
    try std.testing.expectEqualStrings(expected, result.output);
}

test "preserves comment syntax inside string and multiline string literals" {
    const input: [:0]const u8 =
        \\const url = "https://example.com//path";
        \\const slash = '/';
        \\const text =
        \\    \\// not a comment
        \\    \\/// also not a comment
        \\;
        \\
    ;

    const result = try stripComments(std.testing.allocator, input);
    defer std.testing.allocator.free(result.output);

    try std.testing.expect(!result.had_comments);
    try std.testing.expectEqualStrings(input, result.output);
}
