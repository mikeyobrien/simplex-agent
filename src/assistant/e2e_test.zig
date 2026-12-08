const std = @import("std");
const app_mod = @import("../tui/app.zig");
const chat_mod = @import("../agent/chat.zig");
const codeshape = @import("../codeshape/codeshape.zig");
const commands_mod = @import("../agent/commands.zig");
const delegation_ui = @import("../tui/delegation_ui.zig");
const provider_mod = @import("../providers/provider.zig");
const runner_mod = @import("runner.zig");
const screen_mod = @import("../tui/screen.zig");
const store_mod = @import("store.zig");
const turn_worker_mod = @import("../agent/turn_worker.zig");

const App = app_mod.App;
const AssistantRunner = runner_mod.AssistantRunner;
const Screen = screen_mod.Screen;
const Session = chat_mod.Session;
const Store = store_mod.Store;
const TurnWorker = turn_worker_mod.TurnWorker;
const Window = app_mod.Window;

test "interaction check 1: sibling trace handback delivers to diagnosis job with zero chat noise and zero needs_you" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = "Linux trace: cache_init=860ms, warm=42ms" },
        .{ .reply = "Diagnosis complete using Linux trace: cache_init dominates cold start (860ms vs 42ms)." },
    };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer scripted.deinit();

    var runner = AssistantRunner.initInMemory(allocator, io, .{
        .provider = scripted.chatProvider(),
    });
    defer runner.deinit();

    const diag = try runner.store.createJob(.{
        .id_override = "dlg_7k2",
        .title = "Diagnose cold starts",
        .goal = "Diagnose Linux cold starts once traces arrive",
        .recipient_kind = .main_thread,
    });
    defer diag.deinit(allocator);
    const claimed_diag = (try runner.store.claimNextQueued()).?;
    defer claimed_diag.deinit(allocator);
    _ = try runner.store.applyStepOutcome(claimed_diag.id, claimed_diag.rev, .{ .split = &.{.{
        .title = "Find Linux traces",
        .goal = "Capture Linux cold-start traces",
        .next_action = "Use the traces as evidence in the diagnosis.",
    }} });

    try std.testing.expect(try runner.stepOnce());

    const mid_follow_ons = try runner.store.takePendingMainFollowOns();
    defer {
        for (mid_follow_ons) |f| f.deinit(allocator);
        allocator.free(mid_follow_ons);
    }
    try std.testing.expectEqual(@as(usize, 0), mid_follow_ons.len);

    const mid_snap = try runner.store.summarySnapshot();
    defer mid_snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), mid_snap.counts.needs_you);

    try std.testing.expect(try runner.stepOnce());

    const diag_tr = (try runner.store.snapshotTranscript("dlg_7k2")).?;
    defer diag_tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.ready, diag_tr.state);
    try std.testing.expect(std.mem.indexOf(u8, diag_tr.outcome, "860ms") != null);

    const final_follow_ons = try runner.store.takePendingMainFollowOns();
    defer {
        for (final_follow_ons) |f| f.deinit(allocator);
        allocator.free(final_follow_ons);
    }
    try std.testing.expectEqual(@as(usize, 1), final_follow_ons.len);
    try std.testing.expectEqualStrings("dlg_7k2", final_follow_ons[0].id);
}

test "interaction check 2: slow background investigation never blocks inline answers, steer shows ack progression, and final summary reflects revised scope" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const SlowWorkerProvider = struct {
        started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn complete(
            ptr: *anyopaque,
            alloc: std.mem.Allocator,
            call_io: std.Io,
            request: provider_mod.ChatRequest,
        ) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const n = self.calls.fetchAdd(1, .acq_rel);
            if (n == 0) {
                self.started.store(true, .release);
                while (!self.release.load(.acquire)) {
                    call_io.sleep(.fromMilliseconds(10), .awake) catch {};
                }
                return .{
                    .model = try alloc.dupe(u8, "bg"),
                    .text = try alloc.dupe(u8, "Stale all-platform result"),
                };
            }
            var saw_narrowed = false;
            for (request.messages) |m| {
                if (std.mem.indexOf(u8, m.content, "Cold starts only") != null) saw_narrowed = true;
            }
            return .{
                .model = try alloc.dupe(u8, "bg"),
                .text = try alloc.dupe(u8, if (saw_narrowed) "Cold starts only: cache init 860ms." else "wrong scope"),
            };
        }

        const vtable = provider_mod.ChatProvider.VTable{ .complete = complete };
        fn chatProvider(self: *@This()) provider_mod.ChatProvider {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var bg_prov = SlowWorkerProvider{};
    var runner = AssistantRunner.initInMemory(allocator, io, .{
        .provider = bg_prov.chatProvider(),
        .max_workers = 1,
    });
    defer runner.deinit();

    const inv = try runner.store.createJob(.{
        .title = "Investigate startup",
        .goal = "Investigate startup across all modes",
    });
    defer inv.deinit(allocator);
    try runner.startWorkers();

    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    while (!bg_prov.started.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() - t0 > 5000) return error.TimedOut;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    const fg_steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = "Inline answer: Zig 0.17.1 is pinned in build.zig.zon." },
    };
    var fg_prov = provider_mod.ScriptedChatProvider.init(allocator, "fg", &fg_steps);
    defer fg_prov.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&runner.store);

    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    _ = app.addPendingSlice("What Zig version is pinned?");
    try std.testing.expect(try worker.start(io, &session, &app, fg_prov.chatProvider()));
    const fg_wait = std.Io.Clock.awake.now(io).toMilliseconds();
    while (worker.isBusy()) {
        _ = try worker.pollCompletion(&session, &app);
        if (std.Io.Clock.awake.now(io).toMilliseconds() - fg_wait > 3000) return error.TimedOut;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(std.mem.indexOf(u8, app.copyLatest().?, "Zig 0.17.1") != null);
    try std.testing.expect(!bg_prov.release.load(.acquire));

    const receipt = try runner.store.steer(inv.id, "Cold starts only");
    defer receipt.deinit(allocator);
    const receipt_str = try receipt.formatAlloc(allocator);
    defer allocator.free(receipt_str);
    try std.testing.expect(std.mem.indexOf(u8, receipt_str, "not yet acknowledged") != null);

    bg_prov.release.store(true, .release);

    const bg_wait = std.Io.Clock.awake.now(io).toMilliseconds();
    while (true) {
        const tr = (try runner.store.snapshotTranscript(inv.id)).?;
        defer tr.deinit(allocator);
        if (tr.state == .ready) {
            try std.testing.expectEqual(@as(u64, 1), tr.ack_rev);
            try std.testing.expectEqualStrings("Cold starts only: cache init 860ms.", tr.outcome);
            try std.testing.expect(std.mem.indexOf(u8, tr.outcome, "Stale") == null);
            break;
        }
        if (std.Io.Clock.awake.now(io).toMilliseconds() - bg_wait > 5000) return error.TimedOut;
        io.sleep(.fromMilliseconds(15), .awake) catch {};
    }
    runner.stopWorkers();
}

