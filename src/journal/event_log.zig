const image = @import("../image.zig");
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Crc32 = std.hash.Crc32;
const Sha256 = std.crypto.hash.sha2.Sha256;
const DelegationQueued = @import("../assistant/queued.zig").Queued;

pub const Offset = u64;
pub const WriteError = error{EventLogWriteFailed};

pub const schema_version: u16 = 3;
pub const simplex_dir_name = ".simplex";
pub const sessions_dir_name = "sessions";
pub const blobs_dir_name = "blobs";
pub const blob_path_prefix = ".simplex/blobs/";
pub const session_file_ext = ".jsonl";

pub const ToolCall = struct { id: []const u8, name: []const u8, arguments: []const u8 };

pub const Usage = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,
    cached_tokens: ?u64 = null,
};

pub const Lineage = struct {
    delegation_id: []const u8,
    parent_id: ?[]const u8 = null,
    lineage_root_id: []const u8,
    state_file: ?[]const u8 = null,
    origin_session_id: ?[]const u8 = null,
    origin_event_offset: ?Offset = null,

    fn own(self: Lineage, allocator: Allocator) error{OutOfMemory}!Lineage {
        var out: Lineage = .{
            .delegation_id = try allocator.dupe(u8, self.delegation_id),
            .lineage_root_id = "",
            .origin_event_offset = self.origin_event_offset,
        };
        errdefer out.free(allocator);
        out.lineage_root_id = try allocator.dupe(u8, self.lineage_root_id);
        if (self.parent_id) |value| out.parent_id = try allocator.dupe(u8, value);
        if (self.state_file) |value| out.state_file = try allocator.dupe(u8, value);
        if (self.origin_session_id) |value| out.origin_session_id = try allocator.dupe(u8, value);
        return out;
    }

    fn free(self: Lineage, allocator: Allocator) void {
        allocator.free(self.delegation_id);
        allocator.free(self.lineage_root_id);
        if (self.parent_id) |value| allocator.free(value);
        if (self.state_file) |value| allocator.free(value);
        if (self.origin_session_id) |value| allocator.free(value);
    }
};

pub const SessionStart = struct {
    lineage: ?Lineage = null,
    session_id: []const u8 = "",
    forked_from: ?[]const u8 = null,
    cwd: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    effort: ?[]const u8 = null,
    layout: ?[]const u8 = null,
    tz_offset_min: ?i16 = null,
    git_branch: ?[]const u8 = null,
    git_head: ?[]const u8 = null,
};

pub const TurnOutcome = enum {
    completed,
    cancelled,
    failed,
};

pub const UserRequestSource = enum {
    prompt,
    review,
    mid_turn,
    scheduled_wake,
};

pub const ImageRef = struct {
    mime_type: []const u8,
    size: usize,
    blob: []const u8,
};

pub const UserRequest = struct {
    lineage: ?Lineage = null,
    text: []const u8,
    source: UserRequestSource = .prompt,
    images: []const ImageRef = &.{},
};

pub const RecallMode = enum {
    hybrid,
    lexical,
    dense,
};

pub const ParkAction = enum {
    add,
    clear,
    list,
};

pub const McpFailureKind = enum {
    unknown_server,
    denied,
    unsupported,
    timeout,
    rpc_error,
    tool_error,
    invalid_response,
    session_expired,
    transport_error,
};

pub const McpResult = struct {
    call: Offset,
    ok: bool,
    is_error: bool = false,
    failure_kind: ?McpFailureKind = null,
    text: []const u8,
    text_bytes: ?u64 = null,
    text_blob: ?[]const u8 = null,
    text_truncated: bool = false,
    elapsed_ms: u64 = 0,

    pub fn succeeded(self: McpResult) bool {
        return self.ok and !self.is_error;
    }
};

pub const Event = union(enum) {
    session_start: SessionStart,
    user_request: UserRequest,
    model_reply: struct {
        model: []const u8,
        provider: ?[]const u8 = null,
        kind: enum { answer, codemode, tool_calls },
        text: []const u8,
        tool_calls: []const ToolCall = &.{},
        request: ?Offset = null,
        reasoning: ?[]const u8 = null,
        reasoning_effort: ?[]const u8 = null,
        usage: ?Usage = null,
        elapsed_ms: u64 = 0,
        ttft_ms: ?u64 = null,
        final: bool = false,
    },
    execution: struct { reply: Offset },
    execution_result: struct {
        execution: Offset,
        value: []const u8,
        failed: bool,
        invoked_recall: bool = false,
        elapsed_ms: u64 = 0,
        bash_calls: usize = 0,
    },
    bash_call: struct {
        execution: Offset,
        command: []const u8,
        call_id: []const u8 = "",
        reasoning: ?[]const u8 = null,
        cwd: []const u8 = "",
    },
    bash_result: struct {
        call: Offset,
        exit_code: i32,
        stdout: []const u8,
        stderr: []const u8,
        stdout_bytes: ?u64 = null,
        stderr_bytes: ?u64 = null,
        stdout_blob: ?[]const u8 = null,
        stderr_blob: ?[]const u8 = null,
        stdout_truncated: bool = false,
        stderr_truncated: bool = false,
        elapsed_ms: u64 = 0,
    },
    recall_call: struct {
        execution: Offset,
        lineage_root_id: ?[]const u8 = null,
        query: []const u8,
        limit: usize = 5,
    },
    recall_result: struct {
        call: Offset,
        mode: RecallMode = .lexical,
        hit_offsets: []const Offset = &.{},
        elapsed_ms: u64 = 0,
    },
    mcp_call: struct {
        execution: Offset,
        server: []const u8,
        tool: []const u8,
        arguments_json: []const u8 = "{}",
        call_id: []const u8 = "",
    },
    mcp_result: McpResult,
    delegation_queued: struct {
        execution: Offset,
        queued: DelegationQueued,
        lineage: ?Lineage = null,
    },
    wake_fired: struct {
        lineage: Lineage,
        request: ?Offset = null,
    },
    park_event: struct {
        execution: Offset,
        action: ParkAction,
        item_id: ?usize = null,
        message: ?[]const u8 = null,
        remaining_count: usize = 0,
    },
    turn_end: struct {
        request: Offset,
        outcome: TurnOutcome,
        elapsed_ms: u64 = 0,
        model_calls: usize = 0,
    },
};

pub const Record = struct {
    schema_version: u16 = schema_version,
    seq: u64 = 0,
    session: Offset,
    session_id: []const u8 = "",
    turn_id: ?Offset = null,
    timestamp_ms: i64 = 0,
    event: Event,
};

pub const Entry = struct {
    offset: Offset,
    seq: u64,
    session: Offset,
    turn_id: ?Offset = null,
    kind: std.meta.Tag(Event),
    line_len: u32,
    payload_crc32: u32,
    timestamp_ms: i64,
    parent: ?Offset = null,
    result: ?Offset = null,
};

pub const UnknownBashCall = struct {
    session_id: []u8,
    offset: Offset,
    command: []u8,

    pub fn deinit(self: UnknownBashCall, allocator: Allocator) void {
        allocator.free(self.session_id);
        allocator.free(self.command);
    }
};

pub const UnknownMcpCall = struct {
    session_id: []u8,
    offset: Offset,
    server: []u8,
    tool: []u8,

    pub fn deinit(self: UnknownMcpCall, allocator: Allocator) void {
        allocator.free(self.session_id);
        allocator.free(self.server);
        allocator.free(self.tool);
    }
};

const crc_prefix = "{\"crc32\":\"";
const crc_hex_len = 8;
const crc_header_len = crc_prefix.len + crc_hex_len + 2;
const max_payload = 64 * 1024 * 1024;
const max_blob_read_default = 64 * 1024 * 1024;

var uuidv7_state_mutex: std.atomic.Mutex = .unlocked;
var uuidv7_last_ms: u64 = 0;
var uuidv7_last_seq: u16 = 0;

pub fn generateSessionId(io: Io, out: *[36]u8) []const u8 {
    var rand_bytes: [10]u8 = undefined;
    io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);

    const raw_ms = std.Io.Clock.real.now(io).toMilliseconds();
    const now_ms: u64 = if (raw_ms > 0) @intCast(raw_ms) else 0;

    while (!uuidv7_state_mutex.tryLock()) {
        std.atomic.spinLoopHint();
    }
    var ms = now_ms;
    var seq: u16 = undefined;
    if (ms > uuidv7_last_ms) {
        uuidv7_last_ms = ms;
        seq = (@as(u16, rand_bytes[0] & 0x0F) << 8) | rand_bytes[1];
        uuidv7_last_seq = seq;
    } else {
        ms = uuidv7_last_ms;
        uuidv7_last_seq = (uuidv7_last_seq + 1) & 0x0FFF;
        if (uuidv7_last_seq == 0) {
            uuidv7_last_ms += 1;
            ms = uuidv7_last_ms;
        }
        seq = uuidv7_last_seq;
    }
    uuidv7_state_mutex.unlock();

    var bytes: [16]u8 = undefined;
    bytes[0] = @intCast((ms >> 40) & 0xFF);
    bytes[1] = @intCast((ms >> 32) & 0xFF);
    bytes[2] = @intCast((ms >> 24) & 0xFF);
    bytes[3] = @intCast((ms >> 16) & 0xFF);
    bytes[4] = @intCast((ms >> 8) & 0xFF);
    bytes[5] = @intCast(ms & 0xFF);
    bytes[6] = 0x70 | @as(u8, @intCast((seq >> 8) & 0x0F));
    bytes[7] = @intCast(seq & 0xFF);
    bytes[8] = (rand_bytes[2] & 0x3F) | 0x80;
    @memcpy(bytes[9..16], rand_bytes[3..10]);

    const hex = "0123456789abcdef";
    const dash_positions = [_]usize{ 8, 13, 18, 23 };
    var out_idx: usize = 0;
    for (bytes) |byte| {
        for (dash_positions) |pos| {
            if (out_idx == pos) {
                out[out_idx] = '-';
                out_idx += 1;
            }
        }
        out[out_idx] = hex[byte >> 4];
        out[out_idx + 1] = hex[byte & 0x0F];
        out_idx += 2;
    }
    return out[0..36];
}

pub fn sanitizeUtf8Alloc(allocator: Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return allocator.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            i += 1;
            continue;
        };
        if (i + seq_len <= raw.len and std.unicode.utf8ValidateSlice(raw[i .. i + seq_len])) {
            try out.appendSlice(allocator, raw[i .. i + seq_len]);
            i += seq_len;
        } else {
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn isValidSessionId(session_id: []const u8) bool {
    if (session_id.len == 0 or session_id.len > 128) return false;
    for (session_id) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '-' or ch == '_';
        if (!ok) return false;
    }
    return true;
}

