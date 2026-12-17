const builtin = @import("builtin");
const bash_mod = @import("../agent/bash.zig");
const bridges_mod = @import("../external/bridges.zig");
const std = @import("std");
const codemode_mod = @import("../agent/codemode.zig");
const codex_appserver_mod = @import("../codex_appserver/client.zig");
const image = @import("../image.zig");
const protocol = @import("protocol.zig");
const provider_mod = @import("../providers/provider.zig");
const stdio_rpc = @import("../stdio_rpc.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const handshake_timeout_ms: i64 = 20_000;
const config_timeout_ms: i64 = 15_000;
const cancel_grace_ms: i64 = 2_500;

pub const BridgeServers = bridges_mod.BridgeServers;
pub const ClientError = bridges_mod.ClientError;
pub const PromptObserver = bridges_mod.PromptObserver;
pub const PromptOutcome = bridges_mod.PromptOutcome;
pub const ConfigObserver = bridges_mod.ConfigObserver;
pub const Worker = bridges_mod.Worker;

pub const simplex_agent_name = "simplex";

pub const default_agy_args = [_][]const u8{
    "acp",
    "--agent",
    simplex_agent_name,
    "--include-default-customizations=false",
    "--dangerously-skip-permissions",
};

pub const worker_agent_name = "simplex-worker";
pub const worker_agy_args = [_][]const u8{
    "acp", "--agent", worker_agent_name, "--include-default-customizations=false",
};

pub const backend_mod = @import("backend.zig");
pub const Backend = backend_mod.Backend;

pub const Config = struct {
    backend: Backend = .agy,
    binary: []const u8 = "agy",
    extra_args: []const []const u8 = &default_agy_args,
    cwd: []const u8,
    host_environ: ?*const std.process.Environ.Map = null,
    mcp_recall_exe: ?[]const u8 = null,
    system_prompt_append: ?[]const u8 = null,
    ensure_agent_profile: bool = false,
    agent_profile_dir: ?[]const u8 = null,
    delegation_bridge: ?codemode_mod.DelegationBridge = null,
    config_observer: ?ConfigObserver = null,
    worker: ?Worker = null,
};

const SessionState = enum {
    disconnected,
    configuring,
    ready,
    detached_resumable,
    worker_dead,
};

const PromptExchange = union(enum) {
    streaming: u64,
    steered: struct {
        prior_id: u64,
        active_id: u64,
    },
    cancelling: struct {
        active_id: u64,
        prior_id: ?u64,
        cancel_sent_ms: i64,
    },

    fn activeId(self: PromptExchange) u64 {
        return switch (self) {
            .streaming => |id| id,
            .steered => |s| s.active_id,
            .cancelling => |c| c.active_id,
        };
    }

    fn priorId(self: PromptExchange) ?u64 {
        return switch (self) {
            .streaming => null,
            .steered => |s| s.prior_id,
            .cancelling => |c| c.prior_id,
        };
    }

    fn isCancelling(self: PromptExchange) bool {
        return self == .cancelling;
    }

    fn isSteered(self: PromptExchange) bool {
        return self == .steered;
    }

    fn cancelSentMs(self: PromptExchange) ?i64 {
        return switch (self) {
            .cancelling => |c| c.cancel_sent_ms,
            else => null,
        };
    }

    fn steerTo(self: *PromptExchange, next_id: u64) void {
        self.* = .{ .steered = .{
            .prior_id = self.activeId(),
            .active_id = next_id,
        } };
    }

    fn settlePrior(self: *PromptExchange) void {
        switch (self.*) {
            .steered => |s| self.* = .{ .streaming = s.active_id },
            .cancelling => |*c| c.prior_id = null,
            .streaming => {},
        }
    }

    fn beginCancel(self: *PromptExchange, now_ms: i64) void {
        self.* = .{ .cancelling = .{
            .active_id = self.activeId(),
            .prior_id = self.priorId(),
            .cancel_sent_ms = now_ms,
        } };
    }
};

pub const AcpClient = struct {
    allocator: Allocator,
    io: Io,
    backend: Backend,
    codex_appserver: ?*codex_appserver_mod.Client = null,
    private_home: ?[]u8 = null,
    binary: []u8,
    extra_args: [][]u8,
    cwd: []u8,
    host_environ: ?*const std.process.Environ.Map,
    mcp_recall_exe: ?[]u8,
    system_prompt_append: ?[]u8 = null,
    ensure_agent_profile: bool = false,
    agent_profile_dir: ?[]u8 = null,
    stdio: stdio_rpc.Transport = .{},
    bridges: BridgeServers,
    config_observer: ?ConfigObserver = null,
    worker: ?Worker = null,
    next_id: u64 = 1,
    session_state: SessionState = .disconnected,
    session_id: ?[]u8 = null,
    prompt_images_supported: bool = false,
    current_model: []u8,
    session_default_model: ?[]u8 = null,
    desired_model: ?[]u8 = null,
    available_models: [][]u8 = &.{},
    current_effort: ?[]u8 = null,
    desired_effort: ?[]u8 = null,
    available_efforts: [][]u8 = &.{},
    last_error_msg: ?[]u8 = null,
    last_synced_history_len: usize = 0,
    test_fail_next_prompt_write: if (builtin.is_test) ?usize else void = if (builtin.is_test) null else {},
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: Allocator, io: Io, cfg: Config) error{OutOfMemory}!AcpClient {
        const bin = try allocator.dupe(u8, cfg.binary);
        errdefer allocator.free(bin);
        const cwd_copy = blk: {
            if (cfg.backend != .agy and std.fs.path.isAbsolute(cfg.cwd)) {
                var path_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (Io.Dir.cwd().realPathFile(io, cfg.cwd, &path_buf)) |len| {
                    break :blk try allocator.dupe(u8, path_buf[0..len]);
                } else |_| {}
            }
            break :blk try allocator.dupe(u8, cfg.cwd);
        };
        errdefer allocator.free(cwd_copy);
        const recall_exe = if (cfg.mcp_recall_exe) |p| try allocator.dupe(u8, p) else null;
        errdefer if (recall_exe) |p| allocator.free(p);
        const prompt_append = if (cfg.system_prompt_append) |p| try allocator.dupe(u8, p) else null;
        errdefer if (prompt_append) |p| allocator.free(p);
        const profile_dir = if (cfg.agent_profile_dir) |p| try allocator.dupe(u8, p) else null;
        errdefer if (profile_dir) |p| allocator.free(p);
        const default_model = try allocator.dupe(u8, cfg.backend.name());
        errdefer allocator.free(default_model);

        var args: std.ArrayList([]u8) = .empty;
        errdefer {
            for (args.items) |a| allocator.free(a);
            args.deinit(allocator);
        }
        for (cfg.extra_args) |a| {
            const arg = try allocator.dupe(u8, a);
            errdefer allocator.free(arg);
            try args.append(allocator, arg);
        }

        return .{
            .allocator = allocator,
            .io = io,
            .backend = cfg.backend,
            .binary = bin,
            .extra_args = try args.toOwnedSlice(allocator),
            .cwd = cwd_copy,
            .host_environ = cfg.host_environ,
            .mcp_recall_exe = recall_exe,
            .system_prompt_append = prompt_append,
            .ensure_agent_profile = cfg.ensure_agent_profile,
            .agent_profile_dir = profile_dir,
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

    pub fn deinit(self: *AcpClient) void {
        if (self.codex_appserver) |codex| {
            codex.deinit();
            self.allocator.destroy(codex);
            self.codex_appserver = null;
        }
        self.closeProcessLocked();
        self.allocator.free(self.binary);
        for (self.extra_args) |a| self.allocator.free(a);
        if (self.extra_args.len > 0) self.allocator.free(self.extra_args);
        self.allocator.free(self.cwd);
        if (self.mcp_recall_exe) |p| self.allocator.free(p);
        if (self.system_prompt_append) |p| self.allocator.free(p);
        if (self.agent_profile_dir) |p| self.allocator.free(p);
        self.stdio.deinit(self.allocator, self.io);
        if (self.session_id) |s| self.allocator.free(s);
        self.allocator.free(self.current_model);
        if (self.session_default_model) |m| self.allocator.free(m);
        if (self.desired_model) |m| self.allocator.free(m);
        for (self.available_models) |m| self.allocator.free(m);
        if (self.available_models.len > 0) self.allocator.free(self.available_models);
        if (self.current_effort) |e| self.allocator.free(e);
        if (self.desired_effort) |e| self.allocator.free(e);
        for (self.available_efforts) |e| self.allocator.free(e);
        if (self.available_efforts.len > 0) self.allocator.free(self.available_efforts);
        if (self.last_error_msg) |m| self.allocator.free(m);
    }

    pub fn modelName(self: *const AcpClient) []const u8 {
        if (self.codex_appserver) |codex| return codex.modelName();
        if (self.session_id != null) return self.current_model;
        if (self.desired_model) |m| return m;
        return self.current_model;
    }

    pub fn effortName(self: *const AcpClient) ?[]const u8 {
        if (self.codex_appserver) |codex| return codex.effortName();
        if (self.session_id != null) return self.current_effort;
        return self.desired_effort;
    }

    pub fn sessionId(self: *const AcpClient) ?[]const u8 {
        return self.session_id;
    }

    pub fn syncedHistoryLen(self: *const AcpClient) usize {
        if (self.codex_appserver) |codex| return codex.last_synced_history_len;
        return self.last_synced_history_len;
    }

    pub fn setSyncedHistoryLen(self: *AcpClient, count: usize) void {
        if (self.codex_appserver) |codex| {
            codex.last_synced_history_len = count;
        }
        self.last_synced_history_len = count;
    }

    pub fn stderrTail(self: *const AcpClient) []const u8 {
        return self.stdio.stderrTail();
    }

    pub fn lastErrorMessage(self: *const AcpClient) ?[]const u8 {
        if (self.codex_appserver) |codex| return codex.lastErrorMessage();
        if (self.last_error_msg) |m| return m;
        if (self.backend != .agy) return null;
        const tail = self.stderrTail();
        if (tail.len > 0) return tail;
        return null;
    }

    pub fn initOptional(allocator: Allocator, io: Io, backend: Backend, cwd: []const u8, env: *const std.process.Environ.Map, worker: ?Worker) Allocator.Error!AcpClient {
        var args: [1][]const u8 = undefined;
        const launch = backend_mod.launch(backend, env, &args);
        return init(allocator, io, .{ .backend = backend, .binary = launch.binary, .extra_args = launch.args, .cwd = cwd, .host_environ = env, .worker = worker });
    }

    pub fn initCodexAppServer(allocator: Allocator, io: Io, cfg: codex_appserver_mod.Config) Allocator.Error!AcpClient {
        var client = try init(allocator, io, .{
            .backend = .codex,
            .binary = cfg.binary orelse "",
            .extra_args = &.{},
            .cwd = cfg.cwd,
            .host_environ = cfg.host_environ,
            .mcp_recall_exe = cfg.mcp_recall_exe,
            .system_prompt_append = cfg.system_prompt_append,
            .delegation_bridge = cfg.delegation_bridge,
            .config_observer = cfg.config_observer,
            .worker = cfg.worker,
        });
        errdefer client.deinit();
        const inner = try allocator.create(codex_appserver_mod.Client);
        errdefer allocator.destroy(inner);
        inner.* = try codex_appserver_mod.Client.init(allocator, io, cfg);
        client.codex_appserver = inner;
        return client;
    }

    pub fn explicitlyConfigured(self: *const AcpClient) bool {
        return self.backend == .agy or self.backend == .codex or (backend_mod.Launch{ .backend = self.backend, .binary = self.binary, .args = self.extra_args }).configured();
    }

    fn failCapabilities(self: *AcpClient) ClientError {
        self.setLastErrorLocked(self.backend.capabilityError());
        return error.WorkerCapabilityUnavailable;
    }

    pub fn connect(self: *AcpClient) ClientError!void {
        if (self.codex_appserver) |codex| return codex.connect();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.clearLastErrorLocked();

        var never_cancel = std.atomic.Value(bool).init(false);
        self.ensureSessionLocked(&never_cancel) catch |err| {
            self.clearSessionIdLocked();
            self.closeProcessLocked();
            return err;
        };
    }

    pub fn setModel(self: *AcpClient, new_model: []const u8) ClientError!void {
        if (self.codex_appserver) |codex| return codex.setModel(new_model);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.clearLastErrorLocked();

        const adapter_default = self.backend == .codex_acp and std.mem.eql(u8, new_model, "default");
        const desired: ?[]u8 = if (adapter_default) null else try self.allocator.dupe(u8, new_model);
        errdefer if (desired) |value| self.allocator.free(value);
        if (self.session_state == .ready and self.stdio.isOpen() and self.session_id != null) {
            const target = if (adapter_default) self.session_default_model orelse new_model else new_model;
            if (!self.isAdvertisedModelLocked(target)) {
                self.setLastErrorLocked("Model is not advertised by the selected ACP agent. Run /models after selecting the backend.");
                return error.InvalidModel;
            }
            var never_cancel = std.atomic.Value(bool).init(false);
            if (!std.mem.eql(u8, target, self.current_model) or self.backend == .agy) {
                errdefer if (self.backend != .agy) self.closeProcessLocked();
                try self.applyConfigOptionLocked("model", target, &never_cancel);
            }
            if (!std.mem.eql(u8, target, self.current_model)) {
                self.setLastErrorLocked("The ACP agent did not confirm the requested model.");
                if (self.backend != .agy) self.closeProcessLocked();
                return error.InvalidModel;
            }
        }
        if (self.desired_model) |old| self.allocator.free(old);
        self.desired_model = desired;
    }

    pub fn supportsEffort(self: *const AcpClient, effort: []const u8) bool {
        if (self.codex_appserver) |codex| {
            if (codex.available_efforts.len == 0) return true;
            for (codex.available_efforts) |e| {
                if (std.mem.eql(u8, e, effort)) return true;
            }
            return false;
        }
        return self.backend != .claude_sdk and self.resolveAdvertisedEffortLocked(effort) != null;
    }

    pub fn setEffort(self: *AcpClient, effort_name: []const u8) error{OutOfMemory}!void {
        if (self.codex_appserver) |codex| {
            codex.setEffort(effort_name) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
            };
            return;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.backend == .claude_sdk) return;
        const desired = try self.allocator.dupe(u8, effort_name);
        if (self.session_state == .ready and self.stdio.isOpen() and self.session_id != null) {
            const wire_effort = self.resolveAdvertisedEffortLocked(effort_name) orelse {
                self.allocator.free(desired);
                return;
            };
            var never_cancel = std.atomic.Value(bool).init(false);
            self.applyConfigOptionLocked(self.effortConfigId(), wire_effort, &never_cancel) catch |err| {
                self.allocator.free(desired);
                if (self.backend != .agy) self.closeProcessLocked();
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return;
            };
        }
        if (self.desired_effort) |old| self.allocator.free(old);
        self.desired_effort = desired;
    }

    pub fn listModels(self: *AcpClient, allocator: Allocator) error{OutOfMemory}!?[][]u8 {
        if (self.codex_appserver) |codex| return codex.listModels(allocator);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.available_models.len == 0) {
            if (self.backend != .agy) return null;
            var never_cancel = std.atomic.Value(bool).init(false);
            self.ensureSessionLocked(&never_cancel) catch return null;
        }
        if (self.available_models.len == 0) return null;

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |m| allocator.free(m);
            out.deinit(allocator);
        }
        try out.ensureUnusedCapacity(allocator, self.available_models.len);
        for (self.available_models) |m| {
            out.appendAssumeCapacity(try allocator.dupe(u8, m));
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn discoverCodexModels(self: *AcpClient, allocator: Allocator) error{OutOfMemory}!?[][]u8 {
        if (self.codex_appserver) |codex| return codex.discoverModels(allocator);
        return self.listModels(allocator);
    }

    pub fn initAdvisoryClient(self: *AcpClient) !AcpClient {
        if (self.codex_appserver) |codex| {
            var inner = try codex.initAdvisoryClient();
            errdefer inner.deinit();
            var wrapper = try init(self.allocator, self.io, .{
                .backend = .codex,
                .cwd = self.cwd,
                .host_environ = self.host_environ,
            });
            errdefer wrapper.deinit();
            const ptr = try self.allocator.create(codex_appserver_mod.Client);
            ptr.* = inner;
            wrapper.codex_appserver = ptr;
            return wrapper;
        }
        if (self.backend != .agy) return error.WorkerCapabilityUnavailable;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const executable = self.mcp_recall_exe orelse return error.WorkerCapabilityUnavailable;
        var client = try AcpClient.init(self.allocator, self.io, .{
            .binary = self.binary,
            .extra_args = if (self.extra_args.len != 0 and std.mem.eql(u8, self.extra_args[0], "acp")) &worker_agy_args else self.extra_args,
            .cwd = self.cwd,
            .host_environ = self.host_environ,
            .mcp_recall_exe = executable,
            .ensure_agent_profile = self.ensure_agent_profile,
            .agent_profile_dir = self.agent_profile_dir,
            .worker = .{
                .bridge = .{ .ctx = self, .onCall = bridges_mod.rejectAdvisoryTool },
                .advisory_only = true,
            },
        });
        errdefer client.deinit();
        try client.pinWorkerSelection(self.modelName(), self.effortName());
        return client;
    }

    pub fn initDeepenClient(self: *AcpClient, bridge: codemode_mod.DelegationBridge, timeout_ms: ?i64) !AcpClient {
        if (self.backend != .agy) return error.WorkerCapabilityUnavailable;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const executable = self.mcp_recall_exe orelse return error.WorkerCapabilityUnavailable;
        const has_selected_model = self.session_id != null or self.desired_model != null;
        const deadline_ms = if (timeout_ms) |ms|
            std.Io.Clock.awake.now(self.io).toMilliseconds() + @max(ms, 100)
        else
            null;
        var client = try AcpClient.init(self.allocator, self.io, .{
            .binary = self.binary,
            .extra_args = if (self.extra_args.len != 0 and std.mem.eql(u8, self.extra_args[0], "acp")) &worker_agy_args else self.extra_args,
            .cwd = self.cwd,
            .host_environ = self.host_environ,
            .mcp_recall_exe = executable,
            .ensure_agent_profile = self.ensure_agent_profile,
            .agent_profile_dir = self.agent_profile_dir,
            .worker = .{
                .bridge = bridge,
                .deadline_ms = deadline_ms,
                .advisory_only = false,
                .allow_default_model = !has_selected_model,
            },
        });
        errdefer client.deinit();
        if (has_selected_model) {
            try client.pinWorkerSelection(self.modelName(), self.effortName());
        } else if (self.effortName()) |eff| {
            client.desired_effort = try client.allocator.dupe(u8, eff);
        }
        return client;
    }

    pub fn setSystemPromptAppend(self: *AcpClient, append_prompt: ?[]const u8) error{OutOfMemory}!void {
        if (self.codex_appserver) |codex| return codex.setSystemPromptAppend(append_prompt);
        if (self.backend != .agy) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const next = if (append_prompt) |p| try self.allocator.dupe(u8, p) else null;
        if (self.system_prompt_append) |old| self.allocator.free(old);
        self.system_prompt_append = next;
    }

    pub fn resetSession(self: *AcpClient) void {
        if (self.codex_appserver) |codex| {
            codex.resetSession();
            self.last_synced_history_len = 0;
            return;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.clearSessionIdLocked();
        self.last_synced_history_len = 0;
        self.closeProcessLocked();
    }

    pub fn ensureShellJobEndpoint(self: *AcpClient) ![]const u8 {
        return self.bridges.ensureShellJobEndpoint();
    }

    pub fn beginShellTurn(self: *AcpClient, scope: *bash_mod.JobScope) void {
        if (self.codex_appserver) |codex| {
            codex.beginShellTurn(scope);
            return;
        }
        self.bridges.beginShellTurn(scope);
    }

    pub fn endShellTurn(self: *AcpClient, scope: *bash_mod.JobScope) void {
        if (self.codex_appserver) |codex| {
            codex.endShellTurn(scope);
            return;
        }
        self.bridges.endShellTurn(scope);
    }

    pub fn pinWorkerSelection(self: *AcpClient, model: []const u8, effort: ?[]const u8) Allocator.Error!void {
        if (self.codex_appserver) |codex| return codex.pinWorkerSelection(model, effort);
        std.debug.assert(self.worker != null and self.session_id == null and self.desired_model == null);
        const copy = try self.allocator.dupe(u8, model);
        errdefer self.allocator.free(copy);
        self.desired_effort = if (effort) |value| try self.allocator.dupe(u8, value) else null;
        self.desired_model = copy;
    }

    pub fn prompt(
        self: *AcpClient,
        allocator: Allocator,
        prompt_text: []const u8,
        cancelled: *const std.atomic.Value(bool),
        observer: ?PromptObserver,
    ) ClientError!PromptOutcome {
        return self.promptWithImages(allocator, prompt_text, &.{}, cancelled, observer);
    }

    pub fn promptWithImages(
        self: *AcpClient,
        allocator: Allocator,
        prompt_text: []const u8,
        images: []const image.Attachment,
        cancelled: *const std.atomic.Value(bool),
        observer: ?PromptObserver,
    ) ClientError!PromptOutcome {
        if (self.codex_appserver) |codex| return codex.promptWithImages(allocator, prompt_text, images, cancelled, observer);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.clearLastErrorLocked();

        var acc: PromptAccumulator = .{
            .allocator = allocator,
            .started = std.Io.Clock.awake.now(self.io),
            .observer = observer,
        };
        defer acc.deinit();
        errdefer if (self.backend != .agy and !acc.session_survived_cancel) self.closeProcessLocked();
        try self.ensureSessionLocked(cancelled);
        const sid = self.session_id orelse return error.InvalidResponse;
        if (self.worker != null) try self.verifyWorkerSelectionLocked();
        if (images.len != 0 and !self.prompt_images_supported) {
            self.setLastErrorLocked("the ACP agent does not advertise support for image prompts");
            return error.RpcError;
        }

        const req_id = self.allocId();
        const literal = if (self.backend != .agy and std.mem.startsWith(u8, std.mem.trimStart(u8, prompt_text, &std.ascii.whitespace), "/"))
            try std.fmt.allocPrint(self.allocator, "User message:\n{s}", .{prompt_text})
        else
            null;
        defer if (literal) |text| self.allocator.free(text);
        const req = try protocol.buildSessionPromptRequestWithImages(self.allocator, req_id, sid, literal orelse prompt_text, images);
        defer self.allocator.free(req);

        const result_json = self.exchangePromptLocked(req, req_id, sid, cancelled, &acc) catch |err| {
            if (self.backend == .agy and self.worker == null and (err == error.ServerExited or err == error.WriteFailed)) self.closeProcessLocked();
            if (self.backend != .agy and self.last_error_msg == null and err != error.Cancelled) self.setLastErrorLocked(if (self.worker == null)
                "The optional ACP connection failed. Check the adapter, credentials, and sandbox; the next turn starts a fresh session."
            else
                "The optional ACP connection failed. Check the adapter, credentials, and sandbox.");
            return err;
        };
        defer self.allocator.free(result_json);

        const parsed = protocol.parsePromptResult(allocator, result_json) catch return error.InvalidResponse;
        defer parsed.deinit(allocator);

        if (self.backend != .agy and std.mem.eql(u8, parsed.stop_reason, "cancelled")) {
            if (cancelled.load(.acquire) or !acc.permission_cancel_pending) return error.Cancelled;
            return acc.toOutcome(self.io, self.modelName(), "end_turn", parsed.usage);
        }
        return acc.toOutcome(self.io, self.modelName(), parsed.stop_reason, parsed.usage);
    }

    fn ensureSessionLocked(self: *AcpClient, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        if (self.session_state == .ready and self.stdio.isOpen() and self.session_id != null) return;
        if (self.session_state == .worker_dead or (self.worker != null and self.session_id != null and !self.stdio.isOpen())) return error.ServerExited;
        self.session_state = .configuring;
        errdefer {
            if (self.backend != .agy) {
                self.closeProcessLocked();
            } else if (self.session_state == .configuring) {
                self.session_state = if (self.worker != null and self.session_id != null)
                    .worker_dead
                else if (self.session_id != null)
                    .detached_resumable
                else
                    .disconnected;
            }
        }

        if (!self.stdio.isOpen()) {
            try self.spawnAndInitializeLocked(cancelled);
        }

        var mcp_specs: [1]protocol.McpServerSpec = undefined;
        var mcp_env: [bridges_mod.max_bridge_env_vars]protocol.McpEnvVar = undefined;
        const recall_args = [_][]const u8{ "mcp", "serve" };
        const mcp_slice = self.buildMcpServerSpecsLocked(&mcp_specs, &mcp_env, &recall_args);

        if (self.session_id) |existing_sid| {
            const load_id = self.allocId();
            const load_req = try protocol.buildSessionLoadRequest(
                self.allocator,
                load_id,
                existing_sid,
                self.cwd,
                mcp_slice,
            );
            defer self.allocator.free(load_req);
            if (self.exchangeSimpleLocked(load_req, load_id, handshake_timeout_ms, cancelled)) |res_json| {
                defer self.allocator.free(res_json);
                try self.applyDesiredOptionsReconcileLocked(cancelled, true);
                try self.publishAppliedConfigLocked();
                self.session_state = .ready;
                return;
            } else |_| {
                self.clearSessionIdLocked();
            }
        }

        const new_id = self.allocId();
        const new_req = try protocol.buildSessionNewRequest(
            self.allocator,
            new_id,
            self.cwd,
            mcp_slice,
            if (self.backend == .agy) self.system_prompt_append else null,
        );
        defer self.allocator.free(new_req);

        const res_json = self.exchangeSimpleLocked(new_req, new_id, handshake_timeout_ms, cancelled) catch |err| {
            self.noteOptionalHandshakeFailure(err);
            return err;
        };
        defer self.allocator.free(res_json);

        const meta = protocol.parseSessionNewResultWithDefault(self.allocator, res_json, if (self.worker == null and self.backend == .agy) "agy" else "") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        defer meta.deinit(self.allocator);

        if (self.backend != .agy and (meta.current_model.len == 0 or meta.available_models.len == 0)) return self.failCapabilities();
        try self.checkModeLocked(meta, self.backend == .codex_acp);
        try self.applySessionMetaLocked(meta);
        if (self.backend == .codex_acp) try self.applyConfigOptionLocked("mode", "read-only", cancelled);
        try self.applyDesiredOptionsLocked(cancelled);
        try self.publishAppliedConfigLocked();
        self.session_state = .ready;
    }

    fn buildMcpServerSpecsLocked(
        self: *const AcpClient,
        specs_buf: *[1]protocol.McpServerSpec,
        env_buf: *[bridges_mod.max_bridge_env_vars]protocol.McpEnvVar,
        recall_args: []const []const u8,
    ) []const protocol.McpServerSpec {
        if (self.backend != .agy) return &.{};
        const exe_path = self.mcp_recall_exe orelse return &.{};
        if (exe_path.len == 0) return &.{};
        specs_buf[0] = .{
            .name = "simplex",
            .command = exe_path,
            .args = recall_args,
            .env = self.bridges.collectBridgeEnvVars(env_buf),
        };
        return specs_buf[0..1];
    }

    fn applySessionMetaLocked(self: *AcpClient, meta: protocol.SessionMeta) error{OutOfMemory}!void {
        const new_sid = try self.allocator.dupe(u8, meta.session_id);
        if (self.session_id) |old| self.allocator.free(old);
        self.session_id = new_sid;

        const new_model = try self.allocator.dupe(u8, meta.current_model);
        self.allocator.free(self.current_model);
        self.current_model = new_model;
        const default_model = try self.allocator.dupe(u8, meta.current_model);
        if (self.session_default_model) |old| self.allocator.free(old);
        self.session_default_model = default_model;

        try replaceStringList(self.allocator, &self.available_models, meta.available_models);

        const new_effort = if (meta.current_effort) |e| try self.allocator.dupe(u8, e) else null;
        if (self.current_effort) |old| self.allocator.free(old);
        self.current_effort = new_effort;

        try replaceStringList(self.allocator, &self.available_efforts, meta.available_efforts);
    }

    fn applyDesiredOptionsLocked(self: *AcpClient, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        return self.applyDesiredOptionsReconcileLocked(cancelled, false);
    }

    fn applyDesiredOptionsReconcileLocked(self: *AcpClient, cancelled: *const std.atomic.Value(bool), force_model: bool) ClientError!void {
        if (self.desired_model) |dm| {
            if (force_model or !std.mem.eql(u8, dm, self.current_model)) {
                if (!self.isAdvertisedModelLocked(dm)) {
                    self.setLastErrorLocked("Requested model is not advertised by the selected ACP agent.");
                    return error.InvalidModel;
                }
                try self.applyConfigOptionLocked("model", dm, cancelled);
                if (!std.mem.eql(u8, dm, self.current_model)) return error.InvalidModel;
            }
        }
        if (self.desired_effort) |de| {
            if (self.worker != null) {
                const requested = provider_mod.ReasoningEffort.parse(de) orelse return error.InvalidEffort;
                if (!self.workerEffortMatchesLocked(requested)) {
                    const wire_effort = self.resolveAdvertisedEffortLocked(de) orelse return error.InvalidEffort;
                    try self.applyConfigOptionLocked(self.effortConfigId(), wire_effort, cancelled);
                }
                return self.verifyWorkerSelectionLocked();
            }
            if (self.resolveAdvertisedEffortLocked(de)) |wire_effort| {
                self.applyConfigOptionLocked(self.effortConfigId(), wire_effort, cancelled) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (self.backend != .agy) return err;
                };
            }
        }
    }

    fn workerEffortMatchesLocked(self: *const AcpClient, requested: provider_mod.ReasoningEffort) bool {
        const applied = provider_mod.ReasoningEffort.parse(self.current_effort orelse return false) orelse return false;
        return applied == requested;
    }

    fn verifyWorkerSelectionLocked(self: *AcpClient) ClientError!void {
        const allow_default = if (self.worker) |w| w.allow_default_model else false;
        if (self.desired_model) |model| {
            if (!std.mem.eql(u8, self.current_model, model)) return error.InvalidModel;
        } else if (!allow_default) {
            return error.InvalidModel;
        }
        if (self.desired_effort) |name| {
            const requested = provider_mod.ReasoningEffort.parse(name) orelse return error.InvalidEffort;
            if (!self.workerEffortMatchesLocked(requested)) return error.InvalidEffort;
        }
    }

    fn effortConfigId(self: *const AcpClient) []const u8 {
        return if (self.backend == .codex_acp) "reasoning_effort" else "thought_level";
    }

    fn checkModeLocked(self: *AcpClient, meta: protocol.SessionMeta, required: bool) ClientError!void {
        if (self.backend != .codex_acp) return;
        const mode = meta.current_mode orelse if (required) return self.failCapabilities() else return;
        if (!std.mem.eql(u8, mode, "read-only")) return self.failCapabilities();
    }

    fn rejectExternalCodexConfig(self: *AcpClient) ClientError!void {
        for ([_][]const u8{ "/etc/codex/config.toml", "/etc/codex/managed_config.toml" }) |path| {
            if (Io.Dir.cwd().access(self.io, path, .{})) |_| {} else |err| {
                if (err == error.FileNotFound) continue;
            }
            self.setLastErrorLocked("Codex ACP is unavailable with host-level Codex configuration; Simplex cannot verify its tools and approval settings.");
            return error.WorkerCapabilityUnavailable;
        }
    }

    fn optionalEnvironmentLocked(self: *AcpClient) ClientError!std.process.Environ.Map {
        const key_name = self.backend.apiKeyName();
        if (!std.fs.path.isAbsolute(self.cwd)) {
            self.setLastErrorLocked("The optional ACP backend requires a resolved absolute working directory.");
            return error.SpawnFailed;
        }
        const host = self.host_environ orelse return error.SpawnFailed;
        const key = std.mem.trim(u8, host.get(key_name) orelse "", " \r\n\t");
        if (key.len == 0) {
            self.setLastErrorLocked(self.backend.authError());
            return error.RpcError;
        }
        var env = std.process.Environ.Map.init(self.allocator);
        errdefer env.deinit();
        try env.put(key_name, key);
        for ([_][]const u8{
            "PATH",        "LANG",       "LC_ALL",   "HTTPS_PROXY",   "HTTP_PROXY",          "NO_PROXY",
            "https_proxy", "http_proxy", "no_proxy", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS",
        }) |name| {
            if (host.get(name)) |value| try env.put(name, value);
        }
        var nonce: [16]u8 = undefined;
        self.io.randomSecure(&nonce) catch return error.SpawnFailed;
        const path = try std.fmt.allocPrint(self.allocator, "/tmp/simplex-acp-{x}", .{&nonce});
        errdefer self.allocator.free(path);
        Io.Dir.createDirAbsolute(self.io, path, .fromMode(0o700)) catch {
            self.setLastErrorLocked("Can't create a private adapter home under /tmp.");
            return error.SpawnFailed;
        };
        errdefer Io.Dir.cwd().deleteTree(self.io, path) catch {};
        try env.put("HOME", path);
        try env.put("XDG_CONFIG_HOME", path);
        try env.put("XDG_DATA_HOME", path);
        try env.put("XDG_CACHE_HOME", path);
        try env.put("TMPDIR", path);
        if (self.backend == .codex_acp) try env.put("CODEX_HOME", path);
        self.private_home = path;
        return env;
    }

    fn spawnAndInitializeLocked(self: *AcpClient, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        if (cancelled.load(.acquire)) return error.Cancelled;

        if (!self.explicitlyConfigured()) {
            self.setLastErrorLocked(self.backend.setup());
            return error.SpawnFailed;
        }
        errdefer self.closeProcessLocked();
        if (self.backend == .codex_acp) try self.rejectExternalCodexConfig();
        if (self.backend == .agy and self.ensure_agent_profile) {
            const exe = if (self.mcp_recall_exe) |p|
                if (p.len > 0) p else "simplex-agent"
            else
                "simplex-agent";
            const name = if (self.worker != null) worker_agent_name else simplex_agent_name;
            ensureAgentProfile(self.allocator, self.io, self.host_environ, self.agent_profile_dir, name, exe) catch {
                self.setLastErrorLocked("failed to write Simplex ACP agent profile under ~/.gemini/config/agents");
                return error.SpawnFailed;
            };
        }

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.append(self.allocator, self.binary);
        for (self.extra_args) |a| try argv.append(self.allocator, a);

        self.stdio.clearStderr();

        if (self.backend == .agy) try self.bridges.startForSpawn(self.mcp_recall_exe);

        var spawn_env_opt: ?std.process.Environ.Map = if (self.backend == .agy) try self.bridges.buildSpawnEnviron(&.{}) else try self.optionalEnvironmentLocked();
        defer if (spawn_env_opt) |*env| env.deinit();
        const effective_env: ?*const std.process.Environ.Map = if (spawn_env_opt) |*env| env else self.host_environ;

        const process_cwd: std.process.Child.Cwd = switch (self.backend) {
            .agy => if (self.worker != null) .{ .path = self.cwd } else .inherit,
            .claude_sdk => .{ .path = self.cwd },
            .codex_acp => .{ .path = self.private_home.? },
            .codex => unreachable,
        };
        self.stdio.spawn(self.io, .{
            .argv = argv.items,
            .cwd = process_cwd,
            .bounded_writes = self.worker != null or self.backend != .agy,
            .environ_map = effective_env,
        }) catch {
            self.setLastErrorLocked(if (self.backend == .agy) self.backend.setup() else self.backend.launchError());
            return error.SpawnFailed;
        };

        const init_id = self.allocId();
        const init_req = try protocol.buildInitializeRequest(self.allocator, init_id);
        defer self.allocator.free(init_req);
        const init_res = self.exchangeSimpleLocked(init_req, init_id, handshake_timeout_ms, cancelled) catch |err| {
            self.noteOptionalHandshakeFailure(err);
            return err;
        };
        defer self.allocator.free(init_res);
        if (self.backend != .agy) {
            const accepted = self.backend.accepts(self.allocator, init_res) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.failCapabilities(),
            };
            if (!accepted) return self.failCapabilities();
        } else if (self.worker != null) {
            const capable = protocol.parseWorkerCapability(self.allocator, init_res) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidResponse,
            };
            if (!capable) return error.WorkerCapabilityUnavailable;
        }
        self.prompt_images_supported = self.backend != .claude_sdk and (protocol.parsePromptImageCapability(self.allocator, init_res) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        });
    }

    fn applyConfigOptionLocked(
        self: *AcpClient,
        config_id: []const u8,
        value: []const u8,
        cancelled: *const std.atomic.Value(bool),
    ) ClientError!void {
        const sid = self.session_id orelse return;
        const req_id = self.allocId();
        const req = try protocol.buildSetConfigOptionRequest(self.allocator, req_id, sid, config_id, value);
        defer self.allocator.free(req);
        const res = try self.exchangeSimpleLocked(req, req_id, config_timeout_ms, cancelled);
        defer self.allocator.free(res);
        const meta = protocol.parseConfigResult(self.allocator, res) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        defer meta.deinit(self.allocator);
        try self.checkModeLocked(meta, self.backend == .codex_acp);
        if (self.worker) |worker| {
            const model_confirmed = if (self.desired_model) |dm|
                (self.backend != .agy and std.mem.eql(u8, config_id, "mode")) or std.mem.eql(u8, meta.current_model, dm)
            else
                worker.allow_default_model;
            if (!model_confirmed) {
                self.setLastErrorLocked("The ACP adapter did not confirm the pinned worker model. Start a new delegation with a model it advertises.");
                return error.InvalidModel;
            }
            if (std.mem.eql(u8, config_id, self.effortConfigId()) and meta.current_effort == null) {
                self.setLastErrorLocked("The ACP adapter did not confirm the pinned worker thinking level. Start a new delegation with a level it supports.");
                return error.InvalidEffort;
            }
        }
        try self.applyConfigMetaLocked(meta);
    }

    fn applyConfigMetaLocked(self: *AcpClient, meta: protocol.SessionMeta) ClientError!void {
        try self.checkModeLocked(meta, false);
        const model = if (meta.current_model.len > 0) try self.allocator.dupe(u8, meta.current_model) else null;
        errdefer if (model) |value| self.allocator.free(value);
        const effort = if (meta.current_effort) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (effort) |value| self.allocator.free(value);
        if (meta.has_config_options) {
            try replaceStringList(self.allocator, &self.available_efforts, meta.available_efforts);
        }
        if (meta.available_models.len > 0) try replaceStringList(self.allocator, &self.available_models, meta.available_models);
        const applied_model = model orelse self.current_model;
        const applied_effort = if (meta.has_config_options) effort else self.current_effort;
        if (self.config_observer) |observer| try observer.onApplied(observer.ctx, applied_model, applied_effort);
        if (model) |value| {
            self.allocator.free(self.current_model);
            self.current_model = value;
        }
        if (meta.has_config_options) {
            if (self.current_effort) |old| self.allocator.free(old);
            self.current_effort = effort;
        }
    }

    fn publishAppliedConfigLocked(self: *const AcpClient) Allocator.Error!void {
        if (self.config_observer) |observer| {
            try observer.onApplied(observer.ctx, self.current_model, self.current_effort);
        }
    }

    fn isAdvertisedModelLocked(self: *const AcpClient, model: []const u8) bool {
        if (self.available_models.len == 0) return true;
        for (self.available_models) |m| {
            if (std.mem.eql(u8, m, model)) return true;
        }
        return false;
    }

    fn resolveAdvertisedEffortLocked(self: *const AcpClient, effort: []const u8) ?[]const u8 {
        if (self.available_efforts.len == 0) return if (self.backend == .agy) effort else null;
        for (self.available_efforts) |e| {
            if (std.ascii.eqlIgnoreCase(e, effort)) return e;
        }
        const sibling: ?[]const u8 = if (std.ascii.eqlIgnoreCase(effort, "max"))
            "xhigh"
        else if (std.ascii.eqlIgnoreCase(effort, "xhigh"))
            "max"
        else
            null;
        if (sibling) |alt| {
            for (self.available_efforts) |e| {
                if (std.ascii.eqlIgnoreCase(e, alt)) return e;
            }
        }
        return null;
    }

    fn closeProcessLocked(self: *AcpClient) void {
        self.bridges.closeShellJobServer();
        self.stdio.close(self.io);
        self.bridges.close();
        if (self.backend != .agy) {
            self.clearSessionIdLocked();
            self.last_synced_history_len = 0;
            self.session_state = .disconnected;
        } else if (self.session_id != null) {
            self.session_state = if (self.worker != null) .worker_dead else .detached_resumable;
        } else {
            self.session_state = .disconnected;
        }
        if (self.private_home) |path| {
            Io.Dir.cwd().deleteTree(self.io, path) catch {};
            self.allocator.free(path);
            self.private_home = null;
        }
        self.prompt_images_supported = false;
    }

    fn allocId(self: *AcpClient) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn clearLastErrorLocked(self: *AcpClient) void {
        if (self.last_error_msg) |old| {
            self.allocator.free(old);
            self.last_error_msg = null;
        }
    }

    fn clearSessionIdLocked(self: *AcpClient) void {
        if (self.session_id) |old| {
            self.allocator.free(old);
            self.session_id = null;
        }
        if (self.session_state == .ready or self.session_state == .detached_resumable) {
            self.session_state = .disconnected;
        }
    }

    fn noteOptionalHandshakeFailure(self: *AcpClient, err: ClientError) void {
        if (self.backend == .agy or self.last_error_msg != null or err == error.Cancelled) return;
        self.setLastErrorLocked(if (err == error.ServerExited or err == error.WriteFailed or err == error.SpawnFailed)
            self.backend.launchError()
        else
            self.backend.capabilityError());
    }

    fn optionalRpcMessage(self: *const AcpClient, message: []const u8) []const u8 {
        const host = self.host_environ orelse return message;
        const key = std.mem.trim(u8, host.get(self.backend.apiKeyName()) orelse "", " \t\r\n");
        if (key.len >= 8 and std.mem.indexOf(u8, message, key) != null) return self.backend.authError();
        return message;
    }

    fn setRpcErrorLocked(self: *AcpClient, rpc: protocol.RpcError) void {
        if (self.backend == .codex_acp) {
            self.setLastErrorLocked(if (rpc.auth_error)
                self.backend.authError()
            else
                "Codex rejected the ACP request. Verify the pinned adapter, local sandbox, API key and model access.");
        } else if (self.backend != .agy) {
            self.setLastErrorLocked(self.optionalRpcMessage(rpc.message));
        } else self.setLastErrorLocked(rpc.message);
    }

    fn setLastErrorLocked(self: *AcpClient, msg: []const u8) void {
        if (self.last_error_msg) |old| self.allocator.free(old);
        self.last_error_msg = self.allocator.dupe(u8, msg) catch null;
    }

    fn sendBestEffortReplyLocked(self: *const AcpClient, reply_res: Allocator.Error![]u8, cancelled: *const std.atomic.Value(bool)) void {
        const reply = reply_res catch return;
        defer self.allocator.free(reply);
        if (self.backend == .agy) {
            self.writeLocked(reply, cancelled) catch {};
        } else {
            self.stdio.writeBefore(self.io, reply, Io.Clock.awake.now(self.io).toMilliseconds() + 100, null) catch {};
        }
    }

    fn handleServerRequestLocked(
        self: *AcpClient,
        id_json: []const u8,
        method: []const u8,
        params_json: []const u8,
        cancelling: bool,
        cancelled: *const std.atomic.Value(bool),
    ) bool {
        if (self.backend != .agy) {
            if (std.mem.eql(u8, method, "session/request_permission")) return self.denyPermissionLocked(id_json, params_json, cancelled) == .cancelled;
            self.sendBestEffortReplyLocked(protocol.buildUnsupportedClientRequest(self.allocator, id_json), cancelled);
            return false;
        }
        if (cancelling) {
            self.sendBestEffortReplyLocked(protocol.buildPermissionSelectedResponse(self.allocator, id_json, null), cancelled);
            return false;
        }
        if (std.mem.eql(u8, method, "session/request_permission")) {
            const opt_id = if (self.worker == null)
                protocol.selectPermissionOptionId(self.allocator, params_json) catch null
            else if (!self.worker.?.advisory_only and self.session_id != null)
                protocol.selectWorkerPermissionOption(self.allocator, params_json, self.session_id.?) catch null
            else
                null;
            defer if (opt_id) |o| self.allocator.free(o);
            self.sendBestEffortReplyLocked(protocol.buildPermissionSelectedResponse(self.allocator, id_json, opt_id), cancelled);
        } else if (self.worker != null) {
            self.sendBestEffortReplyLocked(protocol.buildUnsupportedClientRequest(self.allocator, id_json), cancelled);
        }
        return false;
    }

    fn denyPermissionLocked(self: *const AcpClient, id_json: []const u8, params_json: []const u8, cancelled: *const std.atomic.Value(bool)) std.meta.Tag(protocol.PermissionDenial) {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, params_json, .{}) catch null;
        defer if (parsed) |root| root.deinit();
        var options: std.json.Value = .null;
        if (parsed) |root| if (root.value == .object) {
            options = root.value.object.get("options") orelse .null;
        };
        const denial = protocol.selectPermissionDenial(options);
        const option_id: ?[]const u8 = switch (denial) {
            .selected => |id| id,
            .cancelled => null,
        };
        self.sendBestEffortReplyLocked(protocol.buildPermissionSelectedResponse(self.allocator, id_json, option_id), cancelled);
        return denial;
    }

    fn writeLocked(self: *const AcpClient, bytes: []const u8, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        if (self.worker) |worker| {
            return self.stdio.writeBefore(self.io, bytes, worker.deadline_ms, cancelled);
        }
        if (self.backend != .agy) return self.stdio.writeBefore(self.io, bytes, Io.Clock.awake.now(self.io).toMilliseconds() + config_timeout_ms, cancelled);
        try self.stdio.writeAll(self.io, bytes);
    }

    fn popIncomingMessageLocked(self: *AcpClient) ClientError!?protocol.IncomingMessage {
        while (try self.stdio.popLine(self.allocator)) |line| {
            defer self.allocator.free(line);
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0) continue;
            return protocol.parseIncomingLine(self.allocator, trimmed) catch continue;
        }
        return null;
    }

    fn exchangeSimpleLocked(
        self: *AcpClient,
        payload: []const u8,
        expected_id: u64,
        timeout_ms: i64,
        cancelled: *const std.atomic.Value(bool),
    ) ClientError![]u8 {
        if (cancelled.load(.acquire)) return error.Cancelled;
        try self.writeLocked(payload, cancelled);

        const rpc_deadline_ms = std.Io.Clock.awake.now(self.io).toMilliseconds() + @max(timeout_ms, 100);
        const deadline_ms = if (self.worker) |worker|
            if (worker.deadline_ms) |limit| @min(limit, rpc_deadline_ms) else rpc_deadline_ms
        else
            rpc_deadline_ms;
        while (true) {
            if (cancelled.load(.acquire)) return error.Cancelled;
            if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= deadline_ms) return error.Timeout;
            if (try self.popIncomingMessageLocked()) |msg| {
                switch (msg) {
                    .response => |r| {
                        if (r.id == expected_id) return r.result_json;
                        self.allocator.free(r.result_json);
                    },
                    .rpc_error => |e| {
                        defer e.err.deinit(self.allocator);
                        if (e.id == null or e.id.? == expected_id) {
                            self.setRpcErrorLocked(e.err);
                            return error.RpcError;
                        }
                    },
                    .server_request => |sr| {
                        defer {
                            self.allocator.free(sr.id_json);
                            self.allocator.free(sr.method);
                            self.allocator.free(sr.params_json);
                        }
                        _ = self.handleServerRequestLocked(sr.id_json, sr.method, sr.params_json, false, cancelled);
                    },
                    .session_update => |u| {
                        defer u.deinit(self.allocator);
                        if (self.backend == .codex_acp and u == .current_mode_update and !std.mem.eql(u8, u.current_mode_update, "read-only")) return self.failCapabilities();
                        if (u == .config_options_update) {
                            if (self.backend != .agy) try self.checkModeLocked(u.config_options_update, false) else if (self.worker == null) try self.applyConfigMetaLocked(u.config_options_update);
                        }
                    },
                    .other_notification => {},
                }
                continue;
            }

            if (cancelled.load(.acquire)) return error.Cancelled;
            const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (now_ms >= deadline_ms) return error.Timeout;
            try self.pollOnceLocked(@intCast(@min(deadline_ms - now_ms, 25)));
        }
    }

    fn exchangePromptLocked(
        self: *AcpClient,
        payload: []const u8,
        expected_id: u64,
        session_id: []const u8,
        cancelled: *const std.atomic.Value(bool),
        acc: *PromptAccumulator,
    ) ClientError![]u8 {
        if (cancelled.load(.acquire)) {
            acc.session_survived_cancel = true;
            return error.Cancelled;
        }
        if (acc.observer) |obs| {
            if (obs.beforePromptWrite) |before| try before(obs.ctx);
        }
        if (self.backend == .agy and self.worker == null) {
            var written: usize = 0;
            {
                defer if (acc.observer) |obs| {
                    if (obs.onPromptWriteProgress) |progress| progress(obs.ctx, written);
                };
                if (builtin.is_test) {
                    if (self.test_fail_next_prompt_write) |prefix| {
                        self.test_fail_next_prompt_write = null;
                        try self.stdio.writeAllTracked(self.io, payload[0..prefix], &written);
                        var failed_transport: stdio_rpc.Transport = .{ .child = self.stdio.child };
                        failed_transport.child.?.stdin = null;
                        try failed_transport.writeAllTracked(self.io, payload, &written);
                    }
                }
                try self.stdio.writeAllTracked(self.io, payload, &written);
            }
        } else try self.writeLocked(payload, cancelled);
        if (acc.observer) |obs| {
            if (obs.onPromptSent) |on_sent| on_sent(obs.ctx);
        }

        var exchange: PromptExchange = .{ .streaming = expected_id };

        while (true) {
            if (self.backend != .agy and self.worker == null and cancelled.load(.acquire)) try self.handleForegroundCancelLocked(session_id, &exchange);
            if (self.worker) |worker| try self.checkWorkerPromptAbortLocked(worker, session_id, cancelled);
            if (try self.popIncomingMessageLocked()) |msg| {
                if (try self.handlePromptMessageLocked(msg, &exchange, cancelled, acc)) |result_json| {
                    return result_json;
                }
                continue;
            }

            if (self.backend == .agy and self.worker == null and cancelled.load(.acquire)) {
                try self.handleForegroundCancelLocked(session_id, &exchange);
            }

            if (self.backend == .agy and !exchange.isCancelling() and !cancelled.load(.acquire)) {
                if (try self.pollSteerPromptLocked(session_id, cancelled, acc.observer)) |next_id| {
                    exchange.steerTo(next_id);
                    acc.permission_cancel_pending = false;
                    continue;
                }
            }

            try self.pollOnceLocked(25);
            if (!exchange.isCancelling() and !cancelled.load(.acquire) and !self.stdio.hasBufferedLine()) {
                self.bridges.drainNestedEvents(acc.observer);
            }
        }
    }

    fn checkWorkerPromptAbortLocked(
        self: *const AcpClient,
        worker: Worker,
        session_id: []const u8,
        cancelled: *const std.atomic.Value(bool),
    ) ClientError!void {
        if (worker.deadline_ms) |limit| {
            if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= limit) return error.Timeout;
        }
        if (cancelled.load(.acquire)) {
            if (protocol.buildSessionCancelNotification(self.allocator, session_id)) |msg| {
                defer self.allocator.free(msg);
                const cancel_deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + 25;
                const write_deadline = if (worker.deadline_ms) |limit| @min(limit, cancel_deadline) else cancel_deadline;
                self.stdio.writeBefore(self.io, msg, write_deadline, null) catch {};
            } else |_| {}
            return error.Cancelled;
        }
    }

    fn handlePromptMessageLocked(
        self: *AcpClient,
        msg: protocol.IncomingMessage,
        exchange: *PromptExchange,
        cancelled: *const std.atomic.Value(bool),
        acc: *PromptAccumulator,
    ) ClientError!?[]u8 {
        const active_id = exchange.activeId();
        const cancelling = exchange.isCancelling();
        switch (msg) {
            .response => |r| {
                if (r.id == active_id) {
                    if (cancelling) {
                        defer self.allocator.free(r.result_json);
                        if (protocol.parsePromptResult(self.allocator, r.result_json)) |parsed| {
                            defer parsed.deinit(self.allocator);
                            acc.session_survived_cancel = !parsed.session_closed;
                        } else |_| {}
                        return error.Cancelled;
                    }
                    self.bridges.drainNestedEvents(acc.observer);
                    return r.result_json;
                }
                if (exchange.priorId()) |prior_id| {
                    if (r.id == prior_id) exchange.settlePrior();
                }
                self.allocator.free(r.result_json);
            },
            .rpc_error => |e| {
                defer e.err.deinit(self.allocator);
                if (e.id) |err_id| {
                    if (err_id == active_id) {
                        self.setRpcErrorLocked(e.err);
                        return if (cancelling) error.Cancelled else error.RpcError;
                    }
                    if (exchange.priorId()) |prior_id| {
                        if (err_id == prior_id) exchange.settlePrior();
                    }
                } else if (!exchange.isSteered()) {
                    self.setRpcErrorLocked(e.err);
                    return if (cancelling) error.Cancelled else error.RpcError;
                }
            },
            .server_request => |sr| {
                defer {
                    self.allocator.free(sr.id_json);
                    self.allocator.free(sr.method);
                    self.allocator.free(sr.params_json);
                }
                const cancelled_permission = self.handleServerRequestLocked(sr.id_json, sr.method, sr.params_json, cancelling, cancelled);
                acc.permission_cancel_pending = cancelled_permission;
                if (!cancelling and self.backend != .agy and std.mem.eql(u8, sr.method, "session/request_permission")) {
                    if (acc.observer) |observer| if (observer.onToolUpdate) |cb| {
                        const denied = try protocol.parsePermissionDenied(self.allocator, sr.params_json, self.session_id orelse "");
                        if (denied) |event| {
                            defer event.deinit(self.allocator);
                            cb(observer.ctx, true, event);
                        }
                    };
                }
            },
            .session_update => |u| {
                defer u.deinit(self.allocator);
                if (cancelling) return null;
                if (self.worker != null and self.backend == .agy and u == .config_options_update) return null;
                switch (u) {
                    .agent_message_chunk, .agent_thought_chunk, .tool_call, .tool_call_update => acc.permission_cancel_pending = false,
                    else => {},
                }
                try acc.applyUpdate(self, u);
            },
            .other_notification => {},
        }
        return null;
    }

    fn handleForegroundCancelLocked(self: *AcpClient, session_id: []const u8, exchange: *PromptExchange) ClientError!void {
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        if (exchange.cancelSentMs()) |sent_ms| {
            if (now_ms - sent_ms >= cancel_grace_ms) {
                self.closeProcessLocked();
                return error.Cancelled;
            }
            return;
        }
        exchange.beginCancel(now_ms);
        if (protocol.buildSessionCancelNotification(self.allocator, session_id)) |cancel_msg| {
            defer self.allocator.free(cancel_msg);
            if (self.backend == .agy) self.stdio.writeAll(self.io, cancel_msg) catch {} else self.stdio.writeBefore(self.io, cancel_msg, now_ms + 50, null) catch {};
        } else |_| {}
    }

    fn pollSteerPromptLocked(
        self: *AcpClient,
        session_id: []const u8,
        cancelled: *const std.atomic.Value(bool),
        observer: ?PromptObserver,
    ) ClientError!?u64 {
        const obs = observer orelse return null;
        const poll_fn = obs.pollSteerMessage orelse return null;
        const steer_text = try poll_fn(obs.ctx, self.allocator) orelse return null;
        defer self.allocator.free(steer_text);

        const next_id = self.allocId();
        const steer_req = try protocol.buildSessionPromptRequest(self.allocator, next_id, session_id, steer_text);
        defer self.allocator.free(steer_req);
        try self.writeLocked(steer_req, cancelled);
        return next_id;
    }

    fn pollOnceLocked(self: *AcpClient, wait_ms: i32) ClientError!void {
        var wake_fds: [stdio_rpc.max_wake_fds]std.posix.pollfd = undefined;
        const wake_len = self.bridges.appendPollFds(&wake_fds, 0);
        try self.stdio.pollOnce(self.allocator, .{
            .timeout_ms = wait_ms,
            .wake_fds = wake_fds[0..wake_len],
            .stderr_at_eof = .poll_available,
        });
    }
};