test "100-worker fan-out stays quiet in chat and Work inspector restores exact draft and cursor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var split_code: std.ArrayList(u8) = .empty;
    defer split_code.deinit(allocator);
    try split_code.appendSlice(allocator, "delegate.split([");
    for (0..100) |i| {
        if (i > 0) try split_code.append(allocator, ',');
        try split_code.print(allocator, "'pkg-{d}'", .{i + 1});
    }
    try split_code.appendSlice(allocator, "]);");
    const split_args = try std.json.Stringify.valueAlloc(allocator, .{ .code = split_code.items }, .{});
    defer allocator.free(split_args);
    const split_calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{
        .id = "split_1",
        .name = "codemode",
        .arguments = split_args,
    }};
    const question_calls = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{
        .id = "question_1",
        .name = "codemode",
        .arguments = "{\"code\":\"delegate.question('Confirm deployment window?');\"}",
    }};

    var steps: [103]provider_mod.ScriptedChatProvider.Step = undefined;
    steps[0] = .{ .tool_calls = .{ .tool_calls = &split_calls } };
    for (1..101) |i| steps[i] = .{ .reply = "ok" };
    steps[101] = .{ .reply = "All 100 packages verified cleanly." };
    steps[102] = .{ .tool_calls = .{ .tool_calls = &question_calls } };

    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "w", &steps);
    defer scripted.deinit();

    var runner = AssistantRunner.initInMemory(allocator, io, .{ .provider = scripted.chatProvider() });
    defer runner.deinit();

    const pkg = try runner.store.createJob(.{ .title = "Packages", .goal = "Check 100 packages" });
    defer pkg.deinit(allocator);
    try std.testing.expect(try runner.stepOnce());

    for (0..74) |_| {
        try std.testing.expect(try runner.stepOnce());
    }

    const deploy = try runner.store.createJob(.{ .title = "Deploy plan", .goal = "Check deploy window" });
    defer deploy.deinit(allocator);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&runner.store);

    const wide_win = Window{ .rows = 24, .cols = 96 };
    try app.prepareLayout(wide_win.cols);
    const wide_geom = app.frameGeometry(wide_win);
    try std.testing.expect(wide_geom.layout.work_row != null);
    const wide_work = app.rowTextInFrame(wide_geom, wide_geom.layout.work_row.?);
    try std.testing.expectEqualStrings(" Work · 1 waiting · 27 queued · Ctrl+T ›", wide_work);
    try std.testing.expect(codeshape.displayWidth(wide_work) <= wide_win.cols);

    _ = app.addPendingSlice("keep this exact draft");
    for (0..6) |_| _ = app.moveCursorLeft();
    const saved_cursor = app.composer.cursor;

    for (0..28) |_| {
        _ = try runner.stepOnce();
    }
    _ = app.refreshDelegations(1200);

    const phone_win = Window{ .rows = 20, .cols = 34 };
    app.resize(wide_win, phone_win);
    try app.prepareLayout(phone_win.cols);
    const phone_geom = app.frameGeometry(phone_win);
    try std.testing.expect(phone_geom.layout.work_row != null);
    const phone_work = app.rowTextInFrame(phone_geom, phone_geom.layout.work_row.?);
    try std.testing.expect(std.mem.indexOf(u8, phone_work, "│") == null);
    try std.testing.expect(std.mem.indexOf(u8, phone_work, "need you") != null);
    try std.testing.expect(codeshape.displayWidth(phone_work) <= phone_win.cols);

    const prompt_line = app.rowTextInFrame(phone_geom, phone_geom.layout.prompt_start_row);
    try std.testing.expect(std.mem.startsWith(u8, prompt_line, "⋔ "));
    try std.testing.expectEqualStrings("keep this exact draft", app.pendingText());
    try std.testing.expectEqual(saved_cursor, app.composer.cursor);

    try std.testing.expect(app.handleMouse(phone_win, .press, phone_geom.layout.work_row.?, 2));
    try std.testing.expect(app.hasOverlay());

    const wl_geom = app.frameGeometry(phone_win);
    var saw_deploy = false;
    for (0..phone_win.rows) |r| {
        const line = app.rowTextInFrame(wl_geom, r);
        try std.testing.expect(codeshape.displayWidth(line) <= phone_win.cols);
        if (std.mem.indexOf(u8, line, "Deploy plan") != null) saw_deploy = true;
        try std.testing.expect(std.mem.indexOf(u8, line, "Packages") == null);
    }
    try std.testing.expect(saw_deploy);
    _ = try app.handleOverlayKey(phone_win, .enter);
    try std.testing.expect(app.overlay == .transcript_peek);
    _ = try app.handleOverlayKey(phone_win, .escape);
    try std.testing.expect(app.overlay == .work_list);

    const esc_res = try app.handleOverlayKey(phone_win, .escape);
    try std.testing.expect(esc_res.dirty);
    try std.testing.expect(!app.hasOverlay());
    try std.testing.expectEqualStrings("keep this exact draft", app.pendingText());
    try std.testing.expectEqual(saved_cursor, app.composer.cursor);
}

