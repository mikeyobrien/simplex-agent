const std = @import("std");
const stdio_rpc = @import("../stdio_rpc.zig");
const codemode_mod = @import("../agent/codemode.zig");
const event_bus = @import("../acp/event_bus.zig");
const event_log = @import("../journal/event_log.zig");
const mcp_config_mod = @import("config.zig");
const mcp_manager_mod = @import("manager.zig");
const recall = @import("../journal/recall.zig");
const tools_mod = @import("../agent/tools.zig");
const turn_policy = @import("../agent/turn_policy.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

const WakePipe = @import("../tui/wake_pipe.zig").WakePipe;
const max_pending_requests = 32;
const max_line_bytes: usize = 4 * 1024 * 1024;

pub const ServerContext = struct {
    workspace: Dir,
    mcp_manager: ?*mcp_manager_mod.Manager = null,
    parking_lot: ?*tools_mod.ParkingLot = null,
    event_sender: ?*event_bus.EventSender = null,
    delegation: ?codemode_mod.DelegationBridge = null,
    job_bridge: ?codemode_mod.DelegationBridge = null,
    worker: ?codemode_mod.DelegationBridge = null,
    disable_recall: bool = false,
    cancelled: ?*const std.atomic.Value(bool) = null,
};

pub fn filterSelfProxyingServers(allocator: Allocator, cfg: *mcp_config_mod.LoadedConfig) error{OutOfMemory}!void {
    if (cfg.servers.len == 0) return;

    var kept: std.ArrayList(mcp_config_mod.ServerConfig) = .empty;
    errdefer {
        for (kept.items) |srv| srv.deinit(allocator);
        kept.deinit(allocator);
    }

    var dropped_any = false;
    for (cfg.servers) |srv| {
        if (isSelfProxyingServer(srv)) {
            srv.deinit(allocator);
            dropped_any = true;
            continue;
        }
        try kept.append(allocator, srv);
    }
    if (!dropped_any) {
        kept.deinit(allocator);
        return;
    }
    allocator.free(cfg.servers);
    cfg.servers = try kept.toOwnedSlice(allocator);
}

fn isSelfProxyingServer(srv: mcp_config_mod.ServerConfig) bool {
    var i: usize = 0;
    while (i + 1 < srv.args.len) : (i += 1) {
        if (std.mem.eql(u8, srv.args[i], "mcp") and std.mem.eql(u8, srv.args[i + 1], "serve")) {
            if (srv.command) |cmd| {
                const base = std.fs.path.basename(cmd);
                if (std.mem.indexOf(u8, base, "simplex") != null or std.mem.eql(u8, srv.name, "simplex")) {
                    return true;
                }
            }
        }
    }
    return false;
}

var shutdown_write_fd = std.atomic.Value(std.posix.fd_t).init(-1);

fn notifyShutdown(_: std.posix.SIG) callconv(.c) void {
    WakePipe.notifyFd(shutdown_write_fd.load(.monotonic));
}

const ShutdownSignals = struct {
    previous_int: std.posix.Sigaction,
    previous_term: std.posix.Sigaction,

    fn install(pipe: WakePipe) ShutdownSignals {
        shutdown_write_fd.store(pipe.write_fd, .release);
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = notifyShutdown },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var signals: ShutdownSignals = undefined;
        std.posix.sigaction(.INT, &action, &signals.previous_int);
        std.posix.sigaction(.TERM, &action, &signals.previous_term);
        return signals;
    }

    fn restore(self: ShutdownSignals) void {
        std.posix.sigaction(.INT, &self.previous_int, null);
        std.posix.sigaction(.TERM, &self.previous_term, null);
        shutdown_write_fd.store(-1, .release);
    }
};

const Request = struct {
    parsed: ?std.json.Parsed(std.json.Value),
    id: ?std.json.Value,
    cancelled: std.atomic.Value(bool) = .init(false),

    fn deinit(self: *Request, allocator: Allocator) void {
        if (self.parsed) |parsed| parsed.deinit();
        allocator.destroy(self);
    }

    fn cancelIfMatching(self: *Request, id: std.json.Value) bool {
        const own_id = self.id orelse return false;
        if (std.meta.activeTag(own_id) != std.meta.activeTag(id)) return false;
        const matching = switch (id) {
            .integer => |n| own_id.integer == n,
            .string => |s| std.mem.eql(u8, own_id.string, s),
            .number_string => |s| std.mem.eql(u8, own_id.number_string, s),
            else => false,
        };
        if (matching) self.cancelled.store(true, .release);
        return matching;
    }
};

const ReadStopReason = enum {
    eof,
    shutdown,
};

