const std = @import("std");
const builtin = @import("builtin");
const runner_mod = @import("runner.zig");
const Store = @import("store.zig").Store;

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;

pub const default_interval_seconds = 60;
const launchd_label = "dev.simplex.wake";
const launchd_file = launchd_label ++ ".plist";
const systemd_service = "simplex-wake.service";
const systemd_timer = "simplex-wake.timer";

pub fn runDue(allocator: Allocator, io: Io, store: Store, options: runner_mod.RunnerOptions) !void {
    try runDueFor(allocator, io, store, options, null);
}

pub fn runDueFor(allocator: Allocator, io: Io, store: Store, options: runner_mod.RunnerOptions, budget_ms: ?i64) !void {
    var runner = runner_mod.AssistantRunner.initWithStore(allocator, io, store, options);
    defer runner.deinit();

    const deadline = if (budget_ms) |ms|
        Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(ms), .clock = .awake })
    else
        null;
    var done: Io.Event = .unset;
    const watchdog = if (deadline) |limit|
        try std.Thread.spawn(.{}, stopAtDeadline, .{ &runner, &done, limit })
    else
        null;
    defer if (watchdog) |thread| {
        done.set(io);
        thread.join();
    };
    while (deadline == null or deadline.?.durationFromNow(io).raw.nanoseconds > 0) {
        if (!try runner.stepScheduled()) break;
    }
}

fn stopAtDeadline(runner: *runner_mod.AssistantRunner, done: *Io.Event, deadline: Io.Clock.Timestamp) void {
    done.waitTimeout(runner.io, .{ .deadline = deadline }) catch {
        runner.requestShutdown();
    };
}

pub const Platform = enum {
    launchd,
    systemd,

    pub fn native() !Platform {
        return switch (builtin.os.tag) {
            .macos => .launchd,
            .linux => .systemd,
            else => error.UnsupportedTimerPlatform,
        };
    }

    fn primaryUnitFile(self: Platform) []const u8 {
        return switch (self) {
            .launchd => launchd_file,
            .systemd => systemd_timer,
        };
    }

    fn unitFiles(self: Platform) []const []const u8 {
        return switch (self) {
            .launchd => &.{launchd_file},
            .systemd => &.{ systemd_timer, systemd_service },
        };
    }
};

pub const Timer = struct {
    executable: []const u8,
    assistant_path: []const u8,
    global_path: ?[]const u8 = null,
    interval_seconds: u32 = default_interval_seconds,
};

fn resolveRelativePath(allocator: Allocator, io: Io, maybe_path: ?[]const u8) !?[]u8 {
    const path = maybe_path orelse return null;
    if (std.fs.path.isAbsolute(path)) return null;
    var cwd: [std.fs.max_path_bytes]u8 = undefined;
    const len = try Dir.cwd().realPath(io, &cwd);
    return try std.fs.path.join(allocator, &.{ cwd[0..len], path });
}

pub fn install(allocator: Allocator, io: Io, env: *const std.process.Environ.Map, unit_override: ?[]const u8, timer: Timer) !void {
    const platform = try Platform.native();
    const path = unit_override orelse try defaultUnitPath(allocator, env, platform);
    defer if (unit_override == null) allocator.free(path);
    const dir = try Dir.cwd().createDirPathOpen(io, path, .{});
    defer dir.close(io);

    var settings = timer;
    const absolute_global = try resolveRelativePath(allocator, io, timer.global_path);
    defer if (absolute_global) |global| allocator.free(global);
    if (absolute_global) |global| settings.global_path = global;
    try writeUnits(allocator, io, dir, platform, settings);
    if (unit_override == null) try activate(allocator, io, platform, path);
}