test "transcript contract checks 1, 2, 3: repeated refs return to exact second occurrence after resize, scroll-lock holds under live events, steer preserves pending approval, and code/forged/revoked IDs never open" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const job = try store.createJob(.{
        .id_override = "dlg_7k2",
        .title = "Diagnose cold starts",
        .goal = "Find why Linux cold starts are slow. Diagnose only.",
    });
    defer job.deinit(allocator);
    for (0..10) |i| {
        var ev_buf: [64]u8 = undefined;
        const ev = try std.fmt.bufPrint(&ev_buf, "Sample {d}: cache_init=860ms vs warm=42ms", .{i + 1});
        _ = try store.appendEvent(job.id, .evidence, ev);
    }
    const c = (try store.claimNextQueued()).?;
    defer c.deinit(allocator);
    _ = try store.applyStepOutcome(c.id, c.rev, .{ .question = "Apply cache preload fix? Approval is still pending." });

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);

    try app.appendEntry(.assistant_prose, "First mention: see [[delegation:dlg_7k2]] for the initial trace.");
    for (0..6) |_| {
        try app.appendEntry(.assistant_prose, "Intermediate discussion paragraph with enough lines to separate the two occurrences across viewports.");
    }
    try app.appendEntry(.assistant_prose, "Second mention: reopen [[delegation:dlg_7k2]] to inspect the evidence.");
    try app.appendEntry(.assistant_prose, "Literal code `[[delegation:dlg_7k2]]`, path [[delegation:../secret]], and forged [[delegation:dlg_forged]].\n```text\n[[delegation:dlg_7k2]]\n```");
    for (0..6) |_| {
        try app.appendEntry(.assistant_prose, "Trailing discussion lines after the references so end-of-chat differs from the second occurrence.");
    }

    const start_win = Window{ .rows = 12, .cols = 42 };
    try app.prepareLayout(start_win.cols);

    for (app.rendered_rows.items) |row| {
        try std.testing.expect(std.mem.indexOf(u8, row.text, "\x1b]8;") == null);
    }

    var unique_anchors: [4]delegation_ui.LinkAnchor = undefined;
    var unique_len: usize = 0;
    for (app.rendered_links.items) |span| {
        const a = delegation_ui.LinkAnchor{ .entry_index = span.entry_index, .occurrence_index = span.occurrence_index };
        var seen = false;
        for (unique_anchors[0..unique_len]) |existing| {
            if (existing.eql(a)) seen = true;
        }
        if (!seen) {
            unique_anchors[unique_len] = a;
            unique_len += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), unique_len);
    try std.testing.expect(unique_anchors[0].entry_index < unique_anchors[1].entry_index);

    var saw_unavailable = false;
    var saw_literal_code = false;
    for (app.rendered_rows.items) |row| {
        if (std.mem.indexOf(u8, row.plain, "[delegation unavailable]") != null) saw_unavailable = true;
        if (std.mem.indexOf(u8, row.plain, "[[delegation:dlg_7k2]]") != null) saw_literal_code = true;
    }
    try std.testing.expect(saw_unavailable);
    try std.testing.expect(saw_literal_code);

    _ = app.addPendingSlice("unrelated composer draft");
    _ = app.moveCursorLeft();
    _ = app.moveCursorLeft();
    const saved_cursor = app.composer.cursor;

    try std.testing.expect(app.cycleFocusedLink(start_win, true));
    try std.testing.expect(app.focused_link.?.eql(unique_anchors[0]));
    try std.testing.expect(app.cycleFocusedLink(start_win, true));
    try std.testing.expect(app.focused_link.?.eql(unique_anchors[1]));

    try std.testing.expect(try app.openFocusedLink(start_win));
    try std.testing.expect(app.hasOverlay());

    const peek_win = Window{ .rows = 12, .cols = 34 };
    _ = app.frameGeometry(peek_win);

    try std.testing.expect(app.handleOverlayScroll(peek_win, -5));
    const locked_scroll = app.overlay.transcript_peek.scroll_top;
    try std.testing.expect(!app.overlay.transcript_peek.follow_bottom);

    _ = try store.appendEvent(job.id, .progress, "Live background update while user is scrolled up");
    _ = app.refreshDelegations(5000);
    _ = app.frameGeometry(peek_win);
    try std.testing.expectEqual(locked_scroll, app.overlay.transcript_peek.scroll_top);

    _ = try app.handleOverlayKey(peek_win, .{ .char = 's' });
    try std.testing.expectEqual(delegation_ui.OverlayInputMode.steer, app.overlay.transcript_peek.input_mode);
    _ = try app.handleOverlayKey(peek_win, .{ .char = 'x' });
    _ = try app.handleOverlayKey(peek_win, .escape);
    try std.testing.expectEqual(delegation_ui.OverlayInputMode.none, app.overlay.transcript_peek.input_mode);
    try std.testing.expect(app.hasOverlay());

    _ = try app.handleOverlayKey(peek_win, .{ .char = 's' });
    for ("Compare Linux launches only") |b| {
        _ = try app.handleOverlayKey(peek_win, .{ .char = b });
    }
    const send_res = try app.handleOverlayKey(peek_win, .enter);
    try std.testing.expect(send_res.mutated_store);
    try std.testing.expectEqual(delegation_ui.OverlayInputMode.none, app.overlay.transcript_peek.input_mode);
    try std.testing.expect(app.hasOverlay());

    const after_steer_tr = (try store.snapshotTranscript(job.id)).?;
    defer after_steer_tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.needs_you, after_steer_tr.state);
    try std.testing.expectEqual(@as(u64, 1), after_steer_tr.rev);
    try std.testing.expectEqual(@as(u64, 0), after_steer_tr.ack_rev);

    const resized_win = Window{ .rows = 10, .cols = 30 };
    const close_res = try app.handleOverlayKey(resized_win, .escape);
    try std.testing.expect(close_res.dirty);
    try std.testing.expect(!app.hasOverlay());

    try std.testing.expectEqualStrings("unrelated composer draft", app.pendingText());
    try std.testing.expectEqual(saved_cursor, app.composer.cursor);
    try std.testing.expect(app.focused_link.?.eql(unique_anchors[1]));

    const post_layout = app.frameGeometry(resized_win);
    var second_ref_row: ?usize = null;
    for (app.rendered_links.items) |span| {
        if (span.entry_index == unique_anchors[1].entry_index and span.occurrence_index == unique_anchors[1].occurrence_index) {
            second_ref_row = span.rendered_row;
            break;
        }
    }
    try std.testing.expect(second_ref_row != null);
    try std.testing.expect(second_ref_row.? >= post_layout.first_visible_row);
    try std.testing.expect(second_ref_row.? < post_layout.first_visible_row + post_layout.layout.history_rows);
    try std.testing.expect(post_layout.rows_below_viewport > 0);

    try std.testing.expect(try store.revokeAccess(job.id));
    try std.testing.expect(try app.openFocusedLink(resized_win));
    const unavail_geom = app.frameGeometry(resized_win);
    var saw_unavail_header = false;
    var saw_steer_btn = false;
    for (0..resized_win.rows) |r| {
        const line = app.rowTextInFrame(unavail_geom, r);
        if (std.mem.indexOf(u8, line, "unavailable") != null) saw_unavail_header = true;
        if (std.mem.indexOf(u8, line, "[Steer") != null) saw_steer_btn = true;
    }
    try std.testing.expect(saw_unavail_header);
    try std.testing.expect(!saw_steer_btn);
}

test "mouse click on wrapped narrow inline link opens transcript and Back click restores occurrence, draft, cursor, and pending annotation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var store = Store.initInMemory(allocator, io);
    defer store.deinit();

    const ref = try store.createJob(.{
        .id_override = "dlg_wrap9",
        .title = "Investigate long cold start cache initialization",
        .goal = "Check cache init",
    });
    defer ref.deinit(allocator);
    const c = (try store.claimNextQueued()).?;
    defer c.deinit(allocator);
    _ = try store.applyStepOutcome(c.id, c.rev, .{ .question = "Approve cache preload?" });

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);
    app.attachDelegationStore(&store);

    try app.appendEntry(.assistant_prose, "First reference [[delegation:dlg_wrap9]].");
    try app.appendEntry(.assistant_prose, "Annotatable note text on its own line.");
    try app.appendEntry(.assistant_prose, "Second reference right here: [[delegation:dlg_wrap9]] in narrow viewport.");

    const narrow = Window{ .rows = 14, .cols = 28 };
    try app.prepareLayout(narrow.cols);

    var note_row: ?usize = null;
    for (app.rendered_rows.items, 0..) |r, idx| {
        if (std.mem.indexOf(u8, r.plain, "Annotatable") != null) {
            note_row = idx;
            break;
        }
    }
    try std.testing.expect(note_row != null);
    const geom0 = app.frameGeometry(narrow);
    const note_screen_row = geom0.layout.first_message_row + (note_row.? - geom0.first_visible_row);
    try std.testing.expect(app.handleMouse(narrow, .press, note_screen_row, 0));
    try std.testing.expect(app.handleMouse(narrow, .drag, note_screen_row, 5));
    try std.testing.expect(app.handleMouse(narrow, .release, note_screen_row, 5));
    _ = app.addPendingSlice("keep note");
    try std.testing.expect(try app.pinSelectionNote());
    try std.testing.expectEqual(@as(usize, 1), app.pendingAnnotationCount());

    _ = app.addPendingSlice("my pending draft");
    _ = app.moveCursorLeft();
    const saved_cursor = app.composer.cursor;

    try app.prepareLayout(narrow.cols);
    const geom1 = app.frameGeometry(narrow);
    var second_span: ?delegation_ui.RenderedLinkSpan = null;
    for (app.rendered_links.items) |span| {
        if (span.entry_index == 2) {
            second_span = span;
        }
    }
    try std.testing.expect(second_span != null);
    const click_screen_row = geom1.layout.first_message_row + (second_span.?.rendered_row - geom1.first_visible_row);
    try std.testing.expect(app.handleMouse(narrow, .press, click_screen_row, second_span.?.start_col));
    try std.testing.expect(app.hasOverlay());
    try std.testing.expect(app.overlay == .transcript_peek);

    try std.testing.expect(app.handleMouse(narrow, .press, 0, 2));
    try std.testing.expect(!app.hasOverlay());
    try std.testing.expectEqualStrings("my pending draft", app.pendingText());
    try std.testing.expectEqual(saved_cursor, app.composer.cursor);
    try std.testing.expectEqual(@as(usize, 1), app.pendingAnnotationCount());

    const post_tr = (try store.snapshotTranscript(ref.id)).?;
    defer post_tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.needs_you, post_tr.state);
}