const StdioSession = struct {
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    shutdown: WakePipe,
    worker_done: WakePipe,
    stdin_fd: std.posix.fd_t,
    stdout_fd: std.posix.fd_t,
    mutex: Io.Mutex = .init,
    available: Io.Condition = .init,
    stopping: bool = false,
    input_closed: bool = false,
    pending: std.ArrayList(*Request) = .empty,
    active: ?*Request = null,
    worker_error: ?anyerror = null,

    fn deinit(self: *StdioSession) void {
        for (self.pending.items) |request| request.deinit(self.allocator);
        self.pending.deinit(self.allocator);
    }

    fn stop(self: *StdioSession) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stopping = true;
        if (self.active) |request| request.cancelled.store(true, .release);
        self.available.signal(self.io);
        self.shutdown.notify();
    }

    fn finishInput(self: *StdioSession) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.input_closed = true;
        self.available.signal(self.io);
    }

    fn cancel(self: *StdioSession, id: std.json.Value) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active) |request| {
            if (request.cancelIfMatching(id)) return;
        }
        for (self.pending.items) |request| {
            if (request.cancelIfMatching(id)) return;
        }
    }

    fn receive(self: *StdioSession, raw_line: []const u8) !void {
        switch (try parseIncomingLine(self.allocator, raw_line)) {
            .ignore => {},
            .parse_error => try self.enqueueRequest(null, null),
            .cancel => |c| {
                defer c.parsed.deinit();
                self.cancel(c.id);
            },
            .request => |req| {
                errdefer req.parsed.deinit();
                try self.enqueueRequest(req.parsed, req.id);
            },
        }
    }

    fn enqueueRequest(self: *StdioSession, parsed: ?std.json.Parsed(std.json.Value), id: ?std.json.Value) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending.items.len == max_pending_requests) return error.TooManyPendingRequests;
        const request = try self.allocator.create(Request);
        errdefer self.allocator.destroy(request);
        request.* = .{ .parsed = parsed, .id = id };
        try self.pending.append(self.allocator, request);
        self.available.signal(self.io);
    }

    fn next(self: *StdioSession) ?*Request {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.stopping and !self.input_closed and self.pending.items.len == 0) {
            self.available.waitUncancelable(self.io, &self.mutex);
        }
        if (self.stopping or self.pending.items.len == 0) return null;
        const request = self.pending.orderedRemove(0);
        self.active = request;
        return request;
    }

    fn complete(self: *StdioSession) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const cancelled = self.active.?.cancelled.load(.acquire);
        self.active = null;
        return !cancelled and !self.stopping;
    }

    fn runWorker(self: *StdioSession) void {
        defer self.worker_done.notify();
        self.serveRequests() catch |err| {
            self.worker_error = err;
            self.stop();
        };
    }

    fn serveRequests(self: *StdioSession) !void {
        while (self.next()) |request| {
            defer request.deinit(self.allocator);
            const reply = self.execute(request);
            const send = self.complete();
            if (try reply) |bytes| {
                defer self.allocator.free(bytes);
                if (send and !try self.writeReply(self.stdout_fd, bytes)) {
                    self.stop();
                    return;
                }
            }
            if (self.ctx.mcp_manager) |mgr| _ = mgr.reapIdle();
        }
    }

    fn waitForDrainOrShutdown(self: *StdioSession) void {
        while (true) {
            var fds = [_]std.posix.pollfd{
                .{ .fd = self.shutdown.read_fd, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.worker_done.read_fd, .events = std.posix.POLL.IN, .revents = 0 },
            };
            const rc = std.posix.poll(&fds, -1) catch continue;
            if (rc == 0) continue;
            if (fds[1].revents != 0) return;
            if (fds[0].revents != 0) {
                self.stop();
                return;
            }
        }
    }

    fn execute(self: *StdioSession, request: *Request) !?[]u8 {
        if (request.cancelled.load(.acquire)) return null;
        var ctx = self.ctx;
        ctx.cancelled = &request.cancelled;
        const parsed = request.parsed orelse return try buildErrorResponse(self.allocator, "null", -32700, "Parse error");
        return handleRequestObject(self.allocator, self.io, ctx, parsed.value.object, request.id.?);
    }

    fn writeReply(self: *const StdioSession, fd: std.posix.fd_t, bytes: []const u8) !bool {
        for ([_][]const u8{ bytes, "\n" }) |part| {
            var remaining = part;
            while (remaining.len > 0) {
                var fds = [_]std.posix.pollfd{
                    .{ .fd = self.shutdown.read_fd, .events = std.posix.POLL.IN, .revents = 0 },
                    .{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 },
                };
                _ = try std.posix.poll(&fds, -1);
                if (fds[0].revents != 0) return false;
                if (fds[1].revents & std.posix.POLL.OUT == 0) return false;
                const n = std.c.write(fd, remaining.ptr, remaining.len);
                if (n <= 0) switch (std.posix.errno(n)) {
                    .AGAIN, .INTR => continue,
                    .PIPE => return false,
                    else => return error.WriteFailed,
                };
                remaining = remaining[@intCast(n)..];
            }
        }
        return true;
    }

    fn readRequests(self: *StdioSession) !ReadStopReason {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        var oversized = false;
        while (true) {
            var fds = [_]std.posix.pollfd{
                .{ .fd = self.shutdown.read_fd, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.stdin_fd, .events = std.posix.POLL.IN, .revents = 0 },
            };
            _ = try std.posix.poll(&fds, -1);
            if (fds[0].revents != 0) return .shutdown;
            var buf: [8192]u8 = undefined;
            const n = std.c.read(self.stdin_fd, &buf, buf.len);
            if (n == 0) {
                if (!oversized and line.items.len > 0) {
                    try self.receive(line.items);
                    line.clearRetainingCapacity();
                }
                return .eof;
            }
            if (n < 0) switch (std.posix.errno(n)) {
                .AGAIN, .INTR => continue,
                else => return error.ReadFailed,
            };
            try self.consumeInputChunk(&line, &oversized, buf[0..@intCast(n)]);
        }
    }

    fn consumeInputChunk(self: *StdioSession, line: *std.ArrayList(u8), oversized: *bool, chunk: []const u8) !void {
        var rest = chunk;
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const part = rest[0 .. nl orelse rest.len];
            if (!oversized.*) {
                oversized.* = line.items.len + part.len > max_line_bytes;
                if (!oversized.*) try line.appendSlice(self.allocator, part);
            }
            if (nl) |end| {
                if (!oversized.*) try self.receive(line.items);
                oversized.* = false;
                line.clearRetainingCapacity();
                rest = rest[end + 1 ..];
            } else break;
        }
    }
};

const IncomingLine = union(enum) {
    ignore,
    parse_error,
    cancel: struct {
        parsed: std.json.Parsed(std.json.Value),
        id: std.json.Value,
    },
    request: struct {
        parsed: std.json.Parsed(std.json.Value),
        id: std.json.Value,
    },
};

fn parseIncomingLine(allocator: Allocator, raw_line: []const u8) error{OutOfMemory}!IncomingLine {
    const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (trimmed.len == 0) return .ignore;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .parse_error,
    };
    if (parsed.value != .object) {
        parsed.deinit();
        return .ignore;
    }
    const obj = parsed.value.object;
    if (obj.get("id")) |request_id| {
        return .{ .request = .{ .parsed = parsed, .id = request_id } };
    }
    if (cancellationId(obj)) |request_id| {
        return .{ .cancel = .{ .parsed = parsed, .id = request_id } };
    }
    parsed.deinit();
    return .ignore;
}

fn cancellationId(obj: std.json.ObjectMap) ?std.json.Value {
    const method = jsonStringArg(obj, "method") orelse return null;
    if (!std.mem.eql(u8, method, "notifications/cancelled")) return null;
    const params = jsonObjectArg(obj, "params") orelse return null;
    return params.get("requestId");
}

pub fn runStdio(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    environ_map: *const std.process.Environ.Map,
) !void {
    var shutdown = WakePipe.init();
    defer shutdown.deinit();
    if (shutdown.readFd() == null) return error.WakePipeFailed;
    const signals = ShutdownSignals.install(shutdown);
    defer signals.restore();

    if (environ_map.get(event_bus.worker_env_var_name)) |path| {
        if (path.len == 0) return error.WorkerBridgeUnavailable;
        var client = try event_bus.DelegationClient.initUnboundedFromPath(allocator, io, path);
        defer client.deinit();
        const disable_recall = if (environ_map.get(event_bus.worker_disable_recall_env_var_name)) |v|
            v.len > 0 and !std.mem.eql(u8, v, "0")
        else
            false;
        return serveStdioSession(allocator, io, shutdown, .{
            .workspace = workspace,
            .worker = client.bridge(),
            .disable_recall = disable_recall,
        });
    }

    var mcp_cfg = mcp_config_mod.loadForWorkspace(allocator, io, environ_map) catch mcp_config_mod.LoadedConfig{};
    try filterSelfProxyingServers(allocator, &mcp_cfg);
    const mcp_cache_path = mcp_config_mod.resolveCachePath(allocator, environ_map) catch null;
    defer if (mcp_cache_path) |p| allocator.free(p);

    var mcp_mgr = try mcp_manager_mod.Manager.init(
        allocator,
        io,
        mcp_cfg,
        mcp_cache_path,
        environ_map,
        workspace,
    );
    defer mcp_mgr.deinit();

    var parking_lot = tools_mod.ParkingLot{};
    defer parking_lot.deinit(allocator);

    var event_sender = try event_bus.EventSender.initFromEnv(allocator, io, environ_map);
    defer if (event_sender) |*sender| sender.deinit();

    var delegation_client = try event_bus.DelegationClient.initFromEnv(allocator, io, environ_map);
    defer if (delegation_client) |*client| client.deinit();

    var job_client = try event_bus.DelegationClient.initFromEnvKey(allocator, io, environ_map, event_bus.shell_job_env_var_name);
    defer if (job_client) |*client| client.deinit();

    const ctx: ServerContext = .{
        .workspace = workspace,
        .mcp_manager = &mcp_mgr,
        .parking_lot = &parking_lot,
        .event_sender = if (event_sender != null) &event_sender.? else null,
        .delegation = if (delegation_client) |*client| client.bridge() else null,
        .job_bridge = if (job_client) |*client| client.bridge() else null,
    };

    return serveStdioSession(allocator, io, shutdown, ctx);
}

fn serveStdioSession(allocator: Allocator, io: Io, shutdown: WakePipe, ctx: ServerContext) !void {
    return serveStdioFds(allocator, io, shutdown, ctx, Io.File.stdin().handle, Io.File.stdout().handle);
}

