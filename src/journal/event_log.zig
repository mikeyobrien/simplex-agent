const image = @import("../image.zig");
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Sha256 = std.crypto.hash.sha2.Sha256;
const DelegationQueued = @import("../assistant/queued.zig").Queued;
const record_codec = @import("record_codec.zig");
const fork = @import("fork.zig");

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

pub const HookTrigger = enum {
    before_turn,
    before_bash,
    before_write,
    before_mcp,
    before_turn_end,
    turn_done,
    delegation_ready,
    delegation_failed,
    needs_you,

    pub fn parse(text: []const u8) ?HookTrigger {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "before_turn")) return .before_turn;
        if (std.ascii.eqlIgnoreCase(trimmed, "before_bash")) return .before_bash;
        if (std.ascii.eqlIgnoreCase(trimmed, "before_write")) return .before_write;
        if (std.ascii.eqlIgnoreCase(trimmed, "before_mcp")) return .before_mcp;
        if (std.ascii.eqlIgnoreCase(trimmed, "before_turn_end")) return .before_turn_end;
        if (std.ascii.eqlIgnoreCase(trimmed, "turn_done")) return .turn_done;
        if (std.ascii.eqlIgnoreCase(trimmed, "delegation_ready")) return .delegation_ready;
        if (std.ascii.eqlIgnoreCase(trimmed, "delegation_failed")) return .delegation_failed;
        if (std.ascii.eqlIgnoreCase(trimmed, "needs_you")) return .needs_you;
        return null;
    }

    pub fn isGate(self: HookTrigger) bool {
        return switch (self) {
            .before_turn, .before_bash, .before_write, .before_mcp, .before_turn_end => true,
            .turn_done, .delegation_ready, .delegation_failed, .needs_you => false,
        };
    }

    pub fn isNotification(self: HookTrigger) bool {
        return !self.isGate();
    }
};

pub const HookOutcome = enum {
    allowed,
    denied,
    notified,
    capped,
    timed_out,
    failed,
};

pub const HookEvent = struct {
    execution: ?Offset = null,
    request: ?Offset = null,
    trigger: HookTrigger,
    outcome: HookOutcome,
    name: ?[]const u8 = null,
    argv0: []const u8 = "",
    exit_code: ?i32 = null,
    http_status: ?u16 = null,
    reason: ?[]const u8 = null,
    job_id: ?[]const u8 = null,
    elapsed_ms: u64 = 0,
};

pub const HandbackKey = struct { id: []const u8, rev: u64 };