pub fn uninstall(allocator: Allocator, io: Io, env: *const std.process.Environ.Map, unit_override: ?[]const u8) !void {
    const platform = try Platform.native();
    const path = unit_override orelse try defaultUnitPath(allocator, env, platform);
    defer if (unit_override == null) allocator.free(path);
    const dir = Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    if (unit_override == null) {
        dir.access(io, platform.primaryUnitFile(), .{}) catch |err| switch (err) {
            error.FileNotFound => return removeUnits(io, dir, platform),
            else => return err,
        };
        try deactivate(allocator, io, platform);
    }
    try removeUnits(io, dir, platform);
    if (unit_override == null and platform == .systemd) try reloadSystemd(allocator, io);
}

fn defaultUnitPath(allocator: Allocator, env: *const std.process.Environ.Map, platform: Platform) ![]u8 {
    if (platform == .systemd) {
        if (env.get("XDG_CONFIG_HOME")) |config| {
            if (std.fs.path.isAbsolute(config)) return std.fs.path.join(allocator, &.{ config, "systemd", "user" });
        }
    }
    const home = env.get("HOME") orelse return error.MissingHomeDirectory;
    if (!std.fs.path.isAbsolute(home)) return error.InvalidHomeDirectory;
    return std.fs.path.join(allocator, switch (platform) {
        .launchd => &.{ home, "Library", "LaunchAgents" },
        .systemd => &.{ home, ".config", "systemd", "user" },
    });
}

fn escape(allocator: Allocator, platform: Platform, path: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolute(path) or !std.unicode.utf8ValidateSlice(path)) return error.InvalidTimerPath;
    var result: Io.Writer.Allocating = .init(allocator);
    defer result.deinit();
    for (path) |byte| {
        if (std.ascii.isControl(byte)) return error.InvalidTimerPath;
        const replacement: ?[]const u8 = switch (platform) {
            .launchd => switch (byte) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                else => null,
            },
            .systemd => switch (byte) {
                '"' => "\\\"",
                '\\' => "\\\\",
                '%' => "%%",
                else => null,
            },
        };
        if (replacement) |text| try result.writer.writeAll(text) else try result.writer.writeByte(byte);
    }
    return result.toOwnedSlice();
}

fn writeUnit(io: Io, dir: Dir, name: []const u8, text: []const u8) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = .fromMode(0o644) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

fn renderLaunchdPlist(allocator: Allocator, exe: []const u8, state: []const u8, global: ?[]const u8, interval_seconds: u32) ![]u8 {
    const environment = if (global) |value| try std.fmt.allocPrint(allocator,
        \\<key>EnvironmentVariables</key>
        \\<dict><key>SIMPLEX_HOME</key><string>{s}</string></dict>
        \\
    , .{value}) else null;
    defer if (environment) |value| allocator.free(value);
    return std.fmt.allocPrint(allocator,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\<key>Label</key><string>dev.simplex.wake</string>
        \\<key>ProgramArguments</key>
        \\<array><string>{s}</string><string>wake</string><string>--due</string><string>--assistant-dir</string><string>{s}</string></array>
        \\<key>StartInterval</key><integer>{d}</integer>
        \\{s}</dict>
        \\</plist>
        \\
    , .{ exe, state, interval_seconds, environment orelse "" });
}

fn renderSystemdService(allocator: Allocator, exe: []const u8, state: []const u8, global: ?[]const u8) ![]u8 {
    const environment = if (global) |value| try std.fmt.allocPrint(allocator, "Environment=\"SIMPLEX_HOME={s}\"\n", .{value}) else null;
    defer if (environment) |value| allocator.free(value);
    return std.fmt.allocPrint(allocator,
        \\[Unit]
        \\Description=Run due Simplex Assistant wakes
        \\[Service]
        \\Type=oneshot
        \\ExecStart=":{s}" wake --due --assistant-dir "{s}"
        \\{s}
    , .{ exe, state, environment orelse "" });
}

fn renderSystemdTimer(allocator: Allocator, interval_seconds: u32) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\[Unit]
        \\Description=Check for due Simplex Assistant wakes
        \\[Timer]
        \\OnActiveSec={d}s
        \\OnUnitInactiveSec={d}s
        \\AccuracySec=1s
        \\Unit=simplex-wake.service
        \\[Install]
        \\WantedBy=timers.target
        \\
    , .{ interval_seconds, interval_seconds });
}