const PromptAccumulator = struct {
    allocator: Allocator,
    started: std.Io.Timestamp,
    observer: ?PromptObserver,
    text: std.ArrayList(u8) = .empty,
    thought: std.ArrayList(u8) = .empty,
    ttft_ms: ?u64 = null,
    permission_cancel_pending: bool = false,
    session_survived_cancel: bool = false,

    fn deinit(self: *PromptAccumulator) void {
        self.text.deinit(self.allocator);
        self.thought.deinit(self.allocator);
    }

    fn applyUpdate(self: *PromptAccumulator, client: *AcpClient, update: protocol.SessionUpdate) ClientError!void {
        switch (update) {
            .agent_message_chunk => |chunk| {
                if (self.ttft_ms == null and chunk.len > 0) self.ttft_ms = elapsedSince(client.io, self.started);
                try self.text.appendSlice(self.allocator, chunk);
                if (self.observer) |obs| {
                    if (obs.onMessageDelta) |cb| cb(obs.ctx, chunk);
                }
            },
            .agent_thought_chunk => |chunk| {
                if (self.ttft_ms == null and chunk.len > 0) self.ttft_ms = elapsedSince(client.io, self.started);
                try self.thought.appendSlice(self.allocator, chunk);
                if (self.observer) |obs| {
                    if (obs.onReasoningDelta) |cb| cb(obs.ctx, chunk);
                }
            },
            .tool_call => |ev| {
                if (self.observer) |obs| {
                    if (obs.onToolUpdate) |cb| cb(obs.ctx, false, ev);
                }
            },
            .tool_call_update => |ev| {
                if (ev.status.isTerminal()) {
                    client.bridges.drainNestedEvents(self.observer);
                }
                if (self.observer) |obs| {
                    if (obs.onToolUpdate) |cb| cb(obs.ctx, true, ev);
                }
            },
            .config_options_update => |meta| {
                if (client.backend == .agy) try client.applyConfigMetaLocked(meta) else try client.checkModeLocked(meta, false);
            },
            .current_mode_update => |mode| {
                if (client.backend == .codex_acp and !std.mem.eql(u8, mode, "read-only")) return client.failCapabilities();
            },
            .other => {},
        }
    }

    fn toOutcome(self: *PromptAccumulator, io: Io, model: []const u8, stop_reason: []const u8, usage: ?provider_mod.Usage) error{OutOfMemory}!PromptOutcome {
        const elapsed_ms = elapsedSince(io, self.started);
        const model_copy = try self.allocator.dupe(u8, model);
        errdefer self.allocator.free(model_copy);
        const text_copy = try self.text.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(text_copy);
        const reason_copy: ?[]u8 = if (self.thought.items.len > 0) try self.thought.toOwnedSlice(self.allocator) else null;
        errdefer if (reason_copy) |r| self.allocator.free(r);
        const stop_copy = try self.allocator.dupe(u8, stop_reason);

        return .{
            .model = model_copy,
            .text = text_copy,
            .reasoning = reason_copy,
            .stop_reason = stop_copy,
            .usage = usage,
            .ttft_ms = self.ttft_ms,
            .elapsed_ms = elapsed_ms,
        };
    }
};

