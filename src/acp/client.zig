const std = @import("std");
const codemode_mod = @import("../agent/codemode.zig");
const event_bus = @import("event_bus.zig");
const protocol = @import("protocol.zig");
const provider_mod = @import("../providers/provider.zig");
const tool_card_mod = @import("../tui/tool_card.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const handshake_timeout_ms: i64 = 20_000;
const config_timeout_ms: i64 = 15_000;
const cancel_grace_ms: i64 = 2_500;
const max_rpc_line_bytes: usize = 16 * 1024 * 1024;
const stderr_ring_capacity: usize = 4096;

pub const ClientError = error{
    SpawnFailed,
    WriteFailed,
    ServerExited,
    Timeout,
    Cancelled,
    InvalidResponse,
    InvalidModel,
    RpcError,
    OutOfMemory,
};

pub const PromptObserver = struct {
    ctx: *anyopaque,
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
    child: ?std.process.Child = null,
    event_server: ?event_bus.EventServer = null,
    delegation_bridge: ?codemode_mod.DelegationBridge = null,
    delegation_server: ?*event_bus.DelegationServer = null,
    next_id: u64 = 1,
    stdout_buf: std.ArrayList(u8) = .empty,
    stderr_ring: [stderr_ring_capacity]u8 = undefined,
    stderr_len: usize = 0,
    session_id: ?[]u8 = null,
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
        self.stdout_buf.deinit(self.allocator);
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
        if (self.current_effort) |e| return e;
        return self.desired_effort;
    }

    pub fn sessionId(self: *const AcpClient) ?[]const u8 {
        return self.session_id;
    }

    pub fn stderrTail(self: *const AcpClient) []const u8 {
        return std.mem.trim(u8, self.stderr_ring[0..self.stderr_len], " \t\r\n");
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

        if (self.last_error_msg) |old| {
            self.allocator.free(old);
            self.last_error_msg = null;
        }

        var never_cancel = std.atomic.Value(bool).init(false);
        self.ensureSessionLocked(&never_cancel) catch |err| {
            if (self.session_id) |old| {
                self.allocator.free(old);
                self.session_id = null;
            }
            self.closeProcessLocked();
            return err;
        };
    }

    pub fn setModel(self: *AcpClient, new_model: []const u8) ClientError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.last_error_msg) |old| {
            self.allocator.free(old);
            self.last_error_msg = null;
        }

        if (self.child != null and self.session_id != null) {
            if (!self.isAdvertisedModelLocked(new_model)) {
                self.setLastErrorLocked("model is not advertised by agy ACP (run /model to list options)");
                return error.InvalidModel;
            }
            var never_cancel = std.atomic.Value(bool).init(false);
            try self.applyConfigOptionLocked("model", new_model, &never_cancel);
        }

        const copy = try self.allocator.dupe(u8, new_model);
        errdefer self.allocator.free(copy);
        const cur_copy = try self.allocator.dupe(u8, new_model);
        if (self.desired_model) |old| self.allocator.free(old);
        self.desired_model = copy;
        self.allocator.free(self.current_model);
        self.current_model = cur_copy;
    }

    pub fn setEffort(self: *AcpClient, effort_name: []const u8) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.child != null and self.session_id != null) {
            const wire_effort = self.resolveAdvertisedEffortLocked(effort_name) orelse return;
            var never_cancel = std.atomic.Value(bool).init(false);
            self.applyConfigOptionLocked("thought_level", wire_effort, &never_cancel) catch return;

            const cur_copy = try self.allocator.dupe(u8, wire_effort);
            errdefer self.allocator.free(cur_copy);
            const des_copy = try self.allocator.dupe(u8, effort_name);
            if (self.current_effort) |old| self.allocator.free(old);
            self.current_effort = cur_copy;
            if (self.desired_effort) |old| self.allocator.free(old);
            self.desired_effort = des_copy;
            return;
        }

        const copy = try self.allocator.dupe(u8, effort_name);
        if (self.desired_effort) |old| self.allocator.free(old);
        self.desired_effort = copy;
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

    pub fn resetSession(self: *AcpClient) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.session_id) |s| {
            self.allocator.free(s);
            self.session_id = null;
        }
        self.last_synced_history_len = 0;
        self.closeProcessLocked();
    }

    pub fn prompt(
        self: *AcpClient,
        allocator: Allocator,
        prompt_text: []const u8,
        cancelled: *const std.atomic.Value(bool),
        observer: ?PromptObserver,
    ) ClientError!PromptOutcome {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.last_error_msg) |old| {
            self.allocator.free(old);
            self.last_error_msg = null;
        }

        const started = std.Io.Clock.awake.now(self.io);
        try self.ensureSessionLocked(cancelled);
        const sid = self.session_id orelse return error.InvalidResponse;

        const req_id = self.allocId();
        const req = try protocol.buildSessionPromptRequest(self.allocator, req_id, sid, prompt_text);
        defer self.allocator.free(req);

        var text_buf: std.ArrayList(u8) = .empty;
        defer text_buf.deinit(allocator);
        var thought_buf: std.ArrayList(u8) = .empty;
        defer thought_buf.deinit(allocator);

        var ttft_ms: ?u64 = null;
        const result_json = self.exchangePromptLocked(
            allocator,
            req,
            req_id,
            sid,
            started,
            cancelled,
            observer,
            &text_buf,
            &thought_buf,
            &ttft_ms,
        ) catch |err| {
            if (err == error.Cancelled or err == error.ServerExited or err == error.WriteFailed) {
                if (err != error.Cancelled) self.closeProcessLocked();
            }
            return err;
        };
        defer self.allocator.free(result_json);

        const parsed = protocol.parsePromptResult(allocator, result_json) catch return error.InvalidResponse;
        defer parsed.deinit(allocator);

        const elapsed_ms = elapsedSince(self.io, started);
        const model_copy = try allocator.dupe(u8, self.modelName());
        errdefer allocator.free(model_copy);
        const text_copy = try text_buf.toOwnedSlice(allocator);
        errdefer allocator.free(text_copy);
        const reason_copy: ?[]u8 = if (thought_buf.items.len > 0) try thought_buf.toOwnedSlice(allocator) else null;
        errdefer if (reason_copy) |r| allocator.free(r);
        const stop_copy = try allocator.dupe(u8, parsed.stop_reason);

        return .{
            .model = model_copy,
            .text = text_copy,
            .reasoning = reason_copy,
            .stop_reason = stop_copy,
            .usage = parsed.usage,
            .ttft_ms = ttft_ms,
            .elapsed_ms = elapsed_ms,
        };
    }

    fn ensureSessionLocked(self: *AcpClient, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        if (self.child != null and self.session_id != null) return;

        if (self.child == null) {
            try self.spawnAndInitializeLocked(cancelled);
        }

        var mcp_specs: [1]protocol.McpServerSpec = undefined;
        var mcp_env: [2]protocol.McpEnvVar = undefined;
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
                self.allocator.free(existing_sid);
                self.session_id = null;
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

        const meta = protocol.parseSessionNewResult(self.allocator, res_json) catch return error.InvalidResponse;
        defer meta.deinit(self.allocator);

        try self.applySessionMetaLocked(meta);
        try self.applyDesiredOptionsLocked(cancelled);
    }

    fn buildMcpServerSpecsLocked(
        self: *AcpClient,
        specs_buf: *[1]protocol.McpServerSpec,
        env_buf: *[2]protocol.McpEnvVar,
        recall_args: []const []const u8,
    ) []const protocol.McpServerSpec {
        const exe_path = self.mcp_recall_exe orelse return &.{};
        if (exe_path.len == 0) return &.{};
        var env_len: usize = 0;
        if (self.event_server) |*ev_srv| {
            env_buf[env_len] = .{
                .name = event_bus.env_var_name,
                .value = ev_srv.socketPath(),
            };
            env_len += 1;
        }
        if (self.delegation_server) |dlg_srv| {
            env_buf[env_len] = .{
                .name = event_bus.delegate_env_var_name,
                .value = dlg_srv.socketPath(),
            };
            env_len += 1;
        }
        specs_buf[0] = .{
            .name = "simplex",
            .command = exe_path,
            .args = recall_args,
            .env = env_buf[0..env_len],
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
                const applied = try self.allocator.dupe(u8, dm);
                self.allocator.free(self.current_model);
                self.current_model = applied;
            }
        }
        if (self.desired_effort) |de| {
            if (self.resolveAdvertisedEffortLocked(de)) |wire_effort| {
                if (self.applyConfigOptionLocked("thought_level", wire_effort, cancelled)) |_| {
                    const applied = try self.allocator.dupe(u8, wire_effort);
                    if (self.current_effort) |old| self.allocator.free(old);
                    self.current_effort = applied;
                } else |_| {}
            }
        }
    }

    fn spawnAndInitializeLocked(self: *AcpClient, cancelled: *const std.atomic.Value(bool)) ClientError!void {
        if (cancelled.load(.acquire)) return error.Cancelled;

        if (self.ensure_agent_profile) {
            const exe = if (self.mcp_recall_exe) |p|
                if (p.len > 0) p else "simplex-agent"
            else
                "simplex-agent";
            ensureSimplexAgentProfile(self.allocator, self.io, self.host_environ, self.agent_profile_dir, exe) catch {
                self.setLastErrorLocked("failed to write Simplex ACP agent profile (~/.gemini/config/agents/simplex/agent.md)");
                return error.SpawnFailed;
            };
        }

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.append(self.allocator, self.binary);
        for (self.extra_args) |a| try argv.append(self.allocator, a);

        self.stdout_buf.clearRetainingCapacity();
        self.stderr_len = 0;

        if (self.event_server == null) {
            self.event_server = event_bus.EventServer.init(self.allocator, self.io) catch null;
        }
        if (self.delegation_server == null) {
            if (self.delegation_bridge) |dlg_bridge| {
                self.delegation_server = event_bus.DelegationServer.init(self.allocator, self.io, dlg_bridge) catch null;
            }
        }

        var spawn_env_opt: ?std.process.Environ.Map = null;
        defer if (spawn_env_opt) |*env| env.deinit();
        var effective_env = self.host_environ;
        if (self.event_server != null or self.delegation_server != null) {
            var cloned = if (self.host_environ) |host|
                try host.clone(self.allocator)
            else
                std.process.Environ.Map.init(self.allocator);
            errdefer cloned.deinit();
            if (self.event_server) |*ev_srv| {
                try cloned.put(event_bus.env_var_name, ev_srv.socketPath());
            }
            if (self.delegation_server) |dlg_srv| {
                try cloned.put(event_bus.delegate_env_var_name, dlg_srv.socketPath());
            }
            spawn_env_opt = cloned;
            effective_env = &spawn_env_opt.?;
        }

        const child = std.process.spawn(self.io, .{
            .argv = argv.items,
            .cwd = .inherit,
            .environ_map = effective_env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        }) catch {
            self.setLastErrorLocked("failed to spawn agy acp (check PATH or run 'agy --version')");
            return error.SpawnFailed;
        };

        self.child = child;
        errdefer self.closeProcessLocked();

        const init_id = self.allocId();
        const init_req = try protocol.buildInitializeRequest(self.allocator, init_id);
        defer self.allocator.free(init_req);
        const init_res = try self.exchangeSimpleLocked(init_req, init_id, handshake_timeout_ms, cancelled);
        self.allocator.free(init_res);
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
        self.allocator.free(res);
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
            if (std.mem.eql(u8, e, effort)) return e;
        }
        const sibling: ?[]const u8 = if (std.ascii.eqlIgnoreCase(effort, "max"))
            "xhigh"
        else if (std.ascii.eqlIgnoreCase(effort, "xhigh"))
            "max"
        else
            null;
        if (sibling) |alt| {
            for (self.available_efforts) |e| {
                if (std.mem.eql(u8, e, alt)) return e;
            }
        }
        return null;
    }

    fn closeProcessLocked(self: *AcpClient) void {
        if (self.child) |*ch| {
            if (ch.id) |pid| {
                if (pid > 0) {
                    std.posix.kill(-pid, std.posix.SIG.TERM) catch {};
                    self.io.sleep(.fromMilliseconds(40), .awake) catch {};
                    std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
                }
            }
            ch.kill(self.io);
            self.child = null;
        }
        if (self.event_server) |*ev_srv| {
            ev_srv.deinit();
            self.event_server = null;
        }
        if (self.delegation_server) |dlg_srv| {
            dlg_srv.deinit();
            self.delegation_server = null;
        }
        self.stdout_buf.clearRetainingCapacity();
    }

    fn allocId(self: *AcpClient) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn writeAllLocked(self: *AcpClient, bytes: []const u8) ClientError!void {
        const ch = self.child orelse return error.ServerExited;
        const stdin_file = ch.stdin orelse return error.WriteFailed;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = stdin_file.writeStreaming(self.io, &.{}, &.{bytes[offset..]}, 1) catch return error.WriteFailed;
            if (n == 0) return error.WriteFailed;
            offset += n;
        }
    }

    fn setLastErrorLocked(self: *AcpClient, msg: []const u8) void {
        if (self.last_error_msg) |old| self.allocator.free(old);
        self.last_error_msg = self.allocator.dupe(u8, msg) catch null;
    }

    fn handleServerRequestLocked(self: *AcpClient, id_json: []const u8, method: []const u8, params_json: []const u8) void {
        if (std.mem.eql(u8, method, "session/request_permission")) {
            const opt_id = protocol.selectPermissionOptionId(self.allocator, params_json) catch null;
            defer if (opt_id) |o| self.allocator.free(o);
            if (protocol.buildPermissionSelectedResponse(self.allocator, id_json, opt_id)) |reply| {
                defer self.allocator.free(reply);
                self.writeAllLocked(reply) catch {};
            } else |_| {}
        }
    }

    fn exchangeSimpleLocked(
        self: *AcpClient,
        payload: []const u8,
        expected_id: u64,
        timeout_ms: i64,
        cancelled: *const std.atomic.Value(bool),
    ) ClientError![]u8 {
        if (cancelled.load(.acquire)) return error.Cancelled;
        try self.writeAllLocked(payload);

        const deadline_ms = std.Io.Clock.awake.now(self.io).toMilliseconds() + @max(timeout_ms, 100);
        while (true) {
            if (try self.popBufferedLineLocked()) |line| {
                defer self.allocator.free(line);
                const trimmed = std.mem.trim(u8, line, " \t\r\n");
                if (trimmed.len == 0) continue;

                const msg = protocol.parseIncomingLine(self.allocator, trimmed) catch continue;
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
                        self.handleServerRequestLocked(sr.id_json, sr.method, sr.params_json);
                    },
                    .session_update => |u| u.deinit(self.allocator),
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
        out_allocator: Allocator,
        payload: []const u8,
        expected_id: u64,
        session_id: []const u8,
        started: std.Io.Timestamp,
        cancelled: *const std.atomic.Value(bool),
        observer: ?PromptObserver,
        text_buf: *std.ArrayList(u8),
        thought_buf: *std.ArrayList(u8),
        ttft_ms: *?u64,
    ) ClientError![]u8 {
        if (cancelled.load(.acquire)) return error.Cancelled;
        try self.writeAllLocked(payload);

        var cancel_sent_ms: ?i64 = null;
        var active_id: u64 = expected_id;

        while (true) {
            if (try self.popBufferedLineLocked()) |line| {
                defer self.allocator.free(line);
                const trimmed = std.mem.trim(u8, line, " \t\r\n");
                if (trimmed.len == 0) continue;

                const msg = protocol.parseIncomingLine(self.allocator, trimmed) catch continue;
                switch (msg) {
                    .response => |r| {
                        if (r.id == active_id) {
                            if (cancel_sent_ms != null) {
                                self.allocator.free(r.result_json);
                                return error.Cancelled;
                            }
                            self.drainNestedEventsLocked(observer);
                            return r.result_json;
                        }
                        self.allocator.free(r.result_json);
                    },
                    .rpc_error => |e| {
                        defer e.err.deinit(self.allocator);
                        if (e.id == null or e.id.? == active_id) {
                            self.setLastErrorLocked(e.err.message);
                            return if (cancel_sent_ms != null) error.Cancelled else error.RpcError;
                        }
                    },
                    .server_request => |sr| {
                        defer {
                            self.allocator.free(sr.id_json);
                            self.allocator.free(sr.method);
                            self.allocator.free(sr.params_json);
                        }
                        if (cancel_sent_ms != null) {
                            if (protocol.buildPermissionSelectedResponse(self.allocator, sr.id_json, null)) |reply| {
                                defer self.allocator.free(reply);
                                self.writeAllLocked(reply) catch {};
                            } else |_| {}
                        } else {
                            self.handleServerRequestLocked(sr.id_json, sr.method, sr.params_json);
                        }
                    },
                    .session_update => |u| {
                        defer u.deinit(self.allocator);
                        if (cancel_sent_ms != null) continue;
                        try self.applyPromptSessionUpdateLocked(
                            out_allocator,
                            u,
                            started,
                            observer,
                            text_buf,
                            thought_buf,
                            ttft_ms,
                        );
                    },
                    .other_notification => {},
                }
                continue;
            }

            if (cancelled.load(.acquire)) {
                const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                if (cancel_sent_ms == null) {
                    cancel_sent_ms = now_ms;
                    if (protocol.buildSessionCancelNotification(self.allocator, session_id)) |cancel_msg| {
                        defer self.allocator.free(cancel_msg);
                        self.writeAllLocked(cancel_msg) catch {};
                    } else |_| {}
                } else if (now_ms - cancel_sent_ms.? >= cancel_grace_ms) {
                    self.closeProcessLocked();
                    return error.Cancelled;
                }
            }

            if (cancel_sent_ms == null and !cancelled.load(.acquire)) {
                if (observer) |obs| {
                    if (obs.pollSteerMessage) |poll_fn| {
                        if (try poll_fn(obs.ctx, self.allocator)) |steer_text| {
                            defer self.allocator.free(steer_text);
                            const next_id = self.allocId();
                            const steer_req = try protocol.buildSessionPromptRequest(self.allocator, next_id, session_id, steer_text);
                            defer self.allocator.free(steer_req);
                            try self.writeAllLocked(steer_req);
                            active_id = next_id;
                            continue;
                        }
                    }
                }
            }

            try self.pollOnceLocked(25);
            if (cancel_sent_ms == null and !cancelled.load(.acquire) and std.mem.indexOfScalar(u8, self.stdout_buf.items, '\n') == null) {
                self.drainNestedEventsLocked(observer);
            }
        }
    }

    fn applyPromptSessionUpdateLocked(
        self: *AcpClient,
        out_allocator: Allocator,
        update: protocol.SessionUpdate,
        started: std.Io.Timestamp,
        observer: ?PromptObserver,
        text_buf: *std.ArrayList(u8),
        thought_buf: *std.ArrayList(u8),
        ttft_ms: *?u64,
    ) error{OutOfMemory}!void {
        switch (update) {
            .agent_message_chunk => |chunk| {
                if (ttft_ms.* == null and chunk.len > 0) ttft_ms.* = elapsedSince(self.io, started);
                try text_buf.appendSlice(out_allocator, chunk);
                if (observer) |obs| {
                    if (obs.onMessageDelta) |cb| cb(obs.ctx, chunk);
                }
            },
            .agent_thought_chunk => |chunk| {
                if (ttft_ms.* == null and chunk.len > 0) ttft_ms.* = elapsedSince(self.io, started);
                try thought_buf.appendSlice(out_allocator, chunk);
                if (observer) |obs| {
                    if (obs.onReasoningDelta) |cb| cb(obs.ctx, chunk);
                }
            },
            .tool_call => |ev| {
                if (observer) |obs| {
                    if (obs.onToolUpdate) |cb| cb(obs.ctx, false, ev);
                }
            },
            .tool_call_update => |ev| {
                if (ev.status.isTerminal()) {
                    self.drainNestedEventsLocked(observer);
                }
                if (observer) |obs| {
                    if (obs.onToolUpdate) |cb| cb(obs.ctx, true, ev);
                }
            },
            .other => {},
        }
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
        const ch = self.child orelse return error.ServerExited;
        var poll_fds: [8]std.posix.pollfd = undefined;
        var poll_len: usize = 0;
        var stdout_slot: ?usize = null;
        var stderr_slot: ?usize = null;

        if (ch.stdout) |out_f| {
            stdout_slot = poll_len;
            poll_fds[poll_len] = .{ .fd = out_f.handle, .events = std.posix.POLL.IN, .revents = 0 };
            poll_len += 1;
        }
        if (ch.stderr) |err_f| {
            stderr_slot = poll_len;
            poll_fds[poll_len] = .{ .fd = err_f.handle, .events = std.posix.POLL.IN, .revents = 0 };
            poll_len += 1;
        }
        if (poll_len == 0) return error.ServerExited;
        if (self.event_server) |*ev_srv| {
            poll_len = ev_srv.appendPollFds(&poll_fds, poll_len);
        }

        const ready = std.posix.poll(poll_fds[0..poll_len], wait_ms) catch 0;
        if (ready == 0) return;

        if (stderr_slot) |slot| {
            if ((poll_fds[slot].revents & std.posix.POLL.IN) != 0) {
                _ = self.drainStderrLocked(ch.stderr.?.handle);
            }
        }
        if (stdout_slot) |slot| {
            const revents = poll_fds[slot].revents;
            if ((revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                var chunk: [4096]u8 = undefined;
                const n = std.posix.read(ch.stdout.?.handle, &chunk) catch 0;
                if (n == 0) {
                    if (ch.stderr) |err_f| self.drainStderrAvailableLocked(err_f.handle, 20);
                    return error.ServerExited;
                }
                if (self.stdout_buf.items.len + n > max_rpc_line_bytes) return error.InvalidResponse;
                try self.stdout_buf.appendSlice(self.allocator, chunk[0..n]);
            }
        }
    }

    fn popBufferedLineLocked(self: *AcpClient) error{OutOfMemory}!?[]u8 {
        const nl = std.mem.indexOfScalar(u8, self.stdout_buf.items, '\n') orelse return null;
        const line = try self.allocator.dupe(u8, self.stdout_buf.items[0..nl]);
        const rest = self.stdout_buf.items.len - (nl + 1);
        if (rest > 0) {
            std.mem.copyForwards(u8, self.stdout_buf.items[0..rest], self.stdout_buf.items[nl + 1 ..]);
        }
        self.stdout_buf.shrinkRetainingCapacity(rest);
        return line;
    }

    fn drainStderrAvailableLocked(self: *AcpClient, fd: std.posix.fd_t, wait_ms: i32) void {
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        var timeout = wait_ms;
        var reads: usize = 0;
        while (reads < 8 and (std.posix.poll(&pfd, timeout) catch 0) > 0 and (pfd[0].revents & std.posix.POLL.IN) != 0) : (reads += 1) {
            if (self.drainStderrLocked(fd) == 0) break;
            timeout = 0;
        }
    }

    fn drainStderrLocked(self: *AcpClient, fd: std.posix.fd_t) usize {
        var tmp: [1024]u8 = undefined;
        const n = std.posix.read(fd, &tmp) catch return 0;
        if (n == 0) return 0;
        if (n >= stderr_ring_capacity) {
            @memcpy(self.stderr_ring[0..stderr_ring_capacity], tmp[n - stderr_ring_capacity .. n]);
            self.stderr_len = stderr_ring_capacity;
            return n;
        }
        if (self.stderr_len + n > stderr_ring_capacity) {
            const drop = (self.stderr_len + n) - stderr_ring_capacity;
            const keep = self.stderr_len - drop;
            std.mem.copyForwards(u8, self.stderr_ring[0..keep], self.stderr_ring[drop..self.stderr_len]);
            self.stderr_len = keep;
        }
        @memcpy(self.stderr_ring[self.stderr_len .. self.stderr_len + n], tmp[0..n]);
        self.stderr_len += n;
        return n;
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

pub fn renderSimplexAgentProfile(allocator: Allocator, exe_path: []const u8) error{OutOfMemory}![]u8 {
    const quoted_exe = try std.json.Stringify.valueAlloc(allocator, exe_path, .{});
    defer allocator.free(quoted_exe);

    return std.fmt.allocPrint(
        allocator,
        \\---
        \\name: {s}
        \\description: Minimal Simplex ACP executor routed entirely through Simplex MCP tools (codemode, park, recall, and proxied MCP servers) with no built-in agy execution tools.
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
        \\You are Simplex running via ACP. All execution runs through the `simplex` MCP server via `call_mcp_tool` (`ServerName: "simplex"`), matching Simplex's native execution loop:
        \\- `codemode`: `{{"code": "<JS function body>", "reasoning": "<concise imperative Markdown summary>"}}` — executes JavaScript in a fresh QuickJS sandbox with synchronous host functions:
        \\  - `bash(command)` -> `{{ exitCode, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob, stderrBlob }}`. Large or binary outputs spill losslessly under `.simplex/blobs/`.
        \\  - `recall(query, limit = 5)` -> searches earlier workspace session logs under `.simplex/sessions/*.jsonl`. It is fast and local—reach for it early and often (bundled in the same `codemode` script as file/shell inspection) whenever prior decisions, preferences, bugs, commands, or unfinished work might exist, then verify against current files.
        \\  - `mcp.{{servers(), search(query, opts?), describe(server, tool), call(server, tool, args?)}}` -> lazily discovers and invokes configured MCP servers.
        \\  - `delegate.{{start(optsOrGoal), list(), status(), open(id), steer(id, instruction), done(id), cancel(id)}}` -> available when Simplex orchestrator mode is active to start, inspect, steer, cancel, or clear (`contact_lost`/`failed`/`paused`) background delegations.
        \\  Return a value from the JS body to send it back as the tool result. Always include concise, imperative Markdown `reasoning` on every `codemode` call.
        \\- `park`: `{{"action": "add"|"clear"|"list", "message"?: string, "id"?: number, "reasoning"?: string}}` — manages the turn's parking lot for mid-turn follow-up messages.
        \\- `recall_search`: `{{"query"?: string, "limit"?: number, "kind"?: string, "git_branch"?: string, "session_id"?: string}}` — searches past Simplex session logs in this workspace.
        \\- `recall_read_event`: `{{"session_id": string, "offset": number}}` — reads a specific journal event.
        \\- `recall_read_turn`: `{{"session_id": string, "turn_id": number}}` — reads all events in a turn.
        \\
        \\Do not use Antigravity built-in shell, file, or task tools (such as `run_command` or `manage_task`); use `simplex`'s `codemode` tool for all shell commands, file inspection/edits, builds, tests, session recall, and proxied MCP calls.
        \\When a new user message arrives mid-turn while you are working on a task, decide whether to steer immediately or defer it with `simplex`'s `park` tool (`action="add"`, `message="..."`). Once you finish the current task, address every parked item and clear it with `park` (`action="clear"`, `id=...`) before ending your turn.
        \\
    ,
        .{ simplex_agent_name, quoted_exe },
    );
}

pub fn ensureSimplexAgentProfile(
    allocator: Allocator,
    io: Io,
    host_environ: ?*const std.process.Environ.Map,
    override_agents_dir: ?[]const u8,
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
    const agent_dir = try std.fs.path.join(allocator, &.{ agents_dir, simplex_agent_name });
    defer allocator.free(agent_dir);
    const agent_file = try std.fs.path.join(allocator, &.{ agent_dir, "agent.md" });
    defer allocator.free(agent_file);

    try std.Io.Dir.cwd().createDirPath(io, agent_dir);

    const desired = try renderSimplexAgentProfile(allocator, exe_path);
    defer allocator.free(desired);

    if (std.Io.Dir.cwd().readFileAlloc(io, agent_file, allocator, .limited(64 * 1024))) |existing| {
        defer allocator.free(existing);
        if (std.mem.eql(u8, existing, desired)) return;
    } else |_| {}

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = agent_file,
        .data = desired,
    });
}

pub const fake_acp_server_py =
    \\import json, sys, time
    \\sid = "fake-acp-session-1"
    \\for raw in sys.stdin:
    \\    raw = raw.strip()
    \\    if not raw:
    \\        continue
    \\    msg = json.loads(raw)
    \\    mid = msg.get("id")
    \\    method = msg.get("method")
    \\    if method == "initialize":
    \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":True}}}), flush=True)
    \\    elif method == "session/new":
    \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{
    \\            "sessionId": sid,
    \\            "configOptions":[
    \\                {"id":"model","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon"},{"value":"claude-opus-5-5"}]},
    \\                {"id":"thought_level","currentValue":"high","options":[{"value":"low"},{"value":"high"}]}
    \\            ]
    \\        }}), flush=True)
    \\    elif method == "session/set_config_option":
    \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"configOptions":[]}}), flush=True)
    \\    elif method == "session/prompt":
    \\        txt = msg["params"]["prompt"][0]["text"]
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
        \\        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"configOptions":[]}}), flush=True)
        \\    elif method == "session/prompt":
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

    const args = [_][]const u8{script_path};
    var client = try AcpClient.init(allocator, io, .{
        .binary = "python3",
        .extra_args = &args,
        .cwd = dir_path,
        .host_environ = &host_env,
        .system_prompt_append = "Configured MCP servers: demo_srv",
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

    var cancelled = std.atomic.Value(bool).init(false);
    const out = try client.prompt(allocator, "ping", &cancelled, null);
    defer out.deinit(allocator);
    try std.testing.expectEqualStrings("APPEND=Configured MCP servers: demo_srv", out.text);
}
