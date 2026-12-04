const std = @import("std");
const builtin = @import("builtin");
const app_mod = @import("app.zig");
const chat_mod = @import("chat.zig");
const event_log = @import("event_log.zig");
const metrics = @import("metrics.zig");
const provider_mod = @import("provider.zig");
const screen_mod = @import("screen.zig");
const tool_card_mod = @import("tool_card.zig");

const App = app_mod.App;
const Screen = screen_mod.Screen;
const Session = chat_mod.Session;
const TurnWorker = chat_mod.TurnWorker;
const Window = app_mod.Window;

const CountingAllocator = struct {
    child: std.mem.Allocator,
    alloc_count: u64 = 0,
    alloc_bytes: u64 = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn reset(self: *CountingAllocator) void {
        self.alloc_count = 0;
        self.alloc_bytes = 0;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawAlloc(len, alignment, ret_addr);
        if (res != null) {
            self.alloc_count += 1;
            self.alloc_bytes += len;
        }
        return res;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok and new_len > memory.len) {
            self.alloc_bytes += new_len - memory.len;
        }
        return ok;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (res != null and new_len > memory.len) {
            self.alloc_count += 1;
            self.alloc_bytes += new_len - memory.len;
        }
        return res;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

const CountingIo = struct {
    base: std.Io,
    read_calls: u64 = 0,
    bytes_read: u64 = 0,

    fn readPositional(
        ctx: ?*anyopaque,
        file: std.Io.File,
        data: []const []u8,
        offset: u64,
    ) std.Io.File.ReadPositionalError!usize {
        const self: *CountingIo = @ptrCast(@alignCast(ctx));
        self.read_calls += 1;
        const n = try self.base.vtable.fileReadPositional(self.base.userdata, file, data, offset);
        self.bytes_read += n;
        return n;
    }
};

const Stats = struct {
    p50_ns: u64,
    p95_ns: u64,
    mean_ns: u64,
    min_ns: u64,
    max_ns: u64,
};

fn computeStats(samples: []u64) Stats {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    var sum: u128 = 0;
    for (samples) |s| sum += s;
    const p50_idx = samples.len / 2;
    const p95_idx = @min((samples.len * 95) / 100, samples.len - 1);
    return .{
        .p50_ns = samples[p50_idx],
        .p95_ns = samples[p95_idx],
        .mean_ns = @intCast(sum / samples.len),
        .min_ns = samples[0],
        .max_ns = samples[samples.len - 1],
    };
}

fn elapsedNs(io: std.Io, start: std.Io.Timestamp) u64 {
    const signed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    return if (signed > 0) @intCast(signed) else 0;
}

fn writeOut(io: std.Io, bytes: []const u8) void {
    var stdout = std.Io.File.stdout();
    var buf: [4096]u8 = undefined;
    var w = stdout.writer(io, &buf);
    w.interface.writeAll(bytes) catch {};
    w.interface.flush() catch {};
}

fn printFmt(allocator: std.mem.Allocator, io: std.Io, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrint(allocator, fmt, args) catch return;
    defer allocator.free(msg);
    writeOut(io, msg);
}

fn benchMultilineKeystroke(allocator: std.mem.Allocator, io: std.Io) !void {
    const repeats: usize = 200;
    const window: Window = .{ .rows = 40, .cols = 100 };

    var app = App.init(allocator);
    defer app.deinit();
    try app.setModelLabel("gpt-6.2-sol");
    app.setEffortLabel("medium");
    for (0..40) |_| {
        try app.appendEntry(.assistant_prose, "The agent persists each durable event before dispatching execution so replay never reruns side effects.");
    }

    var draft: std.ArrayList(u8) = .empty;
    defer draft.deinit(allocator);
    for (0..40) |i| {
        const line = try std.fmt.allocPrint(allocator, "line {d:0>2}: reviewing multiline composer wrap behavior across a long draft sentence.\n", .{i});
        defer allocator.free(line);
        try draft.appendSlice(allocator, line);
    }
    _ = app.addPendingSlice(draft.items);

    var screen = Screen.init(allocator);
    defer screen.deinit();
    _ = try screen.renderFrame(&app, window);

    var samples = try allocator.alloc(u64, repeats);
    defer allocator.free(samples);

    for (0..repeats) |i| {
        const start = std.Io.Clock.awake.now(io);
        if (i % 2 == 0) {
            app.addPendingByte('x');
        } else {
            app.backspace();
        }
        _ = try screen.renderFrame(&app, window);
        samples[i] = elapsedNs(io, start);
    }

    const st = computeStats(samples);
    printFmt(
        allocator,
        io,
        "1. keystroke_multiline_draft (40 lines, {d}B draft, {d} reps): p50={d:.1}us p95={d:.1}us mean={d:.1}us min={d:.1}us max={d:.1}us\n",
        .{
            draft.items.len,
            repeats,
            @as(f64, @floatFromInt(st.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.mean_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.min_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.max_ns)) / 1000.0,
        },
    );
}

fn benchSpinnerFrames(allocator: std.mem.Allocator, io: std.Io) !void {
    const repeats: usize = 500;
    const window: Window = .{ .rows = 40, .cols = 100 };

    var app = App.init(allocator);
    defer app.deinit();
    try app.setModelLabel("gpt-6.2-sol");
    app.setEffortLabel("medium");
    for (0..200) |i| {
        const msg = try std.fmt.allocPrint(allocator, "Entry {d}: The agent records the command before it starts the shell because replay needs the original decision.", .{i});
        defer allocator.free(msg);
        try app.appendEntry(.assistant_prose, msg);
    }
    app.setBusy(true);

    var screen = Screen.init(allocator);
    defer screen.deinit();
    _ = try screen.renderFrame(&app, window);

    var samples = try allocator.alloc(u64, repeats);
    defer allocator.free(samples);
    var total_bytes: u64 = 0;

    metrics.reset();
    metrics.enabled = true;
    defer metrics.enabled = false;

    for (0..repeats) |i| {
        const start = std.Io.Clock.awake.now(io);
        app.advanceSpinner();
        const frame = try screen.renderFrame(&app, window);
        samples[i] = elapsedNs(io, start);
        total_bytes += frame.len;
    }

    const st = computeStats(samples);
    const rows_per_frame = @as(f64, @floatFromInt(metrics.frame_rows_visited)) / @as(f64, @floatFromInt(repeats));
    const bytes_per_frame = @as(f64, @floatFromInt(total_bytes)) / @as(f64, @floatFromInt(repeats));
    printFmt(
        allocator,
        io,
        "2. spinner_only_frames (200 entries, 40x100, {d} reps): p50={d:.1}us p95={d:.1}us mean={d:.1}us rows/frame={d:.1} bytes/frame={d:.1}\n",
        .{
            repeats,
            @as(f64, @floatFromInt(st.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.mean_ns)) / 1000.0,
            rows_per_frame,
            bytes_per_frame,
        },
    );
}

fn benchStreamedMarkdown(allocator: std.mem.Allocator, io: std.Io) !void {
    const repeats: usize = 25;
    const chunks_count: usize = 48;

    var chunks = try allocator.alloc([]u8, chunks_count);
    defer {
        for (chunks) |ch| allocator.free(ch);
        allocator.free(chunks);
    }
    for (0..chunks_count) |i| {
        if (i % 4 == 0) {
            chunks[i] = try std.fmt.allocPrint(
                allocator,
                "## Section {d}\n\nThe runtime verifies **every durable checksum** before replaying `src/event_log.zig` because partial writes must truncate cleanly.\n\n",
                .{i / 4 + 1},
            );
        } else if (i % 4 == 1) {
            chunks[i] = try std.fmt.allocPrint(
                allocator,
                "- Check offset stability for record {d}\n- Verify `bash_call` links to `bash_result`\n\n",
                .{i},
            );
        } else if (i % 4 == 2) {
            chunks[i] = try std.fmt.allocPrint(
                allocator,
                "```zig\nconst offset_{d}: u64 = {d};\nif (offset_{d} > 0) return offset_{d};\n```\n\n",
                .{ i, i * 64, i, i },
            );
        } else {
            chunks[i] = try std.fmt.allocPrint(
                allocator,
                "Chunk {d} confirms that completed paragraphs stay stable while the tail grows incrementally across frames.\n\n",
                .{i},
            );
        }
    }

    var total_fixture_bytes: usize = 0;
    for (chunks) |ch| total_fixture_bytes += ch.len;

    var samples = try allocator.alloc(u64, repeats);
    defer allocator.free(samples);

    for (0..repeats) |rep| {
        var app = App.init(allocator);
        defer app.deinit();
        var acc: std.ArrayList(u8) = .empty;
        defer acc.deinit(allocator);

        const start = std.Io.Clock.awake.now(io);
        var stream_idx: ?usize = null;
        for (chunks) |ch| {
            try acc.appendSlice(allocator, ch);
            stream_idx = try app.upsertStreamingAssistant(stream_idx, acc.items);
            try app.prepareLayout(90);
        }
        samples[rep] = elapsedNs(io, start);
    }

    const st = computeStats(samples);
    printFmt(
        allocator,
        io,
        "3. streamed_markdown_reply ({d} chunks, {d}B, {d} reps): p50={d:.2}ms p95={d:.2}ms mean={d:.2}ms\n",
        .{
            chunks_count,
            total_fixture_bytes,
            repeats,
            @as(f64, @floatFromInt(st.p50_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(st.p95_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(st.mean_ns)) / 1_000_000.0,
        },
    );
}

fn benchLargeToolCardToggle(allocator: std.mem.Allocator, io: std.Io) !void {
    const repeats: usize = 100;
    const window: Window = .{ .rows = 40, .cols = 100 };

    var big_out: std.ArrayList(u8) = .empty;
    defer big_out.deinit(allocator);
    for (0..400) |i| {
        const line = try std.fmt.allocPrint(allocator, "test_case_{d:0>4}: verified durable checksum and replay order for record batch {d}\n", .{ i, i });
        defer allocator.free(line);
        try big_out.appendSlice(allocator, line);
    }

    var app = App.init(allocator);
    defer app.deinit();
    const card: tool_card_mod.ToolCard = .{
        .tool_name = try allocator.dupe(u8, "bash"),
        .reasoning = try allocator.dupe(u8, "`zig build test` to verify full suite"),
        .command = try allocator.dupe(u8, "zig build test --summary all"),
        .output = try allocator.dupe(u8, big_out.items),
        .state = .success,
        .exit_code = 0,
        .elapsed_ms = 420,
    };
    _ = try app.upsertToolCard(null, card);

    var screen = Screen.init(allocator);
    defer screen.deinit();
    _ = try screen.renderFrame(&app, window);

    var samples = try allocator.alloc(u64, repeats);
    defer allocator.free(samples);

    metrics.reset();
    metrics.enabled = true;
    defer metrics.enabled = false;

    for (0..repeats) |i| {
        const start = std.Io.Clock.awake.now(io);
        _ = app.toggleToolsExpanded();
        _ = try screen.renderFrame(&app, window);
        samples[i] = elapsedNs(io, start);
    }

    const st = computeStats(samples);
    const expanded_renders = repeats / 2;
    const bytes_per_expand = @as(f64, @floatFromInt(metrics.tool_output_bytes_scanned)) / @as(f64, @floatFromInt(expanded_renders));
    printFmt(
        allocator,
        io,
        "4. large_tool_card_toggle (400 lines, {d}B, {d} toggles): p50={d:.1}us p95={d:.1}us mean={d:.1}us scanned/expand={d:.0}B\n",
        .{
            big_out.items.len,
            repeats,
            @as(f64, @floatFromInt(st.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.mean_ns)) / 1000.0,
            bytes_per_expand,
        },
    );
}

fn benchJournalRecovery(allocator: std.mem.Allocator, io: std.Io) !void {
    const repeats: usize = 10;
    const turns: usize = 200;

    var rand_bytes: [8]u8 = undefined;
    io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(allocator, "/tmp/simplex-bench-{s}", .{&rand_hex});
    defer allocator.free(tmp_path);

    try std.Io.Dir.cwd().createDirPath(io, tmp_path);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_path) catch {};

    const tmp_dir = try std.Io.Dir.openDirAbsolute(io, tmp_path, .{ .iterate = true });
    defer tmp_dir.close(io);

    var record_count: usize = 0;
    {
        var log = try event_log.Log.openSession(allocator, io, tmp_dir, "bench-session");
        defer log.close();
        const session = try log.startSessionWithMeta(.{ .model = "bench-model", .git_branch = "main" });
        record_count += 1;
        for (0..turns) |i| {
            const req_txt = try std.fmt.allocPrint(allocator, "Turn {d}: inspect file and verify test suite output.", .{i});
            defer allocator.free(req_txt);
            const req = try log.append(.{ .session = session, .event = .{ .user_request = .{ .text = req_txt } } });
            const reply = try log.append(.{ .session = session, .event = .{ .model_reply = .{
                .model = "bench-model",
                .kind = .codemode,
                .text = "",
                .request = req,
            } } });
            const exec = try log.append(.{ .session = session, .event = .{ .execution = .{ .reply = reply } } });
            const call = try log.append(.{ .session = session, .event = .{ .bash_call = .{
                .execution = exec,
                .command = "zig build test --summary all",
            } } });
            _ = try log.append(.{ .session = session, .event = .{ .bash_result = .{
                .call = call,
                .exit_code = 0,
                .stdout = "All 148 tests passed.\n",
                .stderr = "",
                .stdout_bytes = 22,
                .stderr_bytes = 0,
            } } });
            record_count += 5;
        }
    }

    var samples = try allocator.alloc(u64, repeats);
    defer allocator.free(samples);

    var total_read_calls: u64 = 0;
    var total_allocs: u64 = 0;
    var total_alloc_bytes: u64 = 0;

    for (0..repeats) |rep| {
        var counting_io: CountingIo = .{ .base = io };
        var vtable = io.vtable.*;
        vtable.fileReadPositional = CountingIo.readPositional;
        const wrapped_io: std.Io = .{ .userdata = &counting_io, .vtable = &vtable };

        var ca: CountingAllocator = .{ .child = allocator };
        const start = std.Io.Clock.awake.now(io);
        var reopened = try event_log.Log.openReadOnly(ca.allocator(), wrapped_io, tmp_dir, "bench-session");
        samples[rep] = elapsedNs(io, start);
        reopened.close();

        total_read_calls += counting_io.read_calls;
        total_allocs += ca.alloc_count;
        total_alloc_bytes += ca.alloc_bytes;
    }

    const st = computeStats(samples);
    printFmt(
        allocator,
        io,
        "5. journal_recovery ({d} records, {d} reps): p50={d:.1}us p95={d:.1}us reads/open={d} allocs/open={d} bytes/open={d}\n",
        .{
            record_count,
            repeats,
            @as(f64, @floatFromInt(st.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.p95_ns)) / 1000.0,
            total_read_calls / repeats,
            total_allocs / repeats,
            total_alloc_bytes / repeats,
        },
    );
}

fn benchSubmitWithHistory(allocator: std.mem.Allocator, io: std.Io) !void {
    const repeats: usize = 40;
    const history_turns: usize = 100;

    var samples = try allocator.alloc(u64, repeats);
    defer allocator.free(samples);
    var total_allocs: u64 = 0;
    var total_alloc_bytes: u64 = 0;

    for (0..repeats) |rep| {
        var ca: CountingAllocator = .{ .child = allocator };
        const alloc = ca.allocator();

        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(alloc);
        defer session.deinit();

        const seed_steps = [_]provider_mod.ScriptedChatProvider.Step{.{ .reply = "Seed assistant response with realistic technical prose explaining invariants, offsets, and crash recovery details across multiple sentences so the history payload size is representative." }};
        for (0..history_turns) |i| {
            var seed_fake = provider_mod.ScriptedChatProvider.init(allocator, "bench", &seed_steps);
            defer seed_fake.deinit();
            const prompt = try std.fmt.allocPrint(allocator, "Turn {d}: inspect module state and summarize findings.", .{i});
            defer allocator.free(prompt);
            _ = app.addPendingSlice(prompt);
            _ = try session.beginTurn(&app);
            try session.finishTurn(io, &app, seed_fake.chatProvider());
        }

        const steps = [_]provider_mod.ScriptedChatProvider.Step{.{ .reply = "ok" }};
        var fake = provider_mod.ScriptedChatProvider.init(allocator, "bench", &steps);
        defer fake.deinit();
        var worker = TurnWorker.init(alloc);
        defer worker.deinit();

        _ = app.addPendingSlice("final submit check");
        ca.reset();
        const start = std.Io.Clock.awake.now(io);
        _ = try worker.start(io, &session, &app, fake.chatProvider());
        var fds = [1]std.posix.pollfd{.{ .fd = worker.wakeFd().?, .events = std.posix.POLL.IN, .revents = 0 }};
        while (worker.isBusy()) {
            _ = try std.posix.poll(&fds, 50);
            _ = try worker.pollCompletion(&session, &app);
        }
        samples[rep] = elapsedNs(io, start);
        total_allocs += ca.alloc_count;
        total_alloc_bytes += ca.alloc_bytes;
    }

    const st = computeStats(samples);
    printFmt(
        allocator,
        io,
        "6. submit_to_provider ({d} msgs history, {d} reps): p50={d:.1}us p95={d:.1}us allocs/turn={d} bytes/turn={d}\n",
        .{
            history_turns * 2,
            repeats,
            @as(f64, @floatFromInt(st.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st.p95_ns)) / 1000.0,
            total_allocs / repeats,
            total_alloc_bytes / repeats,
        },
    );
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    printFmt(
        allocator,
        io,
        "simplex bench · zig {s} · optimize={s} · arch={s}-{s}\n",
        .{
            builtin.zig_version_string,
            @tagName(builtin.mode),
            @tagName(builtin.cpu.arch),
            @tagName(builtin.os.tag),
        },
    );

    try benchMultilineKeystroke(allocator, io);
    try benchSpinnerFrames(allocator, io);
    try benchStreamedMarkdown(allocator, io);
    try benchLargeToolCardToggle(allocator, io);
    try benchJournalRecovery(allocator, io);
    try benchSubmitWithHistory(allocator, io);
}