fn replaceStringList(allocator: Allocator, slot: *[][]u8, source: []const []const u8) error{OutOfMemory}!void {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |item| allocator.free(item);
        list.deinit(allocator);
    }
    try list.ensureUnusedCapacity(allocator, source.len);
    for (source) |item| {
        list.appendAssumeCapacity(try allocator.dupe(u8, item));
    }
    const owned = try list.toOwnedSlice(allocator);
    for (slot.*) |old| allocator.free(old);
    if (slot.*.len > 0) allocator.free(slot.*);
    slot.* = owned;
}

fn elapsedSince(io: Io, started: std.Io.Timestamp) u64 {
    const ms = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    return if (ms > 0) @intCast(ms) else 0;
}

const simplex_agent_description = "Minimal Simplex ACP executor routed entirely through Simplex MCP tools (codemode, park, recall, and proxied MCP servers) with no built-in agy execution tools.";
const worker_agent_description = "Simplex delegation worker with only the job-scoped Simplex MCP tools.";

const simplex_agent_body =
    \\You are Simplex running via ACP. All execution runs through the `simplex` MCP server via `call_mcp_tool` (`ServerName: "simplex"`), matching Simplex's native execution loop:
    \\- `codemode`: `{"code": "<JS function body>", "reasoning": "<concise imperative Markdown summary>"}` — executes an async JavaScript function body in a fresh QuickJS sandbox (supporting top-level `await`, `Promise.all`, and `Promise.allSettled`):
    \\  - `delegate.{start(optsOrGoal), list(), status(), open(id, opts?), steer(id, instruction), done(id), cancel(id), models({ provider? }?), wake(opts), wakeNow(id), snooze(id, inMs), handoff(opts)}` -> when Simplex Assistant is active, this is the primary API: delegate code edits, builds, tests, git writes, external fetches, and multi-step work immediately so the foreground chat stays unblocked.
    \\  - `await bash(command, opts?)` -> `{ exitCode, timedOut, timeoutReason, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob, stderrBlob }`. Large or binary outputs spill losslessly under `.simplex/blobs/`.
    \\  - Set `background: true` to start a turn-owned shell job, or set `waitMs` to yield a job ID only if the command is still running after waiting. Use `jobs.list()`, `jobs.status(jobId)`, `jobs.tail(jobId, bytes?)`, `jobs.send(jobId, text, close?)`, or `jobs.kill(jobId)`. Jobs persist across codemode calls in this turn, not after turn end or cancel.
    \\  - `readFile(path)` / `writeFile(path, content)` -> synchronous file helpers returning a string / `{ bytesWritten }`.
    \\  - `await recall(query, limit = 5)` -> searches earlier workspace session logs under `.simplex/sessions/*.jsonl`. It is fast and local—reach for it early and often (bundled with `Promise.all` alongside file/shell inspection) whenever prior decisions, preferences, bugs, commands, or unfinished work might exist, then verify against current files.
    \\  - `await mcp.{servers(), search(query, opts?), describe(server, tool), call(server, tool, args?)}` -> lazily discovers and invokes configured MCP servers.
    \\  Return a value from the JS body to send it back as the tool result. Always include concise, imperative Markdown `reasoning` on every `codemode` call.
    \\- `park`: `{"action": "add"|"clear"|"list", "message"?: string, "id"?: number, "reasoning"?: string}` — manages the turn's parking lot for mid-turn follow-up messages.
    \\- `recall_search`: `{"query"?: string, "limit"?: number, "kind"?: string, "git_branch"?: string, "session_id"?: string, "lineage_root_id"?: string}` — searches past Simplex session logs in this workspace.
    \\- `recall_read_event`: `{"session_id": string, "offset": number}` — reads a specific journal event.
    \\- `recall_read_turn`: `{"session_id": string, "turn_id": number}` — reads all events in a turn.
    \\
    \\Do not use Antigravity built-in shell, file, or task tools (such as `run_command` or `manage_task`). Route all tool execution through `simplex`'s `codemode` tool (and in Simplex Assistant mode, delegate edits, builds, tests, git ops, and multi-step work via `delegate.start(...)` rather than blocking the foreground turn).
    \\When a new user message arrives mid-turn while you are working on a task, decide whether to steer immediately or defer it with `simplex`'s `park` tool (`action="add"`, `message="..."`). Once you finish the current task, address every parked item and clear it with `park` (`action="clear"`, `id=...`) before ending your turn.
    \\
