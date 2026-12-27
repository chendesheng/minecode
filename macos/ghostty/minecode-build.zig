// Alternative build entry point in the verified Ghostty source distribution.
// Mirrors GhosttyLib.initStatic with a root that also exports Minecode's VT ABI.
const std = @import("std");
const ghostty = @import("src/build/main.zig");
const combine = @import("src/build/CombineArchivesStep.zig");
const override = @import("src/build/LibsystemOverrideStep.zig");

pub fn build(b: *std.Build) !void {
    const root = b.option([]const u8, "minecode", "Minecode source directory") orelse return error.MissingSource;
    const config = try ghostty.Config.init(b, @import("build.zig.zon").version, "0.1.0-dev");
    const deps = try ghostty.SharedDeps.init(b, &config);
    const resources = try ghostty.GhosttyResources.init(b, &config, &deps);
    resources.install();

    const target = ghostty.Config.genericMacOSTarget(b, null);
    const native = try deps.retarget(b, target);
    const lib = b.addLibrary(.{
        .name = "ghostty",
        .root_module = b.createModule(.{
            .root_source_file = b.path("minecode.zig"),
            .target = target,
            .optimize = config.optimize,
            .strip = config.strip,
            .omit_frame_pointer = config.omitFramePointer(),
            .unwind_tables = if (config.strip) .none else .sync,
            .link_libc = true,
        }),
        .use_llvm = true,
    });
    lib.bundle_compiler_rt = true;
    lib.bundle_ubsan_rt = true;
    var archives = try native.add(lib);

    const src: std.Build.LazyPath = .{ .cwd_relative = root };
    const terminal = src.path(b, "src/vs/workbench/contrib/terminal/browser");
    const engine = b.createModule(.{
        .root_source_file = terminal.path(b, "terminalVtEngine.zig"),
        .target = target,
        .optimize = config.optimize,
    });
    engine.addImport("terminal-vt", b.createModule(.{ .root_source_file = terminal.path(b, "terminalVtAbi.zig") }));
    engine.addImport("cell-attrs", b.createModule(.{ .root_source_file = src.path(b, "ui/src/render/attributes.zig") }));
    lib.root_module.addImport("minecode-vt", engine);

    try archives.append(b.allocator, lib.getEmittedBin());
    const merged = combine.create(b, target, "ghostty-internal", archives.items);
    const output = override.create(b, target, merged.output, "libghostty-internal.a");
    b.getInstallStep().dependOn(&b.addInstallFile(output.output, "lib/libghostty-internal.a").step);
    b.installFile("include/ghostty.h", "include/ghostty.h");
    b.installFile("include/module.modulemap", "include/module.modulemap");
}
