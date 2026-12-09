const std = @import("std");

pub const max_agents_bytes: usize = 400;
pub const required_build_steps = [_][]const u8{ "zig build", "zig build test", "zig build lint-check" };

const max_file_bytes: usize = 2 * 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    var failures: usize = 0;
    failures += try checkAgentsMd(gpa, io, cwd);
    failures += try checkTasksMd(gpa, io, cwd);
    failures += try checkMcpDocs(gpa, io, cwd);

    if (failures > 0) {
        std.process.exit(1);
    }
}

fn checkAgentsMd(gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir) !usize {
    const data = readOptionalFile(gpa, io, cwd, "AGENTS.md") catch |err| {
        std.debug.print("agent-text-lint: failed reading AGENTS.md: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer if (data) |bytes| gpa.free(bytes);
    const body = data orelse return 0;

    var failures: usize = 0;
    if (body.len > max_agents_bytes) {
        std.debug.print(
            "agent-text-lint: AGENTS.md is {d} bytes; max is {d}\n",
            .{ body.len, max_agents_bytes },
        );
        failures += 1;
    }

    for (required_build_steps) |step| {
        if (std.mem.indexOf(u8, body, step) == null) {
            std.debug.print("agent-text-lint: AGENTS.md must mention `{s}`\n", .{step});
            failures += 1;
        }
    }

    if (std.mem.indexOf(u8, body, "hyprctl") != null or
        std.mem.indexOf(u8, body, "rex split") != null or
        std.mem.indexOf(u8, body, "wtype") != null)
    {
        std.debug.print(
            "agent-text-lint: AGENTS.md must not embed Rex/Omarchy preview procedures; keep a one-line pointer only\n",
            .{},
        );
        failures += 1;
    }

    if (std.mem.indexOf(u8, body, "docs/architecture.md") != null or
        std.mem.indexOf(u8, body, "docs/loop-guard.md") != null)
    {
        std.debug.print(
            "agent-text-lint: AGENTS.md must not pull architecture/spec docs into the default agent path\n",
            .{},
        );
        failures += 1;
    }

    return failures;
}

fn checkMcpDocs(gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir) !usize {
    const data = readOptionalFile(gpa, io, cwd, "docs/mcp.md") catch |err| {
        std.debug.print("agent-text-lint: failed reading docs/mcp.md: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer if (data) |bytes| gpa.free(bytes);
    const body = data orelse return 0;
    if (std.mem.indexOf(u8, body, "/hotspots") != null) {
        std.debug.print(
            "agent-text-lint: docs/mcp.md must not document removed `/hotspots` command\n",
            .{},
        );
        return 1;
    }
    return 0;
}

fn checkTasksMd(gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir) !usize {
    const data = readOptionalFile(gpa, io, cwd, "TASKS.md") catch |err| {
        std.debug.print("agent-text-lint: failed reading TASKS.md: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer if (data) |bytes| gpa.free(bytes);
    const body = data orelse return 0;

    var failures: usize = 0;
    if (!std.mem.startsWith(u8, std.mem.trimStart(u8, body, " \t\r\n"), "# ")) {
        std.debug.print("agent-text-lint: TASKS.md must start with a `# <milestone>` title\n", .{});
        failures += 1;
    }
    if (std.mem.indexOf(u8, body, "**Done when:**") == null) {
        std.debug.print("agent-text-lint: TASKS.md must include `**Done when:**`\n", .{});
        failures += 1;
    }

    var line_start: usize = 0;
    var line_no: usize = 1;
    while (line_start <= body.len) : (line_no += 1) {
        const rest = body[line_start..];
        const rel_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const line = rest[0..rel_end];
        const next = line_start + rel_end + 1;

        if (isOpenChecklistItem(line)) {
            if (std.mem.indexOf(u8, line, "**Check:**") == null and
                std.mem.indexOf(u8, line, "**Done:**") == null)
            {
                std.debug.print(
                    "agent-text-lint: TASKS.md:{d}: open checklist item needs `**Check:**` or `**Done:**`\n",
                    .{line_no},
                );
                failures += 1;
            }
        }

        if (rel_end == rest.len) break;
        line_start = next;
    }

    return failures;
}

fn isOpenChecklistItem(line: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    return std.mem.startsWith(u8, trimmed, "- [ ] ");
}

fn readOptionalFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    path: []const u8,
) !?[]u8 {
    return cwd.readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

pub fn agentsBudgetAllows(len: usize) bool {
    return len <= max_agents_bytes;
}

pub fn marginBeats(larger_median: f64, smaller_median: f64, margin: f64) bool {
    return (larger_median - smaller_median) >= margin;
}

pub fn preferSmallerInstructionSet(larger_median: f64, smaller_median: f64) bool {
    return !marginBeats(larger_median, smaller_median, 2.0);
}

pub fn medianScore(scores: []const f64) ?f64 {
    if (scores.len == 0) return null;
    var buf: [32]f64 = undefined;
    if (scores.len > buf.len) return null;
    @memcpy(buf[0..scores.len], scores);
    const slice = buf[0..scores.len];
    std.mem.sort(f64, slice, {}, struct {
        fn lessThan(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.lessThan);
    const mid = scores.len / 2;
    if (scores.len % 2 == 1) return slice[mid];
    return (slice[mid - 1] + slice[mid]) / 2.0;
}

test "agentsBudgetAllows rejects oversize" {
    try std.testing.expect(agentsBudgetAllows(max_agents_bytes));
    try std.testing.expect(!agentsBudgetAllows(max_agents_bytes + 1));
}

test "medianScore uses order statistics not mean" {
    const scores = [_]f64{ 10, 0, 9 };
    const med = medianScore(&scores) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 9), med);
}

test "medianScore averages the middle pair for even counts" {
    const scores = [_]f64{ 2, 8, 4, 6 };
    const med = medianScore(&scores) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 5), med);
}

test "marginBeats uses inclusive two-point prune margin" {
    try std.testing.expect(marginBeats(8.0, 6.0, 2.0));
    try std.testing.expect(!marginBeats(7.9, 6.0, 2.0));
    try std.testing.expect(marginBeats(9.0, 7.0, 2.0));
}

test "preferSmallerInstructionSet keeps larger at inclusive 2.0 boundary" {
    try std.testing.expect(!preferSmallerInstructionSet(8.0, 6.0));
}

test "preferSmallerInstructionSet prefers smaller when margin not met" {
    try std.testing.expect(preferSmallerInstructionSet(7.9, 6.0));
}

test "preferSmallerInstructionSet false when larger clearly wins" {
    try std.testing.expect(!preferSmallerInstructionSet(9.0, 6.0));
}
