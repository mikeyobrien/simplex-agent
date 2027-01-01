const std = @import("std");
const bash_mod = @import("../agent/bash.zig");
const cache_mod = @import("cache.zig");
const config_mod = @import("config.zig");
const event_log = @import("../journal/event_log.zig");
const Transport = @import("transport.zig").Transport;

const Allocator = std.mem.Allocator;
const CachedTool = cache_mod.CachedTool;
const Io = std.Io;
const MetadataCache = cache_mod.MetadataCache;
const SearchHit = cache_mod.SearchHit;
const ServerConfig = config_mod.ServerConfig;

pub const ServerStatus = enum {
    dormant,
    connected,
    err,

    pub fn name(self: ServerStatus) []const u8 {
        return switch (self) {
            .dormant => "dormant",
            .connected => "connected",
            .err => "error",
        };
    }
};

pub const ServerSummary = struct {
    name: []u8,
    status: ServerStatus,
    lifecycle: config_mod.Lifecycle,
    transport: config_mod.TransportKind,
    tool_count: ?usize,
    last_error: ?[]u8 = null,

    pub fn deinit(self: ServerSummary, allocator: Allocator) void {
        allocator.free(self.name);
        if (self.last_error) |e| allocator.free(e);
    }
};

pub const DescribeResult = struct {
    server: []u8,
    tool: []u8,
    description: []u8,
    input_schema_json: []u8,

    pub fn deinit(self: DescribeResult, allocator: Allocator) void {
        allocator.free(self.server);
        allocator.free(self.tool);
        allocator.free(self.description);
        allocator.free(self.input_schema_json);
    }
};

pub const CallOutcome = struct {
    ok: bool,
    is_error: bool,
    failure_kind: ?event_log.McpFailureKind = null,
    text: []u8,
    structured_json: ?[]u8 = null,
    content_json: []u8,
    text_bytes: u64 = 0,
    text_truncated: bool = false,
    text_blob: ?[]u8 = null,
    elapsed_ms: u64 = 0,

    pub fn deinit(self: CallOutcome, allocator: Allocator) void {
        allocator.free(self.text);
        if (self.structured_json) |s| allocator.free(s);
        allocator.free(self.content_json);
        if (self.text_blob) |b| allocator.free(b);
    }
};

pub const Operation = union(enum) {
    tool: struct { name: []const u8, arguments_json: []const u8 },
    list_resources,
    read_resource: []const u8,

    pub fn label(self: Operation) []const u8 {
        return switch (self) {
            .tool => |tool| tool.name,
            .list_resources => "resources/list",
            .read_resource => "resources/read",
        };
    }
};

pub fn failureKind(err: anyerror) event_log.McpFailureKind {
    return switch (err) {
        error.UnknownServer => .unknown_server,
        error.ToolNotAllowed => .denied,
        error.ResourcesUnsupported, error.UnsupportedMcpProtocolVersion => .unsupported,
        error.Timeout => .timeout,
        error.RpcError => .rpc_error,
        error.InvalidResponse, error.StreamTooLong, error.ResourceListLimitExceeded, error.ToolListLimitExceeded, error.RepeatedToolListCursor, error.InvalidToolListCursor => .invalid_response,
        error.SessionExpired => .session_expired,
        else => .transport_error,
    };
}

pub const RefreshSummary = struct {
    const Stage = enum { connect, catalog };
    const Failure = struct {
        server: []const u8,
        stage: Stage,
        kind: event_log.McpFailureKind,
    };

    refreshed: usize = 0,
    failed: usize = 0,
    total_tools: usize = 0,
    failures: [8]Failure = undefined,

    fn recordFailure(self: *RefreshSummary, server: []const u8, stage: Stage, err: anyerror) void {
        if (self.failed < self.failures.len) {
            self.failures[self.failed] = .{ .server = server, .stage = stage, .kind = failureKind(err) };
        }
        self.failed += 1;
    }

    pub fn failureDetails(self: *const RefreshSummary) []const Failure {
        return self.failures[0..@min(self.failed, self.failures.len)];
    }
};

const LiveSlot = struct {
    server_name: []u8,
    transport: ?Transport = null,
    last_used_ms: i64 = 0,
    last_error: ?[]u8 = null,

    fn deinit(self: *LiveSlot, allocator: Allocator, io: Io) void {
        if (self.transport) |*t| {
            t.close(allocator, io);
            self.transport = null;
        }
        allocator.free(self.server_name);
        if (self.last_error) |e| allocator.free(e);
    }
};

