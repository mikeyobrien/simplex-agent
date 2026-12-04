const std = @import("std");
const event_log = @import("../journal/event_log.zig");
const mcp_manager = @import("../mcp/manager.zig");
const recall_mod = @import("../journal/recall.zig");
const tool_card_mod = @import("../tui/tool_card.zig");
const tools_mod = @import("tools.zig");

const c = struct {
    pub const SimplexQjsBashOut = extern struct {
        exit_code: i32 = 0,
        stdout_ptr: ?[*]const u8 = null,
        stdout_len: usize = 0,
        stderr_ptr: ?[*]const u8 = null,
        stderr_len: usize = 0,
        stdout_bytes: u64 = 0,
        stderr_bytes: u64 = 0,
        stdout_truncated: bool = false,
        stderr_truncated: bool = false,
        stdout_blob_ptr: ?[*]const u8 = null,
        stdout_blob_len: usize = 0,
        stderr_blob_ptr: ?[*]const u8 = null,
        stderr_blob_len: usize = 0,
        fatal_error: i32 = 0,
    };

    pub const SimplexQjsRecallOut = extern struct {
        json_ptr: ?[*]const u8 = null,
        json_len: usize = 0,
        error_ptr: ?[*]const u8 = null,
        error_len: usize = 0,
        fatal_error: i32 = 0,
    };

    pub const SimplexQjsMcpOut = extern struct {
        json_ptr: ?[*]const u8 = null,
        json_len: usize = 0,
        error_ptr: ?[*]const u8 = null,
        error_len: usize = 0,
        fatal_error: i32 = 0,
    };

    pub const SimplexQjsHost = extern struct {
        ctx: ?*anyopaque,
        is_cancelled: *const fn (?*anyopaque) callconv(.c) bool,
        on_bash: *const fn (?*anyopaque, [*]const u8, usize, [*]const u8, usize, *SimplexQjsBashOut) callconv(.c) void,
        on_bash_free: *const fn (?*anyopaque, *SimplexQjsBashOut) callconv(.c) void,
        on_recall: *const fn (?*anyopaque, [*]const u8, usize, usize, [*]const u8, usize, *SimplexQjsRecallOut) callconv(.c) void,
        on_recall_free: *const fn (?*anyopaque, *SimplexQjsRecallOut) callconv(.c) void,
        on_mcp: *const fn (?*anyopaque, i32, [*]const u8, usize, [*]const u8, usize, [*]const u8, usize, usize, *SimplexQjsMcpOut) callconv(.c) void,
        on_mcp_free: *const fn (?*anyopaque, *SimplexQjsMcpOut) callconv(.c) void,
    };

    pub const SimplexQjsExecResult = extern struct {
        value_ptr: ?[*]u8 = null,
        value_len: usize = 0,
        failed: bool = false,
        fatal_error: i32 = 0,
    };

    pub extern "c" fn simplex_qjs_exec(
        code_ptr: [*]const u8,
        code_len: usize,
        host: *const SimplexQjsHost,
        out: *SimplexQjsExecResult,
    ) void;

    pub extern "c" fn simplex_qjs_free_result(res: *SimplexQjsExecResult) void;
};

const fatal_none: i32 = 0;
const fatal_cancelled: i32 = 1;
const fatal_log_write: i32 = 2;
const fatal_bash_unknown: i32 = 3;
const fatal_oom: i32 = 4;

pub const Error = error{
    Cancelled,
    OutOfMemory,
} || event_log.WriteError || tools_mod.BashError;

pub const ExecutionResult = struct {
    value: []u8,
    failed: bool,
    invoked_recall: bool,
    bash_calls: usize,
    elapsed_ms: u64,

    pub fn deinit(self: ExecutionResult, allocator: std.mem.Allocator) void {
        allocator.free(self.value);
    }
};

pub const HostObserver = struct {
    ctx: *anyopaque,
    onToolStarted: *const fn (ctx: *anyopaque, card: tools_mod.ToolCard) void,
    onToolFinished: *const fn (ctx: *anyopaque, card: tools_mod.ToolCard) void,
};

pub const HostOptions = struct {
    workspace: ?std.Io.Dir = null,
    journal: ?*event_log.SessionWriter = null,
    execution_offset: ?event_log.Offset = null,
    call_id: []const u8 = "",
    cancelled: *const std.atomic.Value(bool),
    observer: ?HostObserver = null,
    mcp: ?*mcp_manager.Manager = null,
};

pub fn extractCodemodeCode(allocator: std.mem.Allocator, arguments_json: []const u8) error{OutOfMemory}!?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    if (obj.count() == 0 or obj.count() > 2) return null;
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, "code") and !std.mem.eql(u8, entry.key_ptr.*, "reasoning")) {
            return null;
        }
    }
    if (obj.get("reasoning")) |reason_val| {
        if (reason_val != .string) return null;
    }
    const code_val = obj.get("code") orelse return null;
    if (code_val != .string) return null;
    if (std.mem.trim(u8, code_val.string, " \t\r\n").len == 0) return null;
    return try allocator.dupe(u8, code_val.string);
}

const HostContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: HostOptions,
    bash_calls: usize = 0,
    invoked_recall: bool = false,
    active_bash: ?tools_mod.BashResult = null,
    active_recall_json: ?[]u8 = null,
    active_recall_err: ?[]u8 = null,
    active_mcp_json: ?[]u8 = null,
    active_mcp_err: ?[]u8 = null,

    fn effectiveWorkspace(self: *const HostContext) ?std.Io.Dir {
        if (self.opts.workspace) |ws| return ws;
        if (self.opts.journal) |j| return j.workspace;
        return null;
    }

    fn isCancelledCb(raw_ctx: ?*anyopaque) callconv(.c) bool {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        return self.opts.cancelled.load(.acquire);
    }

    const NestedCardSpec = struct {
        tool_name: []const u8,
        reasoning: []const u8 = "",
        command: []const u8 = "",
        output: []const u8 = "",
        owned_reasoning: ?[]u8 = null,
        owned_output: ?[]u8 = null,
        state: tool_card_mod.ToolState,
        exit_code: ?i32 = null,
        started_at_ms: i64 = 0,
        elapsed_ms: u64 = 0,
    };

    fn buildNestedCard(self: *HostContext, spec: NestedCardSpec) error{OutOfMemory}!tools_mod.ToolCard {
        const tool_name = try self.allocator.dupe(u8, spec.tool_name);
        errdefer self.allocator.free(tool_name);
        const reasoning = spec.owned_reasoning orelse try self.allocator.dupe(u8, spec.reasoning);
        errdefer if (spec.owned_reasoning == null) self.allocator.free(reasoning);
        const command = try self.allocator.dupe(u8, spec.command);
        errdefer self.allocator.free(command);
        const output = spec.owned_output orelse try self.allocator.dupe(u8, spec.output);
        return .{
            .tool_name = tool_name,
            .reasoning = reasoning,
            .command = command,
            .output = output,
            .state = spec.state,
            .exit_code = spec.exit_code,
            .started_at_ms = spec.started_at_ms,
            .elapsed_ms = spec.elapsed_ms,
            .depth = 1,
        };
    }

    fn emitNestedBashStart(self: *HostContext, command: []const u8, now_ms: i64) void {
        const obs = self.opts.observer orelse return;
        const card = self.buildNestedCard(.{
            .tool_name = "bash",
            .command = command,
            .state = .running,
            .started_at_ms = now_ms,
        }) catch return;
        obs.onToolStarted(obs.ctx, card);
    }

    fn emitNestedBashFinish(
        self: *HostContext,
        command: []const u8,
        bash_result: tools_mod.BashResult,
        elapsed_ms: u64,
    ) void {
        const obs = self.opts.observer orelse return;
        const out_copy = formatBashPreview(self.allocator, bash_result.stdout, bash_result.stderr) catch return;
        const card = self.buildNestedCard(.{
            .tool_name = "bash",
            .command = command,
            .owned_output = out_copy,
            .state = if (bash_result.exit_code == 0) .success else .failed,
            .exit_code = bash_result.exit_code,
            .elapsed_ms = elapsed_ms,
        }) catch {
            self.allocator.free(out_copy);
            return;
        };
        obs.onToolFinished(obs.ctx, card);
    }

    fn emitNestedRecallFinish(
        self: *HostContext,
        query: []const u8,
        hits: []const recall_mod.Hit,
        elapsed_ms: u64,
    ) void {
        const obs = self.opts.observer orelse return;
        const noun = if (hits.len == 1) "match" else "matches";
        const reason_copy = std.fmt.allocPrint(self.allocator, "\"{s}\" ({d} {s})", .{ query, hits.len, noun }) catch return;
        const out_copy = formatRecallPreview(self.allocator, query, hits) catch {
            self.allocator.free(reason_copy);
            return;
        };
        const card = self.buildNestedCard(.{
            .tool_name = "recall",
            .owned_reasoning = reason_copy,
            .owned_output = out_copy,
            .state = .success,
            .elapsed_ms = elapsed_ms,
        }) catch {
            self.allocator.free(reason_copy);
            self.allocator.free(out_copy);
            return;
        };
        obs.onToolFinished(obs.ctx, card);
    }

    fn onBashCb(
        raw_ctx: ?*anyopaque,
        cmd_ptr: [*]const u8,
        cmd_len: usize,
        reason_ptr: [*]const u8,
        reason_len: usize,
        out: *c.SimplexQjsBashOut,
    ) callconv(.c) void {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        const command = cmd_ptr[0..cmd_len];
        const reasoning = std.mem.trim(u8, reason_ptr[0..reason_len], " \t\r\n");
        const started = std.Io.Clock.awake.now(self.io);

        if (self.opts.cancelled.load(.acquire)) {
            out.*.fatal_error = fatal_cancelled;
            return;
        }

        const call_offset: ?event_log.Offset = if (self.opts.journal) |writer| blk: {
            const exec_off = self.opts.execution_offset orelse {
                out.*.fatal_error = fatal_log_write;
                return;
            };
            break :blk writer.append(.{ .bash_call = .{
                .execution = exec_off,
                .command = command,
                .call_id = self.opts.call_id,
                .reasoning = if (reasoning.len > 0) reasoning else null,
                .cwd = writer.cwd,
            } }) catch {
                out.*.fatal_error = fatal_log_write;
                return;
            };
        } else null;

        self.emitNestedBashStart(command, started.toMilliseconds());

        const bash_result = tools_mod.runBashWithWorkspace(
            self.allocator,
            self.io,
            command,
            self.opts.cancelled,
            self.effectiveWorkspace(),
        ) catch |err| switch (err) {
            error.Cancelled => {
                out.*.fatal_error = fatal_cancelled;
                return;
            },
            error.OutOfMemory => {
                out.*.fatal_error = fatal_oom;
                return;
            },
            else => {
                out.*.fatal_error = fatal_bash_unknown;
                return;
            },
        };

        const elapsed_ms = elapsedSince(self.io, started);
        if (self.opts.journal) |writer| {
            _ = writer.append(.{ .bash_result = .{
                .call = call_offset.?,
                .exit_code = bash_result.exit_code,
                .stdout = bash_result.stdout,
                .stderr = bash_result.stderr,
                .stdout_bytes = bash_result.stdout_bytes,
                .stderr_bytes = bash_result.stderr_bytes,
                .stdout_blob = bash_result.stdout_blob,
                .stderr_blob = bash_result.stderr_blob,
                .stdout_truncated = bash_result.stdout_truncated,
                .stderr_truncated = bash_result.stderr_truncated,
                .elapsed_ms = elapsed_ms,
            } }) catch {
                bash_result.deinit(self.allocator);
                out.*.fatal_error = fatal_log_write;
                return;
            };
        }

        self.emitNestedBashFinish(command, bash_result, elapsed_ms);

        self.bash_calls += 1;
        if (self.active_bash) |prev| prev.deinit(self.allocator);
        self.active_bash = bash_result;
        const stored = self.active_bash.?;

        out.*.exit_code = stored.exit_code;
        out.*.stdout_ptr = stored.stdout.ptr;
        out.*.stdout_len = stored.stdout.len;
        out.*.stderr_ptr = stored.stderr.ptr;
        out.*.stderr_len = stored.stderr.len;
        out.*.stdout_bytes = stored.stdout_bytes;
        out.*.stderr_bytes = stored.stderr_bytes;
        out.*.stdout_truncated = stored.stdout_truncated;
        out.*.stderr_truncated = stored.stderr_truncated;
        if (stored.stdout_blob) |b| {
            out.*.stdout_blob_ptr = b.ptr;
            out.*.stdout_blob_len = b.len;
        }
        if (stored.stderr_blob) |b| {
            out.*.stderr_blob_ptr = b.ptr;
            out.*.stderr_blob_len = b.len;
        }
        out.*.fatal_error = fatal_none;
    }

    fn onBashFreeCb(raw_ctx: ?*anyopaque, _: *c.SimplexQjsBashOut) callconv(.c) void {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        if (self.active_bash) |stored| {
            stored.deinit(self.allocator);
            self.active_bash = null;
        }
    }

    fn onRecallCb(
        raw_ctx: ?*anyopaque,
        query_ptr: [*]const u8,
        query_len: usize,
        limit: usize,
        reason_ptr: [*]const u8,
        reason_len: usize,
        out: *c.SimplexQjsRecallOut,
    ) callconv(.c) void {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        const query = query_ptr[0..query_len];
        _ = reason_ptr[0..reason_len];
        const started = std.Io.Clock.awake.now(self.io);

        if (self.opts.cancelled.load(.acquire)) {
            out.*.fatal_error = fatal_cancelled;
            return;
        }

        const ws = self.effectiveWorkspace() orelse {
            const msg = self.allocator.dupe(u8, "recall workspace is unavailable") catch {
                out.*.fatal_error = fatal_oom;
                return;
            };
            self.active_recall_err = msg;
            out.*.error_ptr = msg.ptr;
            out.*.error_len = msg.len;
            return;
        };

        const call_offset: ?event_log.Offset = if (self.opts.journal) |writer| blk: {
            const exec_off = self.opts.execution_offset orelse {
                out.*.fatal_error = fatal_log_write;
                return;
            };
            break :blk writer.append(.{ .recall_call = .{
                .execution = exec_off,
                .query = query,
                .limit = limit,
            } }) catch {
                out.*.fatal_error = fatal_log_write;
                return;
            };
        } else null;

        const hits = recall_mod.search(self.allocator, self.io, ws, .{
            .query = query,
            .limit = limit,
        }) catch |err| {
            if (err == error.OutOfMemory) {
                out.*.fatal_error = fatal_oom;
                return;
            }
            const msg = std.fmt.allocPrint(self.allocator, "recall failed: {s}", .{@errorName(err)}) catch {
                out.*.fatal_error = fatal_oom;
                return;
            };
            self.active_recall_err = msg;
            out.*.error_ptr = msg.ptr;
            out.*.error_len = msg.len;
            return;
        };
        defer {
            for (hits) |h| h.deinit(self.allocator);
            self.allocator.free(hits);
        }

        const elapsed_ms = elapsedSince(self.io, started);
        if (self.opts.journal) |writer| {
            const hit_offsets = self.allocator.alloc(event_log.Offset, hits.len) catch {
                out.*.fatal_error = fatal_oom;
                return;
            };
            defer self.allocator.free(hit_offsets);
            for (hits, 0..) |h, idx| hit_offsets[idx] = h.offset;
            _ = writer.append(.{ .recall_result = .{
                .call = call_offset.?,
                .mode = .lexical,
                .hit_offsets = hit_offsets,
                .elapsed_ms = elapsed_ms,
            } }) catch {
                out.*.fatal_error = fatal_log_write;
                return;
            };
        }

        const encoded = encodeRecallHitsJson(self.allocator, hits) catch {
            out.*.fatal_error = fatal_oom;
            return;
        };
        self.emitNestedRecallFinish(query, hits, elapsed_ms);
        if (self.active_recall_json) |prev| self.allocator.free(prev);
        self.active_recall_json = encoded;
        self.invoked_recall = true;

        out.*.json_ptr = encoded.ptr;
        out.*.json_len = encoded.len;
        out.*.fatal_error = fatal_none;
    }

    fn onRecallFreeCb(raw_ctx: ?*anyopaque, _: *c.SimplexQjsRecallOut) callconv(.c) void {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        if (self.active_recall_json) |buf| {
            self.allocator.free(buf);
            self.active_recall_json = null;
        }
        if (self.active_recall_err) |buf| {
            self.allocator.free(buf);
            self.active_recall_err = null;
        }
    }

    fn setMcpError(self: *HostContext, out: *c.SimplexQjsMcpOut, msg: []const u8) void {
        const copy = self.allocator.dupe(u8, msg) catch {
            out.*.fatal_error = fatal_oom;
            return;
        };
        if (self.active_mcp_err) |prev| self.allocator.free(prev);
        self.active_mcp_err = copy;
        out.*.error_ptr = copy.ptr;
        out.*.error_len = copy.len;
        out.*.fatal_error = fatal_none;
    }

    fn setMcpJson(self: *HostContext, out: *c.SimplexQjsMcpOut, json: []u8) void {
        if (self.active_mcp_json) |prev| self.allocator.free(prev);
        self.active_mcp_json = json;
        out.*.json_ptr = json.ptr;
        out.*.json_len = json.len;
        out.*.fatal_error = fatal_none;
    }

    fn emitNestedMcpStart(self: *HostContext, server: []const u8, tool: []const u8, args_json: []const u8, now_ms: i64) void {
        const obs = self.opts.observer orelse return;
        const cmd = formatMcpCommandLabel(self.allocator, server, tool, args_json) catch return;
        defer self.allocator.free(cmd);
        const card = self.buildNestedCard(.{
            .tool_name = "mcp",
            .command = cmd,
            .state = .running,
            .started_at_ms = now_ms,
        }) catch return;
        obs.onToolStarted(obs.ctx, card);
    }

    fn emitNestedMcpFinish(self: *HostContext, server: []const u8, tool: []const u8, args_json: []const u8, outcome: mcp_manager.CallOutcome) void {
        const obs = self.opts.observer orelse return;
        const cmd = formatMcpCommandLabel(self.allocator, server, tool, args_json) catch return;
        defer self.allocator.free(cmd);
        const out_copy = self.allocator.dupe(u8, std.mem.trimEnd(u8, outcome.text, "\r\n")) catch return;
        const card = self.buildNestedCard(.{
            .tool_name = "mcp",
            .command = cmd,
            .owned_output = out_copy,
            .state = if (outcome.ok) .success else .failed,
            .elapsed_ms = outcome.elapsed_ms,
        }) catch {
            self.allocator.free(out_copy);
            return;
        };
        obs.onToolFinished(obs.ctx, card);
    }

    fn onMcpCb(
        raw_ctx: ?*anyopaque,
        action: i32,
        arg1_ptr: [*]const u8,
        arg1_len: usize,
        arg2_ptr: [*]const u8,
        arg2_len: usize,
        arg3_ptr: [*]const u8,
        arg3_len: usize,
        limit: usize,
        out: *c.SimplexQjsMcpOut,
    ) callconv(.c) void {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        if (self.opts.cancelled.load(.acquire)) {
            out.*.fatal_error = fatal_cancelled;
            return;
        }

        const arg1 = arg1_ptr[0..arg1_len];
        const arg2 = arg2_ptr[0..arg2_len];
        const arg3 = arg3_ptr[0..arg3_len];

        switch (action) {
            0 => {
                const mgr = self.opts.mcp orelse {
                    const empty = self.allocator.dupe(u8, "[]") catch {
                        out.*.fatal_error = fatal_oom;
                        return;
                    };
                    self.setMcpJson(out, empty);
                    return;
                };
                const list = mgr.serversSummary(self.allocator) catch {
                    out.*.fatal_error = fatal_oom;
                    return;
                };
                defer {
                    for (list) |s| s.deinit(self.allocator);
                    self.allocator.free(list);
                }
                const encoded = encodeMcpServersJson(self.allocator, list) catch {
                    out.*.fatal_error = fatal_oom;
                    return;
                };
                self.setMcpJson(out, encoded);
            },
            1 => {
                const mgr = self.opts.mcp orelse {
                    const empty = self.allocator.dupe(u8, "[]") catch {
                        out.*.fatal_error = fatal_oom;
                        return;
                    };
                    self.setMcpJson(out, empty);
                    return;
                };
                const server_filter: ?[]const u8 = if (arg2.len > 0) arg2 else null;
                const hits = mgr.search(self.allocator, arg1, server_filter, if (limit == 0) 8 else limit) catch {
                    out.*.fatal_error = fatal_oom;
                    return;
                };
                defer {
                    for (hits) |h| h.deinit(self.allocator);
                    self.allocator.free(hits);
                }
                const encoded = encodeMcpSearchJson(self.allocator, hits) catch {
                    out.*.fatal_error = fatal_oom;
                    return;
                };
                self.setMcpJson(out, encoded);
            },
            2 => {
                const mgr = self.opts.mcp orelse {
                    self.setMcpError(out, "No MCP servers configured");
                    return;
                };
                const desc = mgr.describe(self.allocator, arg1, arg2, self.opts.cancelled) catch |err| switch (err) {
                    error.Cancelled => {
                        out.*.fatal_error = fatal_cancelled;
                        return;
                    },
                    error.OutOfMemory => {
                        out.*.fatal_error = fatal_oom;
                        return;
                    },
                    else => {
                        var buf: [192]u8 = undefined;
                        const msg = std.fmt.bufPrint(&buf, "mcp.describe({s}.{s}) failed: {s}", .{ arg1, arg2, @errorName(err) }) catch "mcp.describe failed";
                        self.setMcpError(out, msg);
                        return;
                    },
                };
                defer desc.deinit(self.allocator);
                const encoded = encodeMcpDescribeJson(self.allocator, desc) catch {
                    out.*.fatal_error = fatal_oom;
                    return;
                };
                self.setMcpJson(out, encoded);
            },
            3 => {
                const mgr = self.opts.mcp orelse {
                    self.setMcpError(out, "No MCP servers configured");
                    return;
                };
                const started = std.Io.Clock.awake.now(self.io);
                const call_offset: ?event_log.Offset = if (self.opts.journal) |writer| blk: {
                    const exec_off = self.opts.execution_offset orelse {
                        out.*.fatal_error = fatal_log_write;
                        return;
                    };
                    break :blk writer.append(.{ .mcp_call = .{
                        .execution = exec_off,
                        .server = arg1,
                        .tool = arg2,
                        .arguments_json = arg3,
                        .call_id = self.opts.call_id,
                    } }) catch {
                        out.*.fatal_error = fatal_log_write;
                        return;
                    };
                } else null;

                self.emitNestedMcpStart(arg1, arg2, arg3, started.toMilliseconds());

                const outcome = mgr.call(self.allocator, arg1, arg2, arg3, self.opts.cancelled) catch |err| switch (err) {
                    error.Cancelled => {
                        out.*.fatal_error = fatal_cancelled;
                        return;
                    },
                    error.OutOfMemory => {
                        out.*.fatal_error = fatal_oom;
                        return;
                    },
                    else => {
                        var buf: [192]u8 = undefined;
                        const msg = std.fmt.bufPrint(&buf, "mcp.call({s}.{s}) failed: {s}", .{ arg1, arg2, @errorName(err) }) catch "mcp.call failed";
                        if (self.opts.journal) |writer| {
                            _ = writer.append(.{ .mcp_result = .{
                                .call = call_offset.?,
                                .ok = false,
                                .is_error = true,
                                .text = msg,
                                .text_bytes = msg.len,
                                .elapsed_ms = elapsedSince(self.io, started),
                            } }) catch {};
                        }
                        self.setMcpError(out, msg);
                        return;
                    },
                };
                defer outcome.deinit(self.allocator);

                if (self.opts.journal) |writer| {
                    _ = writer.append(.{ .mcp_result = .{
                        .call = call_offset.?,
                        .ok = outcome.ok,
                        .is_error = outcome.is_error,
                        .text = outcome.text,
                        .text_bytes = outcome.text_bytes,
                        .text_blob = outcome.text_blob,
                        .text_truncated = outcome.text_truncated,
                        .elapsed_ms = outcome.elapsed_ms,
                    } }) catch {
                        out.*.fatal_error = fatal_log_write;
                        return;
                    };
                }

                self.emitNestedMcpFinish(arg1, arg2, arg3, outcome);

                const encoded = encodeMcpCallJson(self.allocator, outcome) catch {
                    out.*.fatal_error = fatal_oom;
                    return;
                };
                self.setMcpJson(out, encoded);
            },
            else => {
                self.setMcpError(out, "Unknown MCP host action");
            },
        }
    }

    fn onMcpFreeCb(raw_ctx: ?*anyopaque, _: *c.SimplexQjsMcpOut) callconv(.c) void {
        const self: *HostContext = @ptrCast(@alignCast(raw_ctx.?));
        if (self.active_mcp_json) |buf| {
            self.allocator.free(buf);
            self.active_mcp_json = null;
        }
        if (self.active_mcp_err) |buf| {
            self.allocator.free(buf);
            self.active_mcp_err = null;
        }
    }
};

