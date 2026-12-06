const std = @import("std");
const types = @import("wake_types.zig");
const Allocator = std.mem.Allocator;

pub const Preset = struct {
    name: []const u8,
    description: []const u8,
    hats: []const types.HatSpec = &.{},
};

const presets = [_]Preset{
    .{ .name = "code-assist", .description = "Plan, implement, independently validate, and commit", .hats = &code_assist },
    .{ .name = "review", .description = "Explore, critique, and synthesize a read-only review", .hats = &review },
    .{ .name = "research", .description = "Scout sources, verify evidence, and write a brief", .hats = &research },
    .{ .name = "soak", .description = "Check health at +5m, +30m, and +2h" },
};

pub fn list() []const Preset {
    return &presets;
}

pub fn lookup(name: []const u8) ?Preset {
    for (list()) |preset| if (std.mem.eql(u8, preset.name, name)) return preset;
    return null;
}

pub const Options = struct {
    gates: ?[]const types.GateSpec = null,
    health_probe: ?types.WatchProbeSpec = null,
    confirmed_override_gates: bool = false,
};

pub fn load(arena: Allocator, io: std.Io, cwd: []const u8, global_dir: ?[]const u8, preset: Preset, goal: []const u8, options: Options) !types.WorkflowSpec {
    const filename = try std.fmt.allocPrint(arena, "{s}.json", .{preset.name});
    const project_dirs = try @import("../instructions.zig").collectProjectDirs(arena, io, cwd);
    const project = try std.fs.path.join(arena, &.{ project_dirs[0], ".simplex", "loops", filename });
    const global = if (global_dir) |dir| try std.fs.path.join(arena, &.{ dir, "assistant", "loops", filename }) else null;
    const override = try readOverride(arena, io, project) orelse if (global) |path| try readOverride(arena, io, path) else null;
    if (override) |definition| {
        if (options.health_probe != null) return error.InvalidSoakProbe;
        var loop = definition;
        loop.preset = preset.name;
        if (options.gates) |explicit| loop.hats = try setBuilderGates(arena, loop.hats, explicit);
        if (!options.confirmed_override_gates) {
            for (loop.hats) |hat| {
                if (hat.gates.len == 0) continue;
                if (options.gates == null or !std.mem.eql(u8, hat.id, "builder")) return error.PresetOverrideGatesNeedConfirmation;
            }
        }
        try loop.validate();
        return .{ .loop_spec = loop };
    }
    var selected = options;
    if (selected.gates == null and std.mem.eql(u8, preset.name, "code-assist")) {
        const marker = try std.fs.path.join(arena, &.{ cwd, "build.zig" });
        if (std.Io.Dir.cwd().access(io, marker, .{})) {
            selected.gates = &.{
                .{ .name = "lint", .cmd = "zig build lint-check" },
                .{ .name = "tests", .cmd = "zig build test" },
                .{ .name = "build", .cmd = "zig build" },
            };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    return workflow(arena, preset, goal, selected.gates orelse &.{}, selected.health_probe);
}

fn readOverride(arena: Allocator, io: std.Io, path: []const u8) !?types.LoopSpec {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    return try std.json.parseFromSliceLeaky(types.LoopSpec, arena, bytes, .{});
}

pub fn setBuilderGates(arena: Allocator, source: []const types.HatSpec, gates: []const types.GateSpec) ![]const types.HatSpec {
    const hats = try arena.dupe(types.HatSpec, source);
    for (hats) |*hat| {
        if (std.mem.eql(u8, hat.id, "builder")) {
            hat.gates = gates;
            return hats;
        }
    }
    if (gates.len != 0) return error.InvalidPresetGates;
    return hats;
}

pub fn workflow(arena: Allocator, preset: Preset, goal: []const u8, builder_gates: []const types.GateSpec, health_probe: ?types.WatchProbeSpec) !types.WorkflowSpec {
    try types.validateGates(builder_gates);
    if (std.mem.eql(u8, preset.name, "soak")) {
        const rungs = try arena.alloc(types.SoakLadder.Rung, 3);
        for (rungs, [_]i64{ 300_000, 1_800_000, 7_200_000 }, [_][]const u8{ "Canary (+5m)", "Soak (+30m)", "Soak (+2h)" }) |*rung, delay, title| {
            var watch = health_probe;
            if (watch) |*probe| probe.timeout_ms = delay +| probe.timeout_ms;
            rung.* = .{ .in_ms = delay, .title = title, .goal = goal, .watch = watch, .gates = builder_gates };
        }
        return .{ .soak_ladder = .{ .rungs = rungs } };
    }
    if (health_probe != null) return error.InvalidSoakProbe;
    if (builder_gates.len != 0 and !std.mem.eql(u8, preset.name, "code-assist")) return error.InvalidPresetGates;
    return .{ .loop_spec = .{ .preset = preset.name, .hats = try setBuilderGates(arena, preset.hats, builder_gates), .state_file = "" } };
}

const code_assist = [_]types.HatSpec{
    .{ .id = "planner", .name = "Planner", .triggers = &.{"loop.start"}, .publishes = &.{"plan.ready"}, .instructions = "Survey the repository and hand off a concrete implementation and verification plan in your summary." },
    .{ .id = "builder", .name = "Builder", .triggers = &.{ "plan.ready", "review.changes_requested" }, .publishes = &.{"build.ready"}, .isolation = .{ .kind = .worktree }, .instructions = "Implement the requested change or address the review. Check your work, then summarize the changes and the files the Validator should inspect." },
    .{ .id = "validator", .name = "Validator", .triggers = &.{"build.ready"}, .publishes = &.{ "review.changes_requested", "review.approved" }, .instructions = "Independently review the changed files against the goal. Explicitly emit review.approved if satisfied, or review.changes_requested with actionable findings." },
    .{ .id = "committer", .name = "Committer", .triggers = &.{"review.approved"}, .publishes = &.{"LOOP_COMPLETE"}, .isolation = .{ .kind = .worktree }, .instructions = "Verify the worktree and commit the approved changes. Report the commit and verification evidence. Do not push or merge." },
};

const review = [_]types.HatSpec{
    .{ .id = "explorer", .name = "Explorer", .triggers = &.{"loop.start"}, .publishes = &.{"review.explored"}, .instructions = "Map the relevant files and gather review evidence." },
    .{ .id = "critic", .name = "Critic", .triggers = &.{"review.explored"}, .publishes = &.{"review.critiqued"}, .instructions = "Independently challenge the findings and check for missed issues." },
    .{ .id = "synthesizer", .name = "Synthesizer", .triggers = &.{"review.critiqued"}, .publishes = &.{"LOOP_COMPLETE"}, .instructions = "Report verified findings first, with file references and uncertainties." },
};

const research = [_]types.HatSpec{
    .{ .id = "scout", .name = "Scout", .triggers = &.{"loop.start"}, .publishes = &.{"research.scouted"}, .instructions = "Find relevant sources and record evidence and open questions." },
    .{ .id = "verifier", .name = "Verifier", .triggers = &.{"research.scouted"}, .publishes = &.{"research.verified"}, .instructions = "Cross-check claims and separate evidence from inference." },
    .{ .id = "brief-writer", .name = "Brief Writer", .triggers = &.{"research.verified"}, .publishes = &.{"LOOP_COMPLETE"}, .instructions = "Write a concise brief with sources and remaining uncertainties." },
};