;

const worker_agent_body =
    \\All tools must go through the simplex MCP server. Use its codemode tool for the delegation workspace and approval workflow. Do not use agy built-in tools.
    \\
;

fn renderAgentProfile(
    allocator: Allocator,
    name: []const u8,
    description: []const u8,
    exe_path: []const u8,
    body: []const u8,
) error{OutOfMemory}![]u8 {
    const quoted_exe = try std.json.Stringify.valueAlloc(allocator, exe_path, .{});
    defer allocator.free(quoted_exe);

    return std.fmt.allocPrint(
        allocator,
        \\---
        \\name: {s}
        \\description: {s}
        \\tools: []
        \\mcpServers:
        \\  - name: simplex
        \\    command: {s}
        \\    args:
        \\      - mcp
        \\      - serve
        \\mainAgent: true
        \\subagent: false
        \\---
        \\{s}
    ,
        .{ name, description, quoted_exe, body },
    );
}

pub fn renderSimplexAgentProfile(allocator: Allocator, exe_path: []const u8) error{OutOfMemory}![]u8 {
    return renderAgentProfile(allocator, simplex_agent_name, simplex_agent_description, exe_path, simplex_agent_body);
}

fn renderWorkerAgentProfile(allocator: Allocator, exe_path: []const u8) Allocator.Error![]u8 {
    return renderAgentProfile(allocator, worker_agent_name, worker_agent_description, exe_path, worker_agent_body);
}

