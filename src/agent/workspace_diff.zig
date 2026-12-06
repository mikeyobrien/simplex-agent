const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Dir = Io.Dir;
const File = Io.File;
const Deadline = Io.Clock.Timestamp;
const Oid = [40]u8;

pub const Limits = struct {
    capture_ms: i64 = 5_000,
    diff_ms: i64 = 2_000,
    listing_bytes: usize = 32 * 1024 * 1024,
    file_bytes: usize = 1024 * 1024,
    fingerprint_bytes: usize = 16 * 1024 * 1024,
    store_bytes: usize = 128 * 1024 * 1024,
    preview_bytes: usize = 32 * 1024,
    preview_lines: usize = 400,
};

pub const Coverage = struct {
    oversized: usize = 0,
    skipped: usize = 0,
    raced: usize = 0,

    pub fn complete(self: Coverage) bool {
        return self.oversized == 0 and self.skipped == 0 and self.raced == 0;
    }
};

pub const Snapshot = struct {
    tree: Oid,
    coverage: Coverage,
};

pub const Summary = struct {
    files: usize = 0,
    added: usize = 0,
    removed: usize = 0,
    binary: usize = 0,
};

pub const Preview = struct {
    patch: []const u8,
    truncated: bool,
};

pub const Session = struct {
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    parent: Dir,
    store: Dir,
    name: [32]u8,
    env: std.process.Environ.Map,
    limits: Limits,
    blobs: std.AutoHashMap(Oid, void),
    payload_bytes: usize = 0,
    before_attempted: bool = false,
    after_attempted: bool = false,
    before: ?Snapshot = null,
    after: ?Snapshot = null,
    cached: ?Preview = null,

    pub fn init(allocator: Allocator, io: Io, workspace: Dir, private_parent: Dir, limits: Limits) !Session {
        if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return error.UnsupportedPlatform;
        var random: [16]u8 = undefined;
        io.random(&random);
        const name = std.fmt.bytesToHex(random, .lower);
        try private_parent.createDir(io, &name, .fromMode(0o700));
        errdefer deleteStore(io, private_parent, &name);
        const store = try private_parent.openDir(io, &name, .{ .follow_symlinks = false });
        errdefer store.close(io);

        var env = std.process.Environ.Map.init(allocator);
        errdefer env.deinit();
        try env.put("GIT_CONFIG_NOSYSTEM", "1");
        try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try env.put("GIT_OPTIONAL_LOCKS", "0");
        try env.put("LC_ALL", "C");

        var self = Session{
            .allocator = allocator,
            .io = io,
            .workspace = workspace,
            .parent = private_parent,
            .store = store,
            .name = name,
            .env = env,
            .limits = limits,
            .blobs = .init(allocator),
        };
        const end = self.deadline(limits.capture_ms);
        try self.discard(store, &.{ "git", "init", "--bare", "--quiet", "--template=", "--object-format=sha1" }, null, end);
        return self;
    }

    pub fn deinit(self: *Session) void {
        if (self.cached) |value| self.allocator.free(value.patch);
        self.blobs.deinit();
        self.env.deinit();
        self.store.close(self.io);
        deleteStore(self.io, self.parent, &self.name);
        self.* = undefined;
    }

    pub fn captureBefore(self: *Session) !void {
        if (self.before_attempted) return error.AlreadyCaptured;
        self.before_attempted = true;
        self.before = try self.capture();
    }

    pub fn captureAfter(self: *Session) !void {
        if (self.before == null) return error.CaptureUnavailable;
        if (self.after_attempted) return error.AlreadyCaptured;
        self.after_attempted = true;
        self.after = try self.capture();
    }

    pub fn summary(self: *Session) !Summary {
        const before = self.before orelse return error.CaptureUnavailable;
        const after = self.after orelse return error.CaptureUnavailable;
        if (std.mem.eql(u8, &before.tree, &after.tree)) return .{};
        const bytes = try self.run(self.store, &.{ "git", "diff-tree", "-r", "--numstat", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", &before.tree, &after.tree }, null, self.deadline(self.limits.diff_ms), self.limits.listing_bytes, false);
        defer self.allocator.free(bytes.data);
        var result: Summary = .{};
        var records = std.mem.tokenizeScalar(u8, bytes.data, 0);
        while (records.next()) |record| {
            var fields = std.mem.splitScalar(u8, record, '\t');
            const added = fields.next() orelse return error.InvalidGitOutput;
            const removed = fields.next() orelse return error.InvalidGitOutput;
            _ = fields.next() orelse return error.InvalidGitOutput;
            result.files += 1;
            if (std.mem.eql(u8, added, "-") and std.mem.eql(u8, removed, "-")) {
                result.binary += 1;
            } else {
                result.added += try std.fmt.parseInt(usize, added, 10);
                result.removed += try std.fmt.parseInt(usize, removed, 10);
            }
        }
        return result;
    }

    pub fn preview(self: *Session) !Preview {
        if (self.cached) |value| return value;
        const before = self.before orelse return error.CaptureUnavailable;
        const after = self.after orelse return error.CaptureUnavailable;
        const bytes = if (std.mem.eql(u8, &before.tree, &after.tree)) Output{
            .data = try self.allocator.alloc(u8, 0),
        } else try self.run(self.store, &.{ "git", "-c", "core.quotePath=true", "diff-tree", "-r", "-p", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color", "--src-prefix=a/", "--dst-prefix=b/", &before.tree, &after.tree }, null, self.deadline(self.limits.diff_ms), self.limits.preview_bytes, true);
        defer self.allocator.free(bytes.data);
        const bounded = previewPrefix(bytes.data, self.limits.preview_lines, bytes.truncated);
        self.cached = .{
            .patch = try self.allocator.dupe(u8, bytes.data[0..bounded]),
            .truncated = bounded != bytes.data.len or bytes.truncated,
        };
        return self.cached.?;
    }

    fn deadline(self: *const Session, ms: i64) Deadline {
        return .{ .clock = .awake, .raw = Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(ms)) };
    }

    fn capture(self: *Session) !Snapshot {
        const end = self.deadline(self.limits.capture_ms);
        const source = try self.run(self.workspace, &.{ "git", "-c", "core.fsmonitor=false", "ls-files", "--cached", "--others", "--exclude-standard", "-t", "--stage", "-z" }, null, end, self.limits.listing_bytes, false);
        defer self.allocator.free(source.data);
        const index_records = try self.store.createFile(self.io, "index-input", .{ .read = true });
        defer index_records.close(self.io);
        defer self.store.deleteFile(self.io, "index-input") catch {};
        const blobs = try self.store.createFile(self.io, "blob-input", .{ .read = true });
        defer blobs.close(self.io);
        defer self.store.deleteFile(self.io, "blob-input") catch {};
        defer self.store.deleteFile(self.io, "index") catch {};
        var index_buffer: [8192]u8 = undefined;
        var blob_buffer: [8192]u8 = undefined;
        var index_writer = index_records.writer(self.io, &index_buffer);
        var blob_writer = blobs.writer(self.io, &blob_buffer);
        var pending: std.AutoHashMap(Oid, void) = .init(self.allocator);
        defer pending.deinit();
        var capture_bytes: usize = 0;
        const content = try self.allocator.alloc(u8, @max(256, self.limits.file_bytes));
        defer self.allocator.free(content);
        var coverage: Coverage = .{};
        var previous: []const u8 = "";
        var records = std.mem.tokenizeScalar(u8, source.data, 0);
        while (records.next()) |raw| {
            if (Io.Clock.awake.now(self.io).nanoseconds >= end.raw.nanoseconds) return error.Timeout;
            const record = try parseRecord(raw);
            const path = record.path;
            if (std.mem.eql(u8, path, previous)) continue;
            previous = path;
            if (record.gitlink or std.mem.endsWith(u8, path, "/") or excluded(path)) continue;
            const entry = readEntry(self.io, self.workspace, path, content, self.limits) catch |err| switch (err) {
                error.Canceled => return err,
                error.FileNotFound => {
                    if (record.untracked) coverage.raced += 1;
                    continue;
                },
                error.CaptureRace => {
                    coverage.raced += 1;
                    continue;
                },
                else => {
                    coverage.skipped += 1;
                    continue;
                },
            };
            if (entry.oversized) coverage.oversized += 1;
            const data = content[0..entry.len];
            const oid = blobOid(data);
            if (!self.blobs.contains(oid) and !pending.contains(oid)) {
                const cost = data.len + 128;
                if (cost > self.limits.store_bytes -| (self.payload_bytes +| capture_bytes)) return error.SnapshotStorageLimit;
                try pending.put(oid, {});
                capture_bytes += cost;
                try blob_writer.interface.print("blob\ndata {d}\n", .{data.len});
                try blob_writer.interface.writeAll(data);
                try blob_writer.interface.writeByte('\n');
            }
            try index_writer.interface.print("{s} {s}\t{s}\x00", .{ entry.mode, &oid, path });
        }
        try index_writer.interface.flush();
        try blob_writer.interface.writeAll("done\n");
        try blob_writer.interface.flush();
        if (pending.count() != 0) {
            self.payload_bytes += capture_bytes;
            try self.discard(self.store, &.{ "git", "fast-import", "--quiet", "--done", "--max-pack-size=0" }, blobs, end);
            var keys = pending.keyIterator();
            while (keys.next()) |oid| try self.blobs.put(oid.*, {});
        }
        try self.discard(self.store, &.{ "git", "update-index", "-z", "--index-info" }, index_records, end);
        const output = try self.run(self.store, &.{ "git", "write-tree" }, null, end, 64, false);
        defer self.allocator.free(output.data);
        if (output.data.len != 41 or output.data[40] != '\n') return error.InvalidGitOutput;
        return .{ .tree = output.data[0..40].*, .coverage = coverage };
    }

    fn discard(self: *Session, cwd: Dir, argv: []const []const u8, input: ?File, end: Deadline) !void {
        const output = try self.run(cwd, argv, input, end, 4096, false);
        self.allocator.free(output.data);
    }

    fn run(self: *Session, cwd: Dir, argv: []const []const u8, input: ?File, end: Deadline, limit: usize, prefix: bool) !Output {
        if (Io.Clock.awake.now(self.io).nanoseconds >= end.raw.nanoseconds) return error.Timeout;
        var child = try std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = .{ .dir = cwd },
            .environ_map = &self.env,
            .stdin = if (input) |file| .{ .file = file } else .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer child.kill(self.io);
        var buffer: File.MultiReader.Buffer(1) = undefined;
        var reader: File.MultiReader = undefined;
        reader.init(self.allocator, self.io, buffer.toStreams(), &.{child.stdout.?});
        defer reader.deinit();
        const stream = reader.reader(0);
        while (reader.fill(4096, .{ .deadline = end })) |_| {
            const bytes = stream.buffered();
            if (bytes.len > limit) {
                if (!prefix) return error.StreamTooLong;
                return .{ .data = try self.allocator.dupe(u8, bytes[0..limit]), .truncated = true };
            }
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }
        try reader.checkAnyError();
        const term = try child.wait(self.io);
        if (term != .exited or term.exited != 0) return error.GitFailed;
        return .{ .data = try reader.toOwnedSlice(0) };
    }
};

fn deleteStore(io: Io, parent: Dir, name: []const u8) void {
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    parent.deleteTree(io, name) catch {};
}

const Output = struct {
    data: []u8,
    truncated: bool = false,
};

fn previewPrefix(data: []const u8, max_lines: usize, truncated: bool) usize {
    var lines: usize = 0;
    var last: usize = 0;
    for (data, 0..) |byte, i| {
        if (lines == max_lines) return last;
        if (byte == '\n') {
            lines += 1;
            last = i + 1;
        }
    }
    return if (truncated) last else data.len;
}

fn parseRecord(raw: []const u8) !struct { path: []const u8, gitlink: bool, untracked: bool = false } {
    if (raw.len < 3 or raw[1] != ' ') return error.InvalidGitOutput;
    if (raw[0] == '?') return .{ .path = raw[2..], .gitlink = false, .untracked = true };
    const tab = std.mem.indexOfScalar(u8, raw, '\t') orelse return error.InvalidGitOutput;
    return .{ .path = raw[tab + 1 ..], .gitlink = std.mem.startsWith(u8, raw[2..], "160000 ") };
}

fn excluded(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        for ([_][]const u8{ "", ".", "..", ".git", ".simplex" }) |blocked| {
            if (std.ascii.eqlIgnoreCase(part, blocked)) return true;
        }
    }
    return false;
}

fn blobOid(data: []const u8) Oid {
    var header: [64]u8 = undefined;
    const bytes = std.fmt.bufPrint(&header, "blob {d}\x00", .{data.len}) catch unreachable;
    var hash = std.crypto.hash.Sha1.init(.{});
    hash.update(bytes);
    hash.update(data);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

const Entry = struct {
    len: usize,
    mode: []const u8,
    oversized: bool = false,
};

fn readEntry(io: Io, root: Dir, path: []const u8, content: []u8, limits: Limits) !Entry {
    var dir = root;
    defer if (dir.handle != root.handle) dir.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var name = parts.next().?;
    while (parts.next()) |next| {
        const child = try dir.openDir(io, name, .{ .follow_symlinks = false });
        if (dir.handle != root.handle) dir.close(io);
        dir = child;
        name = next;
    }
    const first = try dir.statFile(io, name, .{ .follow_symlinks = false });
    const entry: Entry = switch (first.kind) {
        .sym_link => blk: {
            const len = dir.readLink(io, name, content) catch |err| switch (err) {
                error.Canceled, error.NameTooLong => return err,
                else => return error.CaptureRace,
            };
            if (len >= content.len) return error.LinkTooLong;
            break :blk .{ .len = len, .mode = "120000" };
        },
        .file => blk: {
            const file = try openRegular(io, dir, name);
            defer file.close(io);
            if (!sameStat(first, try file.stat(io))) return error.CaptureRace;
            const mode = if (first.permissions.toMode() & 0o100 != 0) "100755" else "100644";
            if (first.size <= limits.file_bytes) {
                const len: usize = @intCast(first.size);
                if (try file.readPositionalAll(io, content[0..len], 0) != len) return error.CaptureRace;
                break :blk .{ .len = len, .mode = mode };
            }
            if (first.size > limits.fingerprint_bytes) return error.FingerprintLimit;
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            var offset: u64 = 0;
            while (offset < first.size) {
                const amount: usize = @intCast(@min(first.size - offset, content.len));
                if (try file.readPositionalAll(io, content[0..amount], offset) != amount) return error.CaptureRace;
                hash.update(content[0..amount]);
                offset += amount;
            }
            const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
            const marker = std.fmt.bufPrint(content, "\x00Simplex oversized file SHA-256: {s}", .{&digest}) catch unreachable;
            break :blk .{ .len = marker.len, .mode = mode, .oversized = true };
        },
        else => return error.UnsupportedEntry,
    };
    const last = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return error.CaptureRace,
    };
    if (!sameStat(first, last)) return error.CaptureRace;
    return entry;
}

fn openRegular(io: Io, dir: Dir, name: []const u8) !File {
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return error.UnsupportedPlatform;
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (name.len >= name_buf.len) return error.NameTooLong;
    @memcpy(name_buf[0..name.len], name);
    name_buf[name.len] = 0;
    while (true) {
        const fd = std.c.openat(dir.handle, name_buf[0..name.len :0], .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true });
        switch (std.c.errno(fd)) {
            .SUCCESS => return .{ .handle = fd, .flags = .{ .nonblocking = true } },
            .INTR => try io.checkCancel(),
            .NOENT, .LOOP, .NOTDIR => return error.CaptureRace,
            else => return error.FileUnavailable,
        }
    }
}

fn sameStat(first: File.Stat, last: File.Stat) bool {
    return first.inode == last.inode and first.kind == last.kind and first.size == last.size and
        first.permissions == last.permissions and first.mtime.nanoseconds == last.mtime.nanoseconds and
        first.ctime.nanoseconds == last.ctime.nanoseconds;
}

fn fixtureGit(dir: Dir, args: []const []const u8) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    const result = std.process.run(allocator, io, .{ .argv = args, .cwd = .{ .dir = dir }, .environ_map = &env }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.GitFixtureFailed;
}

fn fixture(dir: Dir) !Dir {
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    try dir.createDir(io, "workspace", .default_dir);
    const workspace = try dir.openDir(io, "workspace", .{});
    errdefer workspace.close(io);
    try fixtureGit(workspace, &.{ "git", "init", "--quiet", "--template=" });
    return workspace;
}

test "dirty baseline yields only the frozen call delta and leaves the real index untouched" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try fixture(tmp.dir);
    defer workspace.close(io);
    try workspace.writeFile(io, .{ .sub_path = "file", .data = "original staged line\noriginal unstaged line\nbefore call\n" });
    try fixtureGit(workspace, &.{ "git", "add", "file" });
    try fixtureGit(workspace, &.{ "git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "-qm", "baseline" });
    try workspace.writeFile(io, .{ .sub_path = "file", .data = "user staged edit\noriginal unstaged line\nbefore call\n" });
    try fixtureGit(workspace, &.{ "git", "add", "file" });
    try workspace.writeFile(io, .{ .sub_path = "file", .data = "user staged edit\nuser unstaged edit\nbefore call\n" });
    const index_before = try workspace.readFileAlloc(io, ".git/index", allocator, .limited(4096));
    defer allocator.free(index_before);

    var session = try Session.init(allocator, io, workspace, tmp.dir, .{});
    defer session.deinit();
    try session.captureBefore();
    try workspace.writeFile(io, .{ .sub_path = "file", .data = "user staged edit\nuser unstaged edit\ninside call\n" });
    try session.captureAfter();
    try workspace.writeFile(io, .{ .sub_path = "file", .data = "after capture\n" });

    try std.testing.expectEqual(Summary{ .files = 1, .added = 1, .removed = 1 }, try session.summary());
    const preview = try session.preview();
    try std.testing.expect(!preview.truncated);
    const hunk = "@@ -1,3 +1,3 @@\n user staged edit\n user unstaged edit\n-before call\n+inside call\n";
    try std.testing.expect(std.mem.endsWith(u8, preview.patch, hunk));
    try std.testing.expectEqual(preview.patch.ptr, (try session.preview()).patch.ptr);
    allocator.free(preview.patch);
    session.cached = null;
    session.limits.preview_bytes = 40;
    const bounded = try session.preview();
    try std.testing.expect(bounded.truncated);
    try std.testing.expect(bounded.patch.len <= 40);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bounded.patch, "\n"));
    const index_after = try workspace.readFileAlloc(io, ".git/index", allocator, .limited(4096));
    defer allocator.free(index_after);
    try std.testing.expectEqualSlices(u8, index_before, index_after);
}

