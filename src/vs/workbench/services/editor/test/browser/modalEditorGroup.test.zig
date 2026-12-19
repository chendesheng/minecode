// Port of src/vs/workbench/services/editor/test/browser/modalEditorGroup.test.ts.
// Use the mounted Settings editor and a real file input to exercise group
// selection, serialization, transfer and tab visibility with terminal focus.
const std = @import("std");
const fixtures = @import("../../../../test/browser/workbenchTestServices.zig");
const seedFile = fixtures.seedFile;
const FileEditorInput = @import("../../../../contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const editor_factory = @import("../../../../common/editor/editorFactory.zig");

pub fn Tests(comptime Window: type, comptime factory: @import("../../../../browser/parts/editor/editorPane.zig").EditorViewFactory) type {
    return struct {
        const TestWindow = fixtures.TestWindow(Window, factory);

        test "Workbench: Settings modal preserves the main editor and restores focus" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, std.testing.io, &tmp, "underneath.txt", "original\n");
            defer a.free(path);
            const window = try TestWindow.init(a, std.testing.io, &.{}, 120, 36);
            defer window.deinit();
            const wb = window.workbench;
            try wb.openPath(path);
            const main = wb.activePane().?;
            const file = wb.activeTab().?;
            try wb.commands.execute("workbench.action.openSettings");
            const modal = wb.activePane().?;
            try std.testing.expect(modal != main);
            try std.testing.expectEqual(file, main.activeTab().?);
            try std.testing.expectEqual(@as(usize, 1), main.tabs.items.len);
            var serializer = TestWindow.createFileSerializer(wb);
            defer serializer.deinit();
            var registry = editor_factory.EditorFactoryRegistry.init(a);
            defer registry.deinit();
            try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, serializer.interface());
            var state = try wb.part.createState(a, &registry);
            defer state.deinit(a);
            try std.testing.expectEqual(1, state.groups.len);
            try std.testing.expectEqualSlices(@TypeOf(main.group.id), &.{main.group.id}, state.most_recent_active_groups);
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            wb.preparePresentation();
            try wb.ui_window.render(&out.writer, .{});
            try std.testing.expectEqual(@as(usize, 0), modal.chromeHeight());
            try std.testing.expect(modal.rect.x.snap() > 0 and modal.rect.y.snap() > 0);
            try std.testing.expect(modal.rect.right().snap() < wb.cols and modal.rect.bottom().snap() < wb.rows);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "Commonly Used") != null);
            try wb.commands.execute("workbench.action.openSettings");
            try std.testing.expectEqual(modal, wb.activePane().?);
            try std.testing.expectEqual(@as(usize, 1), modal.tabs.items.len);
            try wb.commands.execute("workbench.action.closeActiveEditor");
            try std.testing.expectEqual(main, wb.activePane().?);
            try std.testing.expectEqual(file, wb.activeTab().?);
            try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
            try std.testing.expect(wb.focus == .editor);
        }

        test "Workbench: Settings modal keeps background opens in the main group and closes on foreground open" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, std.testing.io, &tmp, "behind.txt", "background");
            defer a.free(path);
            const window = try TestWindow.init(a, std.testing.io, &.{}, 120, 36);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{});
            const main = wb.activePane().?;
            try wb.commands.execute("workbench.action.openSettings");
            const settings = wb.activeTab().?;
            try wb.openPathWithOptions(path, .{ .preserve_focus = true });
            try std.testing.expectEqual(settings, wb.activeTab().?);
            try std.testing.expectEqualStrings(path, main.activeTab().?.editor.path);
            try wb.openPath(path);
            try std.testing.expect(wb.part.modal.view == null);
            try std.testing.expectEqual(main, wb.activePane().?);
        }

        test "Workbench: Settings modal only shows tabs for multiple editors in all mode" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, std.testing.io, &tmp, "settings.json", "{\"workbench.editor.useModal\":\"all\"}");
            defer a.free(path);
            const window = try TestWindow.init(a, std.testing.io, &.{}, 120, 36);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{path});
            try wb.commands.execute("workbench.action.openSettings");
            const modal = wb.part.modal.view orelse return error.MissingModal;
            try std.testing.expect(!modal.tabs_visible);
            try wb.commands.execute("workbench.action.openSettingsJson");
            try std.testing.expectEqual(modal, wb.activePane().?);
            try std.testing.expect(modal.tabs_visible);
            try wb.setUserConfigurationValue("workbench.editor.useModal", .{ .string = "some" });
            try std.testing.expect(!modal.tabs_visible);
            try wb.setUserConfigurationValue("workbench.editor.useModal", .{ .string = "all" });
            try std.testing.expect(modal.tabs_visible);
            try wb.commands.execute("workbench.action.closeActiveEditor");
            try std.testing.expect(!modal.tabs_visible);
            try wb.commands.execute("workbench.action.closeModalEditor");
            try std.testing.expect(wb.part.modal.view == null);
        }

        test "Workbench: Settings modal transfers its editor to the main group" {
            const a = std.testing.allocator;
            const window = try TestWindow.init(a, std.testing.io, &.{}, 130, 36);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{});
            const main = wb.activePane().?;
            try wb.commands.execute("workbench.action.openSettings");
            const settings = wb.activeTab().?;
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            wb.preparePresentation();
            try wb.ui_window.render(&out.writer, .{});
            try wb.commands.execute("workbench.action.moveModalEditorToMain");
            try std.testing.expect(wb.part.modal.view == null);
            try std.testing.expectEqual(settings, main.activeTab().?);
            wb.preparePresentation();
            try wb.ui_window.render(&out.writer, .{});
            try std.testing.expect(main.tabs_visible);
        }
    };
}