fn serveStdioFds(
    allocator: Allocator,
    io: Io,
    shutdown: WakePipe,
    ctx: ServerContext,
    stdin_fd: std.posix.fd_t,
    stdout_fd: std.posix.fd_t,
) !void {
    const stdout_flags = std.c.fcntl(stdout_fd, std.posix.F.GETFL);
    if (stdout_flags < 0) return error.WriteFailed;
    const nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
    if (std.c.fcntl(stdout_fd, std.posix.F.SETFL, stdout_flags | nonblock) < 0) return error.WriteFailed;
    defer _ = std.c.fcntl(stdout_fd, std.posix.F.SETFL, stdout_flags);

    var worker_done = WakePipe.init();
    defer worker_done.deinit();
    if (worker_done.readFd() == null) return error.WakePipeFailed;

    var session: StdioSession = .{
        .allocator = allocator,
        .io = io,
        .ctx = ctx,
        .shutdown = shutdown,
        .worker_done = worker_done,
        .stdin_fd = stdin_fd,
        .stdout_fd = stdout_fd,
    };
    defer session.deinit();
    const worker = try std.Thread.spawn(.{}, StdioSession.runWorker, .{&session});
    const read_result = session.readRequests();
    if (read_result) |reason| {
        switch (reason) {
            .eof => {
                session.finishInput();
                session.waitForDrainOrShutdown();
            },
            .shutdown => session.stop(),
        }
    } else |_| {
        session.stop();
    }
    worker.join();
    _ = try read_result;
    if (session.worker_error) |err| return err;
}

pub fn handleRequestLine(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    raw_line: []const u8,
) error{OutOfMemory}!?[]u8 {
    return handleRequestLineWithContext(allocator, io, .{ .workspace = workspace }, raw_line);
}

pub fn handleRequestLineWithContext(
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    raw_line: []const u8,
) error{OutOfMemory}!?[]u8 {
    return switch (try parseIncomingLine(allocator, raw_line)) {
        .ignore => null,
        .parse_error => try buildErrorResponse(allocator, "null", -32700, "Parse error"),
        .cancel => |c| {
            c.parsed.deinit();
            return null;
        },
        .request => |req| {
            defer req.parsed.deinit();
            return handleRequestObject(allocator, io, ctx, req.parsed.value.object, req.id);
        },
    };
}

fn handleRequestObject(
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    obj: std.json.ObjectMap,
    id_val: std.json.Value,
) error{OutOfMemory}!?[]u8 {
    const id_json = try std.json.Stringify.valueAlloc(allocator, id_val, .{});
    defer allocator.free(id_json);

    const method = jsonStringArg(obj, "method") orelse "";
    if (std.mem.eql(u8, method, "initialize")) {
        const build_options = @import("build_options");
        return try buildResultResponse(allocator, id_json, .{
            .protocolVersion = "2025-03-26",
            .capabilities = .{ .tools = stdio_rpc.EmptyObject{} },
            .serverInfo = .{
                .name = "simplex",
                .version = build_options.version,
            },
        });
    }
    if (std.mem.eql(u8, method, "ping")) {
        return try buildResultResponse(allocator, id_json, stdio_rpc.EmptyObject{});
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        return try buildToolsListResponse(allocator, id_json, ctx);
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        const params_val = obj.get("params") orelse return try buildErrorResponse(allocator, id_json, -32602, "Missing params");
        if (params_val != .object) return try buildErrorResponse(allocator, id_json, -32602, "Invalid params");
        const tool_name = jsonStringArg(params_val.object, "name") orelse "";
        const args_obj = jsonObjectArg(params_val.object, "arguments");

        const call_result = dispatchToolCall(allocator, io, ctx, tool_name, args_obj) catch |err| {
            const err_text = try std.fmt.allocPrint(allocator, "Tool call failed: {s}", .{@errorName(err)});
            defer allocator.free(err_text);
            return try buildToolTextResponse(allocator, id_json, err_text, true);
        };
        defer allocator.free(call_result.text);
        return try buildToolTextResponse(allocator, id_json, call_result.text, call_result.is_error);
    }

    return try buildErrorResponse(allocator, id_json, -32601, "Method not found");
}

const ToolCallOutput = struct {
    text: []u8,
    is_error: bool = false,
};

fn dispatchToolCall(
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    tool_name: []const u8,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    if (ctx.worker != null and !std.mem.eql(u8, tool_name, "codemode")) {
        return errorToolOutput(allocator, "Only codemode is available to delegated ACP workers");
    }
    if (std.mem.eql(u8, tool_name, "codemode")) {
        return handleCodemodeTool(allocator, io, ctx, args_obj);
    }
    if (std.mem.eql(u8, tool_name, "park")) {
        return handleParkTool(allocator, io, ctx, args_obj);
    }
    if (std.mem.startsWith(u8, tool_name, "recall_") and ctx.disable_recall) {
        return errorToolOutput(allocator, "recall tools are disabled for evidence-only review workers");
    }
    if (std.mem.eql(u8, tool_name, "recall_search")) {
        return handleRecallSearchTool(allocator, io, ctx.workspace, args_obj);
    }
    if (std.mem.eql(u8, tool_name, "recall_read_event")) {
        return handleRecallReadEventTool(allocator, io, ctx.workspace, args_obj);
    }
    if (std.mem.eql(u8, tool_name, "recall_read_turn")) {
        return handleRecallReadTurnTool(allocator, io, ctx.workspace, args_obj);
    }
    return .{
        .text = try std.fmt.allocPrint(allocator, "Unknown tool: {s}", .{tool_name}),
        .is_error = true,
    };
}

fn errorToolOutput(allocator: Allocator, message: []const u8) error{OutOfMemory}!ToolCallOutput {
    return .{
        .text = try allocator.dupe(u8, message),
        .is_error = true,
    };
}

fn jsonStringArg(args: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = args.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn jsonObjectArg(args: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const value = args.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

fn jsonNonNegIntArg(args: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = args.get(key) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return @intCast(value.integer);
}

const SocketObserver = struct {
    allocator: Allocator,
    sender: *event_bus.EventSender,

    fn onStart(raw_ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self_obs: *SocketObserver = @ptrCast(@alignCast(raw_ctx));
        defer card.deinit(self_obs.allocator);
        self_obs.sender.send(.started, card);
    }

    fn onFinish(raw_ctx: *anyopaque, card: tools_mod.ToolCard) void {
        const self_obs: *SocketObserver = @ptrCast(@alignCast(raw_ctx));
        defer card.deinit(self_obs.allocator);
        self_obs.sender.send(.finished, card);
    }

    fn onDelegationQueued(raw_ctx: *anyopaque, queued: codemode_mod.DelegationQueued) void {
        const self_obs: *SocketObserver = @ptrCast(@alignCast(raw_ctx));
        self_obs.sender.sendDelegationQueued(queued);
    }
};

fn handleCodemodeTool(
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    const args = args_obj orelse return errorToolOutput(allocator, "Missing arguments: code");
    const code = jsonStringArg(args, "code") orelse "";
    if (std.mem.trim(u8, code, " \t\r\n").len == 0) {
        return errorToolOutput(allocator, "Expected non-empty string 'code' argument");
    }

    if (ctx.worker) |worker| {
        const result = try worker.onCall(worker.ctx, allocator, "codemode", &.{
            .{ .string = code },
            .{ .string = jsonStringArg(args, "reasoning") orelse "" },
        });
        return switch (result) {
            .json => |json| .{ .text = json },
            .started => |started| unexpected: {
                allocator.free(started.json);
                started.queued.deinit(allocator);
                break :unexpected try errorToolOutput(allocator, "Unexpected delegation result from ACP worker bridge");
            },
            .err => |err| .{ .text = err.message, .is_error = true },
        };
    }

    var sock_obs: SocketObserver = undefined;
    var host_obs: ?codemode_mod.HostObserver = null;
    if (ctx.event_sender) |sender| {
        sock_obs = .{ .allocator = allocator, .sender = sender };
        host_obs = .{
            .ctx = &sock_obs,
            .onToolStarted = SocketObserver.onStart,
            .onToolFinished = SocketObserver.onFinish,
            .onDelegationQueued = SocketObserver.onDelegationQueued,
        };
    }
    var cancelled = std.atomic.Value(bool).init(false);
    const exec_res = try codemode_mod.execute(allocator, io, code, .{
        .workspace = ctx.workspace,
        .cancelled = ctx.cancelled orelse &cancelled,
        .mcp = ctx.mcp_manager,
        .observer = host_obs,
        .delegation = ctx.delegation,
        .job_bridge = ctx.job_bridge,
    });
    defer exec_res.deinit(allocator);
    const clean_text = try turn_policy.stripChatTemplateTokens(allocator, exec_res.value);
    return .{
        .text = clean_text,
        .is_error = exec_res.failed,
    };
}

fn handleParkTool(
    allocator: Allocator,
    io: Io,
    ctx: ServerContext,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    const lot = ctx.parking_lot orelse return errorToolOutput(allocator, "Parking lot is unavailable");
    const args_json = if (args_obj) |ao|
        try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = ao }, .{})
    else
        try allocator.dupe(u8, "{}");
    defer allocator.free(args_json);
    var cancelled = std.atomic.Value(bool).init(false);
    const exec = try tools_mod.executeToolCallWithParkingLot(allocator, io, .{
        .id = @constCast("mcp_park"),
        .name = @constCast("park"),
        .arguments = args_json,
    }, ctx.cancelled orelse &cancelled, lot);
    allocator.free(exec.output_preview);
    return .{
        .text = exec.output_json,
        .is_error = !exec.ok,
    };
}

