const image = @import("../image.zig");
const std = @import("std");
const acp_client = @import("client.zig");
const acp_protocol = @import("protocol.zig");
const chat_mod = @import("../agent/chat.zig");
const codemode_mod = @import("../agent/codemode.zig");
const event_log = @import("../journal/event_log.zig");
const provider_mod = @import("../providers/provider.zig");
const tools_mod = @import("../agent/tools.zig");

const ChatResponse = provider_mod.ChatResponse;
const OwnedMessage = chat_mod.OwnedMessage;
const TurnError = chat_mod.TurnError;
const max_parking_nudges = chat_mod.max_parking_nudges;

const max_inline_mirrored_bytes: usize = 32 * 1024;
const max_handoff_turns: usize = 10;
const max_handoff_entry_bytes: usize = 2000;

pub const TrackedAcpTool = struct {
    id: []u8,
    name: []u8,
    kind: []u8,
    title: []u8,
    command: []u8,
    output: []u8,
    is_bash: bool,
    failed: bool = false,
    started_at_ms: i64,
    elapsed_ms: u64 = 0,
    finished: bool = false,

    pub fn deinit(self: TrackedAcpTool, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.kind);
        allocator.free(self.title);
        allocator.free(self.command);
        allocator.free(self.output);
    }
};

pub fn run(turn: anytype, acp: *acp_client.AcpClient, model_calls: *usize) TurnError!ChatResponse {
    const Turn = @TypeOf(turn.*);
    const Tracker = AcpTurnTracker(Turn);
    if (turn.cancelled.load(.acquire)) return error.Cancelled;
    var parking_lot = tools_mod.ParkingLot{};
    defer parking_lot.deinit(turn.allocator);
    var parking_nudges: usize = 0;
    var retried_unsent = false;

    const replay_history = acp.backend == .agy;
    var synced_history_count: usize = turn.messages.len;
    var current_images: []const image.Attachment = &.{};
    var current_prompt = if (turn.has_initial_user) blk: {
        if (turn.messages.len == 0) return error.InvalidResponse;
        const prior = turn.messages[0 .. turn.messages.len - 1];
        const text = turn.messages[prior.len].contentSlice();
        current_images = turn.messages[prior.len].images();
        break :blk try buildAcpPromptText(turn.allocator, prior, if (replay_history) acp.last_synced_history_len else prior.len, text, true);
    } else blk: {
        const initial = (try turn.nextAcpInput()) orelse return error.Cancelled;
        defer initial.deinit(turn.allocator);
        if (initial.is_user) {
            current_images = try turn.recordAcpUserMessage(initial.text, initial.images);
            synced_history_count += 1;
        }
        break :blk try buildAcpPromptText(turn.allocator, turn.messages, if (replay_history) acp.last_synced_history_len else turn.messages.len, initial.text, initial.is_user);
    };
    defer turn.allocator.free(current_prompt);

    while (true) {
        if (turn.cancelled.load(.acquire)) return error.Cancelled;

        var tracker = Tracker{
            .turn = turn,
            .parking_lot = &parking_lot,
            .synced_history_count = &synced_history_count,
            .collect_prose = turn.collect_acp_prose and acp.backend != .agy,
        };
        defer tracker.deinit();

        _ = turn.beginModelCall(model_calls);
        turn.acp_report_segment_committed = false;
        const fresh_handoff = turn.hasFreshOrdinaryHandoffSubmission();

        const outcome = acp.promptWithImages(turn.allocator, current_prompt, current_images, &turn.cancelled, .{
            .ctx = &tracker,
            .beforePromptWrite = Tracker.beforePromptWrite,
            .onPromptWriteProgress = Tracker.onPromptWriteProgress,
            .onPromptSent = Tracker.onPromptSent,
            .onReasoningDelta = Tracker.onReasoningDelta,
            .onMessageDelta = Tracker.onMessageDelta,
            .onToolUpdate = Tracker.onToolUpdate,
            .onNestedToolStarted = Tracker.onNestedToolStarted,
            .onNestedToolFinished = Tracker.onNestedToolFinished,
            .onDelegationQueued = Tracker.onDelegationQueued,
            .pollSteerMessage = Tracker.pollSteerMessage,
        }) catch |err| {
            if (tracker.fence_failed) return error.EventLogWriteFailed;
            if (tracker.prompt_write_state == .not_entered or tracker.prompt_write_state == .zero_bytes) {
                if (tracker.prompt_write_state == .zero_bytes) turn.setAcpPromptFence(false) catch return error.EventLogWriteFailed;
                if (fresh_handoff and !retried_unsent and
                    (err == error.SpawnFailed or err == error.ServerExited or err == error.Timeout or err == error.WriteFailed))
                {
                    retried_unsent = true;
                    continue;
                }
                if (fresh_handoff and retried_unsent) {
                    turn.last_error_detail.set("ACP handback prompt was not sent; the one automatic retry was exhausted. The result remains in Work.");
                }
            } else if (fresh_handoff and
                (err == error.ServerExited or err == error.WriteFailed))
            {
                turn.last_error_detail.set("ACP may have received the handback prompt; it will not be sent again automatically. The result remains in Work.");
            }
            return switch (err) {
                error.Cancelled => error.Cancelled,
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidResponse => error.InvalidResponse,
                error.SpawnFailed, error.WriteFailed, error.ServerExited, error.Timeout, error.InvalidModel, error.InvalidEffort, error.WorkerCapabilityUnavailable, error.RpcError => error.Unavailable,
            };
        };
        defer outcome.deinit(turn.allocator);

        if (turn.cancelled.load(.acquire) or std.mem.eql(u8, outcome.stop_reason, "cancelled")) return error.Cancelled;

        const display_text = if (tracker.flushed_any_prose)
            tracker.segment_text.items
        else
            outcome.text;
        const lot_non_empty = parking_lot.count() > 0;
        const next_input = while (true) {
            if (try turn.nextAcpInput()) |input| break input;
            if (lot_non_empty or turn.tryBeginCloseIfInboxEmpty()) break null;
        };
        defer if (next_input) |input| input.deinit(turn.allocator);
        const is_final = next_input == null and !lot_non_empty;
        const journal_response = ChatResponse{
            .model = outcome.model,
            .text = outcome.text,
            .reasoning = outcome.reasoning,
            .usage = outcome.usage orelse .{},
        };
        const replay_text = if (turn.acp_report_segment_committed) display_text else null;
        const reply_off = try turn.recordReplyWithDisplay(journal_response, display_text, replay_text, outcome.elapsed_ms, outcome.ttft_ms, is_final);
        if (tracker.tools.items.len > 0) {
            if (turn.journal) |writer| {
                if (reply_off) |r_off| {
                    try mirrorAcpToolsToJournal(turn.allocator, turn.io, writer, r_off, tracker.tools.items, outcome.elapsed_ms);
                }
            }
        }

        if (is_final) {
            try turn.noteReadyReports(display_text);
            acp.last_synced_history_len = synced_history_count + 1;
            if (tracker.collect_prose and tracker.flushed_any_prose) {
                try tracker.collectSegment();
                return buildFinalAcpResponse(turn.allocator, outcome, tracker.collected_prose.items, tracker.had_tool_calls);
            }
            return buildFinalAcpResponse(turn.allocator, outcome, display_text, tracker.had_tool_calls);
        }

        try turn.flushInterimReasoning(if (tracker.had_tool_calls) null else outcome.reasoning);
        try turn.flushCompletedInterimProse(display_text, false);

        if (std.mem.trim(u8, outcome.text, " \t\r\n").len > 0) {
            const assistant_content = try turn.allocator.dupe(u8, outcome.text);
            const assistant_msg = try OwnedMessage.create(turn.allocator, .assistant, assistant_content, &.{}, null, null);
            errdefer assistant_msg.deinit(turn.allocator);
            try turn.produced_messages.append(turn.allocator, assistant_msg);
            synced_history_count += 1;
        }

        current_images = &.{};
        const next_prompt = if (next_input) |input| blk: {
            parking_nudges = 0;
            if (input.is_user) {
                current_images = try turn.recordAcpUserMessage(input.text, input.images);
                synced_history_count += 1;
            }
            break :blk try turn.allocator.dupe(u8, input.text);
        } else blk: {
            parking_nudges += 1;
            if (parking_nudges > max_parking_nudges) break;
            break :blk try parking_lot.formatUnfinishedPrompt(turn.allocator);
        };
        acp.last_synced_history_len = synced_history_count;
        turn.allocator.free(current_prompt);
        current_prompt = next_prompt;
        retried_unsent = false;
    }

    acp.last_synced_history_len = synced_history_count + 1;
    return turn.makeParkingLimitResponse(acp.modelName());
}

