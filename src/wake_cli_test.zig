const std = @import("std");
const builtin = @import("builtin");
const executable = @import("wake_test_options").executable;
const store_mod = @import("assistant/store.zig");
const Store = store_mod.Store;

const allocator = std.testing.allocator;
const io = std.testing.io;

fn run(env: *const std.process.Environ.Map, args: []const []const u8, expected: u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ executable, "wake" });
    try argv.appendSlice(allocator, args);
    const result = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .environ_map = env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != expected) {
        std.debug.print("wake {s} returned {any}: {s}\n", .{ args[0], result.term, result.stderr });
        return error.UnexpectedWakeExit;
    }
    if (expected == 0) try std.testing.expectEqualStrings("", result.stderr);
}

test "assistant CLI: the Assistant and its daemon refuse optional ACP models at startup and name the supported routes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", path);
    try env.put("SIMPLEX_HOME", path);
    try env.put("SIMPLEX_ASSISTANT_DIR", path);
    try env.put("PATH", "/usr/bin:/bin");
    const invocations = [_][]const []const u8{
        &.{ executable, "assistant", "-m", "codex-acp/default" },
        &.{ executable, "assistant", "-p", "hello", "-m", "claude-sdk/default" },
        &.{ executable, "assistant", "daemon", "--model", "codex-acp/default" },
    };
    for (invocations) |argv| {
        const result = try std.process.run(allocator, io, .{
            .argv = argv,
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } },
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expect(result.term == .exited and result.term.exited == 1);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "cannot run the Assistant foreground or daemon") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "isolation: 'read-only'") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "simplex-agent -m") != null);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "delegations.jsonl", .{}));
}

const PromptStep = enum {
    seed,
    reject,
    partial,
    recover,

    fn serve(step: PromptStep, server: *std.Io.net.Server, resumed: bool) !void {
        const stream = try server.accept(io);
        defer stream.close(io);
        var read_buf: [8192]u8 = undefined;
        var write_buf: [2048]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        try std.testing.expectEqualStrings("/v1/chat/completions", request.head.target);
        var body_buf: [4096]u8 = undefined;
        const body = try request.readerExpectNone(&body_buf).allocRemaining(allocator, .limited(256 * 1024));
        defer allocator.free(body);
        try std.testing.expectEqual(resumed, std.mem.indexOf(u8, body, "previous-answer-391") != null);
        try request.respond(switch (step) {
            .seed =>
            \\{"choices":[{"message":{"role":"assistant","content":"previous-answer-391"},"finish_reason":"stop"}]}
            ,
            .recover =>
            \\{"choices":[{"message":{"role":"assistant","content":"new-answer-728"},"finish_reason":"stop"}]}
            ,
            .reject =>
            \\{"error":{"message":"rejected this prompt"}}
            ,
            .partial => "data: {\"choices\":[{\"delta\":{\"content\":\"unfinished reply\"}}]}\n\ndata: {broken\n\n",
        }, .{
            .keep_alive = false,
            .status = if (step == .reject) .bad_request else .ok,
            .extra_headers = &.{.{ .name = "content-type", .value = if (step == .partial) "text/event-stream" else "application/json" }},
        });
    }

    fn runPrompt(step: PromptStep, dir: std.Io.Dir, server: *std.Io.net.Server, env: *const std.process.Environ.Map, resumed: bool) !void {
        const binary = try std.Io.Dir.cwd().realPathFileAlloc(io, executable, allocator);
        defer allocator.free(binary);
        var fake = try io.concurrent(serve, .{ step, server, resumed });
        defer _ = fake.cancel(io) catch {};
        const flag = if (step == .partial or step == .recover) "--prompt" else "-p";
        const result = try std.process.run(allocator, io, .{
            .argv = &.{ binary, "-m", "openai/fake", flag, @tagName(step) },
            .cwd = .{ .dir = dir },
            .environ_map = env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } },
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expect(result.term == .exited);
        if (step == .reject or step == .partial) {
            try std.testing.expectEqual(1, result.term.exited);
            try std.testing.expectEqualStrings("", result.stdout);
            try std.testing.expectEqualStrings(if (step == .reject)
                "[error: invalid response — HTTP 400: rejected this prompt]\n"
            else
                "[error: invalid response]\n", result.stderr);
        } else {
            try std.testing.expectEqual(0, result.term.exited);
            try std.testing.expectEqualStrings(if (step == .seed) "previous-answer-391\n" else "new-answer-728\n", result.stdout);
            try std.testing.expectEqualStrings("", result.stderr);
        }
        try fake.await(io);
    }
};

