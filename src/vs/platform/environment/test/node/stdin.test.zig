// Piped-input behavior for `src/vs/platform/environment/node/stdin.zig`.
const std = @import("std");
const stdin = @import("../../node/stdin.zig");

test "stdin: pager uses the running process handles without reading them" {
    const files = stdin.Input.Files.stdio();
    try std.testing.expectEqual(std.Io.File.stdin().handle, files.stdin.handle);
    try std.testing.expectEqual(std.Io.File.stdout().handle, files.stdout.handle);
}

test "stdin: copies piped input to a non-tty stdout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "in.txt", .data = "hello\nworld\n" });
    try temp.dir.writeFile(io, .{ .sub_path = "out.txt", .data = "" });
    const input = try temp.dir.openFile(io, "in.txt", .{});
    defer input.close(io);
    const output = try temp.dir.openFile(io, "out.txt", .{ .mode = .write_only });
    defer output.close(io);
    try std.testing.expect((try stdin.Input.openFor(allocator, io, .{ .stdin = input, .stdout = output })) == null);
    const copied = try temp.dir.readFileAlloc(io, "out.txt", allocator, .unlimited);
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("hello\nworld\n", copied);
}

test "stdin: empty piped input returns no pager source" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "in.txt", .data = "" });
    try temp.dir.writeFile(io, .{ .sub_path = "out.txt", .data = "" });
    const input = try temp.dir.openFile(io, "in.txt", .{});
    defer input.close(io);
    const output = try temp.dir.openFile(io, "out.txt", .{ .mode = .write_only });
    defer output.close(io);
    try std.testing.expect((try stdin.Input.openFor(allocator, io, .{ .stdin = input, .stdout = output })) == null);
    const copied = try temp.dir.readFileAlloc(io, "out.txt", allocator, .unlimited);
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("", copied);
}