fn formatMcpCommandLabel(allocator: std.mem.Allocator, server: []const u8, tool: []const u8, args_json: []const u8) error{OutOfMemory}![]u8 {
    const trimmed = std.mem.trim(u8, args_json, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "{}")) {
        return std.fmt.allocPrint(allocator, "{s}.{s}", .{ server, tool });
    }
    return std.fmt.allocPrint(allocator, "{s}.{s} {s}", .{ server, tool, trimmed });
}

fn encodeMcpServersJson(allocator: std.mem.Allocator, list: []const mcp_manager.ServerSummary) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginArray() catch return error.OutOfMemory;
    for (list) |s| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("name") catch return error.OutOfMemory;
        jw.write(s.name) catch return error.OutOfMemory;
        jw.objectField("status") catch return error.OutOfMemory;
        jw.write(s.status.name()) catch return error.OutOfMemory;
        jw.objectField("lifecycle") catch return error.OutOfMemory;
        jw.write(s.lifecycle.name()) catch return error.OutOfMemory;
        jw.objectField("transport") catch return error.OutOfMemory;
        jw.write(s.transport.name()) catch return error.OutOfMemory;
        jw.objectField("toolCount") catch return error.OutOfMemory;
        jw.write(s.tool_count) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encodeMcpSearchJson(allocator: std.mem.Allocator, hits: []const @import("../mcp/cache.zig").SearchHit) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginArray() catch return error.OutOfMemory;
    for (hits) |h| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("server") catch return error.OutOfMemory;
        jw.write(h.server) catch return error.OutOfMemory;
        jw.objectField("tool") catch return error.OutOfMemory;
        jw.write(h.tool) catch return error.OutOfMemory;
        jw.objectField("description") catch return error.OutOfMemory;
        jw.write(h.description) catch return error.OutOfMemory;
        jw.objectField("score") catch return error.OutOfMemory;
        jw.write(h.score) catch return error.OutOfMemory;
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encodeMcpDescribeJson(allocator: std.mem.Allocator, desc: mcp_manager.DescribeResult) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("server") catch return error.OutOfMemory;
    jw.write(desc.server) catch return error.OutOfMemory;
    jw.objectField("tool") catch return error.OutOfMemory;
    jw.write(desc.tool) catch return error.OutOfMemory;
    jw.objectField("description") catch return error.OutOfMemory;
    jw.write(desc.description) catch return error.OutOfMemory;
    jw.objectField("inputSchema") catch return error.OutOfMemory;
    jw.beginWriteRaw() catch return error.OutOfMemory;
    out.writer.writeAll(desc.input_schema_json) catch return error.OutOfMemory;
    jw.endWriteRaw();
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encodeMcpCallJson(allocator: std.mem.Allocator, outcome: mcp_manager.CallOutcome) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("ok") catch return error.OutOfMemory;
    jw.write(outcome.ok) catch return error.OutOfMemory;
    jw.objectField("isError") catch return error.OutOfMemory;
    jw.write(outcome.is_error) catch return error.OutOfMemory;
    jw.objectField("text") catch return error.OutOfMemory;
    jw.write(outcome.text) catch return error.OutOfMemory;
    jw.objectField("structuredContent") catch return error.OutOfMemory;
    if (outcome.structured_json) |sc| {
        jw.beginWriteRaw() catch return error.OutOfMemory;
        out.writer.writeAll(sc) catch return error.OutOfMemory;
        jw.endWriteRaw();
    } else {
        jw.write(null) catch return error.OutOfMemory;
    }
    jw.objectField("content") catch return error.OutOfMemory;
    jw.beginWriteRaw() catch return error.OutOfMemory;
    out.writer.writeAll(outcome.content_json) catch return error.OutOfMemory;
    jw.endWriteRaw();
    jw.objectField("textBytes") catch return error.OutOfMemory;
    jw.write(outcome.text_bytes) catch return error.OutOfMemory;
    jw.objectField("textTruncated") catch return error.OutOfMemory;
    jw.write(outcome.text_truncated) catch return error.OutOfMemory;
    jw.objectField("textBlob") catch return error.OutOfMemory;
    jw.write(outcome.text_blob) catch return error.OutOfMemory;
    jw.objectField("elapsedMs") catch return error.OutOfMemory;
    jw.write(outcome.elapsed_ms) catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn formatBashPreview(allocator: std.mem.Allocator, stdout: []const u8, stderr: []const u8) error{OutOfMemory}![]u8 {
    const out_trim = std.mem.trimEnd(u8, stdout, "\r\n");
    const err_trim = std.mem.trimEnd(u8, stderr, "\r\n");
    if (out_trim.len > 0 and err_trim.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}\nstderr:\n{s}", .{ out_trim, err_trim });
    }
    if (out_trim.len > 0) return allocator.dupe(u8, out_trim);
    if (err_trim.len > 0) return allocator.dupe(u8, err_trim);
    return allocator.dupe(u8, "");
}