pub fn isValidBlobPath(blob_path: []const u8) bool {
    if (!std.mem.startsWith(u8, blob_path, blob_path_prefix)) return false;
    const hash = blob_path[blob_path_prefix.len..];
    if (hash.len != 64) return false;
    for (hash) |ch| {
        const is_hex = (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f');
        if (!is_hex) return false;
    }
    return true;
}

pub fn ensureBlobDir(io: Io, workspace: Dir) !Dir {
    const root = try workspace.openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    try ensureSubDir(io, root, simplex_dir_name);
    const simplex = try root.openDir(io, simplex_dir_name, .{ .iterate = true, .follow_symlinks = false });
    defer simplex.close(io);
    try ensureSubDir(io, simplex, blobs_dir_name);
    const blobs = try simplex.openDir(io, blobs_dir_name, .{ .iterate = true, .follow_symlinks = false });
    errdefer blobs.close(io);
    try syncDir(io, simplex);
    try syncDir(io, root);
    return blobs;
}

pub fn writeBlob(allocator: Allocator, io: Io, workspace: Dir, bytes: []const u8) ![]u8 {
    var blobs = try ensureBlobDir(io, workspace);
    defer blobs.close(io);

    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const hex_name = std.fmt.bytesToHex(digest, .lower);

    if (blobs.access(io, &hex_name, .{})) |_| {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ blob_path_prefix, &hex_name });
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var rand_bytes: [8]u8 = undefined;
    io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var tmp_name_buf: [32]u8 = undefined;
    const tmp_name = try std.fmt.bufPrint(&tmp_name_buf, ".tmp-{s}", .{&rand_hex});

    {
        var tmp_file = try blobs.createFile(io, tmp_name, .{
            .read = false,
            .exclusive = true,
            .truncate = true,
            .permissions = .fromMode(0o600),
        });
        errdefer {
            tmp_file.close(io);
            blobs.deleteFile(io, tmp_name) catch {};
        }
        try tmp_file.writePositionalAll(io, bytes, 0);
        try syncFile(io, tmp_file);
        tmp_file.close(io);
    }

    Dir.rename(blobs, tmp_name, blobs, &hex_name, io) catch |rename_err| {
        blobs.deleteFile(io, tmp_name) catch {};
        return rename_err;
    };
    try syncDir(io, blobs);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ blob_path_prefix, &hex_name });
}

pub fn readBlob(allocator: Allocator, io: Io, workspace: Dir, blob_path: []const u8, max_bytes: ?usize) ![]u8 {
    if (!isValidBlobPath(blob_path)) return error.InvalidBlobPath;
    const hash = blob_path[blob_path_prefix.len..];
    const simplex = try workspace.openDir(io, simplex_dir_name, .{ .follow_symlinks = false });
    defer simplex.close(io);
    const blobs = try simplex.openDir(io, blobs_dir_name, .{ .follow_symlinks = false });
    defer blobs.close(io);
    return blobs.readFileAlloc(io, hash, allocator, .limited(max_bytes orelse max_blob_read_default));
}

pub fn listSessionIds(allocator: Allocator, io: Io, workspace: Dir) ![][]u8 {
    const simplex = workspace.openDir(io, simplex_dir_name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc([]u8, 0),
        else => return err,
    };
    defer simplex.close(io);
    const sessions = simplex.openDir(io, sessions_dir_name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc([]u8, 0),
        else => return err,
    };
    defer sessions.close(io);

    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |item| allocator.free(item);
        ids.deinit(allocator);
    }

    var it = sessions.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, session_file_ext)) continue;
        const stem = entry.name[0 .. entry.name.len - session_file_ext.len];
        if (!isValidSessionId(stem)) continue;
        try ids.append(allocator, try allocator.dupe(u8, stem));
    }

    std.mem.sort([]u8, ids.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    return ids.toOwnedSlice(allocator);
}

pub fn freeSessionIds(allocator: Allocator, ids: [][]u8) void {
    for (ids) |id| allocator.free(id);
    allocator.free(ids);
}

pub fn workspaceUnknownBashCalls(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    skip_session_id: ?[]const u8,
) ![]UnknownBashCall {
    const ids = try listSessionIds(allocator, io, workspace);
    defer freeSessionIds(allocator, ids);

    var results: std.ArrayList(UnknownBashCall) = .empty;
    errdefer {
        for (results.items) |item| item.deinit(allocator);
        results.deinit(allocator);
    }

    for (ids) |sid| {
        if (skip_session_id) |skip| {
            if (std.mem.eql(u8, sid, skip)) continue;
        }
        var session_log = Log.openSharedReadOnly(allocator, io, workspace, sid) catch |err| switch (err) {
            error.WouldBlock, error.FileNotFound => continue,
            else => return err,
        };
        defer session_log.close();

        const unresolved = try session_log.unknownBashCalls(allocator);
        defer allocator.free(unresolved);
        for (unresolved) |off| {
            const rec = try session_log.read(allocator, off);
            defer rec.deinit();
            const cmd_copy = try allocator.dupe(u8, rec.value.event.bash_call.command);
            errdefer allocator.free(cmd_copy);
            const sid_copy = try allocator.dupe(u8, sid);
            errdefer allocator.free(sid_copy);
            try results.append(allocator, .{
                .session_id = sid_copy,
                .offset = off,
                .command = cmd_copy,
            });
        }
    }

    return results.toOwnedSlice(allocator);
}

pub fn workspaceUnknownMcpCalls(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    skip_session_id: ?[]const u8,
) ![]UnknownMcpCall {
    const ids = try listSessionIds(allocator, io, workspace);
    defer freeSessionIds(allocator, ids);

    var results: std.ArrayList(UnknownMcpCall) = .empty;
    errdefer {
        for (results.items) |item| item.deinit(allocator);
        results.deinit(allocator);
    }

    for (ids) |sid| {
        if (skip_session_id) |skip| {
            if (std.mem.eql(u8, sid, skip)) continue;
        }
        var session_log = Log.openSharedReadOnly(allocator, io, workspace, sid) catch |err| switch (err) {
            error.WouldBlock, error.FileNotFound => continue,
            else => return err,
        };
        defer session_log.close();

        const unresolved = try session_log.unknownMcpCalls(allocator);
        defer allocator.free(unresolved);
        for (unresolved) |off| {
            const rec = try session_log.read(allocator, off);
            defer rec.deinit();
            const srv_copy = try allocator.dupe(u8, rec.value.event.mcp_call.server);
            errdefer allocator.free(srv_copy);
            const tool_copy = try allocator.dupe(u8, rec.value.event.mcp_call.tool);
            errdefer allocator.free(tool_copy);
            const sid_copy = try allocator.dupe(u8, sid);
            errdefer allocator.free(sid_copy);
            try results.append(allocator, .{
                .session_id = sid_copy,
                .offset = off,
                .server = srv_copy,
                .tool = tool_copy,
            });
        }
    }

    return results.toOwnedSlice(allocator);
}

