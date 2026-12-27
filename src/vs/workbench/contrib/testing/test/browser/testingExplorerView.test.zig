// Terminal integration for the tree open event in testingExplorerView.ts
// and the focus contract in testing/test/browser/testingExplorerView.test.ts.
const std = @import("std");
const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
const uri = @import("../../../../../base/common/stdUri.zig");
const URI = @import("../../../../../base/common/uri.zig").URI;

pub fn Tests(comptime Workbench: type, comptime createView: anytype) type {
    const TestWindow = fixture.TestWindow(Workbench, createView);
    return struct {
        const renderFrame = @import("../../../../electron-browser/terminalHost.zig").renderFrame;
        const types = @import("../../common/testTypes.zig");
        const Capture = struct {
            request: types.Value = .null,
            expanded: ?i64 = null,
            allocator: std.mem.Allocator,
            fn run(context: *anyopaque, _: std.mem.Allocator, value: types.Value, _: @import("../../../../../base/common/cancellation.zig").CancellationToken) !types.Value {
                const self: *Capture = @ptrCast(@alignCast(context));
                self.request = try types.clone(self.allocator, value);
                return .null;
            }
            fn notify(context: *anyopaque, method: []const u8, args: []const types.Value) !void {
                const self: *Capture = @ptrCast(@alignCast(context));
                if (std.mem.eql(u8, method, "$expandTest")) self.expanded = args[1].integer;
            }
            fn refresh(_: *anyopaque, _: std.mem.Allocator, _: []const u8) !void {}
        };

        test "Test Explorer: mounted filter, hover actions, profile routing and menu" {
            const allocator = std.testing.allocator;
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 110, 25);
            defer window.deinit();
            const wb = window.workbench;
            const service = &wb.testing_service;
            const tests = service.interface();
            var capture = Capture{ .allocator = a };
            service.host = .{ .context = &capture, .run = Capture.run, .notify = Capture.notify, .refresh = Capture.refresh };
            defer service.detachHost();
            try tests.registerTestController("ctrl", "Fixture", 2);
            const additions = try std.json.parseFromSliceLeaky(types.Value, a,
                \\[{"op":0,"item":{"expand":3,"item":{"extId":"ctrl","label":"Fixture"}}},
                \\ {"op":0,"item":{"expand":0,"item":{"extId":"ctrl\u0000a","label":"Alpha"}}},
                \\ {"op":0,"item":{"expand":0,"item":{"extId":"ctrl\u0000b","label":"Beta with a very long test name to clip","tags":["ctrl\u0000debug"]}}}]
            , .{});
            try tests.publishDiff("ctrl", additions.array.items);
            const profiles = try std.json.parseFromSliceLeaky(types.Value, a,
                \\[{"controllerId":"ctrl","profileId":10,"group":2,"label":"Run"},
                \\ {"controllerId":"ctrl","profileId":11,"group":4,"label":"Debug","tag":"ctrl\u0000debug"}]
            , .{});
            for (profiles.array.items) |profile| try service.profiles.upsert(profile);
            try wb.commands.execute("workbench.view.extension.test");
            const view = wb.testing_contribution.view;
            var out: std.Io.Writer.Allocating = .init(a);
            try renderFrame(wb, &out.writer);
            try std.testing.expect(view.widget.?.hasFocus());
            const filter = view.widget.?.element.?.boundingRect();
            const bounds = view.tree_body.element.?.boundingRect();
            try std.testing.expectEqual(filter.y.snap() + 1, bounds.y.snap());
            try std.testing.expect(bounds.w.snap() > 10);
            const first = try window.ui_window.grid().rowText(a, filter.y.snap());
            try std.testing.expect(std.mem.indexOf(u8, first, "Filter") != null);
            const y = bounds.y.snap() + 1;
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .move, .x = bounds.x.snap() + 7, .y = y });
            try renderFrame(wb, &out.writer);
            const debug_x = bounds.right().snap() - 3;
            const target = try window.ui_window.motionTargetAt(debug_x, y) orelse return error.MissingAction;
            try std.testing.expectEqualStrings("testing.debug", target.getAttribute("data-test-action") orelse "");
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = debug_x, .y = y });
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = debug_x, .y = y });
            try service.run_requests.await(wb.window_events.io);
            try std.testing.expect(capture.request == .array);
            const request = capture.request.array.items[0];
            try std.testing.expectEqual(11, types.integer(request, "profileId").?);
            try std.testing.expectEqualStrings("ctrl\x00b", types.field(request, "testIds").array.items[0].string);
            try std.testing.expectEqualStrings("ctrl\x00a", view.tree.view.selectedElement().?.id);
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = filter.x.snap() + 2, .y = filter.y.snap() });
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = filter.x.snap() + 2, .y = filter.y.snap() });
            try std.testing.expect(view.widget.?.hasFocus());
            _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = 'b' } });
            try std.testing.expectEqual(2, view.tree.count());
            _ = wb.window_events.dispatch(@import("../../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io) + 401);
            try std.testing.expectEqual(1, view.tree.count());
            _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .enter });
            try std.testing.expectEqualStrings("b", view.filter.text);
            try std.testing.expectEqual(1, view.tree.count());
            try renderFrame(wb, &out.writer);
            const run_button = for (wb.sidebar_part.title_nodes.items) |entry| {
                if (std.mem.eql(u8, entry.id, "testing.runSelected")) break entry.node.boundingRect();
            } else return error.RunButtonMissing;
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = run_button.x.snap() + 1, .y = run_button.y.snap() });
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = run_button.x.snap() + 1, .y = run_button.y.snap() });
            try service.run_requests.await(wb.window_events.io);
            const filtered = capture.request.array.items[0];
            try std.testing.expectEqual(10, types.integer(filtered, "profileId").?);
            try std.testing.expectEqualStrings("ctrl", types.field(filtered, "testIds").array.items[0].string);
            try std.testing.expectEqualStrings("ctrl\x00a", types.field(filtered, "excludeExtIds").array.items[0].string);
            try renderFrame(wb, &out.writer);
            const button = view.widget.?.button.?.boundingRect();
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = button.x.snap() + 1, .y = button.y.snap() });
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = button.x.snap() + 1, .y = button.y.snap() });
            try std.testing.expect(wb.context_menu_service.current != null);
            try TestWindow.chooseContextMenuItem(wb, "Show Only Failed Tests");
            try std.testing.expect(view.filter.terms.contains(.failed));
            try std.testing.expectEqual(0, view.tree.count());
            try wb.commands.execute("testing.moreActions");
            try TestWindow.chooseContextMenuItem(wb, "View as List");
            try std.testing.expect(view.projection.flat);
            try std.testing.expectEqual(-1, capture.expanded.?);
            try wb.commands.execute("testing.viewAsTree");
            try tests.registerTestController("late", "Late provider", 0);
            const late = try std.json.parseFromSliceLeaky(types.Value, a,
                \\[{"op":0,"item":{"expand":1,"item":{"extId":"late","label":"Late provider"}}}]
            , .{});
            try tests.publishDiff("late", late.array.items);
            try std.testing.expectEqual(0, capture.expanded.?);
        }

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
                \\ {"op":0,"item":{"expand":3,"item":{"extId":"fixture\u0000suite","label":"Suite"}}},
                \\ {"op":0,"item":{"expand":0,"item":{"extId":"fixture\u0000suite\u0000leaf","label":"Leaf","range":{"startLineNumber":2,"startColumn":3,"endLineNumber":2,"endColumn":7}}}}]
            , .{});
            for (additions.array.items) |*entry| {
                const item = entry.object.getPtr("item").?.object.getPtr("item").?;
                try item.object.put(a, "uri", try uri.jsonComponents(a, resource));
            }
            try tests.publishDiff("fixture", additions.array.items);
            try wb.commands.execute("workbench.view.extension.test");
            const view = wb.testing_contribution.view;
            const tree = view.tree;
            var frame: std.Io.Writer.Allocating = .init(a);
            try renderFrame(wb, &frame.writer);
            try std.testing.expect(view.widget.?.hasFocus());
            _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .enter });
            try std.testing.expect(tree.view.focused());
            try std.testing.expectEqual(.sidebar, wb.focus);
            try std.testing.expect(!tree.hasElement(view.projection.nodes.get("fixture").?));
            const root = view.projection.nodes.get("fixture\x00suite").?;
            tree.view.setSelectionNode(try tree.model.getNode(root));
            _ = tree.handleKey(&.{ .key = .enter });
            TestWindow.pumpOpenForTests(wb);
            try std.testing.expect(wb.findOpenInput(path) == null);
            _ = try tree.setCollapsed(root, false, false);
            const leaf = view.projection.nodes.get("fixture\x00suite\x00leaf").?;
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
