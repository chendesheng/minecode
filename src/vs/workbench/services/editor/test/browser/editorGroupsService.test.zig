// Port of src/vs/workbench/services/editor/test/browser/editorGroupsService.test.ts.
// Use mounted editor panes so moves exercise the production transfer path.
const std = @import("std");
const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
const Move = @import("../../../../common/editor.zig").IEditorWillMoveEvent;

const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const Tab = @import("../../../../browser/parts/editor/editorPane.zig").Tab;
const FileEditorInput = @import("../../../../contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const editor_factory = @import("../../../../common/editor/editorFactory.zig");
const editor_groups = @import("../../common/editorGroupsService.zig");
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const languages = @import("../../../../../editor/common/languages.zig");
const seedFile = fixture.seedFile;

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn Tests(comptime Desktop: type, comptime factory: anytype, comptime native: type) type {
    const TestWindow = fixture.TestWindow(Desktop.TerminalWorkbench, factory);
    const renderFrame = Desktop.renderFrame;
    const cursorCell = Desktop.cursorCell;
    const Workbench = Desktop.TerminalWorkbench;
    const frameText = native.frameText;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const dispatchWindowShortcut = native.dispatchWindowShortcut;
    const waitForSaveCompletion = native.waitForSaveCompletion;
    const dispatchDomPointer = TestWindow.dispatchDomPointer;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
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
        fn ownsEditor(workbench: *const Workbench, editor: *const Editor) bool {
            for (workbench.part.group_views.items) |pane| {
                for (pane.tabs.items) |tab| if (tab.editor == editor) return true;
            }
            return false;
        }

        test "Workbench: opens two files, switches tabs and closes them" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqualStrings("b.txt", workbench.activeTab().?.input.getName());

            try workbench.activeTab().?.ensureControllers();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "a.txt") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "b.txt") != null);
            try std.testing.expectEqual(@as(usize, 2), cursorCell(workbench).?.row);
            const doc = workbench.ui_window.document();
            try std.testing.expectEqual(doc.focusedElement().?, doc.text_cursor.?.owner);

            try workbench.group_actions.activateIndex(0);
            try std.testing.expectEqualStrings("a.txt", workbench.activeTab().?.input.getName());
            try workbench.commands.execute("workbench.action.nextEditorInGroup");
            try std.testing.expectEqualStrings("b.txt", workbench.activeTab().?.input.getName());

            const ctrl_w = ui.KeyEvent{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_w));
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expectEqualStrings("a.txt", workbench.activeTab().?.input.getName());
            const title = &workbench.activePane().?.title_control;
            try std.testing.expect(title.menu != null);
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_w));
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
            try std.testing.expect(title.menu == null);
            try workbench.openPath(path_b);
            try std.testing.expect(title.menu != null);
        }

        test "Workbench: ownsEditor follows tab ownership across close" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "owned-a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "owned-b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const closed = workbench.activeTab().?.editor;
            const kept = workbench.part.group_views.items[0].tabs.items[0].editor;
            try std.testing.expect(ownsEditor(workbench, closed));
            try std.testing.expect(ownsEditor(workbench, kept));

            try workbench.activeTab().?.ensureControllers();
            const ctrl_w = ui.KeyEvent{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_w));
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            // `closed` is only compared, never dereferenced: the tab close freed it.
            try std.testing.expect(!ownsEditor(workbench, closed));
            try std.testing.expect(ownsEditor(workbench, kept));
        }

        test "Workbench: split duplicates the active editor and shares its buffer" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "split_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "split_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);

            try workbench.commands.execute("workbench.action.splitEditorRight");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 3), workbench.tabCount());
            try std.testing.expectEqualStrings("split_b.txt", workbench.activeTab().?.input.getName());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            // Both panes paint the shared buffer; tab labels may be clipped.
            try std.testing.expect(std.mem.count(u8, out.written(), "beta") >= 2);

            // The source group keeps its tabs; the new group gets a copy of the active
            // editor, not an empty pane.
            const first_pane = workbench.part.group_views.items[0];
            const second_pane = workbench.part.group_views.items[1];
            try std.testing.expectEqual(@as(usize, 2), first_pane.tabs.items.len);
            try std.testing.expectEqual(@as(usize, 1), second_pane.tabs.items.len);
            try std.testing.expect(first_pane.activeTab() != null);
            try std.testing.expect(second_pane.activeTab() != null);
            try std.testing.expectEqualStrings("split_b.txt", first_pane.activeTab().?.input.getName());
            try std.testing.expectEqualStrings("split_b.txt", second_pane.tabs.items[0].input.getName());

            // The inactive tab in the original group is open but not visible.
            var visible = workbench.editor_api.visibleEditors();
            try std.testing.expect(visible.next() == first_pane.activeEditor().?);
            try std.testing.expect(visible.next() == second_pane.activeEditor().?);
            try std.testing.expect(visible.next() == null);
            try std.testing.expect(first_pane.tabs.items[1].editor.model == second_pane.tabs.items[0].editor.model);

            // Editing either pane updates the shared model and dirty state.
            try workbench.activeTab().?.editor.insertText("X");
            const first_text = try first_pane.tabs.items[1].editor.model.getLineContent(1);
            defer first_text.deinit();
            try std.testing.expectEqualStrings("Xbeta", first_text.items);
            try std.testing.expect(workbench.activeTab().?.editor.isDirty());
            try std.testing.expect(first_pane.tabs.items[1].editor.isDirty());
            try workbench.activeTab().?.editor.undo();

            // Splitting again duplicates the active tab into a third group.
            try workbench.commands.execute("workbench.action.splitEditorDown");
            try std.testing.expectEqual(@as(usize, 3), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());
        }

        test "Workbench: editor group focus, new group and close group commands" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "group_focus.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const first = workbench.activePane().?;

            _ = try workbench.commands.execute("workbench.action.newGroupRight");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            const second = workbench.activePane().?;
            try std.testing.expect(second != first);
            try std.testing.expect(second.activeTab() == null);

            const first_group = ui.KeyEvent{ .key = .{ .char = '1' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &first_group));
            try std.testing.expectEqual(first, workbench.activePane().?);
            const chord = ui.KeyEvent{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
            const right = ui.KeyEvent{ .key = .right, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &chord));
            try std.testing.expect(dispatchWindowKey(workbench, &right));
            try std.testing.expectEqual(second, workbench.activePane().?);

            _ = try workbench.commands.execute("workbench.action.focusLeftGroup");
            try std.testing.expect(workbench.activePane().? == first);
            _ = try workbench.commands.execute("workbench.action.focusRightGroup");
            try std.testing.expect(workbench.activePane().? == second);
            _ = try workbench.commands.execute("workbench.action.focusFirstEditorGroup");
            try std.testing.expect(workbench.activePane().? == first);
            _ = try workbench.commands.execute("workbench.action.focusLastEditorGroup");
            try std.testing.expect(workbench.activePane().? == second);
            _ = try workbench.commands.execute("workbench.action.focusPreviousGroup");
            try std.testing.expect(workbench.activePane().? == first);
            _ = try workbench.commands.execute("workbench.action.focusNextGroup");
            try std.testing.expect(workbench.activePane().? == second);
            _ = try workbench.commands.execute("workbench.action.focusActiveEditorGroup");
            try std.testing.expect(workbench.activePane().? == second);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            _ = try workbench.commands.execute("workbench.action.closeGroup");
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expect(workbench.activePane().? == first);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());

            // Ctrl-W / closeActiveEditor on an empty group closes the group.
            _ = try workbench.commands.execute("workbench.action.newGroupRight");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            _ = try workbench.closeActive();
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
        }

        test "Workbench: new editor group preserves sidebar focus" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "new_group_focus.txt", "alpha");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.setWorkspaceFolders(&.{std.fs.path.dirname(path).?});
            try workbench.showExplorer();
            try std.testing.expectEqual(.sidebar, workbench.focus);
            const source = workbench.activePane().?;
            try workbench.commands.execute("workbench.action.newGroupRight");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expect(workbench.activePane().? != source);
            try std.testing.expect(workbench.activePane().?.activeTab() == null);
            try std.testing.expectEqual(.sidebar, workbench.focus);
        }

        test "Workbench: new group below and above focus commands" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "group_vertical.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const first = workbench.activePane().?;
            _ = try workbench.commands.execute("workbench.action.newGroupBelow");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            const below = workbench.activePane().?;
            try std.testing.expect(below.rect.y.snap() > first.rect.y.snap());
            _ = try workbench.commands.execute("workbench.action.focusAboveGroup");
            try std.testing.expect(workbench.activePane().? == first);
            _ = try workbench.commands.execute("workbench.action.focusBelowGroup");
            try std.testing.expect(workbench.activePane().? == below);
        }

        test "Workbench: move and duplicate editor group commands" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "group_move_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "group_move_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);
            try workbench.commands.execute("workbench.action.splitEditorRight");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            const source = workbench.activePane().?;

            _ = try workbench.commands.execute("workbench.action.moveActiveEditorGroupLeft");
            const moved = try workbench.part.orderedViews(allocator);
            defer allocator.free(moved);
            try std.testing.expectEqual(@as(usize, 2), moved.len);
            try std.testing.expect(moved[0] == source);
            try std.testing.expect(workbench.activePane().? == source);

            _ = try workbench.commands.execute("workbench.action.duplicateActiveEditorGroupRight");
            try std.testing.expectEqual(@as(usize, 3), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());
            const copy = workbench.activePane().?;
            try std.testing.expect(copy != source);
            try std.testing.expect(copy.activeTab() != null);
            try std.testing.expectEqualStrings("group_move_b.txt", copy.activeTab().?.input.getName());
            try std.testing.expect(copy.activeTab().?.editor.model == source.activeTab().?.editor.model);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
        }

        test "Workbench: move editor into group and split editor into group" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "into_group_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "into_group_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);
            try workbench.commands.execute("workbench.action.splitEditorRight");
            const first = workbench.part.group_views.items[0];
            const second = workbench.part.group_views.items[1];
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 3), workbench.tabCount());

            // Split the non-active tab from the source group into the right group.
            workbench.service.activateGroup(first.group);
            try workbench.group_actions.activateIndex(0);
            try std.testing.expectEqualStrings("into_group_a.txt", workbench.activeTab().?.input.getName());
            _ = try workbench.commands.execute("workbench.action.splitEditorToRightGroup");
            try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());
            try std.testing.expect(workbench.activePane().? == second);
            try std.testing.expectEqualStrings("into_group_a.txt", workbench.activeTab().?.input.getName());
            try std.testing.expect(second.tabs.items.len == 2);

            // Move the active editor back into the left group; the matching input
            // already open there wins, so no duplicate tab is created.
            _ = try workbench.commands.execute("workbench.action.moveEditorToLeftGroup");
            try std.testing.expectEqual(@as(usize, 3), workbench.tabCount());
            try std.testing.expect(workbench.activePane().? == first);
            try std.testing.expectEqual(@as(usize, 2), first.tabs.items.len);
            try std.testing.expectEqual(@as(usize, 1), second.tabs.items.len);

            // Join the two remaining groups.
            _ = try workbench.commands.execute("workbench.action.joinTwoGroups");
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
        }

        test "Workbench: splitEditorToRightGroup creates a group without a neighbour" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "split_into_new_group.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const source = workbench.activePane().?;
            _ = try workbench.commands.execute("workbench.action.splitEditorToRightGroup");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            const target = workbench.activePane().?;
            try std.testing.expect(target != source);
            try std.testing.expect(target.activeTab().?.editor.model == source.activeTab().?.editor.model);
            try std.testing.expect(target.rect.x.snap() > source.rect.x.snap());
        }

        test "Workbench: directional split commands place the copy on each side" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "directional.txt", "alpha");
            defer allocator.free(path);

            const DirectionCase = struct {
                command: []const u8,
                expected: editor_groups.GroupDirection,
            };
            const cases = [_]DirectionCase{
                .{ .command = "workbench.action.splitEditorLeft", .expected = .LEFT },
                .{ .command = "workbench.action.splitEditorRight", .expected = .RIGHT },
                .{ .command = "workbench.action.splitEditorUp", .expected = .UP },
                .{ .command = "workbench.action.splitEditorDown", .expected = .DOWN },
            };
            for (cases) |case| {
                const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
                const workbench = workbench_window.workbench;
                defer workbench_window.deinit();
                const source = workbench.part.group_views.items[0];
                _ = try workbench.commands.execute(case.command);
                try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
                try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
                const copy = workbench.part.group_views.items[1];
                switch (case.expected) {
                    .LEFT => try std.testing.expect(copy.rect.x.snap() < source.rect.x.snap()),
                    .RIGHT => try std.testing.expect(copy.rect.x.snap() > source.rect.x.snap()),
                    .UP => try std.testing.expect(copy.rect.y.snap() < source.rect.y.snap()),
                    .DOWN => try std.testing.expect(copy.rect.y.snap() > source.rect.y.snap()),
                }
                try std.testing.expect(copy.activeTab() != null);
                try std.testing.expect(copy.activeTab().?.editor.model == source.activeTab().?.editor.model);
            }
        }

        test "Workbench: splitEditor follows openSideBySideDirection" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "direction_setting.txt", "alpha");
            defer allocator.free(path);

            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.setUserConfigurationValue("workbench.editor.openSideBySideDirection", .{ .string = "down" });
            try std.testing.expectEqual(editor_groups.GroupDirection.DOWN, workbench.group_actions.preferredSideBySideDirection());

            const source = workbench.part.group_views.items[0];
            _ = try workbench.commands.execute("workbench.action.splitEditor");
            const copy = workbench.part.group_views.items[1];
            try std.testing.expect(copy.rect.y.snap() > source.rect.y.snap());
        }

        test "Workbench: directional group navigation and join all groups" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "nav_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "nav_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);
            try workbench.commands.execute("workbench.action.splitEditorRight");
            try std.testing.expectEqualStrings("nav_b.txt", workbench.activeTab().?.input.getName());

            try workbench.commands.execute("workbench.action.focusLeftGroup");
            try std.testing.expectEqualStrings("nav_b.txt", workbench.activeTab().?.input.getName());
            // Switch the source group to its other tab, then navigate across groups.
            try workbench.group_actions.activateIndex(0);
            try std.testing.expectEqualStrings("nav_a.txt", workbench.activeTab().?.input.getName());
            try workbench.commands.execute("workbench.action.focusRightGroup");
            try std.testing.expectEqualStrings("nav_b.txt", workbench.activeTab().?.input.getName());
            try workbench.commands.execute("workbench.action.focusLeftGroup");
            try std.testing.expectEqualStrings("nav_a.txt", workbench.activeTab().?.input.getName());

            // Joining drops the split copy whose model is already open in the target.
            try workbench.group_actions.joinAllGroups();
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
        }

        test "Workbench: editor group indices follow grid order and notify only on change" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 90, 32);
            defer window.deinit();
            const wb = window.workbench;
            const first = wb.activePane().?;
            const Observer = struct {
                fn changed(event: @import("../../../../common/editor/editorGroupModel.zig").GroupModelChangeEvent, count: *usize) !void {
                    if (event == .GROUP_INDEX) count.* += 1;
                }
            };
            var count: usize = 0;
            const subscription = try first.group.model.on_did_model_change.listen(&count, Observer.changed);
            defer first.group.model.on_did_model_change.unlisten(subscription);
            const second = try wb.part.addGroupInactive(first, .LEFT);
            try std.testing.expectEqualStrings("Editor Group 2 (empty)", first.dom.?.group.getAttribute("aria-label").?);
            try std.testing.expectEqual(0, second.group_index);
            try std.testing.expectEqual(1, first.group_index);
            try std.testing.expectEqual(1, count);
            try wb.part.moveGroupView(second, first, .horizontal, false);
            try std.testing.expectEqualStrings("Editor Group 1 (empty)", first.dom.?.group.getAttribute("aria-label").?);
            try std.testing.expectEqual(1, second.group_index);
            try std.testing.expectEqual(0, first.group_index);
            try std.testing.expectEqual(2, count);
            try std.testing.expect(wb.part.removeView(second));
            try std.testing.expectEqual(2, count);
        }

        test "Workbench: closing the last tab collapses the empty group" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "collapse_a.txt", "alpha");
            defer allocator.free(path_a);

            const workbench_window = try TestWindow.init(allocator, io, &.{path_a}, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.commands.execute("workbench.action.splitEditorRight");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.part.group_views.items.len);

            _ = try workbench.closeActive();
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 1), workbench.part.group_views.items.len);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expectEqual(@as(usize, 50), workbench.part.root.rect.w.snap());
        }

        test "Workbench: serialize and restore a group" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "restore_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "restore_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);

            var serializer = TestWindow.createFileSerializer(workbench);
            defer serializer.deinit();
            var registry = editor_factory.EditorFactoryRegistry.init(allocator);
            defer registry.deinit();
            try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, serializer.interface());

            var data = try workbench.service.activeGroup().model.serialize(allocator, &registry);
            defer data.deinit(allocator);

            var groups = [_]@TypeOf(data){data};
            const restored_window = try TestWindow.initWithOptions(allocator, io, &.{}, 60, 9, .{}, .{ .data = .{ .groups = &groups, .active_group = 0 }, .registry = &registry });
            const restored = restored_window.workbench;
            defer restored_window.deinit();

            try std.testing.expectEqual(@as(usize, 2), restored.tabCount());
            try std.testing.expectEqualStrings("restore_b.txt", restored.activeTab().?.input.getName());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(restored, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "restore_a.txt") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "restore_b.txt") != null);

            const Observer = struct {
                active: ?*EditorInput = null,

                fn changed(active: ?*EditorInput, state: *@This()) !void {
                    state.active = active;
                }
            };
            var observer = Observer{};
            const listener = try restored.service.on_did_active_editor_change.listen(&observer, Observer.changed);
            defer restored.service.on_did_active_editor_change.unlisten(listener);
            try restored.group_actions.activateIndex(0);
            try std.testing.expect(observer.active == restored.activeTab().?.input);
        }

        test "Workbench: serialize and restore multiple groups" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "part_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "part_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 70, 26);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);
            try workbench.commands.execute("workbench.action.splitEditorDown");
            workbench.part.resizeSash(workbench.part.root, 20, 9);
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());

            var serializer = TestWindow.createFileSerializer(workbench);
            defer serializer.deinit();
            var registry = editor_factory.EditorFactoryRegistry.init(allocator);
            defer registry.deinit();
            try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, serializer.interface());

            var data = try workbench.part.createState(allocator, &registry);
            defer data.deinit(allocator);

            const session = @import("../../../../browser/parts/editor/editorSession.zig");
            const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/groups.json", .{tmp.sub_path});
            defer allocator.free(path);
            try session.savePart(allocator, io, path, &data);
            var loaded = (try session.loadPart(allocator, io, path)).?;
            defer loaded.deinit(allocator);
            const restored_window = try TestWindow.initWithOptions(allocator, io, &.{}, 70, 26, .{}, .{ .data = loaded, .registry = &registry });
            const restored = restored_window.workbench;
            defer restored_window.deinit();

            try std.testing.expectEqual(@as(usize, 2), restored.groupCount());
            try std.testing.expectEqual(.vertical, restored.part.root.kind.split.direction);
            try std.testing.expectEqual(workbench.part.root.kind.split.first.rect.floatH(), restored.part.root.kind.split.first.rect.floatH());
            // Group one restores A + B and group two restores the split copy of B.
            try std.testing.expectEqual(@as(usize, 3), restored.tabCount());
            try std.testing.expectEqualStrings("part_b.txt", restored.activeTab().?.input.getName());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(restored, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "part_a.txt") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "part_b.txt") != null);
        }

        test "Workbench: serialize and restore multiple editor inputs including a real file diff" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const DiffView = @import("../../../../browser/parts/editor/editorPane.zig").DiffView;
            const diff_input = @import("../../../../common/editor/diffEditorInput.zig");
            const Selection = @import("../../../../../editor/common/core/selection.zig").Selection;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var original: std.ArrayList(u8) = .empty;
            defer original.deinit(allocator);
            var modified: std.ArrayList(u8) = .empty;
            defer modified.deinit(allocator);
            for (0..40) |index| {
                var line: [32]u8 = undefined;
                const content = try std.fmt.bufPrint(&line, "line {d}\n", .{index});
                try original.appendSlice(allocator, content);
                try modified.appendSlice(allocator, if (index == 18) "changed content\n" else content);
            }
            const path_a = try seedFile(allocator, io, &tmp, "diff_a.txt", original.items);
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "diff_b.txt", modified.items);
            defer allocator.free(path_b);
            const window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 120, 12);
            defer window.deinit();
            const wb = window.workbench;
            const pane = wb.activePane().?;
            const original_file = pane.tabs.items[0].file_input.?;
            const modified_file = pane.tabs.items[1].file_input.?;
            const dimensions = pane.contentDimensions();
            const diff = try DiffView.createWithSources(.{ .view_factory = wb.view_factory, .window = &wb.window_events }, allocator, io, .{ .original_path = path_a, .modified_path = path_b, .original_label = "A", .modified_label = "B" }, original.items, modified.items, dimensions.width, dimensions.height, .{}, .{ .original = .{ .file = original_file }, .modified = .{ .file = modified_file } }, null);
            const tab = try Tab.initDiff(allocator, diff);
            _ = try wb.service.openEditor(tab.input, pane.group, .{ .open = .{ .pinned = true, .active = true } });
            try pane.addTab(tab);
            try wb.editor_opening.configureRestoredTab(tab);
            try pane.activateTab(tab);
            tab.layoutCells(dimensions.width, dimensions.height);
            const left = Selection.init(19, 6, 19, 2);
            const right = Selection.init(19, 2, 19, 5);
            try diff.widget.original_editor.setSelections(&.{left});
            try diff.widget.modified_editor.setSelections(&.{right});
            _ = diff.widget.modified_editor.setScrollTop(16);
            var before = try diff.widget.saveViewState(allocator);
            defer before.deinit(allocator);
            var registry = editor_factory.EditorFactoryRegistry.init(allocator);
            defer registry.deinit();
            var file_serializer = TestWindow.createFileSerializer(wb);
            defer file_serializer.deinit();
            var diff_serializer = diff_input.DiffEditorSerializer.init(allocator, &registry);
            try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, file_serializer.interface());
            try registry.registerEditorSerializer(diff_input.ID, diff_serializer.interface());
            var data = try wb.part.createState(allocator, &registry);
            defer data.deinit(allocator);
            try std.testing.expectEqual(1, data.editor_view_states.len);
            const session = @import("../../../../browser/parts/editor/editorSession.zig");
            const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/diff-session.json", .{tmp.sub_path});
            defer allocator.free(path);
            try session.savePart(allocator, io, path, &data);
            var loaded = (try session.loadPart(allocator, io, path)).?;
            defer loaded.deinit(allocator);
            try std.testing.expectEqual(1, loaded.editor_view_states.len);
            const restored_window = try TestWindow.initWithOptions(allocator, io, &.{}, 120, 12, .{}, .{ .data = loaded, .registry = &registry });
            defer restored_window.deinit();
            const restored = restored_window.workbench;
            try std.testing.expectEqual(3, restored.tabCount());
            const restored_diff = restored.activeTab().?.diff orelse return error.DiffNotRestored;
            try std.testing.expect(restored_diff.original_input == .file and restored_diff.modified_input == .file);
            const restored_pane = restored.activePane().?;
            try std.testing.expectEqual(restored_pane.tabs.items[0].editor.model, restored_diff.widget.originalModel());
            try std.testing.expectEqual(restored_pane.tabs.items[1].editor.model, restored_diff.widget.modifiedModel());
            try std.testing.expectEqualStrings(path_a, restored_diff.model.original_path);
            try std.testing.expectEqualStrings(path_b, restored_diff.model.modified_path);
            try std.testing.expect(!restored_diff.widget.original_editor.isReadOnly());
            try std.testing.expect(!restored_diff.widget.modified_editor.isReadOnly());
            const left_selections = try restored_diff.widget.original_editor.getSelections();
            defer allocator.free(left_selections);
            const right_selections = try restored_diff.widget.modified_editor.getSelections();
            defer allocator.free(right_selections);
            try std.testing.expectEqualSlices(Selection, &.{left}, left_selections);
            try std.testing.expectEqualSlices(Selection, &.{right}, right_selections);
            var after = try restored_diff.widget.saveViewState(allocator);
            defer after.deinit(allocator);
            try std.testing.expectEqual(before.modified.viewState.firstPosition, after.modified.viewState.firstPosition);
            try std.testing.expectEqual(before.modified.viewState.firstPositionDeltaTop, after.modified.viewState.firstPositionDeltaTop);
        }

        test "Workbench: moveActiveEditor honors counts, center and selected tabs across groups" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "move-a.txt", "a");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "move-b.txt", "b");
            defer allocator.free(b);
            const c = try seedFile(allocator, io, &tmp, "move-c.txt", "c");
            defer allocator.free(c);
            const d = try seedFile(allocator, io, &tmp, "move-d.txt", "d");
            defer allocator.free(d);
            const window = try TestWindow.init(allocator, io, &.{ a, b, c, d }, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const execute = struct {
                fn run(host: @import("../../../../../editor/common/languages.zig").CommandHost, alloc: std.mem.Allocator, id: []const u8, json: []const u8) !void {
                    const args = try std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{});
                    try host.execute(host.context, .{ .id = id, .arguments = args });
                }
            }.run;
            const host = wb.commands.commandHost();
            try execute(host, arena.allocator(), "workbench.action.openEditorAtIndex", "[2]");
            try std.testing.expectEqualStrings("move-c.txt", wb.activeTab().?.input.getName());
            try execute(host, arena.allocator(), "workbench.action.openEditorAtIndex", "[-1]");
            try std.testing.expectEqualStrings("move-c.txt", wb.activeTab().?.input.getName());
            try execute(host, arena.allocator(), "workbench.action.openEditorAtIndex1", "[2]");
            const input = wb.activeTab().?.input;
            try std.testing.expectEqualStrings("move-a.txt", input.getName());
            const source = wb.activePane().?;
            try std.testing.expectError(error.InvalidCommandArgument, execute(host, arena.allocator(), "moveActiveEditor", "[{}]"));
            try execute(host, arena.allocator(), "moveActiveEditor", "[{\"to\":\"right\",\"value\":2}]");
            try std.testing.expectEqual(@as(usize, 2), source.group.model.indexOf(.{ .input = input }).?);
            try execute(host, arena.allocator(), "moveActiveEditor", "[{\"to\":\"center\"}]");
            try std.testing.expectEqual(@as(usize, 1), source.group.model.indexOf(.{ .input = input }).?);
            const other = source.group.model.getEditorByIndex(2).?;
            try source.group.model.setSelection(input, &.{other});
            try execute(host, arena.allocator(), "moveActiveEditor", "[{\"to\":\"right\",\"by\":\"group\"}]");
            try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
            try std.testing.expectEqual(@as(usize, 2), source.group.model.count());
            const target = wb.activePane().?;
            try std.testing.expect(target != source);
            try std.testing.expectEqual(@as(usize, 2), target.group.model.count());
            try std.testing.expect(target.group.model.activeEditor() == input);
            try std.testing.expect(target.group.model.indexOf(.{ .input = other }) != null);
        }

        test "Workbench: closing a dirty tab asks, cancel keeps it and save closes it" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "close.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.activeTab().?.ensureControllers();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.activePane().?;
            const hit = pane.hits.items[0];
            var click = ui.MouseEvent{
                .kind = .down,
                .x = hit.close_start.?,
                .y = pane.rect.y.snap(),
                .button = .left,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &click));
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());

            // A dirty tab opens the save confirmation instead of closing.
            try workbench.openPath(path);
            try workbench.activeTab().?.ensureControllers();
            try workbench.activeTab().?.editor.insertText("x");
            try renderFrame(workbench, &out.writer);
            const pane2 = workbench.activePane().?;
            var click2 = ui.MouseEvent{
                .kind = .down,
                .x = pane2.hits.items[0].close_start.?,
                .y = pane2.rect.y.snap(),
                .button = .left,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &click2));
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(workbench.isDialogOpen());

            try renderFrame(workbench, &out.writer);
            const dialog_text = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(dialog_text);
            try std.testing.expect(std.mem.indexOf(u8, dialog_text, "Do you want to save the changes") != null);
            try std.testing.expect(std.mem.indexOf(u8, dialog_text, "close.txt?") != null);
            try std.testing.expect(std.mem.indexOf(u8, dialog_text, "Your changes will be lost") != null);
            try std.testing.expect(std.mem.indexOf(u8, dialog_text, "Don't Save") != null);

            // Escape cancels the close and leaves the buffer dirty.
            var escape = ui.KeyEvent{ .key = .escape };
            workbench.ui_window.document().dispatchEvent(&escape);
            try std.testing.expect(escape.default_prevented);
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(workbench.activeTab().?.editor.isDirty());

            // Enter activates the focused primary button, saves, then closes.
            try renderFrame(workbench, &out.writer);
            const pane3 = workbench.activePane().?;
            var click3 = ui.MouseEvent{
                .kind = .down,
                .x = pane3.hits.items[0].close_start.?,
                .y = pane3.rect.y.snap(),
                .button = .left,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &click3));
            try std.testing.expect(workbench.isDialogOpen());
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            try waitForSaveCompletion(workbench, .closed);
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());

            const saved = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024));
            defer allocator.free(saved);
            try std.testing.expectEqualStrings("xalpha", saved);
        }

        test "Workbench: don't save closes a dirty tab without writing" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "discard.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.activeTab().?.ensureControllers();
            try workbench.activeTab().?.editor.insertText("local ");

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const pane = workbench.activePane().?;
            var click = ui.MouseEvent{
                .kind = .down,
                .x = pane.hits.items[0].close_start.?,
                .y = pane.rect.y.snap(),
                .button = .left,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &click));
            try std.testing.expect(workbench.isDialogOpen());

            var down = ui.KeyEvent{ .key = .down };
            workbench.ui_window.document().dispatchEvent(&down);
            try std.testing.expect(down.default_prevented);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());

            const unchanged = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024));
            defer allocator.free(unchanged);
            try std.testing.expectEqualStrings("alpha", unchanged);
        }

        test "Workbench: preview replacement and dirty pin" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "preview_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "preview_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.openPreviewPath(path_a);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(!workbench.activePane().?.group.model.isPinned(.{ .editor = workbench.activeTab().?.input }));

            try workbench.openPreviewPath(path_b);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(std.mem.endsWith(u8, workbench.activeTab().?.editor.path, "preview_b.txt"));

            try workbench.activeTab().?.ensureControllers();
            try workbench.activeTab().?.editor.insertText("x");
            try std.testing.expect(workbench.activePane().?.group.model.isPinned(.{ .editor = workbench.activeTab().?.input }));

            try workbench.openPreviewPath(path_a);
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
        }

        test "Workbench: close saved keeps dirty tabs" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "dirty_saved_a.txt", "a");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "dirty_saved_b.txt", "b");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(0);
            try workbench.activeTab().?.editor.insertText("x");
            try std.testing.expect(workbench.activeTab().?.editor.isDirty());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            var down = ui.MouseEvent{
                .kind = .down,
                .x = pane.hits.items[0].start + 1,
                .y = pane.rect.y.snap(),
                .button = .right,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &down));
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
            for (0..3) |_| try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .down }));
            var enter = ui.KeyEvent{ .key = .enter };
            _ = workbench.context_menu_service.handleKey(&enter);

            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expectEqualStrings("dirty_saved_a.txt", workbench.activeTab().?.input.getName());
            try std.testing.expect(workbench.activeTab().?.editor.isDirty());
        }

        test "Close All and Close Other Editors close the entire selected set but preserve sticky editors" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(allocator, io, &tmp, "sticky.txt", "one");
            defer allocator.free(first);
            const second = try seedFile(allocator, io, &tmp, "other.txt", "two");
            defer allocator.free(second);
            const third = try seedFile(allocator, io, &tmp, "active.txt", "three");
            defer allocator.free(third);
            const window = try TestWindow.init(allocator, io, &.{ first, second, third }, 60, 15);
            defer window.deinit();
            const wb = window.workbench;
            const pane = wb.activePane().?;
            const sticky = pane.tabs.items[0];
            _ = try pane.group.model.stick(sticky.input);
            try wb.commands.execute("workbench.action.closeOtherEditors");
            try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
            try std.testing.expect(pane.group.model.isSticky(.{ .editor = sticky.input }));
            try wb.openPath(second);
            try std.testing.expectEqual(@as(usize, 3), wb.tabCount());
            try wb.commands.execute("workbench.action.closeAllEditors");
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            try std.testing.expectEqual(sticky, wb.activeTab().?);
            try std.testing.expect(!wb.isDialogOpen());
        }

        test "Close All Editors confirms all dirty editors together and records one reopen batch" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(allocator, io, &tmp, "first.txt", "one");
            defer allocator.free(first);
            const second = try seedFile(allocator, io, &tmp, "second.txt", "two");
            defer allocator.free(second);
            const window = try TestWindow.init(allocator, io, &.{ first, second }, 60, 15);
            defer window.deinit();
            const wb = window.workbench;
            for (wb.activePane().?.tabs.items) |tab| try tab.editor.insertText("changed");
            try wb.commands.execute("workbench.action.closeAllEditors");
            try std.testing.expectEqual(@as(usize, 1), wb.dialog_service.model.dialogs.items.len);
            try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
            wb.dialog_service.model.close(2); // Cancel
            try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
            try std.testing.expect(!wb.isDialogOpen());
            try wb.commands.execute("workbench.action.closeAllEditors");
            wb.dialog_service.model.close(1); // Don't Save
            try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
            try std.testing.expect(!wb.isDialogOpen());
            try std.testing.expect(!wb.lifecycle.will_shutdown);
            try wb.commands.execute("workbench.action.reopenClosedEditor");
            try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
        }

        test "Open Previous and Next Editor traverse groups in grid order and skip empty groups" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "a.txt", "a");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "b.txt", "b");
            defer allocator.free(b);
            const c = try seedFile(allocator, io, &tmp, "c.txt", "c");
            defer allocator.free(c);
            const window = try TestWindow.init(allocator, io, &.{ a, b }, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const left = wb.activePane().?;
            try wb.group_actions.activateIndex(1);
            try wb.commands.execute("workbench.action.splitEditorRight");
            const right = wb.activePane().?;
            try wb.openPath(c);
            try wb.group_actions.activateIndex(0);
            try std.testing.expectEqualStrings("b.txt", wb.activeTab().?.input.getName());
            try wb.commands.execute("workbench.action.previousEditor");
            try std.testing.expectEqual(left, wb.activePane().?);
            try std.testing.expectEqualStrings("b.txt", wb.activeTab().?.input.getName());
            try wb.group_actions.navigateEditor(false);
            try std.testing.expectEqual(right, wb.activePane().?);
            try std.testing.expectEqualStrings("b.txt", wb.activeTab().?.input.getName());

            // Terminal :tabprevious still wraps only inside the active group.
            try wb.commands.execute("workbench.action.previousEditorInGroup");
            try std.testing.expectEqual(right, wb.activePane().?);
            try std.testing.expectEqualStrings("c.txt", wb.activeTab().?.input.getName());
            const empty = try wb.group_actions.newEmptyGroup(.RIGHT);
            try std.testing.expectEqual(@as(usize, 0), empty.tabs.items.len);
            try wb.commands.execute("workbench.action.previousEditor");
            try std.testing.expectEqual(right, wb.activePane().?);
            try std.testing.expectEqualStrings("c.txt", wb.activeTab().?.input.getName());
            try wb.group_actions.navigateEditor(false);
            try std.testing.expectEqual(left, wb.activePane().?);
            try std.testing.expectEqualStrings("a.txt", wb.activeTab().?.input.getName());
        }

        test "Editor close event records the actual sequential index for reopen history" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "a.txt", "a");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "b.txt", "b");
            defer allocator.free(b);
            const c = try seedFile(allocator, io, &tmp, "c.txt", "c");
            defer allocator.free(c);
            const window = try TestWindow.init(allocator, io, &.{ a, b, c }, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const pane = wb.activePane().?;
            const tab = pane.tabs.items[0];
            try std.testing.expectEqualStrings("a.txt", tab.input.getName());
            _ = try pane.group.model.moveEditor(tab.input, 2);
            try pane.activateTab(tab);
            const Event = @import("../../common/editorService.zig").IEditorCloseEvent;
            const Observer = struct {
                count: usize = 0,
                index: usize = 0,
                correct_editor: bool = false,
                fn closed(event: Event, self: *@This()) !void {
                    self.count += 1;
                    self.index = event.index;
                    self.correct_editor = std.mem.eql(u8, event.editor.getName(), "a.txt") and event.pinned and !event.sticky;
                }
            };
            var observer: Observer = .{};
            const listener = try wb.editor_api.on_did_close_editor.listen(&observer, Observer.closed);
            defer wb.editor_api.on_did_close_editor.unlisten(listener);
            try wb.commands.execute("workbench.action.closeActiveEditor");
            try std.testing.expectEqual(@as(usize, 1), observer.count);
            try std.testing.expectEqual(@as(usize, 2), observer.index);
            try std.testing.expect(observer.correct_editor);
            const closed = wb.history.closed_editors.items[wb.history.closed_editors.items.len - 1];
            try std.testing.expectEqual(@as(usize, 2), closed.index);
            const reopen = ui.KeyEvent{ .key = .{ .char = 't' }, .mods = .{ .ctrl = true, .shift = true } };
            try std.testing.expect(dispatchWindowShortcut(wb, &reopen));
            try std.testing.expectEqualStrings("a.txt", pane.group.model.getEditorByIndex(2).?.getName());
        }

        test "Workbench: group close confirmation veto keeps the entire editor set" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "confirm_a.txt", "a");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "confirm_b.txt", "b");
            defer allocator.free(b);
            const c = try seedFile(allocator, io, &tmp, "confirm_c.txt", "c");
            defer allocator.free(c);
            const window = try TestWindow.init(allocator, io, &.{ a, b, c }, 70, 15);
            defer window.deinit();
            const wb = window.workbench;
            for (0..2) |index| {
                try wb.group_actions.activateIndex(index);
                try wb.activeTab().?.editor.insertText("x");
            }
            try wb.group_actions.activateIndex(2);
            const pane = wb.activePane().?;
            const anchor = @import("../../../../../platform/contextview/browser/contextMenuService.zig").Anchor{ .x = 1, .y = 1 };
            try wb.editor_tab_menus.onTabContextMenu(pane, wb.activeTab().?, anchor);
            try chooseContextMenuItem(wb, "Close All");
            try std.testing.expect(wb.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 3), wb.tabCount());
            var save = ui.KeyEvent{ .key = .enter };
            wb.ui_window.document().dispatchEvent(&save);
            try std.testing.expect(save.default_prevented);
            try waitForSaveCompletion(wb, .next_dialog);
            try std.testing.expect(wb.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 3), wb.tabCount());
            var cancel = ui.KeyEvent{ .key = .escape };
            wb.ui_window.document().dispatchEvent(&cancel);
            try std.testing.expect(cancel.default_prevented);
            try std.testing.expect(!wb.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 3), wb.tabCount());
            try wb.editor_tab_menus.onTabContextMenu(pane, wb.activeTab().?, anchor);
            try chooseContextMenuItem(wb, "Close All");
            try std.testing.expect(wb.isDialogOpen());
            wb.ui_window.document().dispatchEvent(&save);
            try std.testing.expect(save.default_prevented);
            try waitForSaveCompletion(wb, .closed);
            try std.testing.expect(!wb.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
        }

        test "Remaining commands: tab pin, move, close and group lock" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(allocator, io, &tmp, "first.txt", "first");
            defer allocator.free(first);
            const second = try seedFile(allocator, io, &tmp, "second.txt", "second");
            defer allocator.free(second);
            const third = try seedFile(allocator, io, &tmp, "third.txt", "third");
            defer allocator.free(third);
            const window = try TestWindow.init(allocator, io, &.{ first, second, third }, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const pane = wb.activePane().?;
            try wb.commands.execute("workbench.action.openEditorAtIndex2");
            const tab = pane.activeTab().?;
            try wb.commands.execute("workbench.action.moveEditorToStart");
            try std.testing.expectEqual(@as(?usize, 0), pane.group.model.indexOfExact(tab.input));
            try wb.commands.execute("workbench.action.pinEditor");
            try std.testing.expect(pane.group.model.isSticky(.{ .editor = tab.input }));
            try wb.commands.execute("workbench.action.unpinEditor");
            try std.testing.expect(!pane.group.model.isSticky(.{ .editor = tab.input }));
            try wb.commands.execute("workbench.action.lockEditorGroup");
            try std.testing.expect(pane.group.model.isLocked());
            try wb.commands.execute("workbench.action.toggleEditorGroupLock");
            try std.testing.expect(!pane.group.model.isLocked());
            try wb.commands.execute("workbench.action.closeEditorsToTheRight");
            try std.testing.expectEqual(@as(usize, 1), pane.group.model.count());
        }

        test "Remaining commands: close all groups includes sticky tabs and empty groups" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "sticky.txt", "alpha");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.commands.execute("workbench.action.pinEditor");
            try wb.commands.execute("workbench.action.newGroupRight");
            try wb.commands.execute("workbench.action.newGroupBelow");
            try std.testing.expectEqual(@as(usize, 3), wb.groupCount());
            try wb.commands.execute("workbench.action.closeAllGroups");
            try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
            try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
            try wb.commands.execute("workbench.action.newGroupRight");
            try wb.commands.execute("workbench.action.closeAllGroups");
            try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
        }
    };
}