pub const Log = struct {
    allocator: Allocator,
    io: Io,
    file: File,
    session_id: []u8,
    entries: std.ArrayList(Entry) = .empty,
    end: Offset = 0,
    read_only: bool = false,
    needs_recovery: bool = false,

    pub fn open(allocator: Allocator, io: Io, workspace: Dir) !Log {
        return openSession(allocator, io, workspace, "default");
    }

    pub fn create(allocator: Allocator, io: Io, workspace: Dir, custom_session_id: ?[]const u8) !Log {
        var uuid_buf: [36]u8 = undefined;
        const sid = if (custom_session_id) |given| blk: {
            if (!isValidSessionId(given)) return error.InvalidSessionId;
            break :blk given;
        } else generateSessionId(io, &uuid_buf);
        return openSessionFile(allocator, io, workspace, sid, .create_new);
    }

    pub fn openSession(allocator: Allocator, io: Io, workspace: Dir, session_id: []const u8) !Log {
        if (!isValidSessionId(session_id)) return error.InvalidSessionId;
        return openSessionFile(allocator, io, workspace, session_id, .open_or_create);
    }

    pub fn openReadOnly(allocator: Allocator, io: Io, workspace: Dir, session_id: []const u8) !Log {
        if (!isValidSessionId(session_id)) return error.InvalidSessionId;
        return openSessionFile(allocator, io, workspace, session_id, .read_only_unlocked);
    }

    pub fn openSharedReadOnly(allocator: Allocator, io: Io, workspace: Dir, session_id: []const u8) !Log {
        if (!isValidSessionId(session_id)) return error.InvalidSessionId;
        return openSessionFile(allocator, io, workspace, session_id, .read_only_shared);
    }

    pub fn openSessionsDirReadOnly(io: Io, workspace: Dir) !Dir {
        const simplex = try workspace.openDir(io, simplex_dir_name, .{ .follow_symlinks = false });
        defer simplex.close(io);
        return simplex.openDir(io, sessions_dir_name, .{ .follow_symlinks = false });
    }

    pub fn scanSessionFile(
        allocator: Allocator,
        io: Io,
        sessions_dir: Dir,
        session_id: []const u8,
        read_buf: *std.ArrayList(u8),
        line_arena: *std.heap.ArenaAllocator,
        ctx: anytype,
        comptime onRecord: fn (@TypeOf(ctx), Offset, Record) anyerror!void,
    ) !void {
        if (!isValidSessionId(session_id)) return error.InvalidSessionId;
        var fname_buf: [160]u8 = undefined;
        const filename = try std.fmt.bufPrint(&fname_buf, "{s}{s}", .{ session_id, session_file_ext });
        const file = try sessions_dir.openFile(io, filename, .{
            .mode = .read_only,
            .lock = .none,
            .follow_symlinks = false,
        });
        defer file.close(io);

        const Forward = struct {
            fn record(context: @TypeOf(ctx), line: ScannedLine, value: Record) anyerror!void {
                try onRecord(context, line.offset, value);
            }
        };
        const len = try file.length(io);
        try scanFileRecords(Record, allocator, io, file, len, read_buf, line_arena, ctx, Forward.record);
    }

    const OpenMode = enum {
        create_new,
        open_or_create,
        read_only_unlocked,
        read_only_shared,
    };

    fn openSessionFile(
        allocator: Allocator,
        io: Io,
        workspace: Dir,
        session_id: []const u8,
        mode: OpenMode,
    ) !Log {
        var fname_buf: [160]u8 = undefined;
        const filename = try std.fmt.bufPrint(&fname_buf, "{s}{s}", .{ session_id, session_file_ext });

        if (mode == .read_only_unlocked or mode == .read_only_shared) {
            const simplex = try workspace.openDir(io, simplex_dir_name, .{ .follow_symlinks = false });
            defer simplex.close(io);
            const sessions = try simplex.openDir(io, sessions_dir_name, .{ .follow_symlinks = false });
            defer sessions.close(io);
            const file = try sessions.openFile(io, filename, .{
                .mode = .read_only,
                .lock = if (mode == .read_only_shared) .shared else .none,
                .lock_nonblocking = mode == .read_only_shared,
                .follow_symlinks = false,
            });
            const owned_sid = allocator.dupe(u8, session_id) catch |err| {
                file.close(io);
                return err;
            };
            var self: Log = .{
                .allocator = allocator,
                .io = io,
                .file = file,
                .session_id = owned_sid,
                .read_only = true,
            };
            errdefer self.close();
            try self.recover();
            return self;
        }

        const root = try workspace.openDir(io, ".", .{ .iterate = true });
        defer root.close(io);
        try ensureSubDir(io, root, simplex_dir_name);
        const simplex = try root.openDir(io, simplex_dir_name, .{ .iterate = true, .follow_symlinks = false });
        defer simplex.close(io);
        try ensureSubDir(io, simplex, sessions_dir_name);
        const sessions = try simplex.openDir(io, sessions_dir_name, .{ .iterate = true, .follow_symlinks = false });
        defer sessions.close(io);

        const file = if (mode == .create_new)
            try sessions.createFile(io, filename, .{
                .read = true,
                .exclusive = true,
                .truncate = false,
                .lock = .exclusive,
                .lock_nonblocking = true,
                .permissions = .fromMode(0o600),
            })
        else
            try openLocked(io, sessions, filename);

        const owned_sid = allocator.dupe(u8, session_id) catch |err| {
            file.close(io);
            return err;
        };
        var self: Log = .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .session_id = owned_sid,
            .read_only = false,
        };
        errdefer self.close();
        try self.recover();
        try syncDir(io, sessions);
        try syncDir(io, simplex);
        try syncDir(io, root);
        try syncFile(io, file);
        return self;
    }

    pub fn close(self: *Log) void {
        self.file.close(self.io);
        self.allocator.free(self.session_id);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn startSession(self: *Log) !Offset {
        return self.startSessionWithMeta(.{});
    }

    pub fn startSessionWithMeta(self: *Log, meta: SessionStart) !Offset {
        const sid = if (meta.session_id.len > 0) meta.session_id else self.session_id;
        var start_meta = meta;
        start_meta.session_id = sid;
        return self.append(.{
            .session = self.end,
            .session_id = sid,
            .event = .{ .session_start = start_meta },
        });
    }

    pub fn entriesSnapshot(self: *const Log, allocator: Allocator) ![]Entry {
        return allocator.dupe(Entry, self.entries.items);
    }

    pub fn append(self: *Log, record: Record) !Offset {
        if (self.read_only) return error.ReadOnly;
        if (self.needs_recovery) return error.NeedsRecovery;
        const link = try self.validateLinks(record, self.end);

        var stamped = record;
        stamped.schema_version = schema_version;
        stamped.seq = @intCast(self.entries.items.len);
        if (stamped.timestamp_ms == 0) {
            stamped.timestamp_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        }
        if (stamped.session_id.len == 0) {
            if (stamped.event == .session_start and stamped.event.session_start.session_id.len > 0) {
                stamped.session_id = stamped.event.session_start.session_id;
            } else {
                stamped.session_id = self.session_id;
            }
        }
        if (stamped.turn_id == null) {
            stamped.turn_id = link.turn_id;
        }

        const serialized = try serializeLine(self.allocator, stamped);
        defer self.allocator.free(serialized.line);
        try self.entries.ensureUnusedCapacity(self.allocator, 1);

        const offset = self.end;
        errdefer self.needs_recovery = true;
        try self.file.writePositionalAll(self.io, serialized.line, offset);
        try syncFile(self.io, self.file);
        self.index(stamped, @intCast(serialized.line.len), serialized.crc32, link);
        return offset;
    }

    pub fn read(self: *const Log, allocator: Allocator, offset: Offset) !std.json.Parsed(Record) {
        const i = self.find(offset) orelse return error.UnknownOffset;
        const entry = self.entries.items[i];
        const line = try allocator.alloc(u8, entry.line_len);
        defer allocator.free(line);
        if (try self.file.readPositionalAll(self.io, line, offset) != line.len) return error.CorruptLog;
        if (line.len == 0 or line[line.len - 1] != '\n') return error.CorruptLog;
        const body = line[0 .. line.len - 1];
        const crc = try verifyLine(body);
        if (crc != entry.payload_crc32) return error.CorruptLog;
        return parseRecordSlice(allocator, body);
    }

    pub fn offsets(self: *const Log, allocator: Allocator, session: ?Offset) ![]Offset {
        var result: std.ArrayList(Offset) = .empty;
        defer result.deinit(allocator);
        for (self.entries.items) |entry| {
            if (session == null or entry.session == session.?) try result.append(allocator, entry.offset);
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn unknownBashCalls(self: *const Log, allocator: Allocator) ![]Offset {
        return self.unresolvedCallOffsets(allocator, .bash_call);
    }

    pub fn unknownMcpCalls(self: *const Log, allocator: Allocator) ![]Offset {
        return self.unresolvedCallOffsets(allocator, .mcp_call);
    }

    fn unresolvedCallOffsets(self: *const Log, allocator: Allocator, kind: std.meta.Tag(Event)) ![]Offset {
        var result: std.ArrayList(Offset) = .empty;
        defer result.deinit(allocator);
        for (self.entries.items) |entry| {
            if (entry.kind == kind and entry.result == null) try result.append(allocator, entry.offset);
        }
        return result.toOwnedSlice(allocator);
    }

    const RecoveryEvent = union(std.meta.Tag(Event)) {
        session_start: struct {},
        user_request: struct {},
        model_reply: struct { request: ?Offset = null },
        execution: struct { reply: Offset },
        execution_result: struct { execution: Offset },
        bash_call: struct { execution: Offset },
        bash_result: struct { call: Offset },
        recall_call: struct { execution: Offset },
        recall_result: struct { call: Offset },
        mcp_call: struct { execution: Offset },
        mcp_result: struct { call: Offset },
        delegation_queued: struct { execution: Offset },
        wake_fired: struct { request: ?Offset = null },
        park_event: struct { execution: Offset },
        turn_end: struct { request: Offset },
    };

    const RecoveryRecord = struct {
        session: Offset,
        seq: u64 = 0,
        turn_id: ?Offset = null,
        timestamp_ms: i64 = 0,
        event: RecoveryEvent,
    };

    fn recover(self: *Log) !void {
        const len = try self.file.length(self.io);
        if (len == 0) return;

        const initial_buf_cap: usize = @intCast(@min(len, read_chunk_size));

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        try buf.ensureTotalCapacityPrecise(self.allocator, initial_buf_cap);

        const est_entries: usize = @max(16, @as(usize, @intCast(@min(len / 200, 4096))));
        try self.entries.ensureTotalCapacityPrecise(self.allocator, est_entries);

        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();

        try scanFileRecords(RecoveryRecord, self.allocator, self.io, self.file, len, &buf, &scratch_arena, self, recoverRecord);

        if (self.end != len and !self.read_only) {
            try self.file.setLength(self.io, self.end);
        }
    }

    fn recoverRecord(self: *Log, line: ScannedLine, rec: RecoveryRecord) anyerror!void {
        const link = self.validateLinks(rec, line.offset) catch return error.CorruptLog;
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        self.indexMeta(rec.session, rec.seq, rec.turn_id, rec.timestamp_ms, std.meta.activeTag(rec.event), line.line_len, line.crc32, link);
    }

    const LinkInfo = struct {
        parent: ?Offset = null,
        turn_id: ?Offset = null,
        result_target: ?usize = null,
    };

    fn validateLinks(self: *const Log, record: anytype, offset: Offset) !LinkInfo {
        if (record.event == .session_start) {
            if (record.session != offset) return error.InvalidSession;
            return .{};
        }
        const session = self.find(record.session) orelse return error.InvalidSession;
        if (self.entries.items[session].kind != .session_start) return error.InvalidSession;
        if (record.turn_id) |tid| {
            if (!(record.event == .user_request and tid == offset)) {
                const ti = self.find(tid) orelse return error.InvalidLink;
                const turn_entry = self.entries.items[ti];
                if (turn_entry.kind != .user_request or turn_entry.session != record.session) return error.InvalidLink;
            }
        }
        const parent: struct { Offset, std.meta.Tag(Event), bool } = switch (record.event) {
            .session_start => unreachable,
            .user_request => return .{ .turn_id = offset },
            .model_reply => |r| if (r.request) |req_off| .{ req_off, .user_request, false } else return .{ .turn_id = record.turn_id },
            .execution => |e| .{ e.reply, .model_reply, false },
            .execution_result => |e| .{ e.execution, .execution, true },
            .bash_call => |e| .{ e.execution, .execution, false },
            .bash_result => |e| .{ e.call, .bash_call, true },
            .recall_call => |e| .{ e.execution, .execution, false },
            .recall_result => |e| .{ e.call, .recall_call, true },
            .mcp_call => |e| .{ e.execution, .execution, false },
            .mcp_result => |e| .{ e.call, .mcp_call, true },
            .delegation_queued => |e| .{ e.execution, .execution, false },
            .wake_fired => |e| if (e.request) |req| .{ req, .user_request, false } else return .{ .turn_id = record.turn_id },
            .park_event => |e| .{ e.execution, .execution, false },
            .turn_end => |e| .{ e.request, .user_request, false },
        };
        const i = self.find(parent[0]) orelse return error.InvalidLink;
        const entry = self.entries.items[i];
        if (entry.kind != parent[1] or entry.session != record.session) return error.InvalidLink;
        const inherited_turn = record.turn_id orelse entry.turn_id;
        if (!parent[2]) return .{ .parent = parent[0], .turn_id = inherited_turn };
        if (entry.result != null) return error.DuplicateResult;
        return .{ .parent = parent[0], .turn_id = inherited_turn, .result_target = i };
    }

    fn index(self: *Log, record: Record, line_len: u32, payload_crc32: u32, link: LinkInfo) void {
        self.indexMeta(record.session, record.seq, record.turn_id, record.timestamp_ms, std.meta.activeTag(record.event), line_len, payload_crc32, link);
    }

    fn indexMeta(
        self: *Log,
        session: Offset,
        seq: u64,
        turn_id: ?Offset,
        timestamp_ms: i64,
        kind: std.meta.Tag(Event),
        line_len: u32,
        payload_crc32: u32,
        link: LinkInfo,
    ) void {
        if (link.result_target) |i| self.entries.items[i].result = self.end;
        const seq_val: u64 = if (seq != 0 or self.entries.items.len == 0)
            seq
        else
            @intCast(self.entries.items.len);
        self.entries.appendAssumeCapacity(.{
            .offset = self.end,
            .seq = seq_val,
            .session = session,
            .turn_id = turn_id orelse link.turn_id,
            .kind = kind,
            .line_len = line_len,
            .payload_crc32 = payload_crc32,
            .timestamp_ms = timestamp_ms,
            .parent = link.parent,
        });
        self.end += @as(u64, line_len);
    }

    fn find(self: *const Log, offset: Offset) ?usize {
        var low: usize = 0;
        var high = self.entries.items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const at = self.entries.items[mid].offset;
            if (offset == at) return mid;
            if (offset < at) high = mid else low = mid + 1;
        }
        return null;
    }
};

pub const WorkspaceMeta = struct {
    cwd: []u8,
    git_branch: ?[]u8 = null,
    git_head: ?[]u8 = null,

    pub fn deinit(self: WorkspaceMeta, allocator: Allocator) void {
        allocator.free(self.cwd);
        if (self.git_branch) |b| allocator.free(b);
        if (self.git_head) |h| allocator.free(h);
    }
};

pub fn detectWorkspaceMeta(allocator: Allocator, io: Io, workspace: Dir) error{OutOfMemory}!WorkspaceMeta {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_slice = if (workspace.realPath(io, &cwd_buf)) |len| cwd_buf[0..len] else |_| "";
    const owned_cwd = try allocator.dupe(u8, cwd_slice);
    errdefer allocator.free(owned_cwd);

    var branch: ?[]u8 = null;
    errdefer if (branch) |b| allocator.free(b);
    var head: ?[]u8 = null;
    errdefer if (head) |h| allocator.free(h);

    if (cwd_slice.len > 0) {
        if (findGitDir(allocator, io, cwd_slice)) |git_dir| {
            defer allocator.free(git_dir);
            const head_path = try std.fs.path.join(allocator, &.{ git_dir, "HEAD" });
            defer allocator.free(head_path);
            if (readSmallAbsoluteFile(allocator, io, head_path)) |raw_head| {
                defer allocator.free(raw_head);
                const trimmed = std.mem.trim(u8, raw_head, " \t\r\n");
                const ref_prefix = "ref: ";
                if (std.mem.startsWith(u8, trimmed, ref_prefix)) {
                    const ref_name = std.mem.trim(u8, trimmed[ref_prefix.len..], " \t\r\n");
                    const heads_prefix = "refs/heads/";
                    const short_branch = if (std.mem.startsWith(u8, ref_name, heads_prefix))
                        ref_name[heads_prefix.len..]
                    else
                        ref_name;
                    if (short_branch.len > 0) branch = try allocator.dupe(u8, short_branch);
                    const ref_path = try std.fs.path.join(allocator, &.{ git_dir, ref_name });
                    defer allocator.free(ref_path);
                    if (readSmallAbsoluteFile(allocator, io, ref_path)) |raw_sha| {
                        defer allocator.free(raw_sha);
                        const sha = std.mem.trim(u8, raw_sha, " \t\r\n");
                        if (sha.len > 0) head = try allocator.dupe(u8, sha[0..@min(sha.len, 12)]);
                    }
                } else if (trimmed.len >= 7) {
                    head = try allocator.dupe(u8, trimmed[0..@min(trimmed.len, 12)]);
                }
            }
        }
    }

    return .{
        .cwd = owned_cwd,
        .git_branch = branch,
        .git_head = head,
    };
}

pub const ForkedEntry = union(enum) {
    user: []u8,
    user_with_images: struct {
        text: []u8,
        refs: []ImageRef,
        attachments: []const image.Attachment = &.{},
    },
    assistant: []u8,
    delegation_queued: DelegationQueued,

    pub fn deinit(self: ForkedEntry, allocator: Allocator) void {
        switch (self) {
            .user, .assistant => |text| allocator.free(text),
            .user_with_images => |user| {
                allocator.free(user.text);
                for (user.refs) |ref| allocator.free(ref.blob);
                allocator.free(user.refs);
                image.free(allocator, user.attachments);
            },
            .delegation_queued => |queued| queued.deinit(allocator),
        }
    }
};

pub const ForkSnapshot = struct {
    parent_session_id: []u8,
    entries: []ForkedEntry,

    pub fn deinit(self: ForkSnapshot, allocator: Allocator) void {
        allocator.free(self.parent_session_id);
        for (self.entries) |entry| entry.deinit(allocator);
        allocator.free(self.entries);
    }
};

const max_fork_chain_depth: usize = 16;
const max_fork_messages: usize = 40;

const SessionTranscriptScan = struct {
    allocator: Allocator,
    forked_from: ?[]u8 = null,
    saw_user_request: bool = false,
    advisory_turns: std.AutoHashMapUnmanaged(Offset, void) = .empty,
    entries: std.ArrayList(ForkedEntry) = .empty,

    fn deinit(self: *SessionTranscriptScan) void {
        if (self.forked_from) |f| self.allocator.free(f);
        self.advisory_turns.deinit(self.allocator);
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }

    fn copyUserRequest(self: *SessionTranscriptScan, request: UserRequest) !ForkedEntry {
        const text = try self.allocator.dupe(u8, request.text);
        errdefer self.allocator.free(text);
        if (request.images.len == 0) return .{ .user = text };
        const refs = try self.allocator.alloc(ImageRef, @min(request.images.len, image.max_attachments));
        var count: usize = 0;
        errdefer {
            for (refs[0..count]) |ref| self.allocator.free(ref.blob);
            self.allocator.free(refs);
        }
        for (request.images[0..refs.len], refs) |source, *ref| {
            ref.* = source;
            ref.mime_type = "";
            for (std.enums.values(image.Format)) |format| {
                if (std.mem.eql(u8, source.mime_type, format.mimeType())) ref.mime_type = format.mimeType();
            }
            ref.blob = try self.allocator.dupe(u8, source.blob);
            count += 1;
        }
        return .{ .user_with_images = .{ .text = text, .refs = refs } };
    }

    fn onRecord(self: *SessionTranscriptScan, offset: Offset, rec: Record) anyerror!void {
        switch (rec.event) {
            .session_start => |meta| {
                if (self.forked_from == null) {
                    if (meta.forked_from) |parent| {
                        if (isValidSessionId(parent)) {
                            self.forked_from = try self.allocator.dupe(u8, parent);
                        }
                    }
                }
            },
            .user_request => |req| {
                if (req.source == .scheduled_wake) {
                    try self.advisory_turns.put(self.allocator, offset, {});
                    return;
                }
                const trimmed = std.mem.trim(u8, req.text, " \t\r\n");
                if (trimmed.len > 0 or req.images.len != 0) {
                    self.saw_user_request = true;
                    try self.entries.ensureUnusedCapacity(self.allocator, 1);
                    self.entries.appendAssumeCapacity(try self.copyUserRequest(req));
                }
            },
            .model_reply => |reply| {
                if (rec.turn_id orelse reply.request) |turn| if (self.advisory_turns.contains(turn)) return;
                if (reply.kind == .answer) {
                    const trimmed = std.mem.trim(u8, reply.text, " \t\r\n");
                    if (trimmed.len > 0) {
                        try self.entries.ensureUnusedCapacity(self.allocator, 1);
                        self.entries.appendAssumeCapacity(.{ .assistant = try self.allocator.dupe(u8, reply.text) });
                    }
                }
            },
            .delegation_queued => |event| {
                try self.entries.ensureUnusedCapacity(self.allocator, 1);
                self.entries.appendAssumeCapacity(.{ .delegation_queued = try event.queued.clone(self.allocator) });
            },
            else => {},
        }
    }
};

fn scanSessionTranscript(
    allocator: Allocator,
    io: Io,
    sessions_dir: Dir,
    session_id: []const u8,
    read_buf: *std.ArrayList(u8),
    line_arena: *std.heap.ArenaAllocator,
) !SessionTranscriptScan {
    var scan = SessionTranscriptScan{ .allocator = allocator };
    errdefer scan.deinit();
    try Log.scanSessionFile(
        allocator,
        io,
        sessions_dir,
        session_id,
        read_buf,
        line_arena,
        &scan,
        SessionTranscriptScan.onRecord,
    );
    return scan;
}

pub fn loadLatestSessionFork(allocator: Allocator, io: Io, workspace: Dir) !?ForkSnapshot {
    const ids = try listSessionIds(allocator, io, workspace);
    defer freeSessionIds(allocator, ids);
    if (ids.len == 0) return null;

    const sessions_dir = Log.openSessionsDirReadOnly(io, workspace) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer sessions_dir.close(io);

    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(allocator);
    var line_arena = std.heap.ArenaAllocator.init(allocator);
    defer line_arena.deinit();

    var latest_sid: ?[]const u8 = null;
    var latest_scan: ?SessionTranscriptScan = null;
    defer if (latest_scan) |*s| s.deinit();

    var idx = ids.len;
    while (idx > 0) {
        idx -= 1;
        var scan = scanSessionTranscript(allocator, io, sessions_dir, ids[idx], &read_buf, &line_arena) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (scan.saw_user_request) {
            latest_sid = ids[idx];
            latest_scan = scan;
            break;
        }
        scan.deinit();
    }

    const parent_id = latest_sid orelse return null;
    var segments: std.ArrayList(std.ArrayList(ForkedEntry)) = .empty;
    defer {
        for (segments.items) |*seg| {
            for (seg.items) |m| m.deinit(allocator);
            seg.deinit(allocator);
        }
        segments.deinit(allocator);
    }

    var visited: std.ArrayList([]u8) = .empty;
    defer {
        for (visited.items) |v| allocator.free(v);
        visited.deinit(allocator);
    }

    try visited.append(allocator, try allocator.dupe(u8, parent_id));
    var next_parent: ?[]u8 = latest_scan.?.forked_from;
    latest_scan.?.forked_from = null;
    defer if (next_parent) |p| allocator.free(p);

    try segments.append(allocator, latest_scan.?.entries);
    latest_scan.?.entries = .empty;

    var depth: usize = 1;
    while (next_parent) |ancestor_id| : (depth += 1) {
        if (depth >= max_fork_chain_depth) break;
        var seen = false;
        for (visited.items) |v| {
            if (std.mem.eql(u8, v, ancestor_id)) {
                seen = true;
                break;
            }
        }
        if (seen) break;
        try visited.append(allocator, try allocator.dupe(u8, ancestor_id));

        var ancestor_scan = scanSessionTranscript(allocator, io, sessions_dir, ancestor_id, &read_buf, &line_arena) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => break,
        };
        const older_parent = ancestor_scan.forked_from;
        ancestor_scan.forked_from = null;
        try segments.append(allocator, ancestor_scan.entries);
        ancestor_scan.entries = .empty;
        ancestor_scan.deinit();

        allocator.free(ancestor_id);
        next_parent = older_parent;
    }

    var combined: std.ArrayList(ForkedEntry) = .empty;
    errdefer {
        for (combined.items) |m| m.deinit(allocator);
        combined.deinit(allocator);
    }

    var seg_idx = segments.items.len;
    while (seg_idx > 0) {
        seg_idx -= 1;
        const seg = &segments.items[seg_idx];
        try combined.appendSlice(allocator, seg.items);
        seg.clearRetainingCapacity();
    }

    var messages: usize = 0;
    var cursor = combined.items.len;
    while (cursor > 0) {
        cursor -= 1;
        if (combined.items[cursor] == .delegation_queued) continue;
        messages += 1;
        if (messages == max_fork_messages) {
            while (cursor > 0 and combined.items[cursor - 1] == .delegation_queued) cursor -= 1;
            for (combined.items[0..cursor]) |entry| entry.deinit(allocator);
            const kept = combined.items[cursor..];
            std.mem.copyForwards(ForkedEntry, combined.items[0..kept.len], kept);
            combined.shrinkRetainingCapacity(kept.len);
            break;
        }
    }

    try restoreForkImages(allocator, io, workspace, combined.items);
    const owned_parent = try allocator.dupe(u8, parent_id);
    errdefer allocator.free(owned_parent);
    return .{
        .parent_session_id = owned_parent,
        .entries = try combined.toOwnedSlice(allocator),
    };
}

