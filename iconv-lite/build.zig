const std = @import("std");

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
    const strip = b.option(bool, "strip", "Strip debug info from the iconv_lite modules") orelse false;
    const fast_dev = b.option(bool, "fast-dev", "Skip DWARF, unwind tables and error tracing in Debug builds") orelse false;

    const iconv_lite = b.addModule("iconv_lite", .{
        .root_source_file = b.path("src/index.zig"),
        .target = target,
        .optimize = optimize,
    });

    applyCodegen(iconv_lite, strip, fast_dev);
    const test_module = b.createModule(.{
        .root_source_file = b.path("test/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addImport("iconv_lite", iconv_lite);
    applyCodegen(test_module, strip, fast_dev);

    const tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(tests);

    const test_step = b.step("test", "Run the iconv_lite port tests");
    test_step.dependOn(&run_tests.step);
}
