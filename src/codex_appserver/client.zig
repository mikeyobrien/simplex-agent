const std = @import("std");
const acp_protocol = @import("../acp/protocol.zig");
const bridges_mod = @import("../external/bridges.zig");
const bash_mod = @import("../agent/bash.zig");
const codemode_mod = @import("../agent/codemode.zig");
const image = @import("../image.zig");
const protocol = @import("protocol.zig");
const provider_mod = @import("../providers/provider.zig");
const stdio_rpc = @import("../stdio_rpc.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const handshake_timeout_ms: i64 = 20_000;
const cancel_grace_ms: i64 = 2_500;
const poll_slice_ms: i32 = 50;
const max_model_pages: usize = 16;

pub const ClientError = bridges_mod.ClientError;
pub const PromptObserver = bridges_mod.PromptObserver;
pub const PromptOutcome = bridges_mod.PromptOutcome;
pub const ConfigObserver = bridges_mod.ConfigObserver;
pub const Worker = bridges_mod.Worker;
pub const SandboxMode = protocol.SandboxMode;
pub const ApprovalPolicy = protocol.ApprovalPolicy;

pub const fake_appserver_py = @embedFile("fake_appserver.py");

const safe_env_vars = [_][]const u8{
    "HOME",
    "CODEX_HOME",
    "USER",
    "LOGNAME",
    "SHELL",
    "PATH",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "TERM",
    "COLORTERM",
    "TMPDIR",
    "XDG_CONFIG_HOME",
    "XDG_CACHE_HOME",
    "XDG_DATA_HOME",
    "XDG_RUNTIME_DIR",
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "NO_PROXY",
    "http_proxy",
    "https_proxy",
    "no_proxy",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "NODE_EXTRA_CA_CERTS",
    "SIMPLEX_FAKE_CODEX_SCENARIO",
};

pub const Config = struct {
    binary: ?[]const u8 = null,
    extra_args: []const []const u8 = &.{},
    cwd: []const u8,
    host_environ: ?*const std.process.Environ.Map = null,
    mcp_recall_exe: ?[]const u8 = null,
    system_prompt_append: ?[]const u8 = null,
    sandbox: SandboxMode = .workspace_write,
    approval_policy: ApprovalPolicy = .never,
    ephemeral: bool = true,
    advisory_only: bool = false,
    delegation_bridge: ?codemode_mod.DelegationBridge = null,
    config_observer: ?ConfigObserver = null,
    worker: ?Worker = null,
};

pub fn resolveBinaryAlloc(
    allocator: Allocator,
    io: Io,
    explicit: ?[]const u8,
    env: ?*const std.process.Environ.Map,
) error{ OutOfMemory, NotFound }![]u8 {
    if (explicit) |bin| {
        const trimmed = std.mem.trim(u8, bin, " \t\r\n");
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    }
    if (env) |host| {
        if (host.get("SIMPLEX_CODEX_BIN")) |bin| {
            const trimmed = std.mem.trim(u8, bin, " \t\r\n");
            if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
        }
        if (host.get("PATH")) |path_env| {
            var iter = std.mem.splitScalar(u8, path_env, ':');
            while (iter.next()) |dir_part| {
                if (dir_part.len == 0) continue;
                const candidate = try std.fs.path.join(allocator, &.{ dir_part, "codex" });
                errdefer allocator.free(candidate);
                if (isExecutablePath(io, candidate)) return candidate;
                allocator.free(candidate);
            }
        }
        if (host.get("HOME")) |home| {
            if (home.len > 0) {
                const candidate = try std.fs.path.join(allocator, &.{ home, ".local", "bin", "codex" });
                errdefer allocator.free(candidate);
                if (isExecutablePath(io, candidate)) return candidate;
                allocator.free(candidate);
            }
        }
    }
    return error.NotFound;
}

pub fn isExecutablePath(io: Io, path: []const u8) bool {
    if (path.len == 0) return false;
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

pub fn buildSafeEnviron(
    allocator: Allocator,
    host_environ: ?*const std.process.Environ.Map,
    bridge_vars: []const acp_protocol.McpEnvVar,
) error{OutOfMemory}!std.process.Environ.Map {
    var env = std.process.Environ.Map.init(allocator);
    errdefer env.deinit();
    if (host_environ) |host| {
        for (safe_env_vars) |name| {
            if (host.get(name)) |val| {
                try env.put(name, val);
            }
        }
    }
    for (bridge_vars) |entry| {
        try env.put(entry.name, entry.value);
    }
    return env;
}

const ConnState = enum {
    disconnected,
    handshaking,
    ready,
};

const CodexTurn = union(enum) {
    awaiting_id: struct {
        req_id: u64,
        cancel_deadline_ms: ?i64 = null,
        cancel_is_timeout: bool = false,
    },
    running: struct {
        turn_id: []u8,
        steer_id: ?u64 = null,
    },
    interrupting: struct {
        turn_id: []u8,
        req_id: u64,
        deadline_ms: i64,
        is_timeout: bool = false,
    },

    fn deinit(self: *CodexTurn, allocator: Allocator) void {
        switch (self.*) {
            .awaiting_id => {},
            .running => |r| allocator.free(r.turn_id),
            .interrupting => |i| allocator.free(i.turn_id),
        }
    }

    fn turnId(self: CodexTurn) ?[]const u8 {
        return switch (self) {
            .awaiting_id => null,
            .running => |r| r.turn_id,
            .interrupting => |i| i.turn_id,
        };
    }

    fn isInterruptingOrQueued(self: CodexTurn) bool {
        return switch (self) {
            .awaiting_id => |a| a.cancel_deadline_ms != null,
            .running => false,
            .interrupting => true,
        };
    }

    fn interruptDeadlineMs(self: CodexTurn) ?i64 {
        return switch (self) {
            .awaiting_id => |a| a.cancel_deadline_ms,
            .running => null,
            .interrupting => |i| i.deadline_ms,
        };
    }

    fn interruptIsTimeout(self: CodexTurn) bool {
        return switch (self) {
            .awaiting_id => |a| a.cancel_is_timeout,
            .running => false,
            .interrupting => |i| i.is_timeout,
        };
    }

    fn steerId(self: CodexTurn) ?u64 {
        return switch (self) {
            .running => |r| r.steer_id,
            else => null,
        };
    }

    fn clearSteer(self: *CodexTurn) void {
        switch (self.*) {
            .running => |*r| r.steer_id = null,
            else => {},
        }
    }

    fn interruptReqId(self: CodexTurn) ?u64 {
        return switch (self) {
            .interrupting => |i| i.req_id,
            else => null,
        };
    }
};

pub const Client = struct {
    allocator: Allocator,
    io: Io,
    explicit_binary: ?[]u8,
    extra_args: [][]u8,
    cwd: []u8,
    host_environ: ?*const std.process.Environ.Map,
    mcp_recall_exe: ?[]u8,
    system_prompt_append: ?[]u8,
    sandbox: SandboxMode,
    approval_policy: ApprovalPolicy,
    ephemeral: bool,
    advisory_only: bool,
    stdio: stdio_rpc.Transport = .{},
    bridges: bridges_mod.BridgeServers,
    config_observer: ?ConfigObserver = null,
    worker: ?Worker = null,
    next_id: u64 = 1,
    conn_state: ConnState = .disconnected,
    thread_id: ?[]u8 = null,
    current_model: []u8,
    session_default_model: ?[]u8 = null,
    desired_model: ?[]u8 = null,
    catalog: []protocol.ModelInfo = &.{},
    available_models: [][]u8 = &.{},
    current_effort: ?[]u8 = null,
    desired_effort: ?[]u8 = null,
    available_efforts: [][]u8 = &.{},
    last_token_total: protocol.TokenTotals = .{},
    context_window_tokens: ?u64 = null,
    last_error_msg: ?[]u8 = null,
    last_synced_history_len: usize = 0,
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: Allocator, io: Io, cfg: Config) error{OutOfMemory}!Client {
        const explicit_bin = if (cfg.binary) |b|
            if (b.len > 0) try allocator.dupe(u8, b) else null
        else
            null;
        errdefer if (explicit_bin) |b| allocator.free(b);

        const cwd_copy = blk: {
            if (std.fs.path.isAbsolute(cfg.cwd)) {
                var path_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (Io.Dir.cwd().realPathFile(io, cfg.cwd, &path_buf)) |len| {
                    break :blk try allocator.dupe(u8, path_buf[0..len]);
                } else |_| {}
            }
            break :blk try allocator.dupe(u8, cfg.cwd);
        };
        errdefer allocator.free(cwd_copy);

        const recall_exe = if (cfg.mcp_recall_exe) |p|
            if (p.len > 0) try allocator.dupe(u8, p) else null
        else
            null;
        errdefer if (recall_exe) |p| allocator.free(p);

        const prompt_append = if (cfg.system_prompt_append) |p|
            if (p.len > 0) try allocator.dupe(u8, p) else null
        else
            null;
        errdefer if (prompt_append) |p| allocator.free(p);

        const default_model = try allocator.dupe(u8, "codex");
        errdefer allocator.free(default_model);

        var args: std.ArrayList([]u8) = .empty;
        errdefer {
            for (args.items) |a| allocator.free(a);
            args.deinit(allocator);
        }
        for (cfg.extra_args) |a| {
            const copy = try allocator.dupe(u8, a);
            errdefer allocator.free(copy);
            try args.append(allocator, copy);
        }

        return .{
            .allocator = allocator,
            .io = io,
            .explicit_binary = explicit_bin,
            .extra_args = try args.toOwnedSlice(allocator),
            .cwd = cwd_copy,
            .host_environ = cfg.host_environ,
            .mcp_recall_exe = recall_exe,
            .system_prompt_append = prompt_append,
            .sandbox = cfg.sandbox,
            .approval_policy = cfg.approval_policy,
            .ephemeral = cfg.ephemeral,
            .advisory_only = cfg.advisory_only or (if (cfg.worker) |w| w.advisory_only else false),
            .bridges = .{
                .allocator = allocator,
                .io = io,
                .cwd = cwd_copy,
                .host_environ = cfg.host_environ,
                .delegation_bridge = cfg.delegation_bridge,
                .worker = cfg.worker,
            },
            .config_observer = cfg.config_observer,
            .worker = cfg.worker,
            .current_model = default_model,
        };
    }

    pub fn deinit(self: *Client) void {
        self.disconnectLocked();
        self.stdio.deinit(self.allocator, self.io);
        self.bridges.close();
        if (self.explicit_binary) |b| self.allocator.free(b);
        for (self.extra_args) |a| self.allocator.free(a);
        if (self.extra_args.len > 0) self.allocator.free(self.extra_args);
        self.allocator.free(self.cwd);
        if (self.mcp_recall_exe) |p| self.allocator.free(p);
        if (self.system_prompt_append) |p| self.allocator.free(p);
        self.allocator.free(self.current_model);
        if (self.session_default_model) |m| self.allocator.free(m);
        if (self.desired_model) |m| self.allocator.free(m);
        self.freeCatalog();
        if (self.current_effort) |e| self.allocator.free(e);
        if (self.desired_effort) |e| self.allocator.free(e);
        self.freeAvailableEfforts();
        if (self.last_error_msg) |m| self.allocator.free(m);
    }

    fn freeCatalog(self: *Client) void {
        for (self.catalog) |m| m.deinit(self.allocator);
        if (self.catalog.len > 0) self.allocator.free(self.catalog);
        self.catalog = &.{};
        for (self.available_models) |m| self.allocator.free(m);
        if (self.available_models.len > 0) self.allocator.free(self.available_models);
        self.available_models = &.{};
    }

    fn freeAvailableEfforts(self: *Client) void {
        for (self.available_efforts) |e| self.allocator.free(e);
        if (self.available_efforts.len > 0) self.allocator.free(self.available_efforts);
        self.available_efforts = &.{};
    }

    pub fn modelName(self: *const Client) []const u8 {
        return self.current_model;
    }

    pub fn effortName(self: *const Client) ?[]const u8 {
        return self.current_effort;
    }

    pub fn lastErrorMessage(self: *const Client) ?[]const u8 {
        return self.last_error_msg;
    }

    pub fn isConnected(self: *const Client) bool {
        return self.conn_state == .ready and self.stdio.isOpen() and self.thread_id != null;
    }

    pub fn beginShellTurn(self: *Client, scope: *bash_mod.JobScope) void {
        self.bridges.beginShellTurn(scope);
    }

    pub fn endShellTurn(self: *Client, scope: *bash_mod.JobScope) void {
        self.bridges.endShellTurn(scope);
    }

    pub fn resetSession(self: *Client) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.disconnectLocked();
        self.last_synced_history_len = 0;
        self.last_token_total = .{};
    }

    pub fn pinWorkerSelection(self: *Client, model: []const u8, effort: ?[]const u8) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.desired_model) |old| self.allocator.free(old);
        self.desired_model = try self.allocator.dupe(u8, model);
        if (self.desired_effort) |old| self.allocator.free(old);
        self.desired_effort = if (effort) |e| try self.allocator.dupe(u8, e) else null;
    }

    pub fn setSystemPromptAppend(self: *Client, prompt_text: ?[]const u8) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const existing = self.system_prompt_append orelse "";
        const incoming = prompt_text orelse "";
        if (std.mem.eql(u8, existing, incoming)) return;
        const copy: ?[]u8 = if (incoming.len > 0) try self.allocator.dupe(u8, incoming) else null;
        if (self.system_prompt_append) |old| self.allocator.free(old);
        self.system_prompt_append = copy;
        if (self.isConnected()) {
            self.disconnectLocked();
            self.last_synced_history_len = 0;
        }
    }

    pub fn initAdvisoryClient(self: *const Client) ClientError!Client {
        var advisory = try Client.init(self.allocator, self.io, .{
            .binary = self.explicit_binary,
            .extra_args = self.extra_args,
            .cwd = self.cwd,
            .host_environ = self.host_environ,
            .mcp_recall_exe = null,
            .system_prompt_append = self.system_prompt_append,
            .sandbox = .read_only,
            .approval_policy = .never,
            .ephemeral = true,
            .advisory_only = true,
        });
        errdefer advisory.deinit();
        if (!std.mem.eql(u8, self.current_model, "codex")) {
            advisory.desired_model = try self.allocator.dupe(u8, self.current_model);
        }
        if (self.current_effort) |eff| {
            advisory.desired_effort = try self.allocator.dupe(u8, eff);
        }
        return advisory;
    }

    pub fn connect(self: *Client) ClientError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.connectLocked(null);
    }

    pub fn listModels(self: *Client, allocator: Allocator) error{OutOfMemory}!?[][]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.available_models.len == 0) return null;
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |m| allocator.free(m);
            out.deinit(allocator);
        }
        for (self.available_models) |m| {
            const copy = try allocator.dupe(u8, m);
            errdefer allocator.free(copy);
            try out.append(allocator, copy);
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn discoverModels(self: *Client, allocator: Allocator) error{OutOfMemory}!?[][]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.available_models.len == 0 and !self.isConnected()) {
            self.connectLocked(null) catch return null;
        }
        if (self.available_models.len == 0) return null;
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |m| allocator.free(m);
            out.deinit(allocator);
        }
        for (self.available_models) |m| {
            const copy = try allocator.dupe(u8, m);
            errdefer allocator.free(copy);
            try out.append(allocator, copy);
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn setModel(self: *Client, new_model: []const u8) ClientError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const is_default = std.mem.eql(u8, new_model, "default");
        const desired_copy = try self.allocator.dupe(u8, new_model);
        errdefer self.allocator.free(desired_copy);

        if (self.isConnected()) {
            const target: []const u8 = if (is_default)
                (self.session_default_model orelse self.current_model)
            else
                new_model;

            const info = self.findModelInfo(target) orelse {
                try self.setLastErrorFmt("Model \"{s}\" is not advertised by Codex app-server.", .{new_model});
                return error.InvalidModel;
            };

            try self.replaceCurrentModel(info.id);
            try self.syncModelEffortsLocked(info);
            try self.notifyConfigObserver();
        }

        if (self.desired_model) |old| self.allocator.free(old);
        self.desired_model = desired_copy;
    }

    pub fn setEffort(self: *Client, new_effort: []const u8) ClientError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const desired_copy = try self.allocator.dupe(u8, new_effort);
        if (self.desired_effort) |old| self.allocator.free(old);
        self.desired_effort = desired_copy;

        if (!self.isConnected()) return;

        if (self.available_efforts.len > 0 and !containsString(self.available_efforts, new_effort)) {
            if (self.worker != null) return error.InvalidEffort;
            return;
        }
        try self.replaceCurrentEffort(new_effort);
        try self.notifyConfigObserver();
    }

    pub fn prompt(
        self: *Client,
        allocator: Allocator,
        text: []const u8,
        cancelled: *const std.atomic.Value(bool),
        observer: ?PromptObserver,
    ) ClientError!PromptOutcome {
        return self.promptWithImages(allocator, text, &.{}, cancelled, observer);
    }

    pub fn promptWithImages(
        self: *Client,
        allocator: Allocator,
        text: []const u8,
        images: []const image.Attachment,
        cancelled: *const std.atomic.Value(bool),
        observer: ?PromptObserver,
    ) ClientError!PromptOutcome {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (cancelled.load(.acquire)) return error.Cancelled;
        try self.connectLocked(cancelled);
        if (cancelled.load(.acquire)) return error.Cancelled;

        const thread_id = self.thread_id orelse return error.ServerExited;
        const started_at = Io.Clock.awake.now(self.io);
        const turn_start_total = self.last_token_total;

        const req_id = self.allocRequestId();
        const turn_model: ?[]const u8 = if (!std.mem.eql(u8, self.current_model, "codex"))
            self.current_model
        else
            null;
        const line = try protocol.buildTurnStartRequest(self.allocator, req_id, .{
            .thread_id = thread_id,
            .text = text,
            .images = images,
            .model = turn_model,
            .effort = self.current_effort,
        });
        defer self.allocator.free(line);

        if (observer) |obs| {
            if (obs.beforePromptWrite) |cb| cb(obs.ctx) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.WriteFailed => error.WriteFailed,
            };
        }
        var written: usize = 0;
        self.stdio.writeAllTracked(self.io, line, &written) catch |err| {
            if (observer) |obs| {
                if (obs.onPromptWriteProgress) |cb| cb(obs.ctx, written);
            }
            self.disconnectLocked();
            return err;
        };
        if (observer) |obs| {
            if (obs.onPromptWriteProgress) |cb| cb(obs.ctx, written);
            if (obs.onPromptSent) |cb| cb(obs.ctx);
        }

        var text_buf: std.ArrayList(u8) = .empty;
        defer text_buf.deinit(self.allocator);
        var reasoning_buf: std.ArrayList(u8) = .empty;
        defer reasoning_buf.deinit(self.allocator);
        var turn: CodexTurn = .{ .awaiting_id = .{ .req_id = req_id } };
        defer turn.deinit(self.allocator);

        var ttft_ms: ?u64 = null;
        var latest_total = turn_start_total;
        var latest_last: protocol.TokenTotals = .{};
        var saw_usage = false;
        var stop_reason: []const u8 = "end_turn";

        while (true) {
            self.bridges.drainNestedEvents(observer);

            const now_ms = Io.Clock.awake.now(self.io).toMilliseconds();
            const worker_expired = if (self.worker) |w|
                if (w.deadline_ms) |dl| now_ms >= dl else false
            else
                false;

            if ((cancelled.load(.acquire) or worker_expired) and !turn.isInterruptingOrQueued()) {
                try self.beginTurnInterruptLocked(&turn, thread_id, now_ms + cancel_grace_ms, worker_expired);
            }
            if (turn.interruptDeadlineMs()) |dl| {
                if (now_ms >= dl) {
                    const is_timeout = worker_expired or turn.interruptIsTimeout();
                    self.disconnectLocked();
                    return if (is_timeout) error.Timeout else error.Cancelled;
                }
            }

            switch (turn) {
                .running => |*running| if (running.steer_id == null) {
                    if (observer) |obs| {
                        if (obs.pollSteerMessage) |poll_cb| {
                            if (try poll_cb(obs.ctx, self.allocator)) |steer_text| {
                                defer self.allocator.free(steer_text);
                                const sid = self.allocRequestId();
                                const steer_line = try protocol.buildTurnSteerRequest(self.allocator, sid, thread_id, running.turn_id, steer_text);
                                defer self.allocator.free(steer_line);
                                if (self.stdio.writeAll(self.io, steer_line)) |_| {
                                    running.steer_id = sid;
                                } else |_| {}
                            }
                        }
                    }
                },
                else => {},
            }

            const maybe_line = self.readLineSlice(poll_slice_ms) catch |err| {
                self.captureStderrErrorLocked("Codex app-server exited during turn");
                self.disconnectLocked();
                return err;
            };
            const raw_line = maybe_line orelse continue;
            defer self.allocator.free(raw_line);
            if (raw_line.len == 0) continue;

            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_line, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;

            const has_id = obj.get("id") != null;
            const method_val = obj.get("method");
            const has_method = method_val != null and method_val.? == .string;

            if (has_id and has_method) {
                const req_method = method_val.?.string;
                try self.handleServerRequestLocked(obj.get("id").?, req_method, obj.get("params"), observer);
                continue;
            }

            if (has_id) {
                const resp_id = jsonUint(obj.get("id").?);
                if (try protocol.extractRpcError(self.allocator, parsed.value)) |err_msg| {
                    defer self.allocator.free(err_msg);
                    if (resp_id != null and turn.steerId() != null and resp_id.? == turn.steerId().?) {
                        turn.clearSteer();
                        continue;
                    }
                    if (resp_id != null and turn.interruptReqId() != null and resp_id.? == turn.interruptReqId().?) {
                        continue;
                    }
                    try self.setLastError(err_msg);
                    return error.RpcError;
                }
                if (resp_id != null and resp_id.? == req_id) {
                    if (obj.get("result")) |res| {
                        if (protocol.parseTurnStartResult(self.allocator, res)) |tid| {
                            try self.adoptTurnIdLocked(&turn, tid, thread_id);
                        } else |_| {}
                    }
                } else if (resp_id != null and turn.steerId() != null and resp_id.? == turn.steerId().?) {
                    turn.clearSteer();
                }
                continue;
            }

            if (!has_method) continue;
            const notif = try protocol.parseNotification(self.allocator, method_val.?.string, obj.get("params"));
            defer notif.deinit(self.allocator);

            switch (notif) {
                .turn_started => |tid| {
                    if (turn == .awaiting_id) {
                        const tid_copy = try self.allocator.dupe(u8, tid);
                        try self.adoptTurnIdLocked(&turn, tid_copy, thread_id);
                    }
                },
                .agent_message_delta => |delta| {
                    if (delta.len > 0) {
                        if (ttft_ms == null) ttft_ms = elapsedMsSince(self.io, started_at);
                        try text_buf.appendSlice(self.allocator, delta);
                        if (observer) |obs| {
                            if (obs.onMessageDelta) |cb| cb(obs.ctx, delta);
                        }
                    }
                },
                .plan_delta => |delta| {
                    if (delta.len > 0) {
                        if (ttft_ms == null) ttft_ms = elapsedMsSince(self.io, started_at);
                        try text_buf.appendSlice(self.allocator, delta);
                        if (observer) |obs| {
                            if (obs.onMessageDelta) |cb| cb(obs.ctx, delta);
                        }
                    }
                },
                .reasoning_delta => |delta| {
                    if (delta.len > 0) {
                        try reasoning_buf.appendSlice(self.allocator, delta);
                        if (observer) |obs| {
                            if (obs.onReasoningDelta) |cb| cb(obs.ctx, delta);
                        }
                    }
                },
                .item_started => |upd| {
                    if (upd.tool) |tool| {
                        if (observer) |obs| {
                            if (obs.onToolUpdate) |cb| cb(obs.ctx, false, tool);
                        }
                    }
                },
                .item_completed => |upd| {
                    if (upd.tool) |tool| {
                        if (observer) |obs| {
                            if (obs.onToolUpdate) |cb| cb(obs.ctx, true, tool);
                        }
                    } else if (upd.agent_text) |fallback_text| {
                        if (text_buf.items.len == 0 and fallback_text.len > 0) {
                            if (ttft_ms == null) ttft_ms = elapsedMsSince(self.io, started_at);
                            try text_buf.appendSlice(self.allocator, fallback_text);
                            if (observer) |obs| {
                                if (obs.onMessageDelta) |cb| cb(obs.ctx, fallback_text);
                            }
                        }
                    }
                },
                .command_output_delta, .mcp_progress => |d| {
                    if (observer) |obs| {
                        if (obs.onToolUpdate) |cb| {
                            const id_c = try self.allocator.dupe(u8, d.item_id);
                            defer self.allocator.free(id_c);
                            const empty1 = try self.allocator.dupe(u8, "");
                            defer self.allocator.free(empty1);
                            const empty2 = try self.allocator.dupe(u8, "");
                            defer self.allocator.free(empty2);
                            const empty3 = try self.allocator.dupe(u8, "");
                            defer self.allocator.free(empty3);
                            const empty4 = try self.allocator.dupe(u8, "");
                            defer self.allocator.free(empty4);
                            const out_c = try self.allocator.dupe(u8, d.delta);
                            defer self.allocator.free(out_c);
                            cb(obs.ctx, true, .{
                                .tool_call_id = id_c,
                                .name = empty1,
                                .kind = empty2,
                                .title = empty3,
                                .command = empty4,
                                .output = out_c,
                                .status = .in_progress,
                            });
                        }
                    }
                },
                .token_usage => |tu| {
                    latest_total = tu.total;
                    latest_last = tu.last;
                    saw_usage = true;
                    if (tu.total.context_window) |cw| self.context_window_tokens = cw;
                },
                .server_error => |se| {
                    if (!se.will_retry) {
                        try self.setLastError(se.message);
                    }
                },
                .turn_completed => |comp| {
                    if (turn.turnId()) |tid| {
                        if (comp.turn_id.len > 0 and !std.mem.eql(u8, comp.turn_id, tid)) continue;
                    }
                    if (std.mem.eql(u8, comp.status, "failed")) {
                        if (comp.error_message) |msg| {
                            try self.setLastError(msg);
                        } else if (self.last_error_msg == null) {
                            try self.setLastError("Codex turn failed");
                        }
                        return error.RpcError;
                    }
                    if (std.mem.eql(u8, comp.status, "interrupted")) {
                        stop_reason = "cancelled";
                    }
                    break;
                },
                .other => {},
            }
        }

        self.bridges.drainNestedEvents(observer);
        if (saw_usage) self.last_token_total = latest_total;

        const out_model = try allocator.dupe(u8, self.current_model);
        errdefer allocator.free(out_model);
        const out_text = try allocator.dupe(u8, text_buf.items);
        errdefer allocator.free(out_text);
        const out_reasoning: ?[]u8 = if (reasoning_buf.items.len > 0)
            try allocator.dupe(u8, reasoning_buf.items)
        else
            null;
        errdefer if (out_reasoning) |r| allocator.free(r);
        const out_stop = try allocator.dupe(u8, stop_reason);
        errdefer allocator.free(out_stop);

        return .{
            .model = out_model,
            .text = out_text,
            .reasoning = out_reasoning,
            .stop_reason = out_stop,
            .usage = if (saw_usage) protocol.usageFromTokenDelta(turn_start_total, latest_total, latest_last) else null,
            .ttft_ms = ttft_ms,
            .elapsed_ms = elapsedMsSince(self.io, started_at),
        };
    }

    fn beginTurnInterruptLocked(
        self: *Client,
        turn: *CodexTurn,
        thread_id: []const u8,
        deadline_ms: i64,
        is_timeout: bool,
    ) ClientError!void {
        switch (turn.*) {
            .awaiting_id => |*a| {
                a.cancel_deadline_ms = deadline_ms;
                a.cancel_is_timeout = is_timeout;
            },
            .running => |r| {
                const int_id = self.allocRequestId();
                const int_line = try protocol.buildTurnInterruptRequest(self.allocator, int_id, thread_id, r.turn_id);
                defer self.allocator.free(int_line);
                self.stdio.writeAll(self.io, int_line) catch {};
                turn.* = .{ .interrupting = .{
                    .turn_id = r.turn_id,
                    .req_id = int_id,
                    .deadline_ms = deadline_ms,
                    .is_timeout = is_timeout,
                } };
            },
            .interrupting => {},
        }
    }

    fn adoptTurnIdLocked(
        self: *Client,
        turn: *CodexTurn,
        tid: []u8,
        thread_id: []const u8,
    ) ClientError!void {
        switch (turn.*) {
            .awaiting_id => |a| {
                if (a.cancel_deadline_ms) |dl| {
                    errdefer self.allocator.free(tid);
                    const int_id = self.allocRequestId();
                    const int_line = try protocol.buildTurnInterruptRequest(self.allocator, int_id, thread_id, tid);
                    defer self.allocator.free(int_line);
                    self.stdio.writeAll(self.io, int_line) catch {};
                    turn.* = .{ .interrupting = .{
                        .turn_id = tid,
                        .req_id = int_id,
                        .deadline_ms = dl,
                        .is_timeout = a.cancel_is_timeout,
                    } };
                } else {
                    turn.* = .{ .running = .{
                        .turn_id = tid,
                        .steer_id = null,
                    } };
                }
            },
            .running, .interrupting => {
                self.allocator.free(tid);
            },
        }
    }

    fn handleServerRequestLocked(
        self: *Client,
        id_val: std.json.Value,
        method: []const u8,
        params: ?std.json.Value,
        observer: ?PromptObserver,
    ) ClientError!void {
        const resp = try protocol.buildApprovalDeclineResponse(self.allocator, id_val, method);
        defer self.allocator.free(resp);
        self.stdio.writeAll(self.io, resp) catch {};

        if (observer) |obs| {
            if (obs.onToolUpdate) |cb| {
                const id_str = try stdio_rpc.encodeJson(self.allocator, id_val);
                defer self.allocator.free(id_str);
                const tool_id = try std.fmt.allocPrint(self.allocator, "approval-{s}", .{id_str});
                defer self.allocator.free(tool_id);
                const name = try self.allocator.dupe(u8, method);
                defer self.allocator.free(name);
                const kind = try self.allocator.dupe(u8, "approval");
                defer self.allocator.free(kind);
                const title = try std.fmt.allocPrint(self.allocator, "Denied {s}", .{method});
                defer self.allocator.free(title);
                const cmd = if (params) |p|
                    try stdio_rpc.encodeJson(self.allocator, p)
                else
                    try self.allocator.dupe(u8, "");
                defer self.allocator.free(cmd);
                const output = try self.allocator.dupe(u8, "Approval request declined by Simplex policy");
                defer self.allocator.free(output);
                cb(obs.ctx, false, .{
                    .tool_call_id = tool_id,
                    .name = name,
                    .kind = kind,
                    .title = title,
                    .command = cmd,
                    .output = output,
                    .status = .failed,
                });
            }
        }
    }

    fn connectLocked(self: *Client, cancelled: ?*const std.atomic.Value(bool)) ClientError!void {
        if (self.isConnected()) return;
        self.disconnectLocked();
        self.clearLastError();
        self.conn_state = .handshaking;
        errdefer self.disconnectLocked();

        const bin_path = resolveBinaryAlloc(self.allocator, self.io, self.explicit_binary, self.host_environ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => {
                try self.setLastError("Could not find codex binary. Install Codex CLI or set SIMPLEX_CODEX_BIN=/absolute/path/to/codex.");
                return error.SpawnFailed;
            },
        };
        defer self.allocator.free(bin_path);

        const mcp_exe: ?[]const u8 = if (self.advisory_only) null else self.mcp_recall_exe;
        if (mcp_exe != null or self.worker != null) {
            try self.bridges.startForSpawn(mcp_exe);
        }

        var env_buf: [bridges_mod.max_bridge_env_vars]bridges_mod.EnvVar = undefined;
        const bridge_vars = self.bridges.collectBridgeEnvVars(&env_buf);

        var argv_owned: std.ArrayList([]u8) = .empty;
        defer {
            for (argv_owned.items) |a| self.allocator.free(a);
            argv_owned.deinit(self.allocator);
        }

        {
            const b = try self.allocator.dupe(u8, bin_path);
            errdefer self.allocator.free(b);
            try argv_owned.append(self.allocator, b);
        }
        for (self.extra_args) |arg| {
            const copy = try self.allocator.dupe(u8, arg);
            errdefer self.allocator.free(copy);
            try argv_owned.append(self.allocator, copy);
        }
        {
            const sub = try self.allocator.dupe(u8, "app-server");
            errdefer self.allocator.free(sub);
            try argv_owned.append(self.allocator, sub);
        }

        if (self.advisory_only) {
            const flag = try self.allocator.dupe(u8, "-c");
            errdefer self.allocator.free(flag);
            try argv_owned.append(self.allocator, flag);
            const val = try self.allocator.dupe(u8, "mcp_servers={}");
            errdefer self.allocator.free(val);
            try argv_owned.append(self.allocator, val);
        } else if (mcp_exe) |exe| {
            const approved: []const []const u8 = if (self.worker != null)
                &.{ "codemode", "recall_search", "recall_read_event", "recall_read_turn" }
            else if (self.sandbox == .read_only)
                &.{ "recall_search", "recall_read_event", "recall_read_turn" }
            else
                &.{ "recall_search", "recall_read_event", "recall_read_turn", "codemode", "park" };
            try protocol.appendMcpServerConfigArgs(
                self.allocator,
                &argv_owned,
                "simplex",
                exe,
                &.{ "mcp", "serve" },
                self.cwd,
                bridge_vars,
                approved,
            );
        }

        const argv = try self.allocator.alloc([]const u8, argv_owned.items.len);
        defer self.allocator.free(argv);
        for (argv_owned.items, 0..) |item, i| argv[i] = item;

        var child_env = try buildSafeEnviron(self.allocator, self.host_environ, bridge_vars);
        defer child_env.deinit();

        self.stdio.clearStderr();
        self.stdio.spawn(self.io, .{
            .argv = argv,
            .cwd = .{ .path = self.cwd },
            .environ_map = &child_env,
        }) catch {
            try self.setLastErrorFmt("Failed to spawn '{s} app-server'. Check SIMPLEX_CODEX_BIN or PATH.", .{bin_path});
            return error.SpawnFailed;
        };
        errdefer self.disconnectLocked();

        const init_id = self.allocRequestId();
        const init_line = try protocol.buildInitializeRequest(self.allocator, init_id, "simplex", "0.6.0");
        defer self.allocator.free(init_line);
        try self.stdio.writeAll(self.io, init_line);
        const init_resp = try self.waitForResponseLocked(init_id, handshake_timeout_ms, cancelled);
        init_resp.deinit();

        const inited_line = try protocol.buildInitializedNotification(self.allocator);
        defer self.allocator.free(inited_line);
        try self.stdio.writeAll(self.io, inited_line);

        try self.fetchModelCatalogLocked(cancelled);

        var target_model: ?[]const u8 = null;
        if (self.desired_model) |desired| {
            if (std.mem.eql(u8, desired, "default")) {
                target_model = self.session_default_model;
            } else {
                if (self.catalog.len > 0 and self.findModelInfo(desired) == null) {
                    try self.setLastErrorFmt("Model \"{s}\" is not advertised by Codex app-server.", .{desired});
                    return error.InvalidModel;
                }
                target_model = desired;
            }
        } else {
            target_model = self.session_default_model;
        }

        if (target_model) |tm| {
            if (self.findModelInfo(tm)) |info| {
                try self.syncModelEffortsLocked(info);
            }
        }
        if (self.desired_effort) |eff| {
            if (self.available_efforts.len > 0 and !containsString(self.available_efforts, eff)) {
                if (self.worker != null) {
                    try self.setLastErrorFmt("Effort \"{s}\" is not supported by Codex model.", .{eff});
                    return error.InvalidEffort;
                }
            } else {
                try self.replaceCurrentEffort(eff);
            }
        }

        const thread_req_id = self.allocRequestId();
        const thread_line = try protocol.buildThreadStartRequest(self.allocator, thread_req_id, .{
            .cwd = self.cwd,
            .model = target_model,
            .sandbox = self.sandbox,
            .approval_policy = self.approval_policy,
            .ephemeral = self.ephemeral,
            .developer_instructions = self.system_prompt_append,
        });
        defer self.allocator.free(thread_line);
        try self.stdio.writeAll(self.io, thread_line);

        const thread_resp = try self.waitForResponseLocked(thread_req_id, handshake_timeout_ms, cancelled);
        defer thread_resp.deinit();

        const res_val = thread_resp.value.object.get("result") orelse return error.InvalidResponse;
        const meta = try protocol.parseThreadStartResult(self.allocator, res_val);
        defer meta.deinit(self.allocator);

        const tid_copy = try self.allocator.dupe(u8, meta.thread_id);
        if (self.thread_id) |old| self.allocator.free(old);
        self.thread_id = tid_copy;

        const active_model_name = target_model orelse meta.model;
        try self.replaceCurrentModel(active_model_name);
        if (self.findModelInfo(active_model_name)) |info| {
            try self.syncModelEffortsLocked(info);
        }
        if (self.current_effort == null) {
            if (meta.reasoning_effort) |eff| {
                try self.replaceCurrentEffort(eff);
            }
        }
        try self.notifyConfigObserver();
        self.conn_state = .ready;
    }

    fn fetchModelCatalogLocked(self: *Client, cancelled: ?*const std.atomic.Value(bool)) ClientError!void {
        var collected: std.ArrayList(protocol.ModelInfo) = .empty;
        errdefer {
            for (collected.items) |m| m.deinit(self.allocator);
            collected.deinit(self.allocator);
        }

        var cursor: ?[]u8 = null;
        defer if (cursor) |c| self.allocator.free(c);

        var page_count: usize = 0;
        while (page_count < max_model_pages) : (page_count += 1) {
            const req_id = self.allocRequestId();
            const req_line = try protocol.buildModelListRequest(self.allocator, req_id, cursor);
            defer self.allocator.free(req_line);
            try self.stdio.writeAll(self.io, req_line);

            const resp = try self.waitForResponseLocked(req_id, handshake_timeout_ms, cancelled);
            defer resp.deinit();
            const res_val = resp.value.object.get("result") orelse return error.InvalidResponse;
            var page = try protocol.parseModelsPage(self.allocator, res_val);
            errdefer page.deinit(self.allocator);

            for (page.models) |m| {
                try collected.append(self.allocator, m);
            }
            if (page.models.len > 0) self.allocator.free(page.models);
            page.models = &.{};

            if (cursor) |c| self.allocator.free(c);
            cursor = page.next_cursor;
            page.next_cursor = null;
            if (cursor == null) break;
        }

        const owned_catalog = try collected.toOwnedSlice(self.allocator);
        errdefer {
            for (owned_catalog) |m| m.deinit(self.allocator);
            if (owned_catalog.len > 0) self.allocator.free(owned_catalog);
        }

        var model_ids: std.ArrayList([]u8) = .empty;
        errdefer {
            for (model_ids.items) |m| self.allocator.free(m);
            model_ids.deinit(self.allocator);
        }
        var default_id: ?[]const u8 = null;
        for (owned_catalog) |m| {
            const copy = try self.allocator.dupe(u8, m.id);
            errdefer self.allocator.free(copy);
            try model_ids.append(self.allocator, copy);
            if (m.is_default and default_id == null) default_id = m.id;
        }
        if (default_id == null and owned_catalog.len > 0) default_id = owned_catalog[0].id;

        const default_copy: ?[]u8 = if (default_id) |d| try self.allocator.dupe(u8, d) else null;
        errdefer if (default_copy) |d| self.allocator.free(d);

        self.freeCatalog();
        self.catalog = owned_catalog;
        self.available_models = try model_ids.toOwnedSlice(self.allocator);
        if (self.session_default_model) |old| self.allocator.free(old);
        self.session_default_model = default_copy;
    }

    fn waitForResponseLocked(
        self: *Client,
        expected_id: u64,
        timeout_ms: i64,
        cancelled: ?*const std.atomic.Value(bool),
    ) ClientError!std.json.Parsed(std.json.Value) {
        const rpc_deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + timeout_ms;
        const deadline_ms = if (self.worker) |w|
            if (w.deadline_ms) |limit| @min(limit, rpc_deadline_ms) else rpc_deadline_ms
        else
            rpc_deadline_ms;
        while (true) {
            if (cancelled) |flag| {
                if (flag.load(.acquire)) return error.Cancelled;
            }
            const now_ms = Io.Clock.awake.now(self.io).toMilliseconds();
            if (now_ms >= deadline_ms) {
                try self.setLastError("Timed out waiting for Codex app-server response.");
                return error.Timeout;
            }
            const rem = deadline_ms - now_ms;
            const wait_ms: i32 = @intCast(@min(rem, @as(i64, poll_slice_ms)));
            const maybe_line = self.readLineSlice(wait_ms) catch |err| {
                self.captureStderrErrorLocked("Codex app-server exited before completing handshake");
                return err;
            };
            const raw_line = maybe_line orelse continue;
            defer self.allocator.free(raw_line);
            if (raw_line.len == 0) continue;

            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_line, .{}) catch continue;
            errdefer parsed.deinit();
            if (parsed.value != .object) {
                parsed.deinit();
                continue;
            }
            const obj = parsed.value.object;
            if (obj.get("id")) |id_val| {
                if (obj.get("method")) |m_val| {
                    if (m_val == .string) {
                        try self.handleServerRequestLocked(id_val, m_val.string, obj.get("params"), null);
                        parsed.deinit();
                        continue;
                    }
                }
                if (jsonUint(id_val)) |rid| {
                    if (rid == expected_id) {
                        if (try protocol.extractRpcError(self.allocator, parsed.value)) |err_msg| {
                            defer self.allocator.free(err_msg);
                            try self.setLastError(err_msg);
                            parsed.deinit();
                            return error.RpcError;
                        }
                        return parsed;
                    }
                }
            }
            parsed.deinit();
        }
    }

    fn readLineSlice(self: *Client, timeout_ms: i32) ClientError!?[]u8 {
        if (try self.stdio.popLine(self.allocator)) |line| return line;
        var wake_fds: [stdio_rpc.max_wake_fds]std.posix.pollfd = undefined;
        const wake_len = self.bridges.appendPollFds(&wake_fds, 0);
        try self.stdio.pollOnce(self.allocator, .{
            .timeout_ms = timeout_ms,
            .wake_fds = wake_fds[0..wake_len],
        });
        return try self.stdio.popLine(self.allocator);
    }

    fn disconnectLocked(self: *Client) void {
        self.stdio.close(self.io);
        self.bridges.close();
        if (self.thread_id) |tid| {
            self.allocator.free(tid);
            self.thread_id = null;
        }
        if (self.current_effort) |eff| {
            self.allocator.free(eff);
            self.current_effort = null;
        }
        self.last_token_total = .{};
        self.context_window_tokens = null;
        self.conn_state = .disconnected;
    }

    fn allocRequestId(self: *Client) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn findModelInfo(self: *const Client, id: []const u8) ?*const protocol.ModelInfo {
        for (self.catalog) |*m| {
            if (std.mem.eql(u8, m.id, id)) return m;
        }
        return null;
    }

    fn syncModelEffortsLocked(self: *Client, info: *const protocol.ModelInfo) error{OutOfMemory}!void {
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |e| self.allocator.free(e);
            list.deinit(self.allocator);
        }
        for (info.supported_efforts) |e| {
            const copy = try self.allocator.dupe(u8, e);
            errdefer self.allocator.free(copy);
            try list.append(self.allocator, copy);
        }
        self.freeAvailableEfforts();
        self.available_efforts = try list.toOwnedSlice(self.allocator);

        if (self.current_effort) |cur| {
            if (self.available_efforts.len > 0 and !containsString(self.available_efforts, cur)) {
                if (info.default_effort) |def| {
                    try self.replaceCurrentEffort(def);
                } else {
                    self.allocator.free(cur);
                    self.current_effort = null;
                }
            }
        } else if (info.default_effort) |def| {
            try self.replaceCurrentEffort(def);
        }
    }

    fn replaceCurrentModel(self: *Client, model: []const u8) error{OutOfMemory}!void {
        const copy = try self.allocator.dupe(u8, model);
        self.allocator.free(self.current_model);
        self.current_model = copy;
    }

    fn replaceCurrentEffort(self: *Client, effort: []const u8) error{OutOfMemory}!void {
        const copy = try self.allocator.dupe(u8, effort);
        if (self.current_effort) |old| self.allocator.free(old);
        self.current_effort = copy;
    }

    fn notifyConfigObserver(self: *Client) error{OutOfMemory}!void {
        if (self.config_observer) |obs| {
            try obs.onApplied(obs.ctx, self.current_model, self.current_effort);
        }
    }

    fn clearLastError(self: *Client) void {
        if (self.last_error_msg) |old| {
            self.allocator.free(old);
            self.last_error_msg = null;
        }
    }

    fn setLastError(self: *Client, message: []const u8) error{OutOfMemory}!void {
        const copy = try self.allocator.dupe(u8, message);
        if (self.last_error_msg) |old| self.allocator.free(old);
        self.last_error_msg = copy;
    }

    fn setLastErrorFmt(self: *Client, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        const copy = try std.fmt.allocPrint(self.allocator, fmt, args);
        if (self.last_error_msg) |old| self.allocator.free(old);
        self.last_error_msg = copy;
    }

    fn captureStderrErrorLocked(self: *Client, fallback: []const u8) void {
        const stderr_text = std.mem.trim(u8, self.stdio.stderrTail(), " \t\r\n");
        if (stderr_text.len > 0) {
            self.setLastError(stderr_text) catch {};
        } else if (self.last_error_msg == null) {
            self.setLastError(fallback) catch {};
        }
    }
};

