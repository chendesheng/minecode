// Regression for the local workspace data sent by
// `src/vs/workbench/api/browser/mainThreadWorkspace.ts`.
const std = @import("std");
const workspace_actor = @import("../../browser/mainThreadWorkspace.zig");
const WorkspaceContext = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const rpc = @import("../../../services/extensions/common/rpcProtocol.zig");
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
const uri = @import("../../../../base/common/stdUri.zig");

test "MainThreadWorkspace: empty and multi-root workspace data" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const io = std.testing.io;
    const workspace = try WorkspaceContext.initEmpty(a, "workspace-test");
    defer workspace.deinit();
    try std.testing.expect((try workspace_actor.workspaceData(scratch, io, workspace)) == .null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "first");
    try tmp.dir.createDirPath(io, "second");
    const first = try tmp.dir.realPathFileAlloc(io, "first", scratch);
    const second = try tmp.dir.realPathFileAlloc(io, "second", scratch);
    try workspace.addFolder(first);
    try workspace.addFolder(second);
    const data = try workspace_actor.workspaceData(scratch, io, workspace);
    const folders = data.object.get("folders").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), folders.len);
    for (folders, [_][]const u8{ first, second }, 0..) |folder, path, index| {
        try std.testing.expectEqual(@as(i64, @intCast(index)), folder.object.get("index").?.integer);
        try std.testing.expectEqualStrings(std.fs.path.basename(path), folder.object.get("name").?.string);
        const wire = try std.Uri.parse(try uri.encodedResourceFromJson(scratch, folder.object.get("uri").?));
        try std.testing.expectEqualStrings(path, try uri.fsPath(wire, scratch));
    }
    // Cancellation short-circuits the same workspaceContains query contract.
    const args = [_]rpc.Arg{ .{ .json = .{ .array = std.json.Array.init(scratch) } }, .{ .json = .{ .array = std.json.Array.init(scratch) } } };
    try std.testing.expect(!try workspace_actor.checkExists(io, a, scratch, &args, CancellationToken.Cancelled));
}

test "MainThreadWorkspace: findFiles searches every root and honors cancellation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "first");
    try tmp.dir.createDirPath(io, "second");
    try tmp.dir.writeFile(io, .{ .sub_path = "first/one.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second/two.txt", .data = "two" });
    const first = try tmp.dir.realPathFileAlloc(io, "first", a);
    const second = try tmp.dir.realPathFileAlloc(io, "second", a);
    const roots = [_][]const u8{ first, second };
    var args = [_]rpc.Arg{
        .{ .json = .null },
        .{ .json = try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{}) },
    };
    const found = try workspace_actor.findFiles(io, allocator, a, &roots, &args, null);
    try std.testing.expectEqual(@as(usize, 2), found.array.items.len);
    var saw_one = false;
    var saw_two = false;
    for (found.array.items) |item| {
        const path = try uri.fsPath(try std.Uri.parse(try uri.encodedResourceFromJson(a, item)), a);
        if (std.mem.endsWith(u8, path, "one.txt")) saw_one = true;
        if (std.mem.endsWith(u8, path, "two.txt")) saw_two = true;
    }
    try std.testing.expect(saw_one and saw_two);

    const cancelled = try workspace_actor.findFiles(io, allocator, a, &roots, &args, CancellationToken.Cancelled);
    try std.testing.expect(cancelled == .null);
}
