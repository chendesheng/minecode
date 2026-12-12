const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const shared = b.dependency("language_server", .{ .target = target, .optimize = optimize });
    const server = b.addModule("json_language_server", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
    });
    server.addImport("lsp", shared.module("lsp"));
    server.addImport("language_support", shared.module("language_support"));

    const regexp = shared.module("regexp");
    server.addImport("regexp", regexp);
    // An embedder that already links Oniguruma supplies its translated module.
    if (!(b.option(bool, "external-onig", "Embedder supplies the oniguruma module") orelse false)) {
        const translate = b.addTranslateC(.{
            .root_source_file = b.path("oniguruma.h"),
            .target = target,
            .optimize = optimize,
        });
        const homebrew = target.result.os.tag == .macos and target.result.cpu.arch == .aarch64;
        const include = b.option([]const u8, "onig-include", "Directory containing oniguruma.h") orelse
            if (homebrew) "/opt/homebrew/include" else "/usr/local/include";
        const lib = b.option([]const u8, "onig-lib", "Directory containing libonig") orelse
            if (homebrew) "/opt/homebrew/lib" else "/usr/local/lib";
        translate.addIncludePath(.{ .cwd_relative = include });
        regexp.addImport("oniguruma", translate.createModule());
        regexp.addLibraryPath(.{ .cwd_relative = lib });
        regexp.linkSystemLibrary("onig", .{});
    }

    const run = b.addRunArtifact(b.addTest(.{ .root_module = server }));
    run.setCwd(b.path("."));
    b.step("test", "Run json language server tests").dependOn(&run.step);
}
