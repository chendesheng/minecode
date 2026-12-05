//! Configure the pinned SDK's native test runner without maintaining a fork.
const std = @import("std");

fn replace(arena: std.mem.Allocator, source: []const u8, count: usize, before: []const u8, after: []const u8) ![]const u8 {
    if (std.mem.count(u8, source, before) != count) {
        std.log.err("review the layer test runner for this Zig SDK (expected {d} matches for '{s}')", .{ count, before });
        return error.IncompatibleZigSdk;
    }
    return std.mem.replaceOwned(u8, arena, source, before, after);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.InvalidArguments;
    const cwd = std.Io.Dir.cwd();
    var source: []const u8 = try cwd.readFileAlloc(init.io, args[1], arena, .unlimited);
    source = try std.mem.replaceOwned(u8, arena, source, "\r\n", "\n");
    if (std.mem.eql(u8, args[2], "no-traces")) {
        const alloc = "testing.allocator_instance = .init(std.heap.page_allocator, .{";
        source = try replace(arena, source, 5, alloc, alloc ++ " .stack_trace_frames = 0,");
    }
    const arg = "if (std.mem.eql(u8, arg, \"--listen=-\"))";
    source = try replace(arena, source, 1, arg, "if (std.mem.startsWith(u8, arg, \"--minecode-test-\")) continue;\n        " ++ arg);
    const ready = "try server.serveStringMessage(.zig_version, builtin.zig_version_string);";
    source = try replace(arena, source, 1, ready,
        \\var pool: @import("parallel-tests.zig").Pool = undefined;
        \\    try pool.init(init, &server);
        \\
    ++ ready);
    const run = ".run_test => {";
    source = try replace(arena, source, 1, run, run ++
        \\
        \\                if (pool.coordinates()) {
        \\                    try pool.report(&server);
        \\                    continue;
        \\                }
    );
    const result = "try server.serveTestResults(.{";
    source = try replace(arena, source, 1, result, "try pool.finishOutput();\n                " ++ result);
    try cwd.writeFile(init.io, .{ .sub_path = args[3], .data = source });
}