fn buildFinalAcpResponse(
    allocator: std.mem.Allocator,
    outcome: acp_client.PromptOutcome,
    display_text: []const u8,
    had_tool_calls: bool,
) error{OutOfMemory}!ChatResponse {
    const model_copy = try allocator.dupe(u8, outcome.model);
    errdefer allocator.free(model_copy);
    const text_copy = try allocator.dupe(u8, display_text);
    errdefer allocator.free(text_copy);
    const reasoning_copy: ?[]u8 = if (had_tool_calls)
        null
    else if (outcome.reasoning) |r|
        try allocator.dupe(u8, r)
    else
        null;
    return .{
        .model = model_copy,
        .text = text_copy,
        .reasoning = reasoning_copy,
        .usage = outcome.usage orelse .{},
    };
}

fn AcpTurnTracker(comptime Turn: type) type {
    return struct {
        const Self = @This();

        turn: *Turn,
        parking_lot: *tools_mod.ParkingLot,
        synced_history_count: *usize,
        segment_text: std.ArrayList(u8) = .empty,
        collect_prose: bool = false,
        collected_prose: std.ArrayList(u8) = .empty,
        had_tool_calls: bool = false,
        prompt_write_state: enum { not_entered, zero_bytes, possibly_sent } = .not_entered,
        fence_failed: bool = false,
        flushed_any_prose: bool = false,
        tools: std.ArrayList(TrackedAcpTool) = .empty,

        fn deinit(self: *Self) void {
            self.segment_text.deinit(self.turn.allocator);
            self.collected_prose.deinit(self.turn.allocator);
            for (self.tools.items) |t| t.deinit(self.turn.allocator);
            self.tools.deinit(self.turn.allocator);
        }

        fn pollSteerMessage(ctx: *anyopaque, out_allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const user = (self.turn.popInbox(true) orelse return null).user;
            defer user.deinit(self.turn.allocator);

            const out_copy = try out_allocator.dupe(u8, user.text);
            errdefer out_allocator.free(out_copy);
            _ = try self.turn.recordAcpUserMessage(user.text, &.{});
            self.synced_history_count.* += 1;
            return out_copy;
        }

        fn beforePromptWrite(ctx: *anyopaque) error{ OutOfMemory, WriteFailed }!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.turn.setAcpPromptFence(true) catch |err| {
                self.fence_failed = true;
                return if (err == error.OutOfMemory) error.OutOfMemory else error.WriteFailed;
            };
            self.prompt_write_state = .possibly_sent;
        }

        fn onPromptWriteProgress(ctx: *anyopaque, written: usize) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.prompt_write_state = if (written == 0) .zero_bytes else .possibly_sent;
        }

        fn onPromptSent(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.turn.markHandoffsSubmitted();
            self.turn.publishHandoffNotices();
        }

        fn onReasoningDelta(ctx: *anyopaque, chunk: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            _ = Turn.onReasoningDelta(self.turn, chunk);
        }

        fn onMessageDelta(ctx: *anyopaque, chunk: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.segment_text.appendSlice(self.turn.allocator, chunk) catch {};
            self.turn.onAcpMessageDelta(chunk);
        }

        fn onNestedToolStarted(ctx: *anyopaque, card: tools_mod.ToolCard) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            Turn.onNestedToolStarted(self.turn, card);
        }

        fn onNestedToolFinished(ctx: *anyopaque, card: tools_mod.ToolCard) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            Turn.onNestedToolFinished(self.turn, card);
        }

        fn onDelegationQueued(ctx: *anyopaque, queued: codemode_mod.DelegationQueued) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            Turn.onDelegationQueued(self.turn, queued);
        }

        fn onToolUpdate(ctx: *anyopaque, _: bool, ev: acp_protocol.ToolEvent) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const allocator = self.turn.allocator;
            const now_ms = std.Io.Clock.awake.now(self.turn.io).toMilliseconds();

            const idx = self.findToolIndex(ev.tool_call_id) orelse
                (self.registerToolCall(ev, now_ms) orelse return);

            const tool = &self.tools.items[idx];
            if (ev.name.len > 0 and (tool.name.len == 0 or std.mem.eql(u8, tool.name, "call_mcp_tool"))) {
                replaceOwnedSlice(allocator, &tool.name, ev.name);
            }
            if (ev.kind.len > 0 and (tool.kind.len == 0 or std.mem.eql(u8, tool.kind, "mcp"))) {
                replaceOwnedSlice(allocator, &tool.kind, ev.kind);
            }
            tool.is_bash = isAcpBashTool(tool.kind, tool.name);
            if (ev.title.len > 0) replaceOwnedSlice(allocator, &tool.title, ev.title);
            if (ev.command.len > 0) replaceOwnedSlice(allocator, &tool.command, ev.command);
            if (ev.output.len > 0) replaceOwnedSlice(allocator, &tool.output, ev.output);

            if (ev.status.isTerminal() and !tool.finished) {
                self.finishToolCall(tool, ev.status == .failed, now_ms);
            }
        }

        fn collectSegment(self: *Self) error{OutOfMemory}!void {
            const segment = std.mem.trim(u8, self.segment_text.items, " \t\r\n");
            if (segment.len == 0) return;
            if (self.collected_prose.items.len > 0) try self.collected_prose.appendSlice(self.turn.allocator, "\n\n");
            try self.collected_prose.appendSlice(self.turn.allocator, segment);
        }

        fn findToolIndex(self: *const Self, tool_call_id: []const u8) ?usize {
            for (self.tools.items, 0..) |item, i| {
                if (std.mem.eql(u8, item.id, tool_call_id)) return i;
            }
            return null;
        }

        fn registerToolCall(self: *Self, ev: acp_protocol.ToolEvent, now_ms: i64) ?usize {
            const allocator = self.turn.allocator;
            self.had_tool_calls = true;
            self.turn.flushInterimReasoning(null) catch {};
            if (std.mem.trim(u8, self.segment_text.items, " \t\r\n").len > 0) {
                if (self.collect_prose) self.collectSegment() catch {};
                if (self.turn.flushCompletedInterimProse(self.segment_text.items, true)) |_| {
                    self.flushed_any_prose = true;
                    self.segment_text.clearRetainingCapacity();
                } else |_| {}
            } else {
                self.segment_text.clearRetainingCapacity();
            }
            self.turn.resetStreamBuffer();

            const id_copy = allocator.dupe(u8, ev.tool_call_id) catch return null;
            errdefer allocator.free(id_copy);
            const name_copy = allocator.dupe(u8, ev.name) catch return null;
            errdefer allocator.free(name_copy);
            const kind_copy = allocator.dupe(u8, ev.kind) catch return null;
            errdefer allocator.free(kind_copy);
            const title_copy = allocator.dupe(u8, ev.title) catch return null;
            errdefer allocator.free(title_copy);
            const cmd_copy = allocator.dupe(u8, ev.command) catch return null;
            errdefer allocator.free(cmd_copy);
            const out_copy = allocator.dupe(u8, ev.output) catch return null;
            errdefer allocator.free(out_copy);

            self.tools.append(allocator, .{
                .id = id_copy,
                .name = name_copy,
                .kind = kind_copy,
                .title = title_copy,
                .command = cmd_copy,
                .output = out_copy,
                .is_bash = isAcpBashTool(ev.kind, ev.name),
                .started_at_ms = now_ms,
            }) catch return null;

            const idx = self.tools.items.len - 1;
            if (buildAcpToolCard(allocator, self.tools.items[idx], .running)) |card| {
                _ = self.turn.pushUiUpdate(.{ .tool_started = card });
            } else |_| {}
            return idx;
        }

        fn finishToolCall(self: *Self, tool: *TrackedAcpTool, failed: bool, now_ms: i64) void {
            const allocator = self.turn.allocator;
            tool.finished = true;
            tool.failed = failed;
            tool.elapsed_ms = if (now_ms > tool.started_at_ms) @intCast(now_ms - tool.started_at_ms) else 0;
            if (!tool.failed and (std.mem.eql(u8, tool.name, "simplex.park") or std.mem.eql(u8, tool.name, "park"))) {
                if (syncParkingLotFromParkOutput(allocator, self.parking_lot, tool.output)) {
                    self.turn.setModelParkedCount(self.parking_lot.count());
                }
            }
            const state: @FieldType(tools_mod.ToolCard, "state") = if (tool.failed) .failed else .success;
            if (buildAcpToolCard(allocator, tool.*, state)) |card| {
                _ = self.turn.pushUiUpdate(.{ .tool_finished = card });
            } else |_| {}
        }
    };
}

