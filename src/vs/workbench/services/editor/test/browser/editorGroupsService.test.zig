// Port of src/vs/workbench/services/editor/test/browser/editorGroupsService.test.ts.
// Use mounted editor panes so moves exercise the production transfer path.
const std = @import("std");
const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
const Move = @import("../../../../common/editor.zig").IEditorWillMoveEvent;

pub fn Tests(comptime Window: type, comptime factory: anytype) type {
    const TestWindow = fixture.TestWindow(Window, factory);
    return struct {
        test "copyEditor preserves the source working copy when the target group cannot add a tab" {
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try fixture.seedFile(allocator, std.testing.io, &tmp, "source.txt", "alpha");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, std.testing.io, &.{path}, 120, 30);
            defer window.deinit();
            const wb = window.workbench;
            const source = wb.activeTab().?;
            const target = try wb.part.addGroup(wb.activePane().?, .RIGHT);
            const service = wb.editor_opening.working_copies;
            try std.testing.expectEqual(1, service.registrations.items.len);
            const before = service.registrations.items[0].references;

            const FailAfterView = struct {
                const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
                const View = @import("../../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").IEditorView;

                fn create(a: std.mem.Allocator, editor: *Editor) !*View {
                    const view = try factory(a, editor);
                    // Only the target group uses this allocator. Its next
                    // allocation is the first slot in the mounted tab list.
                    const failing: *std.testing.FailingAllocator = @ptrCast(@alignCast(a.ptr));
                    failing.fail_index = failing.alloc_index;
                    return view;
                }
            };
            var transfer = wb.group_actions.transfer.copy;
            transfer.view_factory = FailAfterView.create;
            var failing = std.testing.FailingAllocator.init(target.allocator, .{});
            target.allocator = failing.allocator();
            defer target.allocator = failing.internal_allocator;
            try std.testing.expectError(error.OutOfMemory, target.copyEditor(source, .{}, transfer));
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(0, target.tabs.items.len);
            try std.testing.expectEqual(0, target.group.model.count());
            try std.testing.expectEqual(1, service.registrations.items.len);
            try std.testing.expectEqual(before, service.registrations.items[0].references);
        }

        test "moveEditor with context (across groups) and copyEditor" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try fixture.seedFile(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(a);
            const b = try fixture.seedFile(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(b);
            const c = try fixture.seedFile(allocator, io, &tmp, "c.txt", "gamma");
            defer allocator.free(c);
            const window = try TestWindow.init(allocator, io, &.{ a, b, c }, 120, 30);
            defer window.deinit();
            const workbench = window.workbench;
            const left = workbench.activePane().?;
            const right = try workbench.part.addGroup(left, .RIGHT);
            const transfer = workbench.group_actions.transfer;
            const first = left.tabs.items[0];
            const second = left.tabs.items[1];
            const third = left.tabs.items[2];

            const Observer = struct {
                source: @TypeOf(left),
                target: @TypeOf(right),
                count: usize = 0,
                before_open: bool = true,
                last: ?Move = null,

                fn record(event: Move, self: *@This()) !void {
                    self.count += 1;
                    self.last = event;
                    self.before_open = self.before_open and event.group_id == self.source.group.id and
                        event.target == self.target.group.id and self.source.tabForInput(event.editor) != null and
                        self.target.tabForInput(event.editor) == null;
                }
            };
            var from_left = Observer{ .source = left, .target = right };
            var from_right = Observer{ .source = right, .target = left };
            const left_listener = try left.on_will_move_editor.listenDisposable(&from_left, Observer.record);
            defer left_listener.dispose();
            const right_listener = try right.on_will_move_editor.listenDisposable(&from_right, Observer.record);
            defer right_listener.dispose();

            _ = try right.copyEditor(third, .{ .index = 0 }, transfer.copy);
            _ = try left.moveEditor(left, first, .{ .index = 1 }, transfer.copy.lifecycle);
            try std.testing.expectEqual(0, from_left.count);
            try std.testing.expectEqual(0, from_right.count);

            left.focus();
            _ = try left.moveEditor(right, first, .{ .active = true, .preserve_focus = true }, transfer.copy.lifecycle);
            try std.testing.expectEqual(left, workbench.activePane().?);
            try std.testing.expectEqual(first, right.activeTab().?);
            try std.testing.expectEqual(1, from_left.count);
            try std.testing.expectEqual(first.input, from_left.last.?.editor);
            try std.testing.expectEqual(0, from_right.count);
            _ = try left.moveEditor(right, second, .{ .active = true }, transfer.copy.lifecycle);
            try std.testing.expectEqual(right, workbench.activePane().?);
            try std.testing.expectEqual(second, right.activeTab().?);
            try std.testing.expectEqual(2, from_left.count);
            try std.testing.expectEqual(0, from_right.count);
            _ = try right.moveEditor(left, second, .{ .active = true }, transfer.copy.lifecycle);
            try std.testing.expectEqual(left, workbench.activePane().?);
            try std.testing.expectEqual(second, left.activeTab().?);
            try std.testing.expectEqual(2, from_left.count);
            try std.testing.expectEqual(1, from_right.count);
            try std.testing.expectEqual(second.input, from_right.last.?.editor);
            try std.testing.expect(from_left.before_open and from_right.before_open);
        }
    };
}
