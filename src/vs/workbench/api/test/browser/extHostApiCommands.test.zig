// Mounted integration coverage for src/vs/workbench/api/test/browser/extHostApiCommands.test.ts.

const expectLine = window_fixture.expectLine;
const std = @import("std");
const std_uri = @import("../../../../base/common/stdUri.zig");
const window_fixture = @import("../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime git_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const pumpDiffForTests = git_fixture.pumpDiffForTests;
    const pumpOpenForTests = TestWindow.pumpOpenForTests;
    return struct {
        test "Workbench: API commands open resource components and compare files" {
            const io = std.testing.io;
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            try tmp.dir.writeFile(io, .{ .sub_path = "first #1.txt", .data = "original" });
            const left = try tmp.dir.realPathFileAlloc(io, "first #1.txt", a);
            try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "modified" });
            const right = try tmp.dir.realPathFileAlloc(io, "second.txt", a);
            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const host = wb.commands.commandHost();
            var args = std.json.Array.init(a);
            try args.append(try std_uri.jsonComponents(a, .{ .scheme = "file", .path = .{ .raw = left } }));
            try host.execute(host.context, .{ .id = "_workbench.open", .arguments = .{ .array = args } });
            pumpOpenForTests(wb);
            try std.testing.expectEqualStrings(left, wb.activeTab().?.editor.path);
            try std.testing.expectError(error.InvalidArgument, host.execute(host.context, .{ .id = "_workbench.diff" }));
            try std.testing.expectError(error.InvalidArgument, host.execute(host.context, .{ .id = "_workbench.diff", .arguments = .{ .array = args } }));
            try args.append(try std_uri.jsonComponents(a, .{ .scheme = "file", .path = .{ .raw = right } }));
            try args.append(.{ .string = "Comparison" });
            try host.execute(host.context, .{ .id = "_workbench.diff", .arguments = .{ .array = args } });
            try pumpDiffForTests(wb);
            const diff = wb.activeTab().?.diff orelse return error.ExpectedDiff;
            try expectLine(diff.widget.original_editor.model, 1, "original");
            try expectLine(diff.widget.modified_editor.model, 1, "modified");
        }
    };
}
