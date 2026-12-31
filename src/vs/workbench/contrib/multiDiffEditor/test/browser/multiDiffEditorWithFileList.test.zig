// Port of `src/vs/workbench/contrib/multiDiffEditor/test/browser/multiDiffEditorWithFileList.test.ts`.
// Browser row queries are expressed through the same compressed tree model
// and actual terminal cell render; native mouse down pairs replace dblclick.
const editor_all = @import("../../../../../editor/editor.all.zig");
const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const common = @import("../../common/multiDiffEditor.zig");
const composite_mod = @import("../../browser/multiDiffEditorWithFileListWidget.zig");
const pane_mod = @import("../../browser/multiDiffEditor.zig");
const input_mod = @import("../../browser/multiDiffEditorInput.zig");
const model = @import("../../../../../editor/browser/widget/multiDiffEditor/model.zig");
const vm_mod = @import("../../../../../editor/browser/widget/multiDiffEditor/multiDiffEditorViewModel.zig");
const dispatch = @import("../../../../../base/common/windowDispatch.zig");
const storage = @import("../../../../../platform/storage/common/storage.zig");
const config = @import("../../../../../platform/configuration/common/configuration.zig");
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const Workspace = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;

fn file(path: []const u8) std.Uri {
    return .{ .scheme = "file", .path = .{ .raw = path } };
}
fn binaryItem(original: ?std.Uri, modified: ?std.Uri) !*model.IDocumentDiffItem {
    return model.IDocumentDiffItem.create(testing.allocator, if (original) |uri| .{ .uri = uri } else null, if (modified) |uri| .{ .uri = uri } else null, .{});
}
const MockConfig = struct {
    enabled: std.json.Value,
    changed: Emitter(config.Change),
    fn get(context: *anyopaque, key: []const u8) ?*const std.json.Value {
        const self: *MockConfig = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, key, common.multiDiffEditorExperimentalFileListSetting)) return &self.enabled;
        return null;
    }
    fn interface(self: *MockConfig) config.IConfigurationService {
        return .{ .context = self, .get_value = get, .on_did_change_configuration = &self.changed };
    }
};