pub const Manager = struct {
    allocator: Allocator,
    io: Io,
    config: config_mod.LoadedConfig,
    cache: MetadataCache,
    cache_path: ?[]u8,
    host_environ: ?*const std.process.Environ.Map,
    workspace: ?std.Io.Dir,
    blob_workspace: ?std.Io.Dir = null,
    slots: std.ArrayList(LiveSlot) = .empty,
    mutex: std.Io.Mutex = .init,

    pub fn init(
        allocator: Allocator,
        io: Io,
        cfg: config_mod.LoadedConfig,
        cache_path: ?[]const u8,
        host_environ: ?*const std.process.Environ.Map,
        workspace: ?std.Io.Dir,
    ) !Manager {
        const owned_cache_path = if (cache_path) |p| try allocator.dupe(u8, p) else null;
        errdefer if (owned_cache_path) |p| allocator.free(p);

        var cache = if (owned_cache_path) |p|
            try MetadataCache.load(allocator, io, p)
        else
            MetadataCache{};
        errdefer cache.deinit(allocator);

        var mgr = Manager{
            .allocator = allocator,
            .io = io,
            .config = cfg,
            .cache = cache,
            .cache_path = owned_cache_path,
            .host_environ = host_environ,
            .workspace = workspace,
        };
        errdefer mgr.deinit();

        var never_cancel = std.atomic.Value(bool).init(false);
        for (mgr.config.servers) |*srv| {
            if (srv.lifecycle == .eager) {
                const slot = mgr.ensureConnectedLocked(srv, &never_cancel) catch continue;
                mgr.warmSlotCatalogLocked(srv, slot, &never_cancel) catch {};
            }
        }

        return mgr;
    }

    pub fn deinit(self: *Manager) void {
        for (self.slots.items) |*slot| slot.deinit(self.allocator, self.io);
        self.slots.deinit(self.allocator);
        self.cache.deinit(self.allocator);
        if (self.cache_path) |p| self.allocator.free(p);
        self.config.deinit(self.allocator);
    }

    pub fn serverCount(self: *const Manager) usize {
        return self.config.servers.len;
    }

    pub fn formatPromptInventory(self: *Manager, allocator: Allocator) error{OutOfMemory}!?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.config.servers.len == 0) return null;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "MCP servers: ");
        for (self.config.servers, 0..) |*srv, idx| {
            if (idx > 0) try out.appendSlice(allocator, ", ");
            try out.appendSlice(allocator, srv.name);
            if (self.cache.getTools(srv.name, &srv.fingerprint)) |tools| {
                var allowed: usize = 0;
                for (tools) |t| {
                    if (srv.isToolAllowed(t.name)) allowed += 1;
                }
                const noun = if (allowed == 1) "tool" else "tools";
                try out.print(allocator, " ({d} {s})", .{ allowed, noun });
            } else {
                try out.appendSlice(allocator, " (uncached)");
            }
        }
        try out.appendSlice(allocator, ".");
        return try out.toOwnedSlice(allocator);
    }

    pub fn serversSummary(self: *Manager, allocator: Allocator) error{OutOfMemory}![]ServerSummary {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: std.ArrayList(ServerSummary) = .empty;
        errdefer {
            for (out.items) |s| s.deinit(allocator);
            out.deinit(allocator);
        }

        for (self.config.servers) |*srv| {
            const slot = self.findSlotLocked(srv.name);
            const status: ServerStatus = if (slot) |s|
                (if (s.transport != null) .connected else if (s.last_error != null) .err else .dormant)
            else
                .dormant;
            const tool_count: ?usize = if (self.cache.getTools(srv.name, &srv.fingerprint)) |tools| blk: {
                var count: usize = 0;
                for (tools) |t| {
                    if (srv.isToolAllowed(t.name)) count += 1;
                }
                break :blk count;
            } else null;

            const name_copy = try allocator.dupe(u8, srv.name);
            errdefer allocator.free(name_copy);
            const err_copy: ?[]u8 = if (slot) |s|
                (if (s.last_error) |e| try allocator.dupe(u8, e) else null)
            else
                null;

            try out.append(allocator, .{
                .name = name_copy,
                .status = status,
                .lifecycle = srv.lifecycle,
                .transport = srv.transportKind(),
                .tool_count = tool_count,
                .last_error = err_copy,
            });
        }

        return out.toOwnedSlice(allocator);
    }

    pub fn search(
        self: *Manager,
        allocator: Allocator,
        query: []const u8,
        server_filter: ?[]const u8,
        limit: usize,
    ) error{OutOfMemory}![]SearchHit {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        return self.cache.search(allocator, self.config.servers, query, server_filter, limit);
    }

    pub fn describe(
        self: *Manager,
        allocator: Allocator,
        server_name: []const u8,
        tool_name: []const u8,
        cancelled: *const std.atomic.Value(bool),
    ) !DescribeResult {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const srv = self.config.findServer(server_name) orelse return error.UnknownServer;
        if (!srv.isToolAllowed(tool_name)) return error.ToolNotAllowed;

        const tools = if (self.cache.getTools(srv.name, &srv.fingerprint)) |cached|
            cached
        else blk: {
            const slot = try self.ensureConnectedLocked(srv, cancelled);
            try self.refreshSlotCatalogLocked(srv, slot, cancelled);
            break :blk self.cache.getTools(srv.name, &srv.fingerprint) orelse return error.UnknownTool;
        };

        for (tools) |tool| {
            if (std.mem.eql(u8, tool.name, tool_name)) {
                const s_copy = try allocator.dupe(u8, srv.name);
                errdefer allocator.free(s_copy);
                const t_copy = try allocator.dupe(u8, tool.name);
                errdefer allocator.free(t_copy);
                const d_copy = try allocator.dupe(u8, tool.description);
                errdefer allocator.free(d_copy);
                const sc_copy = try allocator.dupe(u8, tool.input_schema_json);
                return .{
                    .server = s_copy,
                    .tool = t_copy,
                    .description = d_copy,
                    .input_schema_json = sc_copy,
                };
            }
        }
        return error.UnknownTool;
    }

    pub fn call(
        self: *Manager,
        allocator: Allocator,
        server_name: []const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
        cancelled: *const std.atomic.Value(bool),
    ) !CallOutcome {
        return self.runOperation(allocator, server_name, .{ .tool = .{ .name = tool_name, .arguments_json = arguments_json } }, cancelled);
    }

    pub fn runOperation(
        self: *Manager,
        allocator: Allocator,
        server_name: []const u8,
        operation: Operation,
        cancelled: *const std.atomic.Value(bool),
    ) !CallOutcome {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const started = std.Io.Clock.awake.now(self.io);
        const srv = self.config.findServer(server_name) orelse return error.UnknownServer;
        if (cancelled.load(.acquire)) return error.Cancelled;
        if (operation == .tool and !srv.isToolAllowed(operation.tool.name)) return error.ToolNotAllowed;

        const slot = try self.ensureConnectedLocked(srv, cancelled);
        if (operation == .tool) try self.warmSlotCatalogLocked(srv, slot, cancelled);
        const timeout_ms = timeoutMillis(srv.call_timeout_sec);
        const transport = &slot.transport.?;
        const response = switch (operation) {
            .tool => |tool| transport.callTool(allocator, self.io, tool.name, tool.arguments_json, timeout_ms, cancelled),
            .list_resources => transport.listResources(allocator, self.io, timeout_ms, cancelled),
            .read_resource => |uri| transport.readResource(allocator, self.io, uri, timeout_ms, cancelled),
        };
        const parsed = response catch |err| {
            const elapsed_ms = elapsedSince(self.io, started);
            if (err == error.Cancelled) {
                if (srv.lifecycle == .lazy or transport.needsReconnect(err)) {
                    slot.transport.?.close(self.allocator, self.io);
                    slot.transport = null;
                }
                return error.Cancelled;
            }
            if (err == error.OutOfMemory) return err;
            const err_text = if (operation == .tool)
                try formatTransportError(allocator, srv.name, err, transport)
            else
                try allocator.dupe(u8, @errorName(err));
            errdefer allocator.free(err_text);
            self.setSlotErrorLocked(slot, err_text);
            const stdio_failed = srv.transportKind() == .stdio and
                (err == error.ServerExited or err == error.WriteFailed or err == error.Timeout);
            if (stdio_failed or transport.needsReconnect(err)) {
                slot.transport.?.close(self.allocator, self.io);
                slot.transport = null;
            }
            return .{
                .ok = false,
                .is_error = true,
                .failure_kind = failureKind(err),
                .text = err_text,
                .structured_json = null,
                .content_json = try allocator.dupe(u8, "[]"),
                .text_bytes = err_text.len,
                .text_truncated = false,
                .text_blob = null,
                .elapsed_ms = elapsed_ms,
            };
        };
        defer parsed.deinit(allocator);

        slot.last_used_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const elapsed_ms = elapsedSince(self.io, started);

        const spilled = try applyLosslessSpill(allocator, self.io, self.blob_workspace orelse self.workspace, parsed.text);
        errdefer {
            allocator.free(spilled.text);
            if (spilled.blob_path) |b| allocator.free(b);
        }

        const sc_copy = if (parsed.structured_json) |sc| try allocator.dupe(u8, sc) else null;
        errdefer if (sc_copy) |s| allocator.free(s);
        const content_copy = try allocator.dupe(u8, parsed.content_json);

        return .{
            .ok = !parsed.is_error,
            .is_error = parsed.is_error,
            .failure_kind = if (parsed.is_error) .tool_error else null,
            .text = spilled.text,
            .structured_json = sc_copy,
            .content_json = content_copy,
            .text_bytes = spilled.total_bytes,
            .text_truncated = spilled.truncated,
            .text_blob = spilled.blob_path,
            .elapsed_ms = elapsed_ms,
        };
    }

    pub fn refresh(
        self: *Manager,
        server_filter: ?[]const u8,
        cancelled: *const std.atomic.Value(bool),
    ) error{UnknownServer}!RefreshSummary {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var summary = RefreshSummary{};
        for (self.config.servers) |*srv| {
            if (server_filter) |sf| {
                if (sf.len > 0 and !std.mem.eql(u8, srv.name, sf)) continue;
            }
            const was_connected = if (self.findSlotLocked(srv.name)) |s| s.transport != null else false;
            const slot = self.ensureConnectedLocked(srv, cancelled) catch |err| {
                summary.recordFailure(srv.name, .connect, err);
                continue;
            };
            defer if (!was_connected and srv.lifecycle == .lazy) {
                if (slot.transport) |*t| {
                    t.close(self.allocator, self.io);
                    slot.transport = null;
                }
            };
            self.refreshSlotCatalogLocked(srv, slot, cancelled) catch |err| {
                summary.recordFailure(srv.name, .catalog, err);
                continue;
            };
            if (self.cache.getTools(srv.name, &srv.fingerprint)) |tools| {
                summary.total_tools += tools.len;
            }
            summary.refreshed += 1;
        }
        if (server_filter) |sf| {
            if (sf.len > 0 and summary.refreshed == 0 and summary.failed == 0) return error.UnknownServer;
        }
        return summary;
    }

    pub fn stop(self: *Manager, server_filter: ?[]const u8) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var stopped: usize = 0;
        for (self.slots.items) |*slot| {
            if (server_filter) |sf| {
                if (sf.len > 0 and !std.mem.eql(u8, slot.server_name, sf)) continue;
            }
            if (slot.transport) |*t| {
                t.close(self.allocator, self.io);
                slot.transport = null;
                stopped += 1;
            }
        }
        return stopped;
    }

    pub fn reapIdle(self: *Manager) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        var reaped: usize = 0;
        for (self.slots.items) |*slot| {
            if (slot.transport == null) continue;
            const srv = self.config.findServer(slot.server_name) orelse continue;
            if (srv.lifecycle != .lazy or srv.idle_timeout_sec == 0) continue;
            const idle_ms = timeoutMillis(srv.idle_timeout_sec);
            if (now_ms - slot.last_used_ms >= idle_ms) {
                slot.transport.?.close(self.allocator, self.io);
                slot.transport = null;
                reaped += 1;
            }
        }
        return reaped;
    }

    fn findSlotLocked(self: *Manager, name: []const u8) ?*LiveSlot {
        for (self.slots.items) |*slot| {
            if (std.mem.eql(u8, slot.server_name, name)) return slot;
        }
        return null;
    }

    fn getOrCreateSlotLocked(self: *Manager, name: []const u8) error{OutOfMemory}!*LiveSlot {
        if (self.findSlotLocked(name)) |slot| return slot;
        try self.slots.ensureUnusedCapacity(self.allocator, 1);
        self.slots.appendAssumeCapacity(.{
            .server_name = try self.allocator.dupe(u8, name),
        });
        return &self.slots.items[self.slots.items.len - 1];
    }

    fn setSlotErrorLocked(self: *Manager, slot: *LiveSlot, msg: ?[]const u8) void {
        if (slot.last_error) |old| self.allocator.free(old);
        slot.last_error = if (msg) |text| self.allocator.dupe(u8, text) catch null else null;
    }

    fn ensureConnectedLocked(
        self: *Manager,
        srv: *const ServerConfig,
        cancelled: *const std.atomic.Value(bool),
    ) !*LiveSlot {
        const slot = try self.getOrCreateSlotLocked(srv.name);
        if (slot.transport != null) return slot;

        const transport = Transport.connect(
            self.allocator,
            self.io,
            srv,
            self.host_environ,
            self.workspace,
            cancelled,
        ) catch |err| {
            self.setSlotErrorLocked(slot, @errorName(err));
            return err;
        };
        slot.transport = transport;
        slot.last_used_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        self.setSlotErrorLocked(slot, null);

        return slot;
    }

    fn warmSlotCatalogLocked(
        self: *Manager,
        srv: *const ServerConfig,
        slot: *LiveSlot,
        cancelled: *const std.atomic.Value(bool),
    ) !void {
        if (self.cache.getTools(srv.name, &srv.fingerprint) != null) return;
        self.refreshSlotCatalogLocked(srv, slot, cancelled) catch |err| {
            if (slot.transport == null or err == error.Cancelled) return err;
        };
    }

    fn refreshSlotCatalogLocked(
        self: *Manager,
        srv: *const ServerConfig,
        slot: *LiveSlot,
        cancelled: *const std.atomic.Value(bool),
    ) !void {
        const timeout_ms = timeoutMillis(srv.call_timeout_sec);
        const tools = slot.transport.?.listTools(self.allocator, self.io, timeout_ms, cancelled) catch |err| {
            self.setSlotErrorLocked(slot, switch (err) {
                error.ToolListLimitExceeded => std.fmt.comptimePrint("tools/list exceeded {d} pages", .{Transport.max_tool_pages}),
                error.RepeatedToolListCursor => "tools/list repeated a cursor",
                error.InvalidToolListCursor => "tools/list returned an invalid cursor",
                error.Timeout => "tools/list timed out; check callTimeoutSec",
                error.SessionExpired => "HTTP 404: MCP session expired",
                else => @errorName(err),
            });
            if (slot.transport.?.needsReconnect(err)) {
                slot.transport.?.close(self.allocator, self.io);
                slot.transport = null;
            }
            return err;
        };
        slot.last_used_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        defer {
            for (tools) |t| t.deinit(self.allocator);
            if (tools.len > 0) self.allocator.free(tools);
        }

        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        try self.cache.putTools(self.allocator, srv.name, &srv.fingerprint, now_ms, tools);
        self.setSlotErrorLocked(slot, null);
        if (self.cache_path) |path| {
            self.cache.save(self.allocator, self.io, path) catch {};
        }
    }
};