test "sgx acceptance tests 1 & 2: only unauthorized fix raises needs_you, and peeking on phone keeps decision actionable on desktop" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();

        const diag = try store.createJob(.{ .title = "Diagnose startup", .goal = "Diagnose startup" });
        defer diag.deinit(allocator);
        const cd = (try store.claimNextQueued()).?;
        defer cd.deinit(allocator);

        const traces = try store.createJob(.{
            .title = "Collect Linux traces",
            .goal = "Collect Linux traces",
            .recipient_kind = .delegation,
            .recipient_job_id = diag.id,
        });
        defer traces.deinit(allocator);
        const ct = (try store.claimNextQueued()).?;
        defer ct.deinit(allocator);
        _ = try store.applyStepOutcome(ct.id, ct.rev, .{ .finish = "traces attached" });

        const check = try store.createJob(.{
            .title = "Run regression check",
            .goal = "Run check",
            .recipient_kind = .user,
        });
        defer check.deinit(allocator);
        const cc = (try store.claimNextQueued()).?;
        defer cc.deinit(allocator);
        _ = try store.applyStepOutcome(cc.id, cc.rev, .{ .finish = "check passed" });

        const fix = try store.createJob(.{
            .title = "Propose cache fix",
            .goal = "Propose fix",
            .recipient_kind = .main_thread,
        });
        defer fix.deinit(allocator);
        const cf = (try store.claimNextQueued()).?;
        defer cf.deinit(allocator);
        _ = try store.applyStepOutcome(cf.id, cf.rev, .{ .question = "Proposed edit outside diagnose scope. Approve?" });

        var phone_app = App.init(allocator);
        defer phone_app.deinit();
        phone_app.setColor(false);
        phone_app.setAssistantMode(true);
        phone_app.attachDelegationStore(&store);

        const phone_win = Window{ .rows = 16, .cols = 36 };
        try std.testing.expect(try phone_app.openTranscriptPeek(phone_win, fix.id, false, null));
        _ = phone_app.frameGeometry(phone_win);
        try std.testing.expect(phone_app.closeOverlay(phone_win));

        const phone_snap = try store.summarySnapshot();
        defer phone_snap.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), phone_snap.counts.needs_you);
        try std.testing.expectEqualStrings("Propose cache fix", phone_snap.requests[0].title);
        try std.testing.expect(phone_snap.requests[0].seen);

        store.closeCleanly();
    }

    var desktop_store = try Store.open(allocator, io, tmp.dir);
    defer desktop_store.deinit();

    const desktop_snap = try desktop_store.summarySnapshot();
    defer desktop_snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), desktop_snap.counts.needs_you);
    try std.testing.expectEqualStrings("Propose cache fix", desktop_snap.requests[0].title);
    try std.testing.expect(desktop_snap.requests[0].seen);
    try std.testing.expectEqual(@as(usize, 1), desktop_snap.counts.paused);

    var desktop_app = App.init(allocator);
    defer desktop_app.deinit();
    desktop_app.setColor(false);
    desktop_app.setAssistantMode(true);
    desktop_app.attachDelegationStore(&desktop_store);
    _ = desktop_app.addPendingSlice("desktop draft stays intact");

    const desktop_win = Window{ .rows = 30, .cols = 110 };
    try desktop_app.openWorkList(desktop_win);
    const open_res = try desktop_app.handleOverlayKey(desktop_win, .enter);
    try std.testing.expect(open_res.dirty);
    try std.testing.expect(desktop_app.overlay == .transcript_peek);
    const peek_geom = desktop_app.frameGeometry(desktop_win);
    var saw_approval = false;
    for (0..desktop_win.rows) |r| {
        if (std.mem.indexOf(u8, desktop_app.rowTextInFrame(peek_geom, r), "Approve?") != null) saw_approval = true;
    }
    try std.testing.expect(saw_approval);
    try std.testing.expectEqualStrings("desktop draft stays intact", desktop_app.pendingText());
}

test "Assistant composer prefix ⋔ renders cleanly at narrow widths and computes exact display-column cursor" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.setAssistantMode(true);

    _ = app.addPendingSlice("abc");
    try std.testing.expectEqual(@as(usize, 6), app.promptCursorCol(40));

    for ([_]usize{ 1, 2, 3, 4, 10, 40 }) |w| {
        const line = app.pendingLine(w);
        try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        try std.testing.expect(codeshape.displayWidth(line) <= w);
    }

    var screen = Screen.init(allocator);
    defer screen.deinit();
    const frame = try screen.renderFrame(&app, .{ .rows = 12, .cols = 40 });
    try std.testing.expect(std.mem.indexOf(u8, frame, "Simplex Assistant") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "⋔ abc") != null);
}

test "foreground starts are clickable before codemode returns and replay once without becoming model messages" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const event_log = @import("../journal/event_log.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const args = try std.json.Stringify.valueAlloc(allocator, .{
        .reasoning = "Queue two documentation jobs",
        .code = "const a = delegate.start({title: 'Review examples', goal: 'Check the examples'});" ++
            "try { delegate.start({title: 'Rejected', goal: '  '}); } catch (_) {}" ++
            "const b = delegate.start({title: '文書 audit', goal: 'Review documentation'});" ++
            "if (a.reference !== '[[delegation:dlg_1]]' || a.handle !== '#1' || b.reference !== '[[delegation:dlg_2]]' || b.handle !== '#2') throw Error('Unexpected receipt');" ++
            "while ((await bash('test -e continue')).exitCode !== 0) await bash('sleep 0.05');" ++
            "return b;",
    }, .{});
    defer allocator.free(args);
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .tool_calls = &.{.{ .id = "docs", .name = "codemode", .arguments = args }} } },
        .{ .reply = "" },
    };
    var provider = provider_mod.ScriptedChatProvider.init(allocator, "test-model", &steps);
    defer provider.deinit();
    var runner = AssistantRunner.initInMemory(allocator, io, .{ .provider = provider.chatProvider() });
    defer runner.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&runner.store);
    var session = Session.init(allocator);
    defer session.deinit();
    session.delegation = runner.foregroundBridge();

    const session_id = blk: {
        var writer = try event_log.SessionWriter.open(allocator, io, tmp.dir);
        defer writer.close();
        var worker = TurnWorker.init(allocator);
        defer worker.deinit();
        try session.attachJournal(&app, &writer);
        _ = app.addPendingSlice("Check the documentation");
        try std.testing.expect(try worker.start(io, &session, &app, provider.chatProvider()));

        const started = std.Io.Clock.awake.now(io).toMilliseconds();
        while (app.entryCount() < 4) {
            if (std.Io.Clock.awake.now(io).toMilliseconds() - started > 5000) return error.TimedOut;
            _ = try worker.pollCompletion(&session, &app);
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        try std.testing.expect(worker.isBusy());
        try std.testing.expectEqualStrings("Queued #1 · Review examples", app.entryText(2));
        try std.testing.expectEqualStrings("Queued #2 · 文書 audit", app.entryText(3));

        const window = Window{ .rows = 24, .cols = 34 };
        try app.prepareLayout(window.cols);
        const geom = app.frameGeometry(window);
        var target: ?delegation_ui.RenderedLinkSpan = null;
        for (app.rendered_links.items) |span| {
            if (span.entry_index == 3) {
                target = span;
                break;
            }
        }
        const span = target orelse return error.MissingQueuedClickTarget;
        try std.testing.expectEqualStrings("Queued #2 · 文書 audit", app.rendered_rows.items[span.rendered_row].plain);
        const col = codeshape.displayWidth("Queued #2 · 文");
        const screen_row = geom.layout.first_message_row + (span.rendered_row - geom.first_visible_row);
        try std.testing.expect(app.handleMouse(window, .press, screen_row, col));
        try std.testing.expect(app.overlay == .transcript_peek);
        try std.testing.expectEqualStrings("dlg_2", app.overlay.transcript_peek.delegation_id);
        try std.testing.expect(app.closeOverlay(window));

        try tmp.dir.writeFile(io, .{ .sub_path = "continue", .data = "" });
        while (worker.isBusy()) {
            if (std.Io.Clock.awake.now(io).toMilliseconds() - started > 5000) return error.TimedOut;
            _ = try worker.pollCompletion(&session, &app);
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        var queued_rows: usize = 0;
        for (app.entries.items) |entry| if (entry.kind == .delegation_queued) {
            queued_rows += 1;
        };
        try std.testing.expectEqual(@as(usize, 2), queued_rows);
        break :blk try allocator.dupe(u8, writer.currentSessionId());
    };
    defer allocator.free(session_id);

    {
        var log = try event_log.Log.openSession(allocator, io, tmp.dir, session_id);
        defer log.close();
        var execution: ?event_log.Offset = null;
        var queued_events: usize = 0;
        for (log.entries.items) |entry| {
            if (entry.kind == .execution) execution = entry.offset;
            if (entry.kind == .delegation_queued) {
                try std.testing.expect(execution != null);
                try std.testing.expectEqual(execution, entry.parent);
                queued_events += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 2), queued_events);
    }

    const fork = (try event_log.loadLatestSessionFork(allocator, io, tmp.dir)).?;
    defer fork.deinit(allocator);
    var reloaded = App.init(allocator);
    defer reloaded.deinit();
    reloaded.attachDelegationStore(&runner.store);
    var next_session = Session.init(allocator);
    defer next_session.deinit();
    try next_session.attachFork(&reloaded, fork);
    try std.testing.expectEqual(@as(usize, 1), next_session.history.items.len);
    try std.testing.expectEqual(@as(usize, 3), reloaded.entryCount());
    try std.testing.expectEqualStrings("Queued #1 · Review examples", reloaded.entryText(1));
    try std.testing.expectEqualStrings("Queued #2 · 文書 audit", reloaded.entryText(2));
    try next_session.applyUiUpdate(&reloaded, .{ .delegation_queued = .{ .id = "dlg_2", .numeric_id = 2, .title = "文書 audit" } });
    try std.testing.expectEqual(@as(usize, 3), reloaded.entryCount());
    try reloaded.prepareLayout(60);
    try std.testing.expectEqual(@as(usize, 2), reloaded.rendered_links.items.len);
}

test "background codemode start does not emit main-thread Queued rows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const args = try std.json.Stringify.valueAlloc(allocator, .{
        .code = "const child = delegate.start({title: 'Child job', goal: 'Check docs', parentId: 'dlg_1'}); return delegate.finish(child.reference);",
    }, .{});
    defer allocator.free(args);
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .tool_calls = &.{.{ .id = "branch", .name = "codemode", .arguments = args }} } },
    };
    var provider = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &steps);
    defer provider.deinit();
    var runner = AssistantRunner.initInMemory(allocator, io, .{ .provider = provider.chatProvider() });
    defer runner.deinit();
    const parent = try runner.store.createJob(.{ .title = "Parent job", .goal = "Audit docs" });
    defer parent.deinit(allocator);
    var app = App.init(allocator);
    defer app.deinit();
    app.attachDelegationStore(&runner.store);
    try std.testing.expect(try runner.stepOnce());
    const child = (try runner.store.snapshotTranscript("dlg_2")).?;
    defer child.deinit(allocator);
    try std.testing.expectEqualStrings(parent.id, child.parent_id.?);
    try app.prepareLayout(50);
    try std.testing.expectEqual(@as(usize, 0), app.entryCount());
}