fn writeUnits(allocator: Allocator, io: Io, dir: Dir, platform: Platform, timer: Timer) !void {
    if (timer.interval_seconds == 0) return error.InvalidTimerInterval;
    const exe = try escape(allocator, platform, timer.executable);
    defer allocator.free(exe);
    const state = try escape(allocator, platform, timer.assistant_path);
    defer allocator.free(state);
    const global = if (timer.global_path) |path| try escape(allocator, platform, path) else null;
    defer if (global) |value| allocator.free(value);
    switch (platform) {
        .launchd => {
            const plist = try renderLaunchdPlist(allocator, exe, state, global, timer.interval_seconds);
            defer allocator.free(plist);
            try writeUnit(io, dir, launchd_file, plist);
        },
        .systemd => {
            const service = try renderSystemdService(allocator, exe, state, global);
            defer allocator.free(service);
            const schedule = try renderSystemdTimer(allocator, timer.interval_seconds);
            defer allocator.free(schedule);
            try writeUnit(io, dir, systemd_service, service);
            try writeUnit(io, dir, systemd_timer, schedule);
        },
    }
}

fn removeUnits(io: Io, dir: Dir, platform: Platform) !void {
    for (platform.unitFiles()) |name| dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn runManager(allocator: Allocator, io: Io, argv: []const []const u8, report_failure: bool) !bool {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(15), .clock = .awake } },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return true;
    if (report_failure) {
        var buffer: [1024]u8 = undefined;
        var stderr = Io.File.stderr().writer(io, &buffer);
        try stderr.interface.print("{s} {s}: {s}\n", .{ argv[0], argv[1], std.mem.trimEnd(u8, result.stderr, "\r\n") });
        try stderr.interface.flush();
    }
    return false;
}

fn requireManager(allocator: Allocator, io: Io, argv: []const []const u8) !void {
    if (!try runManager(allocator, io, argv, true)) return error.TimerManagerFailed;
}

fn activate(allocator: Allocator, io: Io, platform: Platform, unit_path: []const u8) !void {
    switch (platform) {
        .launchd => {
            try deactivate(allocator, io, platform);
            const domain = try std.fmt.allocPrint(allocator, "gui/{d}", .{std.c.getuid()});
            defer allocator.free(domain);
            const plist = try std.fs.path.join(allocator, &.{ unit_path, launchd_file });
            defer allocator.free(plist);
            try requireManager(allocator, io, &.{ "/bin/launchctl", "bootstrap", domain, plist });
        },
        .systemd => {
            try reloadSystemd(allocator, io);
            try requireManager(allocator, io, &.{ "systemctl", "--user", "enable", "--now", systemd_timer });
            try requireManager(allocator, io, &.{ "systemctl", "--user", "restart", systemd_timer });
        },
    }
}

fn deactivate(allocator: Allocator, io: Io, platform: Platform) !void {
    switch (platform) {
        .launchd => {
            const service = try std.fmt.allocPrint(allocator, "gui/{d}/" ++ launchd_label, .{std.c.getuid()});
            defer allocator.free(service);
            if (try runManager(allocator, io, &.{ "/bin/launchctl", "print", service }, false)) {
                try requireManager(allocator, io, &.{ "/bin/launchctl", "bootout", service });
            }
        },
        .systemd => try requireManager(allocator, io, &.{ "systemctl", "--user", "disable", "--now", systemd_timer }),
    }
}

fn reloadSystemd(allocator: Allocator, io: Io) !void {
    try requireManager(allocator, io, &.{ "systemctl", "--user", "daemon-reload" });
}