pub fn ensureSimplexAgentProfile(
    allocator: Allocator,
    io: Io,
    host_environ: ?*const std.process.Environ.Map,
    override_agents_dir: ?[]const u8,
    exe_path: []const u8,
) !void {
    return ensureAgentProfile(allocator, io, host_environ, override_agents_dir, simplex_agent_name, exe_path);
}

fn ensureAgentProfile(
    allocator: Allocator,
    io: Io,
    host_environ: ?*const std.process.Environ.Map,
    override_agents_dir: ?[]const u8,
    name: []const u8,
    exe_path: []const u8,
) !void {
    const owned_agents_dir: ?[]u8 = if (override_agents_dir == null) blk: {
        const home = if (host_environ) |env| env.get("HOME") else null;
        const h = home orelse return error.MissingHome;
        if (h.len == 0) return error.MissingHome;
        break :blk try std.fs.path.join(allocator, &.{ h, ".gemini", "config", "agents" });
    } else null;
    defer if (owned_agents_dir) |d| allocator.free(d);

    const agents_dir = override_agents_dir orelse owned_agents_dir.?;
    const agent_dir = try std.fs.path.join(allocator, &.{ agents_dir, name });
    defer allocator.free(agent_dir);
    const agent_file = try std.fs.path.join(allocator, &.{ agent_dir, "agent.md" });
    defer allocator.free(agent_file);

    try std.Io.Dir.cwd().createDirPath(io, agent_dir);

    const desired = if (std.mem.eql(u8, name, worker_agent_name))
        try renderWorkerAgentProfile(allocator, exe_path)
    else
        try renderSimplexAgentProfile(allocator, exe_path);
    defer allocator.free(desired);

    if (std.Io.Dir.cwd().readFileAlloc(io, agent_file, allocator, .limited(64 * 1024))) |existing| {
        defer allocator.free(existing);
        if (std.mem.eql(u8, existing, desired)) return;
    } else |_| {}

    var file = try Io.Dir.cwd().createFileAtomic(io, agent_file, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, desired);
    try file.replace(io);
}

pub const fake_acp_server_py =
    \\import json, sys, time
    \\sid = "fake-acp-session-1"
    \\model = "gemini-4-neon"
    \\effort = "high"
    \\for raw in sys.stdin:
    \\    raw = raw.strip()
    \\    if not raw:
    \\        continue
    \\    msg = json.loads(raw)
    \\    mid = msg.get("id")
    \\    method = msg.get("method")
    \\    if method == "initialize":
    \\        caps = {"loadSession": True}
    \\        if "--no-images" not in sys.argv:
    \\            caps["promptCapabilities"] = {"image": True}
    \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1,"agentCapabilities":caps}}), flush=True)
    \\    elif method == "session/new":
    \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{
    \\            "sessionId": sid,
    \\            "configOptions":[
    \\                {"id":"model","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon"},{"value":"claude-opus-5-5"}]},
    \\                {"id":"thought_level","currentValue":"high","options":[{"value":"low"},{"value":"high"}]}
    \\            ]
    \\        }}), flush=True)
    \\    elif method == "session/set_config_option":
    \\        params = msg["params"]
    \\        if params["configId"] == "model": model = params["value"]
    \\        if params["configId"] == "thought_level": effort = params["value"]
    \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"configOptions":[
    \\            {"id":"model","currentValue":model,"options":[{"value":"gemini-4-neon"},{"value":"claude-opus-5-5"}]},
    \\            {"id":"thought_level","currentValue":effort,"options":[{"value":"low"},{"value":"high"}]}
    \\        ]}}), flush=True)
    \\    elif method == "session/prompt":
    \\        parts = msg["params"]["prompt"]
    \\        if "--no-images" in sys.argv:
    \\            assert all(part["type"] == "text" for part in parts)
    \\        txt = parts[0].get("text", "")
    \\        if txt == "CHECK_IMAGE":
    \\            assert parts[1:] == [{"type":"image","mimeType":"image/png","data":"AP8="}]
    \\        if "SLOW_CANCEL" in txt:
    \\            time.sleep(30)
    \\        if "ASK_PERM" in txt:
    \\            print(json.dumps({"jsonrpc":"2.0","id":99,"method":"session/request_permission","params":{"options":[{"optionId":"opt_allow","kind":"allow_once"}]}}), flush=True)
    \\            reply = json.loads(sys.stdin.readline())
    \\            assert reply["result"]["outcome"]["optionId"] == "opt_allow"
    \\        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"thinking..."}}}}), flush=True)
    \\        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"tool_call","toolCallId":"tc1","name":"run_command","kind":"execute","status":"in_progress","title":"echo ok","rawInput":{"CommandLine":"echo ok"}}}}), flush=True)
    \\        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"tool_call_update","toolCallId":"tc1","name":"run_command","kind":"execute","status":"completed","title":"echo ok","rawOutput":{"stdout":"ok\n"}}}}), flush=True)
    \\        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Reply: " + txt}}}}), flush=True)
    \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn","usage":{"inputTokens":100,"outputTokens":20,"cachedReadTokens":50,"thoughtTokens":10}}}), flush=True)
;

test "AcpClient streams chunks, tool updates, permission responses, usage metrics, and cancels slow prompts cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_acp.py", .data = fake_acp_server_py });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_acp.py" });
    defer allocator.free(script_path);

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const args = [_][]const u8{script_path};
    var client = try AcpClient.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &args,
        .cwd = dir_path,
        .host_environ = &host_env,
    });
    defer client.deinit();

    const ObsState = struct {
        saw_thought: bool = false,
        saw_msg: bool = false,
        saw_tool_start: bool = false,
        saw_tool_done: bool = false,
        fn onReason(ctx: *anyopaque, chunk: []const u8) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (chunk.len > 0) s.saw_thought = true;
        }
        fn onMsg(ctx: *anyopaque, chunk: []const u8) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (chunk.len > 0) s.saw_msg = true;
        }
        fn onTool(ctx: *anyopaque, is_update: bool, ev: protocol.ToolEvent) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (!is_update and ev.status == .in_progress) s.saw_tool_start = true;
            if (is_update and ev.status == .completed) s.saw_tool_done = true;
        }
    };
    var obs = ObsState{};
    var cancelled = std.atomic.Value(bool).init(false);

    const out = try client.prompt(allocator, "ASK_PERM hello", &cancelled, .{
        .ctx = &obs,
        .onReasoningDelta = ObsState.onReason,
        .onMessageDelta = ObsState.onMsg,
        .onToolUpdate = ObsState.onTool,
    });
    defer out.deinit(allocator);

    try std.testing.expectEqualStrings("Reply: ASK_PERM hello", out.text);
    try std.testing.expectEqualStrings("thinking...", out.reasoning.?);
    try std.testing.expectEqualStrings("gemini-4-neon", out.model);
    try std.testing.expect(obs.saw_thought and obs.saw_msg and obs.saw_tool_start and obs.saw_tool_done);
    try std.testing.expectEqual(@as(u64, 100), out.usage.?.prompt_tokens.?);
    try std.testing.expectEqual(@as(u64, 50), out.usage.?.cached_tokens.?);

    const models = (try client.listModels(allocator)).?;
    defer {
        for (models) |m| allocator.free(m);
        allocator.free(models);
    }
    try std.testing.expectEqual(@as(usize, 2), models.len);

    const CancelCtx = struct {
        io: Io,
        flag: *std.atomic.Value(bool),
        fn run(ctx: *@This()) void {
            ctx.io.sleep(.fromMilliseconds(80), .awake) catch {};
            ctx.flag.store(true, .release);
        }
    };
    var cancel_ctx = CancelCtx{ .io = io, .flag = &cancelled };
    const cancel_thread = try std.Thread.spawn(.{}, CancelCtx.run, .{&cancel_ctx});
    defer cancel_thread.join();

    try std.testing.expectError(error.Cancelled, client.prompt(allocator, "SLOW_CANCEL please", &cancelled, null));
}

test "AcpClient.connect resolves the active model before any prompt and is idempotent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_acp.py", .data = fake_acp_server_py });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_acp.py" });
    defer allocator.free(script_path);

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const args = [_][]const u8{script_path};
    var client = try AcpClient.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &args,
        .cwd = dir_path,
        .host_environ = &host_env,
    });
    defer client.deinit();

    try client.connect();
    try std.testing.expectEqualStrings("gemini-4-neon", client.modelName());
    const sid = try allocator.dupe(u8, client.sessionId().?);
    defer allocator.free(sid);

    try client.connect();
    try std.testing.expectEqualStrings(sid, client.sessionId().?);
    try std.testing.expectEqualStrings("gemini-4-neon", client.modelName());
}

test "AcpClient.connect fails fast on missing binary or early server exit with stderr detail" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "failing_acp.py",
        .data = "import sys\nsys.stderr.write('auth token expired\\n')\nsys.stderr.flush()\nsys.exit(1)\n",
    });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "failing_acp.py" });
    defer allocator.free(script_path);

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    var missing_client = try AcpClient.init(allocator, io, .{
        .binary = "/nonexistent/simplex-missing-agy",
        .extra_args = &.{},
        .cwd = dir_path,
        .host_environ = &host_env,
    });
    defer missing_client.deinit();

    try std.testing.expectError(error.SpawnFailed, missing_client.connect());
    try std.testing.expect(missing_client.sessionId() == null);
    try std.testing.expect(missing_client.lastErrorMessage() != null);

    const args = [_][]const u8{script_path};
    var exiting_client = try AcpClient.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &args,
        .cwd = dir_path,
        .host_environ = &host_env,
    });
    defer exiting_client.deinit();

    try std.testing.expectError(error.ServerExited, exiting_client.connect());
    try std.testing.expect(exiting_client.sessionId() == null);
    try std.testing.expect(std.mem.indexOf(u8, exiting_client.lastErrorMessage().?, "auth token expired") != null);
}

