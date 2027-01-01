const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const quickjs = b.dependency("quickjs", .{});
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", manifest.version);

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    root_module.addOptions("build_options", build_options);
    addQuickJs(b, root_module, quickjs);

    const executable = b.addExecutable(.{
        .name = "simplex-agent",
        .root_module = root_module,
    });
    if (target.result.os.tag == .linux and target.result.abi.isMusl()) {
        executable.link_z_relro = false;
    }
    b.installArtifact(executable);

    const run = b.addRunArtifact(executable);
    b.step("run", "Run simplex").dependOn(&run.step);

    const bench_module = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_module.addOptions("build_options", build_options);
    addQuickJs(b, bench_module, quickjs);
    const bench_exe = b.addExecutable(.{
        .name = "simplex-bench",
        .root_module = bench_module,
    });
    const run_bench = b.addRunArtifact(bench_exe);
    b.step("bench", "Run deterministic local performance benchmarks").dependOn(&run_bench.step);

    const strip_comments_module = b.createModule(.{
        .root_source_file = b.path("tools/strip_comments.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const strip_comments_exe = b.addExecutable(.{
        .name = "strip-comments",
        .root_module = strip_comments_module,
    });

    const app_tests = b.addTest(.{
        .name = "simplex-agent-tests",
        .root_module = root_module,
    });
    const lint_tests = b.addTest(.{
        .name = "strip-comments-tests",
        .root_module = strip_comments_module,
    });

    const wake_test_options = b.addOptions();
    wake_test_options.addOptionPath("executable", executable.getEmittedBin());
    const wake_tests = b.addTest(.{
        .name = "wake-cli-tests",
        .filters = &.{ "wake CLI:", "assistant CLI:", "prompt CLI:" },
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wake_cli_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    wake_tests.root_module.addOptions("wake_test_options", wake_test_options);

    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&b.addRunArtifact(app_tests).step);
    test_step.dependOn(&b.addRunArtifact(lint_tests).step);
    test_step.dependOn(&b.addRunArtifact(wake_tests).step);

    const lint_paths = [_]std.Build.LazyPath{
        b.path("build.zig"),
        b.path("src"),
        b.path("tools"),
    };
    const lint_path_args = [_][]const u8{ "build.zig", "src", "tools" };

    const strip_comments_run = b.addRunArtifact(strip_comments_exe);
    strip_comments_run.addArgs(&lint_path_args);
    strip_comments_run.has_side_effects = true;

    const fmt = b.addFmt(.{
        .paths = &lint_paths,
    });
    fmt.step.dependOn(&strip_comments_run.step);

    const lint_step = b.step("lint", "Strip all code comments and format Zig source files");
    lint_step.dependOn(&fmt.step);

    const check_comments_run = b.addRunArtifact(strip_comments_exe);
    check_comments_run.addArg("--check");
    check_comments_run.addArgs(&lint_path_args);
    check_comments_run.has_side_effects = true;

    const fmt_check = b.addFmt(.{
        .paths = &lint_paths,
        .check = true,
    });

    const agent_text_lint_module = b.createModule(.{
        .root_source_file = b.path("tools/agent_text_lint.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const agent_text_lint_exe = b.addExecutable(.{
        .name = "agent-text-lint",
        .root_module = agent_text_lint_module,
    });
    const agent_text_lint_run = b.addRunArtifact(agent_text_lint_exe);
    agent_text_lint_run.has_side_effects = true;
    const agent_text_lint_tests = b.addTest(.{
        .name = "agent-text-lint-tests",
        .root_module = agent_text_lint_module,
    });
    test_step.dependOn(&b.addRunArtifact(agent_text_lint_tests).step);

    const agent_text_lint_step = b.step("agent-text-lint", "Lint AGENTS.md budget and doc contracts");
    agent_text_lint_step.dependOn(&agent_text_lint_run.step);

    const oom_append_lint_module = b.createModule(.{
        .root_source_file = b.path("tools/oom_append_lint.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const oom_append_lint_exe = b.addExecutable(.{
        .name = "oom-append-lint",
        .root_module = oom_append_lint_module,
    });
    const oom_append_lint_run = b.addRunArtifact(oom_append_lint_exe);
    oom_append_lint_run.addArgs(&lint_path_args);
    oom_append_lint_run.has_side_effects = true;
    const oom_append_lint_tests = b.addTest(.{
        .name = "oom-append-lint-tests",
        .root_module = oom_append_lint_module,
    });
    test_step.dependOn(&b.addRunArtifact(oom_append_lint_tests).step);

    const lint_check_step = b.step("lint-check", "Verify zero code comments, formatting, and source contracts");
    lint_check_step.dependOn(&check_comments_run.step);
    lint_check_step.dependOn(&fmt_check.step);
    lint_check_step.dependOn(&agent_text_lint_run.step);
    lint_check_step.dependOn(&oom_append_lint_run.step);
}

fn addQuickJs(b: *std.Build, module: *std.Build.Module, quickjs: *std.Build.Dependency) void {
    const flags: []const []const u8 = &.{
        "-std=c11",
        "-D_GNU_SOURCE",
        "-Wno-implicit-const-int-float-conversion",
        "-Wno-unused-parameter",
        "-Wno-sign-compare",
        "-Wno-array-bounds",
    };
    const upstream_flags: []const []const u8 = &.{
        "-std=c11",
        "-D_GNU_SOURCE",
        "-fno-sanitize=undefined",
        "-Wno-implicit-const-int-float-conversion",
        "-Wno-unused-parameter",
        "-Wno-sign-compare",
        "-Wno-array-bounds",
    };
    const upstream = quickjs.path("");
    module.addIncludePath(upstream);
    module.addIncludePath(b.path("src/quickjs"));
    module.addCSourceFiles(.{
        .root = upstream,
        .files = &.{
            "cutils.c",
            "libregexp.c",
            "libunicode.c",
            "quickjs.c",
            "dtoa.c",
        },
        .flags = upstream_flags,
    });
    module.addCSourceFile(.{
        .file = b.path("src/quickjs/qjs_shim.c"),
        .flags = flags,
    });
}
