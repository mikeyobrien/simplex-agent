const bash_mod = @import("../agent/bash.zig");
const std = @import("std");
const codemode_mod = @import("../agent/codemode.zig");
const event_bus = @import("event_bus.zig");
const image = @import("../image.zig");
const protocol = @import("protocol.zig");
const provider_mod = @import("../providers/provider.zig");
const stdio_rpc = @import("../stdio_rpc.zig");
const tool_card_mod = @import("../tui/tool_card.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const handshake_timeout_ms: i64 = 20_000;
const config_timeout_ms: i64 = 15_000;
const cancel_grace_ms: i64 = 2_500;

const bridge_env_var_names = [_][]const u8{
    event_bus.worker_env_var_name,
    event_bus.worker_disable_recall_env_var_name,
    event_bus.env_var_name,
    event_bus.delegate_env_var_name,
    event_bus.shell_job_env_var_name,
};

pub const ClientError = stdio_rpc.Error || error{
    Timeout,
    Cancelled,
    InvalidModel,
    InvalidEffort,
    WorkerCapabilityUnavailable,
    RpcError,
};

pub const PromptObserver = struct {
    ctx: *anyopaque,
    onPromptSent: ?*const fn (ctx: *anyopaque) void = null,
    onReasoningDelta: ?*const fn (ctx: *anyopaque, chunk: []const u8) void = null,
    onMessageDelta: ?*const fn (ctx: *anyopaque, chunk: []const u8) void = null,
    onToolUpdate: ?*const fn (ctx: *anyopaque, is_update: bool, ev: protocol.ToolEvent) void = null,
    onNestedToolStarted: ?*const fn (ctx: *anyopaque, card: tool_card_mod.ToolCard) void = null,
    onNestedToolFinished: ?*const fn (ctx: *anyopaque, card: tool_card_mod.ToolCard) void = null,
    onDelegationQueued: ?*const fn (ctx: *anyopaque, queued: codemode_mod.DelegationQueued) void = null,
    pollSteerMessage: ?*const fn (ctx: *anyopaque, allocator: Allocator) error{OutOfMemory}!?[]u8 = null,
};

pub const PromptOutcome = struct {
    model: []u8,
    text: []u8,
    reasoning: ?[]u8 = null,
    stop_reason: []u8,
    usage: ?provider_mod.Usage = null,
    ttft_ms: ?u64 = null,
    elapsed_ms: u64 = 0,

    pub fn deinit(self: PromptOutcome, allocator: Allocator) void {
        allocator.free(self.model);
        allocator.free(self.text);
        if (self.reasoning) |r| allocator.free(r);
        allocator.free(self.stop_reason);
    }
};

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

pub const ConfigObserver = struct {
    ctx: *anyopaque,
    onApplied: *const fn (*anyopaque, []const u8, ?[]const u8) Allocator.Error!void,
};

pub const Worker = struct {
    bridge: codemode_mod.DelegationBridge,
    deadline_ms: ?i64 = null,
    advisory_only: bool = false,
    allow_default_model: bool = false,
    disable_recall: bool = false,
};

pub const Config = struct {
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

pub const AcpClient = struct {
    allocator: Allocator,
    io: Io,
    binary: []u8,
    extra_args: [][]u8,
    cwd: []u8,
    host_environ: ?*const std.process.Environ.Map,
    mcp_recall_exe: ?[]u8,
    system_prompt_append: ?[]u8 = null,
    ensure_agent_profile: bool = false,
    agent_profile_dir: ?[]u8 = null,
    stdio: stdio_rpc.Transport = .{},
    event_server: ?event_bus.EventServer = null,
    delegation_bridge: ?codemode_mod.DelegationBridge = null,
    config_observer: ?ConfigObserver = null,
    worker: ?Worker = null,
    delegation_server: ?*event_bus.DelegationServer = null,
    worker_server: ?*event_bus.DelegationServer = null,
    shell_job_server: ?*event_bus.DelegationServer = null,
    shell_turn_mutex: Io.Mutex = .init,
    shell_scope_mutex: Io.Mutex = .init,
    shell_scope: ?*bash_mod.JobScope = null,
    next_id: u64 = 1,
    session_id: ?[]u8 = null,
    prompt_images_supported: bool = false,
    current_model: []u8,
    desired_model: ?[]u8 = null,
    available_models: [][]u8 = &.{},
    current_effort: ?[]u8 = null,
    desired_effort: ?[]u8 = null,
    available_efforts: [][]u8 = &.{},
    last_error_msg: ?[]u8 = null,
    last_synced_history_len: usize = 0,
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: Allocator, io: Io, cfg: Config) error{OutOfMemory}!AcpClient {
        const bin = try allocator.dupe(u8, cfg.binary);
        errdefer allocator.free(bin);
        const cwd_copy = try allocator.dupe(u8, cfg.cwd);
        errdefer allocator.free(cwd_copy);
        const recall_exe = if (cfg.mcp_recall_exe) |p| try allocator.dupe(u8, p) else null;
        errdefer if (recall_exe) |p| allocator.free(p);
        const prompt_append = if (cfg.system_prompt_append) |p| try allocator.dupe(u8, p) else null;
        errdefer if (prompt_append) |p| allocator.free(p);
        const profile_dir = if (cfg.agent_profile_dir) |p| try allocator.dupe(u8, p) else null;
        errdefer if (profile_dir) |p| allocator.free(p);
        const default_model = try allocator.dupe(u8, "agy");
        errdefer allocator.free(default_model);

        var args: std.ArrayList([]u8) = .empty;
        errdefer {
            for (args.items) |a| allocator.free(a);
            args.deinit(allocator);
        }
        for (cfg.extra_args) |a| try args.append(allocator, try allocator.dupe(u8, a));

        return .{
            .allocator = allocator,
            .io = io,
            .binary = bin,
            .extra_args = try args.toOwnedSlice(allocator),
            .cwd = cwd_copy,
            .host_environ = cfg.host_environ,
            .mcp_recall_exe = recall_exe,
            .system_prompt_append = prompt_append,
            .ensure_agent_profile = cfg.ensure_agent_profile,
            .agent_profile_dir = profile_dir,
            .delegation_bridge = cfg.delegation_bridge,
            .config_observer = cfg.config_observer,
            .worker = cfg.worker,
            .current_model = default_model,
        };
    }

    pub fn deinit(self: *AcpClient) void {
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
        if (self.session_id != null) return self.current_model;
        if (self.desired_model) |m| return m;
        return self.current_model;
    }

    pub fn effortName(self: *const AcpClient) ?[]const u8 {
        if (self.session_id != null) return self.current_effort;
        return self.desired_effort;
    }

    pub fn sessionId(self: *const AcpClient) ?[]const u8 {
        return self.session_id;
    }

    pub fn stderrTail(self: *const AcpClient) []const u8 {
        return self.stdio.stderrTail();
    }

    pub fn lastErrorMessage(self: *const AcpClient) ?[]const u8 {
        if (self.last_error_msg) |m| return m;
        const tail = self.stderrTail();
        if (tail.len > 0) return tail;
        return null;
    }

    pub fn connect(self: *AcpClient) ClientError!void {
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
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.clearLastErrorLocked();

        const desired = try self.allocator.dupe(u8, new_model);
        errdefer self.allocator.free(desired);
        if (self.stdio.isOpen() and self.session_id != null) {
            if (!self.isAdvertisedModelLocked(new_model)) {
                self.setLastErrorLocked("model is not advertised by agy ACP (run /models agy to list options)");
                return error.InvalidModel;
            }
            var never_cancel = std.atomic.Value(bool).init(false);
            try self.applyConfigOptionLocked("model", new_model, &never_cancel);
            if (!std.mem.eql(u8, new_model, self.current_model)) {
                self.setLastErrorLocked("agy ACP did not apply the requested model (run /models agy to list options)");
                return error.InvalidModel;
            }
        }
        if (self.desired_model) |old| self.allocator.free(old);
        self.desired_model = desired;
    }

    pub fn setEffort(self: *AcpClient, effort_name: []const u8) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const desired = try self.allocator.dupe(u8, effort_name);
        if (self.stdio.isOpen() and self.session_id != null) {
            const wire_effort = self.resolveAdvertisedEffortLocked(effort_name) orelse {
                self.allocator.free(desired);
                return;
            };
            var never_cancel = std.atomic.Value(bool).init(false);
            self.applyConfigOptionLocked("thought_level", wire_effort, &never_cancel) catch |err| {
                self.allocator.free(desired);
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return;
            };
        }
        if (self.desired_effort) |old| self.allocator.free(old);
        self.desired_effort = desired;
    }

    pub fn listModels(self: *AcpClient, allocator: Allocator) error{OutOfMemory}!?[][]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.available_models.len == 0) {
            var never_cancel = std.atomic.Value(bool).init(false);
            self.ensureSessionLocked(&never_cancel) catch return null;
        }
        if (self.available_models.len == 0) return null;

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |m| allocator.free(m);
            out.deinit(allocator);
        }
        for (self.available_models) |m| {
            try out.append(allocator, try allocator.dupe(u8, m));
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn initAdvisoryClient(self: *AcpClient) !AcpClient {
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
                .bridge = .{ .ctx = self, .onCall = rejectAdvisoryTool },
                .advisory_only = true,
            },
        });
        errdefer client.deinit();
        try client.pinWorkerSelection(self.modelName(), self.effortName());
        return client;
    }

    pub fn initDeepenClient(self: *AcpClient, bridge: codemode_mod.DelegationBridge, timeout_ms: ?i64) !AcpClient {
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

    fn rejectAdvisoryTool(_: *anyopaque, allocator: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode_mod.DelegationCallResult {
        return .{ .err = .{ .message = try allocator.dupe(u8, "Scheduled wakes cannot use tools; ask for direct user approval.") } };
    }

    pub fn setSystemPromptAppend(self: *AcpClient, append_prompt: ?[]const u8) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const next = if (append_prompt) |p| try self.allocator.dupe(u8, p) else null;
        if (self.system_prompt_append) |old| self.allocator.free(old);
        self.system_prompt_append = next;
    }

    pub fn resetSession(self: *AcpClient) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.clearSessionIdLocked();
        self.last_synced_history_len = 0;
        self.closeProcessLocked();
    }

    pub fn ensureShellJobEndpoint(self: *AcpClient) ![]const u8 {
        if (self.shell_job_server == null) {
            self.shell_job_server = try event_bus.DelegationServer.init(self.allocator, self.io, .{ .ctx = self, .onCall = onShellJobCall });
        }
        return self.shell_job_server.?.socketPath();
    }

    pub fn beginShellTurn(self: *AcpClient, scope: *bash_mod.JobScope) void {
        self.shell_turn_mutex.lockUncancelable(self.io);
        self.shell_scope_mutex.lockUncancelable(self.io);
        defer self.shell_scope_mutex.unlock(self.io);
        self.shell_scope = scope;
    }

    pub fn endShellTurn(self: *AcpClient, scope: *bash_mod.JobScope) void {
        self.shell_scope_mutex.lockUncancelable(self.io);
        self.shell_scope = null;
        self.shell_scope_mutex.unlock(self.io);
        scope.deinit();
        self.shell_turn_mutex.unlock(self.io);
    }

    fn onShellJobCall(ctx: *anyopaque, allocator: Allocator, method: []const u8, args: []const std.json.Value) error{OutOfMemory}!codemode_mod.DelegationCallResult {
        const self: *AcpClient = @ptrCast(@alignCast(ctx));
        self.shell_scope_mutex.lockUncancelable(self.io);
        defer self.shell_scope_mutex.unlock(self.io);
        const scope = self.shell_scope orelse return .{ .err = .{ .message = try allocator.dupe(u8, "No active shell job turn") } };
        const response = if (std.mem.eql(u8, method, "start"))
            codemode_mod.startJobRpc(allocator, scope, .{ .workspace_path = self.cwd, .environ_map = self.host_environ }, args)
        else
            codemode_mod.jobOperation(allocator, scope, method, args);
        return if (response) |json| .{ .json = json } else |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .{ .err = .{ .message = try allocator.dupe(u8, @errorName(err)) } },
        };
    }

    pub fn pinWorkerSelection(self: *AcpClient, model: []const u8, effort: ?[]const u8) Allocator.Error!void {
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
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.clearLastErrorLocked();

        const started = std.Io.Clock.awake.now(self.io);
        try self.ensureSessionLocked(cancelled);
        const sid = self.session_id orelse return error.InvalidResponse;
        if (self.worker != null) try self.verifyWorkerSelectionLocked();
        if (images.len != 0 and !self.prompt_images_supported) {
            self.setLastErrorLocked("the ACP agent does not advertise support for image prompts");
            return error.RpcError;
        }

        const req_id = self.allocId();
        const req = try protocol.buildSessionPromptRequestWithImages(self.allocator, req_id, sid, prompt_text, images);
        defer self.allocator.free(req);

        var acc: PromptAccumulator = .{
            .allocator = allocator,
            .started = started,
            .observer = observer,
        };
        defer acc.deinit();

        const result_json = self.exchangePromptLocked(req, req_id, sid, cancelled, &acc) catch |err| {
            if (self.worker == null and (err == error.ServerExited or err == error.WriteFailed)) self.closeProcessLocked();
            return err;
        };
        defer self.allocator.free(result_json);

        const parsed = protocol.parsePromptResult(allocator, result_json) catch return error.InvalidResponse;
        defer parsed.deinit(allocator);

        return acc.toOutcome(self.io, self.modelName(), parsed);
    }

    fn ensureSessionLocked(self: *AcpClient, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        if (self.stdio.isOpen() and self.session_id != null) return;
        if (self.worker != null and self.session_id != null) return error.ServerExited;

        if (!self.stdio.isOpen()) {
            try self.spawnAndInitializeLocked(cancelled);
        }

        var mcp_specs: [1]protocol.McpServerSpec = undefined;
        var mcp_env: [3]protocol.McpEnvVar = undefined;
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
                self.allocator.free(res_json);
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
            self.system_prompt_append,
        );
        defer self.allocator.free(new_req);

        const res_json = try self.exchangeSimpleLocked(new_req, new_id, handshake_timeout_ms, cancelled);
        defer self.allocator.free(res_json);

        const meta = protocol.parseSessionNewResultWithDefault(self.allocator, res_json, if (self.worker == null) "agy" else "") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        defer meta.deinit(self.allocator);

        try self.applySessionMetaLocked(meta);
        try self.applyDesiredOptionsLocked(cancelled);
        try self.publishAppliedConfigLocked();
    }

    fn collectBridgeEnvVarsLocked(self: *const AcpClient, env_buf: *[3]protocol.McpEnvVar) []const protocol.McpEnvVar {
        if (self.worker_server) |server| {
            var env_len: usize = 0;
            env_buf[env_len] = .{ .name = event_bus.worker_env_var_name, .value = server.socketPath() };
            env_len += 1;
            if (self.worker) |worker| {
                if (worker.disable_recall) {
                    env_buf[env_len] = .{ .name = event_bus.worker_disable_recall_env_var_name, .value = "1" };
                    env_len += 1;
                }
            }
            return env_buf[0..env_len];
        }
        var env_len: usize = 0;
        if (self.event_server) |*ev_srv| {
            env_buf[env_len] = .{ .name = event_bus.env_var_name, .value = ev_srv.socketPath() };
            env_len += 1;
        }
        if (self.delegation_server) |dlg_srv| {
            env_buf[env_len] = .{ .name = event_bus.delegate_env_var_name, .value = dlg_srv.socketPath() };
            env_len += 1;
        }
        if (self.shell_job_server) |job_server| {
            env_buf[env_len] = .{ .name = event_bus.shell_job_env_var_name, .value = job_server.socketPath() };
            env_len += 1;
        }
        return env_buf[0..env_len];
    }

    fn buildMcpServerSpecsLocked(
        self: *const AcpClient,
        specs_buf: *[1]protocol.McpServerSpec,
        env_buf: *[3]protocol.McpEnvVar,
        recall_args: []const []const u8,
    ) []const protocol.McpServerSpec {
        const exe_path = self.mcp_recall_exe orelse return &.{};
        if (exe_path.len == 0) return &.{};
        specs_buf[0] = .{
            .name = "simplex",
            .command = exe_path,
            .args = recall_args,
            .env = self.collectBridgeEnvVarsLocked(env_buf),
        };
        return specs_buf[0..1];
    }

    fn buildSpawnEnvironLocked(self: *const AcpClient) Allocator.Error!?std.process.Environ.Map {
        var env_buf: [3]protocol.McpEnvVar = undefined;
        const bridge_vars = self.collectBridgeEnvVarsLocked(&env_buf);
        if (bridge_vars.len == 0) return null;

        var cloned = if (self.host_environ) |host|
            try host.clone(self.allocator)
        else
            std.process.Environ.Map.init(self.allocator);
        errdefer cloned.deinit();
        for (bridge_env_var_names) |name| _ = cloned.swapRemove(name);
        for (bridge_vars) |entry| try cloned.put(entry.name, entry.value);
        return cloned;
    }

    fn applySessionMetaLocked(self: *AcpClient, meta: protocol.SessionMeta) error{OutOfMemory}!void {
        const new_sid = try self.allocator.dupe(u8, meta.session_id);
        if (self.session_id) |old| self.allocator.free(old);
        self.session_id = new_sid;

        const new_model = try self.allocator.dupe(u8, meta.current_model);
        self.allocator.free(self.current_model);
        self.current_model = new_model;

        try replaceStringList(self.allocator, &self.available_models, meta.available_models);

        const new_effort = if (meta.current_effort) |e| try self.allocator.dupe(u8, e) else null;
        if (self.current_effort) |old| self.allocator.free(old);
        self.current_effort = new_effort;

        try replaceStringList(self.allocator, &self.available_efforts, meta.available_efforts);
    }

    fn applyDesiredOptionsLocked(self: *AcpClient, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        if (self.desired_model) |dm| {
            if (!std.mem.eql(u8, dm, self.current_model)) {
                if (!self.isAdvertisedModelLocked(dm)) {
                    self.setLastErrorLocked("requested model is not advertised by agy ACP");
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
                    try self.applyConfigOptionLocked("thought_level", wire_effort, cancelled);
                }
                return self.verifyWorkerSelectionLocked();
            }
            if (self.resolveAdvertisedEffortLocked(de)) |wire_effort| {
                self.applyConfigOptionLocked("thought_level", wire_effort, cancelled) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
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

    fn spawnAndInitializeLocked(self: *AcpClient, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        if (cancelled.load(.acquire)) return error.Cancelled;

        if (self.ensure_agent_profile) {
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

        if (self.worker) |worker| {
            if (self.mcp_recall_exe == null or self.mcp_recall_exe.?.len == 0) return error.WorkerCapabilityUnavailable;
            self.worker_server = event_bus.DelegationServer.initBounded(self.allocator, self.io, worker.bridge, worker.deadline_ms) catch return error.SpawnFailed;
        } else if (self.event_server == null) {
            self.event_server = event_bus.EventServer.init(self.allocator, self.io) catch null;
        }
        if (self.worker == null and self.delegation_server == null) {
            if (self.delegation_bridge) |dlg_bridge| {
                self.delegation_server = event_bus.DelegationServer.init(self.allocator, self.io, dlg_bridge) catch null;
            }
        }

        if (self.worker == null and self.mcp_recall_exe != null) _ = self.ensureShellJobEndpoint() catch return error.SpawnFailed;

        var spawn_env_opt = try self.buildSpawnEnvironLocked();
        defer if (spawn_env_opt) |*env| env.deinit();
        const effective_env: ?*const std.process.Environ.Map = if (spawn_env_opt) |*env| env else self.host_environ;

        self.stdio.spawn(self.io, .{
            .argv = argv.items,
            .cwd = if (self.worker != null) .{ .path = self.cwd } else .inherit,
            .bounded_writes = self.worker != null,
            .environ_map = effective_env,
        }) catch {
            self.setLastErrorLocked("failed to spawn agy acp (check PATH or run 'agy --version')");
            return error.SpawnFailed;
        };

        errdefer self.closeProcessLocked();

        const init_id = self.allocId();
        const init_req = try protocol.buildInitializeRequest(self.allocator, init_id);
        defer self.allocator.free(init_req);
        const init_res = try self.exchangeSimpleLocked(init_req, init_id, handshake_timeout_ms, cancelled);
        defer self.allocator.free(init_res);
        if (self.worker != null) {
            const capable = protocol.parseWorkerCapability(self.allocator, init_res) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidResponse,
            };
            if (!capable) return error.WorkerCapabilityUnavailable;
        }
        self.prompt_images_supported = protocol.parsePromptImageCapability(self.allocator, init_res) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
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
        if (self.worker) |worker| {
            if (self.desired_model) |dm| {
                if (!std.mem.eql(u8, meta.current_model, dm)) return error.InvalidModel;
            } else if (!worker.allow_default_model) {
                return error.InvalidModel;
            }
            if (std.mem.eql(u8, config_id, "thought_level") and meta.current_effort == null) return error.InvalidEffort;
        }
        try self.applyConfigMetaLocked(meta);
    }

    fn applyConfigMetaLocked(self: *AcpClient, meta: protocol.SessionMeta) Allocator.Error!void {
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
        if (self.available_efforts.len == 0) return effort;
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
        if (self.shell_job_server) |server| {
            server.deinit();
            self.shell_job_server = null;
        }
        self.stdio.close(self.io);
        if (self.worker_server) |server| {
            server.deinit();
            self.worker_server = null;
        }
        self.prompt_images_supported = false;
        if (self.event_server) |*ev_srv| {
            ev_srv.deinit();
            self.event_server = null;
        }
        if (self.delegation_server) |dlg_srv| {
            dlg_srv.deinit();
            self.delegation_server = null;
        }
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
    }

    fn setLastErrorLocked(self: *AcpClient, msg: []const u8) void {
        if (self.last_error_msg) |old| self.allocator.free(old);
        self.last_error_msg = self.allocator.dupe(u8, msg) catch null;
    }

    fn sendBestEffortReplyLocked(self: *const AcpClient, reply_res: Allocator.Error![]u8, cancelled: *const std.atomic.Value(bool)) void {
        const reply = reply_res catch return;
        defer self.allocator.free(reply);
        self.writeLocked(reply, cancelled) catch {};
    }

    fn handleServerRequestLocked(
        self: *AcpClient,
        id_json: []const u8,
        method: []const u8,
        params_json: []const u8,
        cancelling: bool,
        cancelled: *const std.atomic.Value(bool),
    ) void {
        if (cancelling) {
            self.sendBestEffortReplyLocked(protocol.buildPermissionSelectedResponse(self.allocator, id_json, null), cancelled);
            return;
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
    }

    fn writeLocked(self: *const AcpClient, bytes: []const u8, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        if (self.worker) |worker| {
            return self.stdio.writeBefore(self.io, bytes, worker.deadline_ms, cancelled);
        }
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
                            self.setLastErrorLocked(e.err.message);
                            return error.RpcError;
                        }
                    },
                    .server_request => |sr| {
                        defer {
                            self.allocator.free(sr.id_json);
                            self.allocator.free(sr.method);
                            self.allocator.free(sr.params_json);
                        }
                        self.handleServerRequestLocked(sr.id_json, sr.method, sr.params_json, false, cancelled);
                    },
                    .session_update => |u| {
                        defer u.deinit(self.allocator);
                        if (self.worker == null and u == .config_options_update) try self.applyConfigMetaLocked(u.config_options_update);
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
        if (cancelled.load(.acquire)) return error.Cancelled;
        try self.writeLocked(payload, cancelled);
        if (acc.observer) |obs| {
            if (obs.onPromptSent) |on_sent| on_sent(obs.ctx);
        }

        var cancel_sent_ms: ?i64 = null;
        var active_id: u64 = expected_id;

        while (true) {
            if (self.worker) |worker| try self.checkWorkerPromptAbortLocked(worker, session_id, cancelled);
            if (try self.popIncomingMessageLocked()) |msg| {
                if (try self.handlePromptMessageLocked(msg, active_id, cancel_sent_ms != null, cancelled, acc)) |result_json| {
                    return result_json;
                }
                continue;
            }

            if (self.worker == null and cancelled.load(.acquire)) {
                try self.handleForegroundCancelLocked(session_id, &cancel_sent_ms);
            }

            if (cancel_sent_ms == null and !cancelled.load(.acquire)) {
                if (try self.pollSteerPromptLocked(session_id, cancelled, acc.observer)) |next_id| {
                    active_id = next_id;
                    continue;
                }
            }

            try self.pollOnceLocked(25);
            if (cancel_sent_ms == null and !cancelled.load(.acquire) and !self.stdio.hasBufferedLine()) {
                self.drainNestedEventsLocked(acc.observer);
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
        active_id: u64,
        cancelling: bool,
        cancelled: *const std.atomic.Value(bool),
        acc: *PromptAccumulator,
    ) ClientError!?[]u8 {
        switch (msg) {
            .response => |r| {
                if (r.id == active_id) {
                    if (cancelling) {
                        self.allocator.free(r.result_json);
                        return error.Cancelled;
                    }
                    self.drainNestedEventsLocked(acc.observer);
                    return r.result_json;
                }
                self.allocator.free(r.result_json);
            },
            .rpc_error => |e| {
                defer e.err.deinit(self.allocator);
                if (e.id == null or e.id.? == active_id) {
                    self.setLastErrorLocked(e.err.message);
                    return if (cancelling) error.Cancelled else error.RpcError;
                }
            },
            .server_request => |sr| {
                defer {
                    self.allocator.free(sr.id_json);
                    self.allocator.free(sr.method);
                    self.allocator.free(sr.params_json);
                }
                self.handleServerRequestLocked(sr.id_json, sr.method, sr.params_json, cancelling, cancelled);
            },
            .session_update => |u| {
                defer u.deinit(self.allocator);
                if (cancelling) return null;
                if (self.worker != null and u == .config_options_update) return null;
                try acc.applyUpdate(self, u);
            },
            .other_notification => {},
        }
        return null;
    }

    fn handleForegroundCancelLocked(self: *AcpClient, session_id: []const u8, cancel_sent_ms: *?i64) ClientError!void {
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        if (cancel_sent_ms.* == null) {
            cancel_sent_ms.* = now_ms;
            if (protocol.buildSessionCancelNotification(self.allocator, session_id)) |cancel_msg| {
                defer self.allocator.free(cancel_msg);
                self.stdio.writeAll(self.io, cancel_msg) catch {};
            } else |_| {}
        } else if (now_ms - cancel_sent_ms.*.? >= cancel_grace_ms) {
            self.closeProcessLocked();
            return error.Cancelled;
        }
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

    fn drainNestedEventsLocked(self: *AcpClient, observer: ?PromptObserver) void {
        const ev_srv = &(self.event_server orelse return);
        var events: std.ArrayList(event_bus.NestedToolEvent) = .empty;
        defer events.deinit(self.allocator);
        ev_srv.drainEvents(&events) catch return;

        for (events.items) |ev| {
            var delivered = false;
            if (observer) |obs| {
                switch (ev.kind) {
                    .started => if (obs.onNestedToolStarted) |cb| {
                        cb(obs.ctx, ev.card);
                        delivered = true;
                    },
                    .finished => if (obs.onNestedToolFinished) |cb| {
                        cb(obs.ctx, ev.card);
                        delivered = true;
                    },
                    .delegation_queued => if (obs.onDelegationQueued) |cb| {
                        if (ev.queued) |q| cb(obs.ctx, q);
                    },
                }
            }
            if (!delivered) ev.deinit(self.allocator);
        }
    }

    fn pollOnceLocked(self: *AcpClient, wait_ms: i32) ClientError!void {
        var wake_fds: [stdio_rpc.max_wake_fds]std.posix.pollfd = undefined;
        const wake_len = if (self.event_server) |*ev_srv| ev_srv.appendPollFds(&wake_fds, 0) else 0;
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

    fn deinit(self: *PromptAccumulator) void {
        self.text.deinit(self.allocator);
        self.thought.deinit(self.allocator);
    }

    fn applyUpdate(self: *PromptAccumulator, client: *AcpClient, update: protocol.SessionUpdate) error{OutOfMemory}!void {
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
                    client.drainNestedEventsLocked(self.observer);
                }
                if (self.observer) |obs| {
                    if (obs.onToolUpdate) |cb| cb(obs.ctx, true, ev);
                }
            },
            .config_options_update => |meta| try client.applyConfigMetaLocked(meta),
            .other => {},
        }
    }

    fn toOutcome(self: *PromptAccumulator, io: Io, model: []const u8, parsed: protocol.PromptResponse) error{OutOfMemory}!PromptOutcome {
        const elapsed_ms = elapsedSince(io, self.started);
        const model_copy = try self.allocator.dupe(u8, model);
        errdefer self.allocator.free(model_copy);
        const text_copy = try self.text.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(text_copy);
        const reason_copy: ?[]u8 = if (self.thought.items.len > 0) try self.thought.toOwnedSlice(self.allocator) else null;
        errdefer if (reason_copy) |r| self.allocator.free(r);
        const stop_copy = try self.allocator.dupe(u8, parsed.stop_reason);

        return .{
            .model = model_copy,
            .text = text_copy,
            .reasoning = reason_copy,
            .stop_reason = stop_copy,
            .usage = parsed.usage,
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
    for (source) |item| {
        try list.append(allocator, try allocator.dupe(u8, item));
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