fn restoreForkImages(allocator: Allocator, io: Io, workspace: Dir, entries: []ForkedEntry) !void {
    for (entries) |*entry| {
        if (entry.* != .user_with_images) continue;
        const user = &entry.user_with_images;
        var attachments: std.ArrayList(image.Attachment) = .empty;
        errdefer {
            for (attachments.items) |attachment| allocator.free(attachment.bytes);
            attachments.deinit(allocator);
        }
        var remaining: usize = image.max_bytes;
        for (user.refs) |ref| {
            if (ref.size == 0 or ref.size > remaining or ref.mime_type.len == 0) continue;
            try attachments.ensureUnusedCapacity(allocator, 1);
            const bytes = readBlob(allocator, io, workspace, ref.blob, ref.size + 1) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const format = image.Format.sniff(bytes);
            if (bytes.len != ref.size or format == null or !std.mem.eql(u8, format.?.mimeType(), ref.mime_type)) {
                allocator.free(bytes);
                continue;
            }
            attachments.appendAssumeCapacity(.{ .format = format.?, .bytes = bytes });
            remaining -= bytes.len;
        }
        user.attachments = try attachments.toOwnedSlice(allocator);
    }
}

const OwnedPendingMeta = struct {
    lineage: ?Lineage = null,
    custom_session_id: ?[]u8 = null,
    forked_from: ?[]u8 = null,
    cwd: ?[]u8 = null,
    provider: ?[]u8 = null,
    model: ?[]u8 = null,
    effort: ?[]u8 = null,
    layout: ?[]u8 = null,
    tz_offset_min: ?i16 = null,
    git_branch: ?[]u8 = null,
    git_head: ?[]u8 = null,

    fn fromSessionStart(allocator: Allocator, meta: SessionStart) error{OutOfMemory}!OwnedPendingMeta {
        var out: OwnedPendingMeta = .{
            .tz_offset_min = meta.tz_offset_min,
        };
        errdefer out.deinit(allocator);
        if (meta.lineage) |lineage| out.lineage = try lineage.own(allocator);
        if (meta.session_id.len > 0) out.custom_session_id = try allocator.dupe(u8, meta.session_id);
        if (meta.forked_from) |v| {
            if (v.len > 0) out.forked_from = try allocator.dupe(u8, v);
        }
        if (meta.cwd.len > 0) out.cwd = try allocator.dupe(u8, meta.cwd);
        if (meta.provider.len > 0) out.provider = try allocator.dupe(u8, meta.provider);
        if (meta.model.len > 0) out.model = try allocator.dupe(u8, meta.model);
        if (meta.effort) |v| out.effort = try allocator.dupe(u8, v);
        if (meta.layout) |v| out.layout = try allocator.dupe(u8, v);
        if (meta.git_branch) |v| out.git_branch = try allocator.dupe(u8, v);
        if (meta.git_head) |v| out.git_head = try allocator.dupe(u8, v);
        return out;
    }

    fn deinit(self: *OwnedPendingMeta, allocator: Allocator) void {
        if (self.lineage) |lineage| lineage.free(allocator);
        if (self.custom_session_id) |v| allocator.free(v);
        if (self.forked_from) |v| allocator.free(v);
        if (self.cwd) |v| allocator.free(v);
        if (self.provider) |v| allocator.free(v);
        if (self.model) |v| allocator.free(v);
        if (self.effort) |v| allocator.free(v);
        if (self.layout) |v| allocator.free(v);
        if (self.git_branch) |v| allocator.free(v);
        if (self.git_head) |v| allocator.free(v);
        self.* = .{};
    }
};

