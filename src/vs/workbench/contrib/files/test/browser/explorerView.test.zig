// Mounted integration coverage for src/vs/workbench/contrib/files/test/browser/explorerView.test.ts.

const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const Sidebar = @import("../../browser/views/explorerView.zig").Sidebar;
const ExplorerItemType = @import("../../common/explorerModel.zig").ExplorerItem;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

const sidebar_part_mod = @import("../../../../browser/parts/sidebar/sidebarPart.zig");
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

        test "Workbench: Explorer keyboard navigation keeps focus when opening a markdown preview" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try seedFile(allocator, io, &tmp, "a.md", "# A");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "b.md", "# B");
            defer allocator.free(path_b);
            const settings_path = try seedFile(
                allocator,
                io,
                &tmp,
                "settings.json",
                "{\"workbench.editorAssociations\":{\"*.md\":\"vscode.markdown.preview.editor\"}}",
            );
            defer allocator.free(settings_path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings_path});
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            const sidebar = wb.explorer.view orelse return error.ExpectedExplorerSidebar;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            wb.focusSidebar();

            var down = ui.KeyEvent{ .key = .down };
            try std.testing.expect(dispatchWindowKey(wb, &down));
            pumpOpenForTests(wb);
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            const preview_tab = wb.activeTab().?;
            try std.testing.expectEqualStrings("b.md", preview_tab.input.getName());
            try std.testing.expect(preview_tab.markdown_preview != null);
            try std.testing.expectEqual(.sidebar, wb.focus);
            try std.testing.expect(sidebar.tree.focused());
            try std.testing.expect(wb.sidebar_part.pane.activeContainer().?.contains(wb.ui_window.document().focusedElement()));

            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            pumpOpenForTests(wb);
            try std.testing.expect(wb.activePane().?.group.model.isPinned(.{ .editor = preview_tab.input }));
            try std.testing.expectEqual(.editor, wb.focus);
            try std.testing.expectEqual(preview_tab.pointerElement().?, wb.ui_window.document().focusedElement());

            // Toggling preview from a focused editor keeps focus in the editor.
            var toggle = ui.KeyEvent{ .key = .{ .char = 'v' }, .mods = .{ .ctrl = true, .shift = true } };
            try std.testing.expect(dispatchWindowKey(wb, &toggle));
            try std.testing.expect(preview_tab.markdown_preview == null);
            try std.testing.expectEqual(.editor, wb.focus);
            try std.testing.expect(preview_tab.element.?.contains(wb.ui_window.document().focusedElement()));
            try std.testing.expect(dispatchWindowKey(wb, &toggle));
            try std.testing.expect(preview_tab.markdown_preview != null);
            try std.testing.expectEqual(.editor, wb.focus);
            try std.testing.expectEqual(preview_tab.pointerElement().?, wb.ui_window.document().focusedElement());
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

        test "Workbench: select all, focus parent, collapse all and preserve-focus commands" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "dir/a.txt", "a");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "dir/b.txt", "b");
            defer allocator.free(path_b);
            const path_z = try seedFile(allocator, io, &tmp, "z.txt", "z");
            defer allocator.free(path_z);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const window = try TestWindow.init(allocator, io, &.{path_z}, 80, 20);
            const wb = window.workbench;
            defer window.deinit();
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            try std.testing.expectEqualStrings("a.txt", sidebar.selectedNode().?.name);

            // Enable selection navigation for this Explorer registration so the
            // updateFocus contract is observable.
            for (wb.lists.lists.items) |registration| {
                if (registration.widget.focus == &sidebar.list_focus) registration.widget.selection_navigation = true;
            }

            // list.focusAnyDown uses the same focus move as list.focusDown.
            try wb.commands.execute("list.focusAnyDown");
            try std.testing.expectEqualStrings("b.txt", sidebar.selectedNode().?.name);

            // Starting on b.txt, select all selects the visible children of its
            // parent folder (a.txt and b.txt), not unrelated top-level z.txt.
            try wb.commands.execute("list.selectAll");
            try std.testing.expectEqual(@as(usize, 2), sidebar.tree.tree.view.widget.getSelection().len);

            // The old selection has two rows, so focusParent moves only the focus.
            try wb.commands.execute("list.focusParent");
            const focus_index = sidebar.tree.tree.view.focusIndex() orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("dir", sidebar.tree.renderedItem(focus_index).?.name);
            try std.testing.expectEqual(@as(usize, 2), sidebar.tree.tree.view.widget.getSelection().len);

            // Collapse all to focus collapses the focused folder and selects it.
            const count_before_collapse = sidebar.tree.count();
            try wb.commands.execute("list.collapseAllToFocus");
            try std.testing.expectEqualStrings("dir", sidebar.selectedNode().?.name);
            try std.testing.expect(sidebar.tree.count() < count_before_collapse);

            // Expand again, then collapse all top-level collapsible children.
            try wb.commands.execute("list.expand");
            const count_after_expand = sidebar.tree.count();
            try wb.commands.execute("list.collapseAll");
            try std.testing.expect(sidebar.tree.count() < count_after_expand);

            // Selecting a file with selectAndPreserveFocus opens it in the editor
            // without taking focus away from the sidebar.
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            try wb.commands.execute("list.selectAndPreserveFocus");
            pumpOpenForTests(wb);
            try std.testing.expectEqualStrings("a.txt", wb.activeTab().?.input.getName());
            try std.testing.expectEqual(.sidebar, wb.focus);
        }

        test "Workbench: list scroll, expand selection and toggle selection commands" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var first_path_owned: ?[]u8 = null;
            defer if (first_path_owned) |path| allocator.free(path);
            for (0..20) |index| {
                var name_buffer: [32]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buffer, "f{d:0>2}.txt", .{index});
                const path = try seedFile(allocator, io, &tmp, name, "x");
                if (index == 0) {
                    first_path_owned = path;
                } else {
                    allocator.free(path);
                }
            }
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const window = try TestWindow.init(allocator, io, &.{}, 70, 16);
            const wb = window.workbench;
            defer window.deinit();
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(first_path_owned.?);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const widget = &sidebar.tree.tree.view.widget;
            try std.testing.expectEqualStrings("f00.txt", sidebar.selectedNode().?.name);
            try std.testing.expectEqual(@as(f64, 0), widget.scrollTop());

            try wb.commands.execute("list.scrollDown");
            try std.testing.expect(widget.scrollTop() > 0);
            try wb.commands.execute("list.scrollUp");
            try std.testing.expectEqual(@as(f64, 0), widget.scrollTop());

            try wb.commands.execute("list.expandSelectionDown");
            try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, widget.getSelection());
            try std.testing.expectEqual(@as(?usize, 1), sidebar.tree.tree.view.focusIndex());
            try wb.commands.execute("list.expandSelectionUp");
            try std.testing.expectEqualSlices(usize, &.{0}, widget.getSelection());
            try std.testing.expectEqual(@as(?usize, 0), sidebar.tree.tree.view.focusIndex());

            try wb.commands.execute("list.toggleSelection");
            try std.testing.expectEqualSlices(usize, &.{}, widget.getSelection());
            try wb.commands.execute("list.toggleSelection");
            try std.testing.expectEqualSlices(usize, &.{0}, widget.getSelection());
        }

        test "Workbench: slash search jumps through the focused Explorer" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const names = [_][]const u8{ "alpha.txt", "beta.txt", "gamma.txt", "delta.txt" };
            for (names) |name| {
                var file = try tmp.dir.createFile(io, name, .{});
                try file.writeStreamingAll(io, "x");
                file.close(io);
            }
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const first_path = try std.fmt.allocPrint(allocator, "{s}/alpha.txt", .{root});
            defer allocator.free(first_path);
            const window = try TestWindow.init(allocator, io, &.{}, 70, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try wb.openPath(first_path);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            try std.testing.expectEqualStrings("alpha.txt", wb.explorer.view.?.selectedNode().?.name);

            // The terminal decoder emits printable input as text runs: `/` opens the
            // input and the typed run filters the list.
            var slash = ui.KeyEvent{ .key = .{ .text = "/" } };
            try std.testing.expect(dispatchWindowKey(wb, &slash));
            try std.testing.expect(wb.list_search_controller.listSearchActive());
            try std.testing.expect(wb.ui_window.document().focusedElement().?.isTag(.input));
            try std.testing.expect(wb.context_keys.getValue("inputFocus").boolean);

            var ga = ui.KeyEvent{ .key = .{ .text = "ga" } };
            try std.testing.expect(dispatchWindowKey(wb, &ga));
            try std.testing.expectEqualStrings("gamma.txt", wb.explorer.view.?.selectedNode().?.name);

            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
            try std.testing.expect(!wb.context_keys.getValue("inputFocus").boolean);
            try std.testing.expectEqualStrings("gamma.txt", wb.explorer.view.?.selectedNode().?.name);

            // Escape restores the selection from before the search.
            try std.testing.expect(dispatchWindowKey(wb, &slash));
            var d = ui.KeyEvent{ .key = .{ .text = "d" } };
            try std.testing.expect(dispatchWindowKey(wb, &d));
            try std.testing.expectEqualStrings("delta.txt", wb.explorer.view.?.selectedNode().?.name);
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
            try std.testing.expectEqualStrings("gamma.txt", wb.explorer.view.?.selectedNode().?.name);

            // The input replaces the side bar title row while it is open.
            try std.testing.expect(dispatchWindowKey(wb, &slash));
            var zz = ui.KeyEvent{ .key = .{ .text = "zz" } };
            try std.testing.expect(dispatchWindowKey(wb, &zz));
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const title = sidebar_part_mod.layout(&wb.sidebar_part, wb.geometry().sidebarRect()).title;
            const title_text = try wb.ui_window.grid().rowText(allocator, ui.cell.snap(title.y));
            defer allocator.free(title_text);
            try std.testing.expect(std.mem.indexOf(u8, title_text, "/zz") != null);
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
            try std.testing.expect(dispatchWindowKey(wb, &slash));
            wb.list_search_controller.list_search.in_chord = true;
            try wb.sidebar_part.setVisible(false);
            try std.testing.expect(!wb.list_search_controller.list_search.in_chord);
            try std.testing.expect(wb.list_search_controller.list_search.widget == null);
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
            try std.testing.expectEqualStrings("gamma.txt", wb.explorer.view.?.selectedNode().?.name);
        }

        test "Workbench: automatic type navigation starts on printable sidebar input" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const names = [_][]const u8{ "alpha.txt", "beta.txt", "gamma.txt", "delta.txt" };
            for (names) |name| {
                var file = try tmp.dir.createFile(io, name, .{});
                try file.writeStreamingAll(io, "x");
                file.close(io);
            }
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const first_path = try std.fmt.allocPrint(allocator, "{s}/alpha.txt", .{root});
            defer allocator.free(first_path);

            const window = try TestWindow.init(allocator, io, &.{}, 70, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try wb.openPath(first_path);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            try std.testing.expectEqualStrings("alpha.txt", wb.explorer.view.?.selectedNode().?.name);

            // Default Automatic mode starts the same visible type-navigation input as
            // the slash trigger, seeded with the first printable text run.
            var gamma_text = ui.KeyEvent{ .key = .{ .text = "gamma" } };
            const body = wb.sidebar_part.pane.activeContainer() orelse return error.MissingSidebar;
            try std.testing.expect(@import("../../../../../base/browser/ui/viewBody.zig").ViewBody.dispatchKeyTo(body.firstChild() orelse body, &gamma_text));
            try std.testing.expect(wb.list_search_controller.listSearchActive());
            try std.testing.expectEqualStrings("gamma.txt", wb.explorer.view.?.selectedNode().?.name);

            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
            try std.testing.expectEqualStrings("alpha.txt", wb.explorer.view.?.selectedNode().?.name);

            var beta_char = ui.KeyEvent{ .key = .{ .char = 'b' } };
            try std.testing.expect(dispatchWindowKey(wb, &beta_char));
            try std.testing.expect(wb.list_search_controller.listSearchActive());
            try std.testing.expectEqualStrings("beta.txt", wb.explorer.view.?.selectedNode().?.name);
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expectEqualStrings("alpha.txt", wb.explorer.view.?.selectedNode().?.name);

            // Modified input never starts automatic type navigation.
            var ctrl_text = ui.KeyEvent{ .key = .{ .text = "qqq" }, .mods = .{ .ctrl = true } };
            _ = dispatchWindowKey(wb, &ctrl_text);
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
            var alt_text = ui.KeyEvent{ .key = .{ .text = "qqq" }, .mods = .{ .alt = true } };
            _ = dispatchWindowKey(wb, &alt_text);
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
            try std.testing.expectEqualStrings("alpha.txt", wb.explorer.view.?.selectedNode().?.name);

            // A focused search input owns the keyboard instead of the focused list.
            _ = try wb.showActivityById("search");
            wb.focusSidebar();
            const keys = &wb.context_keys;
            try std.testing.expect(keys.getValue("inputFocus").boolean);
            var delta_text = ui.KeyEvent{ .key = .{ .text = "delta" } };
            _ = dispatchWindowKey(wb, &delta_text);
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
        }

        test "Workbench: typeNavigationMode setting and context keys choose automatic or trigger" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const names = [_][]const u8{ "alpha.txt", "beta.txt", "gamma.txt", "delta.txt" };
            for (names) |name| {
                var file = try tmp.dir.createFile(io, name, .{});
                try file.writeStreamingAll(io, "x");
                file.close(io);
            }
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const first_path = try std.fmt.allocPrint(allocator, "{s}/alpha.txt", .{root});
            defer allocator.free(first_path);

            const window = try TestWindow.init(allocator, io, &.{}, 70, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try wb.openPath(first_path);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const settings_path = try seedFile(allocator, io, &tmp, "type-navigation-settings.json", "{}");
            defer allocator.free(settings_path);
            try wb.setUserSettingsPaths(&.{settings_path});
            const keys = &wb.context_keys;
            try std.testing.expectEqualStrings("", keys.getValue("listTypeNavigationMode").string);
            try std.testing.expect(keys.getValue("listAutomaticKeyboardNavigation").boolean);

            var escape = ui.KeyEvent{ .key = .escape };
            var text = ui.KeyEvent{ .key = .{ .text = "delta" } };
            _ = dispatchWindowKey(wb, &text);
            try std.testing.expect(wb.list_search_controller.listSearchActive());
            _ = dispatchWindowKey(wb, &escape);

            // The setting chooses trigger mode by default when no context override
            // exists: printable input falls through to normal key handling.
            try wb.configuration_api.updateValue("workbench.list.typeNavigationMode", .{ .string = "trigger" }, .USER);
            try std.testing.expectEqualStrings("trigger", wb.configuration_api.getString("workbench.list.typeNavigationMode").?);
            text = .{ .key = .{ .text = "delta" } };
            _ = dispatchWindowKey(wb, &text);
            try std.testing.expect(!wb.list_search_controller.listSearchActive());

            // listTypeNavigationMode takes priority over the setting.
            const mode_key = try keys.createKey("listTypeNavigationMode", .{ .string = "" });
            mode_key.set(.{ .string = "automatic" });
            text = .{ .key = .{ .text = "delta" } };
            _ = dispatchWindowKey(wb, &text);
            try std.testing.expect(wb.list_search_controller.listSearchActive());
            _ = dispatchWindowKey(wb, &escape);

            try wb.configuration_api.updateValue("workbench.list.typeNavigationMode", .{ .string = "automatic" }, .USER);
            mode_key.set(.{ .string = "trigger" });
            text = .{ .key = .{ .text = "beta" } };
            _ = dispatchWindowKey(wb, &text);
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
            mode_key.reset();
            text = .{ .key = .{ .text = "beta" } };
            _ = dispatchWindowKey(wb, &text);
            try std.testing.expect(wb.list_search_controller.listSearchActive());
            _ = dispatchWindowKey(wb, &escape);

            // The deprecated boolean only forces Trigger when false.
            const legacy_key = try keys.createKey("listAutomaticKeyboardNavigation", .{ .boolean = true });
            legacy_key.set(.{ .boolean = false });
            text = .{ .key = .{ .text = "gamma" } };
            _ = dispatchWindowKey(wb, &text);
            try std.testing.expect(!wb.list_search_controller.listSearchActive());
            legacy_key.set(.{ .boolean = true });
            text = .{ .key = .{ .text = "gamma" } };
            _ = dispatchWindowKey(wb, &text);
            try std.testing.expect(wb.list_search_controller.listSearchActive());
        }

        test "Workbench: interactive tree find input drives pattern, navigation and highlight decoration" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const alpha = try seedFile(allocator, io, &tmp, "alpha.txt", "alpha");
            defer allocator.free(alpha);
            const alphabet = try seedFile(allocator, io, &tmp, "alphabet.txt", "alphabet");
            defer allocator.free(alphabet);
            const beta = try seedFile(allocator, io, &tmp, "beta.txt", "beta");
            defer allocator.free(beta);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const window = try TestWindow.init(allocator, io, &.{alpha}, 70, 16);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const explorer = wb.explorer.view.?;
            const tree = explorer.tree.tree.view;
            const initial_count = tree.count();

            // The tree can open independently of a command or a window key event.
            const listeners = tree.on_did_render_find.listenerCount();
            tree.openFind();
            try std.testing.expect(wb.list_search_controller.treeFindInputActive());
            try std.testing.expect(wb.context_keys.interface().getContextKeyValue("treeFindOpen").boolean);
            try std.testing.expectEqual(listeners + 1, tree.on_did_render_find.listenerCount());
            wb.focusEditor();
            try std.testing.expect(!wb.list_search_controller.treeFindInputActive());
            try std.testing.expectEqual(listeners, tree.on_did_render_find.listenerCount());
            wb.focusSidebar();
            try std.testing.expect(wb.list_search_controller.treeFindInputActive());
            try std.testing.expectEqual(listeners + 1, tree.on_did_render_find.listenerCount());
            tree.closeFind();
            try std.testing.expectEqual(listeners, tree.on_did_render_find.listenerCount());
            try std.testing.expect(!wb.list_search_controller.treeFindInputActive());
            try std.testing.expect(!wb.context_keys.interface().getContextKeyValue("treeFindOpen").boolean);

            try wb.commands.execute("list.find");
            try std.testing.expect(tree.isFindOpen());
            try std.testing.expect(wb.list_search_controller.treeFindInputActive());
            try std.testing.expectEqualStrings("", wb.list_search_controller.tree_find.query[0..wb.list_search_controller.tree_find.query_len]);

            var alpha_text = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(dispatchWindowKey(wb, &alpha_text));
            try std.testing.expectEqualStrings("alpha", tree.find_pattern.items);
            try std.testing.expectEqual(@as(usize, 2), tree.find_match_count);
            try std.testing.expectEqual(@as(usize, 2), tree.find_match_rows.items.len);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const query = wb.list_search_controller.input_node.?;
            try std.testing.expect(wb.ui_window.document().focusedElement() == query);
            try std.testing.expect(wb.ui_window.document().text_cursor.?.owner == query);
            const caret = Desktop.cursorCell(wb) orelse return error.MissingSearchCursor;
            try std.testing.expectEqual(query.boundingRect().y.snap(), caret.row);
            try std.testing.expectEqual(query.boundingRect().x.snap() + 5, caret.col);
            try std.testing.expectEqual(@as(usize, 2), tree.widget.view.find_matches.len);
            try std.testing.expect(tree.widget.view.find_current != null);
            try std.testing.expectEqual(@as(usize, 1), tree.currentFindMatch());

            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try std.testing.expect(tree.isFindOpen());
            try std.testing.expectEqual(@as(usize, 2), tree.currentFindMatch());
            try std.testing.expectEqual(tree.widget.view.find_current.?, tree.focus_index.?);
            const status = query.nextSibling().?.firstChild().?;
            try std.testing.expectEqualStrings("  2/2", status.textData());

            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try std.testing.expectEqual(@as(usize, 1), tree.currentFindMatch());
            var reverse = ui.KeyEvent{ .key = .enter, .mods = .{ .shift = true } };
            try std.testing.expect(dispatchWindowKey(wb, &reverse));
            try std.testing.expectEqual(@as(usize, 2), tree.currentFindMatch());

            var backspace = ui.KeyEvent{ .key = .backspace };
            try std.testing.expect(dispatchWindowKey(wb, &backspace));
            try std.testing.expectEqualStrings("alph", tree.find_pattern.items);
            try std.testing.expectEqualStrings("alph", wb.list_search_controller.tree_find.query[0..wb.list_search_controller.tree_find.query_len]);

            try wb.commands.execute("list.toggleFindMode");
            try std.testing.expect(tree.find_mode == .filter);
            try std.testing.expect(tree.count() < initial_count);
            try std.testing.expect(std.mem.endsWith(u8, status.textData(), " filter"));
            try std.testing.expectEqual(@as(usize, 0), tree.widget.view.find_matches.len);
            try std.testing.expect(wb.list_search_controller.treeFindInputActive());
            try wb.commands.execute("list.toggleFindMode");
            try std.testing.expect(tree.find_mode == .highlight);
            try std.testing.expectEqual(@as(usize, 2), tree.widget.view.find_matches.len);

            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expect(!tree.isFindOpen());
            try std.testing.expect(!wb.list_search_controller.treeFindInputActive());
            try std.testing.expect(wb.sidebar_part.pane.activeContainer().?.contains(wb.ui_window.document().focusedElement()));
            try std.testing.expectEqual(@as(usize, 0), tree.find_pattern.items.len);
            try std.testing.expectEqual(initial_count, tree.count());

            try wb.commands.execute("list.find");
            try std.testing.expect(wb.list_search_controller.treeFindInputActive());
            try wb.commands.execute("list.closeFind");
            try std.testing.expect(!tree.isFindOpen());
            try std.testing.expect(!wb.list_search_controller.treeFindInputActive());

            tree.openFind();
            try std.testing.expect(wb.list_search_controller.treeFindInputActive());
            try wb.setWorkspaceFolders(&.{});
            try std.testing.expect(!wb.list_search_controller.treeFindInputActive());
            try std.testing.expect(wb.list_search_controller.tree_find.widget == null);
            try std.testing.expect(wb.list_search_controller.find_render_listener == null);
        }

        test "Workbench: opens a folder workspace with no initial tabs" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var file = try tmp.dir.createFile(io, "folder_file.txt", .{});
            try file.writeStreamingAll(io, "from folder");
            file.close(io);

            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setWorkspaceFolders(&.{root});
            try setWideSidebar(workbench);
            try workbench.initSidebarFromWorkspace();
            pumpSidebarForTests(workbench);
            workbench.focusSidebar();

            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
            try std.testing.expect(workbench.activeTab() == null);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "EXPLORER") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "folder_file.txt") != null);

            const explorer_body = workbench.explorer.container.?.bodyRect("explorer").?;
            const click = ui.MouseEvent{ .kind = .down, .x = 4, .y = explorer_body.y.snap() };
            try dispatchWindowPointer(workbench, click);
            pumpOpenForTests(workbench);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expectEqualStrings("folder_file.txt", workbench.activeTab().?.input.getName());
        }

        test "Workbench: Explorer row clicks work below sticky headers at the bottom" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "aaa/bbb");
            for (0..20) |index| {
                var name_buffer: [32]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buffer, "aaa/bbb/f{d:0>2}.txt", .{index});
                var file = try tmp.dir.createFile(io, name, .{});
                try file.writeStreamingAll(io, "x");
                file.close(io);
            }
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const window = try TestWindow.init(allocator, io, &.{}, 70, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            const deep = try std.fmt.allocPrint(allocator, "{s}/aaa/bbb/f19.txt", .{root});
            defer allocator.free(deep);
            try wb.explorer.view.?.revealPath(deep);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const sidebar = wb.explorer.view.?;
            const body = wb.explorer.container.?.bodyRect("explorer").?;
            const body_x = body.x.snap();
            const body_y = body.y.snap();
            const body_h = body.h.snap();
            // Scroll to bottom with wheel events and render.
            for (0..10) |_| {
                const wheel = ui.MouseEvent{ .kind = .wheel, .x = body_x + 4, .y = body_y + 1, .delta_y = 3 };
                try dispatchWindowPointer(wb, wheel);
                try renderFrame(wb, &out.writer);
            }
            try std.testing.expectEqual(@as(f64, sidebar.tree.tree.view.widget.view.maxScroll()), sidebar.tree.scrollTop());
            try std.testing.expect(sidebar.tree.stickyScrollNodes().len > 0);

            // The row below the pinned headers remains hittable and opens.
            const click_row = body_h - 2;
            const scroll_row: usize = @intFromFloat(sidebar.tree.scrollTop());
            const expected = sidebar.renderedItem(scroll_row + click_row) orelse return error.ExpectedRow;
            const expected_name = try allocator.dupe(u8, expected.name);
            defer allocator.free(expected_name);
            var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = body_x + 4, .y = body_y + click_row };
            _ = try wb.ui_window.dispatchMouseAt(&click);
            pumpOpenForTests(wb);
            try std.testing.expectEqualStrings(expected_name, sidebar.selectedNode().?.name);
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            try std.testing.expectEqualStrings(expected_name, wb.activeTab().?.input.getName());
        }

        test "Workbench: Explorer scrollbar uses the theme slider color and drags the tree" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            for (0..20) |index| {
                var name_buffer: [32]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buffer, "f{d:0>2}.txt", .{index});
                var file = try tmp.dir.createFile(io, name, .{});
                try file.writeStreamingAll(io, "x");
                file.close(io);
            }
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const color_utils = @import("../../../../../platform/theme/common/colorUtils.zig");
            const color_theme = @import("../../../../services/themes/common/colorThemeData.zig");
            const theme_colors_mod = @import("../../../../browser/themeColors.zig");
            var registry = color_utils.ColorRegistry.init(allocator);
            defer registry.deinit();
            const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "explorer-scrollbar", &.{
                .{ "editor.background", "#000000" },
                .{ "scrollbarSlider.background", "#ff0000" },
            });
            defer theme.deinit();
            const palette = theme_colors_mod.ThemeColors.init(theme);

            const window = try TestWindow.init(allocator, io, &.{}, 70, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            const sidebar = wb.explorer.view.?;
            sidebar.setThemeColors(&palette);
            try renderFrame(wb, &out.writer);

            const body = wb.explorer.container.?.bodyRect("explorer").?;
            const body_x = body.x.snap();
            const body_y = body.y.snap();
            const body_w = body.w.snap();
            const body_h = body.h.snap();
            const scrollbar_x = body_x + body_w - 1;
            const view = &sidebar.tree.tree.view.widget.view;
            try std.testing.expect(view.dom_host.?.scroll_view.hasVerticalScrollbar());
            const grid = wb.ui_window.grid();
            try std.testing.expectEqual(
                ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 }),
                grid.bg[grid.index(scrollbar_x, body_y)],
            );

            const selected_before = if (sidebar.selectedNode()) |item| try allocator.dupe(u8, item.name) else null;
            defer if (selected_before) |name| allocator.free(name);
            const tabs_before = wb.tabCount();
            const max_scroll = view.maxScroll();
            try std.testing.expect(max_scroll > 0);

            // Drag the thumb from the top row to the bottom of the viewport.
            var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = scrollbar_x, .y = body_y };
            _ = try wb.ui_window.dispatchMouseAt(&down);
            try std.testing.expect(wb.ui_window.document().pointer_capture != null);
            var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = scrollbar_x, .y = body_y + body_h - 1 };
            _ = try wb.ui_window.dispatchMouseAt(&move);
            try std.testing.expectEqual(max_scroll, view.scroll_top);
            try std.testing.expect(wb.ui_window.document().pointer_capture != null);
            var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = scrollbar_x, .y = body_y + body_h - 1 };
            _ = try wb.ui_window.dispatchMouseAt(&up);
            try std.testing.expect(wb.ui_window.document().pointer_capture == null);

            // The scrollbar press and drag do not activate the selected row.
            try std.testing.expectEqual(tabs_before, wb.tabCount());
            if (selected_before) |name| try std.testing.expectEqualStrings(name, sidebar.selectedNode().?.name);
            try renderFrame(wb, &out.writer);
            const last_row = try wb.ui_window.grid().rowText(allocator, body_y + body_h - 1);
            defer allocator.free(last_row);
            try std.testing.expect(std.mem.indexOf(u8, last_row, "f19.txt") != null);
        }

        test "Workbench: Explorer context keys follow the selected resource" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "folder");
            const path_a = try seedFile(allocator, io, &tmp, "a.txt", "a");
            defer allocator.free(path_a);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const folder_path = try std.fmt.allocPrint(allocator, "{s}/folder", .{root});
            defer allocator.free(folder_path);

            const window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);

            const keys = &wb.context_keys;
            try std.testing.expect(keys.getValue("foldersViewVisible").boolean);
            try std.testing.expect(keys.getValue("filesExplorerFocus").boolean);
            try std.testing.expect(!keys.getValue("explorerResourceIsRoot").boolean);
            try std.testing.expect(!keys.getValue("explorerResourceIsFolder").boolean);
            try std.testing.expect(!keys.getValue("explorerResourceReadonly").boolean);
            try std.testing.expect(!keys.getValue("explorerResourceParentReadonly").boolean);
            try std.testing.expect(!keys.getValue("explorerResourceMoveableToTrash").boolean);

            try wb.files_configuration.updateReadonly(.{ .scheme = "file", .path = .{ .raw = path_a } }, true);
            try std.testing.expect(keys.getValue("explorerResourceReadonly").boolean);
            try wb.files_configuration.updateReadonly(.{ .scheme = "file", .path = .{ .raw = path_a } }, null);
            try std.testing.expect(!keys.getValue("explorerResourceReadonly").boolean);

            try wb.files_configuration.updateReadonly(.{ .scheme = "file", .path = .{ .raw = root } }, true);
            try std.testing.expect(keys.getValue("explorerResourceParentReadonly").boolean);
            try std.testing.expect(!keys.getValue("explorerResourceReadonly").boolean);
            try wb.files_configuration.updateReadonly(.{ .scheme = "file", .path = .{ .raw = root } }, null);

            try sidebar.revealPath(folder_path);
            pumpSidebarForTests(wb);
            try std.testing.expect(keys.getValue("explorerResourceIsFolder").boolean);
            try std.testing.expect(!keys.getValue("explorerResourceIsRoot").boolean);

            wb.focusEditor();
            try std.testing.expect(!keys.getValue("filesExplorerFocus").boolean);
            _ = try wb.showActivityById("search");
            try std.testing.expect(!keys.getValue("foldersViewVisible").boolean);
            _ = try wb.showActivityById("explorer");
            wb.focusSidebar();
            try std.testing.expect(keys.getValue("foldersViewVisible").boolean);
        }

        test "Workbench: Explorer rename and delete commands update disk, tabs and tree" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try window_fixture.seedBinary(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(path_b);
            const root = std.fs.path.dirname(path_a).?;

            const window = try TestWindow.init(allocator, io, &.{path_a}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try wb.openPath(path_a);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            try std.testing.expectEqualStrings("a.txt", sidebar.selectedNode().?.name);

            var frame_out: std.Io.Writer.Allocating = .init(allocator);
            defer frame_out.deinit();
            try renderFrame(wb, &frame_out.writer);
            try wb.commands.execute("renameFile");
            try std.testing.expect(!wb.quick_access.isOpen());
            const edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try std.testing.expect(wb.ui_window.document().focusedElement().?.isTag(.input));
            try std.testing.expectEqualStrings("a.txt", edit.getValue());

            // Invalid names and duplicates stay in the inline input like upstream.
            try edit.setValue("b.txt");
            try std.testing.expect(std.mem.indexOf(u8, edit.validationMessage().?.content, "already exists") != null);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try std.testing.expect(sidebar.activeInlineEdit() != null);
            try std.testing.expect(!wb.quick_access.isOpen());
            try edit.setValue("   ");
            try std.testing.expect(std.mem.indexOf(u8, edit.validationMessage().?.content, "must be provided") != null);
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try std.testing.expect(sidebar.activeInlineEdit() != null);
            try edit.setValue("renamed.txt");
            try std.testing.expect(edit.validationMessage() == null);
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try std.testing.expect(!wb.quick_access.isOpen());
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);

            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "a.txt", .{}));
            _ = try tmp.dir.statFile(io, "renamed.txt", .{});
            try std.testing.expectEqualStrings("renamed.txt", sidebar.selectedNode().?.name);
            try std.testing.expectEqualStrings("renamed.txt", wb.activeTab().?.input.getName());

            const renamed_path = try std.fmt.allocPrint(allocator, "{s}/renamed.txt", .{root});
            defer allocator.free(renamed_path);
            try sidebar.revealPath(renamed_path);
            pumpSidebarForTests(wb);
            wb.focusSidebar();

            // Cancelling keeps the file; confirming deletes it and closes its tab.
            try wb.commands.execute("deleteFile");
            try std.testing.expect(wb.isDialogOpen());
            try std.testing.expect(std.mem.indexOf(u8, wb.dialog_service.model.first().?.args.message, "permanently delete 'renamed.txt'") != null);
            wb.dialog_service.model.close(1);
            _ = try tmp.dir.statFile(io, "renamed.txt", .{});

            try wb.commands.execute("deleteFile");
            try std.testing.expect(wb.isDialogOpen());
            wb.dialog_service.model.close(0);
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "renamed.txt", .{}));
            try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
            try std.testing.expectEqualStrings("b.txt", sidebar.selectedNode().?.name);
        }

        test "Workbench: Explorer rename updates an open image preview tab title" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try window_fixture.seedBinary(allocator, io, &tmp, "logo.png", &window_fixture.test_png_1x1);
            defer allocator.free(path);
            const root = std.fs.path.dirname(path).?;

            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path);
            pumpSidebarForTests(wb);
            try std.testing.expectEqualStrings("logo.png", sidebar.selectedNode().?.name);
            try std.testing.expect(wb.activeTab().?.isImage());

            try wb.commands.execute("renameFile");
            const edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try edit.setValue("renamed.png");
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            const deadline = time_compat.milliTimestamp(io) + 5000;
            var renamed = false;
            while (time_compat.milliTimestamp(io) < deadline) {
                if (wb.activeTab()) |tab| if (tab.isImage() and std.mem.eql(u8, tab.input.getName(), "renamed.png")) {
                    renamed = true;
                    break;
                };
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(renamed);
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);

            _ = try tmp.dir.statFile(io, "renamed.png", .{});
            try std.testing.expectEqualStrings("renamed.png", sidebar.selectedNode().?.name);
            const tab = wb.activeTab().?;
            try std.testing.expect(tab.isImage());
            try std.testing.expectEqualStrings("renamed.png", tab.input.getName());
            try std.testing.expectEqualStrings("renamed.png", std.fs.path.basename(tab.image_input.?.path));

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "renamed.png") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "logo.png") == null);
        }

        test "Workbench: Explorer refreshes for external file create and delete" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "nested/deeper");
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(path_a);
            const leaf_path = try window_fixture.seedBinary(allocator, io, &tmp, "nested/deeper/leaf.txt", "leaf");
            defer allocator.free(leaf_path);
            const root = std.fs.path.dirname(path_a).?;
            const external_path = try std.fs.path.join(allocator, &.{ root, "external.txt" });
            defer allocator.free(external_path);
            const nested_external_path = try std.fs.path.join(allocator, &.{ root, "nested/deeper/external.txt" });
            defer allocator.free(nested_external_path);

            const window = try TestWindow.init(allocator, io, &.{path_a}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(leaf_path);
            pumpSidebarForTests(wb);

            const Row = struct {
                fn has(tree: *Sidebar, name: []const u8) bool {
                    for (0..tree.count()) |index| {
                        const row = tree.renderedItem(index) orelse continue;
                        if (std.mem.eql(u8, row.name, name)) return true;
                    }
                    return false;
                }

                fn waitForChange(
                    workbench: *@TypeOf(wb.*),
                    tree: *Sidebar,
                    name: []const u8,
                    present: bool,
                ) !void {
                    var guard: usize = 0;
                    while (guard < 200) : (guard += 1) {
                        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io) + 600);
                        pumpSidebarForTests(workbench);
                        if (has(tree, name) == present) return;
                        io.sleep(.fromMilliseconds(5), .awake) catch {};
                    }
                    return error.ExplorerRefreshTimeout;
                }
            };

            // External top-level create and delete.
            try tmp.dir.writeFile(io, .{ .sub_path = "external.txt", .data = "outside" });
            wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .ADDED, .resource = external_path }});
            try Row.waitForChange(wb, sidebar, "external.txt", true);
            try std.testing.expect(Row.has(sidebar, "external.txt"));

            try tmp.dir.deleteFile(io, "external.txt");
            wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .DELETED, .resource = external_path }});
            try Row.waitForChange(wb, sidebar, "external.txt", false);
            try std.testing.expect(!Row.has(sidebar, "external.txt"));

            // An expanded directory keeps its expansion while its contents are
            // refreshed from disk.
            try tmp.dir.writeFile(io, .{ .sub_path = "nested/deeper/external.txt", .data = "deep" });
            wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .ADDED, .resource = nested_external_path }});
            try Row.waitForChange(wb, sidebar, "external.txt", true);
            try std.testing.expect(Row.has(sidebar, "external.txt"));
            try std.testing.expect(Row.has(sidebar, "leaf.txt"));

            try tmp.dir.deleteFile(io, "nested/deeper/external.txt");
            wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .DELETED, .resource = nested_external_path }});
            try Row.waitForChange(wb, sidebar, "external.txt", false);
            try std.testing.expect(!Row.has(sidebar, "external.txt"));
            try std.testing.expect(Row.has(sidebar, "leaf.txt"));
        }

        test "Workbench: Explorer defers external changes while editing" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(path_a);
            const root = std.fs.path.dirname(path_a).?;
            const external_path = try std.fs.path.join(allocator, &.{ root, "external.txt" });
            defer allocator.free(external_path);

            const window = try TestWindow.init(allocator, io, &.{path_a}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            const Row = struct {
                fn has(tree: *Sidebar, name: []const u8) bool {
                    for (0..tree.count()) |index| {
                        const row = tree.renderedItem(index) orelse continue;
                        if (std.mem.eql(u8, row.name, name)) return true;
                    }
                    return false;
                }
            };
            try std.testing.expect(!Row.has(sidebar, "external.txt"));

            try wb.commands.execute("explorer.newFile");
            try std.testing.expect(sidebar.activeInlineEdit() != null);
            var frame_out: std.Io.Writer.Allocating = .init(allocator);
            defer frame_out.deinit();
            try renderFrame(wb, &frame_out.writer);

            try tmp.dir.writeFile(io, .{ .sub_path = "external.txt", .data = "outside" });
            wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .ADDED, .resource = external_path }});
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(io) + 600);
            pumpSidebarForTests(wb);
            try std.testing.expect(!Row.has(sidebar, "external.txt"));

            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expect(sidebar.activeInlineEdit() == null);
            var guard: usize = 0;
            while (guard < 200) : (guard += 1) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io) + 600);
                pumpSidebarForTests(wb);
                if (Row.has(sidebar, "external.txt")) break;
                io.sleep(.fromMilliseconds(5), .awake) catch {};
            }
            try std.testing.expect(Row.has(sidebar, "external.txt"));
        }

        test "Workbench: Explorer refreshes on window focus" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(path_a);
            const root = std.fs.path.dirname(path_a).?;

            const window = try TestWindow.init(allocator, io, &.{path_a}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            const sidebar = wb.explorer.view.?;
            const Row = struct {
                fn has(tree: *Sidebar, name: []const u8) bool {
                    for (0..tree.count()) |index| {
                        const row = tree.renderedItem(index) orelse continue;
                        if (std.mem.eql(u8, row.name, name)) return true;
                    }
                    return false;
                }
            };
            try std.testing.expect(!Row.has(sidebar, "missed.txt"));

            try tmp.dir.writeFile(io, .{ .sub_path = "missed.txt", .data = "missed event" });
            try wb.host_service.setFocus(false);
            try wb.host_service.setFocus(true);
            pumpSidebarForTests(wb);
            try std.testing.expect(Row.has(sidebar, "missed.txt"));
        }

        test "Workbench: Explorer Vim a/r/d keys invoke new, rename and delete" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try window_fixture.seedBinary(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(path_b);
            const root = std.fs.path.dirname(path_a).?;

            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            try std.testing.expectEqualStrings("a.txt", sidebar.selectedNode().?.name);

            var frame_out: std.Io.Writer.Allocating = .init(allocator);
            defer frame_out.deinit();
            try renderFrame(wb, &frame_out.writer);
            var key_a = ui.KeyEvent{ .key = .{ .char = 'a' } };
            try std.testing.expect(dispatchWindowKey(wb, &key_a));
            try std.testing.expect(!wb.quick_access.isOpen());
            const new_edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try std.testing.expectEqualStrings("", new_edit.getValue());
            try new_edit.setValue("vim_new.txt");
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            _ = try tmp.dir.statFile(io, "vim_new.txt", .{});
            try std.testing.expectEqualStrings("vim_new.txt", wb.activeTab().?.input.getName());

            wb.focusSidebar();
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            var text_r = ui.KeyEvent{ .key = .{ .text = "r" } };
            try std.testing.expect(dispatchWindowKey(wb, &text_r));
            try std.testing.expect(!wb.quick_access.isOpen());
            const rename_edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try std.testing.expectEqualStrings("a.txt", rename_edit.getValue());
            try rename_edit.setValue("vim_renamed.txt");
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "a.txt", .{}));
            _ = try tmp.dir.statFile(io, "vim_renamed.txt", .{});
            try std.testing.expectEqualStrings("vim_renamed.txt", sidebar.selectedNode().?.name);

            const renamed_path = try std.fmt.allocPrint(allocator, "{s}/vim_renamed.txt", .{root});
            defer allocator.free(renamed_path);
            try sidebar.revealPath(renamed_path);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            var key_d = ui.KeyEvent{ .key = .{ .char = 'd' } };
            try std.testing.expect(dispatchWindowKey(wb, &key_d));
            try std.testing.expect(wb.isDialogOpen());
            try std.testing.expect(std.mem.indexOf(u8, wb.dialog_service.model.first().?.args.message, "vim_renamed.txt") != null);
            wb.dialog_service.model.close(0);
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "vim_renamed.txt", .{}));
            try std.testing.expect(sidebar.selectedNode() != null);

            // The keys remain list-scoped: the editor still receives ordinary typing.
            wb.focusEditor();
            var editor_key = ui.KeyEvent{ .key = .{ .char = 'a' } };
            _ = dispatchWindowKey(wb, &editor_key);
            try std.testing.expect(!wb.quick_access.isOpen());
            try std.testing.expect(!wb.isDialogOpen());
        }

        test "Workbench: Explorer create validation, subfolders and nested rename" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "existing.txt", "alpha");
            defer allocator.free(path_a);
            const root = std.fs.path.dirname(path_a).?;

            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);

            var frame_out: std.Io.Writer.Allocating = .init(allocator);
            defer frame_out.deinit();
            try renderFrame(wb, &frame_out.writer);
            try wb.commands.execute("explorer.newFile");
            try std.testing.expect(!wb.quick_access.isOpen());
            const new_edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try std.testing.expectEqualStrings("", new_edit.getValue());
            var enter = ui.KeyEvent{ .key = .enter };
            try new_edit.setValue("existing.txt");
            try std.testing.expect(std.mem.indexOf(u8, new_edit.validationMessage().?.content, "already exists") != null);
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try std.testing.expect(sidebar.activeInlineEdit() != null);
            try new_edit.setValue("/bad");
            try std.testing.expect(std.mem.indexOf(u8, new_edit.validationMessage().?.content, "start with a slash") != null);
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try std.testing.expect(sidebar.activeInlineEdit() != null);
            try new_edit.setValue("created.txt");
            try std.testing.expect(new_edit.validationMessage() == null);
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            _ = try tmp.dir.statFile(io, "created.txt", .{});

            wb.focusSidebar();
            try wb.commands.execute("workbench.files.action.createFolderFromExplorer");
            const folder_edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try std.testing.expectEqualStrings("", folder_edit.getValue());
            try folder_edit.setValue("sub/");
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            var sub_dir = try tmp.dir.openDir(io, "sub", .{});
            defer sub_dir.close(io);
            try std.testing.expectEqualStrings("sub", sidebar.selectedNode().?.name);

            wb.focusSidebar();
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            try std.testing.expectEqualStrings("existing.txt", sidebar.selectedNode().?.name);
            try wb.commands.execute("renameFile");
            const rename_edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try rename_edit.setValue("sub/moved.txt");
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "existing.txt", .{}));
            _ = try sub_dir.statFile(io, "moved.txt", .{});
            try std.testing.expectEqualStrings("moved.txt", sidebar.selectedNode().?.name);

            const moved_path = try std.fmt.allocPrint(allocator, "{s}/sub/moved.txt", .{root});
            defer allocator.free(moved_path);
            wb.focusSidebar();
            try sidebar.revealPath(moved_path);
            pumpSidebarForTests(wb);
            const sub_path = try std.fmt.allocPrint(allocator, "{s}/sub", .{root});
            defer allocator.free(sub_path);
            try wb.files_configuration.updateReadonly(.{ .scheme = "file", .path = .{ .raw = sub_path } }, true);
            try std.testing.expectError(error.ParentFolderIsReadonly, wb.commands.execute("explorer.newFile"));
            try std.testing.expect(!wb.quick_access.isOpen());
            try std.testing.expect(sidebar.activeInlineEdit() == null);
            try wb.files_configuration.updateReadonly(.{ .scheme = "file", .path = .{ .raw = sub_path } }, null);

            wb.focusSidebar();
            try sidebar.revealPath(sub_path);
            pumpSidebarForTests(wb);
            try std.testing.expectEqualStrings("sub", sidebar.selectedNode().?.name);
            try wb.commands.execute("deleteFile");
            try std.testing.expect(wb.isDialogOpen());
            try std.testing.expect(std.mem.indexOf(u8, wb.dialog_service.model.first().?.args.message, "permanently delete 'sub' and its contents") != null);
            wb.dialog_service.model.close(0);
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, "sub", .{}));
            try std.testing.expect(sidebar.selectedNode() != null);
        }

        test "Workbench: Explorer delete confirms dirty and read-only files" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try window_fixture.seedBinary(allocator, io, &tmp, "dirty.txt", "alpha");
            defer allocator.free(path);
            const root = std.fs.path.dirname(path).?;
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
            defer allocator.free(settings_path);

            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings_path});
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            try wb.explorer.view.?.revealPath(path);
            pumpSidebarForTests(wb);
            try std.testing.expectEqualStrings("dirty.txt", wb.explorer.view.?.selectedNode().?.name);

            try wb.activeTab().?.editor.insertText("edited");
            try std.testing.expect(wb.activeTab().?.input.isDirty());
            try wb.commands.execute("deleteFile");
            try std.testing.expect(wb.isDialogOpen());
            const dirty_dialog = wb.dialog_service.model.first().?;
            try std.testing.expectEqualStrings("You are deleting dirty.txt with unsaved changes. Do you want to continue?", dirty_dialog.args.message);
            try std.testing.expectEqualStrings("Your changes will be lost if you don't save them.", dirty_dialog.args.detail);
            wb.dialog_service.model.close(1);
            try std.testing.expect(!wb.isDialogOpen());
            _ = try tmp.dir.statFile(io, "dirty.txt", .{});

            try wb.commands.execute("workbench.action.files.revert");
            try std.testing.expect(!wb.activeTab().?.input.isDirty());
            try wb.files_configuration.updateReadonly(.{ .scheme = "file", .path = .{ .raw = path } }, true);
            wb.focusSidebar();
            try wb.explorer.view.?.revealPath(path);
            pumpSidebarForTests(wb);
            try wb.commands.execute("deleteFile");
            try std.testing.expect(wb.isDialogOpen());
            const readonly_dialog = wb.dialog_service.model.first().?;
            try std.testing.expectEqualStrings("You are deleting a file dirty.txt that is configured to be read-only. Do you want to continue?", readonly_dialog.args.message);
            try std.testing.expectEqualStrings("The read-only protection will be overridden if you continue.", readonly_dialog.args.detail);
            wb.dialog_service.model.close(1);
            try wb.files_configuration.updateReadonly(.{ .scheme = "file", .path = .{ .raw = path } }, null);

            try wb.configuration_api.updateValue("explorer.confirmDelete", .{ .bool = false }, .USER);
            wb.focusSidebar();
            try wb.explorer.view.?.revealPath(path);
            pumpSidebarForTests(wb);
            try wb.commands.execute("deleteFile");
            try std.testing.expect(!wb.isDialogOpen());
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "dirty.txt", .{}));
            try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
            try wb.configuration_api.updateValue("explorer.confirmDelete", .{ .bool = true }, .USER);
        }

        test "Workbench: Explorer F2 and Delete keybindings route to file actions" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try window_fixture.seedBinary(allocator, io, &tmp, "keys.txt", "alpha");
            defer allocator.free(path);
            const root = std.fs.path.dirname(path).?;

            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            try wb.explorer.view.?.revealPath(path);
            pumpSidebarForTests(wb);

            var frame_out: std.Io.Writer.Allocating = .init(allocator);
            defer frame_out.deinit();
            try renderFrame(wb, &frame_out.writer);
            var f2 = ui.KeyEvent{ .key = .f2 };
            try std.testing.expect(dispatchWindowKey(wb, &f2));
            try std.testing.expect(!wb.quick_access.isOpen());
            const edit = wb.explorer.view.?.activeInlineEdit() orelse return error.MissingInlineEdit;
            try std.testing.expectEqualStrings("keys.txt", edit.getValue());
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expect(!wb.quick_access.isOpen());
            try std.testing.expect(wb.explorer.view.?.activeInlineEdit() == null);

            var delete = ui.KeyEvent{ .key = .delete };
            try std.testing.expect(dispatchWindowKey(wb, &delete));
            try std.testing.expect(wb.isDialogOpen());
            wb.dialog_service.model.close(1);
            try std.testing.expect(!wb.isDialogOpen());

            var shift_delete = ui.KeyEvent{ .key = .delete, .mods = .{ .shift = true } };
            try std.testing.expect(dispatchWindowKey(wb, &shift_delete));
            try std.testing.expect(wb.isDialogOpen());
            wb.dialog_service.model.close(1);
            try std.testing.expect(!wb.isDialogOpen());
            _ = try tmp.dir.statFile(io, "keys.txt", .{});
        }

        test "Workbench: Explorer inline rename renders input, cycles F2 selection and cancels" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try window_fixture.seedBinary(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(path_b);
            const root = std.fs.path.dirname(path_a).?;

            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            var frame_out: std.Io.Writer.Allocating = .init(allocator);
            defer frame_out.deinit();
            try renderFrame(wb, &frame_out.writer);

            try wb.commands.execute("renameFile");
            const edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try std.testing.expectEqualStrings("a.txt", edit.getValue());

            // Initial selection is the prefix before the last dot.
            var selection = edit.input_box.getSelection().?;
            try std.testing.expectEqual(@as(usize, 0), selection.start);
            try std.testing.expectEqual(@as(usize, 1), selection.end);
            var f2 = ui.KeyEvent{ .key = .f2 };
            try std.testing.expect(dispatchWindowKey(wb, &f2));
            selection = edit.input_box.getSelection().?;
            try std.testing.expectEqual(@as(usize, 0), selection.start);
            try std.testing.expectEqual(@as(usize, 5), selection.end);
            try std.testing.expect(dispatchWindowKey(wb, &f2));
            selection = edit.input_box.getSelection().?;
            try std.testing.expectEqual(@as(usize, 2), selection.start);
            try std.testing.expectEqual(@as(usize, 5), selection.end);
            try std.testing.expect(dispatchWindowKey(wb, &f2));
            selection = edit.input_box.getSelection().?;
            try std.testing.expectEqual(@as(usize, 0), selection.start);
            try std.testing.expectEqual(@as(usize, 1), selection.end);

            try edit.setValue("renamed.txt");
            var renamed_out: std.Io.Writer.Allocating = .init(allocator);
            defer renamed_out.deinit();
            try renderFrame(wb, &renamed_out.writer);
            try std.testing.expect(std.mem.indexOf(u8, renamed_out.written(), "renamed.txt") != null);

            try edit.setValue("b.txt");
            var invalid_out: std.Io.Writer.Allocating = .init(allocator);
            defer invalid_out.deinit();
            try renderFrame(wb, &invalid_out.writer);
            try std.testing.expect(std.mem.indexOf(u8, invalid_out.written(), "already exists") != null);
            try std.testing.expect(std.mem.indexOf(u8, invalid_out.written(), "**") == null);

            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expect(sidebar.activeInlineEdit() == null);
            try std.testing.expect(!wb.ui_window.document().focusedElement().?.isTag(.input));
            _ = try tmp.dir.statFile(io, "a.txt", .{});
            _ = try tmp.dir.statFile(io, "b.txt", .{});
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "renamed.txt", .{}));
        }

        test "Workbench: Explorer inline new file cancel removes placeholder and blur commits" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try window_fixture.seedBinary(allocator, io, &tmp, "existing.txt", "alpha");
            defer allocator.free(path);
            const root = std.fs.path.dirname(path).?;

            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path);
            pumpSidebarForTests(wb);
            var frame_out: std.Io.Writer.Allocating = .init(allocator);
            defer frame_out.deinit();
            try renderFrame(wb, &frame_out.writer);
            const root_item = sidebar.model.roots.items[0];
            try std.testing.expectEqual(@as(usize, 1), root_item.children.items.len);

            try wb.commands.execute("explorer.newFile");
            const first_edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try std.testing.expectEqualStrings("", first_edit.getValue());
            try std.testing.expectEqual(@as(usize, 2), root_item.children.items.len);
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expect(sidebar.activeInlineEdit() == null);
            try std.testing.expectEqual(@as(usize, 1), root_item.children.items.len);

            try wb.commands.execute("explorer.newFile");
            const second_edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            try second_edit.setValue("blurred.txt");
            wb.ui_window.document().blur();
            try std.testing.expect(sidebar.activeInlineEdit() == null);
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            _ = try tmp.dir.statFile(io, "blurred.txt", .{});
            try std.testing.expectEqualStrings("blurred.txt", wb.activeTab().?.input.getName());
        }

        test "Workbench: Explorer right-click context menu filters items and copies path" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "alpha.txt", "alpha");
            defer allocator.free(path_a);
            try tmp.dir.createDirPath(io, "folder");
            var nested = try tmp.dir.createFile(io, "folder/beta.txt", .{});
            try nested.writeStreamingAll(io, "beta");
            nested.close(io);
            const root = std.fs.path.dirname(path_a).?;

            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const body = wb.explorer.container.?.bodyRect("explorer").?;
            const RowIndex = struct {
                fn find(view: *Sidebar, name: []const u8) ?usize {
                    for (0..view.count()) |index| {
                        const item = view.renderedItem(index) orelse continue;
                        if (std.mem.eql(u8, item.name, name)) return index;
                    }
                    return null;
                }
            };
            const alpha_index = RowIndex.find(sidebar, "alpha.txt") orelse return error.MissingAlphaRow;
            const right_click = ui.MouseEvent{
                .kind = .down,
                .button = .right,
                .x = body.x.snap() + 4,
                .y = body.y.snap() + alpha_index,
            };
            try dispatchWindowPointer(wb, right_click);
            const menu = wb.context_menu_service.current orelse return error.MissingContextMenu;
            const menu_items = menu.items.items;
            const Expect = struct {
                fn has(items: []const ui.ContextMenuItem, label: []const u8) bool {
                    for (items) |item| if (std.mem.eql(u8, item.label, label)) return true;
                    return false;
                }
            };
            try std.testing.expect(Expect.has(menu_items, "Open to the Side"));
            try std.testing.expect(Expect.has(menu_items, "Open With..."));
            try std.testing.expect(Expect.has(menu_items, "Select for Compare"));
            try std.testing.expect(Expect.has(menu_items, "Copy"));
            try std.testing.expect(Expect.has(menu_items, "Cut"));
            try std.testing.expect(Expect.has(menu_items, "Copy Path"));
            try std.testing.expect(Expect.has(menu_items, "Copy Relative Path"));
            try std.testing.expect(Expect.has(menu_items, "Rename..."));
            try std.testing.expect(Expect.has(menu_items, "Delete") or Expect.has(menu_items, "Delete Permanently"));
            try std.testing.expect(!Expect.has(menu_items, "New File..."));
            try std.testing.expect(!Expect.has(menu_items, "Paste"));
            try std.testing.expect(!Expect.has(menu_items, "Compare Selected"));
            try std.testing.expect(!Expect.has(menu_items, "Compare with Selected"));
            try std.testing.expectEqualStrings("alpha.txt", sidebar.selectedNode().?.name);

            // Execute Copy Path through the menu.
            var copy_path_index: ?usize = null;
            for (menu_items, 0..) |item, index| {
                if (std.mem.eql(u8, item.label, "Copy Path")) copy_path_index = index;
            }
            const target_index = copy_path_index orelse return error.MissingCopyPath;
            // Model items are not focusable rows; walk the keyboard focus to the item.
            _ = wb.context_menu_service.handleKey(&.{ .key = .home });
            var moves: usize = 0;
            while (menu.popup.?.focusedItem()) |focused| {
                if (std.mem.eql(u8, focused.label, "Copy Path")) break;
                _ = wb.context_menu_service.handleKey(&.{ .key = .down });
                moves += 1;
                if (moves > target_index + 10) return error.CannotFocusCopyPath;
            }
            _ = wb.context_menu_service.handleKey(&.{ .key = .enter });
            try std.testing.expect(wb.context_menu_service.current == null);
            try std.testing.expectEqualStrings(path_a, wb.clipboard_service.text orelse return error.MissingClipboardText);

            // Folder context menu shows creation/paste entries and omits file-only entries.
            const folder_index = RowIndex.find(sidebar, "folder") orelse return error.MissingFolderRow;
            const folder_click = ui.MouseEvent{
                .kind = .down,
                .button = .right,
                .x = body.x.snap() + 4,
                .y = body.y.snap() + folder_index,
            };
            try dispatchWindowPointer(wb, folder_click);
            const folder_menu = wb.context_menu_service.current orelse return error.MissingFolderMenu;
            const folder_items = folder_menu.items.items;
            try std.testing.expect(Expect.has(folder_items, "New File..."));
            try std.testing.expect(Expect.has(folder_items, "New Folder..."));
            try std.testing.expect(Expect.has(folder_items, "Paste"));
            try std.testing.expect(Expect.has(folder_items, "Cut"));
            try std.testing.expect(Expect.has(folder_items, "Copy"));
            try std.testing.expect(!Expect.has(folder_items, "Open to the Side"));
            wb.context_menu_service.hideContextMenu();
            try std.testing.expect(wb.context_menu_service.current == null);

            // Background context menu passes the single root folder argument
            // and preserves the previous selection.
            const blank_y = body.y.snap() + body.h.snap() - 2;
            const blank_click = ui.MouseEvent{
                .kind = .down,
                .button = .right,
                .x = body.x.snap() + 4,
                .y = blank_y,
            };
            try dispatchWindowPointer(wb, blank_click);
            const background_menu = wb.context_menu_service.current orelse return error.MissingBackgroundMenu;
            const background_items = background_menu.items.items;
            try std.testing.expect(Expect.has(background_items, "New File..."));
            try std.testing.expect(Expect.has(background_items, "New Folder..."));
            try std.testing.expect(Expect.has(background_items, "Paste"));
            try std.testing.expect(Expect.has(background_items, "Add Folder to Workspace..."));
            try std.testing.expect(!Expect.has(background_items, "Open to the Side"));
            try std.testing.expect(!Expect.has(background_items, "Rename..."));
            try std.testing.expect(!Expect.has(background_items, "Copy"));
            try std.testing.expectEqualStrings("folder", sidebar.selectedNode().?.name);
            wb.context_menu_service.hideContextMenu();
        }

        test "Workbench: Explorer keyboard context menu preserves multi-selection" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "first.txt", "one");
            defer allocator.free(path_a);
            const path_b = try window_fixture.seedBinary(allocator, io, &tmp, "second.txt", "two");
            defer allocator.free(path_b);
            const root = std.fs.path.dirname(path_a).?;

            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            const first = sidebar.model.findClosest(path_a).?;
            const second = sidebar.model.findClosest(path_b).?;
            sidebar.tree.setSelection(&.{ first, second });
            sidebar.tree.setFocusElement(first);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const shift_f10 = ui.KeyEvent{ .key = .f10, .mods = .{ .shift = true } };
            try std.testing.expect(dispatchWindowKey(wb, &shift_f10));
            try std.testing.expect(wb.context_menu_service.current != null);
            const context = try sidebar.getContext(allocator, true);
            defer allocator.free(context);
            try std.testing.expectEqual(@as(usize, 2), context.len);
            try std.testing.expectEqual(first, context[0]);
            try std.testing.expectEqual(second, context[1]);
            const items = wb.context_menu_service.current.?.items.items;
            var has_compare_selected = false;
            var has_select_for_compare = false;
            for (items) |item| {
                if (std.mem.eql(u8, item.label, "Compare Selected")) has_compare_selected = true;
                if (std.mem.eql(u8, item.label, "Select for Compare")) has_select_for_compare = true;
            }
            try std.testing.expect(has_compare_selected);
            try std.testing.expect(!has_select_for_compare);
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try std.testing.expect(wb.context_menu_service.current == null);
            try std.testing.expectEqual(@as(usize, 2), sidebar.tree.getSelection().len);
        }

        test "Workbench: Explorer context menu is suppressed on inline edit input" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "editable.txt", "alpha");
            defer allocator.free(path_a);
            const root = std.fs.path.dirname(path_a).?;
            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            try wb.commands.execute("renameFile");
            const edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
            const input = edit.inputElement() orelse return error.MissingInlineInput;
            const selection_before = try allocator.dupe(*ExplorerItemType, sidebar.tree.getSelection());
            defer allocator.free(selection_before);
            var right_click = ui.MouseEvent{ .kind = .down, .button = .right, .x = 0, .y = 0, .target = input };
            try std.testing.expect(try sidebar.handleBodyMouse(&right_click));
            try std.testing.expect(wb.context_menu_service.current == null);
            try std.testing.expectEqualSlices(*ExplorerItemType, selection_before, sidebar.tree.getSelection());
            try std.testing.expect(sidebar.activeInlineEdit() != null);
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
        }

        test "Workbench: Explorer copy and paste commands create incrementally named files" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try window_fixture.seedBinary(allocator, io, &tmp, "paste-source.txt", "payload");
            defer allocator.free(path);
            const cut_source = try window_fixture.seedBinary(allocator, io, &tmp, "cut-source.txt", "moved");
            defer allocator.free(cut_source);
            try tmp.dir.createDirPath(io, "target");
            try tmp.dir.createDirPath(io, "other");
            const root = std.fs.path.dirname(path).?;

            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path);
            pumpSidebarForTests(wb);
            try wb.commands.execute("filesExplorer.copy");
            try std.testing.expect(wb.context_keys.getValue("fileCopied").boolean);
            try std.testing.expect(!wb.context_keys.getValue("explorerResourceCut").boolean);

            const target_path = try std.fs.path.join(allocator, &.{ root, "target" });
            defer allocator.free(target_path);
            try sidebar.revealPath(target_path);
            pumpSidebarForTests(wb);
            try wb.commands.execute("filesExplorer.paste");
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            pumpOpenForTests(wb);
            const expected = try std.fs.path.join(allocator, &.{ target_path, "paste-source.txt" });
            defer allocator.free(expected);
            _ = try std.Io.Dir.cwd().statFile(io, expected, .{});
            const copied = try std.Io.Dir.cwd().readFileAlloc(io, expected, allocator, .limited(1024));
            defer allocator.free(copied);
            try std.testing.expectEqualStrings("payload", copied);

            // Pasting again increments the copy name.
            try sidebar.revealPath(target_path);
            pumpSidebarForTests(wb);
            try wb.commands.execute("filesExplorer.paste");
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            const copy_name = try std.fs.path.join(allocator, &.{ target_path, "paste-source copy.txt" });
            defer allocator.free(copy_name);
            _ = try std.Io.Dir.cwd().statFile(io, copy_name, .{});

            // Cut another file and paste it into an empty folder.
            const other_path = try std.fs.path.join(allocator, &.{ root, "other" });
            defer allocator.free(other_path);
            try sidebar.revealPath(cut_source);
            pumpSidebarForTests(wb);
            try wb.commands.execute("filesExplorer.cut");
            try std.testing.expect(wb.context_keys.getValue("explorerResourceCut").boolean);
            try sidebar.revealPath(other_path);
            pumpSidebarForTests(wb);
            try wb.commands.execute("filesExplorer.paste");
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            for (0..20) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            pumpSidebarForTests(wb);
            const moved_target = try std.fs.path.join(allocator, &.{ other_path, "cut-source.txt" });
            defer allocator.free(moved_target);
            _ = try std.Io.Dir.cwd().statFile(io, moved_target, .{});
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, cut_source, .{}));
            try std.testing.expect(!wb.context_keys.getValue("explorerResourceCut").boolean);
        }

        test "Workbench: Explorer select for compare, compare files and open to the side" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try window_fixture.seedBinary(allocator, io, &tmp, "left.txt", "left");
            defer allocator.free(path_a);
            const path_b = try window_fixture.seedBinary(allocator, io, &tmp, "right.txt", "right");
            defer allocator.free(path_b);
            const root = std.fs.path.dirname(path_a).?;

            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            wb.focusSidebar();
            const sidebar = wb.explorer.view.?;
            try sidebar.revealPath(path_a);
            pumpSidebarForTests(wb);
            try wb.commands.execute("selectForCompare");
            try std.testing.expect(wb.context_keys.getValue("resourceSelectedForCompare").boolean);
            try std.testing.expectEqualStrings(path_a, sidebar.compare_resource.?);

            try sidebar.revealPath(path_b);
            pumpSidebarForTests(wb);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const body = wb.explorer.container.?.bodyRect("explorer").?;
            const right_click = ui.MouseEvent{ .kind = .down, .button = .right, .x = body.x.snap() + 4, .y = body.y.snap() + 1 };
            try dispatchWindowPointer(wb, right_click);
            const menu = wb.context_menu_service.current orelse return error.MissingCompareMenu;
            var has_compare = false;
            for (menu.items.items) |item| if (std.mem.eql(u8, item.label, "Compare with Selected")) {
                has_compare = true;
            };
            try std.testing.expect(has_compare);
            wb.context_menu_service.hideContextMenu();
            try wb.commands.execute("compareFiles");
            var guard: usize = 0;
            while (wb.editor_opening.isResolvingDiff() and guard < 5000) : (guard += 1) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.editor_opening.isResolvingDiff()) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(wb.activeTab().?.diff != null);

            wb.focusSidebar();
            try sidebar.revealPath(path_b);
            pumpSidebarForTests(wb);
            try wb.commands.execute("explorer.openToSide");
            try std.testing.expect(wb.groupCount() >= 2);
            try std.testing.expectEqualStrings("right.txt", wb.activeTab().?.input.getName());
        }
    };
}