fn containsString(haystack: []const []u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn jsonUint(val: std.json.Value) ?u64 {
    return switch (val) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

fn elapsedMsSince(io: Io, started: Io.Timestamp) u64 {
    const signed = started.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    return if (signed > 0) @intCast(signed) else 0;
}

pub fn writeFakeAppServer(dir: Io.Dir, io: Io) !void {
    try dir.writeFile(io, .{
        .sub_path = "fake_codex_appserver.py",
        .data = fake_appserver_py,
    });
}

test "codex app-server client handles handshake, paginated models, streaming, MCP tools, and token deltas" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFakeAppServer(tmp.dir, io);

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const cwd = dir_buf[0..dir_len];
    const script = try std.fs.path.join(allocator, &.{ cwd, "fake_codex_appserver.py" });
    defer allocator.free(script);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", cwd);

    var client = try Client.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &.{script},
        .cwd = cwd,
        .host_environ = &env,
        .mcp_recall_exe = "/opt/simplex/simplex-agent",
    });
    defer client.deinit();

    try client.connect();
    try std.testing.expectEqualStrings("gpt-6.3-astra", client.modelName());
    try std.testing.expectEqualStrings("medium", client.effortName().?);

    const models = (try client.listModels(allocator)).?;
    defer {
        for (models) |m| allocator.free(m);
        allocator.free(models);
    }
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("gpt-6.3-astra", models[0]);
    try std.testing.expectEqualStrings("gpt-6.2-sol", models[1]);

    try std.testing.expectError(error.InvalidModel, client.setModel("nonexistent-model"));
    try client.setModel("gpt-6.2-sol");
    try std.testing.expectEqualStrings("gpt-6.2-sol", client.modelName());
    try client.setEffort("high");
    try std.testing.expectEqualStrings("high", client.effortName().?);
    try client.setModel("default");
    try std.testing.expectEqualStrings("gpt-6.3-astra", client.modelName());

    const Obs = struct {
        deltas: std.ArrayList(u8) = .empty,
        reasoning: std.ArrayList(u8) = .empty,
        mcp_started: usize = 0,
        mcp_completed: usize = 0,
        last_tool_output: std.ArrayList(u8) = .empty,
        allocator: Allocator,

        fn onMsg(raw: *anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.deltas.appendSlice(self.allocator, chunk) catch {};
        }
        fn onRsn(raw: *anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.reasoning.appendSlice(self.allocator, chunk) catch {};
        }
        fn onTool(raw: *anyopaque, is_update: bool, ev: acp_protocol.ToolEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!is_update and std.mem.eql(u8, ev.name, "simplex.recall_search")) {
                self.mcp_started += 1;
            }
            if (is_update and ev.status == .completed and std.mem.eql(u8, ev.name, "simplex.recall_search")) {
                self.mcp_completed += 1;
                self.last_tool_output.clearRetainingCapacity();
                self.last_tool_output.appendSlice(self.allocator, ev.output) catch {};
            }
        }
    };
    var obs = Obs{ .allocator = allocator };
    defer obs.deltas.deinit(allocator);
    defer obs.reasoning.deinit(allocator);
    defer obs.last_tool_output.deinit(allocator);

    var cancelled = std.atomic.Value(bool).init(false);
    const outcome = try client.prompt(allocator, "find canary", &cancelled, .{
        .ctx = &obs,
        .onMessageDelta = Obs.onMsg,
        .onReasoningDelta = Obs.onRsn,
        .onToolUpdate = Obs.onTool,
    });
    defer outcome.deinit(allocator);

    try std.testing.expectEqualStrings("end_turn", outcome.stop_reason);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "CANARY_FAKE_1234") != null);
    try std.testing.expectEqualStrings(outcome.text, obs.deltas.items);
    try std.testing.expectEqualStrings("Checking Simplex recall.", obs.reasoning.items);
    try std.testing.expectEqual(@as(usize, 1), obs.mcp_started);
    try std.testing.expectEqual(@as(usize, 1), obs.mcp_completed);
    try std.testing.expectEqualStrings("CANARY_FAKE_1234", obs.last_tool_output.items);
    try std.testing.expect(outcome.usage != null);
    try std.testing.expectEqual(@as(?u64, 120), outcome.usage.?.prompt_tokens);
    try std.testing.expectEqual(@as(?u64, 35), outcome.usage.?.completion_tokens);
    try std.testing.expectEqual(@as(?u64, 40), outcome.usage.?.cached_tokens);
    try std.testing.expectEqual(@as(?u64, 10), outcome.usage.?.reasoning_tokens);
    try std.testing.expectEqual(@as(?u64, 200000), client.context_window_tokens);

    const outcome2 = try client.prompt(allocator, "second turn", &cancelled, null);
    defer outcome2.deinit(allocator);
    try std.testing.expect(outcome2.usage != null);
    try std.testing.expectEqual(@as(?u64, 120), outcome2.usage.?.prompt_tokens);
    try std.testing.expectEqual(@as(?u64, 35), outcome2.usage.?.completion_tokens);
}

