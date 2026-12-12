const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tests = b.step("test", "Run shared language server tests");
    for ([_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "lsp", .path = "lsp.zig" },
        .{ .name = "language_support", .path = "support/root.zig" },
    }) |entry| {
        const module = b.addModule(entry.name, .{
            .root_source_file = b.path(entry.path),
            .target = target,
            .optimize = optimize,
        });
        tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }

    // Only consumers of the regex adapter need to supply Oniguruma.
    _ = b.addModule("regexp", .{
        .root_source_file = b.path("support/regexp.zig"),
        .target = target,
        .optimize = optimize,
    });
}