pub const SessionWriter = struct {
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    execution_workspace: Dir,
    log: ?Log = null,
    session: Offset = 0,
    cwd: []u8 = &.{},
    git_branch: ?[]u8 = null,
    git_head: ?[]u8 = null,
    pending_meta: OwnedPendingMeta = .{},
    mutex: Io.Mutex = .init,

    pub fn open(allocator: Allocator, io: Io, workspace: Dir) !SessionWriter {
        return openWithMeta(allocator, io, workspace, .{});
    }

    pub fn openWithMeta(allocator: Allocator, io: Io, workspace: Dir, meta: SessionStart) !SessionWriter {
        var writer = try openLazyWithMeta(allocator, io, workspace, meta);
        errdefer writer.close();
        try writer.materializeLocked();
        return writer;
    }

    pub fn openLazyWithMeta(allocator: Allocator, io: Io, workspace: Dir, meta: SessionStart) !SessionWriter {
        return openLazyAt(allocator, io, workspace, workspace, meta);
    }

    pub fn openLazyAt(allocator: Allocator, io: Io, storage: Dir, execution_workspace: Dir, meta: SessionStart) !SessionWriter {
        const ws_dir = try storage.openDir(io, ".", .{ .iterate = true });
        errdefer ws_dir.close(io);

        const exec_dir = try execution_workspace.openDir(io, ".", .{});
        errdefer exec_dir.close(io);
        const ws = try detectWorkspaceMeta(allocator, io, exec_dir);
        errdefer ws.deinit(allocator);

        const pending = try OwnedPendingMeta.fromSessionStart(allocator, meta);
        return .{
            .allocator = allocator,
            .io = io,
            .workspace = ws_dir,
            .execution_workspace = exec_dir,
            .log = null,
            .session = 0,
            .cwd = ws.cwd,
            .git_branch = ws.git_branch,
            .git_head = ws.git_head,
            .pending_meta = pending,
        };
    }

    fn materializeLocked(self: *SessionWriter) !void {
        if (self.log != null) return;

        var next_log = try Log.create(self.allocator, self.io, self.workspace, self.pending_meta.custom_session_id);
        errdefer next_log.close();

        const merged = SessionStart{
            .lineage = self.pending_meta.lineage,
            .session_id = next_log.session_id,
            .forked_from = self.pending_meta.forked_from,
            .cwd = self.pending_meta.cwd orelse self.cwd,
            .provider = self.pending_meta.provider orelse "",
            .model = self.pending_meta.model orelse "",
            .effort = self.pending_meta.effort,
            .layout = self.pending_meta.layout,
            .tz_offset_min = self.pending_meta.tz_offset_min orelse detectLocalTzOffsetMin(self.io),
            .git_branch = self.pending_meta.git_branch orelse self.git_branch,
            .git_head = self.pending_meta.git_head orelse self.git_head,
        };

        const session_off = try next_log.startSessionWithMeta(merged);
        self.log = next_log;
        self.session = session_off;
    }

    pub fn close(self: *SessionWriter) void {
        if (self.cwd.len > 0) self.allocator.free(self.cwd);
        if (self.git_branch) |b| self.allocator.free(b);
        if (self.git_head) |h| self.allocator.free(h);
        self.pending_meta.deinit(self.allocator);
        if (self.log) |*l| {
            l.close();
            self.log = null;
        }
        self.execution_workspace.close(self.io);
        self.workspace.close(self.io);
    }

    pub fn isMaterialized(self: *const SessionWriter) bool {
        return self.log != null;
    }

    pub fn forkParentSessionId(self: *const SessionWriter) ?[]const u8 {
        return self.pending_meta.forked_from;
    }

    pub fn currentSessionId(self: *const SessionWriter) []const u8 {
        if (self.log) |l| return l.session_id;
        return "";
    }

    pub fn sessionFilePath(self: *const SessionWriter, allocator: Allocator) error{OutOfMemory}![]u8 {
        const sid = self.currentSessionId();
        if (sid.len == 0) return allocator.dupe(u8, "");
        return std.fmt.allocPrint(allocator, "{s}/{s}/{s}{s}", .{
            simplex_dir_name,
            sessions_dir_name,
            sid,
            session_file_ext,
        });
    }

    pub fn prepareNewSession(self: *SessionWriter, meta: SessionStart) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const next_pending = try OwnedPendingMeta.fromSessionStart(self.allocator, meta);
        if (self.log) |*l| {
            l.close();
            self.log = null;
        }
        self.session = 0;
        self.pending_meta.deinit(self.allocator);
        self.pending_meta = next_pending;
    }

    pub fn startNewSession(self: *SessionWriter, meta: SessionStart) WriteError!Offset {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const next_pending = OwnedPendingMeta.fromSessionStart(self.allocator, meta) catch return error.EventLogWriteFailed;
        if (self.log) |*l| {
            l.close();
            self.log = null;
        }
        self.session = 0;
        self.pending_meta.deinit(self.allocator);
        self.pending_meta = next_pending;

        self.materializeLocked() catch return error.EventLogWriteFailed;
        return self.session;
    }

    pub fn unknownBashCalls(self: *SessionWriter, allocator: Allocator) ![]UnknownBashCall {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const exclude: ?[]const u8 = if (self.log) |l| l.session_id else null;
        return workspaceUnknownBashCalls(allocator, self.io, self.workspace, exclude);
    }

    pub fn unknownMcpCalls(self: *SessionWriter, allocator: Allocator) ![]UnknownMcpCall {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const exclude: ?[]const u8 = if (self.log) |l| l.session_id else null;
        return workspaceUnknownMcpCalls(allocator, self.io, self.workspace, exclude);
    }

    pub fn entriesSnapshot(self: *SessionWriter, allocator: Allocator) ![]Entry {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.log) |*l| return l.entriesSnapshot(allocator);
        return allocator.alloc(Entry, 0);
    }

    pub fn readRecord(self: *SessionWriter, allocator: Allocator, offset: Offset) !std.json.Parsed(Record) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.log) |*l| return l.read(allocator, offset);
        return error.OffsetNotFound;
    }

    pub fn writeBlob(self: *SessionWriter, allocator: Allocator, bytes: []const u8) ![]u8 {
        return @import("event_log.zig").writeBlob(allocator, self.io, self.workspace, bytes);
    }

    pub fn readBlob(self: *SessionWriter, allocator: Allocator, blob_path: []const u8, max_bytes: ?usize) ![]u8 {
        return @import("event_log.zig").readBlob(allocator, self.io, self.workspace, blob_path, max_bytes);
    }

    pub fn appendUserRequest(self: *SessionWriter, allocator: Allocator, text: []const u8, source: UserRequestSource, attachments: []const image.Attachment) (WriteError || error{OutOfMemory})!Offset {
        return self.appendUserRequestWithLineage(allocator, text, source, attachments, null);
    }

    pub fn appendUserRequestWithLineage(self: *SessionWriter, allocator: Allocator, text: []const u8, source: UserRequestSource, attachments: []const image.Attachment, lineage: ?Lineage) (WriteError || error{OutOfMemory})!Offset {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const refs = try scratch.alloc(ImageRef, attachments.len);
        for (attachments, refs) |attachment, *ref| {
            ref.* = .{
                .mime_type = attachment.format.mimeType(),
                .size = attachment.bytes.len,
                .blob = self.writeBlob(scratch, attachment.bytes) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.EventLogWriteFailed,
                },
            };
        }
        return self.append(.{ .user_request = .{ .text = text, .source = source, .images = refs, .lineage = lineage } });
    }

    pub fn append(self: *SessionWriter, event: Event) WriteError!Offset {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.materializeLocked() catch return error.EventLogWriteFailed;
        var l = &self.log.?;
        return l.append(.{
            .session = self.session,
            .session_id = l.session_id,
            .event = event,
        }) catch error.EventLogWriteFailed;
    }
};

const read_chunk_size: usize = 128 * 1024;

const ScannedLine = struct {
    offset: Offset,
    line_len: u32,
    crc32: u32,
};