fn formatRecallPreview(
    allocator: std.mem.Allocator,
    query: []const u8,
    hits: []const recall_mod.Hit,
) error{OutOfMemory}![]u8 {
    if (hits.len == 0) {
        return std.fmt.allocPrint(allocator, "No recall matches for \"{s}\".", .{query});
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (hits, 0..) |h, idx| {
        if (idx > 0) try out.appendSlice(allocator, "\n\n");
        const clean = std.mem.trim(u8, h.snippet, " \t\r\n");
        const preview = if (clean.len > 120) clean[0..120] else clean;
        try out.print(allocator, "{d}. {s}\n   {s}", .{ idx + 1, @tagName(h.kind), preview });
    }
    return out.toOwnedSlice(allocator);
}

fn encodeRecallHitsJson(allocator: std.mem.Allocator, hits: []const recall_mod.Hit) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginArray() catch return error.OutOfMemory;
    for (hits) |h| {
        jw.beginObject() catch return error.OutOfMemory;
        jw.objectField("sessionId") catch return error.OutOfMemory;
        jw.write(h.session_id) catch return error.OutOfMemory;
        jw.objectField("offset") catch return error.OutOfMemory;
        jw.write(h.offset) catch return error.OutOfMemory;
        jw.objectField("seq") catch return error.OutOfMemory;
        jw.write(h.seq) catch return error.OutOfMemory;
        jw.objectField("turnId") catch return error.OutOfMemory;
        jw.write(h.turn_id) catch return error.OutOfMemory;
        jw.objectField("timestampMs") catch return error.OutOfMemory;
        jw.write(h.timestamp_ms) catch return error.OutOfMemory;
        jw.objectField("kind") catch return error.OutOfMemory;
        jw.write(@tagName(h.kind)) catch return error.OutOfMemory;
        jw.objectField("score") catch return error.OutOfMemory;
        jw.write(h.score) catch return error.OutOfMemory;
        jw.objectField("text") catch return error.OutOfMemory;
        jw.write(h.snippet) catch return error.OutOfMemory;
        if (h.stdout_blob) |b| {
            jw.objectField("stdoutBlob") catch return error.OutOfMemory;
            jw.write(b) catch return error.OutOfMemory;
        }
        if (h.stderr_blob) |b| {
            jw.objectField("stderrBlob") catch return error.OutOfMemory;
            jw.write(b) catch return error.OutOfMemory;
        }
        jw.endObject() catch return error.OutOfMemory;
    }
    jw.endArray() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn elapsedSince(io: std.Io, started: std.Io.Timestamp) u64 {
    const signed = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    return if (signed > 0) @intCast(signed) else 0;
}

pub fn execute(
    allocator: std.mem.Allocator,
    io: std.Io,
    code: []const u8,
    opts: HostOptions,
) Error!ExecutionResult {
    if (opts.cancelled.load(.acquire)) return error.Cancelled;

    const started = std.Io.Clock.awake.now(io);
    var host_ctx: HostContext = .{
        .allocator = allocator,
        .io = io,
        .opts = opts,
    };
    defer {
        if (host_ctx.active_bash) |b| b.deinit(allocator);
        if (host_ctx.active_recall_json) |b| allocator.free(b);
        if (host_ctx.active_recall_err) |b| allocator.free(b);
        if (host_ctx.active_mcp_json) |b| allocator.free(b);
        if (host_ctx.active_mcp_err) |b| allocator.free(b);
    }

    const host: c.SimplexQjsHost = .{
        .ctx = &host_ctx,
        .is_cancelled = HostContext.isCancelledCb,
        .on_bash = HostContext.onBashCb,
        .on_bash_free = HostContext.onBashFreeCb,
        .on_recall = HostContext.onRecallCb,
        .on_recall_free = HostContext.onRecallFreeCb,
        .on_mcp = HostContext.onMcpCb,
        .on_mcp_free = HostContext.onMcpFreeCb,
    };

    var raw_res: c.SimplexQjsExecResult = undefined;
    c.simplex_qjs_exec(code.ptr, code.len, &host, &raw_res);
    defer c.simplex_qjs_free_result(&raw_res);

    switch (raw_res.fatal_error) {
        fatal_none => {},
        fatal_cancelled => return error.Cancelled,
        fatal_log_write => return error.EventLogWriteFailed,
        fatal_bash_unknown => return error.BashOutcomeUnknown,
        fatal_oom => return error.OutOfMemory,
        else => return error.BashOutcomeUnknown,
    }

    const slice = if (raw_res.value_ptr) |ptr|
        ptr[0..raw_res.value_len]
    else
        "";
    const value = try allocator.dupe(u8, slice);
    return .{
        .value = value,
        .failed = raw_res.failed,
        .invoked_recall = host_ctx.invoked_recall,
        .bash_calls = host_ctx.bash_calls,
        .elapsed_ms = elapsedSince(io, started),
    };
}

test "codemode script reads fixture, edits it, branches on a failing check, and records linked Bash events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.txt", .data = "version=1\n" });

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{ .model = "scripted" });
    defer writer.close();
    const sid = try allocator.dupe(u8, writer.currentSessionId());
    defer allocator.free(sid);

    const req = try writer.append(.{ .user_request = .{ .text = "bump fixture" } });
    const reply = try writer.append(.{ .model_reply = .{
        .model = "scripted",
        .kind = .codemode,
        .text = "",
        .request = req,
    } });
    const exec_off = try writer.append(.{ .execution = .{ .reply = reply } });

    var cancelled = std.atomic.Value(bool).init(false);
    const script =
        \\const before = bash("cat fixture.txt");
        \\if (before.exitCode !== 0) return "read failed";
        \\const updated = before.stdout.trim().replace("version=1", "version=2");
        \\const writeRes = bash("printf '%s\\n' " + JSON.stringify(updated) + " > fixture.txt");
        \\if (writeRes.exitCode !== 0) return "write failed";
        \\const check = bash("grep -q 'version=3' fixture.txt || { echo 'expected version=3' >&2; exit 2; }");
        \\if (check.exitCode !== 0) {
        \\  return { status: "check_failed", exitCode: check.exitCode, diagnostic: check.stderr.trim() };
        \\}
        \\return { status: "ok" };
    ;

    const result = try execute(allocator, io, script, .{
        .workspace = tmp.dir,
        .journal = &writer,
        .execution_offset = exec_off,
        .call_id = "call_1",
        .cancelled = &cancelled,
    });
    defer result.deinit(allocator);

    try std.testing.expect(!result.failed);
    try std.testing.expectEqual(@as(usize, 3), result.bash_calls);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.value, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("check_failed", parsed.value.object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("exitCode").?.integer);
    try std.testing.expectEqualStrings("expected version=3", parsed.value.object.get("diagnostic").?.string);

    const fixture = try tmp.dir.readFileAlloc(io, "fixture.txt", allocator, .limited(64));
    defer allocator.free(fixture);
    try std.testing.expectEqualStrings("version=2\n", fixture);

    _ = try writer.append(.{ .execution_result = .{
        .execution = exec_off,
        .value = result.value,
        .failed = result.failed,
        .invoked_recall = result.invoked_recall,
    } });

    var ro = try event_log.Log.openReadOnly(allocator, io, tmp.dir, sid);
    defer ro.close();
    const entries = try ro.entriesSnapshot(allocator);
    defer allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 11), entries.len);
    try std.testing.expectEqual(.bash_call, entries[4].kind);
    try std.testing.expectEqual(.bash_result, entries[5].kind);
    try std.testing.expectEqual(.execution_result, entries[10].kind);
}

