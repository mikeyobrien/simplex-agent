const std = @import("std");
const bash_mod = @import("../agent/bash.zig");
const codemode_mod = @import("../agent/codemode.zig");
const event_bus = @import("../acp/event_bus.zig");
const protocol = @import("../acp/protocol.zig");
const provider_mod = @import("../providers/provider.zig");
const stdio_rpc = @import("../stdio_rpc.zig");
const tool_card_mod = @import("../tui/tool_card.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const EnvVar = protocol.McpEnvVar;
pub const max_bridge_env_vars: usize = 3;

pub const bridge_env_var_names = [_][]const u8{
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
    beforePromptWrite: ?*const fn (ctx: *anyopaque) error{ OutOfMemory, WriteFailed }!void = null,
    onPromptWriteProgress: ?*const fn (ctx: *anyopaque, written: usize) void = null,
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

pub fn rejectAdvisoryTool(_: *anyopaque, allocator: Allocator, _: []const u8, _: []const std.json.Value) Allocator.Error!codemode_mod.DelegationCallResult {
    return .{ .err = .{ .message = try allocator.dupe(u8, "Scheduled wakes cannot use tools; ask for direct user approval.") } };
}

pub const BridgeServers = struct {
    allocator: Allocator,
    io: Io,
    cwd: []const u8,
    host_environ: ?*const std.process.Environ.Map = null,
    delegation_bridge: ?codemode_mod.DelegationBridge = null,
    worker: ?Worker = null,
    event_server: ?event_bus.EventServer = null,
    delegation_server: ?*event_bus.DelegationServer = null,
    worker_server: ?*event_bus.DelegationServer = null,
    shell_job_server: ?*event_bus.DelegationServer = null,
    shell_turn_mutex: Io.Mutex = .init,
    shell_scope_mutex: Io.Mutex = .init,
    shell_scope: ?*bash_mod.JobScope = null,

    pub fn startForSpawn(self: *BridgeServers, mcp_recall_exe: ?[]const u8) ClientError!void {
        if (self.worker) |worker| {
            if (mcp_recall_exe == null or mcp_recall_exe.?.len == 0) return error.WorkerCapabilityUnavailable;
            if (self.worker_server == null) {
                self.worker_server = event_bus.DelegationServer.initBounded(self.allocator, self.io, worker.bridge, worker.deadline_ms) catch return error.SpawnFailed;
            }
        } else if (self.event_server == null) {
            self.event_server = event_bus.EventServer.init(self.allocator, self.io) catch null;
        }
        if (self.worker == null and self.delegation_server == null) {
            if (self.delegation_bridge) |dlg_bridge| {
                self.delegation_server = event_bus.DelegationServer.init(self.allocator, self.io, dlg_bridge) catch null;
            }
        }
        if (self.worker == null and mcp_recall_exe != null) {
            _ = self.ensureShellJobEndpoint() catch return error.SpawnFailed;
        }
    }

    pub fn ensureShellJobEndpoint(self: *BridgeServers) ![]const u8 {
        if (self.shell_job_server == null) {
            self.shell_job_server = try event_bus.DelegationServer.init(self.allocator, self.io, .{ .ctx = self, .onCall = onShellJobCall });
        }
        return self.shell_job_server.?.socketPath();
    }

    pub fn beginShellTurn(self: *BridgeServers, scope: *bash_mod.JobScope) void {
        self.shell_turn_mutex.lockUncancelable(self.io);
        self.shell_scope_mutex.lockUncancelable(self.io);
        defer self.shell_scope_mutex.unlock(self.io);
        self.shell_scope = scope;
    }

    pub fn endShellTurn(self: *BridgeServers, scope: *bash_mod.JobScope) void {
        self.shell_scope_mutex.lockUncancelable(self.io);
        self.shell_scope = null;
        self.shell_scope_mutex.unlock(self.io);
        scope.deinit();
        self.shell_turn_mutex.unlock(self.io);
    }

    pub fn collectBridgeEnvVars(self: *const BridgeServers, env_buf: *[max_bridge_env_vars]EnvVar) []const EnvVar {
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

    pub fn buildSpawnEnviron(self: *const BridgeServers, extra_strip_vars: []const []const u8) Allocator.Error!?std.process.Environ.Map {
        var env_buf: [max_bridge_env_vars]EnvVar = undefined;
        const bridge_vars = self.collectBridgeEnvVars(&env_buf);
        const has_extra_strip = if (self.host_environ) |host| blk: {
            for (extra_strip_vars) |name| {
                if (host.get(name) != null) break :blk true;
            }
            break :blk false;
        } else false;
        if (bridge_vars.len == 0 and !has_extra_strip) return null;

        var cloned = if (self.host_environ) |host|
            try host.clone(self.allocator)
        else
            std.process.Environ.Map.init(self.allocator);
        errdefer cloned.deinit();
        for (bridge_env_var_names) |name| _ = cloned.swapRemove(name);
        for (extra_strip_vars) |name| _ = cloned.swapRemove(name);
        for (bridge_vars) |entry| try cloned.put(entry.name, entry.value);
        return cloned;
    }

    pub fn drainNestedEvents(self: *BridgeServers, observer: ?PromptObserver) void {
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

    pub fn appendPollFds(self: *const BridgeServers, fds: []std.posix.pollfd, start_len: usize) usize {
        return if (self.event_server) |*ev_srv| ev_srv.appendPollFds(fds, start_len) else start_len;
    }

    pub fn closeShellJobServer(self: *BridgeServers) void {
        if (self.shell_job_server) |server| {
            server.deinit();
            self.shell_job_server = null;
        }
    }

    pub fn close(self: *BridgeServers) void {
        self.closeShellJobServer();
        if (self.worker_server) |server| {
            server.deinit();
            self.worker_server = null;
        }
        if (self.event_server) |*ev_srv| {
            ev_srv.deinit();
            self.event_server = null;
        }
        if (self.delegation_server) |dlg_srv| {
            dlg_srv.deinit();
            self.delegation_server = null;
        }
    }

    fn onShellJobCall(ctx: *anyopaque, allocator: Allocator, method: []const u8, args: []const std.json.Value) error{OutOfMemory}!codemode_mod.DelegationCallResult {
        const self: *BridgeServers = @ptrCast(@alignCast(ctx));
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
};

test "BridgeServers.buildSpawnEnviron strips requested auth vars and stale bridge vars while preserving host env" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    try host_env.put("KEEP_ME", "yes");
    try host_env.put("ANTHROPIC_API_KEY", "sk-secret");
    try host_env.put(event_bus.env_var_name, "/tmp/stale-event.sock");

    var bridges: BridgeServers = .{
        .allocator = allocator,
        .io = io,
        .cwd = ".",
        .host_environ = &host_env,
    };
    defer bridges.close();

    try std.testing.expect((try bridges.buildSpawnEnviron(&.{})) == null);

    var stripped = (try bridges.buildSpawnEnviron(&.{"ANTHROPIC_API_KEY"})).?;
    defer stripped.deinit();
    try std.testing.expectEqualStrings("yes", stripped.get("KEEP_ME").?);
    try std.testing.expect(stripped.get("ANTHROPIC_API_KEY") == null);
    try std.testing.expect(stripped.get(event_bus.env_var_name) == null);
}