fn replaceOwnedSlice(allocator: std.mem.Allocator, slot: *[]u8, value: []const u8) void {
    if (allocator.dupe(u8, value)) |copy| {
        allocator.free(slot.*);
        slot.* = copy;
    } else |_| {}
}

pub fn syncParkingLotFromParkOutput(
    allocator: std.mem.Allocator,
    lot: *tools_mod.ParkingLot,
    raw_output: []const u8,
) bool {
    const trimmed = std.mem.trim(u8, raw_output, " \t\r\n");
    if (trimmed.len == 0) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return false;
    defer parsed.deinit();
    return applyParkJsonValue(allocator, lot, parsed.value, 0);
}

fn applyParkJsonValue(
    allocator: std.mem.Allocator,
    lot: *tools_mod.ParkingLot,
    val: std.json.Value,
    depth: u8,
) bool {
    if (depth > 3) return false;
    switch (val) {
        .string => |s| {
            const inner = std.json.parseFromSlice(std.json.Value, allocator, s, .{}) catch return false;
            defer inner.deinit();
            return applyParkJsonValue(allocator, lot, inner.value, depth + 1);
        },
        .object => |obj| {
            if (obj.get("items")) |items_val| {
                if (items_val == .array) {
                    _ = lot.clearAll(allocator);
                    var max_id: usize = 0;
                    for (items_val.array.items) |item| {
                        if (item != .object) continue;
                        const msg_v = item.object.get("message") orelse continue;
                        if (msg_v != .string) continue;
                        const id_usize: usize = if (item.object.get("id")) |id_v|
                            if (id_v == .integer and id_v.integer > 0) @intCast(id_v.integer) else lot.next_id
                        else
                            lot.next_id;
                        const duped = allocator.dupe(u8, msg_v.string) catch return false;
                        lot.items.append(allocator, .{ .id = id_usize, .message = duped }) catch {
                            allocator.free(duped);
                            return false;
                        };
                        if (id_usize > max_id) max_id = id_usize;
                    }
                    if (max_id >= lot.next_id) lot.next_id = max_id + 1;
                    return true;
                }
            }
            inline for (.{ "text", "result", "output" }) |key| {
                if (obj.get(key)) |nested| {
                    if (applyParkJsonValue(allocator, lot, nested, depth + 1)) return true;
                }
            }
            if (obj.get("content")) |content_val| {
                if (content_val == .array) {
                    for (content_val.array.items) |entry| {
                        if (applyParkJsonValue(allocator, lot, entry, depth + 1)) return true;
                    }
                }
            }
            return false;
        },
        else => return false,
    }
}