test "prompt CLI: report only the started turn on resumed and empty journals" {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var endpoint = try addr.listen(io, .{ .reuse_address = true });
    defer endpoint.deinit(io);
    for ([_]bool{ true, false }) |resumed| {
        for ([_]PromptStep{ .reject, .partial }) |failure| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
            var env = std.process.Environ.Map.init(allocator);
            defer env.deinit();
            try env.put("HOME", path);
            try env.put("SIMPLEX_HOME", path);
            try env.put("PATH", "/usr/bin:/bin");
            var url_buf: [80]u8 = undefined;
            try env.put("SIMPLEX_BASE_URL", try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{endpoint.socket.address.getPort()}));
            if (resumed) try PromptStep.seed.runPrompt(tmp.dir, &endpoint, &env, false);
            try failure.runPrompt(tmp.dir, &endpoint, &env, resumed);
            try PromptStep.recover.runPrompt(tmp.dir, &endpoint, &env, resumed);
        }
    }
}

fn read(dir: std.Io.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(io, name, allocator, .limited(256 * 1024));
}

test "wake CLI: wake --due exits successfully on lock contention without opening the journal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const lock = try tmp.dir.createFile(io, "scheduler.lock", .{ .lock = .exclusive });
    defer lock.close(io);
    try tmp.dir.createDir(io, "delegations.jsonl", .default_dir);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try run(&env, &.{ "--due", "--assistant-dir", path }, 0);
}