test "codex app-server client passes MCP config, sandbox, developer instructions, and strips unrelated secrets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFakeAppServer(tmp.dir, io);

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const cwd = dir_buf[0..dir_len];
    const script = try std.fs.path.join(allocator, &.{ cwd, "fake_codex_appserver.py" });
    defer allocator.free(script);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", cwd);
    try env.put("UNRELATED_SECRET_TOKEN", "do-not-leak");
    try env.put("SIMPLEX_FAKE_CODEX_SCENARIO", "verify_config");

    var client = try Client.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &.{script},
        .cwd = cwd,
        .host_environ = &env,
        .mcp_recall_exe = "/usr/local/bin/simplex-test-bin",
        .system_prompt_append = "Use Simplex recall carefully.",
        .sandbox = .read_only,
        .approval_policy = .on_request,
    });
    defer client.deinit();

    var cancelled = std.atomic.Value(bool).init(false);
    const imgs = [_]image.Attachment{.{ .format = .png, .bytes = "fake-png" }};
    const outcome = try client.promptWithImages(allocator, "verify", &imgs, &cancelled, null);
    defer outcome.deinit(allocator);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, outcome.text, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("read-only", obj.get("sandbox").?.string);
    try std.testing.expectEqualStrings("on-request", obj.get("approval").?.string);
    try std.testing.expectEqualStrings("Use Simplex recall carefully.", obj.get("dev").?.string);
    try std.testing.expect(obj.get("has_image").?.bool);
    try std.testing.expect(!obj.get("has_secret").?.bool);

    const overrides = obj.get("overrides").?.array.items;
    var saw_cmd = false;
    var saw_cwd = false;
    var saw_enabled = false;
    for (overrides) |ov| {
        if (std.mem.indexOf(u8, ov.string, "mcp_servers.simplex.command=\"/usr/local/bin/simplex-test-bin\"") != null) saw_cmd = true;
        if (std.mem.indexOf(u8, ov.string, "mcp_servers.simplex.cwd=") != null) saw_cwd = true;
        if (std.mem.eql(u8, ov.string, "mcp_servers.simplex.enabled=true")) saw_enabled = true;
    }
    try std.testing.expect(saw_cmd);
    try std.testing.expect(saw_cwd);
    try std.testing.expect(saw_enabled);
}