test "injected Bash call-record failure aborts codemode script before touching the fixture" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Fault = struct {
        fn write(ctx: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            for (data) |bytes| {
                if (std.mem.indexOf(u8, bytes, "\"bash_call\":") != null) return error.NoSpaceLeft;
            }
            return std.testing.io.vtable.fileWritePositional(ctx, file, header, data, splat, offset);
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.txt", .data = "untouched\n" });

    var vtable = io.vtable.*;
    vtable.fileWritePositional = Fault.write;
    const fault_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };

    var writer = try event_log.SessionWriter.open(allocator, fault_io, tmp.dir);
    defer writer.close();
    const req = try writer.append(.{ .user_request = .{ .text = "mutate" } });
    const reply = try writer.append(.{ .model_reply = .{ .model = "s", .kind = .codemode, .text = "", .request = req } });
    const exec_off = try writer.append(.{ .execution = .{ .reply = reply } });

    var cancelled = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.EventLogWriteFailed, execute(allocator, io, "bash('echo dirty > fixture.txt'); return 'done';", .{
        .workspace = tmp.dir,
        .journal = &writer,
        .execution_offset = exec_off,
        .cancelled = &cancelled,
    }));

    const fixture = try tmp.dir.readFileAlloc(io, "fixture.txt", allocator, .limited(64));
    defer allocator.free(fixture);
    try std.testing.expectEqualStrings("untouched\n", fixture);
}