const FakeProvider = struct {
    fn serve(server: *std.Io.net.Server) !void {
        for (0..2) |index| {
            const stream = try server.accept(io);
            defer stream.close(io);
            var read_buf: [8192]u8 = undefined;
            var write_buf: [2048]u8 = undefined;
            var reader = stream.reader(io, &read_buf);
            var writer = stream.writer(io, &write_buf);
            var http = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try http.receiveHead();
            try std.testing.expectEqualStrings("/v1/chat/completions", request.head.target);
            var body_buf: [4096]u8 = undefined;
            const body = try request.readerExpectNone(&body_buf).allocRemaining(allocator, .limited(64 * 1024));
            defer allocator.free(body);
            try std.testing.expect(std.mem.indexOf(u8, body, if (index == 0) "Finish timed worker" else "Ask for a decision") != null);
            try request.respond(if (index == 0)
                \\{"choices":[{"message":{"role":"assistant","content":"Headless result"},"finish_reason":"stop"}]}
            else
                \\{"choices":[{"message":{"role":"assistant","tool_calls":[{"id":"q1","type":"function","function":{"name":"codemode","arguments":"{\"code\":\"delegate.question('Proceed with the next step?')\"}"}}]},"finish_reason":"tool_calls"}]}
            , .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
        }
    }
};

test "wake CLI: wake --due executes due probes and workers and replays foreground work on attach" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", path);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("SIMPLEX_ASSISTANT_DIR", path);
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var endpoint = try addr.listen(io, .{ .reuse_address = true });
    defer endpoint.deinit(io);
    var url_buf: [80]u8 = undefined;
    try env.put("SIMPLEX_BASE_URL", try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{endpoint.socket.address.getPort()}));

    {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        defer store.closeCleanly();
        const now = store.nowMs();
        const wake: store_mod.WakeSpec = .{ .trigger = .{ .run_after_ms = now - 1 } };
        const jobs: []const store_mod.CreateJobOptions = &.{
            .{ .goal = "Ordinary interactive delegation", .model_name = "openai/fake" },
            .{ .goal = "Finish timed worker", .model_name = "openai/fake", .workflow = .{ .wake = wake } },
            .{ .goal = "Ask for a decision", .model_name = "openai/fake", .workflow = .{ .wake = wake } },
            .{ .goal = "Deliver to the main thread", .workflow = .{ .wake = .{ .target = .main, .trigger = wake.trigger } } },
            .{ .goal = "Observe a readiness marker", .workflow = .{ .wake = .{ .target = .main, .trigger = .{ .watch = .{
                .cmd = "printf 'probe executed' > probe-marker",
                .interval_ms = 5000,
                .timeout_ms = 60_000,
                .expect_exit = 0,
            } } } } },
            .{ .goal = "Do not fire a future worker", .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = now + 600_000 } } } },
            .{ .goal = "Do not replay an overdue wake", .workflow = .{ .wake = .{ .trigger = .{ .run_after_ms = now - 600_000 } } } },
        };
        for (jobs) |options| (try store.createJob(options)).deinit(allocator);
    }
    var fake = try io.concurrent(FakeProvider.serve, .{&endpoint});
    defer _ = fake.cancel(io) catch {};
    try run(&env, &.{"--due"}, 0);
    try fake.await(io);
    try run(&env, &.{"--due"}, 0);
    const marker = try read(tmp.dir, "probe-marker");
    defer allocator.free(marker);
    try std.testing.expectEqualStrings("probe executed", marker);

    var attached = try Store.open(allocator, io, tmp.dir);
    defer attached.deinit();
    try std.testing.expect(attached.is_scheduler_owner);
    const states = [_]store_mod.JobState{ .queued, .ready, .needs_you, .ready, .ready, .scheduled, .needs_you };
    const ids = [_][]const u8{ "#1", "#2", "#3", "#4", "#5", "#6", "#7" };
    for (ids, states) |id, state| {
        const job = (try attached.snapshotTranscript(id)).?;
        defer job.deinit(allocator);
        try std.testing.expectEqual(state, job.state);
        if (std.mem.eql(u8, id, "#2")) try std.testing.expectEqualStrings("Headless result", job.outcome);
        if (std.mem.eql(u8, id, "#3")) try std.testing.expectEqualStrings("Proceed with the next step?", job.blocker_text);
        if (std.mem.eql(u8, id, "#5")) {
            var probes: usize = 0;
            for (job.events) |event| {
                if (event.kind == .wake_probe) probes += 1;
            }
            try std.testing.expectEqual(1, probes);
        }
    }
    const pending = try attached.pendingReadyHandoffs();
    defer allocator.free(pending);
    defer for (pending) |event| event.deinit(allocator);
    try std.testing.expectEqual(2, pending.len);
    for (pending, [_][]const u8{ "dlg_4", "dlg_5" }) |event, id| {
        try std.testing.expectEqualStrings(id, event.id);
        try std.testing.expect(event.scheduled_wake);
    }
}

test "wake CLI: wake install-timer and uninstall-timer write and remove native units only at the override" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", path);
    try env.put("XDG_CONFIG_HOME", path);
    const state = try std.fs.path.join(allocator, &.{ path, "state & $path%" });
    defer allocator.free(state);
    const units = try std.fs.path.join(allocator, &.{ path, "units" });
    defer allocator.free(units);
    try run(&env, &.{ "install-timer", "--assistant-dir", state, "--unit-dir", units, "--interval", "0" }, 1);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "units", .{}));
    try run(&env, &.{ "install-timer", "--assistant-dir", state, "--unit-dir", units, "--interval", "37s" }, 0);
    const dir = try tmp.dir.openDir(io, "units", .{});
    defer dir.close(io);
    const native_units: []const []const u8 = if (builtin.os.tag == .macos) &.{"dev.simplex.wake.plist"} else &.{ "simplex-wake.timer", "simplex-wake.service" };
    for (native_units) |name| {
        const contents = try read(dir, name);
        defer allocator.free(contents);
        if (builtin.os.tag == .macos) {
            const plist = try std.fs.path.join(allocator, &.{ units, name });
            defer allocator.free(plist);
            const validation = try std.process.run(allocator, io, .{ .argv = &.{ "/usr/bin/plutil", "-lint", "--", plist } });
            defer allocator.free(validation.stdout);
            defer allocator.free(validation.stderr);
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, validation.term);
            try std.testing.expect(std.mem.indexOf(u8, contents, "<key>StartInterval</key><integer>37</integer>") != null);
            try std.testing.expect(std.mem.indexOf(u8, contents, "<string>wake</string><string>--due</string><string>--assistant-dir</string>") != null);
            try std.testing.expect(std.mem.indexOf(u8, contents, "state &amp; $path%</string>") != null);
        } else if (std.mem.endsWith(u8, name, ".timer")) {
            try std.testing.expect(std.mem.indexOf(u8, contents, "OnActiveSec=37s\nOnUnitInactiveSec=37s\n") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, contents, "Type=oneshot\nExecStart=\":/") != null);
            try std.testing.expect(std.mem.indexOf(u8, contents, "wake --due --assistant-dir \"") != null);
            try std.testing.expect(std.mem.indexOf(u8, contents, "state & $path%%\"") != null);
        }
    }
    try dir.writeFile(io, .{ .sub_path = "keep", .data = "unrelated file" });
    try run(&env, &.{ "uninstall-timer", "--unit-dir", units }, 0);
    try run(&env, &.{ "uninstall-timer", "--unit-dir", units }, 0);
    for (native_units) |name| try std.testing.expectError(error.FileNotFound, dir.access(io, name, .{}));
    try dir.access(io, "keep", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "Library", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "systemd", .{}));
}