test "codex app-server client declines approval requests, handles cancel, steer, and errors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFakeAppServer(tmp.dir, io);

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const cwd = dir_buf[0..dir_len];
    const script = try std.fs.path.join(allocator, &.{ cwd, "fake_codex_appserver.py" });
    defer allocator.free(script);

    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("SIMPLEX_FAKE_CODEX_SCENARIO", "approval");

        const DeniedObs = struct {
            denied: usize = 0,
            fn onTool(raw: *anyopaque, _: bool, ev: acp_protocol.ToolEvent) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (ev.status == .failed and std.mem.eql(u8, ev.kind, "approval")) self.denied += 1;
            }
        };
        var obs = DeniedObs{};
        var client = try Client.init(allocator, io, .{
            .binary = "python3",
            .extra_args = &.{script},
            .cwd = cwd,
            .host_environ = &env,
        });
        defer client.deinit();
        var cancelled = std.atomic.Value(bool).init(false);
        const outcome = try client.prompt(allocator, "test approvals", &cancelled, .{
            .ctx = &obs,
            .onToolUpdate = DeniedObs.onTool,
        });
        defer outcome.deinit(allocator);
        try std.testing.expectEqualStrings("approvals declined cleanly", outcome.text);
        try std.testing.expectEqual(@as(usize, 2), obs.denied);
    }

    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("SIMPLEX_FAKE_CODEX_SCENARIO", "cancel");

        var client = try Client.init(allocator, io, .{
            .binary = "python3",
            .extra_args = &.{script},
            .cwd = cwd,
            .host_environ = &env,
        });
        defer client.deinit();
        var cancelled = std.atomic.Value(bool).init(false);
        const CancelObs = struct {
            flag: *std.atomic.Value(bool),
            fn onMsg(raw: *anyopaque, _: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.flag.store(true, .release);
            }
        };
        var obs = CancelObs{ .flag = &cancelled };
        const outcome = try client.prompt(allocator, "cancel me", &cancelled, .{
            .ctx = &obs,
            .onMessageDelta = CancelObs.onMsg,
        });
        defer outcome.deinit(allocator);
        try std.testing.expectEqualStrings("cancelled", outcome.stop_reason);
        try std.testing.expect(client.isConnected());
    }

    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("SIMPLEX_FAKE_CODEX_SCENARIO", "steer");

        var client = try Client.init(allocator, io, .{
            .binary = "python3",
            .extra_args = &.{script},
            .cwd = cwd,
            .host_environ = &env,
        });
        defer client.deinit();
        var cancelled = std.atomic.Value(bool).init(false);
        const SteerObs = struct {
            sent: bool = false,
            fn pollSteer(raw: *anyopaque, alloc: Allocator) error{OutOfMemory}!?[]u8 {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (self.sent) return null;
                self.sent = true;
                return try alloc.dupe(u8, "new-direction");
            }
        };
        var obs = SteerObs{};
        const outcome = try client.prompt(allocator, "start", &cancelled, .{
            .ctx = &obs,
            .pollSteerMessage = SteerObs.pollSteer,
        });
        defer outcome.deinit(allocator);
        try std.testing.expectEqualStrings("initial steered:new-direction", outcome.text);
    }

    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("SIMPLEX_FAKE_CODEX_SCENARIO", "error_turn");

        var client = try Client.init(allocator, io, .{
            .binary = "python3",
            .extra_args = &.{script},
            .cwd = cwd,
            .host_environ = &env,
        });
        defer client.deinit();
        var cancelled = std.atomic.Value(bool).init(false);
        try std.testing.expectError(error.RpcError, client.prompt(allocator, "fail", &cancelled, null));
        try std.testing.expect(std.mem.indexOf(u8, client.lastErrorMessage().?, "synthetic backend error") != null);
    }

    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("SIMPLEX_FAKE_CODEX_SCENARIO", "bad_init");

        var client = try Client.init(allocator, io, .{
            .binary = "python3",
            .extra_args = &.{script},
            .cwd = cwd,
            .host_environ = &env,
        });
        defer client.deinit();
        try std.testing.expectError(error.ServerExited, client.connect());
        try std.testing.expect(std.mem.indexOf(u8, client.lastErrorMessage().?, "fake codex startup error") != null);
    }
}