pub fn Tests(comptime View: type) type {
    return struct {
        const Composite = composite_mod.MultiDiffEditorWithFileListWidget;
        const Grid = @TypeOf(@as(*ui.Window, undefined).grid());
        const Pane = pane_mod.MultiDiffEditor;
        const FileList = Composite.FileList;
        const Fixture = struct {
            window: ui.Window = undefined,
            documents: model.MultiDiffEditorModel = undefined,
            store: *storage.StorageService = undefined,
            queue: dispatch.Queue = .{ .io = testing.io },
            composite: *Composite = undefined,
            vm: *vm_mod.MultiDiffEditorViewModel = undefined,
            workspace: ?*Workspace = null,
            fn init(self: *@This(), items: []const *model.IDocumentDiffItem, enabled: bool, mode: common.MultiDiffEditorFileListViewMode, width: usize, height: usize, root: ?[]const u8, stored_width: ?usize) !void {
                self.window = try ui.Window.init(testing.allocator, .{ .cols = width, .rows = height });
                errdefer self.window.deinit();
                const parent = try self.window.document().createElement(.div);
                self.window.document().setRoot(parent);
                self.documents = .init(testing.allocator);
                errdefer self.documents.deinit();
                self.store = try storage.StorageService.init(testing.allocator);
                errdefer self.store.deinit();
                if (stored_width) |value| try self.store.store(common.FILE_LIST_WIDTH_STORAGE_KEY, .{ .number = @floatFromInt(value) }, .profile, .user);
                if (root) |path| self.workspace = try Workspace.initWithFolders(testing.allocator, "workspace", &.{path});
                errdefer if (self.workspace) |workspace| workspace.deinit();
                try self.documents.setDocuments(.{ .items = items });
                self.composite = try Composite.create(testing.allocator, testing.io, &self.queue, .{ .context = self, .install_contributions = editor_all.installContributions, .parent = parent, .view_factory = View.createHandle }, .noCardsNonCompact, self.store.interface(), self.workspace, null, &.{}, enabled, mode, .right);
                errdefer self.composite.destroy();
                self.vm = try self.composite.widget.createViewModel(self.documents.interface(), null);
                errdefer self.vm.destroy();
                errdefer self.composite.setViewModel(null, true) catch {};
                try self.composite.layoutWidget(width, height);
                try self.composite.setViewModel(self.vm, true);
            }
            fn deinit(self: *@This()) void {
                defer self.window.deinit();
                self.composite.destroy();
                self.vm.destroy();
                self.documents.deinit();
                if (self.workspace) |workspace| workspace.deinit();
                self.store.deinit();
            }
            fn list(self: *@This()) *FileList {
                return self.composite.file_list.?;
            }
            fn draw(self: *@This()) !Grid {
                try self.composite.paint(0, 0, self.composite.width, self.composite.height);
                try self.window.paintFrame();
                return self.window.grid();
            }
            fn click(self: *@This(), row: usize) !void {
                var mouse: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = self.composite.listX() + 4, .y = row };
                try testing.expect(try self.composite.dispatchMouse(&mouse));
            }
        };
        fn fileNames(list: *FileList, expected: []const []const u8) !void {
            try testing.expectEqual(expected.len, list.files.len);
            for (list.files, expected) |row, name| try testing.expectEqualStrings(name, row.name);
        }
        fn diffNames(vm: *vm_mod.MultiDiffEditorViewModel, expected: []const []const u8) !void {
            try testing.expectEqual(expected.len, vm.items().len);
            for (vm.items(), expected) |item, name| {
                const uri = @import("../../browser/multiDiffEditorFileList.zig").getItemUri(item);
                try testing.expectEqualStrings(name, std.fs.path.basename(uri.path.raw));
            }
        }
        fn rowName(list: *FileList, index: usize, expected: []const u8) !void {
            const node = list.tree.renderedNode(index) orelse return error.MissingTreeRow;
            const elements = node.element.?.elements;
            var result: std.ArrayList(u8) = .empty;
            defer result.deinit(testing.allocator);
            for (elements, 0..) |element, i| {
                if (i != 0) try result.append(testing.allocator, '/');
                try result.appendSlice(testing.allocator, switch (element.*) {
                    .file => |value| value.name,
                    .folder => |value| value.name,
                });
            }
            try testing.expectEqualStrings(expected, result.items);
        }
        const RowIdentity = struct { node: *ui.Node, template: *anyopaque };
        fn rowIdentity(host: *ui.RowHost, index: usize) ?RowIdentity {
            for (host.rows.items) |row| {
                if (row.index == index) return .{ .node = row.node, .template = row.template };
            }
            return null;
        }
        fn testExperimental(enabled: bool) !void {
            var window = try ui.Window.init(testing.allocator, .{ .cols = 80, .rows = 15 });
            defer window.deinit();
            const parent = try window.document().createElement(.div);
            window.document().setRoot(parent);
            var store = try storage.StorageService.init(testing.allocator);
            defer store.deinit();
            var cfg: MockConfig = .{ .enabled = .{ .bool = enabled }, .changed = .init(testing.allocator) };
            defer cfg.changed.deinit();
            var queue: dispatch.Queue = .{ .io = testing.io };
            const input = try input_mod.MultiDiffEditorInput.create(testing.allocator, "multi-diff-editor:test", null, false);
            defer input.destroy();
            try input.setResolvedItems(&.{});
            const pane = try Pane.create(testing.allocator, testing.io, input, &queue, .{ .context = &queue, .install_contributions = editor_all.installContributions, .parent = parent, .view_factory = View.createHandle }, null, 80, 15, true, .{ .configuration_service = cfg.interface(), .storage_service = store.interface() });
            defer pane.destroy();
            try testing.expectEqual(enabled, pane.composite != null);
            try testing.expectEqual(enabled, pane.fileListAvailable());
            try testing.expectEqual(enabled, pane.fileListVisible());
        }
        test "View: MultiDiffEditorWithFileList uses original widget when experimental setting is false" {
            try testExperimental(false);
        }
        test "View: MultiDiffEditorWithFileList uses composite widget when experimental setting is true" {
            try testExperimental(true);
        }

        test "View: MultiDiffEditorWithFileList focus action shows a hidden list before focusing" {
            var window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
            defer window.deinit();
            const parent = try window.document().createElement(.div);
            window.document().setRoot(parent);
            var store = try storage.StorageService.init(testing.allocator);
            defer store.deinit();
            var cfg: MockConfig = .{ .enabled = .{ .bool = true }, .changed = .init(testing.allocator) };
            defer cfg.changed.deinit();
            var queue: dispatch.Queue = .{ .io = testing.io };
            const input = try input_mod.MultiDiffEditorInput.create(testing.allocator, "multi-diff-editor:test", null, false);
            defer input.destroy();
            try input.setResolvedItems(&.{.{ .modified = .{ .uri = file("/repo/a.png") } }});
            const pane = try Pane.create(testing.allocator, testing.io, input, &queue, .{ .context = &queue, .install_contributions = editor_all.installContributions, .parent = parent, .view_factory = View.createHandle }, null, 80, 15, true, .{ .configuration_service = cfg.interface(), .storage_service = store.interface() });
            defer pane.destroy();
            try common.toggleMultiDiffEditorFileList(store.interface());
            try testing.expect(!pane.fileListVisible() and pane.fileListAvailable() and !pane.fileListFocused());
            try pane.focusFileList();
            try testing.expect(pane.fileListVisible() and pane.fileListAvailable() and pane.fileListFocused());
        }

        test "View: MultiDiffEditorWithFileList orders the input diffs like the changed files list" {
            var window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
            defer window.deinit();
            const parent = try window.document().createElement(.div);
            window.document().setRoot(parent);
            var store = try storage.StorageService.init(testing.allocator);
            defer store.deinit();
            var config_on: MockConfig = .{ .enabled = .{ .bool = true }, .changed = .init(testing.allocator) };
            defer config_on.changed.deinit();
            var config_off: MockConfig = .{ .enabled = .{ .bool = false }, .changed = .init(testing.allocator) };
            defer config_off.changed.deinit();
            var queue: dispatch.Queue = .{ .io = testing.io };
            const values = [_]input_mod.ResolvedItem{
                .{ .modified = .{ .uri = file("/repo/src/c.png") } },
                .{ .modified = .{ .uri = file("/repo/d.png") } },
                .{ .modified = .{ .uri = file("/repo/docs/b.png") } },
                .{ .modified = .{ .uri = file("/repo/src/a.png") } },
            };
            const input_on = try input_mod.MultiDiffEditorInput.create(testing.allocator, "multi-diff-editor:on", null, false);
            defer input_on.destroy();
            const input_off = try input_mod.MultiDiffEditorInput.create(testing.allocator, "multi-diff-editor:off", null, false);
            defer input_off.destroy();
            try input_on.setResolvedItems(&values);
            try input_off.setResolvedItems(&values);
            const pane = try Pane.create(testing.allocator, testing.io, input_on, &queue, .{ .context = &queue, .install_contributions = editor_all.installContributions, .parent = parent, .view_factory = View.createHandle }, null, 80, 30, true, .{ .configuration_service = config_on.interface(), .storage_service = store.interface() });
            defer pane.destroy();
            const plain = try Pane.create(testing.allocator, testing.io, input_off, &queue, .{ .context = &queue, .install_contributions = editor_all.installContributions, .parent = parent, .view_factory = View.createHandle }, null, 80, 30, true, .{ .configuration_service = config_off.interface(), .storage_service = store.interface() });
            defer plain.destroy();
            try fileNames(pane.composite.?.file_list.?, &.{ "d.png", "b.png", "a.png", "c.png" });
            try diffNames(pane.widget.getViewModel().?, &.{ "d.png", "b.png", "a.png", "c.png" });
            try common.setMultiDiffEditorFileListViewMode(store.interface(), .tree);
            try fileNames(pane.composite.?.file_list.?, &.{ "b.png", "a.png", "c.png", "d.png" });
            try diffNames(pane.widget.getViewModel().?, &.{ "b.png", "a.png", "c.png", "d.png" });
            try common.setMultiDiffEditorFileListViewMode(store.interface(), .list);
            try fileNames(pane.composite.?.file_list.?, &.{ "d.png", "b.png", "a.png", "c.png" });
            try diffNames(plain.widget.getViewModel().?, &.{ "c.png", "d.png", "b.png", "a.png" });
            try input_on.setResourceOrder(null);
            try diffNames(pane.widget.getViewModel().?, &.{ "c.png", "d.png", "b.png", "a.png" });
        }

        test "View: MultiDiffEditorWithFileList keeps a text preamble above sorted files and folders" {
            const a = testing.allocator;
            const TextResource = @import("../../../../common/editor/textResourceEditorInput.zig").TextResourceEditorInput;
            const body = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n";
            const text = "subject\n\n" ++ body ++ body ++ body ++ body ++ "trailer";
            const left = try TextResource.init(a, testing.io, "Message", "Original", text, file("/Message"));
            defer left.destroy();
            const right = try TextResource.init(a, testing.io, "Message", "Modified", text, .{ .scheme = "git", .path = .{ .raw = "/Message" } });
            defer right.destroy();
            const input = try input_mod.MultiDiffEditorInput.create(a, "multi-diff-editor:preamble", "Commit", true);
            defer input.destroy();
            try input.setResolvedItems(&.{
                .{
                    .is_preamble = true,
                    .original = .{ .uri = left.document.model.uri(), .input = .{ .resource = left } },
                    .modified = .{ .uri = right.document.model.uri(), .input = .{ .resource = right } },
                },
                .{ .modified = .{ .uri = file("/src/a.png") } },
                .{ .modified = .{ .uri = file("/b.png") } },
            });
            try input.setResourceOrder(.list);
            var f: Fixture = .{};
            try f.init(&.{ input.entries[0].item, input.entries[1].item, input.entries[2].item }, true, .list, 120, 50, null, null);
            defer f.deinit();
            try fileNames(f.list(), &.{ "Message", "b.png", "a.png" });
            const message = f.vm.items()[0];
            try testing.expect(!message.collapsed());
            try testing.expect(!message.options.hide_unchanged_regions);
            try testing.expect(!message.options.render_side_by_side);
            const grid = try f.draw();
            const trailer = try grid.rowText(a, 35);
            defer a.free(trailer);
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, trailer, "trailer"));
            const status_column = f.composite.listX() + (f.composite.current_list_width -| 2);
            try testing.expect(grid.cluster[grid.index(status_column, 0)] != 'M');
            try input.setResourceOrder(.tree);
            try testing.expectEqualStrings("Commit (2 files)", input.base.getName());
            try testing.expectEqual(message.documentDiffItem, input.entries[0].item);
            try f.composite.setPreferences(true, .tree, .right);
            try fileNames(f.list(), &.{ "Message", "a.png", "b.png" });
            try rowName(f.list(), 0, "Message");
            try rowName(f.list(), 1, "src");
        }

        test "View: MultiDiffEditorWithFileList follows the visible item and opens single/double clicked files" {
            const added = try binaryItem(null, file("/repo/added.png"));
            defer added.release();
            const deleted = try binaryItem(file("/repo/deleted.png"), null);
            defer deleted.release();
            const renamed = try binaryItem(file("/repo/old.png"), file("/repo/renamed.png"));
            defer renamed.release();
            const modified = try binaryItem(.{ .scheme = "original", .path = .{ .raw = "/repo/modified.png" } }, file("/repo/modified.png"));
            defer modified.release();
            const literal = try binaryItem(null, file("/repo/$(zap).png"));
            defer literal.release();
            var f: Fixture = .{};
            try f.init(&.{ added, deleted, renamed, modified, literal }, true, .list, 80, 20, null, null);
            defer f.deinit();
            try fileNames(f.list(), &.{ "$(zap).png", "added.png", "deleted.png", "modified.png", "renamed.png" });
            const statuses = [_]u21{ 'A', 'A', 'D', 'M', 'R' };
            for (statuses, f.list().files) |status, row| try testing.expectEqual(status, row.status.letter());
            try testing.expectEqual(f.vm.items()[0], f.list().currentSelection().?);
            const painted = try f.draw();
            {
                const list_x = f.composite.listX();
                const status_column = list_x + (f.composite.current_list_width -| 2);
                const letters = [_]u32{ 'A', 'A', 'D', 'M', 'R' };
                for (letters, 0..) |letter, row| {
                    try testing.expectEqual(letter, painted.cluster[painted.index(status_column, row)]);
                }
                const first_row = try painted.rowText(testing.allocator, 0);
                defer testing.allocator.free(first_row);
                // The default file-list column is narrow enough that the long
                // names are clipped to their visible prefix.
                try testing.expect(std.mem.indexOf(u8, first_row, "$(zap).") != null);
                // The clipped line ends in the shared text ellipsis.
                try testing.expect(std.mem.indexOf(u8, first_row, "\u{2026}") != null);
                const deleted_row = try painted.rowText(testing.allocator, 2);
                defer testing.allocator.free(deleted_row);
                try testing.expect(std.mem.indexOf(u8, deleted_row, "deleted") != null);
                try testing.expect(std.mem.indexOf(u8, deleted_row, "\u{2026}") != null);
            }
            // Hovering a row repaints its background from the tree's hover
            // state; the pointer itself stays owned by the file list.
            var hover: ui.MouseEvent = .{ .kind = .move, .x = f.composite.listX() + 4, .y = 2 };
            try testing.expect(try f.composite.dispatchMouse(&hover));
            const hovered = try f.draw();
            try testing.expectEqual(ui.cell.packColor(.{ .r = 42, .g = 45, .b = 46 }), hovered.bg[hovered.index(f.composite.listX(), 2)]);
            try f.click(4);
            try testing.expectEqual(f.vm.items()[2], f.vm.activeDiffItem().?);
            try testing.expect(f.composite.isFileListFocused());
            const selected = try f.draw();
            try testing.expectEqual(ui.cell.packColor(.{ .r = 4, .g = 57, .b = 94 }), selected.bg[selected.index(f.composite.listX(), 4)]);
            try f.vm.items()[1].setCollapsed(true);
            _ = try f.draw();
            try f.click(2);
            try f.click(2);
            try testing.expectEqual(f.vm.items()[1], f.list().currentSelection().?);
            try testing.expect(!f.vm.items()[1].collapsed() and !f.composite.isFileListFocused());
        }

        test "View: MultiDiffEditorWithFileList accessibility name includes help shortcut only with verbosity" {
            const a = testing.allocator;
            const with_hint = try FileList.widgetAriaLabel(a, true, true, "Alt+F1");
            defer a.free(with_hint);
            const disabled = try FileList.widgetAriaLabel(a, true, false, "Alt+F1");
            defer a.free(disabled);
            const no_binding = try FileList.widgetAriaLabel(a, true, true, null);
            defer a.free(no_binding);
            try testing.expectEqualStrings("Changed Files, use Alt+F1 for accessibility help", with_hint);
            try testing.expectEqualStrings("Changed Files", disabled);
            try testing.expectEqualStrings("Changed Files, run the Open Accessibility Help command for more information", no_binding);
        }

        test "View: MultiDiffEditorWithFileList builds compressed folders and switches back to a flat tree" {
            const a = try binaryItem(file("/repo/src/app/a.png"), file("/repo/src/app/a.png"));
            defer a.release();
            const b = try binaryItem(file("/repo/src/app/b.png"), file("/repo/src/app/b.png"));
            defer b.release();
            const c = try binaryItem(.{ .scheme = "git", .path = .{ .raw = "/repo/docs/c.png" } }, null);
            defer c.release();
            const d = try binaryItem(null, file("/repo/lib/util/deep/d.png"));
            defer d.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b, c, d }, true, .tree, 80, 30, null, null);
            defer f.deinit();
            const names = [_][]const u8{ "docs", "c.png", "lib/util/deep", "d.png", "src/app", "a.png", "b.png" };
            try testing.expectEqual(names.len, f.list().tree.count());
            for (names, 0..) |name, index| try rowName(f.list(), index, name);
            try f.list().open(f.vm.items()[2], true);
            try testing.expectEqual(f.vm.items()[2], f.list().currentSelection().?);
            try f.composite.setPreferences(true, .list, .right);
            try fileNames(f.list(), &.{ "c.png", "d.png", "a.png", "b.png" });
            try testing.expectEqual(f.vm.items()[2], f.list().currentSelection().?);
        }

        test "View: MultiDiffEditorWithFileList sorts files by path in list and folders before files in tree" {
            const a = try binaryItem(null, file("/repo/src/c.png"));
            defer a.release();
            const b = try binaryItem(null, file("/repo/d.png"));
            defer b.release();
            const c = try binaryItem(null, file("/repo/docs/b.png"));
            defer c.release();
            const d = try binaryItem(null, file("/repo/src/a.png"));
            defer d.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b, c, d }, true, .tree, 80, 30, null, null);
            defer f.deinit();
            try fileNames(f.list(), &.{ "b.png", "a.png", "c.png", "d.png" });
            try f.composite.setPreferences(true, .list, .right);
            try fileNames(f.list(), &.{ "d.png", "b.png", "a.png", "c.png" });
        }

        test "View: MultiDiffEditorWithFileList starts compressed tree at the workspace folder" {
            const a = try binaryItem(.{ .scheme = "git", .path = .{ .raw = "/repo/src/app/a.png" } }, .{ .scheme = "git", .path = .{ .raw = "/repo/src/app/a.png" } });
            defer a.release();
            const b = try binaryItem(.{ .scheme = "git", .path = .{ .raw = "/repo/src/app/b.png" } }, null);
            defer b.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b }, true, .tree, 80, 20, "/repo", null);
            defer f.deinit();
            try testing.expectEqual(@as(usize, 3), f.list().tree.count());
            try rowName(f.list(), 0, "src/app");
            try rowName(f.list(), 1, "a.png");
            try rowName(f.list(), 2, "b.png");
        }

        test "View: MultiDiffEditorWithFileList follows workspace folder replacement" {
            const a = try binaryItem(.{ .scheme = "git", .path = .{ .raw = "/repo/src/app/a.png" } }, .{ .scheme = "git", .path = .{ .raw = "/repo/src/app/a.png" } });
            defer a.release();
            const b = try binaryItem(.{ .scheme = "git", .path = .{ .raw = "/repo/src/app/b.png" } }, null);
            defer b.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b }, true, .tree, 80, 20, "/repo", null);
            defer f.deinit();
            try rowName(f.list(), 0, "src/app");
            try testing.expectEqualStrings("src/app", f.list().files[0].description);

            // Replace the workspace model in place, matching setWorkspaceFolders.
            var replacement = try Workspace.initWithFolders(testing.allocator, "workspace", &.{"/repo/src"});
            defer replacement.deinit();
            f.workspace.?.swapWorkspace(replacement);
            try f.workspace.?.notifyWorkspaceFoldersChanged(replacement.getWorkspace());
            try rowName(f.list(), 0, "app");
            try rowName(f.list(), 1, "a.png");
            try rowName(f.list(), 2, "b.png");
            try testing.expectEqualStrings("app", f.list().files[0].description);

            // Switching to an empty workspace rebuilds without retaining old paths.
            var empty = try Workspace.initEmpty(testing.allocator, "workspace");
            defer empty.deinit();
            f.workspace.?.swapWorkspace(empty);
            try f.workspace.?.notifyWorkspaceFoldersChanged(empty.getWorkspace());
            try testing.expectEqual(@as(usize, 2), f.list().files.len);
        }

        test "View: MultiDiffEditorWithFileList preserves a file and folder sharing the same path" {
            const a = try binaryItem(file("/repo/config"), null);
            defer a.release();
            const b = try binaryItem(null, file("/repo/config/settings.json"));
            defer b.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b }, true, .tree, 80, 20, null, null);
            defer f.deinit();
            try testing.expectEqual(@as(usize, 3), f.list().tree.count());
            try rowName(f.list(), 0, "config");
            try rowName(f.list(), 1, "config");
            try rowName(f.list(), 2, "settings.json");
            try f.list().open(f.vm.items()[0], true);
            try testing.expectEqual(f.vm.items()[0], f.list().currentSelection().?);
            try f.list().open(f.vm.items()[1], true);
            try testing.expectEqual(f.vm.items()[1], f.list().currentSelection().?);
        }

        test "View: MultiDiffEditorWithFileList shows the list only when enabled and wide enough using stored width" {
            var f: Fixture = .{};
            try f.init(&.{}, true, .list, 80, 20, null, 340);
            defer f.deinit();
            try testing.expect(f.composite.isFileListVisible());
            try testing.expectEqual(@as(usize, 20), f.composite.current_list_width);
            try f.composite.layoutWidget(Composite.MIN_DIFF_EDITOR_WIDTH + Composite.MIN_FILE_LIST_WIDTH, 20);
            try testing.expect(!f.composite.isFileListVisible() and f.composite.file_list != null);
            try f.composite.layoutWidget(80, 20);
            try testing.expectEqual(@as(usize, 20), f.composite.current_list_width);
            try f.composite.setPreferences(false, .list, .right);
            try testing.expect(!f.composite.isFileListVisible() and f.composite.file_list == null);
            try f.composite.setPreferences(true, .list, .right);
            try testing.expect(f.composite.isFileListVisible());
            try testing.expectEqual(@as(usize, 20), f.composite.current_list_width);
        }

        test "View: MultiDiffEditorWithFileList fits diffs into groups narrower than minimum while hidden" {
            var f: Fixture = .{};
            try f.init(&.{}, true, .list, 8, 10, null, null);
            defer f.deinit();
            try testing.expectEqual(@as(usize, 8), f.composite.diffWidth());
            try testing.expect(!f.composite.isFileListVisible());
            try f.composite.setPreferences(false, .list, .right);
            try testing.expectEqual(@as(usize, 8), f.composite.diffWidth());
        }

        test "View: MultiDiffEditorWithFileList moves retained list and preserves focus and preferred width" {
            var f: Fixture = .{};
            try f.init(&.{}, true, .list, 80, 20, null, 340);
            defer f.deinit();
            const list = f.list();
            try f.composite.focusFileList();
            try f.composite.setPreferences(true, .list, .left);
            try testing.expectEqual(list, f.list());
            try testing.expectEqual(@as(usize, 0), f.composite.listX());
            try testing.expect(f.composite.isFileListFocused());
            try f.composite.setPreferences(true, .list, .right);
            try testing.expectEqual(list, f.list());
            try testing.expect(f.composite.isFileListFocused());
            try f.composite.layoutWidget(30, 20);
            try testing.expect(!f.composite.isFileListVisible());
            try f.composite.layoutWidget(80, 20);
            try testing.expectEqual(@as(usize, 20), f.composite.current_list_width);
        }

        test "View: MultiDiffEditorWithFileList resizes with the sash and repaints at the new list width" {
            const a = try binaryItem(null, file("/repo/a.png"));
            defer a.release();
            var f: Fixture = .{};
            try f.init(&.{a}, true, .list, 80, 20, null, 340);
            defer f.deinit();
            try testing.expectEqual(@as(usize, 20), f.composite.current_list_width);
            const sash_x = f.composite.diffWidth();
            var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = sash_x, .y = 3 };
            try testing.expect(try f.composite.dispatchMouse(&down));
            try testing.expect(f.composite.drag != null);
            var move: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = sash_x + 5, .y = 3 };
            try testing.expect(try f.composite.dispatchMouse(&move));
            try testing.expectEqual(@as(usize, 15), f.composite.preferred_width);
            try testing.expectEqual(@as(usize, 15), f.composite.current_list_width);
            const resized = try f.draw();
            const status_column = f.composite.listX() + f.composite.current_list_width - 2;
            try testing.expectEqual(@as(u32, 'A'), resized.cluster[resized.index(status_column, 0)]);
            var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = sash_x + 5, .y = 3 };
            try testing.expect(try f.composite.dispatchMouse(&up));
            try testing.expect(f.composite.drag == null);
        }

        test "View: MultiDiffEditorWithFileList retains row nodes and templates across repaint and resize" {
            const a = try binaryItem(null, file("/repo/a.png"));
            defer a.release();
            const b = try binaryItem(null, file("/repo/b.png"));
            defer b.release();
            const c = try binaryItem(null, file("/repo/c.png"));
            defer c.release();
            const d = try binaryItem(null, file("/repo/d.png"));
            defer d.release();
            const e = try binaryItem(null, file("/repo/e.png"));
            defer e.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b, c, d, e }, true, .list, 80, 20, null, 340);
            defer f.deinit();
            _ = try f.draw();
            const host = &f.list().tree.view.widget.view.dom_host.?;
            try testing.expectEqual(@as(usize, 5), host.rows.items.len);
            var nodes: [5]*ui.Node = undefined;
            var templates: [5]*anyopaque = undefined;
            var surfaces: [5]*ui.Node = undefined;
            for (0..5) |index| {
                const identity = rowIdentity(host, index) orelse return error.MissingTreeRow;
                nodes[index] = identity.node;
                templates[index] = identity.template;
                surfaces[index] = identity.node.firstChild() orelse return error.MissingRowSurface;
            }
            const created = f.list().dom_templates_created;
            const disposed = f.list().dom_templates_disposed;
            try testing.expectEqual(@as(usize, 5), created);

            // A same-size repaint keeps every visible row node, template root
            // and template surface.
            _ = try f.draw();
            for (0..5) |index| {
                const identity = rowIdentity(host, index) orelse return error.MissingTreeRow;
                try testing.expectEqual(nodes[index], identity.node);
                try testing.expectEqual(templates[index], identity.template);
                try testing.expectEqual(surfaces[index], identity.node.firstChild().?);
            }
            try testing.expectEqual(created, f.list().dom_templates_created);
            try testing.expectEqual(disposed, f.list().dom_templates_disposed);

            // A sash resize narrows the list while all five rows stay
            // visible; the existing templates are reflowed, not rebuilt.
            const sash_x = f.composite.diffWidth();
            var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = sash_x, .y = 3 };
            try testing.expect(try f.composite.dispatchMouse(&down));
            var move: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = sash_x + 5, .y = 3 };
            try testing.expect(try f.composite.dispatchMouse(&move));
            try testing.expectEqual(@as(usize, 15), f.composite.current_list_width);
            _ = try f.draw();
            var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = sash_x + 5, .y = 3 };
            try testing.expect(try f.composite.dispatchMouse(&up));
            for (0..5) |index| {
                const identity = rowIdentity(host, index) orelse return error.MissingTreeRow;
                try testing.expectEqual(nodes[index], identity.node);
                try testing.expectEqual(templates[index], identity.template);
                try testing.expectEqual(surfaces[index], identity.node.firstChild().?);
            }
            try testing.expectEqual(created, f.list().dom_templates_created);
            try testing.expectEqual(disposed, f.list().dom_templates_disposed);
        }

        test "View: MultiDiffEditorWithFileList disposes and recreates rows leaving the scroll window" {
            const a = try binaryItem(null, file("/repo/a.png"));
            defer a.release();
            const b = try binaryItem(null, file("/repo/b.png"));
            defer b.release();
            const c = try binaryItem(null, file("/repo/c.png"));
            defer c.release();
            const d = try binaryItem(null, file("/repo/d.png"));
            defer d.release();
            const e = try binaryItem(null, file("/repo/e.png"));
            defer e.release();
            const f1 = try binaryItem(null, file("/repo/f.png"));
            defer f1.release();
            const g = try binaryItem(null, file("/repo/g.png"));
            defer g.release();
            const h = try binaryItem(null, file("/repo/h.png"));
            defer h.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b, c, d, e, f1, g, h }, true, .list, 80, 5, null, null);
            defer f.deinit();
            _ = try f.draw();
            const host = &f.list().tree.view.widget.view.dom_host.?;
            try testing.expectEqual(@as(usize, 5), host.rows.items.len);
            try testing.expect(host.scroll_view.hasVerticalScrollbar());
            const row3 = rowIdentity(host, 3) orelse return error.MissingTreeRow;
            const row4 = rowIdentity(host, 4) orelse return error.MissingTreeRow;
            const created = f.list().dom_templates_created;
            const disposed = f.list().dom_templates_disposed;

            // The first wheel notch scrolls three rows: indices 0..2 leave
            // and 5..7 enter, while 3 and 4 keep their nodes and templates.
            var wheel_down: ui.MouseEvent = .{ .kind = .wheel, .delta_y = 1, .x = f.composite.listX() + 4, .y = 0 };
            try testing.expect(try f.composite.dispatchMouse(&wheel_down));
            _ = try f.draw();
            try testing.expect(rowIdentity(host, 0) == null);
            try testing.expect(rowIdentity(host, 1) == null);
            try testing.expect(rowIdentity(host, 2) == null);
            try testing.expect(rowIdentity(host, 5) != null);
            try testing.expect(rowIdentity(host, 6) != null);
            try testing.expect(rowIdentity(host, 7) != null);
            try testing.expectEqual(row3.node, rowIdentity(host, 3).?.node);
            try testing.expectEqual(row3.template, rowIdentity(host, 3).?.template);
            try testing.expectEqual(row4.node, rowIdentity(host, 4).?.node);
            try testing.expectEqual(row4.template, rowIdentity(host, 4).?.template);
            try testing.expectEqual(created, f.list().dom_templates_created);
            try testing.expectEqual(disposed, f.list().dom_templates_disposed);

            // Scrolling back recycles the three pooled rows; the two stable
            // rows remain and no templates are recreated or disposed.
            var wheel_up: ui.MouseEvent = .{ .kind = .wheel, .delta_y = -1, .x = f.composite.listX() + 4, .y = 0 };
            try testing.expect(try f.composite.dispatchMouse(&wheel_up));
            _ = try f.draw();
            try testing.expect(rowIdentity(host, 0) != null);
            try testing.expect(rowIdentity(host, 1) != null);
            try testing.expect(rowIdentity(host, 2) != null);
            try testing.expect(rowIdentity(host, 5) == null);
            try testing.expect(rowIdentity(host, 6) == null);
            try testing.expect(rowIdentity(host, 7) == null);
            try testing.expectEqual(row3.node, rowIdentity(host, 3).?.node);
            try testing.expectEqual(row3.template, rowIdentity(host, 3).?.template);
            try testing.expectEqual(row4.node, rowIdentity(host, 4).?.node);
            try testing.expectEqual(row4.template, rowIdentity(host, 4).?.template);
            try testing.expectEqual(created, f.list().dom_templates_created);
            try testing.expectEqual(disposed, f.list().dom_templates_disposed);
        }
    };
}