pub fn isAcpBashTool(kind: []const u8, name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(kind, "mcp") or
        std.ascii.eqlIgnoreCase(name, "call_mcp_tool") or
        std.mem.indexOfAny(u8, name, ".:") != null)
    {
        return false;
    }
    return std.ascii.eqlIgnoreCase(kind, "execute") or
        std.ascii.eqlIgnoreCase(name, "run_command") or
        std.ascii.eqlIgnoreCase(name, "bash") or
        std.ascii.eqlIgnoreCase(name, "terminal");
}

fn acpCardToolName(tool: TrackedAcpTool) []const u8 {
    if (tool.is_bash) return "bash";
    if (std.mem.eql(u8, tool.name, "simplex.codemode") or std.mem.eql(u8, tool.name, "codemode")) {
        return "codemode";
    }
    if (std.mem.eql(u8, tool.name, "simplex.park") or std.mem.eql(u8, tool.name, "park")) {
        return "park";
    }
    if (std.mem.startsWith(u8, tool.name, "simplex.recall_") or std.mem.eql(u8, tool.name, "recall")) {
        return "recall";
    }
    return "mcp";
}

fn stripSimplexDisplayPrefix(raw: []const u8) []const u8 {
    if (raw.len > "simplex.".len and std.ascii.startsWithIgnoreCase(raw, "simplex.")) {
        return raw["simplex.".len..];
    }
    if (raw.len > "simplex:".len and std.ascii.startsWithIgnoreCase(raw, "simplex:")) {
        return raw["simplex:".len..];
    }
    return raw;
}