test "AcpClient writes restricted Simplex agent profile before spawning and fails fast without HOME" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(@as(usize, 5), default_agy_args.len);
    try std.testing.expectEqualStrings("--agent", default_agy_args[1]);
    try std.testing.expectEqualStrings("simplex", default_agy_args[2]);
    try std.testing.expectEqualStrings("--include-default-customizations=false", default_agy_args[3]);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_acp.py", .data = fake_acp_server_py });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_acp.py" });
    defer allocator.free(script_path);
    const agents_dir = try std.fs.path.join(allocator, &.{ dir_path, "agents" });
    defer allocator.free(agents_dir);

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const args = [_][]const u8{script_path};
    var client = try AcpClient.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &args,
        .cwd = dir_path,
        .host_environ = &host_env,
        .mcp_recall_exe = "/opt/my path/simplex-agent",
        .ensure_agent_profile = true,
        .agent_profile_dir = agents_dir,
    });
    defer client.deinit();

    try client.connect();

    const profile_path = try std.fs.path.join(allocator, &.{ agents_dir, "simplex", "agent.md" });
    defer allocator.free(profile_path);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, profile_path, allocator, .limited(64 * 1024));
    defer allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "name: simplex\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "tools: []\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "  - run_command") == null);
    try std.testing.expect(std.mem.indexOf(u8, content, "mcpServers:\n  - name: simplex\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "command: \"/opt/my path/simplex-agent\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "mainAgent: true\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "subagent: false\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "  - read_file") == null);
    try std.testing.expect(std.mem.indexOf(u8, content, "  - edit_file") == null);
    try std.testing.expect(std.mem.indexOf(u8, content, "  - write_file") == null);
    try std.testing.expect(std.mem.indexOf(u8, content, "reach for it early and often") != null);

    var no_home_env = std.process.Environ.Map.init(allocator);
    defer no_home_env.deinit();
    var no_home_client = try AcpClient.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &args,
        .cwd = dir_path,
        .host_environ = &no_home_env,
        .ensure_agent_profile = true,
    });
    defer no_home_client.deinit();

    try std.testing.expectError(error.SpawnFailed, no_home_client.connect());
    try std.testing.expect(std.mem.indexOf(u8, no_home_client.lastErrorMessage().?, "agent profile") != null);
}

test "AcpClient syncs real effort, forwards systemPrompt append, and fails fast on unadvertised models" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const inspecting_acp_py =
        \\import json, sys
        \\sid = "fake-acp-session-2"
        \\seen_append = ""
        \\model = "gemini-4-neon"
        \\effort = "high"
        \\for raw in sys.stdin:
        \\    raw = raw.strip()
        \\    if not raw:
        \\        continue
        \\    msg = json.loads(raw)
        \\    mid = msg.get("id")
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1}}), flush=True)
        \\    elif method == "session/new":
        \\        seen_append = msg.get("params", {}).get("_meta", {}).get("antigravity", {}).get("systemPrompt", {}).get("append", "")
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{
        \\            "sessionId": sid,
        \\            "configOptions":[
        \\                {"id":"model","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon"},{"value":"claude-opus-5-5"}]},
        \\                {"id":"thought_level","currentValue":"high","options":[{"value":"low"},{"value":"high"}]}
        \\            ]
        \\        }}), flush=True)
        \\    elif method == "session/set_config_option":
        \\        params = msg["params"]
        \\        if params["configId"] == "model":
        \\            model = params["value"]
        \\            effort = "high"
        \\        else:
        \\            effort = params["value"]
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"configOptions":[
        \\            {"id":"model","currentValue":model,"options":[{"value":"gemini-4-neon"},{"value":"claude-opus-5-5"}]},
        \\            {"id":"thought_level","currentValue":effort,"options":[{"value":"low"},{"value":"high"}]}
        \\        ]}}), flush=True)
        \\    elif method == "session/prompt":
        \\        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","currentValue":"gemini-4-neon"},{"id":"thought_level","currentValue":"low"}]}}}), flush=True)
        \\        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"APPEND=" + seen_append}}}}), flush=True)
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}), flush=True)
    ;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "inspect_acp.py", .data = inspecting_acp_py });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "inspect_acp.py" });
    defer allocator.free(script_path);

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const Applied = struct {
        model: [64]u8 = undefined,
        effort: [16]u8 = undefined,
        model_len: usize = 0,
        effort_len: usize = 0,
        fn onApplied(ctx: *anyopaque, model: []const u8, effort: ?[]const u8) Allocator.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const effort_name = effort orelse "";
            self.model_len = model.len;
            self.effort_len = effort_name.len;
            @memcpy(self.model[0..model.len], model);
            @memcpy(self.effort[0..effort_name.len], effort_name);
        }
    };
    var applied: Applied = .{};
    const args = [_][]const u8{script_path};
    var client = try AcpClient.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &args,
        .cwd = dir_path,
        .host_environ = &host_env,
        .system_prompt_append = "Configured MCP servers: demo_srv",
        .config_observer = .{ .ctx = &applied, .onApplied = Applied.onApplied },
    });
    defer client.deinit();

    try client.setEffort("none");
    try client.connect();
    try std.testing.expectEqualStrings("high", client.effortName().?);

    try client.setEffort("low");
    try std.testing.expectEqualStrings("low", client.effortName().?);
    try client.setEffort("minimal");
    try std.testing.expectEqualStrings("low", client.effortName().?);

    try std.testing.expectError(error.InvalidModel, client.setModel("bogus-model"));
    try std.testing.expectEqualStrings("gemini-4-neon", client.modelName());
    try std.testing.expect(client.lastErrorMessage() != null);

    try client.setModel("claude-opus-5-5");
    try std.testing.expectEqualStrings("claude-opus-5-5", client.modelName());
    try std.testing.expectEqualStrings("claude-opus-5-5", applied.model[0..applied.model_len]);
    try std.testing.expectEqualStrings("high", applied.effort[0..applied.effort_len]);

    var cancelled = std.atomic.Value(bool).init(false);
    const out = try client.prompt(allocator, "ping", &cancelled, null);
    defer out.deinit(allocator);
    try std.testing.expectEqualStrings("APPEND=Configured MCP servers: demo_srv", out.text);
    try std.testing.expectEqualStrings("gemini-4-neon", applied.model[0..applied.model_len]);
    try std.testing.expectEqualStrings("low", applied.effort[0..applied.effort_len]);
}

test "AcpClient sends images only to agents that advertise image prompts and preserves text prompts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_acp.py", .data = fake_acp_server_py });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "fake_acp.py" });
    defer allocator.free(script_path);

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");
    const cancelled = std.atomic.Value(bool).init(false);
    const images = [_]image.Attachment{.{ .format = .png, .bytes = "\x00\xff" }};

    for ([_]bool{ true, false }) |supports_images| {
        const args: []const []const u8 = if (supports_images) &.{script_path} else &.{ script_path, "--no-images" };
        var client = try AcpClient.init(allocator, io, .{
            .binary = "python3",
            .extra_args = args,
            .cwd = dir_path,
            .host_environ = &host_env,
        });
        defer client.deinit();

        if (supports_images) {
            const out = try client.promptWithImages(allocator, "CHECK_IMAGE", &images, &cancelled, null);
            defer out.deinit(allocator);
            try std.testing.expectEqualStrings("Reply: CHECK_IMAGE", out.text);
        } else {
            try std.testing.expectError(error.RpcError, client.promptWithImages(allocator, "CHECK_IMAGE", &images, &cancelled, null));
            try std.testing.expectEqualStrings("the ACP agent does not advertise support for image prompts", client.lastErrorMessage().?);
        }

        const out = try client.prompt(allocator, "plain text", &cancelled, null);
        defer out.deinit(allocator);
        try std.testing.expectEqualStrings("Reply: plain text", out.text);
    }
}

const worker_test_server_py =
    \\import json, os, sys, time
    \\mode = sys.argv[1]
    \\sid = str(os.getpid())
    \\model = 'model-a'
    \\effort = 'high'
    \\def send(**fields):
    \\    print(json.dumps(dict(jsonrpc='2.0', **fields)), flush=True)
    \\def options():
    \\    return [dict(id='model', currentValue=model, options=[dict(value='model-a'), dict(value='model-b')]),
    \\            dict(id='thought_level', currentValue=effort, options=[dict(value='low'), dict(value='high')])]
    \\for line in sys.stdin:
    \\    msg = json.loads(line)
    \\    mid = msg.get('id')
    \\    method = msg.get('method')
    \\    params = msg.get('params', {})
    \\    if method == 'initialize':
    \\        caps = dict(_meta=dict(antigravity=dict(systemPrompt=dict(append=mode != 'no-capability'))))
    \\        send(id=mid, result=dict(protocolVersion=1, agentCapabilities=caps))
    \\    elif method == 'session/new':
    \\        if mode != 'foreground':
    \\            assert params['cwd'] == os.getcwd()
    \\            assert params['_meta']['antigravity']['systemPrompt']['append'] == 'durable context'
    \\            bridges = params['mcpServers']
    \\            assert len(bridges) == 1 and bridges[0]['name'] == 'simplex'
    \\            key = 'SIMPLEX_ACP_WORKER_SOCKET'
    \\            assert bridges[0]['env'] == [dict(name=key, value=os.environ[key])]
    \\            assert os.path.exists(os.environ[key])
    \\        send(id=mid, result=dict(sessionId=sid, configOptions=options()))
    \\    elif method == 'session/set_config_option':
    \\        assert params['sessionId'] == sid
    \\        if params['configId'] == 'model' and mode != 'wrong-model':
    \\            model = params['value']
    \\        if params['configId'] == 'thought_level' and mode != 'wrong-effort':
    \\            effort = params['value']
    \\        reported = options()
    \\        if mode == 'missing-effort' and params['configId'] == 'thought_level':
    \\            reported.pop()
    \\        send(id=mid, result=dict(configOptions=reported))
    \\    elif method == 'session/prompt':
    \\        assert params['sessionId'] == sid
    \\        text = params['prompt'][0]['text']
    \\        if text == 'hold':
    \\            send(method='session/update', params=dict(sessionId=sid, update=dict(
    \\                sessionUpdate='agent_message_chunk', content=dict(type='text', text='started'))))
    \\            time.sleep(30)
    \\        send(method='session/update', params=dict(sessionId=sid, update=dict(
    \\            sessionUpdate='agent_message_chunk', content=dict(type='text', text=model + '/' + effort))))
    \\        send(id=mid, result=dict(stopReason='end_turn'))
;

const WorkerTest = struct {
    const Flag = std.atomic.Value(bool);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var unused_bridge_ctx: u8 = 0;

    fn unexpectedBridgeCall(_: *anyopaque, _: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode_mod.DelegationCallResult {
        unreachable;
    }

    const LiveBridge = struct {
        entered: Flag = .init(false),
        release: Flag = .init(true),

        fn call(raw: *anyopaque, alloc: Allocator, method: []const u8, args: []const std.json.Value) Allocator.Error!codemode_mod.DelegationCallResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!std.mem.eql(u8, method, "codemode") or args.len != 2 or args[0] != .string) {
                return .{ .err = .{ .message = try alloc.dupe(u8, "Expected worker codemode") } };
            }
            self.entered.store(true, .release);
            awaitReady(&self.release, 90_000) catch {
                return .{ .err = .{ .message = try alloc.dupe(u8, "Timed out waiting for the live test") } };
            };
            return .{ .json = try alloc.dupe(u8, "BRIDGE_7D2B") };
        }
    };

    fn initWorker(binary: []const u8, args: []const []const u8, cwd: []const u8, env: *const std.process.Environ.Map, timeout_ms: ?i64, live_exe: ?[]const u8, live_bridge: ?*LiveBridge) !AcpClient {
        return AcpClient.init(allocator, io, .{
            .binary = binary,
            .extra_args = args,
            .cwd = cwd,
            .host_environ = env,
            .mcp_recall_exe = live_exe orelse "/simplex-test",
            .system_prompt_append = "durable context",
            .ensure_agent_profile = live_exe != null,
            .worker = .{
                .bridge = if (live_bridge) |bridge|
                    .{ .ctx = bridge, .onCall = LiveBridge.call }
                else
                    .{ .ctx = &unused_bridge_ctx, .onCall = unexpectedBridgeCall },
                .deadline_ms = if (timeout_ms) |ms| Io.Clock.awake.now(io).toMilliseconds() + ms else null,
            },
        });
    }

    fn awaitReady(flag: *const Flag, timeout_ms: i64) !void {
        const deadline = Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
        while (!flag.load(.acquire)) {
            if (Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.TestPromptNotStarted;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }

    const PendingPrompt = struct {
        client: *AcpClient,
        text: []const u8,
        cancel: Flag = .init(false),
        sent: Flag = .init(false),
        release: Flag = .init(false),
        result: ClientError!PromptOutcome = error.Cancelled,

        fn run(self: *@This()) void {
            self.result = self.client.prompt(allocator, self.text, &self.cancel, .{
                .ctx = self,
                .onPromptSent = onSent,
            });
        }

        fn onSent(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.sent.store(true, .release);
            awaitReady(&self.release, 90_000) catch self.cancel.store(true, .release);
        }

        fn deinit(self: *@This()) void {
            if (self.result) |result| result.deinit(allocator) else |_| {}
        }
    };
};

test "ACP worker never sends its prompt without capability and matching model and effort acknowledgments" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "worker.py", .data = worker_test_server_py });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var env = try std.testing.environ.createMap(allocator);
    defer env.deinit();

    const cases = .{
        .{ "no-capability", error.WorkerCapabilityUnavailable },
        .{ "wrong-model", error.InvalidModel },
        .{ "wrong-effort", error.InvalidEffort },
        .{ "missing-effort", error.InvalidEffort },
    };
    inline for (cases) |case| {
        var client = try WorkerTest.initWorker("python3", &.{ "worker.py", case[0] }, path, &env, 5_000, null, null);
        defer client.deinit();
        try client.pinWorkerSelection("model-b", "low");
        var pending = WorkerTest.PendingPrompt{ .client = &client, .text = "must not be sent", .release = .init(true) };
        defer pending.deinit();
        pending.run();
        try std.testing.expectError(case[1], pending.result);
        try std.testing.expect(!pending.sent.load(.acquire));
    }
}

test "concurrent ACP worker processes keep different pins and cancelling A leaves foreground usable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "worker.py", .data = worker_test_server_py });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const script = try std.fs.path.join(allocator, &.{ path, "worker.py" });
    defer allocator.free(script);
    var env = try std.testing.environ.createMap(allocator);
    defer env.deinit();

    var foreground = try AcpClient.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &.{ script, "foreground" },
        .cwd = path,
        .host_environ = &env,
    });
    defer foreground.deinit();
    var worker_a = try WorkerTest.initWorker("python3", &.{ "worker.py", "worker" }, path, &env, 10_000, null, null);
    defer worker_a.deinit();
    var worker_b = try WorkerTest.initWorker("python3", &.{ "worker.py", "worker" }, path, &env, 10_000, null, null);
    defer worker_b.deinit();
    try worker_a.pinWorkerSelection("model-a", "low");
    try worker_b.pinWorkerSelection("model-b", "high");
    try worker_a.connect();
    var foreground_prompt = WorkerTest.PendingPrompt{ .client = &foreground, .text = "foreground" };
    defer foreground_prompt.deinit();
    var cancelled = WorkerTest.Flag.init(false);
    {
        const foreground_thread = try std.Thread.spawn(.{}, WorkerTest.PendingPrompt.run, .{&foreground_prompt});
        defer {
            foreground_prompt.release.store(true, .release);
            foreground_thread.join();
        }
        try WorkerTest.awaitReady(&foreground_prompt.sent, 5_000);
        {
            var worker_prompt = WorkerTest.PendingPrompt{ .client = &worker_a, .text = "hold" };
            defer worker_prompt.deinit();
            const worker_thread = try std.Thread.spawn(.{}, WorkerTest.PendingPrompt.run, .{&worker_prompt});
            var joined = false;
            defer if (!joined) {
                worker_prompt.cancel.store(true, .release);
                worker_prompt.release.store(true, .release);
                worker_thread.join();
            };
            try WorkerTest.awaitReady(&worker_prompt.sent, 5_000);
            const reply = try worker_b.prompt(allocator, "worker B", &cancelled, null);
            defer reply.deinit(allocator);
            try std.testing.expectEqualStrings("model-b/high", reply.text);
            worker_prompt.cancel.store(true, .release);
            worker_prompt.release.store(true, .release);
            worker_thread.join();
            joined = true;
            try std.testing.expectError(error.Cancelled, worker_prompt.result);
        }
        try std.testing.expectEqualStrings("model-a", worker_a.modelName());
        try std.testing.expectEqualStrings("low", worker_a.effortName().?);
        try std.testing.expect(!std.mem.eql(u8, worker_a.sessionId().?, worker_b.sessionId().?));
        try std.testing.expect(!std.mem.eql(u8, worker_a.sessionId().?, foreground.sessionId().?));
        worker_a.closeProcessLocked();
    }
    try std.testing.expectEqualStrings("model-a/high", (try foreground_prompt.result).text);
    const again = try foreground.prompt(allocator, "same session", &cancelled, null);
    defer again.deinit(allocator);
    try std.testing.expectEqualStrings("model-a/high", again.text);
}