test "codex app-server client reaps hung cancel and resolves binary from SIMPLEX_CODEX_BIN, PATH, and HOME/.local/bin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFakeAppServer(tmp.dir, io);

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const cwd = dir_buf[0..dir_len];
    const script = try std.fs.path.join(allocator, &.{ cwd, "fake_codex_appserver.py" });
    defer allocator.free(script);

    try tmp.dir.createDirPath(io, ".local/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = ".local/bin/codex", .data = "#!/bin/sh\nexit 0\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const local_codex = try std.fs.path.join(allocator, &.{ cwd, ".local/bin/codex" });
    defer allocator.free(local_codex);

    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("HOME", cwd);
        try env.put("PATH", "/nonexistent-dir");
        const found = try resolveBinaryAlloc(allocator, io, null, &env);
        defer allocator.free(found);
        try std.testing.expectEqualStrings(local_codex, found);

        try env.put("SIMPLEX_CODEX_BIN", "/custom/codex-bin");
        const override = try resolveBinaryAlloc(allocator, io, null, &env);
        defer allocator.free(override);
        try std.testing.expectEqualStrings("/custom/codex-bin", override);
    }

    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("SIMPLEX_FAKE_CODEX_SCENARIO", "cancel_hang");

        var client = try Client.init(allocator, io, .{
            .binary = "python3",
            .extra_args = &.{script},
            .cwd = cwd,
            .host_environ = &env,
        });
        defer client.deinit();
        var cancelled = std.atomic.Value(bool).init(false);
        const CancelObs = struct {
            flag: *std.atomic.Value(bool),
            fn onMsg(raw: *anyopaque, _: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.flag.store(true, .release);
            }
        };
        var obs = CancelObs{ .flag = &cancelled };
        try std.testing.expectError(error.Cancelled, client.prompt(allocator, "hang on cancel", &cancelled, .{
            .ctx = &obs,
            .onMessageDelta = CancelObs.onMsg,
        }));
        try std.testing.expect(!client.isConnected());
    }
}

