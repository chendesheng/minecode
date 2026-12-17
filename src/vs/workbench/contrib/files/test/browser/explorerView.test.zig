// Mounted integration coverage for src/vs/workbench/contrib/files/test/browser/explorerView.test.ts.

const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const ui = @import("ui");
const Tab = @import("../../../../browser/parts/editor/editorPane.zig").Tab;
const Sidebar = @import("../../browser/views/explorerView.zig").Sidebar;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const pumpOpenForTests = TestWindow.pumpOpenForTests;
    const setWideSidebar = native.setWideSidebar;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    return struct {
        test "Workbench: sidebar renders and opens a file" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "side_a.txt", "alpha");
            defer allocator.free(path_a);

            const workbench_window = try TestWindow.init(allocator, io, &.{path_a}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            // Put the sidebar at the temp root and create the file it should open.
            var sidebar_file = try tmp.dir.createFile(io, "side_open.txt", .{});
            try sidebar_file.writeStreamingAll(io, "opened from sidebar");
            sidebar_file.close(io);

            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            try setWideSidebar(workbench);
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            workbench.focusSidebar();
            try std.testing.expect(workbench.part.group_views.items[0].rect.floatX() > 0);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "EXPLORER") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "side_open.txt") != null);

            const explorer_body = workbench.explorer.container.?.bodyRect("explorer").?;
            const click = ui.MouseEvent{ .kind = .down, .x = 4, .y = explorer_body.y.snap() + 1 };
            try dispatchWindowPointer(workbench, click);
            pumpOpenForTests(workbench);
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            try std.testing.expectEqualStrings("side_open.txt", workbench.activeTab().?.input.getName());
            // A single click previews the file without moving focus out of the tree.
            try std.testing.expectEqual(.sidebar, workbench.focus);

            const ctrl_b = ui.KeyEvent{ .key = .{ .char = 'b' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_b));
            try std.testing.expect(!workbench.layout.isVisible(.sidebar));
            // A hidden sidebar cannot receive the shortcut that shows it again.
            var show = ctrl_b;
            workbench.ui_window.document().dispatchEvent(&show);
            try std.testing.expect(show.default_prevented);
            try std.testing.expect(workbench.layout.isVisible(.sidebar));
        }

        test "Workbench: Explorer exclusions track visible group editors across tab switches" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, ".minecode");
            try tmp.dir.writeFile(io, .{ .sub_path = ".minecode/settings.json", .data =
                \\{"files.exclude":{"hidden.txt":true},"explorer.excludeGitIgnore":false}
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "hidden.txt", .data = "hidden" });
            try tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "visible" });
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
            const hidden = try std.fs.path.join(allocator, &.{ root, "hidden.txt" });
            defer allocator.free(hidden);
            const other = try std.fs.path.join(allocator, &.{ root, "other.txt" });
            defer allocator.free(other);
            const window = try TestWindow.init(allocator, io, &.{ other, hidden }, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.group_actions.activateIndex(0);
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            const view = wb.explorer.view.?;
            const item = view.model.findClosest(hidden).?;
            try std.testing.expect(item.is_excluded);
            const Row = struct {
                fn visible(tree: *Sidebar) bool {
                    for (0..tree.count()) |index| {
                        const row = tree.renderedItem(index) orelse continue;
                        if (std.mem.eql(u8, row.name, "hidden.txt")) return true;
                    }
                    return false;
                }
            };
            try std.testing.expect(!Row.visible(view));
            try wb.group_actions.activateIndex(1);
            try std.testing.expect(Row.visible(view));
            try wb.group_actions.activateIndex(0);
            try std.testing.expect(!Row.visible(view));
            try std.testing.expectEqual(2, wb.tabCount());
        }

        test "Workbench: Explorer click keeps list focus and j/k navigation" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var file_a = try tmp.dir.createFile(io, "a.txt", .{});
            try file_a.writeStreamingAll(io, "a");
            file_a.close(io);
            var file_b = try tmp.dir.createFile(io, "b.txt", .{});
            try file_b.writeStreamingAll(io, "b");
            file_b.close(io);

            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const window = try TestWindow.init(allocator, io, &.{}, 70, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setWorkspaceFolders(&.{root});
            try wb.initSidebarFromWorkspace();
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);

            const body = wb.explorer.container.?.bodyRect("explorer").?;
            const click = ui.MouseEvent{ .kind = .down, .x = 4, .y = body.y.snap() };
            try dispatchWindowPointer(wb, click);
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            try std.testing.expectEqualStrings("a.txt", wb.activeTab().?.input.getName());
            // A single click previews the file but keeps the Explorer focused.
            try std.testing.expectEqual(.sidebar, wb.focus);

            var j = ui.KeyEvent{ .key = .{ .char = 'j' } };
            try std.testing.expect(dispatchWindowKey(wb, &j));
            try std.testing.expectEqualStrings("b.txt", wb.explorer.view.?.selectedNode().?.name);
            var k = ui.KeyEvent{ .key = .{ .char = 'k' } };
            try std.testing.expect(dispatchWindowKey(wb, &k));
            try std.testing.expectEqualStrings("a.txt", wb.explorer.view.?.selectedNode().?.name);

            // The terminal decoder emits ordinary printable input as a text run, so
            // the list bindings must see a one-character run as a key press.
            var text_j = ui.KeyEvent{ .key = .{ .text = "j" } };
            try std.testing.expect(dispatchWindowKey(wb, &text_j));
            try std.testing.expectEqualStrings("b.txt", wb.explorer.view.?.selectedNode().?.name);
            var text_k = ui.KeyEvent{ .key = .{ .text = "k" } };
            try std.testing.expect(dispatchWindowKey(wb, &text_k));
            try std.testing.expectEqualStrings("a.txt", wb.explorer.view.?.selectedNode().?.name);

            // A pasted "j" is text input, not a list key press.
            var pasted_j = ui.KeyEvent{ .key = .{ .text = "j" }, .from_paste = true };
            try std.testing.expect(!dispatchWindowKey(wb, &pasted_j));
            try std.testing.expectEqualStrings("a.txt", wb.explorer.view.?.selectedNode().?.name);

            // Clicking the already-open preview again takes the existing-input path,
            // which focuses the editor unless the preview open preserves focus.
            try dispatchWindowPointer(wb, click);
            pumpOpenForTests(wb);
            try std.testing.expectEqualStrings("a.txt", wb.activeTab().?.input.getName());
            try std.testing.expectEqual(.sidebar, wb.focus);
        }

        test "Workbench: opening a file reveals it in the Explorer" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            try tmp.dir.createDirPath(io, "src");
            var file = try tmp.dir.createFile(io, "src/revealed.txt", .{});
            try file.writeStreamingAll(io, "revealed");
            file.close(io);

            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const path = try std.fmt.allocPrint(allocator, "{s}/src/revealed.txt", .{root});
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.openPath(path);
            pumpSidebarForTests(workbench);

            const selected = workbench.explorer.view.?.selectedNode().?;
            try std.testing.expectEqualStrings("revealed.txt", selected.name);
            try std.testing.expect(workbench.explorer.view.?.isExpanded(selected.parent.?));
        }

        test "Workbench: explorer.autoReveal false disables selection" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            try tmp.dir.createDirPath(io, ".minecode");
            var settings = try tmp.dir.createFile(io, ".minecode/settings.json", .{});
            try settings.writeStreamingAll(io, "{\"explorer.autoReveal\": false}");
            settings.close(io);
            var file = try tmp.dir.createFile(io, "no_reveal.txt", .{});
            try file.writeStreamingAll(io, "x");
            file.close(io);

            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            const path = try std.fmt.allocPrint(allocator, "{s}/no_reveal.txt", .{root});
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.openPath(path);
            pumpSidebarForTests(workbench);

            const selected = workbench.explorer.view.?.selectedNode().?;
            try std.testing.expect(!std.mem.eql(u8, selected.name, "no_reveal.txt"));
        }

        test "Workbench: switching tabs reveals the active file" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var a = try tmp.dir.createFile(io, "a.txt", .{});
            try a.writeStreamingAll(io, "a");
            a.close(io);
            var b = try tmp.dir.createFile(io, "b.txt", .{});
            try b.writeStreamingAll(io, "b");
            b.close(io);

            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const path_a = try std.fmt.allocPrint(allocator, "{s}/a.txt", .{root});
            defer allocator.free(path_a);
            const path_b = try std.fmt.allocPrint(allocator, "{s}/b.txt", .{root});
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.openPath(path_a);
            try workbench.openPath(path_b);
            try std.testing.expectEqualStrings("b.txt", workbench.explorer.view.?.selectedNode().?.name);

            try workbench.commands.execute("workbench.action.previousEditorInGroup");
            try std.testing.expectEqualStrings("a.txt", workbench.activeTab().?.input.getName());
            try std.testing.expectEqualStrings("a.txt", workbench.explorer.view.?.selectedNode().?.name);

            // Editor service events reveal resources even when another sidebar
            // composite is open; no native tab-switch or render hook is required.
            _ = try workbench.showActivityById("search");
            try workbench.editor_api.openEditor(path_b, .{});
            try std.testing.expectEqualStrings("b.txt", workbench.explorer.view.?.selectedNode().?.name);
            _ = try workbench.showActivityById("explorer");
            try std.testing.expectEqualStrings("b.txt", workbench.explorer.view.?.selectedNode().?.name);
        }

        test "Workbench: Explorer expands a directory symlink and opens a file inside" {
            if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
            const ExplorerItem = @import("../../common/explorerModel.zig").ExplorerItem;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            try tmp.dir.createDirPath(io, "real");
            var inner = try tmp.dir.createFile(io, "real/inner.txt", .{});
            try inner.writeStreamingAll(io, "inside link");
            inner.close(io);
            try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });

            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            const inner_path = try std.fmt.allocPrint(allocator, "{s}/link/inner.txt", .{root});
            defer allocator.free(inner_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            workbench.focusSidebar();

            const sidebar = workbench.explorer.view.?;
            const link = sidebar.model.roots.items[0].getChild("link").?;
            try std.testing.expect(link.is_directory);
            try std.testing.expect(link.is_symbolic_link);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const rect = sidebar.last_rect;
            const left = rect.x.snap();
            const top = rect.y.snap() + sidebar.header_rows;

            const RowPosition = struct {
                fn find(sidebar_: *Sidebar, item: *ExplorerItem) ?usize {
                    var index: usize = 0;
                    while (index < sidebar_.count()) : (index += 1) {
                        if (sidebar_.renderedItem(index) == item) return index;
                    }
                    return null;
                }
            };

            // A single click on the twistie expands the linked directory; before the
            // type was resolved the row was a file and the click tried to open it.
            const link_click = ui.MouseEvent{
                .kind = .down,
                .x = left + 2,
                .y = top + (RowPosition.find(sidebar, link) orelse return error.TestUnexpectedResult),
                .button = .left,
            };
            try dispatchWindowPointer(workbench, link_click);
            try std.testing.expect(sidebar.hasPendingLoad());
            // Drive the same window scheduler and completion event as the running
            // workbench rather than waiting on the old detached worker directly.
            pumpSidebarForTests(workbench);
            try std.testing.expect(!sidebar.hasPendingLoad());
            try std.testing.expect(sidebar.isExpanded(link));
            const inner_item = link.getChild("inner.txt") orelse return error.TestUnexpectedResult;

            // A single click on the child opens it through the link path and reads the
            // target, so files inside a linked directory have their real content.
            try renderFrame(workbench, &out.writer);
            const inner_click = ui.MouseEvent{
                .kind = .down,
                .x = left + 2,
                .y = top + (RowPosition.find(sidebar, inner_item) orelse return error.TestUnexpectedResult),
                .button = .left,
            };
            try dispatchWindowPointer(workbench, inner_click);
            pumpOpenForTests(workbench);
            const tab = workbench.activeTab() orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(inner_path, tab.editor.path);
            var content = try tab.editor.model.getLineContent(1);
            defer content.deinit();
            try std.testing.expectEqualStrings("inside link", content.items);
        }

        test "Workbench: explorer sticky headers pin the folder ancestors" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            try tmp.dir.createDirPath(io, "aaa/bbb/ccc");
            var file_a = try tmp.dir.createFile(io, "aaa/a.txt", .{});
            try file_a.writeStreamingAll(io, "a");
            file_a.close(io);
            var file_b = try tmp.dir.createFile(io, "aaa/bbb/b.txt", .{});
            try file_b.writeStreamingAll(io, "b");
            file_b.close(io);
            for (0..12) |i| {
                var name_buffer: [32]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buffer, "aaa/bbb/ccc/f{d:0>2}.txt", .{i});
                var file = try tmp.dir.createFile(io, name, .{});
                try file.writeStreamingAll(io, "x");
                file.close(io);
            }

            const seed = try seedFile(allocator, io, &tmp, "sticky_seed.txt", "seed");
            defer allocator.free(seed);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{seed}, 60, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            workbench.focusSidebar();

            var first_frame: std.Io.Writer.Allocating = .init(allocator);
            defer first_frame.deinit();
            try renderFrame(workbench, &first_frame.writer);

            const sidebar = workbench.explorer.view.?;
            const deep = try std.fmt.allocPrint(allocator, "{s}/aaa/bbb/ccc/f11.txt", .{root});
            defer allocator.free(deep);
            try sidebar.revealPath(deep);
            pumpSidebarForTests(workbench);

            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);

            try std.testing.expectEqual(@as(usize, 3), sidebar.tree.stickyScrollNodes().len);
            const explorer_body = workbench.explorer.container.?.bodyRect("explorer").?;
            const sticky_top = explorer_body.y.snap();
            const sticky_a = try workbench.ui_window.grid().rowText(allocator, sticky_top);
            defer allocator.free(sticky_a);
            const sticky_b = try workbench.ui_window.grid().rowText(allocator, sticky_top + 1);
            defer allocator.free(sticky_b);
            const sticky_c = try workbench.ui_window.grid().rowText(allocator, sticky_top + 2);
            defer allocator.free(sticky_c);
            try std.testing.expect(std.mem.indexOf(u8, sticky_a, "aaa") != null);
            try std.testing.expect(std.mem.indexOf(u8, sticky_b, "bbb") != null);
            try std.testing.expect(std.mem.indexOf(u8, sticky_c, "ccc") != null);
            const keys = workbench.context_keys.interface();
            try std.testing.expect(!keys.getContextKeyValue("treestickyScrollFocused").boolean);
            try std.testing.expect(keys.getContextKeyValue("listFocus").boolean);

            // Tab moves the focus into the sticky widget; Escape leaves the widget
            // before the side bar returns focus to the editor.
            var tab = ui.KeyEvent{ .key = .tab };
            try std.testing.expect(dispatchWindowKey(workbench, &tab));
            try std.testing.expect(sidebar.tree.stickyScrollFocused());
            try std.testing.expect(keys.getContextKeyValue("treestickyScrollFocused").boolean);
            try std.testing.expect(!keys.getContextKeyValue("listFocus").boolean);
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(workbench, &escape));
            try std.testing.expect(!sidebar.tree.stickyScrollFocused());
            try std.testing.expect(!keys.getContextKeyValue("treestickyScrollFocused").boolean);
            try std.testing.expect(keys.getContextKeyValue("listFocus").boolean);
            try std.testing.expectEqual(.sidebar, workbench.focus);

            // The next Escape runs `list.clear` and clears the single selection/focus
            // row; a further Escape then leaves the side bar for the editor.
            try std.testing.expect(sidebar.selectedNode() != null);
            try std.testing.expect(dispatchWindowKey(workbench, &escape));
            try std.testing.expect(sidebar.selectedNode() == null);
            try std.testing.expectEqual(.sidebar, workbench.focus);
            try std.testing.expect(dispatchWindowKey(workbench, &escape));
            try std.testing.expectEqual(.editor, workbench.focus);

            // Sticky-scroll-focused commands operate on the pinned row and clear the
            // sticky focus before returning to normal tree focus.
            workbench.focusSidebar();
            var sticky_tab = ui.KeyEvent{ .key = .tab };
            try std.testing.expect(dispatchWindowKey(workbench, &sticky_tab));
            try std.testing.expect(sidebar.tree.stickyScrollFocused());
            try workbench.commands.execute("list.stickyScrollselect");
            try std.testing.expect(!sidebar.tree.stickyScrollFocused());
            try std.testing.expectEqualStrings("aaa", sidebar.selectedNode().?.name);

            try std.testing.expect(dispatchWindowKey(workbench, &sticky_tab));
            try workbench.commands.execute("list.stickyScrolltoggleExpand");
            try std.testing.expect(!sidebar.tree.stickyScrollFocused());
            try std.testing.expectEqualStrings("aaa", sidebar.selectedNode().?.name);

            try std.testing.expect(dispatchWindowKey(workbench, &sticky_tab));
            try workbench.commands.execute("list.stickyScroll.collapse");
            try std.testing.expect(!sidebar.tree.stickyScrollFocused());
            try std.testing.expect(sidebar.tree.isCollapsed(sidebar.selectedNode().?));
        }

        test "Workbench: Explorer window hit dispatch toggles folders, opens previews and keeps focus across recycle" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            try tmp.dir.createDirPath(io, "aaa/bbb/ccc");
            var file_a = try tmp.dir.createFile(io, "aaa/a.txt", .{});
            try file_a.writeStreamingAll(io, "a");
            file_a.close(io);
            var file_b = try tmp.dir.createFile(io, "aaa/bbb/b.txt", .{});
            try file_b.writeStreamingAll(io, "b");
            file_b.close(io);
            for (0..12) |index| {
                var name_buffer: [32]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buffer, "aaa/bbb/ccc/f{d:0>2}.txt", .{index});
                var file = try tmp.dir.createFile(io, name, .{});
                try file.writeStreamingAll(io, "x");
                file.close(io);
            }
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 14);
            defer workbench_window.deinit();
            const workbench = workbench_window.workbench;
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            workbench.focusSidebar();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const sidebar = workbench.explorer.view orelse return error.ExpectedExplorerSidebar;
            const ExplorerItem = @import("../../common/explorerModel.zig").ExplorerItem;
            const Row = struct {
                fn locate(sidebar_: *Sidebar, item: *ExplorerItem) ?usize {
                    for (0..sidebar_.count()) |index| {
                        if (sidebar_.renderedItem(index) == item) return index;
                    }
                    return null;
                }
            };
            const body = workbench.explorer.container.?.bodyRect("explorer") orelse return error.ExpectedExplorerBody;
            const body_x = body.x.snap();
            const body_y = body.y.snap();

            // The folder twistie is a mounted row node. Expanding it must go through
            // the window hit target and leave the list focused.
            const aaa = sidebar.model.roots.items[0].getChild("aaa") orelse return error.ExpectedFolder;
            try std.testing.expect(!sidebar.isExpanded(aaa));
            const toggle_x = body_x + 2;
            const toggle_y = body_y + (Row.locate(sidebar, aaa) orelse return error.ExpectedFolderRow);
            try std.testing.expect((try workbench.ui_window.elementFromPoint(toggle_x, toggle_y)) != null);
            var toggle: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = toggle_x, .y = toggle_y };
            _ = try workbench.ui_window.dispatchMouseAt(&toggle);
            pumpSidebarForTests(workbench);
            try std.testing.expect(sidebar.isExpanded(aaa));
            try std.testing.expectEqual(.sidebar, workbench.focus);
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(sidebar.tree.focused());

            // A single click on the file label opens the preview while focus remains
            // on the Explorer list.
            const file = aaa.getChild("a.txt") orelse return error.ExpectedExplorerFile;
            const file_x = body_x + 10;
            const file_y = body_y + (Row.locate(sidebar, file) orelse return error.ExpectedFileRow);
            try std.testing.expect((try workbench.ui_window.elementFromPoint(file_x, file_y)) != null);
            var file_click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = file_x, .y = file_y };
            _ = try workbench.ui_window.dispatchMouseAt(&file_click);
            pumpOpenForTests(workbench);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expectEqualStrings("a.txt", workbench.activeTab().?.input.getName());
            try std.testing.expectEqual(.sidebar, workbench.focus);
            try std.testing.expect(sidebar.tree.focused());

            // Revealing a deep file scrolls old row nodes out of the viewport and
            // materializes the sticky widget. Focus stays on the list, and a sticky
            // row click goes through its mounted data-sticky-index target.
            const deep = try std.fmt.allocPrint(allocator, "{s}/aaa/bbb/ccc/f11.txt", .{root});
            defer allocator.free(deep);
            const scroll_before_reveal = sidebar.tree.scrollTop();
            try sidebar.revealPath(deep);
            pumpSidebarForTests(workbench);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqualStrings("f11.txt", sidebar.selectedNode().?.name);
            try std.testing.expect(sidebar.tree.scrollTop() > scroll_before_reveal);
            try std.testing.expectEqual(@as(usize, 3), sidebar.tree.stickyScrollNodes().len);
            try std.testing.expectEqual(.sidebar, workbench.focus);
            try std.testing.expect(sidebar.tree.focused());

            const sticky_x = body_x + 10;
            const sticky_y = body_y + 1;
            try std.testing.expect((try workbench.ui_window.elementFromPoint(sticky_x, sticky_y)) != null);
            var sticky_click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = sticky_x, .y = sticky_y };
            _ = try workbench.ui_window.dispatchMouseAt(&sticky_click);
            try std.testing.expectEqualStrings("bbb", sidebar.selectedNode().?.name);
            try std.testing.expect(!sidebar.tree.stickyScrollFocused());
            try std.testing.expectEqual(.sidebar, workbench.focus);
            try std.testing.expect(sidebar.tree.focused());

            // A later reveal recycles the sticky-clicked row and the newly revealed
            // rows. The focused list still receives keyboard navigation afterwards.
            try sidebar.revealPath(deep);
            pumpSidebarForTests(workbench);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqualStrings("f11.txt", sidebar.selectedNode().?.name);
            try std.testing.expectEqual(.sidebar, workbench.focus);
            try std.testing.expect(sidebar.tree.focused());
            var up = ui.KeyEvent{ .key = .up };
            try std.testing.expect(dispatchWindowKey(workbench, &up));
            try std.testing.expect(!std.mem.eql(u8, "f11.txt", sidebar.selectedNode().?.name));
        }

        test "Workbench: Explorer resource navigator centralizes keyboard and pointer opens" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try seedFile(allocator, io, &tmp, "navigator-a.txt", "a");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "navigator-b.txt", "b");
            defer allocator.free(path_b);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
            defer allocator.free(settings_path);
            const window = try TestWindow.init(allocator, io, &.{}, 60, 14);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings_path});
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view orelse return error.ExpectedExplorerSidebar;
            const root_item = sidebar.model.roots.items[0];
            const file_a = root_item.getChild("navigator-a.txt") orelse return error.ExpectedFile;
            const file_b = root_item.getChild("navigator-b.txt") orelse return error.ExpectedFile;
            const Row = struct {
                fn locate(sidebar_: *Sidebar, item: anytype) ?usize {
                    for (0..sidebar_.count()) |index| {
                        if (sidebar_.renderedItem(index) == item) return index;
                    }
                    return null;
                }
            };

            // A keyboard selection change opens a preview while leaving focus on the
            // tree. Enter then pins the same file and moves focus to the editor.
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            var down = ui.KeyEvent{ .key = .down };
            try std.testing.expect(dispatchWindowKey(wb, &down));
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            try std.testing.expectEqualStrings("navigator-b.txt", wb.activeTab().?.input.getName());
            try std.testing.expectEqual(.sidebar, wb.focus);
            try std.testing.expect(!wb.activePane().?.group.model.isPinned(.{ .editor = wb.activeTab().?.input }));

            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            try std.testing.expect(wb.activePane().?.group.model.isPinned(.{ .editor = wb.activeTab().?.input }));
            try std.testing.expectEqual(.editor, wb.focus);

            // In double-click mode a single click only selects. A detail-2 click opens
            // the file pinned and focused through the navigator's double-click path.
            try wb.setUserConfigurationValue("workbench.list.openMode", .{ .string = "doubleClick" });
            wb.focusSidebar();
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const body = wb.explorer.container.?.bodyRect("explorer") orelse return error.ExpectedExplorerBody;
            const click_x = body.x.snap() + 10;
            const click_y = body.y.snap() + (Row.locate(sidebar, file_a) orelse return error.ExpectedFileRow);
            const single_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = click_x, .y = click_y };
            try dispatchWindowPointer(wb, single_click);
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            try std.testing.expectEqualStrings("navigator-b.txt", wb.activeTab().?.input.getName());

            var double_click = single_click;
            double_click.detail = 2;
            try dispatchWindowPointer(wb, double_click);
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
            try std.testing.expectEqualStrings("navigator-a.txt", wb.activeTab().?.input.getName());
            try std.testing.expect(wb.activePane().?.group.model.isPinned(.{ .editor = wb.activeTab().?.input }));
            try std.testing.expectEqual(.editor, wb.focus);

            // Alt-click opens beside while preserving focus, matching the navigator's
            // side-by-side modifier path.
            try wb.setUserConfigurationValue("workbench.list.openMode", .{ .string = "singleClick" });
            wb.focusSidebar();
            const source_group = wb.part.service.activeGroup();
            const y_b = body.y.snap() + (Row.locate(sidebar, file_b) orelse return error.ExpectedFileRow);
            const side_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = click_x, .y = y_b, .mods = .{ .alt = true } };
            try dispatchWindowPointer(wb, side_click);
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
            try std.testing.expect(wb.part.service.activeGroup() == source_group);
            try std.testing.expectEqualStrings("navigator-a.txt", wb.activeTab().?.input.getName());
            try std.testing.expectEqual(.sidebar, wb.focus);
            var destination_name: []const u8 = "";
            for (wb.part.group_views.items) |pane| {
                if (pane.group == source_group) continue;
                destination_name = if (pane.activeTab()) |tab| tab.input.getName() else "";
            }
            try std.testing.expectEqualStrings("navigator-b.txt", destination_name);
            // Repeated Alt-clicking reuses the side group without stealing focus.
            try dispatchWindowPointer(wb, side_click);
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
            try std.testing.expect(wb.part.service.activeGroup() == source_group);
            try std.testing.expectEqual(.sidebar, wb.focus);
        }

        test "Workbench: Ctrl-click toggles Explorer selection without opening a resource" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try seedFile(allocator, io, &tmp, "ctrl-click-a.txt", "a");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "ctrl-click-b.txt", "b");
            defer allocator.free(path_b);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view orelse return error.ExpectedExplorerSidebar;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            const root_item = sidebar.model.roots.items[0];
            const file_b = root_item.getChild("ctrl-click-b.txt") orelse return error.ExpectedFile;
            const Row = struct {
                fn locate(sidebar_: *Sidebar, item: anytype) ?usize {
                    for (0..sidebar_.count()) |index| {
                        if (sidebar_.renderedItem(index) == item) return index;
                    }
                    return null;
                }
            };
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const body = wb.explorer.container.?.bodyRect("explorer") orelse return error.ExpectedExplorerBody;
            const y_b = body.y.snap() + (Row.locate(sidebar, file_b) orelse return error.ExpectedFileRow);
            const selection = &sidebar.tree.tree.view.widget;

            // Upstream ListView returns from pointer handling when the multiple-selection
            // controller recognizes Ctrl-click. It toggles selection but never fires
            // onPointer, so no ResourceNavigator open event is emitted.
            try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
            const before = selection.getSelection();
            const ctrl_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = body.x.snap() + 10, .y = y_b, .mods = .{ .ctrl = true } };
            try dispatchWindowPointer(wb, ctrl_click);
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
            try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
            try std.testing.expectEqual(.sidebar, wb.focus);
            try std.testing.expect(before.len == 1);
            try std.testing.expectEqual(@as(usize, 2), selection.getSelection().len);
            try std.testing.expect(std.mem.indexOfScalar(usize, selection.getSelection(), Row.locate(sidebar, file_b).?) != null);

            // A second Ctrl-click removes the row again, still without opening it.
            try dispatchWindowPointer(wb, ctrl_click);
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
            try std.testing.expectEqual(@as(usize, 1), selection.getSelection().len);
        }
    };
}