test "codemode enforces sandbox isolation, supports recall(), validates arguments, and cancels infinite JS loops" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expect(try extractCodemodeCode(allocator, "{\"code\":\"return 1;\",\"extra\":true}") == null);
    try std.testing.expect(try extractCodemodeCode(allocator, "{\"code\":\"   \"}") == null);
    try std.testing.expect(try extractCodemodeCode(allocator, "{}") == null);
    const valid = (try extractCodemodeCode(allocator, "{\"code\":\"return 42;\"}")).?;
    defer allocator.free(valid);
    try std.testing.expectEqualStrings("return 42;", valid);

    var writer = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer writer.close();
    const req = try writer.append(.{ .user_request = .{ .text = "Remember UNIQUE_RECALL_NEEDLE_77" } });
    const reply = try writer.append(.{ .model_reply = .{ .model = "s", .kind = .codemode, .text = "", .request = req } });
    const exec_off = try writer.append(.{ .execution = .{ .reply = reply } });

    var never_cancelled = std.atomic.Value(bool).init(false);
    const res = try execute(
        allocator,
        io,
        "const hits = recall('UNIQUE_RECALL_NEEDLE_77', 3); return { count: hits.length, text: hits[0].text, hasRequire: typeof require !== 'undefined', hasFetch: typeof fetch !== 'undefined' };",
        .{
            .workspace = tmp.dir,
            .journal = &writer,
            .execution_offset = exec_off,
            .cancelled = &never_cancelled,
        },
    );
    defer res.deinit(allocator);
    try std.testing.expect(!res.failed);
    try std.testing.expect(res.invoked_recall);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.value, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("count").?.integer);
    try std.testing.expect(!parsed.value.object.get("hasRequire").?.bool);
    try std.testing.expect(!parsed.value.object.get("hasFetch").?.bool);

    var cancelled = std.atomic.Value(bool).init(false);
    const Canceller = struct {
        io: std.Io,
        flag: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.io.sleep(.fromMilliseconds(40), .awake) catch {};
            self.flag.store(true, .release);
        }
    };
    const t = try std.Thread.spawn(.{}, Canceller.run, .{Canceller{ .io = io, .flag = &cancelled }});
    defer t.join();

    try std.testing.expectError(error.Cancelled, execute(allocator, io, "while (true) {}", .{
        .workspace = tmp.dir,
        .cancelled = &cancelled,
    }));
}