fn parseRecallSearchOptions(args_obj: ?std.json.ObjectMap) recall.QueryOptions {
    var opts = recall.QueryOptions{};
    const args = args_obj orelse return opts;
    if (jsonStringArg(args, "query")) |q| opts.query = q;
    if (args.get("limit")) |v| {
        if (v == .integer and v.integer > 0) opts.limit = @intCast(@min(v.integer, 25));
    }
    if (jsonStringArg(args, "session_id")) |sid| {
        if (sid.len > 0) opts.session_id = sid;
    }
    if (jsonStringArg(args, "lineage_root_id")) |id| {
        if (id.len > 0) opts.lineage_root_id = id;
    }
    if (jsonStringArg(args, "git_branch")) |branch| {
        if (branch.len > 0) opts.git_branch = branch;
    }
    if (jsonStringArg(args, "kind")) |kind_str| {
        if (kind_str.len > 0) opts.kind = parseEventKind(kind_str);
    }
    return opts;
}

fn handleRecallSearchTool(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    const hits = try recall.search(allocator, io, workspace, parseRecallSearchOptions(args_obj));
    defer {
        for (hits) |h| h.deinit(allocator);
        allocator.free(hits);
    }

    const HitJson = struct {
        session_id: []const u8,
        offset: u64,
        seq: u64,
        turn_id: ?u64,
        timestamp_ms: i64,
        kind: []const u8,
        git_branch: ?[]const u8,
        score: f64,
        snippet: []const u8,
        stdout_blob: ?[]const u8,
        stderr_blob: ?[]const u8,
    };
    const rows = try allocator.alloc(HitJson, hits.len);
    defer allocator.free(rows);
    for (hits, 0..) |h, i| {
        rows[i] = .{
            .session_id = h.session_id,
            .offset = h.offset,
            .seq = h.seq,
            .turn_id = h.turn_id,
            .timestamp_ms = h.timestamp_ms,
            .kind = @tagName(h.kind),
            .git_branch = h.git_branch,
            .score = h.score,
            .snippet = h.snippet,
            .stdout_blob = h.stdout_blob,
            .stderr_blob = h.stderr_blob,
        };
    }
    return .{ .text = try std.json.Stringify.valueAlloc(allocator, rows, .{}) };
}

const SessionTargetResult = union(enum) {
    ok: struct {
        session_id: []const u8,
        value: u64,
    },
    err: []const u8,
};

fn parseSessionTarget(comptime field_name: []const u8, args_obj: ?std.json.ObjectMap) SessionTargetResult {
    const args = args_obj orelse return .{ .err = "Missing arguments: session_id and " ++ field_name };
    const sid = jsonStringArg(args, "session_id") orelse "";
    const value = jsonNonNegIntArg(args, field_name) orelse {
        return .{ .err = "Expected string session_id and non-negative integer " ++ field_name };
    };
    if (sid.len == 0) {
        return .{ .err = "Expected string session_id and non-negative integer " ++ field_name };
    }
    return .{ .ok = .{ .session_id = sid, .value = value } };
}

fn handleRecallReadEventTool(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    const target = switch (parseSessionTarget("offset", args_obj)) {
        .ok => |t| t,
        .err => |msg| return errorToolOutput(allocator, msg),
    };
    const loaded = try recall.readEvent(allocator, io, workspace, target.session_id, target.value);
    defer loaded.deinit(allocator);
    return .{ .text = try std.json.Stringify.valueAlloc(allocator, loaded.parsed.value, .{}) };
}

fn handleRecallReadTurnTool(
    allocator: Allocator,
    io: Io,
    workspace: Dir,
    args_obj: ?std.json.ObjectMap,
) !ToolCallOutput {
    const target = switch (parseSessionTarget("turn_id", args_obj)) {
        .ok => |t| t,
        .err => |msg| return errorToolOutput(allocator, msg),
    };
    const events = try recall.readTurn(allocator, io, workspace, target.session_id, target.value);
    defer {
        for (events) |e| e.deinit(allocator);
        allocator.free(events);
    }
    const records = try allocator.alloc(event_log.Record, events.len);
    defer allocator.free(records);
    for (events, 0..) |e, i| records[i] = e.parsed.value;
    return .{ .text = try std.json.Stringify.valueAlloc(allocator, records, .{}) };
}

fn parseEventKind(name: []const u8) ?std.meta.Tag(event_log.Event) {
    return std.meta.stringToEnum(std.meta.Tag(event_log.Event), name);
}

fn buildResultResponse(allocator: Allocator, id_json: []const u8, result: anytype) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJson(allocator, .{
        .jsonrpc = "2.0",
        .id = stdio_rpc.RawJson{ .raw = id_json },
        .result = result,
    });
}

fn buildToolTextResponse(allocator: Allocator, id_json: []const u8, text: []const u8, is_error: bool) error{OutOfMemory}![]u8 {
    const TextPart = struct {
        type: []const u8 = "text",
        text: []const u8,
    };
    const parts = [_]TextPart{.{ .text = text }};
    return buildResultResponse(allocator, id_json, .{
        .content = &parts,
        .isError = is_error,
    });
}

fn buildErrorResponse(allocator: Allocator, id_json: []const u8, code: i64, message: []const u8) error{OutOfMemory}![]u8 {
    return stdio_rpc.encodeJson(allocator, .{
        .jsonrpc = "2.0",
        .id = stdio_rpc.RawJson{ .raw = id_json },
        .@"error" = .{
            .code = code,
            .message = message,
        },
    });
}

fn buildToolsListResponse(
    allocator: Allocator,
    id_json: []const u8,
    ctx: ServerContext,
) error{OutOfMemory}![]u8 {
    const inventory: ?[]u8 = if (ctx.mcp_manager) |mgr| try mgr.formatPromptInventory(allocator) else null;
    defer if (inventory) |inv| allocator.free(inv);

    const base_desc: []const u8 = if (ctx.worker != null)
        (if (ctx.disable_recall) worker_tool_description_no_recall else worker_tool_description)
    else if (ctx.delegation != null)
        assistant_codemode_tool_description
    else
        codemode_tool_description;
    const codemode_desc: []u8 = if (ctx.worker == null and inventory != null)
        try std.fmt.allocPrint(allocator, "{s} {s}", .{ base_desc, inventory.? })
    else
        try allocator.dupe(u8, base_desc);
    defer allocator.free(codemode_desc);

    const codemode_tool = try stdio_rpc.encodeJson(allocator, .{
        .name = "codemode",
        .description = codemode_desc,
        .inputSchema = stdio_rpc.RawJson{ .raw = codemode_input_schema_json },
    });
    defer allocator.free(codemode_tool);

    const tools_array = if (ctx.worker != null)
        try std.fmt.allocPrint(allocator, "[{s}]", .{codemode_tool})
    else if (ctx.disable_recall)
        try std.fmt.allocPrint(allocator, "[{s},{s}]", .{ codemode_tool, park_tool_schema_json })
    else
        try std.fmt.allocPrint(
            allocator,
            "[{s},{s},{s}]",
            .{ codemode_tool, park_tool_schema_json, recall_tools_schema_json },
        );
    defer allocator.free(tools_array);

    return buildResultResponse(allocator, id_json, .{
        .tools = stdio_rpc.RawJson{ .raw = tools_array },
    });
}

