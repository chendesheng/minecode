// Mounted integration coverage for src/vs/workbench/contrib/files/test/browser/fileCommands.test.ts.

const expectLine = window_fixture.expectLine;
const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime git_fixture: type, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const Workbench = Desktop.TerminalWorkbench;
    const renderFrame = Desktop.renderFrame;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const pumpDiffForTests = git_fixture.pumpDiffForTests;
    const pumpOpenForTests = TestWindow.pumpOpenForTests;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    return struct {
        test "Workbench: revert command discards edits and clears conflicts" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "revert.txt", "on disk");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const tab = workbench.activeTab().?;

            try tab.editor.insertText("local ");
            try std.testing.expect(tab.editor.isDirty());
            tab.editor.markConflict();

            try workbench.commands.execute("workbench.action.files.revert");
            var text = try tab.editor.model.getValue(.TextDefined, true);
            defer text.deinit();
            try std.testing.expectEqualStrings("on disk", text.items);
            try std.testing.expect(!tab.editor.isDirty());
            try std.testing.expect(!tab.editor.hasConflict());
        }

        test "Remaining commands: paths use active file, selected tabs and Explorer focus" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first_rel = try seedFile(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(first_rel);
            const second_rel = try seedFile(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(second_rel);
            const text_files = @import("../../../../services/textfile/common/textFileService.zig");
            const first = try text_files.absolutePath(allocator, io, first_rel);
            defer allocator.free(first);
            const second = try text_files.absolutePath(allocator, io, second_rel);
            defer allocator.free(second);
            const window = try TestWindow.init(allocator, io, &.{ first, second }, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setWorkspaceFolders(&.{std.fs.path.dirname(first).?});
            try wb.initSidebarFromWorkspace();
            pumpSidebarForTests(wb);
            wb.focusEditor();
            try wb.commands.execute("copyFilePath");
            try std.testing.expectEqualStrings(second, wb.clipboard_service.text.?);
            try wb.commands.execute("copyRelativeFilePath");
            try std.testing.expectEqualStrings("b.txt", wb.clipboard_service.text.?);
            const pane = wb.activePane().?;
            const a = pane.group.model.getEditorByIndex(0).?;
            const b = pane.group.model.getEditorByIndex(1).?;
            try pane.group.model.setSelection(b, &.{a});
            const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = first } };
            const argument = @import("../../../../../platform/commands/common/commands.zig").CommandArgument;
            try std.testing.expect(try wb.commands.platform.executeWithArgument("copyRelativeFilePath", argument.from(std.Uri, &uri)));
            const delimiter = if (@import("builtin").os.tag == .windows) "\r\n" else "\n";
            try std.testing.expectEqualStrings("a.txt" ++ delimiter ++ "b.txt", wb.clipboard_service.text.?);
            try wb.commands.execute("workbench.files.action.showActiveFileInExplorer");
            pumpSidebarForTests(wb);
            try std.testing.expectEqual(.sidebar, wb.focus);
            try std.testing.expectEqualStrings("b.txt", wb.explorer.view.?.selectedNode().?.name);
            try wb.commands.execute("copyRelativeFilePath");
            try std.testing.expectEqualStrings("b.txt", wb.clipboard_service.text.?);
        }

        test "File palette commands: saved, clipboard, picker and writable untitled comparisons" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(a, io, &tmp, "a.txt", "disk");
            defer a.free(first);
            const other = try seedFile(a, io, &tmp, "b.txt", "other");
            defer a.free(other);
            const utf16 = try seedFile(a, io, &tmp, "encoded.txt", "\xff\xfeb\x00");
            defer a.free(utf16);
            const window = try TestWindow.init(a, io, &.{ other, first }, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const original_tab = wb.activeTab().?;
            const HostProbe = struct {
                expected: []const u8,
                called: bool = false,
                fn open(ctx: *anyopaque, target: @import("../../../../services/host/browser/host.zig").WindowTarget) !void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    try std.testing.expectEqualStrings(self.expected, target.file);
                    self.called = true;
                }
            };
            const full_path = try @import("../../../../services/textfile/common/textFileService.zig").absolutePath(a, io, first);
            defer a.free(full_path);
            var host_probe = HostProbe{ .expected = full_path };
            wb.host_api.open_window_context = &host_probe;
            wb.host_api.open_window_fn = HostProbe.open;
            try wb.commands.execute("workbench.action.files.showOpenedFileInNewWindow");
            try std.testing.expect(host_probe.called);
            try wb.files_configuration.updateReadonly(original_tab.editor.model.uri(), true);
            try std.testing.expect(original_tab.editor.isReadOnly());
            try wb.commands.execute("workbench.action.files.resetActiveEditorReadonlyInSession");
            try std.testing.expect(!original_tab.editor.isReadOnly());
            try original_tab.editor.insertText("edited ");
            try wb.commands.execute("workbench.files.action.compareWithSaved");
            try pumpDiffForTests(wb);
            const saved = wb.activeTab().?.diff orelse return error.MissingSavedComparison;
            try expectLine(saved.original_input.resolve().model, 1, "disk");
            try expectLine(saved.modified_input.resolve().model, 1, "edited disk");
            try std.testing.expect(saved.modified_input.resolve() == original_tab.editor.document);
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "external edit" });
            const absolute_first = try tmp.dir.realPathFileAlloc(io, "a.txt", a);
            defer a.free(absolute_first);
            wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = absolute_first }});
            for (0..2000) |_| {
                if (wb.editor_opening.reload_jobs.items.len == 0) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            try expectLine(saved.original_input.resolve().model, 1, "external edit");
            try expectLine(saved.modified_input.resolve().model, 1, "edited disk");
            try wb.clipboard_api.writeText("clipboard");
            try wb.commands.execute("workbench.files.action.compareWithClipboard");
            try pumpDiffForTests(wb);
            const clip = wb.activeTab().?.diff orelse return error.MissingClipboardComparison;
            try expectLine(clip.original_input.resolve().model, 1, "clipboard");
            try std.testing.expect(clip.modified_input.resolve() == original_tab.editor.document);

            try wb.commands.execute("workbench.files.action.compareFileWith");
            const picker = wb.quick_access.controller.pickerRef();
            for (picker.items.items, 0..) |item, i| {
                if (item == .item and std.mem.eql(u8, std.fs.path.basename(item.item.id), "b.txt")) {
                    picker.setActiveIndex(i);
                    break;
                }
            } else return error.MissingComparisonPick;
            picker.accept();
            try pumpDiffForTests(wb);
            const selected = wb.activeTab().?.diff orelse return error.MissingPickedComparison;
            try std.testing.expect(selected.original_input.resolve() == original_tab.editor.document);
            try expectLine(selected.modified_input.resolve().model, 1, "other");

            const encoded_path = try @import("../../../../services/textfile/common/textFileService.zig").absolutePath(a, io, utf16);
            defer a.free(encoded_path);
            try wb.editor_api.openDiff(.{ .resource = original_tab.editor.model.uri() }, .{ .resource = .{ .scheme = "file", .path = .{ .raw = encoded_path } } });
            try pumpDiffForTests(wb);
            const encoded = wb.activeTab().?.diff orelse return error.MissingEncodedComparison;
            try expectLine(encoded.modified_input.resolve().model, 1, "b");
            try std.testing.expectEqualStrings("utf16le_with_bom", encoded.modified_input.resolve().encodingName());

            try wb.commands.execute("workbench.action.files.newUntitledFile");
            const untitled = wb.activeTab().?.editor;
            try std.testing.expectEqualStrings("untitled", untitled.model.uri().scheme);
            try untitled.insertText("scratch");
            try expectLine(untitled.model, 1, "scratch");
            try wb.commands.execute("workbench.files.action.compareNewUntitledTextFiles");
            try pumpDiffForTests(wb);
            const pair = wb.activeTab().?.diff orelse return error.MissingUntitledComparison;
            try std.testing.expect(pair.original_input.resolve() != pair.modified_input.resolve());
            try std.testing.expect(!pair.widget.original_editor.isReadOnly());
            try std.testing.expect(!pair.widget.modified_editor.isReadOnly());
            try pair.widget.original_editor.insertText("left");
            try pair.widget.modified_editor.insertText("right");
            try expectLine(pair.original_input.resolve().model, 1, "left");
            try expectLine(pair.modified_input.resolve().model, 1, "right");
        }

        test "File palette commands: create, open, workspace history and clear confirmation" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "root.txt", "root");
            defer a.free(path);
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = buf[0..try tmp.dir.realPath(io, &buf)];
            try tmp.dir.writeFile(io, .{ .sub_path = "demo.code-workspace", .data = "{ // folders\n\"folders\":[{\"path\":\"nested\", \"name\":\"Named root\"},],}" });
            const window = try TestWindow.init(a, io, &.{path}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            var frame_out: std.Io.Writer.Allocating = .init(a);
            defer frame_out.deinit();
            try renderFrame(wb, &frame_out.writer);
            const picker = wb.quick_access.inputService().pickerRef();
            var enter = ui.KeyEvent{ .key = .enter };
            try wb.commands.execute("explorer.newFolder");
            const folder_edit = wb.explorer.view.?.activeInlineEdit() orelse return error.MissingInlineEdit;
            try folder_edit.setValue("nested");
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            pumpSidebarForTests(wb);
            var nested = try tmp.dir.openDir(io, "nested", .{});
            defer nested.close(io);
            try wb.commands.execute("explorer.newFile");
            const file_edit = wb.explorer.view.?.activeInlineEdit() orelse return error.MissingInlineEdit;
            try file_edit.setValue("new.txt");
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
            pumpOpenForTests(wb);
            try std.testing.expectEqualStrings("new.txt", wb.activeTab().?.input.getName());
            _ = try nested.statFile(io, "new.txt", .{});

            try wb.commands.execute("workbench.action.files.openFile");
            try picker.setValue("root.txt");
            picker.accept();
            pumpOpenForTests(wb);
            try std.testing.expectEqualStrings("root.txt", wb.activeTab().?.input.getName());

            try wb.commands.execute("workbench.action.openWorkspace");
            try picker.setValue("demo.code-workspace");
            picker.accept();
            try std.testing.expect(wb.workspace.getWorkspace().configuration != null);
            try std.testing.expectEqualStrings("Named root", wb.workspace.getWorkspace().folders.items[0].name);

            try wb.commands.execute("workbench.action.openRecent");
            try std.testing.expect(picker.items.items.len > 2);
            for (picker.items.items) |row| {
                if (row == .item and std.mem.eql(u8, row.item.label, "new.txt")) {
                    picker.triggerButton(row.item.id, row.item.buttons[0]);
                    break;
                }
            } else return error.MissingRecentFile;
            for (picker.items.items) |row| if (row == .item) try std.testing.expect(!std.mem.eql(u8, row.item.label, "new.txt"));
            for (picker.items.items, 0..) |row, idx| {
                if (row == .item and std.mem.eql(u8, row.item.id, root)) {
                    picker.setActiveIndex(idx);
                    picker.accept();
                    break;
                }
            } else return error.MissingRecentFolder;
            try std.testing.expect(wb.workspace.getWorkspace().configuration == null);
            try std.testing.expectEqualStrings(root, wb.workspace.getWorkspace().folders.items[0].resource);
            const Clear = struct {
                window: *Workbench,
                changes: usize = 0,
                workspace_history_at_clear: usize = 0,
                fn changed(_: void, self: *@This()) !void {
                    self.changes += 1;
                    self.workspace_history_at_clear = self.window.history.getHistory().len;
                }
            };
            var clear: Clear = .{ .window = wb };
            const listener = try wb.workspaces_api.on_did_change_recently_opened.listenDisposable(&clear, Clear.changed);
            defer listener.dispose();
            try wb.commands.execute("workbench.action.clearRecentFiles");
            wb.dialog_service.model.close(1);
            try std.testing.expectEqual(0, clear.changes);
            try std.testing.expect(wb.history.getHistory().len > 0);
            try wb.commands.execute("workbench.action.clearRecentFiles");
            wb.dialog_service.model.close(0);
            try std.testing.expectEqual(1, clear.changes);
            try std.testing.expect(clear.workspace_history_at_clear > 0);
            try std.testing.expectEqual(@as(usize, 0), wb.history.getHistory().len);
            try wb.commands.execute("workbench.action.openRecent");
            for (picker.items.items) |item| if (item == .item) try std.testing.expect(item.item.description.len == 0);
        }
    };
}