test "foreground delegate.steer and delegate.done emit visible nested ⋔ tool cards" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const bg_steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = "Initial audit complete." },
    };
    var bg_provider = provider_mod.ScriptedChatProvider.init(allocator, "worker-model", &bg_steps);
    defer bg_provider.deinit();

    var runner = AssistantRunner.initInMemory(allocator, io, .{ .provider = bg_provider.chatProvider() });
    defer runner.deinit();

    const ref = try runner.store.createJob(.{ .title = "Audit docs", .goal = "Inspect docs" });
    defer ref.deinit(allocator);
    try std.testing.expect(try runner.stepOnce());

    const args = try std.json.Stringify.valueAlloc(allocator, .{
        .reasoning = "Mark the finished delegation handled",
        .code = "const res = delegate.done('#1'); return res;",
    }, .{});
    defer allocator.free(args);
    const fg_steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .tool_calls = .{ .tool_calls = &.{.{ .id = "done_1", .name = "codemode", .arguments = args }} } },
        .{ .reply = "Closed [[delegation:dlg_1]]." },
    };
    var fg_provider = provider_mod.ScriptedChatProvider.init(allocator, "fg-model", &fg_steps);
    defer fg_provider.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    app.attachDelegationStore(&runner.store);
    var session = Session.init(allocator);
    defer session.deinit();
    session.delegation = runner.foregroundBridge();

    var worker = TurnWorker.init(allocator);
    defer worker.deinit();
    _ = app.addPendingSlice("Close #1");
    try std.testing.expect(try worker.start(io, &session, &app, fg_provider.chatProvider()));
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    while (worker.isBusy()) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() - started > 5000) return error.TimedOut;
        _ = try worker.pollCompletion(&session, &app);
        try io.sleep(.fromMilliseconds(10), .awake);
    }

    var saw_delegate_card = false;
    for (app.entries.items) |entry| {
        if (entry.kind == .tool_card) {
            if (entry.tool_card) |card| {
                if (std.mem.eql(u8, card.tool_name, "delegate") and std.mem.indexOf(u8, card.command, "delegate.done #1") != null) {
                    saw_delegate_card = true;
                }
            }
        }
    }
    try std.testing.expect(saw_delegate_card);

    app.setShowTools(true);
    var screen = Screen.init(allocator);
    defer screen.deinit();
    const frame = try screen.renderFrame(&app, .{ .rows = 20, .cols = 70 });
    try std.testing.expect(std.mem.indexOf(u8, frame, "⋔ delegate.done #1") != null);
}

fn testGit(dir: std.Io.Dir, args: []const []const u8) ![]u8 {
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = args, .cwd = .{ .dir = dir } });
    defer std.testing.allocator.free(result.stderr);
    errdefer std.testing.allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("git {s}: {s}\n", .{ args[1], result.stderr });
        return error.GitFailed;
    }
    return result.stdout;
}