pub fn buildAcpToolCard(allocator: std.mem.Allocator, tool: TrackedAcpTool, state: @FieldType(tools_mod.ToolCard, "state")) error{OutOfMemory}!tools_mod.ToolCard {
    const tname = try allocator.dupe(u8, acpCardToolName(tool));
    errdefer allocator.free(tname);
    const reason_raw = if (tool.title.len > 0)
        tool.title
    else if (tool.name.len > 0)
        tool.name
    else
        tool.command;
    const reasoning = try allocator.dupe(u8, stripSimplexDisplayPrefix(reason_raw));
    errdefer allocator.free(reasoning);
    const cmd_raw = if (tool.command.len > 0)
        tool.command
    else if (tool.title.len > 0)
        tool.title
    else
        tool.name;
    const command = try allocator.dupe(u8, stripSimplexDisplayPrefix(cmd_raw));
    errdefer allocator.free(command);
    const output = try allocator.dupe(u8, if (state == .running) "" else tool.output);
    return .{
        .tool_name = tname,
        .reasoning = reasoning,
        .command = command,
        .output = output,
        .state = state,
        .exit_code = if (tool.is_bash and state != .running) (if (tool.failed) @as(i32, 1) else @as(i32, 0)) else null,
        .started_at_ms = tool.started_at_ms,
        .elapsed_ms = tool.elapsed_ms,
    };
}