const SpilledText = struct {
    text: []u8,
    total_bytes: u64,
    blob_path: ?[]u8,
    truncated: bool,
};

fn applyLosslessSpill(
    allocator: Allocator,
    io: Io,
    workspace: ?std.Io.Dir,
    raw: []const u8,
) !SpilledText {
    const needs_spill = raw.len > bash_mod.inline_stream_bytes or !std.unicode.utf8ValidateSlice(raw);
    if (!needs_spill) {
        return .{
            .text = try allocator.dupe(u8, raw),
            .total_bytes = raw.len,
            .blob_path = null,
            .truncated = false,
        };
    }

    const blob_path: ?[]u8 = if (workspace) |ws|
        try event_log.writeBlob(allocator, io, ws, raw)
    else
        null;
    errdefer if (blob_path) |b| allocator.free(b);

    const truncated = raw.len > bash_mod.inline_stream_bytes;
    const prefix = if (truncated) trimTrailingUtf8(raw[0..bash_mod.inline_stream_bytes]) else raw;
    const safe = try event_log.sanitizeUtf8Alloc(allocator, prefix);
    return .{
        .text = safe,
        .total_bytes = raw.len,
        .blob_path = blob_path,
        .truncated = truncated,
    };
}

fn trimTrailingUtf8(slice: []const u8) []const u8 {
    if (slice.len == 0) return slice;
    var back: usize = 0;
    while (back < 3 and back < slice.len) : (back += 1) {
        const idx = slice.len - 1 - back;
        const b = slice[idx];
        if ((b & 0xC0) != 0x80) {
            const expected = std.unicode.utf8ByteSequenceLength(b) catch return slice;
            if (idx + expected > slice.len) return slice[0..idx];
            return slice;
        }
    }
    return slice;
}

