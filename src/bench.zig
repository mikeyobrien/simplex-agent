const std = @import("std");
const builtin = @import("builtin");
const app_mod = @import("tui/app.zig");
const chat_mod = @import("agent/chat.zig");
const codemode_mod = @import("agent/codemode.zig");
const event_log = @import("journal/event_log.zig");
const metrics = @import("metrics.zig");
const provider_mod = @import("providers/provider.zig");
const recall_mod = @import("journal/recall.zig");
const screen_mod = @import("tui/screen.zig");
const tool_card_mod = @import("tui/tool_card.zig");
const tools_mod = @import("agent/tools.zig");
const turn_worker_mod = @import("agent/turn_worker.zig");

const App = app_mod.App;
const Screen = screen_mod.Screen;
const Session = chat_mod.Session;
const TurnWorker = turn_worker_mod.TurnWorker;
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

fn drainBenchTurn(worker: *TurnWorker, session: *Session, app: *App, fds: []std.posix.pollfd) !void {
    while (worker.isBusy()) {
        _ = try std.posix.poll(fds, 50);
        _ = try worker.pollCompletion(session, app);
    }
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

        var worker = TurnWorker.init(alloc);
        defer worker.deinit();
        var fds = [1]std.posix.pollfd{.{ .fd = worker.wakeFd().?, .events = std.posix.POLL.IN, .revents = 0 }};

        const seed_steps = [_]provider_mod.ScriptedChatProvider.Step{.{ .reply = "Seed assistant response with realistic technical prose explaining invariants, offsets, and crash recovery details across multiple sentences so the history payload size is representative." }};
        for (0..history_turns) |i| {
            var seed_fake = provider_mod.ScriptedChatProvider.init(allocator, "bench", &seed_steps);
            defer seed_fake.deinit();
            const prompt = try std.fmt.allocPrint(allocator, "Turn {d}: inspect module state and summarize findings.", .{i});
            defer allocator.free(prompt);
            _ = app.addPendingSlice(prompt);
            _ = try worker.start(io, &session, &app, seed_fake.chatProvider());
            try drainBenchTurn(&worker, &session, &app, &fds);
        }

        const steps = [_]provider_mod.ScriptedChatProvider.Step{.{ .reply = "ok" }};
        var fake = provider_mod.ScriptedChatProvider.init(allocator, "bench", &steps);
        defer fake.deinit();

        _ = app.addPendingSlice("final submit check");
        ca.reset();
        const start = std.Io.Clock.awake.now(io);
        _ = try worker.start(io, &session, &app, fake.chatProvider());
        try drainBenchTurn(&worker, &session, &app, &fds);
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
    try benchRecallEfficiency(allocator, io);
    try benchCodemodeSandbox(allocator, io);
}