pub fn buildAcpPromptText(
    allocator: std.mem.Allocator,
    prior: []const OwnedMessage,
    last_synced_len: usize,
    prompt: []const u8,
    is_user: bool,
) error{OutOfMemory}![]u8 {
    if (last_synced_len >= prior.len) return allocator.dupe(u8, prompt);

    var unsynced: std.ArrayList(usize) = .empty;
    defer unsynced.deinit(allocator);
    for (last_synced_len..prior.len) |idx| {
        const msg = prior[idx];
        if (msg.role != .user and msg.role != .assistant) continue;
        if (std.mem.trim(u8, msg.contentSlice(), " \t\r\n").len == 0) continue;
        try unsynced.append(allocator, idx);
    }
    if (unsynced.items.len == 0) return allocator.dupe(u8, prompt);

    const start_pos = if (unsynced.items.len > max_handoff_turns) unsynced.items.len - max_handoff_turns else 0;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "[Context from earlier turns in this Simplex session:]\n");
    for (unsynced.items[start_pos..]) |idx| {
        const msg = prior[idx];
        const role_label = if (msg.role == .user) "User" else "Assistant";
        const body = msg.contentSlice();
        const capped = body[0..@min(body.len, max_handoff_entry_bytes)];
        try out.print(allocator, "{s}: {s}\n", .{ role_label, capped });
    }
    try out.appendSlice(allocator, if (is_user) "\n[Current user message:]\n" else "\n[Background delegation handoff:]\n");
    try out.appendSlice(allocator, prompt);
    return out.toOwnedSlice(allocator);
}

fn splitAcpToolName(raw: []const u8) struct { server: []const u8, tool: []const u8 } {
    if (std.mem.indexOfAny(u8, raw, ".:")) |sep| {
        const left = raw[0..sep];
        const right = raw[sep + 1 ..];
        if (left.len > 0 and right.len > 0) return .{ .server = left, .tool = right };
    }
    return .{ .server = "agy", .tool = if (raw.len > 0) raw else "tool" };
}