test "codex app-server setModel validates before mutating desired_model and disconnectLocked clears thread metrics" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFakeAppServer(tmp.dir, io);

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ cwd, "fake_codex_appserver.py" });
    defer allocator.free(script_path);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin");
    try env.put("HOME", cwd);

    var client = try Client.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &.{script_path},
        .cwd = cwd,
        .host_environ = &env,
    });
    defer client.deinit();

    try client.connect();
    try std.testing.expectEqual(ConnState.ready, client.conn_state);
    const models = (try client.listModels(allocator)).?;
    defer {
        for (models) |m| allocator.free(m);
        allocator.free(models);
    }
    const chosen = models[models.len - 1];
    try client.setModel(chosen);
    try std.testing.expectEqualStrings(chosen, client.desired_model.?);

    try std.testing.expectError(error.InvalidModel, client.setModel("nonexistent-model-typo"));
    try std.testing.expectEqualStrings(chosen, client.desired_model.?);
    try std.testing.expectEqualStrings(chosen, client.modelName());

    var never_cancel = std.atomic.Value(bool).init(false);
    const outcome = try client.prompt(allocator, "hello", &never_cancel, null);
    defer outcome.deinit(allocator);
    try std.testing.expect(client.last_token_total.total_tokens > 0);
    try std.testing.expect(client.context_window_tokens != null);
    try std.testing.expect(client.current_effort != null);

    client.disconnectLocked();
    try std.testing.expectEqual(ConnState.disconnected, client.conn_state);
    try std.testing.expect(client.thread_id == null);
    try std.testing.expect(client.current_effort == null);
    try std.testing.expectEqual(@as(u64, 0), client.last_token_total.total_tokens);
    try std.testing.expect(client.context_window_tokens == null);

    try client.connect();
    try std.testing.expectEqualStrings(chosen, client.modelName());
}