const park_tool_schema_json =
    \\{"name":"park","description":"Manage the turn's parking lot for follow-up user messages. When a new user message arrives mid-turn (or a secondary request should wait), either steer and address it right away or park it with action=\"add\". Clear each parked item with action=\"clear\" once addressed.","inputSchema":{"type":"object","properties":{"reasoning":{"type":"string","description":"Concise Markdown summary explaining why you are parking, listing, or clearing this item."},"action":{"type":"string","enum":["add","clear","list"],"description":"Action on the parking lot: add a message to hold for later in this turn, clear an addressed item (by id, or omit id to clear all), or list parked items. Defaults to add."},"message":{"type":"string","description":"The user message or follow-up item to park (required when action is add)."},"id":{"type":"integer","description":"Parked item ID to clear (optional when action is clear; omit to clear all)."}}}}
;

const worker_tool_description =
    "Run async JavaScript through the job's Simplex workspace tools: bash, readFile, writeFile, recall, mcp, and delegate.progress, delegate.question, delegate.split, delegate.finish, delegate.wake, delegate.wakeNow, delegate.snooze, and delegate.handoff. Return a value to send it back as the tool result.";

const worker_tool_description_no_recall =
    "Run async JavaScript through the job's Simplex workspace tools: bash, readFile, writeFile, mcp, and delegate.progress, delegate.question, delegate.split, delegate.finish, delegate.wake, delegate.wakeNow, delegate.snooze, and delegate.handoff. Return a value to send it back as the tool result.";

const assistant_codemode_tool_description =
    "Run an async JavaScript function body in Simplex Assistant's QuickJS sandbox (top-level await, Promise.all, Promise.allSettled). " ++
    "Primary Assistant API (keep the foreground chat unblocked — delegate code edits, builds, tests, git ops, external fetches, and multi-step work immediately): " ++
    "delegate.{start({title?, goal, place?, cwd?, recipient?, nextAction?, isolation?, model?, thinking?, gates?: [{name, cmd, timeoutMs?, onFail?, required?}], maxGateRetries?, packet?: {refs?, stopCondition?, stateFile?}, attention?: 'ambient' | 'interrupting'}), list(), open(id, opts?), steer(id, instruction), done(id), cancel(id), status(), models({provider?}?), wake({goal, place?, recipient?, nextAction?, inMs?, at?, everyMs?, cron?, after?, evidenceOnly?, when?}), wakeNow(id), snooze(id, inMs), handoff({goal, place?, recipient?, nextAction?, refs?, stopCondition?, stateFile?})}. " ++
    "Quick inline helpers (<15s read-only lookups or explicit USER.md edits only): " ++
    "await bash(command, opts?), await recall(query, limit = 5), await mcp.{servers(), search(query, opts?), describe(server, tool), call(server, tool, args?)}, readFile(path), and writeFile(path, content). " ++
    "Return a value to pass back as the tool result.";

const codemode_tool_description =
    "Run an async JavaScript function body in Simplex's QuickJS sandbox (supports top-level await, Promise.all, and Promise.allSettled) with async host functions: " ++
    "await bash(command, opts?) -> {exitCode, timedOut, timeoutReason, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob, stderrBlob}, " ++
    "bash opts.background returns a turn-owned jobId immediately; opts.waitMs yields only if the command is still running. " ++
    "Use jobs.list(), jobs.status(id), jobs.tail(id, bytes?), jobs.send(id, text, close?), and jobs.kill(id) in the same turn. " ++
    "await recall(query, limit = 5) -> [{sessionId, offset, seq, turnId, timestampMs, kind, score, text, stdoutBlob, stderrBlob}], " ++
    "and await mcp.{servers(), search(query, opts?), describe(server, tool), call(server, tool, args?)} for Simplex's proxied MCP servers, plus synchronous readFile(path) and writeFile(path, content). " ++
    "Return a value to pass back as the tool result.";

const codemode_input_schema_json =
    \\{"type":"object","properties":{"code":{"type":"string","description":"Async JavaScript function body (supports top-level await and Promise.all) executed in a fresh QuickJS sandbox. Return a value to send back as the tool result."},"reasoning":{"type":"string","description":"Optional short imperative description of what the script does."}},"required":["code"]}
;

const recall_tools_schema_json =
    \\{"name":"recall_search","description":"Search past Simplex session logs in this workspace by lexical keywords or recency.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Search query (empty returns most recent events)."},"limit":{"type":"integer","description":"Maximum number of hits (1-25, default 5)."},"kind":{"type":"string","description":"Optional event kind filter (user_request, model_reply, bash_call, bash_result, mcp_call, mcp_result)."},"git_branch":{"type":"string","description":"Optional git branch filter."},"lineage_root_id":{"type":"string","description":"Optional delegation lineage root ID across handoffs."},"session_id":{"type":"string","description":"Optional session ID filter."}}}},{"name":"recall_read_event","description":"Read a specific Simplex journal event by session_id and byte offset.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string"},"offset":{"type":"integer"}},"required":["session_id","offset"]}},{"name":"recall_read_turn","description":"Read all Simplex journal events belonging to a turn by session_id and turn_id offset.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string"},"turn_id":{"type":"integer"}},"required":["session_id","turn_id"]}}
;