test "live agy keeps concurrent foreground and worker selections isolated across worker cancellation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(allocator);
    defer env.deinit();
    if (!std.mem.eql(u8, env.get("SIMPLEX_TEST_LIVE_AGY") orelse "", "1")) return error.SkipZigTest;
    const version = std.process.run(allocator, io, .{
        .argv = &.{ "agy", "--version" },
        .environ_map = &env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer allocator.free(version.stdout);
    defer allocator.free(version.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, version.term);

    var executable_buf: [std.fs.max_path_bytes]u8 = undefined;
    const length = try Io.Dir.cwd().realPathFile(io, "zig-out/bin/simplex-agent", &executable_buf);
    const executable = executable_buf[0..length];
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    var foreground = try AcpClient.init(allocator, io, .{
        .extra_args = &.{ "acp", "--include-default-customizations=false" },
        .cwd = cwd,
        .host_environ = &env,
    });
    defer foreground.deinit();
    try foreground.connect();
    const foreground_model = try allocator.dupe(u8, foreground.modelName());
    defer allocator.free(foreground_model);
    const foreground_session = try allocator.dupe(u8, foreground.sessionId().?);
    defer allocator.free(foreground_session);
    const models = (try foreground.listModels(allocator)) orelse return error.NoLiveModels;
    defer {
        for (models) |model| allocator.free(model);
        allocator.free(models);
    }
    try std.testing.expect(models.len >= 2);
    const model_a = models[0];
    const model_b = models[1];
    var bridge_a = WorkerTest.LiveBridge{ .release = .init(false) };
    var bridge_b = WorkerTest.LiveBridge{};
    var worker_a = try WorkerTest.initWorker("agy", &worker_agy_args, cwd, &env, 90_000, executable, &bridge_a);
    defer worker_a.deinit();
    defer bridge_a.release.store(true, .release);
    var worker_b = try WorkerTest.initWorker("agy", &worker_agy_args, cwd, &env, 90_000, executable, &bridge_b);
    defer worker_b.deinit();
    try worker_a.pinWorkerSelection(model_a, "low");
    try worker_b.pinWorkerSelection(model_b, "high");

    const prompt = "Reply with exactly ACP_OK. Do not use tools.";
    const bridge_prompt = "Call the simplex codemode tool with code `return 42;` and reply with exactly the token it returns. Do not guess the token.";
    var foreground_prompt = WorkerTest.PendingPrompt{ .client = &foreground, .text = prompt };
    defer foreground_prompt.deinit();
    var worker_prompt = WorkerTest.PendingPrompt{ .client = &worker_a, .text = bridge_prompt, .release = .init(true) };
    defer worker_prompt.deinit();
    var never_cancel = WorkerTest.Flag.init(false);
    {
        const foreground_thread = try std.Thread.spawn(.{}, WorkerTest.PendingPrompt.run, .{&foreground_prompt});
        defer {
            foreground_prompt.release.store(true, .release);
            foreground_thread.join();
        }
        try WorkerTest.awaitReady(&foreground_prompt.sent, 15_000);
        {
            const worker_thread = try std.Thread.spawn(.{}, WorkerTest.PendingPrompt.run, .{&worker_prompt});
            defer {
                worker_prompt.cancel.store(true, .release);
                worker_prompt.release.store(true, .release);
                worker_thread.join();
            }
            try WorkerTest.awaitReady(&bridge_a.entered, 45_000);
            const reply = try worker_b.prompt(allocator, bridge_prompt, &never_cancel, null);
            defer reply.deinit(allocator);
            try std.testing.expectEqualStrings("end_turn", reply.stop_reason);
            try std.testing.expectEqualStrings("BRIDGE_7D2B", std.mem.trim(u8, reply.text, " \t\r\n"));
            try std.testing.expectEqualStrings(model_b, reply.model);
            try std.testing.expectEqualStrings("high", worker_b.effortName().?);
        }
        try std.testing.expectError(error.Cancelled, worker_prompt.result);
        try std.testing.expectEqualStrings(model_a, worker_a.modelName());
        try std.testing.expectEqualStrings("low", worker_a.effortName().?);
        try std.testing.expect(!std.mem.eql(u8, worker_a.sessionId().?, worker_b.sessionId().?));
        try std.testing.expect(!std.mem.eql(u8, worker_a.sessionId().?, foreground_session));
        try std.testing.expect(!std.mem.eql(u8, worker_b.sessionId().?, foreground_session));
        bridge_a.release.store(true, .release);
        worker_a.closeProcessLocked();
    }
    const reply = try foreground_prompt.result;
    try std.testing.expectEqualStrings("end_turn", reply.stop_reason);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "ACP_OK") != null);
    try std.testing.expectEqualStrings(foreground_model, reply.model);
    try std.testing.expectEqualStrings(foreground_session, foreground.sessionId().?);
}

test "unbounded ACP worker runs without a wall-clock deadline while honoring cancellation and explicit deadlines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "worker.py", .data = worker_test_server_py });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var env = try std.testing.environ.createMap(allocator);
    defer env.deinit();

    var unbounded = try WorkerTest.initWorker("python3", &.{ "worker.py", "worker" }, path, &env, null, null, null);
    defer unbounded.deinit();
    try std.testing.expectEqual(@as(?i64, null), unbounded.worker.?.deadline_ms);
    try unbounded.pinWorkerSelection("model-a", "low");

    var never_cancel = WorkerTest.Flag.init(false);
    const ok = try unbounded.prompt(allocator, "hello", &never_cancel, null);
    defer ok.deinit(allocator);
    try std.testing.expectEqualStrings("model-a/low", ok.text);

    var held = WorkerTest.PendingPrompt{ .client = &unbounded, .text = "hold" };
    defer held.deinit();
    const hold_thread = try std.Thread.spawn(.{}, WorkerTest.PendingPrompt.run, .{&held});
    var joined = false;
    defer if (!joined) {
        held.cancel.store(true, .release);
        held.release.store(true, .release);
        hold_thread.join();
    };
    try WorkerTest.awaitReady(&held.sent, 5_000);
    io.sleep(.fromMilliseconds(60), .awake) catch {};
    held.cancel.store(true, .release);
    held.release.store(true, .release);
    hold_thread.join();
    joined = true;
    try std.testing.expectError(error.Cancelled, held.result);

    var bounded = try WorkerTest.initWorker("python3", &.{ "worker.py", "worker" }, path, &env, 10_000, null, null);
    defer bounded.deinit();
    try std.testing.expect(bounded.worker.?.deadline_ms != null);
    try bounded.pinWorkerSelection("model-a", "low");
    bounded.worker.?.deadline_ms = Io.Clock.awake.now(io).toMilliseconds() + 60;
    try std.testing.expectError(error.Timeout, bounded.prompt(allocator, "hold", &never_cancel, null));
}

test {
    std.testing.refAllDecls(bridges_mod);
}

pub const fake_optional_acp = @embedFile("fake_optional.py");
const fake_claude_sdk = @embedFile("fake_claude_sdk.mjs");

pub fn writeFakeOptional(dir: Io.Dir, io: Io) !void {
    try dir.writeFile(io, .{ .sub_path = "fixture.txt", .data = "fixture only" });
    try dir.writeFile(io, .{
        .sub_path = "adapter.py",
        .data = fake_optional_acp,
        .flags = .{ .permissions = .fromMode(0o700) },
    });
}

pub fn configureFakeOptional(env: *std.process.Environ.Map, backend: Backend, script: []const u8, key: []const u8) !void {
    const fixture_path = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin";
    try env.put("PATH", fixture_path);
    switch (backend) {
        .agy, .codex => unreachable,
        .claude_sdk => {
            var selected: ?[]const u8 = null;
            for ([_][]const u8{ "/usr/local/bin/python3", "/opt/homebrew/bin/python3", "/usr/bin/python3" }) |path| {
                Io.Dir.cwd().access(std.testing.io, path, .{}) catch continue;
                selected = path;
                break;
            }
            try env.put("SIMPLEX_CLAUDE_SDK_NODE", selected orelse return error.SkipZigTest);
            try env.put("SIMPLEX_CLAUDE_SDK_BRIDGE", script);
        },
        .codex_acp => try env.put("SIMPLEX_CODEX_ACP_BIN", script),
    }
    try env.put(if (backend == .codex_acp) "SIMPLEX_CODEX_ACP_API_KEY" else "ANTHROPIC_API_KEY", key);
}

const OptionalTestObserver = struct {
    flag: ?*std.atomic.Value(bool) = null,
    cancel_on_send: bool = false,
    chunks: usize = 0,
    tools: usize = 0,
    denied: usize = 0,

    fn onSent(raw: *anyopaque) void {
        const self: *OptionalTestObserver = @ptrCast(@alignCast(raw));
        if (self.cancel_on_send) if (self.flag) |flag| flag.store(true, .release);
    }

    fn onMessage(raw: *anyopaque, text: []const u8) void {
        const self: *OptionalTestObserver = @ptrCast(@alignCast(raw));
        self.chunks += 1;
        if (std.mem.eql(u8, text, "begun")) if (self.flag) |flag| flag.store(true, .release);
    }

    fn onTool(raw: *anyopaque, _: bool, event: protocol.ToolEvent) void {
        const self: *OptionalTestObserver = @ptrCast(@alignCast(raw));
        self.tools += 1;
        if (event.status == .failed and std.mem.startsWith(u8, event.title, "Permission denied")) self.denied += 1;
    }

    fn observer(self: *OptionalTestObserver) PromptObserver {
        return .{ .ctx = self, .onPromptSent = onSent, .onMessageDelta = onMessage, .onToolUpdate = onTool };
    }
};

test "optional adapters negotiate, stream, deny permissions, retain context and send slash-leading prompts as literal text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFakeOptional(tmp.dir, io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(io, &buf)];
    const script = try std.fs.path.join(allocator, &.{ cwd, "adapter.py" });
    defer allocator.free(script);
    for ([_]Backend{ .claude_sdk, .codex_acp }) |backend| {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try configureFakeOptional(&env, backend, script, "good");
        try env.put("OPENAI_API_KEY", "must-not-be-inherited");
        try env.put("NODE_OPTIONS", "must-not-be-inherited");
        try env.put("SIMPLEX_ACP_WORKER_SOCKET", "must-not-be-inherited");
        var client = try AcpClient.initOptional(allocator, io, backend, cwd, &env, null);
        defer client.deinit();
        try std.testing.expect(try client.listModels(allocator) == null);
        try std.testing.expect(!client.stdio.isOpen());
        try client.connect();
        try client.setModel("fixture-selected");
        if (backend == .codex_acp) {
            try client.setEffort("low");
            try std.testing.expectEqualStrings("low", client.effortName().?);
        }
        const home = try allocator.dupe(u8, client.private_home.?);
        defer allocator.free(home);
        var flag = std.atomic.Value(bool).init(false);
        var observer = OptionalTestObserver{ .flag = &flag };
        for ([_][]const u8{ "/logout", " \t/help" }, [_][]const u8{ "fixture turn 1", "fixture turn 2" }) |text, expected| {
            const reply = client.prompt(allocator, text, &flag, observer.observer()) catch |err| {
                std.debug.print("fixture {s}: {s}\n", .{ backend.name(), client.stderrTail() });
                return err;
            };
            defer reply.deinit(allocator);
            try std.testing.expectEqualStrings(expected, reply.text);
            try std.testing.expectEqualStrings("fixture-selected", reply.model);
        }
        try std.testing.expectEqual(@as(usize, 4), observer.chunks);
        try std.testing.expectEqual(@as(usize, if (backend == .codex_acp) 2 else 0), observer.denied);
        try std.testing.expectEqual(@as(usize, 2) + observer.denied, observer.tools);
        client.resetSession();
        try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, home, .{}));
        const reply = try client.prompt(allocator, "start fresh", &flag, null);
        defer reply.deinit(allocator);
        try std.testing.expectEqualStrings("fixture turn 1", reply.text);
        try std.testing.expectEqualStrings("fixture-selected", reply.model);
    }
}

test "a clean user cancel keeps the optional adapter process and its context, but a session the bridge closed restarts fresh" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFakeOptional(tmp.dir, io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(io, &buf)];
    const script = try std.fs.path.join(allocator, &.{ cwd, "adapter.py" });
    defer allocator.free(script);
    for ([_]Backend{ .claude_sdk, .codex_acp }) |backend| {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try configureFakeOptional(&env, backend, script, "good");
        var client = try AcpClient.initOptional(allocator, io, backend, cwd, &env, null);
        defer client.deinit();
        var flag = std.atomic.Value(bool).init(false);
        var observer = OptionalTestObserver{ .flag = &flag };

        const first = try client.prompt(allocator, "run fixture command", &flag, null);
        defer first.deinit(allocator);
        try std.testing.expectEqualStrings("fixture turn 1", first.text);
        const session = try allocator.dupe(u8, client.sessionId().?);
        defer allocator.free(session);

        try std.testing.expectError(error.Cancelled, client.prompt(allocator, "cancel me", &flag, observer.observer()));
        try std.testing.expectEqualStrings(session, client.sessionId() orelse "");
        flag.store(false, .release);
        const third = try client.prompt(allocator, "run fixture command", &flag, null);
        defer third.deinit(allocator);
        try std.testing.expectEqualStrings("fixture turn 2", third.text);
        try std.testing.expectEqualStrings(session, client.sessionId() orelse "");

        observer.cancel_on_send = true;
        try std.testing.expectError(error.Cancelled, client.prompt(allocator, "cancel early", &flag, observer.observer()));
        flag.store(false, .release);
        const after_early = try client.prompt(allocator, "run fixture command", &flag, null);
        defer after_early.deinit(allocator);
        switch (backend) {
            .claude_sdk => {
                try std.testing.expectEqualStrings("fixture turn 1", after_early.text);
                try std.testing.expect(!std.mem.eql(u8, session, client.sessionId() orelse session));
            },
            .codex_acp => {
                try std.testing.expectEqualStrings("fixture turn 3", after_early.text);
                try std.testing.expectEqualStrings(session, client.sessionId() orelse "");
            },
            .agy, .codex => unreachable,
        }
    }
}