test "systemd units preserve literal paths and arm the oneshot on every interval" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeUnits(allocator, io, tmp.dir, .systemd, .{
        .executable = "/opt/Simplex Agent/bin/simplex-agent",
        .assistant_path = "/state/with \"quotes\" \\ & $dollar%",
        .global_path = "/cfg/%simplex",
        .interval_seconds = 37,
    });
    const service = try tmp.dir.readFileAlloc(io, "simplex-wake.service", allocator, .limited(4096));
    defer allocator.free(service);
    try std.testing.expectEqualStrings(
        \\[Unit]
        \\Description=Run due Simplex Assistant wakes
        \\[Service]
        \\Type=oneshot
        \\ExecStart=":/opt/Simplex Agent/bin/simplex-agent" wake --due --assistant-dir "/state/with \"quotes\" \\ & $dollar%%"
        \\Environment="SIMPLEX_HOME=/cfg/%%simplex"
        \\
    , service);
    const timer = try tmp.dir.readFileAlloc(io, "simplex-wake.timer", allocator, .limited(4096));
    defer allocator.free(timer);
    try std.testing.expectEqualStrings(
        \\[Unit]
        \\Description=Check for due Simplex Assistant wakes
        \\[Timer]
        \\OnActiveSec=37s
        \\OnUnitInactiveSec=37s
        \\AccuracySec=1s
        \\Unit=simplex-wake.service
        \\[Install]
        \\WantedBy=timers.target
        \\
    , timer);
    try removeUnits(io, tmp.dir, .systemd);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "simplex-wake.service", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "simplex-wake.timer", .{}));
}

test "a due pass at its deadline interrupts the probe and leaves it armed for another pass" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const store = blk: {
        var seeded = (try Store.openScheduler(allocator, io, tmp.dir)).?;
        errdefer seeded.deinit();
        const created = try seeded.createJob(.{ .goal = "Observe a slow probe", .workflow = .{ .wake = .{ .target = .main, .trigger = .{ .watch = .{
            .cmd = "touch started; sleep 8; touch finished",
            .interval_ms = 5000,
            .timeout_ms = 60_000,
            .probe_timeout_ms = 10_000,
        } } } } });
        created.deinit(allocator);
        break :blk seeded;
    };
    const started = Io.Clock.awake.now(io).toMilliseconds();
    try runDueFor(allocator, io, store, .{ .assistant_dir = tmp.dir, .workspace = tmp.dir, .environ_map = &env }, 1000);
    try std.testing.expect(Io.Clock.awake.now(io).toMilliseconds() - started < 7000);
    try tmp.dir.access(io, "started", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "finished", .{}));
    var attached = (try Store.openScheduler(allocator, io, tmp.dir)).?;
    defer attached.deinit();
    const transcript = (try attached.snapshotTranscript("#1")).?;
    defer transcript.deinit(allocator);
    try std.testing.expectEqual(.scheduled, transcript.state);
    for (transcript.events) |entry| try std.testing.expect(entry.kind != .wake_probe);
}

test "default due pass finishes scheduled probes cleanly without an artificial deadline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const store = blk: {
        var seeded = (try Store.openScheduler(allocator, io, tmp.dir)).?;
        errdefer seeded.deinit();
        const created = try seeded.createJob(.{ .goal = "Finish a due probe cleanly", .workflow = .{ .wake = .{ .target = .main, .trigger = .{ .watch = .{
            .cmd = "touch completed",
            .interval_ms = 5000,
            .timeout_ms = 60_000,
            .expect_exit = 0,
        } } } } });
        created.deinit(allocator);
        break :blk seeded;
    };
    try runDue(allocator, io, store, .{ .assistant_dir = tmp.dir, .workspace = tmp.dir, .environ_map = &env });
    try tmp.dir.access(io, "completed", .{});
    var attached = (try Store.openScheduler(allocator, io, tmp.dir)).?;
    defer attached.deinit();
    const transcript = (try attached.snapshotTranscript("#1")).?;
    defer transcript.deinit(allocator);
    try std.testing.expectEqual(.ready, transcript.state);
}