test "mcp serve handles initialize, tools/list, recall_search, recall_read_event, and recall_read_turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "agy",
        .model = "gemini-4-neon",
        .git_branch = "main",
    });
    defer writer.close();
    const sid = try allocator.dupe(u8, writer.currentSessionId());
    defer allocator.free(sid);

    const req_off = try writer.append(.{ .user_request = .{ .text = "Diagnose ECONNRESET timeout in cache" } });
    _ = try writer.append(.{ .model_reply = .{
        .model = "gemini-4-neon",
        .provider = "agy",
        .kind = .answer,
        .text = "Fixed ECONNRESET retry backoff.",
        .request = req_off,
        .final = true,
    } });

    const init_reply = (try handleRequestLine(allocator, io, tmp.dir, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")).?;
    defer allocator.free(init_reply);
    try std.testing.expect(std.mem.indexOf(u8, init_reply, "\"protocolVersion\":\"2025-03-26\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, init_reply, "\"capabilities\":{\"tools\":{}}") != null);

    const ping_reply = (try handleRequestLine(allocator, io, tmp.dir, "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"ping\"}")).?;
    defer allocator.free(ping_reply);
    try std.testing.expect(std.mem.indexOf(u8, ping_reply, "\"result\":{}") != null);

    try std.testing.expect((try handleRequestLine(allocator, io, tmp.dir, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);

    const list_reply = (try handleRequestLine(allocator, io, tmp.dir, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    defer allocator.free(list_reply);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall_search") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall_read_event") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "recall_read_turn") != null);

    const search_reply = (try handleRequestLine(allocator, io, tmp.dir, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"recall_search\",\"arguments\":{\"query\":\"ECONNRESET\",\"limit\":5}}}")).?;
    defer allocator.free(search_reply);
    try std.testing.expect(std.mem.indexOf(u8, search_reply, "ECONNRESET") != null);
    try std.testing.expect(std.mem.indexOf(u8, search_reply, "\"isError\":false") != null);

    const read_ev_req = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"recall_read_event\",\"arguments\":{{\"session_id\":\"{s}\",\"offset\":{d}}}}}}}",
        .{ sid, req_off },
    );
    defer allocator.free(read_ev_req);
    const read_ev_reply = (try handleRequestLine(allocator, io, tmp.dir, read_ev_req)).?;
    defer allocator.free(read_ev_reply);
    try std.testing.expect(std.mem.indexOf(u8, read_ev_reply, "Diagnose ECONNRESET") != null);

    const read_turn_req = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{{\"name\":\"recall_read_turn\",\"arguments\":{{\"session_id\":\"{s}\",\"turn_id\":{d}}}}}}}",
        .{ sid, req_off },
    );
    defer allocator.free(read_turn_req);
    const read_turn_reply = (try handleRequestLine(allocator, io, tmp.dir, read_turn_req)).?;
    defer allocator.free(read_turn_reply);
    try std.testing.expect(std.mem.indexOf(u8, read_turn_reply, "Fixed ECONNRESET retry backoff") != null);
}

test "mcp serve exposes codemode with bash, recall, and proxied stdio MCP calls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fake_mcp_py =
        \\import json, sys
        \\for raw in sys.stdin:
        \\    raw = raw.strip()
        \\    if not raw:
        \\        continue
        \\    msg = json.loads(raw)
        \\    mid = msg.get("id")
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":"2025-03-26","capabilities":{"tools":{}},"serverInfo":{"name":"fake_echo","version":"0.1"}}}), flush=True)
        \\    elif method == "tools/list":
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"tools":[{"name":"greet","description":"Greet a caller by name","inputSchema":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}}]}}), flush=True)
        \\    elif method == "tools/call":
        \\        args = msg.get("params", {}).get("arguments", {})
        \\        name = args.get("name", "world")
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"content":[{"type":"text","text":"Hello, " + name}],"isError":False}}), flush=True)
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_echo_mcp.py", .data = fake_mcp_py });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_echo_mcp.py" });
    defer allocator.free(script_path);

    const script_json = try std.json.Stringify.valueAlloc(allocator, script_path, .{});
    defer allocator.free(script_json);
    const mcp_json = try std.fmt.allocPrint(
        allocator,
        "{{\"mcpServers\":{{\"fake_echo\":{{\"command\":\"python3\",\"args\":[{s}]}}}}}}",
        .{script_json},
    );
    defer allocator.free(mcp_json);
    try tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data = mcp_json });

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "agy",
        .model = "gemini-4-neon",
    });
    defer writer.close();
    _ = try writer.append(.{ .user_request = .{ .text = "Locate canary-recall-needle in logs" } });

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const loaded_cfg = try mcp_config_mod.load(allocator, io, null, dir_path);
    var mgr = try mcp_manager_mod.Manager.init(allocator, io, loaded_cfg, null, &host_env, tmp.dir);
    defer mgr.deinit();

    const ctx: ServerContext = .{
        .workspace = tmp.dir,
        .mcp_manager = &mgr,
    };

    const list_reply = (try handleRequestLineWithContext(allocator, io, ctx, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    defer allocator.free(list_reply);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "\"name\":\"codemode\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "fake_echo") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "\"name\":\"greet\"") == null);

    const js_code =
        \\const b = await bash("printf 'hi-from-bash'");
        \\const r = await recall("canary-recall-needle", 5);
        \\const servers = (await mcp.servers()).map(s => s.name);
        \\const desc = await mcp.describe("fake_echo", "greet");
        \\const hits = await mcp.search("greet", { server: "fake_echo" });
        \\const call = await mcp.call("fake_echo", "greet", { name: "Simplex" });
        \\return {
        \\  bash: b.stdout,
        \\  recallCount: r.length,
        \\  servers,
        \\  hitTool: hits.length > 0 ? hits[0].tool : null,
        \\  descTool: desc.tool,
        \\  greeting: call.text,
        \\};
    ;
    const call_req = try std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = 2,
        .method = "tools/call",
        .params = .{
            .name = "codemode",
            .arguments = .{
                .code = js_code,
                .reasoning = "Exercise bash, recall, and proxied MCP inside codemode",
            },
        },
    }, .{});
    defer allocator.free(call_req);

    const call_reply = (try handleRequestLineWithContext(allocator, io, ctx, call_req)).?;
    defer allocator.free(call_reply);
    const parsed_reply = try std.json.parseFromSlice(std.json.Value, allocator, call_reply, .{});
    defer parsed_reply.deinit();
    const res_obj = parsed_reply.value.object.get("result").?.object;
    const reply_text = res_obj.get("content").?.array.items[0].object.get("text").?.string;
    if (res_obj.get("isError").?.bool) {
        std.debug.print("unexpected codemode error: {s}\n", .{reply_text});
        return error.TestUnexpectedResult;
    }
    const payload = try std.json.parseFromSlice(std.json.Value, allocator, reply_text, .{});
    defer payload.deinit();
    try std.testing.expectEqualStrings("hi-from-bash", payload.value.object.get("bash").?.string);
    try std.testing.expectEqual(@as(i64, 1), payload.value.object.get("recallCount").?.integer);
    try std.testing.expectEqualStrings("fake_echo", payload.value.object.get("servers").?.array.items[0].string);
    try std.testing.expectEqualStrings("greet", payload.value.object.get("hitTool").?.string);
    try std.testing.expectEqualStrings("greet", payload.value.object.get("descTool").?.string);
    try std.testing.expectEqualStrings("Hello, Simplex", payload.value.object.get("greeting").?.string);

    const empty_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"   \"}}}";
    const empty_reply = (try handleRequestLineWithContext(allocator, io, ctx, empty_req)).?;
    defer allocator.free(empty_reply);
    try std.testing.expect(std.mem.indexOf(u8, empty_reply, "\"isError\":true") != null);

    const throw_req = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"throw new Error('boom-from-js');\"}}}";
    const throw_reply = (try handleRequestLineWithContext(allocator, io, ctx, throw_req)).?;
    defer allocator.free(throw_reply);
    try std.testing.expect(std.mem.indexOf(u8, throw_reply, "\"isError\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, throw_reply, "boom-from-js") != null);
}

test "filterSelfProxyingServers drops recursive simplex mcp serve entries while keeping external servers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg_json =
        \\{
        \\  "mcpServers": {
        \\    "simplex": { "command": "/usr/local/bin/simplex-agent", "args": ["mcp", "serve"] },
        \\    "external": { "command": "python3", "args": ["server.py"] }
        \\  }
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data = cfg_json });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var loaded = try mcp_config_mod.load(allocator, io, null, dir_path);
    defer loaded.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), loaded.servers.len);
    try filterSelfProxyingServers(allocator, &loaded);
    try std.testing.expectEqual(@as(usize, 1), loaded.servers.len);
    try std.testing.expectEqualStrings("external", loaded.servers[0].name);
}