const BenchLexicalIndex = struct {
    const Posting = struct {
        session_idx: usize,
        offset: event_log.Offset,
        seq: u64,
    };

    session_ids: std.ArrayList([]u8) = .empty,
    postings: std.StringHashMapUnmanaged(std.ArrayList(Posting)) = .empty,

    fn deinit(self: *BenchLexicalIndex, allocator: std.mem.Allocator) void {
        for (self.session_ids.items) |sid| allocator.free(sid);
        self.session_ids.deinit(allocator);
        var it = self.postings.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            kv.value_ptr.deinit(allocator);
        }
        self.postings.deinit(allocator);
    }

    fn indexSession(self: *BenchLexicalIndex, allocator: std.mem.Allocator, io: std.Io, workspace: std.Io.Dir, sid: []const u8) !void {
        var log = try event_log.Log.openSharedReadOnly(allocator, io, workspace, sid);
        defer log.close();
        const session_idx = self.session_ids.items.len;
        try self.session_ids.ensureUnusedCapacity(allocator, 1);
        self.session_ids.appendAssumeCapacity(try allocator.dupe(u8, sid));

        for (log.entries.items) |entry| {
            if (entry.kind == .session_start or entry.kind == .execution or entry.kind == .recall_call or entry.kind == .recall_result) continue;
            const rec = log.read(allocator, entry.offset) catch continue;
            defer rec.deinit();
            const text: []const u8 = switch (rec.value.event) {
                .user_request => |r| r.text,
                .model_reply => |r| r.text,
                .bash_call => |c| c.command,
                .bash_result => |r| r.stdout,
                .execution_result => |r| r.value,
                .park_event => |p| p.message orelse "",
                else => "",
            };
            var tok_it = std.mem.tokenizeAny(u8, text, " \t\r\n.,:;()[]{}\"'`=/\\|-");
            while (tok_it.next()) |raw_tok| {
                if (raw_tok.len < 2 or raw_tok.len > 48) continue;
                var lower_buf: [48]u8 = undefined;
                for (raw_tok, 0..) |ch, i| lower_buf[i] = std.ascii.toLower(ch);
                const lower = lower_buf[0..raw_tok.len];
                const gop = try self.postings.getOrPut(allocator, lower);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try allocator.dupe(u8, lower);
                    gop.value_ptr.* = .empty;
                }
                const list = gop.value_ptr;
                if (list.items.len == 0 or list.items[list.items.len - 1].offset != entry.offset or list.items[list.items.len - 1].session_idx != session_idx) {
                    try list.append(allocator, .{ .session_idx = session_idx, .offset = entry.offset, .seq = entry.seq });
                }
            }
        }
    }

    fn lookup(self: *const BenchLexicalIndex, token_lower: []const u8) []const Posting {
        if (self.postings.get(token_lower)) |list| return list.items;
        return &.{};
    }
};