fn formatTransportError(
    allocator: Allocator,
    server_name: []const u8,
    err: anyerror,
    transport: *const Transport,
) error{OutOfMemory}![]u8 {
    if (transport.errorDetail(err)) |message| {
        return std.fmt.allocPrint(allocator, "MCP server '{s}' error: {s}", .{ server_name, message });
    }
    const tail = transport.stderrTail();
    if (tail.len > 0) {
        return std.fmt.allocPrint(allocator, "MCP server '{s}' failed ({s}): {s}", .{ server_name, @errorName(err), tail });
    }
    return std.fmt.allocPrint(allocator, "MCP server '{s}' failed: {s}", .{ server_name, @errorName(err) });
}

fn timeoutMillis(seconds: u64) i64 {
    return @intCast(@min(seconds *| 1000, std.math.maxInt(i64)));
}

fn elapsedSince(io: Io, started: std.Io.Timestamp) u64 {
    const ms = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    return if (ms > 0) @intCast(ms) else 0;
}

pub const fake_stdio_server_py =
    \\import json, os, sys, time
    \\marker = os.environ.get("FAKE_MCP_SPAWN_MARKER")
    \\if marker:
    \\    with open(marker, "a") as f:
    \\        f.write("spawned\n")
    \\for raw in sys.stdin:
    \\    raw = raw.strip()
    \\    if not raw:
    \\        continue
    \\    msg = json.loads(raw)
    \\    mid = msg.get("id")
    \\    method = msg.get("method")
    \\    if method == "initialize":
    \\        resp = {"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}, "resources": {}}, "serverInfo": {"name": "fake", "version": "1.0"}}}
    \\        print(json.dumps(resp), flush=True)
    \\    elif method == "tools/list":
    \\        if os.path.isfile(os.environ.get("FAKE_MCP_REJECT_FILE", "")):
    \\            message = "raw response, Authorization: " + os.environ.get("FAKE_PREFIX", "")
    \\            print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": message}}), flush=True)
    \\            continue
    \\        tools = [
    \\            {"name": "echo", "description": "Echo a message with prefix", "inputSchema": {"type": "object", "properties": {"msg": {"type": "string"}}, "required": ["msg"]}},
    \\            {"name": "big", "description": "Return a 40KB payload for blob spill testing", "inputSchema": {"type": "object"}},
    \\            {"name": "slow", "description": "Sleep for cancellation testing", "inputSchema": {"type": "object"}},
    \\            {"name": "blocked", "description": "Denied tool", "inputSchema": {"type": "object"}},
    \\        ]
    \\        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"tools": tools}}), flush=True)
    \\    elif method == "resources/list":
    \\        cursor = msg.get("params", {}).get("cursor")
    \\        if cursor is None:
    \\            result = {"resources": [{"uri": "demo://guide", "name": "Guide", "mimeType": "text/plain"}], "nextCursor": "page-two"}
    \\        elif cursor == "page-two":
    \\            result = {"resources": [{"uri": "demo://logo", "name": "Logo", "mimeType": "image/png"}]}
    \\        else:
    \\            sys.exit("wrong resource cursor")
    \\        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": result}), flush=True)
    \\    elif method == "resources/read":
    \\        uri = msg["params"]["uri"]
    \\        if uri == "demo://guide":
    \\            contents = [{"uri": uri, "mimeType": "text/plain", "text": "Fixture documentation"}]
    \\        elif uri == "demo://logo":
    \\            contents = [{"uri": uri, "mimeType": "image/png", "blob": "AAEC"}]
    \\        else:
    \\            print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32002, "message": f"Private details for {uri}"}}), flush=True)
    \\            continue
    \\        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"contents": contents}}), flush=True)
    \\    elif method == "tools/call":
    \\        params = msg.get("params", {})
    \\        name = params.get("name")
    \\        args = params.get("arguments", {})
    \\        if name == "echo":
    \\            prefix = os.environ.get("FAKE_PREFIX", "ok")
    \\            txt = f"{prefix}:{args.get('msg', '')}"
    \\            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"isError": False, "content": [{"type": "text", "text": txt}], "structuredContent": {"echoed": txt}}}), flush=True)
    \\        elif name == "big":
    \\            txt = "X" * 40000 + "MCP_BLOB_TAIL"
    \\            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"isError": False, "content": [{"type": "text", "text": txt}]}}), flush=True)
    \\        elif name == "slow":
    \\            time.sleep(30)
    \\            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"isError": False, "content": [{"type": "text", "text": "done"}]}}), flush=True)
    \\        else:
    \\            print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "unknown tool"}}), flush=True)