const RecurringFakeProvider = struct {
    fn serve(server: *std.Io.net.Server) !void {
        const stream = try server.accept(io);
        defer stream.close(io);
        var read_buf: [8192]u8 = undefined;
        var write_buf: [2048]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        try std.testing.expectEqualStrings("/v1/chat/completions", request.head.target);
        var body_buf: [4096]u8 = undefined;
        const body = try request.readerExpectNone(&body_buf).allocRemaining(allocator, .limited(64 * 1024));
        defer allocator.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "Collect recurring health snapshot") != null);
        try request.respond(
            \\{"choices":[{"message":{"role":"assistant","content":"Recurring tick complete"},"finish_reason":"stop"}]}
        , .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
    }
};

test "wake CLI: wake --due fires a due recurring wake once, runs its child worker, and advances the standing schedule" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", path);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("SIMPLEX_ASSISTANT_DIR", path);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var endpoint = try addr.listen(io, .{ .reuse_address = true });
    defer endpoint.deinit(io);
    var url_buf: [80]u8 = undefined;
    try env.put("SIMPLEX_BASE_URL", try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{endpoint.socket.address.getPort()}));

    const due_before_ms = blk: {
        var store = try Store.open(allocator, io, tmp.dir);
        defer store.deinit();
        defer store.closeCleanly();
        const now = store.nowMs();
        const standing = try store.createJob(.{
            .title = "Recurring health snapshot",
            .goal = "Collect recurring health snapshot",
            .model_name = "openai/test-model",
            .workflow = .{
                .wake = .{
                    .missed_policy = .fire_once,
                    .trigger = .{
                        .every_ms = 60_000,
                        .run_after_ms = now - 180_000,
                    },
                },
            },
        });
        defer standing.deinit(allocator);
        break :blk now;
    };

    var server_thread = try std.Thread.spawn(.{}, RecurringFakeProvider.serve, .{&endpoint});
    var joined = false;
    errdefer if (!joined) server_thread.join();
    try run(&env, &.{ "--due", "--assistant-dir", path }, 0);
    server_thread.join();
    joined = true;

    try run(&env, &.{ "--due", "--assistant-dir", path }, 0);

    var attached = try Store.open(allocator, io, tmp.dir);
    defer attached.deinit();
    defer attached.closeCleanly();

    const standing_tr = (try attached.snapshotTranscript("dlg_1")).?;
    defer standing_tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.scheduled, standing_tr.state);
    try std.testing.expect(standing_tr.workflow.wake.?.trigger.run_after_ms.? > due_before_ms);

    const child_tr = (try attached.snapshotTranscript("dlg_2")).?;
    defer child_tr.deinit(allocator);
    try std.testing.expectEqualStrings("dlg_1", child_tr.parent_id.?);
    try std.testing.expectEqual(store_mod.JobState.ready, child_tr.state);
    try std.testing.expectEqualStrings("Recurring tick complete", child_tr.outcome);

    try std.testing.expect((try attached.snapshotTranscript("dlg_3")) == null);
}