pub const Event = union(enum) {
    session_start: SessionStart,
    external_trigger_goal: struct { text: []const u8 },
    handback_report: struct { text: []const u8, keys: []const HandbackKey },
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
        fork_text: ?[]const u8 = null,
        handback_keys: []const HandbackKey = &.{},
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
    hook_event: HookEvent,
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
        try ids.ensureUnusedCapacity(allocator, 1);
        ids.appendAssumeCapacity(try allocator.dupe(u8, stem));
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

fn hasNonStartRecords(session_log: *const Log) bool {
    for (session_log.entries.items) |entry| {
        if (entry.kind != .session_start) return true;
    }
    return false;
}

fn appendUnknownBashCallsFromLog(
    allocator: Allocator,
    results: *std.ArrayList(UnknownBashCall),
    sid: []const u8,
    session_log: *const Log,
) !void {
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

fn appendUnknownMcpCallsFromLog(
    allocator: Allocator,
    results: *std.ArrayList(UnknownMcpCall),
    sid: []const u8,
    session_log: *const Log,
) !void {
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
        try appendUnknownBashCallsFromLog(allocator, &results, sid, &session_log);
    }

    return results.toOwnedSlice(allocator);
}

pub fn workspaceRecentUnknownBashCalls(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    skip_session_id: ?[]const u8,
    forked_from: ?[]const u8,
) ![]UnknownBashCall {
    const ids = try listSessionIds(allocator, io, workspace);
    defer freeSessionIds(allocator, ids);

    var results: std.ArrayList(UnknownBashCall) = .empty;
    errdefer {
        for (results.items) |item| item.deinit(allocator);
        results.deinit(allocator);
    }

    if (forked_from) |parent| {
        for (ids) |sid| {
            if (skip_session_id) |skip| {
                if (std.mem.eql(u8, sid, skip)) continue;
            }
            if (std.mem.order(u8, sid, parent) == .lt) continue;
            var session_log = Log.openSharedReadOnly(allocator, io, workspace, sid) catch |err| switch (err) {
                error.WouldBlock, error.FileNotFound => continue,
                else => return err,
            };
            defer session_log.close();
            try appendUnknownBashCallsFromLog(allocator, &results, sid, &session_log);
        }
        return results.toOwnedSlice(allocator);
    }

    var idx = ids.len;
    while (idx > 0) {
        idx -= 1;
        const sid = ids[idx];
        if (skip_session_id) |skip| {
            if (std.mem.eql(u8, sid, skip)) continue;
        }
        var session_log = Log.openSharedReadOnly(allocator, io, workspace, sid) catch |err| switch (err) {
            error.WouldBlock, error.FileNotFound => continue,
            else => return err,
        };
        defer session_log.close();
        if (!hasNonStartRecords(&session_log)) continue;
        try appendUnknownBashCallsFromLog(allocator, &results, sid, &session_log);
        break;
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
        try appendUnknownMcpCallsFromLog(allocator, &results, sid, &session_log);
    }

    return results.toOwnedSlice(allocator);
}

pub fn workspaceRecentUnknownMcpCalls(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    skip_session_id: ?[]const u8,
    forked_from: ?[]const u8,
) ![]UnknownMcpCall {
    const ids = try listSessionIds(allocator, io, workspace);
    defer freeSessionIds(allocator, ids);

    var results: std.ArrayList(UnknownMcpCall) = .empty;
    errdefer {
        for (results.items) |item| item.deinit(allocator);
        results.deinit(allocator);
    }

    if (forked_from) |parent| {
        for (ids) |sid| {
            if (skip_session_id) |skip| {
                if (std.mem.eql(u8, sid, skip)) continue;
            }
            if (std.mem.order(u8, sid, parent) == .lt) continue;
            var session_log = Log.openSharedReadOnly(allocator, io, workspace, sid) catch |err| switch (err) {
                error.WouldBlock, error.FileNotFound => continue,
                else => return err,
            };
            defer session_log.close();
            try appendUnknownMcpCallsFromLog(allocator, &results, sid, &session_log);
        }
        return results.toOwnedSlice(allocator);
    }

    var idx = ids.len;
    while (idx > 0) {
        idx -= 1;
        const sid = ids[idx];
        if (skip_session_id) |skip| {
            if (std.mem.eql(u8, sid, skip)) continue;
        }
        var session_log = Log.openSharedReadOnly(allocator, io, workspace, sid) catch |err| switch (err) {
            error.WouldBlock, error.FileNotFound => continue,
            else => return err,
        };
        defer session_log.close();
        if (!hasNonStartRecords(&session_log)) continue;
        try appendUnknownMcpCallsFromLog(allocator, &results, sid, &session_log);
        break;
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
            fn record(context: @TypeOf(ctx), line: record_codec.ScannedLine, value: Record) anyerror!void {
                try onRecord(context, line.offset, value);
            }
        };
        const len = try file.length(io);
        try record_codec.scanFileRecords(Record, allocator, io, file, len, read_buf, line_arena, ctx, Forward.record);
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

        const serialized = try record_codec.encodeLine(self.allocator, stamped);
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
        return record_codec.decodeVerifiedRecord(Record, allocator, line, entry.payload_crc32);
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
        external_trigger_goal: struct {},
        handback_report: struct {},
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
        hook_event: struct {
            execution: ?Offset = null,
            request: ?Offset = null,
        },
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

        const initial_buf_cap: usize = @intCast(@min(len, record_codec.read_chunk_size));

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        try buf.ensureTotalCapacityPrecise(self.allocator, initial_buf_cap);

        const est_entries: usize = @max(16, @as(usize, @intCast(@min(len / 200, 4096))));
        try self.entries.ensureTotalCapacityPrecise(self.allocator, est_entries);

        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();

        try record_codec.scanFileRecords(RecoveryRecord, self.allocator, self.io, self.file, len, &buf, &scratch_arena, self, recoverRecord);

        if (self.end != len and !self.read_only) {
            try self.file.setLength(self.io, self.end);
        }
    }

    fn recoverRecord(self: *Log, line: record_codec.ScannedLine, rec: RecoveryRecord) anyerror!void {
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
            .handback_report, .external_trigger_goal => return .{},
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
            .hook_event => |e| if (e.execution) |exec_off|
                .{ exec_off, .execution, false }
            else if (e.request) |req_off|
                .{ req_off, .user_request, false }
            else
                return .{ .turn_id = record.turn_id },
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

pub const ForkedEntry = fork.ForkedEntry;
pub const ForkSnapshot = fork.ForkSnapshot;
pub const loadLatestSessionFork = fork.loadLatestSessionFork;

pub const HandbackReceipt = struct {
    session_id: []const u8,
    offset: Offset,
    text: []const u8,
    keys: []const HandbackKey,
    superseded: bool = false,

    pub fn deinit(self: HandbackReceipt, allocator: Allocator) void {
        for (self.keys) |key| allocator.free(key.id);
        allocator.free(self.keys);
        allocator.free(self.text);
        allocator.free(self.session_id);
    }
};

pub fn loadHandbackReceipts(allocator: Allocator, io: Io, storage: Dir, store: anytype) ![]HandbackReceipt {
    if (!store.hasReportReceiptsToRestore()) return &.{};
    const ids = try listSessionIds(allocator, io, storage);
    defer freeSessionIds(allocator, ids);
    if (ids.len == 0) return &.{};
    const sessions = try Log.openSessionsDirReadOnly(io, storage);
    defer sessions.close(io);
    const Scan = struct {
        allocator: Allocator,
        store: @TypeOf(store),
        receipts: std.ArrayList(HandbackReceipt) = .empty,
        seen: std.ArrayList(HandbackKey) = .empty,
        forked_parents: std.ArrayList([]u8) = .empty,
        session_id: []const u8 = "",
        session_receipt_start: usize = 0,

        fn markSessionReceiptsSuperseded(self: *@This()) void {
            for (self.receipts.items[self.session_receipt_start..]) |*receipt| {
                receipt.superseded = true;
            }
        }

        fn recordForkedParent(self: *@This(), parent: []const u8) !void {
            if (!isValidSessionId(parent)) return;
            for (self.forked_parents.items) |existing| {
                if (std.mem.eql(u8, existing, parent)) return;
            }
            try self.forked_parents.ensureUnusedCapacity(self.allocator, 1);
            self.forked_parents.appendAssumeCapacity(try self.allocator.dupe(u8, parent));
        }

        fn onRecord(self: *@This(), offset: Offset, record: Record) !void {
            switch (record.event) {
                .session_start => |meta| {
                    if (meta.forked_from) |parent| try self.recordForkedParent(parent);
                    return;
                },
                .user_request => |req| {
                    if (req.source != .scheduled_wake and
                        (std.mem.trim(u8, req.text, " \t\r\n").len > 0 or req.images.len != 0))
                    {
                        self.markSessionReceiptsSuperseded();
                    }
                    return;
                },
                .external_trigger_goal => {
                    self.markSessionReceiptsSuperseded();
                    return;
                },
                else => {},
            }
            const report: struct { []const u8, []const HandbackKey } = switch (record.event) {
                .model_reply => |reply| .{ reply.fork_text orelse reply.text, reply.handback_keys },
                .handback_report => |report| .{ report.text, report.keys },
                else => return,
            };
            if (report[1].len == 0 or std.mem.trim(u8, report[0], " \t\r\n").len == 0) return;
            var keys: std.ArrayList(HandbackKey) = .empty;
            defer {
                for (keys.items) |key| self.allocator.free(key.id);
                keys.deinit(self.allocator);
            }
            for (report[1]) |key| {
                if (!self.store.shouldRestoreReportReceipt(key.id, key.rev)) continue;
                for (self.seen.items) |seen| {
                    if (seen.rev == key.rev and std.mem.eql(u8, seen.id, key.id)) break;
                } else {
                    try self.seen.ensureUnusedCapacity(self.allocator, 1);
                    try keys.ensureUnusedCapacity(self.allocator, 1);
                    const copy: HandbackKey = .{ .id = try self.allocator.dupe(u8, key.id), .rev = key.rev };
                    keys.appendAssumeCapacity(copy);
                    self.seen.appendAssumeCapacity(copy);
                }
            }
            if (keys.items.len == 0) return;
            try self.receipts.ensureUnusedCapacity(self.allocator, 1);
            const text = try self.allocator.dupe(u8, report[0]);
            errdefer self.allocator.free(text);
            const sid = try self.allocator.dupe(u8, self.session_id);
            errdefer self.allocator.free(sid);
            self.receipts.appendAssumeCapacity(.{ .session_id = sid, .offset = offset, .text = text, .keys = try keys.toOwnedSlice(self.allocator) });
        }
    };
    var scan: Scan = .{ .allocator = allocator, .store = store };
    defer {
        scan.seen.deinit(allocator);
        for (scan.forked_parents.items) |parent| allocator.free(parent);
        scan.forked_parents.deinit(allocator);
    }
    errdefer {
        for (scan.receipts.items) |receipt| receipt.deinit(allocator);
        scan.receipts.deinit(allocator);
    }
    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for (ids) |id| {
        scan.session_id = id;
        scan.session_receipt_start = scan.receipts.items.len;
        try Log.scanSessionFile(allocator, io, sessions, id, &read_buf, &arena, &scan, Scan.onRecord);
    }
    for (scan.receipts.items) |*receipt| {
        if (receipt.superseded) continue;
        for (scan.forked_parents.items) |parent| {
            if (std.mem.eql(u8, parent, receipt.session_id)) {
                receipt.superseded = true;
                break;
            }
        }
    }
    return scan.receipts.toOwnedSlice(allocator);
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

    pub fn currentSessionId(self: *SessionWriter) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.log) |l| return l.session_id;
        return "";
    }

    pub fn sessionFilePath(self: *SessionWriter, allocator: Allocator) error{OutOfMemory}![]u8 {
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
        return workspaceRecentUnknownBashCalls(allocator, self.io, self.workspace, exclude, self.pending_meta.forked_from);
    }

    pub fn unknownMcpCalls(self: *SessionWriter, allocator: Allocator) ![]UnknownMcpCall {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const exclude: ?[]const u8 = if (self.log) |l| l.session_id else null;
        return workspaceRecentUnknownMcpCalls(allocator, self.io, self.workspace, exclude, self.pending_meta.forked_from);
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

test "hook_event records round-trip on reopen and legacy journals without hook_event still replay cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session_id_buf: [64]u8 = undefined;
    var session_id_len: usize = 0;
    var exec_off: Offset = 0;
    var req_off: Offset = 0;
    var hook_bash_off: Offset = 0;
    var hook_turn_off: Offset = 0;
    var hook_needs_off: Offset = 0;

    {
        var writer = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = "01900000-0000-7000-8000-000000000101",
            .model = "stub",
        });
        defer writer.close();
        const sid = writer.currentSessionId();
        @memcpy(session_id_buf[0..sid.len], sid);
        session_id_len = sid.len;

        req_off = try writer.append(.{ .user_request = .{ .text = "run build" } });
        const reply_off = try writer.append(.{ .model_reply = .{
            .model = "stub",
            .kind = .codemode,
            .text = "",
            .request = req_off,
        } });
        exec_off = try writer.append(.{ .execution = .{ .reply = reply_off } });
        hook_bash_off = try writer.append(.{ .hook_event = .{
            .execution = exec_off,
            .trigger = .before_bash,
            .outcome = .denied,
            .argv0 = "/usr/local/bin/policy",
            .exit_code = 0,
            .reason = "blocked dangerous command",
            .elapsed_ms = 12,
        } });
        _ = try writer.append(.{ .execution_result = .{
            .execution = exec_off,
            .value = "denied",
            .failed = true,
        } });
        _ = try writer.append(.{ .turn_end = .{
            .request = req_off,
            .outcome = .completed,
            .elapsed_ms = 50,
            .model_calls = 1,
        } });
        hook_turn_off = try writer.append(.{ .hook_event = .{
            .request = req_off,
            .trigger = .turn_done,
            .outcome = .notified,
            .argv0 = "/usr/local/bin/notify",
            .exit_code = 0,
            .elapsed_ms = 8,
        } });
        hook_needs_off = try writer.append(.{ .hook_event = .{
            .trigger = .needs_you,
            .outcome = .timed_out,
            .argv0 = "/usr/local/bin/alert",
            .reason = "hook timed out after 5000ms",
            .job_id = "dlg_42",
            .elapsed_ms = 5000,
        } });
    }

    var reopened = try Log.openReadOnly(allocator, io, tmp.dir, session_id_buf[0..session_id_len]);
    defer reopened.close();

    var found_bash: usize = 0;
    var found_turn: usize = 0;
    var found_needs: usize = 0;
    for (reopened.entries.items) |entry| {
        if (entry.kind != .hook_event) continue;
        const parsed = try reopened.read(allocator, entry.offset);
        defer parsed.deinit();
        const ev = parsed.value.event.hook_event;
        if (entry.offset == hook_bash_off) {
            found_bash += 1;
            try std.testing.expectEqual(HookTrigger.before_bash, ev.trigger);
            try std.testing.expectEqual(HookOutcome.denied, ev.outcome);
            try std.testing.expectEqual(exec_off, ev.execution.?);
            try std.testing.expectEqual(exec_off, entry.parent.?);
            try std.testing.expectEqual(req_off, entry.turn_id.?);
            try std.testing.expectEqualStrings("/usr/local/bin/policy", ev.argv0);
            try std.testing.expectEqual(@as(?i32, 0), ev.exit_code);
            try std.testing.expectEqualStrings("blocked dangerous command", ev.reason.?);
            try std.testing.expectEqual(@as(u64, 12), ev.elapsed_ms);
        } else if (entry.offset == hook_turn_off) {
            found_turn += 1;
            try std.testing.expectEqual(HookTrigger.turn_done, ev.trigger);
            try std.testing.expectEqual(HookOutcome.notified, ev.outcome);
            try std.testing.expectEqual(req_off, ev.request.?);
            try std.testing.expectEqual(req_off, entry.parent.?);
        } else if (entry.offset == hook_needs_off) {
            found_needs += 1;
            try std.testing.expectEqual(HookTrigger.needs_you, ev.trigger);
            try std.testing.expectEqual(HookOutcome.timed_out, ev.outcome);
            try std.testing.expect(entry.parent == null);
            try std.testing.expectEqualStrings("dlg_42", ev.job_id.?);
            try std.testing.expectEqualStrings("hook timed out after 5000ms", ev.reason.?);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), found_bash);
    try std.testing.expectEqual(@as(usize, 1), found_turn);
    try std.testing.expectEqual(@as(usize, 1), found_needs);

    {
        var legacy = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = "01900000-0000-7000-8000-000000000102",
            .model = "stub",
        });
        defer legacy.close();
        const r = try legacy.append(.{ .user_request = .{ .text = "legacy hello" } });
        _ = try legacy.append(.{ .model_reply = .{
            .model = "stub",
            .kind = .answer,
            .text = "legacy world",
            .request = r,
            .final = true,
        } });
        _ = try legacy.append(.{ .turn_end = .{
            .request = r,
            .outcome = .completed,
            .elapsed_ms = 10,
            .model_calls = 1,
        } });
    }

    var legacy_reopened = try Log.openReadOnly(allocator, io, tmp.dir, "01900000-0000-7000-8000-000000000102");
    defer legacy_reopened.close();
    try std.testing.expectEqual(@as(usize, 4), legacy_reopened.entries.items.len);
    const snap = (try loadLatestSessionFork(allocator, io, tmp.dir)).?;
    defer snap.deinit(allocator);
    try std.testing.expectEqualStrings("01900000-0000-7000-8000-000000000102", snap.parent_session_id);
    try std.testing.expectEqualStrings("legacy hello", snap.entries[0].user);
    try std.testing.expectEqualStrings("legacy world", snap.entries[1].assistant);
}