test "coverage distinguishes oversized entries and excludes ignored state and symlink targets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try fixture(tmp.dir);
    defer workspace.close(io);
    try workspace.createDir(io, ".simplex", .default_dir);
    try workspace.writeFile(io, .{ .sub_path = ".gitignore", .data = "ignored\n" });
    try workspace.writeFile(io, .{ .sub_path = "delete", .data = "old text\n" });
    try fixtureGit(workspace, &.{ "git", "add", "delete" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside", .data = "outside contents\n" });
    try workspace.symLink(io, "../outside", "link", .{});
    const original: [64]u8 = @splat('A');
    try workspace.writeFile(io, .{ .sub_path = "oversized", .data = &original });
    var session = try Session.init(a, io, workspace, tmp.dir, .{ .file_bytes = 32, .fingerprint_bytes = 128 });
    defer session.deinit();
    try session.captureBefore();
    try workspace.deleteFile(io, "delete");
    try workspace.writeFile(io, .{ .sub_path = "add", .data = "new text\n" });
    try workspace.writeFile(io, .{ .sub_path = "ignored", .data = "not in the diff\n" });
    try workspace.writeFile(io, .{ .sub_path = ".simplex/state", .data = "not in the diff\n" });
    try workspace.writeFile(io, .{ .sub_path = "odd\tname", .data = "\x00\xff" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside", .data = "not in the diff\n" });
    const rewritten: [64]u8 = @splat('B');
    try workspace.writeFile(io, .{ .sub_path = "oversized", .data = &rewritten });
    try session.captureAfter();
    const after = session.after.?;
    try std.testing.expect(!after.coverage.complete());
    try std.testing.expectEqual(@as(usize, 1), after.coverage.oversized);
    try std.testing.expectEqual(Summary{ .files = 4, .added = 1, .removed = 1, .binary = 2 }, try session.summary());
    const patch = (try session.preview()).patch;
    try std.testing.expect(std.mem.indexOf(u8, patch, "odd\\tname") != null);
    try std.testing.expect(std.mem.indexOf(u8, patch, "outside") == null);
    try std.testing.expect(std.mem.indexOf(u8, patch, "not in the diff") == null);
}

test "an unavailable end capture does not touch partial edits or masquerade as no change" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try fixture(tmp.dir);
    defer workspace.close(io);
    var empty = try Session.init(a, io, workspace, tmp.dir, .{});
    defer empty.deinit();
    try empty.captureBefore();
    try empty.captureAfter();
    try std.testing.expect(empty.after.?.coverage.complete());
    try std.testing.expectEqual(Summary{}, try empty.summary());
    try std.testing.expectEqualStrings("", (try empty.preview()).patch);

    var unavailable = try Session.init(a, io, workspace, tmp.dir, .{ .store_bytes = 0 });
    defer unavailable.deinit();
    try unavailable.captureBefore();
    try workspace.writeFile(io, .{ .sub_path = "partial", .data = "script left this behind" });
    try std.testing.expectError(error.SnapshotStorageLimit, unavailable.captureAfter());
    try std.testing.expectError(error.CaptureUnavailable, unavailable.preview());
    try std.testing.expectError(error.AlreadyCaptured, unavailable.captureAfter());
    const actual = try workspace.readFileAlloc(io, "partial", a, .limited(256));
    defer a.free(actual);
    try std.testing.expectEqualStrings("script left this behind", actual);
}
