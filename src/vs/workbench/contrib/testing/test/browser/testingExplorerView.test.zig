// Terminal integration for the tree open event in testingExplorerView.ts
// and the focus contract in testing/test/browser/testingExplorerView.test.ts.
const std = @import("std");
const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
const uri = @import("../../../../../base/common/stdUri.zig");
const URI = @import("../../../../../base/common/uri.zig").URI;

pub fn Tests(comptime Workbench: type, comptime createView: anytype) type {
    const TestWindow = fixture.TestWindow(Workbench, createView);
    return struct {
        test "Test Explorer: reveal a leaf on its source line while retaining tree focus" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "test #1.txt", .data = "first\n😀test\n" });
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = buffer[0..try tmp.dir.realPathFile(io, "test #1.txt", &buffer)];
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const file = try URI.file(a, path);
            const resource = try std.Uri.parse(try file.toStringEncoded(a));
            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const tests = wb.testing_service.interface();
            try tests.registerTestController("fixture", "Fixture", 0);
            const additions = try std.json.parseFromSliceLeaky(std.json.Value, a,
                \\[{"op":0,"item":{"expand":3,"item":{"extId":"fixture","label":"Fixture"}}},
                \\ {"op":0,"item":{"expand":0,"item":{"extId":"fixture\u0000leaf","label":"Leaf","range":{"startLineNumber":2,"startColumn":3,"endLineNumber":2,"endColumn":7}}}}]
            , .{});
            for (additions.array.items) |*entry| {
                const item = entry.object.getPtr("item").?.object.getPtr("item").?;
                try item.object.put(a, "uri", try uri.jsonComponents(a, resource));
            }
            try tests.publishDiff("fixture", additions.array.items);
            try wb.commands.execute("workbench.view.extension.test");
            const view = wb.testing_contribution.view;
            const tree = view.tree;
            try std.testing.expectEqual(.sidebar, wb.focus);
            const root = view.projection.nodes.get("fixture").?;
            tree.view.setSelectionNode(try tree.model.getNode(root));
            _ = tree.handleKey(&.{ .key = .enter });
            TestWindow.pumpOpenForTests(wb);
            try std.testing.expect(wb.findOpenInput(path) == null);
            _ = try tree.setCollapsed(root, false, false);
            const leaf = view.projection.nodes.get("fixture\x00leaf").?;
            tree.view.setSelectionNode(try tree.model.getNode(leaf));
            try std.testing.expect(tree.handleKey(&.{ .key = .enter }));
            TestWindow.pumpOpenForTests(wb);
            const tab = wb.activeTab() orelse return error.TestExpectedEditor;
            try std.testing.expect(wb.findOpenInput(path) != null);
            const selection = tab.editor.getSelection();
            try std.testing.expect(selection.isEmpty());
            try std.testing.expectEqual(2, selection.startLineNumber);
            // testing.contribution.ts emits L2:3. The pinned extractSelection
            // only reads a comma-delimited column, so this selects line 2.
            try std.testing.expectEqual(1, selection.startColumn);
            try std.testing.expectEqual(.sidebar, wb.focus);
            try std.testing.expectEqual(leaf, tree.view.selectedElement().?);
        }
    };
}