test "assistant state unifies parallel worktrees and foreground sessions across repositories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const codemode = @import("../agent/codemode.zig");
    const event_log = @import("../journal/event_log.zig");
    const cli = @import("../cli.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alpha = try tmp.dir.createDirPathOpen(io, "alpha-repo", .{});
    defer alpha.close(io);
    const beta = try tmp.dir.createDirPathOpen(io, "beta-repo", .{});
    defer beta.close(io);
    const third = try tmp.dir.createDirPathOpen(io, "unrelated", .{});
    defer third.close(io);

    for ([_]std.Io.Dir{ alpha, beta }, [_][]const u8{ "ALPHA", "BETA" }) |repo, marker| {
        allocator.free(try testGit(repo, &.{ "git", "init" }));
        allocator.free(try testGit(repo, &.{ "git", "config", "user.email", "test@simplex.local" }));
        allocator.free(try testGit(repo, &.{ "git", "config", "user.name", "Simplex Test" }));
        try repo.createDirPath(io, "sub");
        try repo.writeFile(io, .{ .sub_path = "sub/base.txt", .data = marker });
        try repo.writeFile(io, .{ .sub_path = "AGENTS.md", .data = marker });
        try repo.writeFile(io, .{ .sub_path = "sub/AGENTS.md", .data = "nested worker instructions" });
        const config_json = try std.fmt.allocPrint(allocator,
            \\{{"mcpServers":{{"{s}":{{"command":"/bin/false","lifecycle":"lazy"}}}}}}
        , .{marker});
        defer allocator.free(config_json);
        try repo.writeFile(io, .{ .sub_path = ".mcp.json", .data = config_json });
        try repo.writeFile(io, .{ .sub_path = ".gitignore", .data = "/.simplex/\n" });
        allocator.free(try testGit(repo, &.{ "git", "add", "." }));
        allocator.free(try testGit(repo, &.{ "git", "commit", "-m", "initial" }));
        var repo_journal = try event_log.SessionWriter.open(allocator, io, repo);
        defer repo_journal.close();
        _ = try repo_journal.append(.{ .user_request = .{ .text = marker } });
    }

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const state_path = try std.fs.path.join(allocator, &.{ root_buf[0..root_len], "custom-state" });
    defer allocator.free(state_path);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_ASSISTANT_DIR", state_path);
    try env.put("SIMPLEX_HOME", root_buf[0..root_len]);
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "global worker instructions" });
    const personal_extra = try std.fs.path.join(allocator, &.{ state_path, "AGENTS.md" });
    defer allocator.free(personal_extra);
    try env.put("SIMPLEX_AGENTS_FILE", personal_extra);
    const config = @import("../config.zig").LoadedConfig{};
    const opts = cli.resolveEffectiveOptions(.{}, &env, &config);

    const Worker = struct {
        entered: std.atomic.Value(usize) = .init(0),

        fn complete(raw: *anyopaque, alloc: std.mem.Allocator, run_io: std.Io, request: provider_mod.ChatRequest) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const alpha_job = std.mem.indexOf(u8, request.messages[1].content, "Alpha job") != null;
            const marker = if (alpha_job) "ALPHA" else "BETA";
            const prompt = request.messages[0].content;
            const expected_inventory = if (alpha_job) "MCP servers: ALPHA (uncached)." else "MCP servers: BETA (uncached).";
            if (!std.mem.endsWith(u8, prompt, expected_inventory)) return error.InvalidResponse;
            if (std.mem.indexOf(u8, prompt, if (alpha_job) "\n\nALPHA" else "\n\nBETA") == null or
                std.mem.indexOf(u8, prompt, "global worker instructions") == null or
                std.mem.indexOf(u8, prompt, "Assistant personal instructions") != null or
                std.mem.indexOf(u8, prompt, "uncommitted launch instructions") != null or
                (std.mem.indexOf(u8, prompt, "nested worker instructions") != null) == alpha_job)
            {
                return error.InvalidResponse;
            }
            _ = self.entered.fetchAdd(1, .acq_rel);
            const deadline = std.Io.Clock.awake.now(run_io).toMilliseconds() + 4000;
            while (self.entered.load(.acquire) < 2) {
                if (std.Io.Clock.awake.now(run_io).toMilliseconds() > deadline) return error.InvalidResponse;
                run_io.sleep(.fromMilliseconds(5), .awake) catch return error.InvalidResponse;
            }
            const code = try std.fmt.allocPrint(alloc,
                \\ const hits = await recall('{s}');
                \\ if (hits.length !== 1 || readFile('{s}') !== '{s}') return delegate.finish('wrong repository context');
                \\ writeFile('isolated.txt', '{s}');
                \\ const result = await bash('git add isolated.txt && git commit -m isolated');
                \\ return delegate.finish(result.exitCode === 0 ? 'committed {s}' : result.stderr);
            , .{ marker, if (alpha_job) "sub/base.txt" else "base.txt", marker, marker, marker });
            defer alloc.free(code);
            const calls = try alloc.alloc(provider_mod.ToolCall, 1);
            errdefer alloc.free(calls);
            calls[0] = .{
                .id = try alloc.dupe(u8, "cross_repo"),
                .name = try alloc.dupe(u8, "codemode"),
                .arguments = try std.json.Stringify.valueAlloc(alloc, .{ .code = code }, .{}),
            };
            errdefer calls[0].deinit(alloc);
            return .{ .model = try alloc.dupe(u8, "worker"), .text = try alloc.dupe(u8, ""), .tool_calls = calls };
        }
    };
    var worker = Worker{};
    const vtable: provider_mod.ChatProvider.VTable = .{ .complete = Worker.complete };
    const provider: provider_mod.ChatProvider = .{ .ptr = &worker, .vtable = &vtable };

    {
        const state = try store_mod.openControlDir(allocator, io, alpha, null, opts.assistant_dir);
        defer state.close(io);
        try state.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "Assistant personal instructions" });
        try alpha.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "uncommitted launch instructions" });
        defer alpha.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "ALPHA" }) catch {};
        var runner = try AssistantRunner.init(allocator, io, state, .{
            .provider = provider,
            .workspace = alpha,
            .max_workers = 2,
            .environ_map = &env,
        });
        defer runner.deinit();
        var journal = try event_log.SessionWriter.openLazyAt(allocator, io, state, alpha, .{});
        defer journal.close();
        const user_off = try journal.append(.{ .user_request = .{ .text = "delegate across two repositories" } });
        const reply_off = try journal.append(.{ .model_reply = .{ .request = user_off, .text = "Delegating", .model = "test", .kind = .codemode } });
        const exec_off = try journal.append(.{ .execution = .{ .reply = reply_off } });
        const cancelled = std.atomic.Value(bool).init(false);
        const result = try codemode.execute(allocator, io,
            \\ const inlineResult = await bash('cat sub/base.txt');
            \\ if (inlineResult.stdout.trim() !== 'ALPHA') throw Error('wrong foreground directory');
            \\ delegate.start({title:'Alpha job', goal:'Commit Alpha', isolation:'worktree', recipient:'user'});
            \\ delegate.start({title:'Beta job', goal:'Commit Beta', cwd:'../beta-repo/sub', isolation:'worktree', recipient:'user'});
            \\ return 'queued both';
        , .{ .cancelled = &cancelled, .journal = &journal, .execution_offset = exec_off, .delegation = runner.foregroundBridge() });
        defer result.deinit(allocator);
        try std.testing.expect(!result.failed);
        try std.testing.expect(std.mem.indexOf(u8, result.value, "queued both") != null);
        try runner.startWorkers();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 12000;
        while (true) {
            const snap = try runner.store.summarySnapshot();
            defer snap.deinit(allocator);
            if (snap.counts.failed > 0 or snap.counts.contact_lost > 0 or snap.counts.ready == 2) break;
            if (std.Io.Clock.awake.now(io).toMilliseconds() > deadline) return error.TimedOut;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        for ([_][]const u8{ "dlg_1", "dlg_2" }, [_][]const u8{ "committed ALPHA", "committed BETA" }) |id, expected| {
            const tr = (try runner.store.snapshotTranscript(id)).?;
            defer tr.deinit(allocator);
            try std.testing.expectEqualStrings(expected, tr.outcome);
            try std.testing.expect(std.mem.startsWith(u8, tr.worktree_path, state_path));
        }
        for ([_][]const u8{ "worktrees/dlg_1", "worktrees/dlg_2" }, [_][]const u8{ "HEAD:isolated.txt", "HEAD:sub/isolated.txt" }, [_][]const u8{ "ALPHA", "BETA" }) |path, object, marker| {
            const wt = try state.openDir(io, path, .{});
            defer wt.close(io);
            const contents = try testGit(wt, &.{ "git", "show", object });
            defer allocator.free(contents);
            try std.testing.expectEqualStrings(marker, contents);
        }
        try alpha.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "ALPHA" });
        for ([_]std.Io.Dir{ alpha, beta }) |repo| {
            const changes = try testGit(repo, &.{ "git", "status", "--porcelain" });
            defer allocator.free(changes);
            try std.testing.expectEqualStrings("", changes);
        }
    }

    const state = try store_mod.openControlDir(allocator, io, third, null, opts.assistant_dir);
    defer state.close(io);
    var restarted = try AssistantRunner.init(allocator, io, state, .{ .provider = provider, .workspace = third });
    defer restarted.deinit();
    try std.testing.expect(restarted.isSchedulerOwner());
    const fork = (try event_log.loadLatestSessionFork(allocator, io, state)).?;
    defer fork.deinit(allocator);
    const snap = try restarted.store.summarySnapshot();
    defer snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), snap.counts.ready);
    for (snap.requests) |req| {
        const steer = try restarted.store.steer(req.id, "Verify the isolated commit");
        steer.deinit(allocator);
    }
    var projection = try restarted.store.workProjection();
    defer projection.deinit();
    try std.testing.expectEqual(@as(usize, 2), projection.ambient);
    const bar = (try delegation_ui.formatWorkCue(allocator, projection, 100, false)).?;
    defer allocator.free(bar);
    try std.testing.expectEqualStrings(" Work · 2 queued · Ctrl+T ›", bar);
    const roots = try delegation_ui.buildProjectRoots(allocator, projection);
    defer allocator.free(roots);
    try std.testing.expectEqual(@as(usize, 2), roots.len);
    var list = delegation_ui.WorkListState{ .tab = .now };
    defer list.deinit(allocator);
    const rendered = try delegation_ui.renderWorkLenses(allocator, projection, &list, roots, 16, 100, false, false, .{}, .codeshape);
    defer rendered.deinit(allocator);
    const choices = try delegation_ui.buildWorkChoices(allocator, projection, .now);
    defer allocator.free(choices);
    try std.testing.expectEqual(@as(usize, 2), choices.len);
    for ([_]std.Io.Dir{ alpha, beta }, [_][]const u8{ "alpha-repo", "beta-repo" }, [_][]const u8{ "Alpha job", "Beta job" }, 0..) |repo, label, title, i| {
        var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
        const canonical = repo_buf[0..try repo.realPath(io, &repo_buf)];
        try std.testing.expectEqualStrings(canonical, roots[i]);
        try std.testing.expect(std.mem.indexOf(u8, rendered.rows[3 + i], label) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.rows[3 + i], title) != null);
        try std.testing.expectEqualStrings(title, choices[i].title);
    }
}