test "SessionWriter unknownBashCalls and unknownMcpCalls scope to forked parent and newer sessions without replaying ancient crashes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const s1_id = "01900000-0000-7000-8000-000000000201";
    const s2_id = "01900000-0000-7000-8000-000000000202";
    const s4_id = "01900000-0000-7000-8000-000000000204";

    {
        var s1 = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .session_id = s1_id, .model = "stub" });
        defer s1.close();
        const req = try s1.append(.{ .user_request = .{ .text = "old crashed turn" } });
        const rep = try s1.append(.{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "run()", .request = req } });
        const exec = try s1.append(.{ .execution = .{ .reply = rep } });
        _ = try s1.append(.{ .bash_call = .{ .execution = exec, .command = "systemctl restart old" } });
        _ = try s1.append(.{ .mcp_call = .{ .execution = exec, .server = "srv", .tool = "old_tool", .arguments_json = "{}" } });
    }

    {
        var s2 = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = s2_id,
            .forked_from = s1_id,
            .model = "stub",
        });
        defer s2.close();
        const req = try s2.append(.{ .user_request = .{ .text = "later clean turn" } });
        _ = try s2.append(.{ .model_reply = .{ .model = "stub", .kind = .answer, .text = "all good", .request = req, .final = true } });
    }

    {
        var s3 = try SessionWriter.openLazyWithMeta(allocator, io, tmp.dir, .{
            .forked_from = s2_id,
            .model = "stub",
        });
        defer s3.close();
        const unk_bash = try s3.unknownBashCalls(allocator);
        defer {
            for (unk_bash) |item| item.deinit(allocator);
            allocator.free(unk_bash);
        }
        const unk_mcp = try s3.unknownMcpCalls(allocator);
        defer {
            for (unk_mcp) |item| item.deinit(allocator);
            allocator.free(unk_mcp);
        }
        try std.testing.expectEqual(@as(usize, 0), unk_bash.len);
        try std.testing.expectEqual(@as(usize, 0), unk_mcp.len);
    }

    var s4_bash_off: Offset = 0;
    var s4_mcp_off: Offset = 0;
    {
        var s4 = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = s4_id,
            .forked_from = s2_id,
            .model = "stub",
        });
        defer s4.close();
        const req = try s4.append(.{ .user_request = .{ .text = "recent crashed turn" } });
        const rep = try s4.append(.{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "run()", .request = req } });
        const exec = try s4.append(.{ .execution = .{ .reply = rep } });
        s4_bash_off = try s4.append(.{ .bash_call = .{ .execution = exec, .command = "recent cmd" } });
        s4_mcp_off = try s4.append(.{ .mcp_call = .{ .execution = exec, .server = "srv", .tool = "recent_tool", .arguments_json = "{}" } });
    }

    {
        var s5 = try SessionWriter.openLazyWithMeta(allocator, io, tmp.dir, .{
            .forked_from = s4_id,
            .model = "stub",
        });
        defer s5.close();
        const unk_bash = try s5.unknownBashCalls(allocator);
        defer {
            for (unk_bash) |item| item.deinit(allocator);
            allocator.free(unk_bash);
        }
        const unk_mcp = try s5.unknownMcpCalls(allocator);
        defer {
            for (unk_mcp) |item| item.deinit(allocator);
            allocator.free(unk_mcp);
        }
        try std.testing.expectEqual(@as(usize, 1), unk_bash.len);
        try std.testing.expectEqualStrings(s4_id, unk_bash[0].session_id);
        try std.testing.expectEqual(s4_bash_off, unk_bash[0].offset);
        try std.testing.expectEqual(@as(usize, 1), unk_mcp.len);
        try std.testing.expectEqualStrings(s4_id, unk_mcp[0].session_id);
        try std.testing.expectEqual(s4_mcp_off, unk_mcp[0].offset);
    }
}