;

test "McpManager connects lazily, caches tools offline, enforces denyTools, spills >32KiB to blobs, and cancels slow calls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "fake_mcp.py", .data = fake_stdio_server_py });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_mcp.py" });
    defer allocator.free(script_path);
    const marker_path = try std.fs.path.join(allocator, &.{ dir_path, "spawn.log" });
    defer allocator.free(marker_path);
    const cache_path = try std.fs.path.join(allocator, &.{ dir_path, "mcp-cache.json" });
    defer allocator.free(cache_path);

    const cfg_json = try std.fmt.allocPrint(
        allocator,
        "{{\"mcpServers\":{{\"demo\":{{\"command\":\"python3\",\"args\":[\"{s}\"],\"env\":{{\"FAKE_MCP_SPAWN_MARKER\":\"{s}\",\"FAKE_PREFIX\":\"${{TEST_PREFIX}}\"}},\"lifecycle\":\"lazy\",\"denyTools\":[\"blocked\"]}}}}}}",
        .{ script_path, marker_path },
    );
    defer allocator.free(cfg_json);

    try tmp.dir.createDirPath(io, ".simplex");
    try tmp.dir.writeFile(io, .{ .sub_path = ".simplex/mcp.json", .data = cfg_json });

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("TEST_PREFIX", "hi");
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const loaded = try config_mod.load(allocator, io, null, dir_path);
    var mgr = try Manager.init(allocator, io, loaded, cache_path, &host_env, tmp.dir);
    defer mgr.deinit();

    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "spawn.log", .{}));

    var cancelled = std.atomic.Value(bool).init(false);
    const echo_res = try mgr.call(allocator, "demo", "echo", "{\"msg\":\"world\"}", &cancelled);
    defer echo_res.deinit(allocator);
    try std.testing.expect(echo_res.ok);
    try std.testing.expectEqualStrings("hi:world", echo_res.text);
    try std.testing.expectEqualStrings("{\"echoed\":\"hi:world\"}", echo_res.structured_json.?);

    try std.testing.expectError(error.ToolNotAllowed, mgr.call(allocator, "demo", "blocked", "{}", &cancelled));

    const big_res = try mgr.call(allocator, "demo", "big", "{}", &cancelled);
    defer big_res.deinit(allocator);
    try std.testing.expect(big_res.ok);
    try std.testing.expect(big_res.text_truncated);
    try std.testing.expectEqual(@as(u64, 40013), big_res.text_bytes);
    try std.testing.expect(big_res.text_blob != null);
    const full_blob = try event_log.readBlob(allocator, io, tmp.dir, big_res.text_blob.?, null);
    defer allocator.free(full_blob);
    try std.testing.expect(std.mem.endsWith(u8, full_blob, "MCP_BLOB_TAIL"));

    try std.testing.expectEqual(@as(usize, 1), mgr.stop(null));

    const spawn_log = try tmp.dir.readFileAlloc(io, "spawn.log", allocator, .limited(256));
    defer allocator.free(spawn_log);
    try std.testing.expectEqualStrings("spawned\n", spawn_log);

    const hits = try mgr.search(allocator, "echo", null, 5);
    defer {
        for (hits) |h| h.deinit(allocator);
        allocator.free(hits);
    }
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("echo", hits[0].tool);

    const desc = try mgr.describe(allocator, "demo", "echo", &cancelled);
    defer desc.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, desc.input_schema_json, "\"msg\"") != null);

    const spawn_log_after = try tmp.dir.readFileAlloc(io, "spawn.log", allocator, .limited(256));
    defer allocator.free(spawn_log_after);
    try std.testing.expectEqualStrings("spawned\n", spawn_log_after);

    const CancelThread = struct {
        io: Io,
        flag: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.io.sleep(.fromMilliseconds(120), .awake) catch {};
            self.flag.store(true, .release);
        }
    };
    const trigger = try std.Thread.spawn(.{}, CancelThread.run, .{CancelThread{ .io = io, .flag = &cancelled }});
    defer trigger.join();

    const started = std.Io.Clock.awake.now(io);
    try std.testing.expectError(error.Cancelled, mgr.call(allocator, "demo", "slow", "{}", &cancelled));
    const elapsed_ms = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try std.testing.expect(elapsed_ms < 2500);
}

