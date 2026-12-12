const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const shared = b.dependency("language_server", .{ .target = target, .optimize = optimize });
    const server = b.addModule("markdown_language_server", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
    });
    server.addImport("lsp", shared.module("lsp"));
    server.addImport("language_support", shared.module("language_support"));

    // The pinned parser has no public module. Share its HTML5 entity table
    // with renderers that also consume raw HTML.
    const dep = b.dependency("markdown_zig", .{ .target = target, .optimize = optimize });
    const entities = b.addModule("markdown_entities", .{
        .root_source_file = dep.path("src/entities.zig"),
        .target = target,
        .optimize = optimize,
    });
    const parser = b.addModule("markdown", .{
        .root_source_file = dep.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    parser.addImport("entities", entities);
    server.addImport("markdown", parser);

    const run = b.addRunArtifact(b.addTest(.{ .root_module = server }));
    run.setCwd(b.path("."));
    b.step("test", "Run markdown language server tests").dependOn(&run.step);
}