test "codemode script discovers, describes, calls, and filters MCP tools while persisting linked mcp_call and mcp_result records" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const mcp_config = @import("../mcp/config.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "fake_mcp.py", .data = mcp_manager.fake_stdio_server_py });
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

    const loaded = try mcp_config.load(allocator, io, null, dir_path);
    var mgr = try mcp_manager.Manager.init(allocator, io, loaded, cache_path, &host_env, tmp.dir);
    defer mgr.deinit();

    var journal = try event_log.SessionWriter.open(allocator, io, tmp.dir);
    defer journal.close();
    const req = try journal.append(.{ .user_request = .{ .text = "call mcp" } });
    const rep = try journal.append(.{ .model_reply = .{ .model = "stub", .kind = .codemode, .text = "mcp", .request = req } });
    const exec_off = try journal.append(.{ .execution = .{ .reply = rep } });

    var never_cancel = std.atomic.Value(bool).init(false);
    const js =
        \\const srvs = mcp.servers();
        \\const spec = mcp.describe("demo", "echo");
        \\const found = mcp.search("echo", { server: "demo" });
        \\const res = mcp.call("demo", found[0].tool, { msg: "from_js" });
        \\return {
        \\  servers: srvs.map(s => s.name),
        \\  required: spec.inputSchema.required,
        \\  echoed: res.structuredContent.echoed,
        \\  ok: res.ok
        \\};
    ;

    const result = try execute(allocator, io, js, .{
        .workspace = tmp.dir,
        .journal = &journal,
        .execution_offset = exec_off,
        .call_id = "call_mcp_1",
        .cancelled = &never_cancel,
        .mcp = &mgr,
    });
    defer result.deinit(allocator);

    try std.testing.expect(!result.failed);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.value, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("demo", parsed.value.object.get("servers").?.array.items[0].string);
    try std.testing.expectEqualStrings("msg", parsed.value.object.get("required").?.array.items[0].string);
    try std.testing.expectEqualStrings("ok:from_js", parsed.value.object.get("echoed").?.string);
    try std.testing.expect(parsed.value.object.get("ok").?.bool);

    const entries = try journal.entriesSnapshot(allocator);
    defer allocator.free(entries);
    var saw_call = false;
    var saw_result = false;
    for (entries) |e| {
        if (e.kind == .mcp_call) saw_call = true;
        if (e.kind == .mcp_result) saw_result = true;
    }
    try std.testing.expect(saw_call and saw_result);
}