const multi_diff_editor_mod = @import("../../browser/multiDiffEditor.zig");
const Io = std.Io;
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn MountedTests(comptime Host: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Host.TerminalWorkbench, createView);
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const finishConfigurationUpdates = native.finishConfigurationUpdates;
    return struct {
        test "Workbench: serialize and restore multiple diff file list actions share focus and profile state" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "docs");
            try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "\x00\x02" });
            try tmp.dir.writeFile(io, .{ .sub_path = "docs/readme.png", .data = "\x00\x01" });
            const config_path = try tmp.dir.realPathFileAlloc(io, "config", a);
            defer a.free(config_path);
            const doc_path = try tmp.dir.realPathFileAlloc(io, "docs/readme.png", a);
            defer a.free(doc_path);
            const missing_path = try std.fs.path.join(a, &.{ config_path, "missing.png" });
            defer a.free(missing_path);
            const URI = @import("../../../../../base/common/uri.zig").URI;
            var config_uri = try URI.file(a, config_path);
            defer config_uri.deinit();
            var doc_uri = try URI.file(a, doc_path);
            defer doc_uri.deinit();
            var missing_uri = try URI.file(a, missing_path);
            defer missing_uri.deinit();
            const config_encoded = try config_uri.toStringEncoded(a);
            defer a.free(config_encoded);
            const doc_encoded = try doc_uri.toStringEncoded(a);
            defer a.free(doc_encoded);
            const missing_encoded = try missing_uri.toStringEncoded(a);
            defer a.free(missing_encoded);
            const res: [3]@import("../../../../common/editor.zig").IMultiDiffEditorResource = .{
                .{ .modified = try std.Uri.parse(config_encoded) },
                .{ .original = try std.Uri.parse(missing_encoded) },
                .{ .modified = try std.Uri.parse(doc_encoded) },
            };
            const window = try TestWindow.init(a, io, &.{}, 120, 25);
            defer window.deinit();
            const wb = window.workbench;
            const settings_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/settings.json", .{tmp.sub_path});
            defer a.free(settings_path);
            try wb.setUserSettingsPaths(&.{settings_path});
            try wb.setUserConfigurationValue("multiDiffEditor.experimental.fileList", .{ .bool = true });
            try wb.commands.execute("multiDiffEditor.viewFileListAsTree");
            try wb.editor_api.openMultiDiffResources(.{ .multiDiffSource = try std.Uri.parse("multi-diff-editor:files-list-first"), .resources = &res });
            for (0..6000) |_| {
                if (wb.activeTab()) |tab| if (multi_diff_editor_mod.fromTab(tab)) |multi| {
                    if (!multi.widget.getViewModel().?.isLoading()) break;
                };
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const first = multi_diff_editor_mod.fromTab(wb.activeTab().?) orelse return error.TestExpectedMultiDiffTab;
            const composite = first.composite orelse return error.TestExpectedFileList;
            const file_list = composite.file_list orelse return error.TestExpectedFileList;
            try std.testing.expect(first.fileListVisible());
            try std.testing.expectEqual(@as(usize, 2), first.input.entries.len);
            try std.testing.expectEqual(@as(usize, 2), file_list.files.len);
            try std.testing.expect(first.input.last_resolution_failure != null);
            try std.testing.expectEqualStrings("readme.png", file_list.files[0].name);
            try std.testing.expectEqualStrings("config", file_list.files[1].name);
            try std.testing.expectEqualStrings("multiDiffEditor", wb.editor_api.activeEditorPane().?.getId());
            const keys = &wb.context_keys;
            try std.testing.expect(keys.getValue("multiDiffEditorFileListAvailable").boolean);
            try std.testing.expect(keys.getValue("multiDiffEditorFileListVisible").boolean);
            const editor_title = wb.activePane().?.title_control.primaryActions();
            try std.testing.expect(for (editor_title) |action| {
                if (std.mem.eql(u8, action.id(), "multiDiffEditor.toggleFileList")) break true;
            } else false);
            try wb.commands.execute("multiDiffEditor.toggleFileList");
            try std.testing.expect(!first.fileListVisible());
            const source = wb.commands.source();
            const picks = try source.get_picks(source.context, a);
            defer a.free(picks);
            try std.testing.expect(for (picks) |pick| {
                if (std.mem.eql(u8, pick.command_id, "multiDiffEditor.focusFileList")) break true;
            } else false);
            try wb.commands.execute("multiDiffEditor.focusFileList");
            try std.testing.expect(first.fileListVisible() and first.fileListFocused());
            try std.testing.expect(keys.getValue("multiDiffEditorFileListFocus").boolean);
            try std.testing.expect(keys.getValue("listFocus").boolean);
            try std.testing.expect(!keys.getValue("editorTextFocus").boolean);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .f1, .mods = .{ .alt = true } }));
            const accessibility = &wb.accessible_view;
            try std.testing.expect(accessibility.visible());
            try std.testing.expectEqual(.MultiDiffEditorFileList, accessibility.current.?.provider.id);
            var help = try accessibility.current.?.editor.model.getValue(null, false);
            defer help.deinit();
            try std.testing.expect(std.mem.indexOf(u8, help.items, "You are in the changed files list of a multi diff editor.") != null);
            try std.testing.expect(std.mem.indexOf(u8, help.items, "Press Enter to reveal the selected file") != null);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .f6, .mods = .{ .alt = true } }));
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!wb.configuration.?.getBool("accessibility.verbosity.multiDiffEditorFileList", true));
            var escape: ui.KeyEvent = .{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
            try std.testing.expect(!accessibility.visible());
            try std.testing.expect(first.fileListFocused());
            try wb.commands.execute("multiDiffEditor.positionFileListLeft");
            try std.testing.expectEqual(@as(usize, 0), composite.listX());
            try std.testing.expect(first.fileListFocused());
            try wb.commands.execute("multiDiffEditor.viewFileListAsList");
            try std.testing.expectEqualStrings("config", composite.file_list.?.files[0].name);
            try wb.setUserConfigurationValue("multiDiffEditor.experimental.variant", .{ .string = "cards" });
            try std.testing.expectEqual(@import("../../../../../editor/common/multiDiffEditor.zig").MultiDiffEditorVariant.cards, first.widget.impl.variant);
            try std.testing.expect(first.fileListVisible());
            try wb.editor_api.openMultiDiffResources(.{ .multiDiffSource = try std.Uri.parse("multi-diff-editor:files-list-second"), .resources = &res });
            for (0..6000) |_| {
                if (wb.activeTab()) |tab| if (multi_diff_editor_mod.fromTab(tab)) |multi| {
                    if (multi != first and !multi.widget.getViewModel().?.isLoading()) break;
                };
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const second = multi_diff_editor_mod.fromTab(wb.activeTab().?) orelse return error.TestExpectedMultiDiffTab;
            try std.testing.expect(second != first and second.fileListVisible());
            try wb.commands.execute("multiDiffEditor.toggleFileList");
            try std.testing.expect(!first.fileListVisible() and !second.fileListVisible());
        }

        test "Workbench: serialize and restore multiple diff file list preferences before creating restored panes" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"multiDiffEditor.experimental.fileList\": true}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "changed.png", .data = "\x00\x01" });
            const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(root);
            const settings_path = try std.fs.path.join(allocator, &.{ root, "settings.json" });
            defer allocator.free(settings_path);
            const profile_path = try std.fs.path.join(allocator, &.{ root, "profile.json" });
            defer allocator.free(profile_path);
            const session_path = try std.fs.path.join(allocator, &.{ root, "session.json" });
            defer allocator.free(session_path);
            const file_path = try std.fs.path.join(allocator, &.{ root, "changed.png" });
            defer allocator.free(file_path);
            var file_uri = try @import("../../../../../base/common/uri.zig").URI.file(allocator, file_path);
            defer file_uri.deinit();
            const encoded = try file_uri.toStringEncoded(allocator);
            defer allocator.free(encoded);
            const registry_mod = @import("../../../../common/editor/editorFactory.zig");
            const session = @import("../../../../browser/parts/editor/editorSession.zig");
            var registry = registry_mod.EditorFactoryRegistry.init(allocator);
            defer registry.deinit();
            var serializer = input_mod.MultiDiffEditorSerializer.init(allocator);
            try registry.registerEditorSerializer(input_mod.ID, serializer.interface());
            const options: window_fixture.WorkbenchOptions = .{
                .initial_user_settings_paths = &.{settings_path},
                .profile_storage_path = profile_path,
            };
            {
                const window = try TestWindow.initWithOptions(allocator, io, &.{}, 120, 25, options, null);
                defer window.deinit();
                const wb = window.workbench;
                try wb.editor_api.openMultiDiffResources(.{ .multiDiffSource = try std.Uri.parse("multi-diff-editor:prefs"), .resources = &.{.{ .modified = try std.Uri.parse(encoded) }} });
                const pane = multi_diff_editor_mod.fromTab(wb.activeTab().?) orelse return error.TestExpectedMultiDiffTab;
                try std.testing.expect(pane.fileListVisible());
                try wb.commands.execute("multiDiffEditor.viewFileListAsTree");
                try wb.commands.execute("multiDiffEditor.positionFileListLeft");
                try wb.commands.execute("multiDiffEditor.toggleFileList");
                try wb.core.storage_api.store(common.FILE_LIST_WIDTH_STORAGE_KEY, .{ .number = 425 }, .profile, .user);
                try wb.core.storage_api.flush(.shutdown);
                var state = try wb.part.createState(allocator, &registry);
                defer state.deinit(allocator);
                try session.savePart(allocator, io, session_path, &state);
            }
            var restored_state = (try session.loadPart(allocator, io, session_path)).?;
            defer restored_state.deinit(allocator);
            const restored = try TestWindow.initWithOptions(allocator, io, &.{}, 120, 25, options, .{ .data = restored_state, .registry = &registry });
            defer restored.deinit();
            const wb = restored.workbench;
            const pane = multi_diff_editor_mod.fromTab(wb.activeTab().?) orelse return error.TestExpectedMultiDiffTab;
            const composite = pane.composite orelse return error.TestExpectedFileList;
            try std.testing.expect(!pane.fileListVisible());
            try std.testing.expectEqual(common.MultiDiffEditorFileListViewMode.tree, composite.mode);
            try std.testing.expectEqual(common.MultiDiffEditorFileListPosition.left, composite.position);
            try std.testing.expectEqual(@as(usize, 25), composite.preferred_width);
            try wb.commands.execute("multiDiffEditor.focusFileList");
            try std.testing.expect(pane.fileListVisible());
            try std.testing.expect(pane.fileListFocused());
        }
    };
}