test "loadLatestSessionFork walks fork chains deeper than 16 sessions and populates chain_session_ids" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var prev: ?[]u8 = null;
    defer if (prev) |p| allocator.free(p);

    var i: usize = 1;
    while (i <= 20) : (i += 1) {
        var sid_buf: [36]u8 = undefined;
        const sid = try std.fmt.bufPrint(&sid_buf, "01900000-0000-7000-8000-{d:0>12}", .{300 + i});
        var writer = try SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
            .session_id = sid,
            .forked_from = prev,
            .model = "stub",
        });
        defer writer.close();
        var msg_buf: [32]u8 = undefined;
        const msg = try std.fmt.bufPrint(&msg_buf, "turn {d}", .{i});
        _ = try writer.append(.{ .user_request = .{ .text = msg } });
        if (prev) |old| allocator.free(old);
        prev = try allocator.dupe(u8, sid);
    }

    const snap = (try loadLatestSessionFork(allocator, io, tmp.dir)).?;
    defer snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 20), snap.entries.len);
    try std.testing.expectEqualStrings("turn 1", snap.entries[0].user);
    try std.testing.expectEqualStrings("turn 20", snap.entries[19].user);
    try std.testing.expectEqual(@as(usize, 20), snap.chain_session_ids.len);
    try std.testing.expect(snap.containsSession("01900000-0000-7000-8000-000000000301"));
    try std.testing.expect(snap.containsSession("01900000-0000-7000-8000-000000000320"));
    try std.testing.expect(!snap.containsSession("01900000-0000-7000-8000-000000000999"));
}

test {
    std.testing.refAllDecls(record_codec);
    std.testing.refAllDecls(fork);
}