fn scanFileRecords(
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
    if (len == 0) return;

    const max_line_bytes = max_payload + crc_header_len + 1;
    read_buf.clearRetainingCapacity();

    var file_pos: Offset = 0;
    var record_offset: Offset = 0;
    while (file_pos < len) {
        const avail_cap = if (read_buf.capacity > read_buf.items.len) read_buf.capacity - read_buf.items.len else 0;
        const desired = if (avail_cap >= 4096) avail_cap else read_chunk_size;
        const to_read: usize = @intCast(@min(len - file_pos, desired));
        try read_buf.ensureUnusedCapacity(allocator, to_read);
        const dest = read_buf.unusedCapacitySlice()[0..to_read];
        const got = try file.readPositionalAll(io, dest, file_pos);
        if (got == 0) break;
        read_buf.items.len += got;
        file_pos += got;

        var consumed: usize = 0;
        while (std.mem.indexOfScalarPos(u8, read_buf.items, consumed, '\n')) |nl_idx| {
            const raw_line = read_buf.items[consumed..nl_idx];
            const line_len = (nl_idx - consumed) + 1;
            if (raw_line.len == 0 or line_len > max_line_bytes) return error.CorruptLog;
            const crc = try verifyLine(raw_line);
            const rec = std.json.parseFromSliceLeaky(RecordType, line_arena.allocator(), raw_line, .{
                .allocate = .alloc_if_needed,
                .ignore_unknown_fields = true,
            }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return error.CorruptLog,
            };
            try onRecord(ctx, .{
                .offset = record_offset,
                .line_len = @intCast(line_len),
                .crc32 = crc,
            }, rec);
            _ = line_arena.reset(.retain_capacity);
            record_offset += line_len;
            consumed = nl_idx + 1;
        }
        if (consumed > 0) {
            const remaining = read_buf.items.len - consumed;
            if (remaining > 0) {
                std.mem.copyForwards(u8, read_buf.items[0..remaining], read_buf.items[consumed..]);
            }
            read_buf.shrinkRetainingCapacity(remaining);
        }
        if (read_buf.items.len > max_line_bytes) return error.CorruptLog;
    }
}

const SerializedLine = struct {
    line: []u8,
    crc32: u32,
};

fn serializeLine(allocator: Allocator, record: Record) !SerializedLine {
    const body = try std.json.Stringify.valueAlloc(allocator, record, .{});
    defer allocator.free(body);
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

fn verifyLine(raw_line: []const u8) !u32 {
    if (raw_line.len < crc_header_len + 1) return error.CorruptLog;
    if (!std.mem.startsWith(u8, raw_line, crc_prefix)) return error.CorruptLog;
    const hex_slice = raw_line[crc_prefix.len .. crc_prefix.len + crc_hex_len];
    if (raw_line[crc_prefix.len + crc_hex_len] != '"' or raw_line[crc_prefix.len + crc_hex_len + 1] != ',') {
        return error.CorruptLog;
    }
    const expected_crc = std.fmt.parseInt(u32, hex_slice, 16) catch return error.CorruptLog;
    var hasher = Crc32.init();
    hasher.update("{");
    hasher.update(raw_line[crc_header_len..]);
    if (hasher.final() != expected_crc) return error.CorruptLog;
    return expected_crc;
}

fn parseRecordSlice(allocator: Allocator, raw_line: []const u8) !std.json.Parsed(Record) {
    return std.json.parseFromSlice(Record, allocator, raw_line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.CorruptLog,
    };
}

fn ensureSubDir(io: Io, parent: Dir, sub_name: []const u8) !void {
    parent.createDir(io, sub_name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

fn findGitDir(allocator: Allocator, io: Io, cwd: []const u8) ?[]u8 {
    var current: []const u8 = cwd;
    while (true) {
        const marker = std.fs.path.join(allocator, &.{ current, ".git" }) catch return null;
        if (std.Io.Dir.openDirAbsolute(io, marker, .{})) |dir| {
            dir.close(io);
            return marker;
        } else |_| {}
        allocator.free(marker);
        const parent = std.fs.path.dirname(current) orelse return null;
        if (std.mem.eql(u8, parent, current)) return null;
        current = parent;
    }
}

fn readSmallAbsoluteFile(allocator: Allocator, io: Io, path: []const u8) ?[]u8 {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    var read_buf: [512]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = reader.interface.streamRemaining(&out.writer) catch return null;
    return out.toOwnedSlice() catch null;
}

fn openLocked(io: Io, dir: Dir, filename: []const u8) !File {
    while (true) {
        return dir.openFile(io, filename, .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => dir.createFile(io, filename, .{
                .read = true,
                .exclusive = true,
                .truncate = false,
                .lock = .exclusive,
                .lock_nonblocking = true,
                .permissions = .fromMode(0o600),
            }) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => continue,
                else => return create_err,
            },
            else => return err,
        };
    }
}

const PosixTm = extern struct {
    tm_sec: c_int = 0,
    tm_min: c_int = 0,
    tm_hour: c_int = 0,
    tm_mday: c_int = 0,
    tm_mon: c_int = 0,
    tm_year: c_int = 0,
    tm_wday: c_int = 0,
    tm_yday: c_int = 0,
    tm_isdst: c_int = 0,
    tm_gmtoff: c_long = 0,
    tm_zone: ?[*:0]const u8 = null,
};

extern "c" fn localtime_r(timer: *const c_long, result: *PosixTm) ?*PosixTm;

pub fn detectLocalTzOffsetMin(io: Io) ?i16 {
    if (comptime builtin.os.tag == .macos or builtin.os.tag == .linux) {
        const secs: c_long = @intCast(@divTrunc(std.Io.Clock.real.now(io).toMilliseconds(), 1000));
        var tm_val: PosixTm = .{};
        if (localtime_r(&secs, &tm_val) != null) {
            const mins = @divTrunc(tm_val.tm_gmtoff, 60);
            if (mins >= -840 and mins <= 840) return @intCast(mins);
        }
    }
    return null;
}

pub fn syncDir(io: Io, dir: Dir) !void {
    try (File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).sync(io);
}

pub fn syncFile(io: Io, file: File) !void {
    try file.sync(io);
    if (comptime builtin.os.tag == .macos) {
        while (true) switch (std.c.errno(std.c.fcntl(file.handle, std.c.F.FULLFSYNC))) {
            .SUCCESS => return,
            .INTR => continue,
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            else => return error.DurableFlushFailed,
        };
    }
}

fn appendCall(log: *Log, session: Offset, command: []const u8) !Offset {
    const reply = try log.append(.{ .session = session, .event = .{ .model_reply = .{
        .model = "scripted",
        .kind = .codemode,
        .text = "<codemode>return bash(command);</codemode>",
    } } });
    const execution = try log.append(.{ .session = session, .event = .{ .execution = .{ .reply = reply } } });
    return log.append(.{ .session = session, .event = .{ .bash_call = .{ .execution = execution, .command = command } } });
}

const AppendFault = struct {
    base: Io,
    fail_at: Offset,

    fn write(ctx: ?*anyopaque, file: File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) File.WritePositionalError!usize {
        const self: *const AppendFault = @ptrCast(@alignCast(ctx));
        if (offset >= self.fail_at) return error.NoSpaceLeft;
        const remaining = self.fail_at - offset;
        if (data[0].len > remaining) {
            return self.base.vtable.fileWritePositional(self.base.userdata, file, header, &.{data[0][0..@intCast(remaining)]}, splat, offset);
        }
        return self.base.vtable.fileWritePositional(self.base.userdata, file, header, data, splat, offset);
    }

    fn sync(_: ?*anyopaque, _: File) File.SyncError!void {
        return error.InputOutput;
    }
};

test "interrupted Bash result preserves acknowledged JSONL offsets and leaves the call unknown without replay" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture", .data = "changed once\n" });
    var expected: [7]Offset = undefined;
    var blob_path: []u8 = undefined;
    defer allocator.free(blob_path);
    {
        var log = try Log.openSession(allocator, io, tmp.dir, "sess-recovery");
        defer log.close();
        const session = try log.startSession();
        expected[0] = session;
        expected[1] = try log.append(.{ .session = session, .event = .{ .user_request = .{ .text = "Update the fixture" } } });
        expected[4] = try appendCall(&log, session, "cat fixture");
        const recorded_call = try log.read(allocator, expected[4]);
        defer recorded_call.deinit();
        expected[3] = recorded_call.value.event.bash_call.execution;
        const recorded_execution = try log.read(allocator, expected[3]);
        defer recorded_execution.deinit();
        expected[2] = recorded_execution.value.event.execution.reply;

        const raw_bytes = "changed once\n\xff";
        blob_path = try writeBlob(allocator, io, tmp.dir, raw_bytes);
        const safe_stdout = try sanitizeUtf8Alloc(allocator, raw_bytes);
        defer allocator.free(safe_stdout);

        expected[5] = try log.append(.{ .session = session, .event = .{ .bash_result = .{
            .call = expected[4],
            .exit_code = 0,
            .stdout = safe_stdout,
            .stderr = "",
            .stdout_bytes = raw_bytes.len,
            .stderr_bytes = 0,
            .stdout_blob = blob_path,
        } } });
        expected[6] = try log.append(.{ .session = session, .event = .{ .bash_call = .{
            .execution = expected[3],
            .command = "echo changed twice >> fixture",
        } } });
        const result_offset = try log.file.length(io);
        var fault: AppendFault = .{ .base = io, .fail_at = result_offset + 25 };
        var vtable = io.vtable.*;
        vtable.fileWritePositional = AppendFault.write;
        log.io = .{ .userdata = &fault, .vtable = &vtable };
        defer log.io = io;
        try std.testing.expectError(error.NoSpaceLeft, log.append(.{ .session = session, .event = .{ .bash_result = .{
            .call = expected[6],
            .exit_code = 0,
            .stdout = "",
            .stderr = "",
        } } }));
        try std.testing.expectError(error.NeedsRecovery, log.startSession());
    }
    var reopened = try Log.openSession(allocator, io, tmp.dir, "sess-recovery");
    defer reopened.close();
    const offsets = try reopened.offsets(allocator, expected[0]);
    defer allocator.free(offsets);
    try std.testing.expectEqualSlices(Offset, &expected, offsets);
    const result = try reopened.read(allocator, expected[5]);
    defer result.deinit();
    try std.testing.expectEqual(expected[0], result.value.session);
    try std.testing.expectEqual(expected[4], result.value.event.bash_result.call);
    try std.testing.expect(std.unicode.utf8ValidateSlice(result.value.event.bash_result.stdout));
    const exact_bytes = try readBlob(allocator, io, tmp.dir, result.value.event.bash_result.stdout_blob.?, null);
    defer allocator.free(exact_bytes);
    try std.testing.expectEqualStrings("changed once\n\xff", exact_bytes);

    const unknown = try reopened.unknownBashCalls(allocator);
    defer allocator.free(unknown);
    try std.testing.expectEqualSlices(Offset, &.{expected[6]}, unknown);
    const call = try reopened.read(allocator, unknown[0]);
    defer call.deinit();
    try std.testing.expectEqualStrings("echo changed twice >> fixture", call.value.event.bash_call.command);
    const fixture = try tmp.dir.readFileAlloc(io, "fixture", allocator, .limited(100));
    defer allocator.free(fixture);
    try std.testing.expectEqualStrings("changed once\n", fixture);

    const raw_jsonl = try tmp.dir.readFileAlloc(io, ".simplex/sessions/sess-recovery.jsonl", allocator, .limited(64 * 1024));
    defer allocator.free(raw_jsonl);
    try std.testing.expect(std.unicode.utf8ValidateSlice(raw_jsonl));
    var line_count: usize = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw_jsonl, "\n"), '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
        line_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 7), line_count);
}