test "McpManager refresh bounds failure details but counts every failed server" {
    var summary = RefreshSummary{};
    for (0..12) |_| summary.recordFailure("offline", .connect, error.Timeout);
    try std.testing.expectEqual(12, summary.failed);
    try std.testing.expectEqual(8, summary.failureDetails().len);
    try std.testing.expectEqual(.timeout, summary.failureDetails()[7].kind);
}

test "McpManager refresh rejects unknown names, closes failed lazy sessions and preserves warm sessions and tools" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_mcp.py", .data = fake_stdio_server_py });
    try tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data =
        \\{"mcpServers":{
        \\  "archive":{"command":"python3","args":["fake_mcp.py"],"env":{"FAKE_MCP_REJECT_FILE":"reject","FAKE_MCP_SPAWN_MARKER":"archive.log"}},
        \\  "index":{"command":"python3","args":["fake_mcp.py"],"env":{"FAKE_MCP_SPAWN_MARKER":"index.log"}}
        \\}}
    });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");
    const config = try config_mod.load(allocator, io, null, root);
    var mgr = try Manager.init(allocator, io, config, null, &env, tmp.dir);
    defer mgr.deinit();
    var cancelled = std.atomic.Value(bool).init(false);

    try testing.expectError(error.UnknownServer, mgr.refresh("typo", &cancelled));
    try testing.expectEqual(0, mgr.slots.items.len);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "archive.log", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "index.log", .{}));

    const warm = try mgr.describe(allocator, "index", "echo", &cancelled);
    defer warm.deinit(allocator);
    try testing.expectEqual(1, (try mgr.refresh("archive", &cancelled)).refreshed);
    try tmp.dir.writeFile(io, .{ .sub_path = "reject", .data = "" });
    const summary = try mgr.refresh(null, &cancelled);
    try testing.expectEqual(1, summary.refreshed);
    try testing.expectEqual(4, summary.total_tools);
    try testing.expectEqual(1, summary.failed);
    const failure = summary.failureDetails()[0];
    try testing.expectEqualStrings("archive", failure.server);
    try testing.expectEqual(.catalog, failure.stage);
    try testing.expectEqual(.rpc_error, failure.kind);
    try testing.expect(mgr.findSlotLocked("archive").?.transport == null);
    try testing.expect(mgr.findSlotLocked("index").?.transport != null);
    const cached = try mgr.describe(allocator, "archive", "echo", &cancelled);
    defer cached.deinit(allocator);
    try testing.expectEqualStrings(warm.description, cached.description);
    try tmp.dir.deleteFile(io, "reject");
    const retry = try mgr.refresh("archive", &cancelled);
    try testing.expectEqual(1, retry.refreshed);
    try testing.expectEqual(0, retry.failed);
    try testing.expectEqual(0, mgr.stop("archive"));
    try testing.expectEqual(1, mgr.stop("index"));
    const spawns = try tmp.dir.readFileAlloc(io, "archive.log", allocator, .limited(256));
    defer allocator.free(spawns);
    try testing.expectEqualStrings("spawned\nspawned\nspawned\n", spawns);
    const index_spawns = try tmp.dir.readFileAlloc(io, "index.log", allocator, .limited(256));
    defer allocator.free(index_spawns);
    try testing.expectEqualStrings("spawned\n", index_spawns);
}