test "mcp serve exposes park tool for add, list, and clear while omitting park for delegated workers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var lot = tools_mod.ParkingLot{};
    defer lot.deinit(allocator);
    const ctx: ServerContext = .{
        .workspace = tmp.dir,
        .parking_lot = &lot,
    };

    const list_reply = (try handleRequestLineWithContext(allocator, io, ctx, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    defer allocator.free(list_reply);
    try std.testing.expect(std.mem.indexOf(u8, list_reply, "\"name\":\"park\"") != null);

    const add_reply = (try handleRequestLineWithContext(allocator, io, ctx, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"park\",\"arguments\":{\"action\":\"add\",\"message\":\"check failing tests\",\"reasoning\":\"Defer follow-up\"}}}")).?;
    defer allocator.free(add_reply);
    try std.testing.expect(std.mem.indexOf(u8, add_reply, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, add_reply, "\\\"parked_count\\\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, add_reply, "check failing tests") != null);
    try std.testing.expectEqual(@as(usize, 1), lot.count());

    const clear_reply = (try handleRequestLineWithContext(allocator, io, ctx, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"park\",\"arguments\":{\"action\":\"clear\",\"id\":1,\"reasoning\":\"Addressed follow-up\"}}}")).?;
    defer allocator.free(clear_reply);
    try std.testing.expect(std.mem.indexOf(u8, clear_reply, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, clear_reply, "\\\"parked_count\\\":0") != null);
    try std.testing.expectEqual(@as(usize, 0), lot.count());

    const dummy_worker_fn = struct {
        fn onCall(
            _: *anyopaque,
            _: Allocator,
            _: []const u8,
            _: []const std.json.Value,
        ) error{OutOfMemory}!codemode_mod.DelegationCallResult {
            return error.OutOfMemory;
        }
    }.onCall;
    var dummy_state: u8 = 0;
    const worker_ctx: ServerContext = .{
        .workspace = tmp.dir,
        .parking_lot = &lot,
        .worker = .{ .ctx = &dummy_state, .onCall = dummy_worker_fn },
    };

    const worker_list = (try handleRequestLineWithContext(allocator, io, worker_ctx, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/list\"}")).?;
    defer allocator.free(worker_list);
    try std.testing.expect(std.mem.indexOf(u8, worker_list, "\"name\":\"codemode\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, worker_list, "\"name\":\"park\"") == null);

    const worker_park = (try handleRequestLineWithContext(allocator, io, worker_ctx, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"park\",\"arguments\":{\"action\":\"add\",\"message\":\"blocked\"}}}")).?;
    defer allocator.free(worker_park);
    try std.testing.expect(std.mem.indexOf(u8, worker_park, "\"isError\":true") != null);
}

test "mcp serve codemode streams nested bash and recall cards over SIMPLEX_EVENT_SOCKET" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var ev_server = try event_bus.EventServer.init(allocator, io);
    defer ev_server.deinit();
    var ev_sender = try event_bus.EventSender.initFromPath(allocator, io, ev_server.socketPath());
    defer ev_sender.deinit();

    const ctx: ServerContext = .{
        .workspace = tmp.dir,
        .event_sender = &ev_sender,
    };

    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"codemode\",\"arguments\":{\"reasoning\":\"Run echo and recall\",\"code\":\"const b = await bash('printf nested-ok'); const r = await recall('missing', 2); return { out: b.stdout, hits: r.length };\"}}}";
    const reply = (try handleRequestLineWithContext(allocator, io, ctx, req)).?;
    defer allocator.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "nested-ok") != null);

    var events: std.ArrayList(event_bus.NestedToolEvent) = .empty;
    defer {
        for (events.items) |ev| ev.deinit(allocator);
        events.deinit(allocator);
    }

    var tries: usize = 0;
    while (events.items.len < 3 and tries < 50) : (tries += 1) {
        var fds: [8]std.posix.pollfd = undefined;
        const n = ev_server.appendPollFds(&fds, 0);
        _ = std.posix.poll(fds[0..n], 20) catch 0;
        try ev_server.drainEvents(&events);
    }

    try std.testing.expectEqual(@as(usize, 3), events.items.len);
    try std.testing.expectEqual(event_bus.EventKind.started, events.items[0].kind);
    try std.testing.expectEqualStrings("bash", events.items[0].card.tool_name);
    try std.testing.expectEqual(@as(u8, 1), events.items[0].card.depth);

    try std.testing.expectEqual(event_bus.EventKind.finished, events.items[1].kind);
    try std.testing.expectEqualStrings("bash", events.items[1].card.tool_name);
    try std.testing.expectEqualStrings("nested-ok", events.items[1].card.output);
    try std.testing.expectEqual(@as(?i32, 0), events.items[1].card.exit_code);

    try std.testing.expectEqual(event_bus.EventKind.finished, events.items[2].kind);
    try std.testing.expectEqualStrings("recall", events.items[2].card.tool_name);
    try std.testing.expectEqual(@as(u8, 1), events.items[2].card.depth);
}

test "mcp serve codemode bridges delegate.start and delegate.done over SIMPLEX_DELEGATE_SOCKET" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const assistant_mod = @import("../assistant/runner.zig");
    const provider_mod = @import("../providers/provider.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const steps = [_]provider_mod.ScriptedChatProvider.Step{.{ .reply = "Done." }};
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var runner = assistant_mod.AssistantRunner.initInMemory(allocator, io, .{ .provider = scripted.chatProvider() });
    defer runner.deinit();

    const dlg_server = try event_bus.DelegationServer.init(allocator, io, runner.foregroundBridge());
    defer dlg_server.deinit();

    var dlg_client = try event_bus.DelegationClient.initFromPath(allocator, io, dlg_server.socketPath());
    defer dlg_client.deinit();

    var ev_server = try event_bus.EventServer.init(allocator, io);
    defer ev_server.deinit();
    var ev_sender = try event_bus.EventSender.initFromPath(allocator, io, ev_server.socketPath());
    defer ev_sender.deinit();

    const ctx: ServerContext = .{
        .workspace = tmp.dir,
        .event_sender = &ev_sender,
        .delegation = dlg_client.bridge(),
    };

    const start_req =
        \\{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"codemode","arguments":{"reasoning":"Delegate audit","code":"return delegate.start({ title: 'Audit logs', goal: 'Inspect logs', isolation: 'readonly' });"}}}
    ;
    const start_reply = (try handleRequestLineWithContext(allocator, io, ctx, start_req)).?;
    defer allocator.free(start_reply);
    try std.testing.expect(std.mem.indexOf(u8, start_reply, "dlg_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, start_reply, "\"isError\":false") != null);

    var events: std.ArrayList(event_bus.NestedToolEvent) = .empty;
    defer {
        for (events.items) |ev| ev.deinit(allocator);
        events.deinit(allocator);
    }
    var tries: usize = 0;
    while (events.items.len < 1 and tries < 50) : (tries += 1) {
        var fds: [8]std.posix.pollfd = undefined;
        const n = ev_server.appendPollFds(&fds, 0);
        _ = std.posix.poll(fds[0..n], 20) catch 0;
        try ev_server.drainEvents(&events);
    }
    try std.testing.expect(events.items.len >= 1);
    try std.testing.expectEqual(event_bus.EventKind.delegation_queued, events.items[0].kind);
    try std.testing.expectEqualStrings("dlg_1", events.items[0].queued.?.id);

    const claimed = (try runner.store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    try io.sleep(.fromMilliseconds(2), .awake);
    const stale = try runner.store.markStaleRunningJobs(1);
    defer {
        for (stale) |id| allocator.free(id);
        allocator.free(stale);
    }
    try std.testing.expectEqual(@as(usize, 1), stale.len);

    const done_req =
        \\{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"codemode","arguments":{"reasoning":"Clear lost worker","code":"return delegate.done('#1');"}}}
    ;
    const done_reply = (try handleRequestLineWithContext(allocator, io, ctx, done_req)).?;
    defer allocator.free(done_reply);
    try std.testing.expect(std.mem.indexOf(u8, done_reply, "handled") != null);
    try std.testing.expect(std.mem.indexOf(u8, done_reply, "\"isError\":false") != null);

    const snap = try runner.store.summarySnapshot();
    defer snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), snap.counts.contact_lost);
}