fn benchRecallEfficiency(allocator: std.mem.Allocator, io: std.Io) !void {
    const tmp_name = ".simplex-bench-recall-tmp";
    std.Io.Dir.cwd().deleteTree(io, tmp_name) catch {};
    try std.Io.Dir.cwd().createDir(io, tmp_name, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(io, tmp_name) catch {};

    var tmp_dir = try std.Io.Dir.cwd().openDir(io, tmp_name, .{ .iterate = true });
    defer tmp_dir.close(io);

    const branches = [_][]const u8{ "main", "feat-auth", "fix-parser" };
    const session_count: usize = 12;
    const turns_per_session: usize = 15;

    var target_sid: []u8 = &.{};
    defer if (target_sid.len > 0) allocator.free(target_sid);
    var target_turn_id: event_log.Offset = 0;
    var target_res_off: event_log.Offset = 0;
    var target_res_seq: u64 = 0;
    var target_blob_path: []u8 = &.{};
    defer if (target_blob_path.len > 0) allocator.free(target_blob_path);
    var target_ts_ms: i64 = 0;
    var last_sid: []u8 = &.{};
    defer if (last_sid.len > 0) allocator.free(last_sid);

    var big_stdout: std.ArrayList(u8) = .empty;
    defer big_stdout.deinit(allocator);
    for (0..500) |line_i| {
        try big_stdout.print(allocator, "[auth-diag {d:0>3}] oauth token refresh check verbose padding line\n", .{line_i});
    }
    try big_stdout.appendSlice(allocator, "EVIDENCE_TAIL_MARKER: oauth_token_refresh_root_cause=clock_skew_47s\n");

    const base_ts_ms: i64 = 1_760_000_000_000;
    for (0..session_count) |s_idx| {
        var sid_buf: [32]u8 = undefined;
        const sid = try std.fmt.bufPrint(&sid_buf, "bench-sess-{d:0>2}", .{s_idx});
        const branch = branches[s_idx % branches.len];
        var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp_dir, .{
            .session_id = sid,
            .git_branch = branch,
            .git_head = "abc123456789",
            .provider = "scripted",
            .model = "bench-model",
        });
        defer writer.close();

        if (s_idx + 1 == session_count) {
            if (last_sid.len > 0) allocator.free(last_sid);
            last_sid = try allocator.dupe(u8, sid);
        }

        for (0..turns_per_session) |t_idx| {
            const ts_ms = base_ts_ms + @as(i64, @intCast((s_idx * 100 + t_idx) * 1000));
            const is_target = (s_idx == 7 and t_idx == 10);
            const is_decoy = (t_idx == 10 and s_idx != 7);

            const req_text = if (is_target)
                "Diagnose oauth token refresh failure on feat-auth branch"
            else if (is_decoy)
                "Review oauth token refresh documentation and notes"
            else
                "Routine workspace check and build verification";

            const req_off = try writer.log.?.append(.{
                .session = writer.session,
                .timestamp_ms = ts_ms,
                .event = .{ .user_request = .{ .text = req_text } },
            });
            const rep_off = try writer.log.?.append(.{
                .session = writer.session,
                .timestamp_ms = ts_ms + 10,
                .event = .{ .model_reply = .{ .model = "bench-model", .kind = .tool_calls, .text = "", .request = req_off } },
            });
            const exec_off = try writer.log.?.append(.{
                .session = writer.session,
                .timestamp_ms = ts_ms + 20,
                .event = .{ .execution = .{ .reply = rep_off } },
            });
            const call_off = try writer.log.?.append(.{
                .session = writer.session,
                .timestamp_ms = ts_ms + 30,
                .event = .{ .bash_call = .{
                    .execution = exec_off,
                    .command = if (is_target) "./scripts/auth_diag.sh --verbose" else "zig build test",
                } },
            });

            if (is_target) {
                target_blob_path = try event_log.writeBlob(allocator, io, tmp_dir, big_stdout.items);
                target_res_off = try writer.log.?.append(.{
                    .session = writer.session,
                    .timestamp_ms = ts_ms + 40,
                    .event = .{ .bash_result = .{
                        .call = call_off,
                        .exit_code = 1,
                        .stdout = "oauth token refresh failed (see full log)\n",
                        .stderr = "",
                        .stdout_bytes = big_stdout.items.len,
                        .stderr_bytes = 0,
                        .stdout_blob = target_blob_path,
                        .stdout_truncated = true,
                    } },
                });
                const p = try writer.log.?.read(allocator, target_res_off);
                defer p.deinit();
                target_res_seq = p.value.seq;
                target_sid = try allocator.dupe(u8, sid);
                target_turn_id = req_off;
                target_ts_ms = ts_ms;
            } else {
                _ = try writer.log.?.append(.{
                    .session = writer.session,
                    .timestamp_ms = ts_ms + 40,
                    .event = .{ .bash_result = .{
                        .call = call_off,
                        .exit_code = 0,
                        .stdout = if (is_decoy) "oauth token refresh docs ok\n" else "all tests passed\n",
                        .stderr = "",
                    } },
                });
            }

            _ = try writer.log.?.append(.{
                .session = writer.session,
                .timestamp_ms = ts_ms + 50,
                .event = .{ .model_reply = .{
                    .model = "bench-model",
                    .kind = .answer,
                    .text = if (is_target) "Captured failing oauth token refresh output." else "Checked.",
                    .request = req_off,
                    .final = true,
                } },
            });
        }
    }

    const reps: usize = 25;
    const s_unfiltered = try allocator.alloc(u64, reps);
    defer allocator.free(s_unfiltered);
    const s_branch_kind = try allocator.alloc(u64, reps);
    defer allocator.free(s_branch_kind);
    const s_session_kind = try allocator.alloc(u64, reps);
    defer allocator.free(s_session_kind);
    const s_indexed = try allocator.alloc(u64, reps);
    defer allocator.free(s_indexed);

    const e_event = try allocator.alloc(u64, reps);
    defer allocator.free(e_event);
    const e_window = try allocator.alloc(u64, reps);
    defer allocator.free(e_window);
    const e_turn = try allocator.alloc(u64, reps);
    defer allocator.free(e_turn);
    const e_blob = try allocator.alloc(u64, reps);
    defer allocator.free(e_blob);
    const e_bash_full = try allocator.alloc(u64, reps);
    defer allocator.free(e_bash_full);

    var index = BenchLexicalIndex{};
    defer index.deinit(allocator);
    const idx_build_start = std.Io.Clock.awake.now(io);
    const all_ids = try event_log.listSessionIds(allocator, io, tmp_dir);
    defer {
        for (all_ids) |id| allocator.free(id);
        allocator.free(all_ids);
    }
    for (all_ids) |id| try index.indexSession(allocator, io, tmp_dir, id);
    const idx_build_ns = elapsedNs(io, idx_build_start);

    var inc_index = BenchLexicalIndex{};
    defer inc_index.deinit(allocator);
    const idx_inc_start = std.Io.Clock.awake.now(io);
    try inc_index.indexSession(allocator, io, tmp_dir, last_sid);
    const idx_inc_ns = elapsedNs(io, idx_inc_start);

    for (0..reps) |r| {
        {
            const st0 = std.Io.Clock.awake.now(io);
            const hits = try recall_mod.search(allocator, io, tmp_dir, .{ .query = "oauth token refresh", .limit = 5 });
            s_unfiltered[r] = elapsedNs(io, st0);
            for (hits) |h| h.deinit(allocator);
            allocator.free(hits);
        }
        {
            const st0 = std.Io.Clock.awake.now(io);
            const hits = try recall_mod.search(allocator, io, tmp_dir, .{
                .query = "oauth token refresh",
                .git_branch = "feat-auth",
                .kind = .bash_result,
                .after_ms = target_ts_ms - 5000,
                .before_ms = target_ts_ms + 5000,
                .limit = 5,
            });
            s_branch_kind[r] = elapsedNs(io, st0);
            if (hits.len == 0 or hits[0].offset != target_res_off) return error.UnexpectedRecallResult;
            for (hits) |h| h.deinit(allocator);
            allocator.free(hits);
        }
        {
            const st0 = std.Io.Clock.awake.now(io);
            const hits = try recall_mod.search(allocator, io, tmp_dir, .{
                .query = "oauth token refresh",
                .session_id = target_sid,
                .kind = .bash_result,
                .limit = 5,
            });
            s_session_kind[r] = elapsedNs(io, st0);
            if (hits.len == 0 or hits[0].offset != target_res_off) return error.UnexpectedRecallResult;
            for (hits) |h| h.deinit(allocator);
            allocator.free(hits);
        }
        {
            const st0 = std.Io.Clock.awake.now(io);
            const postings = index.lookup("oauth");
            var matched = false;
            for (postings) |p| {
                if (p.offset == target_res_off and p.seq == target_res_seq) {
                    matched = true;
                    break;
                }
            }
            s_indexed[r] = elapsedNs(io, st0);
            if (!matched) return error.UnexpectedRecallResult;
        }
        {
            const st0 = std.Io.Clock.awake.now(io);
            const ev = try recall_mod.readEvent(allocator, io, tmp_dir, target_sid, target_res_off);
            e_event[r] = elapsedNs(io, st0);
            ev.deinit(allocator);
        }
        {
            const st0 = std.Io.Clock.awake.now(io);
            const win = try recall_mod.readWindow(allocator, io, tmp_dir, target_sid, target_res_seq, 1, 1);
            e_window[r] = elapsedNs(io, st0);
            for (win) |ev| ev.deinit(allocator);
            allocator.free(win);
        }
        {
            const st0 = std.Io.Clock.awake.now(io);
            const turn = try recall_mod.readTurn(allocator, io, tmp_dir, target_sid, target_turn_id);
            e_turn[r] = elapsedNs(io, st0);
            for (turn) |ev| ev.deinit(allocator);
            allocator.free(turn);
        }
        {
            const st0 = std.Io.Clock.awake.now(io);
            const ev = try recall_mod.readEvent(allocator, io, tmp_dir, target_sid, target_res_off);
            defer ev.deinit(allocator);
            const out = try recall_mod.readBashOutput(allocator, io, tmp_dir, ev.parsed.value);
            e_blob[r] = elapsedNs(io, st0);
            defer out.deinit(allocator);
            if (std.mem.indexOf(u8, out.stdout, "EVIDENCE_TAIL_MARKER") == null) return error.UnexpectedRecallResult;
        }
        {
            var never_cancel = std.atomic.Value(bool).init(false);
            const st0 = std.Io.Clock.awake.now(io);
            const cmd_session = try std.fmt.allocPrint(allocator, "cat .simplex/sessions/{s}.jsonl", .{target_sid});
            defer allocator.free(cmd_session);
            const cmd_blob = try std.fmt.allocPrint(allocator, "cat {s}", .{target_blob_path});
            defer allocator.free(cmd_blob);
            const r1 = try tools_mod.runBashWithWorkspace(allocator, io, cmd_session, &never_cancel, tmp_dir);
            defer r1.deinit(allocator);
            const r2 = try tools_mod.runBashWithWorkspace(allocator, io, cmd_blob, &never_cancel, tmp_dir);
            defer r2.deinit(allocator);
            e_bash_full[r] = elapsedNs(io, st0);
        }
    }

    var baseline_round_trips: usize = 0;
    var baseline_bytes_to_model: usize = 0;
    {
        const arg1 = "{\"code\":\"return recall('oauth token refresh', 5);\"}";
        const arg2 = try std.fmt.allocPrint(allocator, "{{\"code\":\"return bash('cat .simplex/sessions/{s}.jsonl').stdout;\"}}", .{target_sid});
        defer allocator.free(arg2);
        const arg3 = try std.fmt.allocPrint(allocator, "{{\"code\":\"return bash('cat {s}').stdout;\"}}", .{target_blob_path});
        defer allocator.free(arg3);

        const c1 = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{ .id = "r_base_1", .name = "codemode", .arguments = arg1 }};
        const c2 = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{ .id = "r_base_2", .name = "codemode", .arguments = arg2 }};
        const c3 = [_]provider_mod.ScriptedChatProvider.ScriptedToolCall{.{ .id = "r_base_3", .name = "codemode", .arguments = arg3 }};
        const final_answer = try std.fmt.allocPrint(allocator, "{s}#{d}@{d} EVIDENCE_TAIL_MARKER", .{ target_sid, target_res_seq, target_res_off });
        defer allocator.free(final_answer);

        const steps = [_]provider_mod.ScriptedChatProvider.Step{
            .{ .tool_calls = .{ .text = "", .tool_calls = &c1 } },
            .{ .tool_calls = .{ .text = "", .tool_calls = &c2 } },
            .{ .tool_calls = .{ .text = "", .tool_calls = &c3 } },
            .{ .reply = final_answer },
        };
        var fake = provider_mod.ScriptedChatProvider.init(allocator, "bench-scripted", &steps);
        defer fake.deinit();

        var journal = try event_log.SessionWriter.open(allocator, io, tmp_dir);
        defer journal.close();
        var app = App.init(allocator);
        defer app.deinit();
        var session = Session.init(allocator);
        defer session.deinit();
        session.tools = &tools_mod.codemode_tools;
        try session.attachJournal(&app, &journal);
        var worker = TurnWorker.init(allocator);
        defer worker.deinit();

        _ = app.addPendingSlice("Find oauth token refresh root cause on feat-auth");
        _ = try worker.start(io, &session, &app, fake.chatProvider());
        var fds = [1]std.posix.pollfd{.{ .fd = worker.wakeFd().?, .events = std.posix.POLL.IN, .revents = 0 }};
        while (worker.isBusy()) {
            _ = try std.posix.poll(&fds, 50);
            _ = try worker.pollCompletion(&session, &app);
        }
        baseline_round_trips = fake.recordedCount();
        const last_req = fake.recordedMessages(baseline_round_trips - 1);
        for (last_req) |msg| {
            if (msg.role == .tool) baseline_bytes_to_model += msg.content.len;
        }
    }

    var structured_bytes_to_model: usize = 0;
    const structured_round_trips: usize = 2;
    {
        const hits = try recall_mod.search(allocator, io, tmp_dir, .{
            .query = "oauth token refresh",
            .git_branch = "feat-auth",
            .kind = .bash_result,
            .after_ms = target_ts_ms - 5000,
            .before_ms = target_ts_ms + 5000,
            .limit = 1,
        });
        defer {
            for (hits) |h| h.deinit(allocator);
            allocator.free(hits);
        }
        const win = try recall_mod.readWindow(allocator, io, tmp_dir, hits[0].session_id, hits[0].seq, 1, 1);
        defer {
            for (win) |ev| ev.deinit(allocator);
            allocator.free(win);
        }
        const full_out = try recall_mod.readBashOutput(allocator, io, tmp_dir, win[1].parsed.value);
        defer full_out.deinit(allocator);
        const tail_start = if (full_out.stdout.len > 256) full_out.stdout.len - 256 else 0;
        const bounded_payload = try std.fmt.allocPrint(
            allocator,
            "{{\"sessionId\":\"{s}\",\"seq\":{d},\"offset\":{d},\"windowCount\":{d},\"tail\":\"{s}\"}}",
            .{ hits[0].session_id, hits[0].seq, hits[0].offset, win.len, std.mem.trimEnd(u8, full_out.stdout[tail_start..], "\n") },
        );
        defer allocator.free(bounded_payload);
        structured_bytes_to_model = bounded_payload.len;
    }

    const st_unfilt = computeStats(s_unfiltered);
    const st_bkind = computeStats(s_branch_kind);
    const st_skind = computeStats(s_session_kind);
    const st_idx = computeStats(s_indexed);
    const st_ev = computeStats(e_event);
    const st_win = computeStats(e_window);
    const st_turn = computeStats(e_turn);
    const st_blob = computeStats(e_blob);
    const st_bash = computeStats(e_bash_full);

    printFmt(
        allocator,
        io,
        "7. recall_efficiency ({d} sessions, {d} records, {d} reps):\n" ++
            "   search unfiltered:    p50={d:.1}us p95={d:.1}us\n" ++
            "   search branch+kind+t: p50={d:.1}us p95={d:.1}us\n" ++
            "   search session+kind:  p50={d:.1}us p95={d:.1}us\n" ++
            "   search lexical index: p50={d:.2}us p95={d:.2}us (build={d:.1}us inc_1sess={d:.1}us)\n" ++
            "   expand readEvent:     p50={d:.1}us p95={d:.1}us\n" ++
            "   expand readWindow±1:  p50={d:.1}us p95={d:.1}us\n" ++
            "   expand readTurn:      p50={d:.1}us p95={d:.1}us\n" ++
            "   expand readBashBlob:  p50={d:.1}us p95={d:.1}us\n" ++
            "   expand bash cat+blob: p50={d:.1}us p95={d:.1}us\n" ++
            "   scripted workflow:    baseline={d} trips / {d}B  vs  structured+bounded={d} trips / {d}B\n",
        .{
            session_count,
            session_count * (1 + turns_per_session * 6),
            reps,
            @as(f64, @floatFromInt(st_unfilt.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_unfilt.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_bkind.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_bkind.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_skind.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_skind.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_idx.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_idx.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(idx_build_ns)) / 1000.0,
            @as(f64, @floatFromInt(idx_inc_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_ev.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_ev.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_win.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_win.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_turn.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_turn.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_blob.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_blob.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_bash.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_bash.p95_ns)) / 1000.0,
            baseline_round_trips,
            baseline_bytes_to_model,
            structured_round_trips,
            structured_bytes_to_model,
        },
    );
}

