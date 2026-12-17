// Terminal integration coverage for
// src/vs/workbench/contrib/preferences/test/browser/preferencesContribution.test.ts.
// These cases exercise SettingsEditorContribution's renderer lifetime and
// diagnostics in a mounted editor. The split JSON resolver case is separate.
const std = @import("std");
const markers_mod = @import("../../../../../platform/markers/common/markers.zig");
const Position = @import("../../../../../editor/common/core/position.zig").Position;

/// These cases mount the real editor using the TUI root's desktop factory.
pub fn Tests(comptime Host: type, comptime createView: anytype) type {
    const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
    const Workbench = Host.TerminalWorkbench;
    const TestWindow = fixture.TestWindow(Workbench, createView);
    const seedFile = fixture.seedFile;
    const renderFrame = Host.renderFrame;
    const restoreContributions = TestWindow.restoreContributions;
    return struct {
        const SettingsEditorContribution = @import("../../browser/preferences.contribution.zig").SettingsEditorContribution;

        test "Workbench: settings JSON ignores unrelated application files" {
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, std.testing.io, &tmp, "antigravity-cli/settings.json", "{\n  \"model\": \"Gemini\",\n  \"permissions\": {\"allow\": []}\n}");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 110, 24);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.language_extensions.enable();
            try workbench.editor_api.openEditor(path, .{});
            const tab = workbench.activeTab() orelse return error.TestUnexpectedResult;
            try std.testing.expect(tab.editor.getContribution(SettingsEditorContribution).?.current_renderer == null);
            const markers = try workbench.marker_service.read(allocator, .{ .owner = "UnsupportedSettingsRenderer" });
            defer allocator.free(markers);
            try std.testing.expectEqual(0, markers.len);
            try std.testing.expectEqual(0, workbench.marker_service.getStatistics().warnings);
        }

        test "Workbench: settings JSON follows workspace state and recognizes only the selected folder and workspace file" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const io = std.testing.io;
            const folder_path = try seedFile(a, io, &tmp, "root/.minecode/settings.json", "{\"missing\": 1}");
            defer a.free(folder_path);
            const workspace_path = try seedFile(a, io, &tmp, "demo.code-workspace", "{\"folders\": [], \"settings\": {\"also.missing\": 1}}");
            defer a.free(workspace_path);
            const root = try tmp.dir.realPathFileAlloc(io, "root", a);
            defer a.free(root);
            const window = try TestWindow.init(a, io, &.{}, 110, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try wb.editor_api.openEditor(folder_path, .{ .pinned = true });
            const folder = wb.activeTab().?.editor.getContribution(SettingsEditorContribution).?;
            try std.testing.expect(folder.current_renderer == null);
            try wb.workspace.addFolder(root);
            try std.testing.expectEqual(.WORKSPACE, folder.current_renderer.?.settings.configuration_target);
            try wb.editor_api.openEditor(workspace_path, .{ .pinned = true });
            const workspace = wb.activeTab().?.editor.getContribution(SettingsEditorContribution).?;
            try std.testing.expect(workspace.current_renderer == null);
            try wb.workspace.setConfiguration(workspace_path);
            try std.testing.expectEqual(.WORKSPACE_FOLDER, folder.current_renderer.?.settings.configuration_target);
            try std.testing.expect(workspace.current_renderer.?.settings.workspace_configuration);
            const hints = try wb.marker_service.read(a, .{ .owner = "UnsupportedSettingsRenderer" });
            defer a.free(hints);
            try std.testing.expectEqual(2, hints.len);
            try wb.workspace.setConfiguration(null);
            try std.testing.expect(workspace.current_renderer == null);
            try std.testing.expectEqual(.WORKSPACE, folder.current_renderer.?.settings.configuration_target);
        }

        test "Workbench: settings JSON publishes hints, shows hover and counts only real warnings" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings_path = try seedFile(allocator, io, &tmp, "config/settings.json", "{\n    \"editor.insertSpaces\": true,\n    \"totally.unknown\": true\n}\n");
            defer allocator.free(settings_path);
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 110, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try restoreContributions(workbench);
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.editor_api.openEditor(settings_path, .{});
            const tab = workbench.activeTab() orelse return error.TestUnexpectedResult;
            const editor = tab.editor;
            const contribution = editor.getContribution(SettingsEditorContribution) orelse return error.MissingContribution;
            const renderer = contribution.current_renderer orelse return error.MissingRenderer;
            try workbench.language_extensions.enable();
            const service = &workbench.marker_service;
            try editor.setCursorPosition(Position.init(2, 7));
            try std.testing.expectEqual(1, renderer.edit.ids.len);
            try editor.setCursorPosition(Position.init(3, 7));
            try std.testing.expectEqual(0, renderer.edit.ids.len);
            const hints = try service.read(allocator, .{ .owner = "UnsupportedSettingsRenderer" });
            defer allocator.free(hints);
            try std.testing.expectEqual(1, hints.len);
            try std.testing.expectEqualStrings("Unknown Configuration Setting", hints[0].message);
            try std.testing.expectEqual(markers_mod.MarkerSeverity.Hint, hints[0].severity);
            try std.testing.expectEqualSlices(u32, &.{markers_mod.MarkerTag.unnecessary}, hints[0].tags);
            try std.testing.expectEqual(3, hints[0].start_line_number);
            try std.testing.expectEqual(5, hints[0].start_column);
            try std.testing.expectEqual(28, hints[0].end_column);
            try std.testing.expectEqual(0, service.getStatistics().warnings);
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);
            const status = workbench.statusbar.main_part.model.findEntry("status.problems") orelse return error.MissingProblems;
            try std.testing.expect(std.mem.endsWith(u8, status.item.text(), " 0"));
            try workbench.commands.execute("editor.action.showHover");
            try renderFrame(workbench, &frame.writer);
            const HoverController = @import("../../../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            const controller = editor.getContribution(HoverController) orelse return error.MissingHover;
            const content = controller.widget().widget.widgetContent() orelse return error.MissingMarkerHover;
            try std.testing.expect(std.mem.indexOf(u8, content, "Unknown Configuration Setting") != null);
            controller.hideContentHover();

            var resource = try markers_mod.Resource.fromUri(allocator, editor.model.uri());
            defer resource.deinit(allocator);
            try service.changeOne("test", resource, &.{.{ .severity = markers_mod.MarkerSeverity.Warning, .message = "Real warning" }}, null);
            try std.testing.expectEqual(1, service.getStatistics().warnings);
            try std.testing.expect(std.mem.endsWith(u8, workbench.statusbar.main_part.model.findEntry("status.problems").?.item.text(), " 1"));
            try editor.setCursorPosition(Position.init(1, 1));
            try editor.insertText("\n");
            const due = renderer.delayer.deadline_ms orelse return error.MissingDeadline;
            for (0..256) |_| {
                if (!renderer.delayer.isScheduled()) break;
                _ = workbench.window_events.dispatch(due);
            }
            try std.testing.expect(!renderer.delayer.isScheduled());
            const refreshed = try service.read(allocator, .{ .owner = "UnsupportedSettingsRenderer" });
            defer allocator.free(refreshed);
            try std.testing.expectEqual(1, refreshed.len);
            try std.testing.expectEqual(4, refreshed[0].start_line_number);
            try editor.insertText("\n");
            try workbench.setUserSettingsPaths(&.{});
            try std.testing.expect(contribution.current_renderer == null);
            _ = workbench.window_events.dispatch(due + 500);
            const removed = try service.read(allocator, .{ .owner = "UnsupportedSettingsRenderer" });
            defer allocator.free(removed);
            try std.testing.expectEqual(0, removed.len);
            try std.testing.expectEqual(1, service.getStatistics().warnings);
        }
    };
}