test "streaming a split record preserves append offsets and ignores an incomplete final line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const long_text = try allocator.alloc(u8, 140 * 1024);
    defer allocator.free(long_text);
    @memset(long_text, 'x');

    var offsets: [3]Offset = undefined;
    {
        var log = try Log.create(allocator, io, tmp.dir, "split-record");
        defer log.close();
        offsets[0] = try log.startSession();
        offsets[1] = try log.append(.{ .session = offsets[0], .event = .{ .user_request = .{ .text = long_text } } });
        offsets[2] = try log.append(.{ .session = offsets[0], .event = .{ .user_request = .{ .text = "after split" } } });
        try log.file.writePositionalAll(io, "{\"crc32\":", log.end);
    }

    const sessions = try Log.openSessionsDirReadOnly(io, tmp.dir);
    defer sessions.close(io);
    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(allocator);
    var line_arena = std.heap.ArenaAllocator.init(allocator);
    defer line_arena.deinit();

    const Scan = struct {
        offsets: [3]Offset,
        long_text: []const u8,
        count: usize = 0,

        fn onRecord(self: *@This(), offset: Offset, record: Record) anyerror!void {
            try std.testing.expect(self.count < self.offsets.len);
            try std.testing.expectEqual(self.offsets[self.count], offset);
            switch (self.count) {
                0 => try std.testing.expectEqual(.session_start, std.meta.activeTag(record.event)),
                1 => try std.testing.expectEqualStrings(self.long_text, record.event.user_request.text),
                2 => try std.testing.expectEqualStrings("after split", record.event.user_request.text),
                else => unreachable,
            }
            self.count += 1;
        }
    };
    var scan = Scan{ .offsets = offsets, .long_text = long_text };
    try Log.scanSessionFile(allocator, io, sessions, "split-record", &read_buf, &line_arena, &scan, Scan.onRecord);
    try std.testing.expectEqual(offsets.len, scan.count);
}

test "corrupt middle JSONL record is reported rather than discarded as an interrupted tail" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var length: u64 = undefined;
    {
        var log = try Log.openSession(allocator, io, tmp.dir, "sess-corrupt");
        defer log.close();
        const session = try log.startSession();
        const middle = try log.append(.{ .session = session, .event = .{ .user_request = .{ .text = "first" } } });
        _ = try log.append(.{ .session = session, .event = .{ .user_request = .{ .text = "second" } } });
        length = try log.file.length(io);
        try log.file.writePositionalAll(io, "X", middle + 35);
    }
    try std.testing.expectError(error.CorruptLog, Log.openSession(allocator, io, tmp.dir, "sess-corrupt"));
    const file = try tmp.dir.openFile(io, ".simplex/sessions/sess-corrupt.jsonl", .{});
    defer file.close(io);
    try std.testing.expectEqual(length, try file.length(io));
}

test "a second writer on the same session file is rejected while concurrent sibling sessions succeed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer_a = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "model-a" });
    defer writer_a.close();
    var writer_b = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "model-b" });
    defer writer_b.close();

    try std.testing.expect(!std.mem.eql(u8, writer_a.currentSessionId(), writer_b.currentSessionId()));
    try std.testing.expect(std.mem.order(u8, writer_a.currentSessionId(), writer_b.currentSessionId()) == .lt);

    try std.testing.expectError(error.WouldBlock, Log.openSession(allocator, io, tmp.dir, writer_a.currentSessionId()));

    const req_a = try writer_a.append(.{ .user_request = .{ .text = "from pane A" } });
    const reply_a = try writer_a.append(.{ .model_reply = .{ .model = "model-a", .kind = .tool_calls, .text = "", .request = req_a } });
    const exec_a = try writer_a.append(.{ .execution = .{ .reply = reply_a } });
    _ = try writer_a.append(.{ .bash_call = .{ .execution = exec_a, .command = "sleep 10" } });

    const peer_unknown = try writer_b.unknownBashCalls(allocator);
    defer {
        for (peer_unknown) |item| item.deinit(allocator);
        allocator.free(peer_unknown);
    }
    try std.testing.expectEqual(@as(usize, 0), peer_unknown.len);

    var ro_a = try Log.openReadOnly(allocator, io, tmp.dir, writer_a.currentSessionId());
    defer ro_a.close();
    const a_offsets = try ro_a.offsets(allocator, null);
    defer allocator.free(a_offsets);
    try std.testing.expectEqual(@as(usize, 5), a_offsets.len);
}

test "failed flush does not acknowledge an append or allow the writer to continue" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log = try Log.openSession(allocator, io, tmp.dir, "sess-flush");
    defer log.close();
    const session = try log.startSession();
    var vtable = io.vtable.*;
    vtable.fileSync = AppendFault.sync;
    log.io = .{ .userdata = io.userdata, .vtable = &vtable };
    defer log.io = io;
    try std.testing.expectError(error.InputOutput, log.append(.{ .session = session, .event = .{ .user_request = .{ .text = "not acknowledged" } } }));
    try std.testing.expectError(error.NeedsRecovery, log.startSession());
    const acknowledged = try log.offsets(allocator, null);
    defer allocator.free(acknowledged);
    try std.testing.expectEqualSlices(Offset, &.{session}, acknowledged);
}

test "records UUIDv7 session files, timestamps, monotonic seq, workspace git metadata, and rotates file on startNewSession" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/feature-recall\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/refs/heads/feature-recall", .data = "0123456789abcdef0123456789abcdef01234567\n" });

    var first_sid_copy: [36]u8 = undefined;
    var second_sid_copy: [36]u8 = undefined;
    var req_off: Offset = 0;
    var reply_off: Offset = 0;
    var call_off: Offset = 0;
    var result_off: Offset = 0;
    {
        var writer = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .provider = "chatgpt",
            .model = "gpt-6.2-sol",
            .effort = "high",
        });
        defer writer.close();

        const sid = writer.currentSessionId();
        try std.testing.expectEqual(@as(usize, 36), sid.len);
        try std.testing.expectEqual(@as(u8, '-'), sid[8]);
        try std.testing.expectEqual(@as(u8, '7'), sid[14]);
        @memcpy(&first_sid_copy, sid);

        req_off = try writer.append(.{ .user_request = .{ .text = "check tests", .source = .prompt } });
        reply_off = try writer.append(.{ .model_reply = .{
            .model = "gpt-6.2-sol",
            .kind = .tool_calls,
            .text = "",
            .request = req_off,
            .reasoning = "Need to run tests first.",
            .reasoning_effort = "high",
            .usage = .{ .prompt_tokens = 120, .completion_tokens = 18, .reasoning_tokens = 42 },
            .elapsed_ms = 210,
            .final = false,
        } });
        const exec_off = try writer.append(.{ .execution = .{ .reply = reply_off } });
        call_off = try writer.append(.{ .bash_call = .{
            .execution = exec_off,
            .command = "zig test src/main.zig",
            .call_id = "call_abc",
            .reasoning = "zig test to verify unit suite",
            .cwd = writer.cwd,
        } });
        result_off = try writer.append(.{ .bash_result = .{
            .call = call_off,
            .exit_code = 0,
            .stdout = "All tests passed.\n",
            .stderr = "",
            .stdout_bytes = 18,
            .stderr_bytes = 0,
            .elapsed_ms = 345,
        } });
        const recall_off = try writer.append(.{ .recall_call = .{
            .execution = exec_off,
            .query = "unit suite",
            .limit = 5,
        } });
        _ = try writer.append(.{ .recall_result = .{
            .call = recall_off,
            .mode = .lexical,
            .hit_offsets = &.{result_off},
            .elapsed_ms = 2,
        } });
        _ = try writer.append(.{ .park_event = .{
            .execution = exec_off,
            .action = .add,
            .item_id = 1,
            .message = "check docs next",
            .remaining_count = 1,
        } });

        const next_off = try writer.startNewSession(.{
            .provider = "chatgpt",
            .model = "gpt-6.2-sol",
            .effort = "medium",
        });
        try std.testing.expectEqual(@as(Offset, 0), next_off);
        @memcpy(&second_sid_copy, writer.currentSessionId());
        try std.testing.expect(!std.mem.eql(u8, &first_sid_copy, &second_sid_copy));
        try std.testing.expect(std.mem.order(u8, &first_sid_copy, &second_sid_copy) == .lt);
    }

    const session_ids = try listSessionIds(allocator, io, tmp.dir);
    defer {
        for (session_ids) |id| allocator.free(id);
        allocator.free(session_ids);
    }
    try std.testing.expectEqual(@as(usize, 2), session_ids.len);
    try std.testing.expectEqualStrings(&first_sid_copy, session_ids[0]);
    try std.testing.expectEqualStrings(&second_sid_copy, session_ids[1]);

    var reopened = try Log.openSession(allocator, io, tmp.dir, &first_sid_copy);
    defer reopened.close();

    const snap = try reopened.entriesSnapshot(allocator);
    defer allocator.free(snap);
    try std.testing.expectEqual(@as(usize, 9), snap.len);
    for (snap, 0..) |entry, idx| {
        try std.testing.expectEqual(@as(u64, idx), entry.seq);
        try std.testing.expect(entry.timestamp_ms > 0);
        try std.testing.expect(entry.payload_crc32 != 0);
    }
    try std.testing.expectEqual(req_off, snap[1].turn_id.?);
    try std.testing.expectEqual(req_off, snap[2].parent.?);
    try std.testing.expectEqual(req_off, snap[2].turn_id.?);
    try std.testing.expectEqual(req_off, snap[5].turn_id.?);
    try std.testing.expectEqual(req_off, snap[7].turn_id.?);
    try std.testing.expectEqual(req_off, snap[8].turn_id.?);

    const start_rec = try reopened.read(allocator, 0);
    defer start_rec.deinit();
    try std.testing.expectEqualStrings(&first_sid_copy, start_rec.value.session_id);
    try std.testing.expectEqualStrings("chatgpt", start_rec.value.event.session_start.provider);
    try std.testing.expectEqualStrings("gpt-6.2-sol", start_rec.value.event.session_start.model);
    try std.testing.expectEqualStrings("high", start_rec.value.event.session_start.effort.?);
    try std.testing.expectEqualStrings("feature-recall", start_rec.value.event.session_start.git_branch.?);
    try std.testing.expectEqualStrings("0123456789ab", start_rec.value.event.session_start.git_head.?);
    try std.testing.expect(start_rec.value.event.session_start.cwd.len > 0);

    const reply_rec = try reopened.read(allocator, reply_off);
    defer reply_rec.deinit();
    try std.testing.expectEqualStrings(&first_sid_copy, reply_rec.value.session_id);
    try std.testing.expectEqual(req_off, reply_rec.value.event.model_reply.request.?);
    try std.testing.expectEqualStrings("Need to run tests first.", reply_rec.value.event.model_reply.reasoning.?);
    try std.testing.expectEqual(@as(u64, 42), reply_rec.value.event.model_reply.usage.?.reasoning_tokens.?);
    try std.testing.expect(!reply_rec.value.event.model_reply.final);

    const call_rec = try reopened.read(allocator, call_off);
    defer call_rec.deinit();
    try std.testing.expectEqualStrings("call_abc", call_rec.value.event.bash_call.call_id);
    try std.testing.expectEqualStrings("zig test to verify unit suite", call_rec.value.event.bash_call.reasoning.?);

    const res_rec = try reopened.read(allocator, result_off);
    defer res_rec.deinit();
    try std.testing.expectEqual(@as(u64, 345), res_rec.value.event.bash_result.elapsed_ms);
    try std.testing.expectEqual(@as(u64, 18), res_rec.value.event.bash_result.stdout_bytes.?);
    try std.testing.expectEqual(req_off, res_rec.value.turn_id.?);
    try std.testing.expectEqual(schema_version, res_rec.value.schema_version);
}