fn benchCodemodeSandbox(allocator: std.mem.Allocator, io: std.Io) !void {
    const pure_warmup: usize = 10;
    const pure_reps: usize = 100;
    const file_warmup: usize = 5;
    const file_reps: usize = 50;

    var rand_bytes: [8]u8 = undefined;
    io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(allocator, "/tmp/simplex-bench-cm-{s}", .{&rand_hex});
    defer allocator.free(tmp_path);

    try std.Io.Dir.cwd().createDirPath(io, tmp_path);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_path) catch {};

    const tmp_dir = try std.Io.Dir.openDirAbsolute(io, tmp_path, .{ .iterate = true });
    defer tmp_dir.close(io);

    const cancelled = std.atomic.Value(bool).init(false);
    const pure_code =
        \\const rows = [];
        \\for (let i = 0; i < 64; i++) rows.push({ id: i, ok: i % 2 === 0 });
        \\const even = rows.filter(r => r.ok);
        \\return { total: rows.length, even: even.length, last: even[even.length - 1].id };
    ;
    const file_code =
        \\const payload = "line-0\nline-1\nline-2\nline-3\n".repeat(32);
        \\writeFile("bench-roundtrip.txt", payload);
        \\const got = readFile("bench-roundtrip.txt");
        \\return { bytes: got.length, match: got === payload };
    ;

    for (0..pure_warmup) |_| {
        const exec_res = try codemode_mod.execute(allocator, io, pure_code, .{
            .workspace = tmp_dir,
            .cancelled = &cancelled,
        });
        exec_res.deinit(allocator);
    }

    var counting = CountingAllocator{ .child = allocator };
    const pure_samples = try allocator.alloc(u64, pure_reps);
    defer allocator.free(pure_samples);

    var total_allocs: u64 = 0;
    var total_bytes: u64 = 0;
    for (0..pure_reps) |i| {
        counting.reset();
        const start = std.Io.Clock.awake.now(io);
        const exec_res = try codemode_mod.execute(counting.allocator(), io, pure_code, .{
            .workspace = tmp_dir,
            .cancelled = &cancelled,
        });
        pure_samples[i] = elapsedNs(io, start);
        if (exec_res.failed) return error.BenchmarkFailed;
        exec_res.deinit(counting.allocator());
        total_allocs += counting.alloc_count;
        total_bytes += counting.alloc_bytes;
    }

    for (0..file_warmup) |_| {
        const exec_res = try codemode_mod.execute(allocator, io, file_code, .{
            .workspace = tmp_dir,
            .cancelled = &cancelled,
        });
        exec_res.deinit(allocator);
    }

    const file_samples = try allocator.alloc(u64, file_reps);
    defer allocator.free(file_samples);
    for (0..file_reps) |i| {
        const start = std.Io.Clock.awake.now(io);
        const exec_res = try codemode_mod.execute(allocator, io, file_code, .{
            .workspace = tmp_dir,
            .cancelled = &cancelled,
        });
        file_samples[i] = elapsedNs(io, start);
        if (exec_res.failed) return error.BenchmarkFailed;
        exec_res.deinit(allocator);
    }

    const st_pure = computeStats(pure_samples);
    const st_file = computeStats(file_samples);
    printFmt(
        allocator,
        io,
        "8. codemode_sandbox_exec (pure JS {d} reps, file roundtrip {d} reps):\n" ++
            "   pure_js_eval:         p50={d:.1}us p95={d:.1}us mean={d:.1}us allocs/exec={d} bytes/exec={d}\n" ++
            "   file_write_read:      p50={d:.1}us p95={d:.1}us mean={d:.1}us\n",
        .{
            pure_reps,
            file_reps,
            @as(f64, @floatFromInt(st_pure.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_pure.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_pure.mean_ns)) / 1000.0,
            total_allocs / pure_reps,
            total_bytes / pure_reps,
            @as(f64, @floatFromInt(st_file.p50_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_file.p95_ns)) / 1000.0,
            @as(f64, @floatFromInt(st_file.mean_ns)) / 1000.0,
        },
    );
}