pub fn mirrorAcpToolsToJournal(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *event_log.SessionWriter,
    reply_off: event_log.Offset,
    tools: []const TrackedAcpTool,
    total_elapsed_ms: u64,
) TurnError!void {
    const exec_off = try writer.append(.{ .execution = .{ .reply = reply_off } });
    var bash_count: usize = 0;
    var any_failed = false;

    for (tools) |tool| {
        if (tool.failed) any_failed = true;
        var blob_path: ?[]u8 = null;
        defer if (blob_path) |p| allocator.free(p);
        var inline_out: []const u8 = tool.output;
        if (tool.output.len > max_inline_mirrored_bytes) {
            blob_path = event_log.writeBlob(allocator, io, writer.workspace, tool.output) catch null;
            if (blob_path != null) {
                inline_out = tool.output[0..max_inline_mirrored_bytes];
            }
        }

        if (tool.is_bash) {
            bash_count += 1;
            const cmd_text = if (tool.command.len > 0) tool.command else tool.title;
            const call_off = try writer.append(.{ .bash_call = .{
                .execution = exec_off,
                .command = cmd_text,
                .call_id = tool.id,
                .reasoning = if (tool.title.len > 0) tool.title else null,
            } });
            _ = try writer.append(.{ .bash_result = .{
                .call = call_off,
                .exit_code = if (tool.failed) 1 else 0,
                .stdout = inline_out,
                .stderr = "",
                .stdout_bytes = tool.output.len,
                .stdout_blob = blob_path,
                .stdout_truncated = blob_path != null,
                .elapsed_ms = tool.elapsed_ms,
            } });
        } else {
            const parts = splitAcpToolName(tool.name);
            const args_json = if (tool.command.len > 0)
                try std.json.Stringify.valueAlloc(allocator, .{ .input = tool.command }, .{})
            else
                try allocator.dupe(u8, "{}");
            defer allocator.free(args_json);
            const call_off = try writer.append(.{ .mcp_call = .{
                .execution = exec_off,
                .server = parts.server,
                .tool = parts.tool,
                .arguments_json = args_json,
                .call_id = tool.id,
            } });
            _ = try writer.append(.{ .mcp_result = .{
                .call = call_off,
                .ok = !tool.failed,
                .is_error = tool.failed,
                .failure_kind = if (tool.failed) .tool_error else null,
                .text = inline_out,
                .text_bytes = tool.output.len,
                .text_blob = blob_path,
                .text_truncated = blob_path != null,
                .elapsed_ms = tool.elapsed_ms,
            } });
        }
    }

    _ = try writer.append(.{ .execution_result = .{
        .execution = exec_off,
        .value = "acp",
        .failed = any_failed,
        .elapsed_ms = total_elapsed_ms,
        .bash_calls = bash_count,
    } });
}