test "blob store deduplicates by sha256 and rejects path traversal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "line 1\n\x00\xffline 2\n";
    const path1 = try writeBlob(allocator, io, tmp.dir, payload);
    defer allocator.free(path1);
    const path2 = try writeBlob(allocator, io, tmp.dir, payload);
    defer allocator.free(path2);
    try std.testing.expectEqualStrings(path1, path2);
    try std.testing.expect(isValidBlobPath(path1));

    const roundtrip = try readBlob(allocator, io, tmp.dir, path1, null);
    defer allocator.free(roundtrip);
    try std.testing.expectEqualStrings(payload, roundtrip);

    try std.testing.expectError(error.InvalidBlobPath, readBlob(allocator, io, tmp.dir, ".simplex/blobs/../../etc/passwd", null));
    try std.testing.expectError(error.InvalidBlobPath, readBlob(allocator, io, tmp.dir, "/etc/passwd", null));
}

test "sweeps journal recovery across every final bash_result cut point before terminating newline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var expected: [6]Offset = undefined;
    var pre_result_len: u64 = 0;
    {
        var log = try Log.openSession(allocator, io, tmp.dir, "sess-sweep-src");
        defer log.close();
        expected[0] = try log.startSession();
        expected[1] = try log.append(.{ .session = expected[0], .event = .{ .user_request = .{ .text = "run check" } } });
        expected[2] = try log.append(.{ .session = expected[0], .event = .{ .model_reply = .{
            .model = "scripted",
            .kind = .tool_calls,
            .text = "",
            .request = expected[1],
        } } });
        expected[3] = try log.append(.{ .session = expected[0], .event = .{ .execution = .{ .reply = expected[2] } } });
        expected[4] = try log.append(.{ .session = expected[0], .event = .{ .bash_call = .{
            .execution = expected[3],
            .command = "echo ok",
        } } });
        pre_result_len = try log.file.length(io);
        expected[5] = try log.append(.{ .session = expected[0], .event = .{ .bash_result = .{
            .call = expected[4],
            .exit_code = 0,
            .stdout = "line 1\n日本語 \"quoted\"\n",
            .stderr = "",
        } } });
    }

    const full_bytes = try tmp.dir.readFileAlloc(io, ".simplex/sessions/sess-sweep-src.jsonl", allocator, .limited(64 * 1024));
    defer allocator.free(full_bytes);
    try std.testing.expect(full_bytes.len > pre_result_len + 1);
    try std.testing.expectEqual(@as(u8, '\n'), full_bytes[full_bytes.len - 1]);

    {
        try tmp.dir.writeFile(io, .{ .sub_path = ".simplex/sessions/sess-control.jsonl", .data = full_bytes });
        var control = try Log.openSession(allocator, io, tmp.dir, "sess-control");
        defer control.close();
        const control_offsets = try control.offsets(allocator, expected[0]);
        defer allocator.free(control_offsets);
        try std.testing.expectEqualSlices(Offset, &expected, control_offsets);
        const control_unknown = try control.unknownBashCalls(allocator);
        defer allocator.free(control_unknown);
        try std.testing.expectEqual(@as(usize, 0), control_unknown.len);
    }

    var cut: usize = @intCast(pre_result_len + 1);
    while (cut < full_bytes.len) : (cut += 1) {
        try tmp.dir.writeFile(io, .{ .sub_path = ".simplex/sessions/sess-cut.jsonl", .data = full_bytes[0..cut] });
        var reopened = try Log.openSession(allocator, io, tmp.dir, "sess-cut");
        defer reopened.close();

        const offsets = try reopened.offsets(allocator, expected[0]);
        defer allocator.free(offsets);
        try std.testing.expectEqualSlices(Offset, expected[0..5], offsets);

        const unknown = try reopened.unknownBashCalls(allocator);
        defer allocator.free(unknown);
        try std.testing.expectEqualSlices(Offset, &.{expected[4]}, unknown);
        try std.testing.expectEqual(pre_result_len, try reopened.file.length(io));
    }
}

test "unresolved mcp_call surfaces on reopen and resolves once linked mcp_result is appended" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var mcp_call_off: Offset = 0;
    {
        var log = try Log.openSession(allocator, io, tmp.dir, "mcp-sess");
        defer log.close();
        const sess = try log.append(.{ .session = 0, .event = .{ .session_start = .{} } });
        const req = try log.append(.{ .session = sess, .event = .{ .user_request = .{ .text = "query db" } } });
        const rep = try log.append(.{ .session = sess, .event = .{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "mcp.call('pg','q',{})", .request = req } } });
        const exec = try log.append(.{ .session = sess, .event = .{ .execution = .{ .reply = rep } } });
        mcp_call_off = try log.append(.{ .session = sess, .event = .{ .mcp_call = .{
            .execution = exec,
            .server = "pg",
            .tool = "query",
            .arguments_json = "{\"sql\":\"SELECT 1\"}",
        } } });
    }

    const unresolved = try workspaceUnknownMcpCalls(allocator, io, tmp.dir, null);
    defer {
        for (unresolved) |u| u.deinit(allocator);
        allocator.free(unresolved);
    }
    try std.testing.expectEqual(@as(usize, 1), unresolved.len);
    try std.testing.expectEqual(mcp_call_off, unresolved[0].offset);
    try std.testing.expectEqualStrings("pg", unresolved[0].server);
    try std.testing.expectEqualStrings("query", unresolved[0].tool);

    {
        var log = try Log.openSession(allocator, io, tmp.dir, "mcp-sess");
        defer log.close();
        _ = try log.append(.{ .session = 0, .event = .{ .mcp_result = .{
            .call = mcp_call_off,
            .ok = true,
            .text = "rows: 1",
            .text_bytes = 7,
            .elapsed_ms = 12,
        } } });
    }

    const resolved = try workspaceUnknownMcpCalls(allocator, io, tmp.dir, null);
    defer {
        for (resolved) |u| u.deinit(allocator);
        allocator.free(resolved);
    }
    try std.testing.expectEqual(@as(usize, 0), resolved.len);
}

test "openLazyWithMeta mints session id and fork lineage only on first append" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var unused = try SessionWriter.openLazyWithMeta(allocator, io, tmp.dir, .{
            .provider = "openai",
            .model = "stub",
            .forked_from = "01900000-0000-7000-8000-000000000001",
        });
        defer unused.close();

        try std.testing.expect(!unused.isMaterialized());
        try std.testing.expectEqualStrings("", unused.currentSessionId());
        try std.testing.expectEqualStrings("01900000-0000-7000-8000-000000000001", unused.forkParentSessionId().?);

        const ids_before = try listSessionIds(allocator, io, tmp.dir);
        defer {
            for (ids_before) |id| allocator.free(id);
            allocator.free(ids_before);
        }
        try std.testing.expectEqual(@as(usize, 0), ids_before.len);
    }

    const ids_after_close = try listSessionIds(allocator, io, tmp.dir);
    defer {
        for (ids_after_close) |id| allocator.free(id);
        allocator.free(ids_after_close);
    }
    try std.testing.expectEqual(@as(usize, 0), ids_after_close.len);

    var writer = try SessionWriter.openLazyWithMeta(allocator, io, tmp.dir, .{
        .provider = "openai",
        .model = "stub",
        .forked_from = "01900000-0000-7000-8000-000000000001",
    });
    defer writer.close();

    _ = try writer.append(.{ .user_request = .{ .text = "first forked prompt" } });
    try std.testing.expect(writer.isMaterialized());
    try std.testing.expect(writer.currentSessionId().len > 0);

    const start_rec = try writer.readRecord(allocator, writer.session);
    defer start_rec.deinit();
    try std.testing.expectEqualStrings("01900000-0000-7000-8000-000000000001", start_rec.value.event.session_start.forked_from.?);
}

test "loadLatestSessionFork follows fork chains without importing empty or advisory wake sessions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var root = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = "01900000-0000-7000-8000-000000000010",
            .model = "stub",
        });
        defer root.close();
        const req1 = try root.append(.{ .user_request = .{ .text = "first root question" } });
        _ = try root.append(.{ .model_reply = .{
            .model = "stub",
            .kind = .codemode,
            .text = "intermediate narration",
            .request = req1,
        } });
        _ = try root.append(.{ .model_reply = .{
            .model = "stub",
            .kind = .answer,
            .text = "first root answer",
            .request = req1,
            .final = true,
        } });
    }

    {
        var child = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = "01900000-0000-7000-8000-000000000020",
            .forked_from = "01900000-0000-7000-8000-000000000010",
            .model = "stub",
        });
        defer child.close();
        const req2 = try child.append(.{ .user_request = .{ .text = "follow up in fork" } });
        _ = try child.append(.{ .model_reply = .{
            .model = "stub",
            .kind = .answer,
            .text = "fork answer",
            .request = req2,
            .final = true,
        } });
    }

    {
        var wake = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = "01900000-0000-7000-8000-000000000025",
        });
        defer wake.close();
        const request = try wake.appendUserRequestWithLineage(allocator, "Advisory only", .scheduled_wake, &.{}, .{
            .delegation_id = "dlg_3",
            .lineage_root_id = "dlg_1",
        });
        _ = try wake.append(.{ .model_reply = .{
            .model = "stub",
            .kind = .answer,
            .text = "Scheduled answer",
            .request = request,
            .final = true,
        } });
    }

    {
        var empty_newer = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = "01900000-0000-7000-8000-000000000030",
            .model = "stub",
        });
        defer empty_newer.close();
    }

    const snap = (try loadLatestSessionFork(allocator, io, tmp.dir)).?;
    defer snap.deinit(allocator);

    try std.testing.expectEqualStrings("01900000-0000-7000-8000-000000000020", snap.parent_session_id);
    try std.testing.expectEqual(@as(usize, 4), snap.entries.len);
    try std.testing.expectEqualStrings("first root question", snap.entries[0].user);
    try std.testing.expectEqualStrings("first root answer", snap.entries[1].assistant);
    try std.testing.expectEqualStrings("follow up in fork", snap.entries[2].user);
    try std.testing.expectEqualStrings("fork answer", snap.entries[3].assistant);
}
