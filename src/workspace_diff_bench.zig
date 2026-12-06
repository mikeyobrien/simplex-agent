const std = @import("std");
const builtin = @import("builtin");
const diff = @import("agent/workspace_diff.zig");
const Io = std.Io;
const Dir = Io.Dir;

const Scenario = enum { noop, one, hundred, generated };

const Sample = struct {
    disabled_us: i96,
    added_us: i96,
    preview_us: i96,
    cached_us: i96,
    store_bytes: u64,
    payload_budget_bytes: usize,
    preview_bytes: usize,
    preview_lines: usize,
    files: usize,
    oversized: usize,
    truncated: bool,
    bench_rss_bytes: u64,
    git_rss_bytes: u64,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 6) return error.ExpectedWorkspaceStoreScenarioAndIterations;
    const workspace = try Dir.cwd().openDir(io, args[1], .{});
    defer workspace.close(io);
    const parent = try Dir.cwd().openDir(io, args[2], .{});
    defer parent.close(io);
    const scenario = std.meta.stringToEnum(Scenario, args[3]) orelse return error.InvalidScenario;
    const iterations = try std.fmt.parseInt(usize, args[4], 10);
    const capture_ms = try std.fmt.parseInt(i64, args[5], 10);
    const generated_before = try allocator.alloc(u8, 4 * 1024 * 1024);
    defer allocator.free(generated_before);
    const generated_after = try allocator.alloc(u8, generated_before.len);
    defer allocator.free(generated_after);
    @memset(generated_before, 'a');
    @memset(generated_after, 'b');

    var buffer: [4096]u8 = undefined;
    var output = Io.File.stdout().writer(io, &buffer);
    for (0..iterations) |_| {
        const disabled_start = Io.Clock.awake.now(io);
        try edit(io, workspace, scenario, true, generated_after);
        const disabled_us = elapsedUs(io, disabled_start);
        try edit(io, workspace, scenario, false, generated_before);

        const enabled_start = Io.Clock.awake.now(io);
        var session = try diff.Session.init(allocator, io, workspace, parent, .{ .capture_ms = capture_ms });
        defer session.deinit();
        try session.captureBefore();
        try edit(io, workspace, scenario, true, generated_after);
        try session.captureAfter();
        const summary = try session.summary();
        const added_us = elapsedUs(io, enabled_start) - disabled_us;

        const preview_start = Io.Clock.awake.now(io);
        const preview = try session.preview();
        const preview_us = elapsedUs(io, preview_start);
        const cached_start = Io.Clock.awake.now(io);
        const cached = try session.preview();
        const cached_us = elapsedUs(io, cached_start);
        if (cached.patch.ptr != preview.patch.ptr) return error.PreviewNotCached;
        const expected: usize = switch (scenario) {
            .noop => 0,
            .one, .generated => 1,
            .hundred => 100,
        };
        if (summary.files != expected) return error.UnexpectedChangeCount;
        const sample: Sample = .{
            .disabled_us = disabled_us,
            .added_us = added_us,
            .preview_us = preview_us,
            .cached_us = cached_us,
            .store_bytes = try storeBytes(allocator, io, parent, &session.name),
            .payload_budget_bytes = session.payload_bytes,
            .preview_bytes = preview.patch.len,
            .preview_lines = std.mem.count(u8, preview.patch, "\n"),
            .files = summary.files,
            .oversized = session.after.?.coverage.oversized,
            .truncated = preview.truncated,
            .bench_rss_bytes = peakRss(std.c.rusage.SELF),
            .git_rss_bytes = peakRss(std.c.rusage.CHILDREN),
        };
        try std.json.Stringify.value(sample, .{}, &output.interface);
        try output.interface.writeByte('\n');
        try output.interface.flush();
        try edit(io, workspace, scenario, false, generated_before);
    }
}

fn elapsedUs(io: Io, start: Io.Timestamp) i96 {
    return @divTrunc(start.durationTo(Io.Clock.awake.now(io)).nanoseconds, 1000);
}

fn edit(io: Io, workspace: Dir, scenario: Scenario, changed: bool, generated: []const u8) !void {
    const text = if (changed) "first\nchanged\nthird\n" else "first\noriginal\nthird\n";
    switch (scenario) {
        .noop => {},
        .generated => try workspace.writeFile(io, .{ .sub_path = "generated", .data = generated }),
        .one, .hundred => {
            const count: usize = if (scenario == .one) 1 else 100;
            for (0..count) |i| {
                var buffer: [64]u8 = undefined;
                const path = try std.fmt.bufPrint(&buffer, "d000/{d:0>6}.txt", .{i});
                try workspace.writeFile(io, .{ .sub_path = path, .data = text });
            }
        },
    }
}

fn storeBytes(allocator: std.mem.Allocator, io: Io, parent: Dir, name: []const u8) !u64 {
    const dir = try parent.openDir(io, name, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var bytes: u64 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file) bytes += (try entry.dir.statFile(io, entry.basename, .{})).size;
    }
    return bytes;
}

fn peakRss(who: c_int) u64 {
    var usage: std.c.rusage = undefined;
    if (std.c.getrusage(who, &usage) != 0) return 0;
    const rss: u64 = @intCast(usage.maxrss);
    return if (builtin.os.tag == .linux) rss * 1024 else rss;
}