test "ACP call_mcp_tool maps simplex codemode and recall to native tool cards and journal mcp_call records" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(!isAcpBashTool("execute", "call_mcp_tool"));
    try std.testing.expect(!isAcpBashTool("mcp", "simplex.codemode"));
    try std.testing.expect(isAcpBashTool("execute", "run_command"));

    const cm_card = try buildAcpToolCard(allocator, .{
        .id = @constCast("tc1"),
        .name = @constCast("simplex.codemode"),
        .kind = @constCast("mcp"),
        .title = @constCast("Inspect git head"),
        .command = @constCast("return bash('git rev-parse HEAD').stdout;"),
        .output = @constCast("abc123"),
        .is_bash = false,
        .started_at_ms = 0,
        .elapsed_ms = 42,
    }, .success);
    defer cm_card.deinit(allocator);
    try std.testing.expectEqualStrings("codemode", cm_card.tool_name);
    const cm_summary = try cm_card.plainSummary(allocator);
    defer allocator.free(cm_summary);
    try std.testing.expect(std.mem.startsWith(u8, cm_summary, "λ Inspect git head"));

    const rc_card = try buildAcpToolCard(allocator, .{
        .id = @constCast("tc2"),
        .name = @constCast("simplex.recall_search"),
        .kind = @constCast("mcp"),
        .title = @constCast("recall \"ECONNRESET\""),
        .command = @constCast("{\"query\":\"ECONNRESET\"}"),
        .output = @constCast("[]"),
        .is_bash = false,
        .started_at_ms = 0,
        .elapsed_ms = 12,
    }, .success);
    defer rc_card.deinit(allocator);
    try std.testing.expectEqualStrings("recall", rc_card.tool_name);
    const rc_summary = try rc_card.plainSummary(allocator);
    defer allocator.free(rc_summary);
    try std.testing.expect(std.mem.startsWith(u8, rc_summary, "? recall \"ECONNRESET\""));

    const rt_card = try buildAcpToolCard(allocator, .{
        .id = @constCast("tc3"),
        .name = @constCast("simplex.recall_read_turn"),
        .kind = @constCast("mcp"),
        .title = @constCast("simplex.recall_read_turn"),
        .command = @constCast("simplex.recall_read_turn"),
        .output = @constCast("[]"),
        .is_bash = false,
        .started_at_ms = 0,
        .elapsed_ms = 35,
    }, .success);
    defer rt_card.deinit(allocator);
    try std.testing.expectEqualStrings("recall", rt_card.tool_name);
    try std.testing.expectEqualStrings("recall_read_turn", rt_card.reasoning);
    try std.testing.expectEqualStrings("recall_read_turn", rt_card.command);
    const rt_summary = try rt_card.plainSummary(allocator);
    defer allocator.free(rt_summary);
    try std.testing.expect(std.mem.startsWith(u8, rt_summary, "? recall_read_turn"));
    try std.testing.expect(std.mem.indexOf(u8, rt_summary, "simplex.") == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "agy",
        .model = "gemini-4-neon",
    });
    defer writer.close();
    const req_off = try writer.append(.{ .user_request = .{ .text = "check status" } });
    const rep_off = try writer.append(.{ .model_reply = .{
        .model = "gemini-4-neon",
        .provider = "agy",
        .kind = .answer,
        .text = "done",
        .request = req_off,
        .final = true,
    } });

    const tracked = [_]TrackedAcpTool{.{
        .id = @constCast("tc1"),
        .name = @constCast("simplex.codemode"),
        .kind = @constCast("mcp"),
        .title = @constCast("Inspect git head"),
        .command = @constCast("return bash('git rev-parse HEAD').stdout;"),
        .output = @constCast("abc123"),
        .is_bash = false,
        .started_at_ms = 0,
        .elapsed_ms = 42,
    }};
    try mirrorAcpToolsToJournal(allocator, io, &writer, rep_off, &tracked, 42);

    const offsets = try writer.log.?.offsets(allocator, writer.session);
    defer allocator.free(offsets);
    var saw_simplex_codemode = false;
    for (offsets) |off| {
        var rec = try writer.log.?.read(allocator, off);
        defer rec.deinit();
        switch (rec.value.event) {
            .mcp_call => |mc| {
                if (std.mem.eql(u8, mc.server, "simplex") and std.mem.eql(u8, mc.tool, "codemode")) {
                    saw_simplex_codemode = true;
                }
            },
            else => {},
        }
    }
    try std.testing.expect(saw_simplex_codemode);
}

test "ACP retains unflushed report prose for prompt finalization" {
    const TestTurn = struct {
        allocator: std.mem.Allocator,

        fn flushInterimReasoning(_: *@This(), _: ?[]const u8) error{OutOfMemory}!void {}
        fn flushCompletedInterimProse(_: *@This(), _: []const u8, _: bool) error{OutOfMemory}!void {
            return error.OutOfMemory;
        }
        fn resetStreamBuffer(_: *@This()) void {}
        fn pushUiUpdate(_: *@This(), update: @import("../agent/chat.zig").UiUpdate) bool {
            update.deinit(std.testing.allocator);
            return true;
        }
    };
    var turn: TestTurn = .{ .allocator = std.testing.allocator };
    var lot: tools_mod.ParkingLot = .{};
    defer lot.deinit(turn.allocator);
    var synced: usize = 0;
    var tracker: AcpTurnTracker(TestTurn) = .{ .turn = &turn, .parking_lot = &lot, .synced_history_count = &synced };
    defer tracker.deinit();
    const report = "Checks passed [[delegation:dlg_1]].";
    try tracker.segment_text.appendSlice(turn.allocator, report);
    _ = tracker.registerToolCall(.{ .tool_call_id = @constCast("tool-1"), .title = @constCast("Test tool"), .name = &.{}, .kind = &.{}, .command = &.{}, .output = &.{}, .status = .completed }, 0);
    try std.testing.expect(!tracker.flushed_any_prose);
    try std.testing.expectEqualStrings(report, tracker.segment_text.items);
}