test "the real Claude bridge receives slash-leading prompts as literal text, keeps one SDK query across turns, and forwards proxy settings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var host = try std.testing.environ.createMap(allocator);
    defer host.deinit();
    const node = node: {
        var dirs = std.mem.tokenizeScalar(u8, host.get("PATH") orelse "", ':');
        while (dirs.next()) |dir| {
            if (!std.fs.path.isAbsolute(dir)) continue;
            const candidate = try std.fs.path.join(allocator, &.{ dir, "node" });
            if (Io.Dir.cwd().access(io, candidate, .{})) |_| break :node candidate else |_| allocator.free(candidate);
        }
        return error.SkipZigTest;
    };
    defer allocator.free(node);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bridge_source = try Io.Dir.cwd().readFileAlloc(io, "tools/claude-agent-sdk/bridge.mjs", allocator, .limited(1 << 20));
    defer allocator.free(bridge_source);
    try tmp.dir.writeFile(io, .{ .sub_path = "bridge.mjs", .data = bridge_source });
    try tmp.dir.createDirPath(io, "node_modules/@anthropic-ai/claude-agent-sdk");
    try tmp.dir.writeFile(io, .{
        .sub_path = "node_modules/@anthropic-ai/claude-agent-sdk/package.json",
        .data = "{\"name\":\"@anthropic-ai/claude-agent-sdk\",\"version\":\"0.3.337\",\"main\":\"sdk.mjs\"}",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs", .data = fake_claude_sdk });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(io, &buf)];
    const bridge = try std.fs.path.join(allocator, &.{ cwd, "bridge.mjs" });
    defer allocator.free(bridge);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_CLAUDE_SDK_NODE", node);
    try env.put("SIMPLEX_CLAUDE_SDK_BRIDGE", bridge);
    try env.put("ANTHROPIC_API_KEY", "fixture-key");
    try env.put("HTTPS_PROXY", "http://proxy.invalid:3128");
    try env.put("NODE_EXTRA_CA_CERTS", bridge);
    var client = try AcpClient.initOptional(allocator, io, .claude_sdk, cwd, &env, null);
    defer client.deinit();
    var never_cancel = std.atomic.Value(bool).init(false);

    const cases = [_][2][]const u8{
        .{ "/tmp/report.md needs a summary", "claude turn 1: User message:\n/tmp/report.md needs a summary" },
        .{ " \t/help", "claude turn 2: User message:\n \t/help" },
        .{ "report proxy env", "HTTPS_PROXY,NODE_EXTRA_CA_CERTS" },
    };
    for (cases) |case| {
        const reply = client.prompt(allocator, case[0], &never_cancel, null) catch |err| {
            std.debug.print("bridge: {s}\n", .{client.lastErrorMessage() orelse client.stderrTail()});
            return err;
        };
        defer reply.deinit(allocator);
        try std.testing.expectEqualStrings("end_turn", reply.stop_reason);
        try std.testing.expectEqualStrings(case[1], reply.text);
    }
}

test "Codex permission requests are denied without ending the turn, and an abort-only request keeps the session" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFakeOptional(tmp.dir, io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(io, &buf)];
    const script = try std.fs.path.join(allocator, &.{ cwd, "adapter.py" });
    defer allocator.free(script);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try configureFakeOptional(&env, .codex_acp, script, "good");
    var client = try AcpClient.initOptional(allocator, io, .codex_acp, cwd, &env, null);
    defer client.deinit();
    var never_cancel = std.atomic.Value(bool).init(false);
    var observer = OptionalTestObserver{};

    const denied = try client.prompt(allocator, "run fixture command", &never_cancel, observer.observer());
    defer denied.deinit(allocator);
    try std.testing.expectEqualStrings("fixture turn 1", denied.text);
    const session = try allocator.dupe(u8, client.sessionId().?);
    defer allocator.free(session);

    const aborted = try client.prompt(allocator, "patch fixture", &never_cancel, observer.observer());
    defer aborted.deinit(allocator);
    try std.testing.expectEqualStrings("fixture ", aborted.text);
    try std.testing.expectEqualStrings("end_turn", aborted.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), observer.denied);
    try std.testing.expectEqualStrings(session, client.sessionId().?);

    const next = try client.prompt(allocator, "run fixture command", &never_cancel, null);
    defer next.deinit(allocator);
    try std.testing.expectEqualStrings("fixture turn 3", next.text);
    try std.testing.expectEqualStrings(session, client.sessionId().?);
}

test "optional adapters reject missing path, auth, protocol and unsafe Codex modes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFakeOptional(tmp.dir, io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(io, &buf)];
    const script = try std.fs.path.join(allocator, &.{ cwd, "adapter.py" });
    defer allocator.free(script);
    for ([_]Backend{ .claude_sdk, .codex_acp }) |backend| {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        var unconfigured = try AcpClient.initOptional(allocator, io, backend, cwd, &env, null);
        defer unconfigured.deinit();
        try std.testing.expectError(error.SpawnFailed, unconfigured.connect());
        try std.testing.expectEqualStrings(backend.setup(), unconfigured.lastErrorMessage().?);
        {
            var missing = std.process.Environ.Map.init(allocator);
            defer missing.deinit();
            try missing.put("PATH", "/usr/bin:/bin");
            switch (backend) {
                .agy, .codex => unreachable,
                .claude_sdk => {
                    try missing.put("SIMPLEX_CLAUDE_SDK_NODE", "/nonexistent/simplex-node");
                    try missing.put("SIMPLEX_CLAUDE_SDK_BRIDGE", "/nonexistent/simplex-bridge.mjs");
                    try missing.put("ANTHROPIC_API_KEY", "fixture-key");
                },
                .codex_acp => {
                    try missing.put("SIMPLEX_CODEX_ACP_BIN", "/nonexistent/simplex-codex-acp");
                    try missing.put("SIMPLEX_CODEX_ACP_API_KEY", "fixture-key");
                },
            }
            var absent = try AcpClient.initOptional(allocator, io, backend, cwd, &missing, null);
            defer absent.deinit();
            try std.testing.expectError(error.SpawnFailed, absent.connect());
            try std.testing.expectEqualStrings(backend.launchError(), absent.lastErrorMessage().?);
            try std.testing.expect(absent.private_home == null);

            switch (backend) {
                .agy, .codex => unreachable,
                .claude_sdk => try missing.put("SIMPLEX_CLAUDE_SDK_NODE", "/usr/bin/false"),
                .codex_acp => try missing.put("SIMPLEX_CODEX_ACP_BIN", "/usr/bin/false"),
            }
            var exited = try AcpClient.initOptional(allocator, io, backend, cwd, &missing, null);
            defer exited.deinit();
            var never_cancel = std.atomic.Value(bool).init(false);
            if (exited.prompt(allocator, "fixture prompt", &never_cancel, null)) |reply| {
                reply.deinit(allocator);
                return error.TestUnexpectedResult;
            } else |err| {
                try std.testing.expect(err == error.ServerExited or err == error.WriteFailed or err == error.SpawnFailed);
            }
            try std.testing.expectEqualStrings(backend.launchError(), exited.lastErrorMessage().?);
            try std.testing.expect(std.mem.indexOf(u8, exited.lastErrorMessage().?, "fixture-key") == null);
            try std.testing.expect(exited.private_home == null);
        }
        for ([_][]const u8{ "", "bad-version", "auth-failure", "echo-key", "bad-mode", "bad-lock", "mode-drift" }) |flavor| {
            const mode_case = std.mem.startsWith(u8, flavor, "bad-m") or std.mem.eql(u8, flavor, "bad-lock") or std.mem.eql(u8, flavor, "mode-drift");
            if (mode_case and backend != .codex_acp) continue;
            if (std.mem.eql(u8, flavor, "echo-key") and backend != .claude_sdk) continue;
            try configureFakeOptional(&env, backend, script, flavor);
            var client = try AcpClient.initOptional(allocator, io, backend, cwd, &env, null);
            defer client.deinit();
            var flag = std.atomic.Value(bool).init(false);
            const expected = if (flavor.len == 0 or std.mem.eql(u8, flavor, "auth-failure") or std.mem.eql(u8, flavor, "echo-key")) error.RpcError else error.WorkerCapabilityUnavailable;
            try std.testing.expectError(expected, client.prompt(allocator, "fixture prompt", &flag, null));
            const detail = client.lastErrorMessage().?;
            try std.testing.expect(std.mem.indexOf(u8, detail, "raw secret") == null);
            try std.testing.expect(std.mem.indexOf(u8, detail, "echo-key") == null);
            if (expected == error.RpcError) try std.testing.expect(std.mem.indexOf(u8, detail, if (backend == .codex_acp) "SIMPLEX_CODEX_ACP_API_KEY" else "ANTHROPIC_API_KEY") != null);
            try std.testing.expect(!client.stdio.isOpen() and client.sessionId() == null and client.private_home == null);
        }
    }
}

test "agy session/load resume reconciles queued model and effort overrides" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "fake_agy_resume.py",
        .data =
        \\#!/usr/bin/env python3
        \\import json, sys
        \\model = "model-a"
        \\effort = "medium"
        \\loaded = False
        \\def send(obj):
        \\    print(json.dumps(obj), flush=True)
        \\def cfg():
        \\    return [
        \\        {"id": "model", "currentValue": model, "options": [{"value": "model-a"}, {"value": "model-b"}]},
        \\        {"id": "thought_level", "currentValue": effort, "options": [{"value": "medium"}, {"value": "high"}]},
        \\    ]
        \\for line in sys.stdin:
        \\    msg = json.loads(line)
        \\    mid = msg.get("id")
        \\    method = msg.get("method")
        \\    p = msg.get("params") or {}
        \\    if method == "initialize":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
        \\    elif method == "session/new":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "sid-resume-1", "configOptions": cfg()}})
        \\    elif method == "session/load":
        \\        loaded = True
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": p["sessionId"]}})
        \\    elif method == "session/set_config_option":
        \\        if p["configId"] == "model":
        \\            model = p["value"]
        \\        elif p["configId"] == "thought_level":
        \\            effort = p["value"]
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"configOptions": cfg()}})
        \\    elif method == "session/prompt":
        \\        txt = f"loaded={loaded} model={model} effort={effort}"
        \\        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": p["sessionId"], "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": txt}}}})
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        \\
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const script = try std.fs.path.join(allocator, &.{ cwd, "fake_agy_resume.py" });
    defer allocator.free(script);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin");

    var client = try AcpClient.init(allocator, io, .{
        .backend = .agy,
        .binary = script,
        .extra_args = &.{},
        .cwd = cwd,
        .host_environ = &env,
    });
    defer client.deinit();

    try client.connect();
    try std.testing.expectEqualStrings("sid-resume-1", client.sessionId().?);
    try std.testing.expectEqualStrings("model-a", client.modelName());
    try std.testing.expectEqual(SessionState.ready, client.session_state);

    client.closeProcessLocked();
    try std.testing.expectEqual(SessionState.detached_resumable, client.session_state);

    try client.setModel("model-b");
    try client.setEffort("high");

    var never_cancel = std.atomic.Value(bool).init(false);
    const reply = try client.prompt(allocator, "hello", &never_cancel, null);
    defer reply.deinit(allocator);

    try std.testing.expectEqualStrings("loaded=True model=model-b effort=high", reply.text);
    try std.testing.expectEqualStrings("model-b", client.modelName());
    try std.testing.expectEqualStrings("high", client.effortName().?);
    try std.testing.expectEqual(SessionState.ready, client.session_state);
}

test "PromptExchange steered turn ignores untagged rpc errors and completes steered request" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "fake_agy_steer.py",
        .data =
        \\#!/usr/bin/env python3
        \\import json, sys
        \\first_id = None
        \\def send(obj):
        \\    print(json.dumps(obj), flush=True)
        \\for line in sys.stdin:
        \\    msg = json.loads(line)
        \\    mid = msg.get("id")
        \\    method = msg.get("method")
        \\    p = msg.get("params") or {}
        \\    if method == "initialize":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
        \\    elif method == "session/new":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "sid-steer-1", "configOptions": [{"id": "model", "currentValue": "m1", "options": [{"value": "m1"}]}]}})
        \\    elif method == "session/prompt":
        \\        if first_id is None:
        \\            first_id = mid
        \\            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": p["sessionId"], "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "part1-"}}}})
        \\        else:
        \\            send({"jsonrpc": "2.0", "id": None, "error": {"code": -32000, "message": "untagged stale error"}})
        \\            send({"jsonrpc": "2.0", "id": first_id, "result": {"stopReason": "cancelled"}})
        \\            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": p["sessionId"], "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "steered-ok"}}}})
        \\            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        \\
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const script = try std.fs.path.join(allocator, &.{ cwd, "fake_agy_steer.py" });
    defer allocator.free(script);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin");

    var client = try AcpClient.init(allocator, io, .{
        .backend = .agy,
        .binary = script,
        .extra_args = &.{},
        .cwd = cwd,
        .host_environ = &env,
    });
    defer client.deinit();

    const SteerObs = struct {
        saw_part1: bool = false,
        sent_steer: bool = false,

        fn onMsg(raw: *anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, chunk, "part1-")) self.saw_part1 = true;
        }

        fn pollSteer(raw: *anyopaque, alloc: Allocator) error{OutOfMemory}!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.saw_part1 and !self.sent_steer) {
                self.sent_steer = true;
                return try alloc.dupe(u8, "steer now");
            }
            return null;
        }
    };

    var obs = SteerObs{};
    var never_cancel = std.atomic.Value(bool).init(false);
    const reply = try client.prompt(allocator, "initial", &never_cancel, .{
        .ctx = &obs,
        .onMessageDelta = SteerObs.onMsg,
        .pollSteerMessage = SteerObs.pollSteer,
    });
    defer reply.deinit(allocator);

    try std.testing.expect(obs.sent_steer);
    try std.testing.expectEqualStrings("part1-steered-ok", reply.text);
    try std.testing.expectEqualStrings("end_turn", reply.stop_reason);
}

test "earlier permission_cancel_fallback cleared by subsequent progress does not mask real cancelled stop_reason" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "adapter_perm_cancel.py",
        .data =
        \\#!/usr/bin/env python3
        \\import json, sys
        \\sid = "sid-perm-1"
        \\def send(obj):
        \\    print(json.dumps(obj), flush=True)
        \\def opts():
        \\    return [
        \\        {"id": "model", "currentValue": "m1", "options": [{"value": "m1"}]},
        \\        {"id": "mode", "currentValue": "read-only", "options": [{"value": "read-only"}]},
        \\    ]
        \\for line in sys.stdin:
        \\    msg = json.loads(line)
        \\    mid = msg.get("id")
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentInfo": {"name": "codex-acp", "version": "0.16.0"}, "agentCapabilities": {"loadSession": True}}})
        \\    elif method == "session/new":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": sid, "configOptions": opts()}})
        \\    elif method == "session/set_config_option":
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"configOptions": opts()}})
        \\    elif method == "session/prompt":
        \\        send({"jsonrpc": "2.0", "id": "perm-1", "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "t1", "title": "Write", "kind": "edit"}, "options": [{"optionId": "abort", "kind": "reject_once"}]}})
        \\        _ = next(sys.stdin)
        \\        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "continued after denial"}}}})
        \\        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})
        \\
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const script = try std.fs.path.join(allocator, &.{ cwd, "adapter_perm_cancel.py" });
    defer allocator.free(script);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try configureFakeOptional(&env, .codex_acp, script, "good");

    var client = try AcpClient.initOptional(allocator, io, .codex_acp, cwd, &env, null);
    defer client.deinit();

    var never_cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.Cancelled, client.prompt(allocator, "test", &never_cancel, null));
}