test "McpManager spawns stdio server cleanly when workspace is Dir.cwd()" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "fake_mcp.py", .data = fake_stdio_server_py });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_mcp.py" });
    defer allocator.free(script_path);
    const cache_path = try std.fs.path.join(allocator, &.{ dir_path, "mcp-cache.json" });
    defer allocator.free(cache_path);

    const cfg_json = try std.fmt.allocPrint(
        allocator,
        "{{\"mcpServers\":{{\"demo\":{{\"command\":\"python3\",\"args\":[\"{s}\"],\"lifecycle\":\"lazy\"}}}}}}",
        .{script_path},
    );
    defer allocator.free(cfg_json);
    try tmp.dir.createDirPath(io, ".simplex");
    try tmp.dir.writeFile(io, .{ .sub_path = ".simplex/mcp.json", .data = cfg_json });

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const loaded = try config_mod.load(allocator, io, null, dir_path);
    var mgr = try Manager.init(allocator, io, loaded, cache_path, &host_env, .cwd());
    defer mgr.deinit();

    var never_cancel = std.atomic.Value(bool).init(false);
    const summary = try mgr.refresh("demo", &never_cancel);
    try std.testing.expectEqual(@as(usize, 1), summary.refreshed);
    try std.testing.expectEqual(@as(usize, 4), summary.total_tools);
}

test {
    _ = @import("tool_catalog_test.zig");
    _ = @import("transport_http_test.zig");
}