test "codex app-server waitForResponseLocked honors worker.deadline_ms" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "hang_handshake.py",
        .data =
        \\#!/usr/bin/env python3
        \\import sys, time
        \\for _ in sys.stdin:
        \\    time.sleep(5)
        \\
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const script = try std.fs.path.join(allocator, &.{ cwd, "hang_handshake.py" });
    defer allocator.free(script);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin");

    const RejectBridge = struct {
        fn call(_: *anyopaque, a: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode_mod.DelegationCallResult {
            return .{ .err = .{ .message = try a.dupe(u8, "unused") } };
        }
    };
    var dummy_ctx: u8 = 0;
    const now_ms = Io.Clock.awake.now(io).toMilliseconds();

    var client = try Client.init(allocator, io, .{
        .binary = script,
        .cwd = cwd,
        .host_environ = &env,
        .mcp_recall_exe = "/bin/true",
        .worker = .{
            .bridge = .{ .ctx = &dummy_ctx, .onCall = RejectBridge.call },
            .deadline_ms = now_ms + 120,
        },
    });
    defer client.deinit();

    const started = Io.Clock.awake.now(io);
    try std.testing.expectError(error.Timeout, client.connect());
    const elapsed_ms = elapsedMsSince(io, started);
    try std.testing.expect(elapsed_ms < 2000);
}