const ContainerFixture = struct {
    tmp: std.testing.TmpDir,
    repo: std.Io.Dir,
    state: std.Io.Dir,
    env: std.process.Environ.Map,
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    fn init() !ContainerFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const repo = try tmp.dir.createDirPathOpen(io, "repo/sub", .{});
        repo.close(io);
        const root = try tmp.dir.openDir(io, "repo", .{});
        errdefer root.close(io);
        const state = try tmp.dir.createDirPathOpen(io, "state", .{});
        errdefer state.close(io);
        try tmp.dir.writeFile(io, .{ .sub_path = "runtime", .data = @embedFile("fake_container_runtime.sh"), .flags = .{ .permissions = .fromMode(0o700) } });
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = buf[0..try tmp.dir.realPath(io, &buf)];
        const runtime = try std.fs.path.join(allocator, &.{ path, "runtime" });
        defer allocator.free(runtime);
        const cfg = try std.json.Stringify.valueAlloc(allocator, .{ .assistant = .{ .container_profiles = .{
            .{ .name = "test", .runtime = runtime, .image = "fake:image" },
        } } }, .{});
        defer allocator.free(cfg);
        try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = cfg });
        var env = std.process.Environ.Map.init(allocator);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("SIMPLEX_HOME", path);
        try env.put("SIMPLEX_WORKER_AGENTS_FILE", "extra.md");
        try root.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "pinned root instructions" });
        try root.writeFile(io, .{ .sub_path = "sub/AGENTS.md", .data = "shadowed worker instructions" });
        try root.writeFile(io, .{ .sub_path = "sub/AGENTS.override.md", .data = "pinned nested instructions" });
        try root.writeFile(io, .{ .sub_path = "sub/extra.md", .data = "pinned extra instructions" });
        try root.writeFile(io, .{ .sub_path = "sub/base.txt", .data = "tracked base\n" });
        try state.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "personal host instructions" });
        for ([_][]const []const u8{
            &.{ "git", "init", "-q" },
            &.{ "git", "add", "." },
            &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "base" },
        }) |args| allocator.free(try testGit(root, args));
        try root.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "uncommitted host instructions" });
        try root.writeFile(io, .{ .sub_path = "sub/host-only.txt", .data = "host secret sentinel" });
        return .{ .tmp = tmp, .repo = root, .state = state, .env = env };
    }

    fn deinit(self: *ContainerFixture) void {
        self.env.deinit();
        self.state.close(io);
        self.repo.close(io);
        self.tmp.cleanup();
    }

    fn initRunner(self: *ContainerFixture, provider: provider_mod.ChatProvider) !AssistantRunner {
        return AssistantRunner.init(allocator, io, self.state, .{ .provider = provider, .workspace = self.repo, .environ_map = &self.env, .max_workers = 1 });
    }

    fn delegate(self: *ContainerFixture, runner: *AssistantRunner) !store_mod.AuthorizedRef {
        const codemode = @import("../agent/codemode.zig");
        const cancel = std.atomic.Value(bool).init(false);
        const result = try codemode.execute(allocator, io,
            \\const result = delegate.start({ title: 'Container test', goal: 'Export isolated evidence', cwd: 'sub', isolation: { kind: 'container', profile: 'test' } });
            \\return result.id;
        , .{ .workspace = self.repo, .cancelled = &cancel, .delegation = runner.foregroundBridge() });
        defer result.deinit(allocator);
        if (result.failed) {
            std.debug.print("delegate.start: {s}\n", .{result.value});
            return error.DelegationFailed;
        }
        return (try runner.store.lookupAuthorized(result.value)) orelse error.DelegationUnavailable;
    }
};

const ContainerProvider = struct {
    code: []const u8,

    fn complete(raw: *anyopaque, allocator: std.mem.Allocator, _: std.Io, request: provider_mod.ChatRequest) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
        const self: *ContainerProvider = @ptrCast(@alignCast(raw));
        const prompt = request.messages[0].content;
        for ([_][]const u8{ "pinned root instructions", "pinned nested instructions", "pinned extra instructions" }) |expected| {
            if (std.mem.indexOf(u8, prompt, expected) == null) return error.InvalidResponse;
        }
        for ([_][]const u8{ "shadowed worker instructions", "uncommitted host instructions", "personal host instructions" }) |unexpected| {
            if (std.mem.indexOf(u8, prompt, unexpected) != null) return error.InvalidResponse;
        }
        if (request.messages[request.messages.len - 1].role == .tool) {
            return error.InvalidResponse;
        }
        const args = try std.json.Stringify.valueAlloc(allocator, .{ .code = self.code }, .{});
        errdefer allocator.free(args);
        const id = try allocator.dupe(u8, "container_call");
        errdefer allocator.free(id);
        const tool_name = try allocator.dupe(u8, "codemode");
        errdefer allocator.free(tool_name);
        const model = try allocator.dupe(u8, "worker");
        errdefer allocator.free(model);
        const calls = try allocator.alloc(provider_mod.ToolCall, 1);
        calls[0] = .{ .id = id, .name = tool_name, .arguments = args };
        return .{ .model = model, .text = &.{}, .tool_calls = calls };
    }

    fn provider(self: *ContainerProvider) provider_mod.ChatProvider {
        const vtable: provider_mod.ChatProvider.VTable = .{ .complete = complete };
        return .{ .ptr = self, .vtable = &vtable };
    }
};

const container_edit =
    \\if (readFile('base.txt') !== 'tracked base\n') throw new Error('not the pinned checkout');
    \\try { readFile('host-only.txt'); throw new Error('host read'); } catch (e) { if (e.message === 'host read') throw e; }
    \\try { await recall('sentinel'); throw new Error('host recall'); } catch (e) { if (!String(e).includes('fallback is disabled')) throw e; }
    \\try { await mcp.servers(); throw new Error('host MCP'); } catch (e) { if (!String(e).includes('fallback is disabled')) throw e; }
    \\const r = await bash('printf "%s:" "$FAKE_CONTAINER"; cat', { stdin: 'stdin\n' });
    \\if (r.stdout !== 'inside:stdin\n') throw new Error('host bash');
    \\const bytes = 'quotes: " and \'\n';
    \\if (writeFile('nested/committed.txt', bytes).bytesWritten !== bytes.length) throw new Error('write failed');
    \\if (readFile('nested/committed.txt') !== bytes) throw new Error('write happened outside the checkout');
    \\const commit = await bash('git add nested/committed.txt && git -c user.name=Test -c user.email=test@example.invalid commit -qm evidence');
    \\if (commit.exitCode !== 0) throw new Error(commit.stderr);
    \\writeFile('dirty.txt', 'uncommitted patch\n');
    \\return delegate.finish('verified container evidence');