test "ACP-owned shell jobs survive MCP requests and are reaped when the ACP turn ends" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const AcpClient = @import("../acp/client.zig").AcpClient;
    const bash_mod = @import("../agent/bash.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    var client = try AcpClient.init(allocator, io, .{ .cwd = cwd });
    defer client.deinit();
    const path = try client.ensureShellJobEndpoint();
    var remote = try event_bus.DelegationClient.initFromPath(allocator, io, path);
    defer remote.deinit();
    var cancelled: std.atomic.Value(bool) = .init(false);
    var scope: bash_mod.JobScope = .{ .allocator = allocator, .io = io, .cancelled = &cancelled };
    client.beginShellTurn(&scope);
    var closed = false;
    defer if (!closed) client.endShellTurn(&scope);
    const ctx: ServerContext = .{ .workspace = tmp.dir, .job_bridge = remote.bridge() };
    const start =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"codemode","arguments":{"code":"return await bash('echo $$; exec sleep 30', {waitMs: 70});"}}}
    ;
    const reply = (try handleRequestLineWithContext(allocator, io, ctx, start)).?;
    defer allocator.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply, "jobId") != null);
    const inspect =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"codemode","arguments":{"code":"const [job] = jobs.list(); for(let i=0; i<40 && !jobs.tail(job.jobId).stdout.trim(); i++) await bash('sleep 0.02'); return jobs.tail(job.jobId).stdout.trim();"}}}
    ;
    const tail = (try handleRequestLineWithContext(allocator, io, ctx, inspect)).?;
    defer allocator.free(tail);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, tail, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("result").?.object.get("content").?.array.items;
    const pid = try std.fmt.parseInt(std.posix.pid_t, content[0].object.get("text").?.string, 10);
    try std.posix.kill(pid, @fromBackingInt(@intCast(0)));
    client.endShellTurn(&scope);
    closed = true;
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
    const after = (try handleRequestLineWithContext(allocator, io, ctx, inspect)).?;
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "No active shell job turn") != null);
}

test "mcp tools/list advertises delegate-first codemode description when foreground delegation bridge is active" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const DummyBridge = struct {
        fn onCall(_: *anyopaque, alloc: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode_mod.DelegationCallResult {
            return .{ .json = try alloc.dupe(u8, "{}") };
        }
    };
    var token: u8 = 0;
    const bridge: codemode_mod.DelegationBridge = .{ .ctx = &token, .onCall = DummyBridge.onCall };
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}";

    const assistant_reply = (try handleRequestLineWithContext(allocator, io, .{ .workspace = tmp.dir, .delegation = bridge }, req)).?;
    defer allocator.free(assistant_reply);
    const dlg_pos = std.mem.indexOf(u8, assistant_reply, "delegate.{start") orelse return error.TestExpectedEqual;
    const list_pos = std.mem.indexOfPos(u8, assistant_reply, dlg_pos, "list()") orelse return error.TestExpectedEqual;
    const start_schema = assistant_reply[dlg_pos..list_pos];
    try std.testing.expect(std.mem.indexOf(u8, start_schema, "gates?:") != null);
    try std.testing.expect(std.mem.indexOf(u8, start_schema, "maxGateRetries?") != null);
    try std.testing.expect(std.mem.indexOf(u8, start_schema, "packet?: {refs?, stopCondition?, stateFile?}") != null);
    try std.testing.expect(std.mem.indexOf(u8, start_schema, "attention?: 'ambient' | 'interrupting'") != null);
    const bash_pos = std.mem.indexOf(u8, assistant_reply, "bash(") orelse return error.TestExpectedEqual;
    try std.testing.expect(dlg_pos < bash_pos);

    const plain_reply = (try handleRequestLineWithContext(allocator, io, .{ .workspace = tmp.dir }, req)).?;
    defer allocator.free(plain_reply);
    try std.testing.expect(std.mem.indexOf(u8, plain_reply, "delegate.{start") == null);

    const worker_reply = (try handleRequestLineWithContext(allocator, io, .{ .workspace = tmp.dir, .worker = bridge }, req)).?;
    defer allocator.free(worker_reply);
    try std.testing.expect(std.mem.indexOf(u8, worker_reply, "delegate.finish") != null);
    try std.testing.expect(std.mem.indexOf(u8, worker_reply, "recall_search") == null);
}

test "mcp worker with disable_recall omits recall_* tools, omits recall from codemode description, and rejects recall calls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const DummyBridge = struct {
        fn onCall(_: *anyopaque, alloc: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode_mod.DelegationCallResult {
            return .{ .json = try alloc.dupe(u8, "{}") };
        }
    };
    var token: u8 = 0;
    const bridge: codemode_mod.DelegationBridge = .{ .ctx = &token, .onCall = DummyBridge.onCall };

    const list_req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}";
    const worker_reply = (try handleRequestLineWithContext(allocator, io, .{
        .workspace = tmp.dir,
        .worker = bridge,
        .disable_recall = true,
    }, list_req)).?;
    defer allocator.free(worker_reply);
    try std.testing.expect(std.mem.indexOf(u8, worker_reply, "codemode") != null);
    try std.testing.expect(std.mem.indexOf(u8, worker_reply, "delegate.finish") != null);
    try std.testing.expect(std.mem.indexOf(u8, worker_reply, "recall_search") == null);
    try std.testing.expect(std.mem.indexOf(u8, worker_reply, "recall_read_event") == null);
    try std.testing.expect(std.mem.indexOf(u8, worker_reply, "recall_read_turn") == null);
    try std.testing.expect(std.mem.indexOf(u8, worker_reply, "recall") == null);

    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"recall_search\",\"arguments\":{\"query\":\"x\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"recall_read_event\",\"arguments\":{\"session_id\":\"s1\",\"offset\":0}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"recall_read_turn\",\"arguments\":{\"session_id\":\"s1\",\"turn_id\":0}}}",
    }) |call_req| {
        const call_reply = (try handleRequestLineWithContext(allocator, io, .{
            .workspace = tmp.dir,
            .worker = bridge,
            .disable_recall = true,
        }, call_req)).?;
        defer allocator.free(call_reply);
        try std.testing.expect(std.mem.indexOf(u8, call_reply, "\"isError\":true") != null);
    }

    const non_worker_reply = (try handleRequestLineWithContext(allocator, io, .{
        .workspace = tmp.dir,
        .disable_recall = true,
    }, list_req)).?;
    defer allocator.free(non_worker_reply);
    try std.testing.expect(std.mem.indexOf(u8, non_worker_reply, "recall_search") == null);
    try std.testing.expect(std.mem.indexOf(u8, non_worker_reply, "recall_read_event") == null);
    try std.testing.expect(std.mem.indexOf(u8, non_worker_reply, "recall_read_turn") == null);
}

test "serveStdioFds drains all queued requests and flushes responses cleanly on stdin EOF" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "agy",
        .model = "gemini-4-neon",
    });
    defer writer.close();
    _ = try writer.append(.{ .user_request = .{ .text = "Release v0.4.0 stdio eof drain check" } });

    var in_fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&in_fds));
    defer _ = std.c.close(in_fds[0]);

    var out_fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_fds));
    defer _ = std.c.close(out_fds[0]);

    const payload =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"recall_search\",\"arguments\":{\"query\":\"v0.4.0\",\"limit\":5}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}";

    var written: usize = 0;
    while (written < payload.len) {
        const n = std.c.write(in_fds[1], payload[written..].ptr, payload.len - written);
        try std.testing.expect(n > 0);
        written += @intCast(n);
    }
    _ = std.c.close(in_fds[1]);

    var shutdown = WakePipe.init();
    defer shutdown.deinit();

    try serveStdioFds(allocator, io, shutdown, .{ .workspace = tmp.dir }, in_fds[0], out_fds[1]);
    _ = std.c.close(out_fds[1]);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(out_fds[0], &buf, buf.len);
        if (n <= 0) break;
        try output.appendSlice(allocator, buf[0..@intCast(n)]);
    }

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, output.items, '\n');
    while (it.next()) |line| {
        if (line.len > 0) try lines.append(allocator, line);
    }

    try std.testing.expectEqual(@as(usize, 4), lines.items.len);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[0], "\"id\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[0], "\"protocolVersion\":\"2025-03-26\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[1], "\"id\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[1], "recall_search") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[2], "\"id\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[2], "stdio eof drain check") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[3], "\"id\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[3], "\"result\":{}") != null);
}