test "codex app-server CodexTurn dispatches queued interrupt from turn_started and ignores mismatched turn_completed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "fake_codex_turn_fsm.py",
        .data =
        \\#!/usr/bin/env python3
        \\import json, sys, time
        \\def send(obj):
        \\    print(json.dumps(obj), flush=True)
        \\for line in sys.stdin:
        \\    msg = json.loads(line)
        \\    mid = msg.get("id")
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"userAgent": "fake"}})
        \\    elif method == "model/list":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"data": [{"id": "m1", "isDefault": True, "defaultReasoningEffort": "medium", "supportedReasoningEfforts": [{"reasoningEffort": "medium"}]}], "nextCursor": None}})
        \\    elif method == "thread/start":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"thread": {"id": "th-1"}, "model": "m1", "reasoningEffort": "medium"}})
        \\    elif method == "turn/start":
        \\        text = msg["params"]["input"][0]["text"]
        \\        if text == "cancel-before-turn-started":
        \\            time.sleep(0.05)
        \\            send({"jsonrpc": "2.0", "method": "turn/started", "params": {"turn": {"id": "turn-early"}}})
        \\        else:
        \\            send({"jsonrpc": "2.0", "id": mid, "result": {"turn": {"id": "turn-real"}}})
        \\            send({"jsonrpc": "2.0", "method": "turn/completed", "params": {"turn": {"id": "turn-stale", "status": "failed", "error": {"message": "stale"}}}})
        \\            send({"jsonrpc": "2.0", "method": "item/agentMessage/delta", "params": {"delta": "matched-ok"}})
        \\            send({"jsonrpc": "2.0", "method": "turn/completed", "params": {"turn": {"id": "turn-real", "status": "completed"}}})
        \\    elif method == "turn/interrupt":
        \\        tid = msg["params"]["turnId"]
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {}})
        \\        send({"jsonrpc": "2.0", "method": "turn/completed", "params": {"turn": {"id": tid, "status": "interrupted"}}})
        \\
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const script = try std.fs.path.join(allocator, &.{ cwd, "fake_codex_turn_fsm.py" });
    defer allocator.free(script);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin");

    var client = try Client.init(allocator, io, .{
        .binary = script,
        .cwd = cwd,
        .host_environ = &env,
    });
    defer client.deinit();

    var never_cancel = std.atomic.Value(bool).init(false);
    const matched = try client.prompt(allocator, "stale-check", &never_cancel, null);
    defer matched.deinit(allocator);
    try std.testing.expectEqualStrings("matched-ok", matched.text);
    try std.testing.expectEqualStrings("end_turn", matched.stop_reason);

    const CancelOnSend = struct {
        flag: *std.atomic.Value(bool),
        fn onSent(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.flag.store(true, .release);
        }
    };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var cancel_obs = CancelOnSend{ .flag = &cancel_flag };
    const started = Io.Clock.awake.now(io);
    const interrupted = try client.prompt(allocator, "cancel-before-turn-started", &cancel_flag, .{
        .ctx = &cancel_obs,
        .onPromptSent = CancelOnSend.onSent,
    });
    defer interrupted.deinit(allocator);
    try std.testing.expectEqualStrings("cancelled", interrupted.stop_reason);
    try std.testing.expect(elapsedMsSince(io, started) < 1500);
}
