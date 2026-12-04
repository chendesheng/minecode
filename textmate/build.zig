const std = @import("std");

/// Per-module codegen flags forwarded by the embedder. Each imported Zig
/// module is its own compilation unit, so the package module needs the same
/// strip/DWARF settings as the root executable.
fn applyCodegen(module: *std.Build.Module, strip: bool, fast_dev: bool) void {
    if (strip) module.strip = true;
    if (fast_dev) {
        module.error_tracing = false;
        module.unwind_tables = .none;
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info from the vscode_textmate modules") orelse false;
    const fast_dev = b.option(bool, "fast-dev", "Skip DWARF, unwind tables and error tracing in Debug builds") orelse false;

    const onig_paths = OnigPaths{
        .include_dir = b.option([]const u8, "onig-include", "Directory containing oniguruma.h") orelse "",
        .lib_dir = b.option([]const u8, "onig-lib", "Directory containing the oniguruma library") orelse "",
    };
    const onig_link = b.option(bool, "onig-link", "Link the system Oniguruma library (false when the embedder links a static build)") orelse true;
    const onig = onigModule(b, target, optimize, onig_paths, onig_link);

    const module = b.addModule("vscode_textmate", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("c_onig", onig);
    applyCodegen(module, strip, fast_dev);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addImport("c_onig", onig);
    applyCodegen(test_module, strip, fast_dev);

    const tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(tests);

    const test_step = b.step("test", "Run the vscode-textmate port tests");
    test_step.dependOn(&run_tests.step);

    const inspect_module = b.createModule(.{
        .root_source_file = b.path("src/tests/inspect.zig"),
        .target = target,
        .optimize = optimize,
    });
    inspect_module.addImport("vscode_textmate", module);
    const inspect_exe = b.addExecutable(.{
        .name = "textmate-inspect",
        .root_module = inspect_module,
    });
    const run_inspect = b.addRunArtifact(inspect_exe);
    run_inspect.addPassthruArgs();
    const inspect_step = b.step("inspect", "Inspect TextMate tokenization rule stacks");
    inspect_step.dependOn(&run_inspect.step);

    const bench_module = b.createModule(.{
        .root_source_file = b.path("benchmark/benchmark.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_module.addImport("vscode_textmate", module);
    const bench_exe = b.addExecutable(.{
        .name = "textmate-bench",
        .root_module = bench_module,
    });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run the vscode-textmate tokenization benchmarks");
    bench_step.dependOn(&run_bench.step);
    // Compile the benchmark during `test` so it cannot rot, and run the
    // baseline parser/comparator unit tests.
    test_step.dependOn(&bench_exe.step);

    const baseline_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmark/baseline.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(baseline_tests).step);
}

/// Translates the oniguruma C header into a Zig module. Zig 0.17 removed
/// `@cImport`, so the build system performs the translation.
const OnigPaths = struct {
    include_dir: []const u8 = "",
    lib_dir: []const u8 = "",
};

fn onigModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, paths: OnigPaths, link: bool) *std.Build.Module {
    const include_dir = onigIncludeDir(b, paths) orelse @panic(
        "oniguruma.h not found; install oniguruma " ++
            "(macOS: brew install oniguruma, Debian/Ubuntu: apt install libonig-dev)",
    );

    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/oniguruma.h"),
        .target = target,
        .optimize = optimize,
    });
    translate.addIncludePath(.{ .cwd_relative = include_dir });
    if (!link) translate.defineCMacro("ONIG_STATIC", "1");

    const module = translate.createModule();
    module.addIncludePath(.{ .cwd_relative = include_dir });
    if (link) {
        addOnigLibraryPath(b, module, paths);
        module.linkSystemLibrary("onig", .{});
    }
    return module;
}

const onig_include_candidates = [_][]const u8{
    "/opt/homebrew/include",
    "/usr/local/include",
    "/usr/include",
};

const onig_lib_candidates = [_][]const u8{
    "/opt/homebrew/lib",
    "/usr/local/lib",
    "/usr/lib/x86_64-linux-gnu",
    "/usr/lib64",
    "/usr/lib",
};

fn onigIncludeDir(b: *std.Build, paths: OnigPaths) ?[]const u8 {
    if (paths.include_dir.len > 0) {
        const header = std.fmt.allocPrint(b.allocator, "{s}/oniguruma.h", .{paths.include_dir}) catch @panic("OOM");
        if (std.Io.Dir.accessAbsolute(b.graph.io, header, .{})) |_| return paths.include_dir else |_| {}
    }
    for (onig_include_candidates) |dir| {
        const header = std.fmt.allocPrint(b.allocator, "{s}/oniguruma.h", .{dir}) catch @panic("OOM");
        if (std.Io.Dir.accessAbsolute(b.graph.io, header, .{})) |_| return dir else |_| {}
    }
    return null;
}

fn addOnigLibraryPath(b: *std.Build, module: *std.Build.Module, paths: OnigPaths) void {
    if (paths.lib_dir.len > 0) {
        module.addLibraryPath(.{ .cwd_relative = paths.lib_dir });
        return;
    }
    for (onig_lib_candidates) |dir| {
        const names = [_][]const u8{ "libonig.so", "libonig.dylib", "libonig.a", "onig.lib" };
        for (names) |name| {
            const lib = std.fmt.allocPrint(b.allocator, "{s}/{s}", .{ dir, name }) catch @panic("OOM");
            if (std.Io.Dir.accessAbsolute(b.graph.io, lib, .{})) |_| {
                module.addLibraryPath(.{ .cwd_relative = dir });
                return;
            } else |_| {}
        }
    }
}
