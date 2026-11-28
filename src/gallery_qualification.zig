// Standalone entry point for refreshing the Open VSX qualification inventory.
const std = @import("std");
const qualification = @import("vs/platform/extensionManagement/test/node/galleryQualification.zig");

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const lock = try qualification.capture(allocator, init.io);
    const json = try std.json.Stringify.valueAlloc(allocator, lock, .{ .whitespace = .indent_2 });
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try stdout.interface.writeAll(json);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}
