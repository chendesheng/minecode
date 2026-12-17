// Port of src/vs/workbench/services/editor/test/browser/editorService.test.ts.
// The mounted terminal fixture also covers asynchronous file reads, group
// selection, cancellation and shutdown through the desktop service instance.
const std = @import("std");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
const seedFile = fixture.seedFile;

const ITextModel = @import("../../../../../editor/common/model.zig").ITextModel;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const languages = @import("../../../../../editor/common/languages.zig");
const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const Position = @import("../../../../../editor/common/core/position.zig").Position;
pub fn Tests(comptime Workbench: type, comptime createView: anytype) type {
    const TestWindow = fixture.TestWindow(Workbench, createView);
    const pumpOpenForTests = TestWindow.pumpOpenForTests;
    return struct {
        test "EditorService: closeEditor resolves the named group and ignores absent inputs" {
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(allocator, std.testing.io, &tmp, "first.txt", "first");
            defer allocator.free(first);
            const second = try seedFile(allocator, std.testing.io, &tmp, "second.txt", "second");
            defer allocator.free(second);
            const window = try TestWindow.init(allocator, std.testing.io, &.{ first, second }, 100, 20);
            defer window.deinit();
            const wb = window.workbench;
            const pane = wb.activePane().?;
            const group = pane.group.id;
            try wb.group_actions.activateIndex(1);
            const active = wb.activeTab().?.input;
            try wb.editor_api.requestCloseEditor(group, pane.tabs.items[0].input, true);
            try std.testing.expectEqual(1, pane.tabs.items.len);
            try std.testing.expectEqual(active, wb.activeTab().?.input);

            // A closed file input is destroyed in Zig. Use a live, unrelated
            // input to exercise the pin's second close of an absent editor.
            var absent = @import("../../../../common/editor/editorInput.zig").EditorInput.init(allocator, "absent");
            defer absent.deinit();
            try wb.editor_api.requestCloseEditor(group, &absent, false);
            try wb.editor_api.requestCloseEditor(999, active, false);
            try std.testing.expectEqual(1, pane.tabs.items.len);
            try wb.commands.execute("workbench.action.splitEditorRight");
            const right = wb.activePane().?;
            try wb.editor_api.requestCloseEditor(group, active, true);
            try std.testing.expectEqual(right, wb.activePane().?);
            try std.testing.expectEqual(1, wb.tabCount());
            try wb.editor_api.requestCloseEditor(right.group.id, wb.activeTab().?.input, false);
            try std.testing.expectEqual(0, wb.tabCount());
        }

        test "Workbench: reopening an open file reuses its tab and editor" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "reuse.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const tab = workbench.activeTab().?;
            const editor = tab.editor;
            try workbench.openPath(path);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(workbench.activeTab().? == tab);
            try std.testing.expect(workbench.activeTab().?.editor == editor);
        }

        test "Workbench: openPath reveals an already-open file in another group" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "reveal_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "reveal_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);
            try workbench.commands.execute("workbench.action.splitEditorRight");

            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqualStrings("reveal_b.txt", workbench.activeTab().?.input.getName());

            try workbench.openPath(path_a);
            // A + B in the source group and the split copy of B.
            try std.testing.expectEqual(@as(usize, 3), workbench.tabCount());
            try std.testing.expectEqualStrings("reveal_a.txt", workbench.activeTab().?.input.getName());
        }

        test "Workbench: interactive open reads on the async Io" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "async-open.txt", "async body");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 40, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            workbench.requestOpenPath(path);
            try std.testing.expect(workbench.editor_opening.pending_opens.items.len != 0);
            const read = workbench.editor_opening.pending_opens.items[0].read;
            try std.testing.expectEqual(workbench.asyncIo().vtable, read.executor.vtable);
            try std.testing.expectEqual(workbench.asyncIo().userdata, read.executor.userdata);
            try std.testing.expect(workbench.asyncIo().vtable != workbench.worker_io.vtable);
            try std.testing.expectEqual(@as(i32, 0), workbench.window_events.nextTimeout(time_compat.milliTimestamp(std.testing.io), 250));
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());

            var waited: usize = 0;
            while (!workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io)) and waited < 2000) : (waited += 1) {
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            const tab = workbench.activeTab().?;
            var content = try tab.editor.model.getLineContent(1);
            defer content.deinit();
            try std.testing.expectEqualStrings("async body", content.items);
        }

        test "Workbench: opening a second side group keeps the first file read alive" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(a, io, &tmp, "first.md", "Orange");
            defer a.free(first);
            const second = try seedFile(a, io, &tmp, "second.md", "Purple");
            defer a.free(second);
            const window = try TestWindow.init(a, io, &.{}, 180, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.editor_api.requestOpenEditor(first, .{}, .side);
            const first_view = wb.part.activeView().?;
            try wb.editor_api.requestOpenEditor(second, .{}, .side);
            const second_view = wb.part.activeView().?;
            try std.testing.expect(first_view != second_view);
            try std.testing.expectEqual(2, wb.editor_opening.pending_opens.items.len);
            pumpOpenForTests(wb);
            try std.testing.expectEqualStrings("first.md", first_view.activeTab().?.input.getName());
            try std.testing.expectEqualStrings("second.md", second_view.activeTab().?.input.getName());
            try std.testing.expect(wb.part.activeView() == second_view);
        }

        test "Workbench: cancelling an in-flight open leaves no tab and no pending job" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "cancel-open.txt", "body");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 40, 10);
            const workbench = workbench_window.workbench;
            workbench.requestOpenPath(path);
            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            try std.testing.expect(workbench.editor_opening.pending_opens.items.len != 0);
            workbench_window.deinit();
        }

        test "EditorService: asynchronous side requests preserve the source and reuse the neighbour" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(a, io, &tmp, "source.txt", "first");
            defer a.free(first);
            const second = try seedFile(a, io, &tmp, "target.txt", "second");
            defer a.free(second);
            const window = try TestWindow.init(a, io, &.{first}, 180, 30);
            defer window.deinit();
            const wb = window.workbench;
            const root = wb.part.activeView().?;
            try wb.editor_api.requestOpenEditor(first, .{ .preserve_focus = true }, .side);
            const neighbour = wb.part.group_views.items[1];
            try std.testing.expect(wb.part.activeView() == root);
            try std.testing.expectEqualStrings("source.txt", neighbour.activeTab().?.input.getName());
            try wb.editor_api.requestOpenEditor(second, .{ .preserve_focus = true }, .side);
            try std.testing.expectEqual(neighbour.group.id, wb.editor_opening.pending_opens.items[0].group);
            pumpOpenForTests(wb);
            try std.testing.expect(wb.part.activeView() == root);
            try std.testing.expectEqual(2, wb.groupCount());
            try std.testing.expectEqualStrings("source.txt", root.activeTab().?.input.getName());
            try std.testing.expectEqualStrings("target.txt", neighbour.activeTab().?.input.getName());
        }

        test "EditorService: open to the side reuses the neighbour while preserving focus" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(a, io, &tmp, "first.txt", "first");
            defer a.free(first);
            const second = try seedFile(a, io, &tmp, "second.txt", "second");
            defer a.free(second);
            const window = try TestWindow.init(a, io, &.{first}, 180, 30);
            defer window.deinit();
            const wb = window.workbench;
            const root = wb.part.activeView().?;
            try wb.editor_api.openEditor(first, .{ .preferred_group = .side, .pinned = true, .preserve_focus = true });
            try std.testing.expect(wb.part.activeView() == root);
            try std.testing.expectEqual(2, wb.groupCount());
            const neighbour = wb.part.group_views.items[1];
            try std.testing.expectEqualStrings("first.txt", neighbour.activeTab().?.input.getName());
            try wb.editor_api.openEditor(second, .{ .preferred_group = .side, .pinned = true, .preserve_focus = true });
            try std.testing.expect(wb.part.activeView() == root);
            try std.testing.expectEqual(2, wb.groupCount());
            try std.testing.expectEqualStrings("second.txt", neighbour.activeTab().?.input.getName());
        }

        test "Code editor service publishes registration changes after updating live editor lists" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "registered.txt", "one");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const service = wb.code_editor_api;
            const browser = @import("../../../../../editor/browser/editorBrowser.zig");
            const Probe = struct {
                api: @TypeOf(service),
                added: usize = 0,
                removed: usize = 0,
                diff_added: usize = 0,
                diff_removed: usize = 0,

                fn expectServices(workbench: *Workbench, editor: anytype) !void {
                    try std.testing.expectEqual(workbench.label_api.context, editor.document.label_service.?.context);
                    try std.testing.expectEqual(workbench.code_editor_api.context, editor.code_editor_service.?.context);
                    try std.testing.expectEqual(workbench.instantiation, editor.contribution_services.?);
                    try std.testing.expectEqual(workbench.window_keybindings.interface().context, editor.keybinding_dispatch.?.context);
                }

                fn onAdd(editor: browser.ICodeEditor, self: *@This()) !void {
                    const editors = self.api.listCodeEditors();
                    try std.testing.expect(browser.ICodeEditor.same(editors[editors.len - 1], editor));
                    self.added += 1;
                }

                fn onRemove(editor: browser.ICodeEditor, self: *@This()) !void {
                    for (self.api.listCodeEditors()) |current| try std.testing.expect(!browser.ICodeEditor.same(current, editor));
                    self.removed += 1;
                }

                fn onDiffAdd(editor: browser.IDiffEditor, self: *@This()) !void {
                    try std.testing.expectEqual(editor.context, self.api.listDiffEditors()[0].context);
                    self.diff_added += 1;
                }

                fn onDiffRemove(_: browser.IDiffEditor, self: *@This()) !void {
                    try std.testing.expectEqual(0, self.api.listDiffEditors().len);
                    self.diff_removed += 1;
                }
            };
            var probe = Probe{ .api = service };
            const added = try service.on_code_editor_add.?.listenDisposable(&probe, Probe.onAdd);
            defer added.dispose();
            const removed = try service.on_code_editor_remove.?.listenDisposable(&probe, Probe.onRemove);
            defer removed.dispose();
            const diff_added = try service.on_diff_editor_add.?.listenDisposable(&probe, Probe.onDiffAdd);
            defer diff_added.dispose();
            const diff_removed = try service.on_diff_editor_remove.?.listenDisposable(&probe, Probe.onDiffRemove);
            defer diff_removed.dispose();

            try wb.openPath(path);
            try std.testing.expectEqual(1, probe.added);
            try Probe.expectServices(wb, wb.activeTab().?.editor);
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one", "two", "original", "modified");
            try std.testing.expectEqual(1, probe.diff_added);
            const widget = wb.activeTab().?.diff.?.widget;
            try Probe.expectServices(wb, widget.original_editor);
            try Probe.expectServices(wb, widget.modified_editor);
            const breadcrumbs = widget.breadcrumbs_factory orelse return error.MissingDiffBreadcrumbs;
            try std.testing.expect(wb.language_extensions.editor_features == null);
            try wb.language_extensions.enable();
            try std.testing.expect(widget.breadcrumbs_factory.?.context == breadcrumbs.context);
            const paste = wb.language_extensions.editor_features.?.paste_drop.?;
            try std.testing.expect(paste.findBinding(widget.original_editor) != null);
            try std.testing.expect(paste.findBinding(widget.modified_editor) != null);
            try std.testing.expectEqual(wb.language_extensions.features, widget.original_editor.language_features);
            try std.testing.expectEqual(wb.language_extensions.features, widget.modified_editor.language_features);
            try wb.commands.execute("workbench.action.closeAllEditors");
            try std.testing.expectEqual(0, paste.bindingCount());
            try std.testing.expectEqual(1, probe.diff_removed);
            try std.testing.expectEqual(probe.added, probe.removed);
            try wb.openPath(path);
            try std.testing.expectEqual(1, paste.bindingCount());
            try wb.commands.execute("workbench.action.splitEditor");
            try std.testing.expectEqual(2, paste.bindingCount());
            try Probe.expectServices(wb, wb.activeTab().?.editor);
            try std.testing.expect(paste.findBinding(wb.activeTab().?.editor) != null);
            try std.testing.expectEqual(wb.language_extensions.features, wb.activeTab().?.editor.language_features);
            try std.testing.expectEqual(&wb.marker_service, wb.activeTab().?.editor.marker_service);
        }

        test "Workbench: same-file navigation reuses the current editor across path forms" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "lsp/relative.ts",
                \\\const value = 1;
                \\\value;
            );
            defer allocator.free(path);
            var absolute_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const absolute_length = try Io.Dir.cwd().realPathFile(io, path, &absolute_buffer);
            const absolute = try allocator.dupe(u8, absolute_buffer[0..absolute_length]);
            defer allocator.free(absolute);
            const directory = std.fs.path.dirname(absolute) orelse "/";
            const basename = std.fs.path.basename(absolute);

            const Fake = struct {
                dir: []const u8,
                base: []const u8,
                fn definition(context: *anyopaque, allocator_: Allocator, _: ITextModel, _: Position, _: CancellationToken) ![]languages.LocationLink {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const uri = try std.fmt.allocPrint(allocator_, "file:///{s}/./{s}", .{ self.dir, self.base });
                    const links = try allocator_.alloc(languages.LocationLink, 1);
                    links[0] = .{
                        .uri = uri,
                        .range = Range.init(2, 1, 2, 6),
                        .target_selection_range = Range.init(2, 1, 2, 6),
                    };
                    return links;
                }
            };
            var context = Fake{ .dir = directory, .base = basename };

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.language_extensions.enable();
            const registration = try workbench.language_extensions.features.?.definition_provider.register(.{ .language = "*" }, .{
                .context = &context,
                .provide_definition = Fake.definition,
            });
            defer registration.dispose();

            try std.testing.expect(try workbench.symbol_navigation.runEditorCommand(&@import("../../../../../editor/contrib/gotoSymbol/browser/goToCommands.zig").definition));
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expectEqualStrings(path, workbench.activeTab().?.editor.path);
            try std.testing.expectEqual(@as(usize, 2), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);
        }
    };
}