;

test "container delegation routes worker tools and instructions only through runtime and exports applicable evidence" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try ContainerFixture.init();
    defer fixture.deinit();
    var worker: ContainerProvider = .{ .code = container_edit };
    var runner = try fixture.initRunner(worker.provider());
    defer runner.deinit();
    const ref = try fixture.delegate(&runner);
    defer ref.deinit(allocator);
    try std.testing.expect(try runner.stepOnce());
    const tr = (try runner.store.snapshotTranscript(ref.id)).?;
    defer tr.deinit(allocator);
    if (tr.state != .ready) std.debug.print("container outcome: {s} / {s}\n", .{ tr.outcome, tr.last_progress });
    try std.testing.expectEqual(.ready, tr.state);
    try std.testing.expectEqualStrings("verified container evidence", tr.outcome);
    try std.testing.expectEqual(.enforced, tr.boundary.enforcement());
    try std.testing.expectEqual(store_mod.isolation.Boundary.Capabilities{ .exec = true, .read_files = true, .write_files = true, .reattach = true }, tr.boundary.capabilities());
    const evidence = tr.result.?.evidence;
    try std.testing.expectEqual(@as(usize, 3), evidence.len);
    const checked_out = try fixture.tmp.dir.openDir(io, "fake-runtime/workspace", .{});
    defer checked_out.close(io);
    const commit = try testGit(checked_out, &.{ "git", "rev-parse", "HEAD" });
    defer allocator.free(commit);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, commit, "\n"), evidence[0].git_commit);
    const base = try testGit(fixture.repo, &.{ "git", "rev-parse", "HEAD" });
    defer allocator.free(base);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, base, "\n"), evidence[2].patch.baseCommit);
    const journal = @import("../journal/event_log.zig");
    const pack_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ journal.blob_path_prefix, evidence[1].artifact });
    defer allocator.free(pack_path);
    const pack = try journal.readBlob(allocator, io, fixture.state, pack_path, 1024 * 1024);
    defer allocator.free(pack);
    try std.testing.expect(std.mem.startsWith(u8, pack, "PACK"));
    const patch_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ journal.blob_path_prefix, evidence[2].patch.digest });
    defer allocator.free(patch_path);
    const patch = try journal.readBlob(allocator, io, fixture.state, patch_path, 1024 * 1024);
    defer allocator.free(patch);
    try std.testing.expect(std.mem.indexOf(u8, patch, "+uncommitted patch") != null);
    try std.testing.expect(std.mem.indexOf(u8, patch, "sub/nested/committed.txt") != null);
    try std.testing.expectError(error.FileNotFound, fixture.repo.access(io, "sub/dirty.txt", .{}));
    try std.testing.expectError(error.FileNotFound, fixture.repo.access(io, "sub/nested/committed.txt", .{}));
    const execs = try fixture.tmp.dir.readFileAlloc(io, "fake-runtime/execs", allocator, .limited(1024 * 1024));
    defer allocator.free(execs);
    for ([_][]const u8{ "/workspace/sub /bin/bash -c", "readFile base.txt", "writeFile dirty.txt", "instructions AGENTS.override.md" }) |expected| {
        try std.testing.expect(std.mem.indexOf(u8, execs, expected) != null);
    }
}

fn exerciseContainerDisconnect(lose_contact: bool) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try ContainerFixture.init();
    defer fixture.deinit();
    var ref: store_mod.AuthorizedRef = undefined;
    var generation: u64 = undefined;
    var saved_handle: [64]u8 = undefined;
    {
        var worker: ContainerProvider = .{ .code = "writeFile('resume.txt', 'retained'); await bash('hang-for-disconnect'); throw new Error('should be cancelled');" };
        var runner = try fixture.initRunner(worker.provider());
        defer runner.deinit();
        ref = try fixture.delegate(&runner);
        errdefer ref.deinit(allocator);
        try runner.startWorkers();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5000;
        while (true) {
            if (fixture.tmp.dir.access(io, "fake-runtime/hanging", .{})) break else |err| {
                if (err != error.FileNotFound) return err;
            }
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.WorkerDidNotStart;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        const running = (try runner.store.snapshotTranscript(ref.id)).?;
        defer running.deinit(allocator);
        generation = running.boundary.generation;
        saved_handle = running.boundary.runtime.?.handle.container[0..64].*;
        if (lose_contact) try fixture.tmp.dir.writeFile(io, .{ .sub_path = "fake-runtime/offline", .data = "offline" });
        try std.testing.expect(!runner.shutdownForExit(2500));
    }
    defer ref.deinit(allocator);

    var worker: ContainerProvider = .{ .code = "if (readFile('resume.txt') !== 'retained') throw new Error('container state was lost'); return delegate.finish('reattached to retained container');" };
    var restarted = try fixture.initRunner(worker.provider());
    defer restarted.deinit();
    const disconnected = (try restarted.store.snapshotTranscript(ref.id)).?;
    defer disconnected.deinit(allocator);
    try std.testing.expectEqual(if (lose_contact) store_mod.JobState.contact_lost else .paused, disconnected.state);
    try std.testing.expectEqual(generation, disconnected.boundary.generation);
    try std.testing.expectEqualStrings(&saved_handle, disconnected.boundary.runtime.?.handle.container);
    const ToolContext = @import("tool_context.zig");
    const backend: ToolContext.Backend = .{ .allocator = allocator, .io = io, .state_dir = fixture.state, .workspace = fixture.repo, .environ_map = &fixture.env, .mcp = null };
    try std.testing.expectEqual(if (lose_contact) ToolContext.Liveness.unknown else .stopped, backend.probe(disconnected.boundary));
    try std.testing.expect(!try restarted.stepOnce());
    if (lose_contact) try fixture.tmp.dir.deleteFile(io, "fake-runtime/offline");
    const steer = try restarted.store.steer(ref.id, "Resume in the recorded container");
    defer steer.deinit(allocator);
    try std.testing.expect(try restarted.stepOnce());
    const resumed = (try restarted.store.snapshotTranscript(ref.id)).?;
    defer resumed.deinit(allocator);
    if (resumed.state != .ready) std.debug.print("resumed outcome: {s}\n", .{resumed.outcome});
    try std.testing.expectEqual(.ready, resumed.state);
    try std.testing.expectEqualStrings("reattached to retained container", resumed.outcome);
    try std.testing.expectEqual(generation, resumed.boundary.generation);
    try std.testing.expectEqualStrings(&saved_handle, resumed.boundary.runtime.?.handle.container);
}

test "container clean shutdown confirms stop before replay marks paused and steer reattaches" {
    try exerciseContainerDisconnect(false);
}

test "container shutdown without runtime contact replays contact lost and steer reattaches after recovery" {
    try exerciseContainerDisconnect(true);
}

test "container evidence verification refuses a corrupt patch without deleting the checkout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try ContainerFixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(io, "fake-runtime");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "fake-runtime/corrupt-patch", .data = "bad patch" });
    var worker: ContainerProvider = .{ .code = "writeFile('dirty.txt', 'unexported'); return delegate.finish('must not be ready');" };
    var runner = try fixture.initRunner(worker.provider());
    defer runner.deinit();
    const ref = try fixture.delegate(&runner);
    defer ref.deinit(allocator);
    try std.testing.expect(try runner.stepOnce());
    const failed = (try runner.store.snapshotTranscript(ref.id)).?;
    defer failed.deinit(allocator);
    try std.testing.expectEqual(.failed, failed.state);
    try std.testing.expect(failed.result == null);
    try std.testing.expect(std.mem.indexOf(u8, failed.outcome, "Could not record result evidence") != null);
    const dirty = try fixture.tmp.dir.readFileAlloc(io, "fake-runtime/workspace/sub/dirty.txt", allocator, .limited(64));
    defer allocator.free(dirty);
    try std.testing.expectEqualStrings("unexported", dirty);
}
