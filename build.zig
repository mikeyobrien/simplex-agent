const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    root_module.addIncludePath(b.path("vendor/quickjs"));
    root_module.addCSourceFiles(.{
        .root = b.path("vendor/quickjs"),
        .files = &.{
            "cutils.c",
            "libregexp.c",
            "libunicode.c",
            "quickjs.c",
            "xsum.c",
            "qjs_shim.c",
        },
        .flags = &.{
            "-std=c11",
            "-D_GNU_SOURCE",
            "-Wno-implicit-const-int-float-conversion",
            "-Wno-unused-parameter",
            "-Wno-sign-compare",
            "-Wno-array-bounds",
        },
    });

    const executable = b.addExecutable(.{
        .name = "simplex-agent",
        .root_module = root_module,
    });
    b.installArtifact(executable);

    const run = b.addRunArtifact(executable);
    b.step("run", "Run simplex").dependOn(&run.step);

    const bench_module = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_module.addIncludePath(b.path("vendor/quickjs"));
    bench_module.addCSourceFiles(.{
        .root = b.path("vendor/quickjs"),
        .files = &.{
            "cutils.c",
            "libregexp.c",
            "libunicode.c",
            "quickjs.c",
            "xsum.c",
            "qjs_shim.c",
        },
        .flags = &.{
            "-std=c11",
            "-D_GNU_SOURCE",
            "-Wno-implicit-const-int-float-conversion",
            "-Wno-unused-parameter",
            "-Wno-sign-compare",
            "-Wno-array-bounds",
        },
    });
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

    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&b.addRunArtifact(app_tests).step);
    test_step.dependOn(&b.addRunArtifact(lint_tests).step);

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

    const lint_check_step = b.step("lint-check", "Verify zero code comments and canonical Zig formatting");
    lint_check_step.dependOn(&check_comments_run.step);
    lint_check_step.dependOn(&fmt_check.step);
}
