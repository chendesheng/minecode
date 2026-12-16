// Workbench integration coverage for the Helix `gw` word-hints overlay and the
// `F4` focus-hints contribution. Instantiated from `src/tui_tests.zig` with the
// terminal workbench host so `src/vs/` does not import `src/tui/`.
const std = @import("std");
const ui = @import("ui");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const HelixRuntime = @import("../../../../../../extensions/helix/src/helixRuntime.zig").HelixRuntime;
const multi_diff = @import("../../../multiDiffEditor/browser/multiDiffEditor.zig");

pub fn Tests(comptime terminal: type, comptime createView: anytype) type {
    const TestWindow = @import("../../../../test/browser/workbenchTestServices.zig").TestWindow(
        terminal.TerminalWorkbench,
        createView,
    );

    const Helpers = struct {
        fn finishSettings(workbench: anytype) !void {
            const service = workbench.configuration orelse return error.ConfigurationUnavailable;
            for (0..5000) |_| {
                if (service.update_group.token.load(.acquire) == null) return;
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            return error.ConfigurationUpdateTimedOut;
        }
    };

    return struct {
        test "Helix gw and F4 hint keyboard dispatch" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var content: std.ArrayList(u8) = .empty;
            defer content.deinit(allocator);
            try content.appendSlice(allocator, "héllo 世界\n");
            var line_buffer: [64]u8 = undefined;
            for (0..120) |line| {
                const text = try std.fmt.bufPrint(&line_buffer, "line {d} alpha beta\n", .{line});
                try content.appendSlice(allocator, text);
            }
            try tmp.dir.writeFile(io, .{ .sub_path = "hints.txt", .data = content.items });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "hints.txt", &path_buffer);
            const path = path_buffer[0..path_len];
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_len = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            const settings_path = settings_buffer[0..settings_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 30);
            defer workbench_window.deinit();
            const workbench = workbench_window.workbench;
            try workbench.setUserSettingsPaths(&.{settings_path});
            workbench.focusEditor();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try terminal.renderFrame(workbench, &out.writer);

            const runtime = try HelixRuntime.init(allocator, workbench.builtin_host);
            defer runtime.deinit();
            try workbench.commands.execute("helix.enable");
            defer Helpers.finishSettings(workbench) catch {};
            try std.testing.expect(runtime.isEnabled());
            try std.testing.expect(runtime.host != null);

            var g = ui.KeyEvent{ .key = .{ .char = 'g' } };
            var w = ui.KeyEvent{ .key = .{ .char = 'w' } };
            try std.testing.expect(runtime.host.?.dispatchKey(&g));
            try std.testing.expect(runtime.host.?.dispatchKey(&w));

            const overlay = &(workbench.focus_hints.?.overlay orelse return error.TestUnexpectedResult);
            try std.testing.expect(overlay.active);
            try std.testing.expect(overlay.level.len >= 2);
            var tab = ui.KeyEvent{ .key = .tab };
            try std.testing.expect(workbench.dispatchFocusedDomKey(&tab));
            try std.testing.expect(!overlay.active);

            g = .{ .key = .{ .char = 'g' } };
            w = .{ .key = .{ .char = 'w' } };
            try std.testing.expect(runtime.host.?.dispatchKey(&g));
            try std.testing.expect(runtime.host.?.dispatchKey(&w));
            try std.testing.expect(overlay.active);
            var word = overlay.level[0];
            for (overlay.level[1..]) |candidate| {
                if (candidate.rect.floatY() > word.rect.floatY() or
                    (candidate.rect.floatY() == word.rect.floatY() and candidate.rect.floatX() > word.rect.floatX()))
                {
                    word = candidate;
                }
            }
            try std.testing.expectEqual(@as(u8, 2), word.label_len);
            const target_line = word.action.word.getStartPosition().lineNumber;
            const before_top = workbench.activeTab().?.editor.topViewLine();
            var first_label_buffer = [1]u8{word.label[0]};
            var first_key = ui.KeyEvent{ .key = .{ .text = first_label_buffer[0..] } };
            try std.testing.expect(workbench.dispatchFocusedDomKey(&first_key));
            try std.testing.expectEqual(@as(u8, 1), word.matched_len);
            var second_label_buffer = [1]u8{word.label[1]};
            var second_key = ui.KeyEvent{ .key = .{ .text = second_label_buffer[0..] } };
            try std.testing.expect(workbench.dispatchFocusedDomKey(&second_key));
            const action = workbench.takeHintAction() orelse return error.TestUnexpectedResult;
            try std.testing.expect(std.meta.activeTag(action) == .word);
            try workbench.applyHintAction(action, null);
            const selection = workbench.activeTab().?.editor.getSelection();
            try std.testing.expectEqual(target_line, selection.startLineNumber);
            try std.testing.expect(workbench.activeTab().?.editor.topViewLine() != before_top);

            var f4 = ui.KeyEvent{ .key = .f4 };
            try std.testing.expect(try workbench.handleFocusHintsShortcut(&f4));
            try std.testing.expect(overlay.active);
            try std.testing.expectEqual(overlay.root.?, workbench.ui_window.document().focusedElement().?);
            tab = .{ .key = .tab };
            try std.testing.expect(workbench.dispatchFocusedDomKey(&tab));
            try std.testing.expect(!overlay.active);
            try std.testing.expect(workbench.ui_window.document().focusedElement() != null);
        }

        test "diffEditorWidget: F4 clicks the unchanged fold glyph instead of the containing multi-diff pane" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.init(a, io, &.{}, 180, 38);
            defer window.deinit();
            const wb = window.workbench;
            try wb.layout_api.toggleZenMode();
            const same = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n";
            const left = try std.Uri.parse("test:/before.txt");
            const right = try std.Uri.parse("test:/after.txt");
            var before = try wb.text_model_api.createModelFromText(left, "before.txt", same ++ "before\n", null, true);
            defer before.dispose();
            var after = try wb.text_model_api.createModelFromText(right, "after.txt", same ++ "after\n", null, true);
            defer after.dispose();
            try wb.editor_api.openMultiDiffResources(.{
                .multiDiffSource = try std.Uri.parse("multi-diff-editor:hints"),
                .resources = &.{.{ .original = left, .modified = right }},
            });
            for (0..6000) |_| {
                if (wb.activeTab()) |tab| if (multi_diff.fromTab(tab)) |multi| {
                    if (!multi.widget.getViewModel().?.isLoading()) break;
                };
                _ = try wb.window_events.dispatchChecked(time_compat.milliTimestamp(io));
                try io.sleep(.fromMilliseconds(1), .awake);
            } else return error.MultiDiffTimeout;
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try terminal.renderFrame(wb, &out.writer);
            const multi = multi_diff.fromTab(wb.activeTab().?).?;
            try multi.widget.setVariant(.noCards);
            try terminal.renderFrame(wb, &out.writer);
            const control = multi.widget.activeControl() orelse return error.ExpectedDiffControl;
            try std.testing.expect(!control.original_editor.isModelLineVisible(1));
            for ([_]bool{ false, true }) |modified| {
                try control.showAllUnchangedRegions();
                const now = time_compat.milliTimestamp(io);
                while (wb.window_events.nextTimeout(now, 1) == 0) _ = try wb.window_events.dispatchChecked(now);
                try terminal.renderFrame(wb, &out.writer);
                const grid = wb.ui_window.grid();
                try std.testing.expect(try wb.handleFocusHintsShortcut(&.{ .key = .f4 }));
                const overlay = &wb.focus_hints.?.overlay.?;
                const label = for (overlay.level) |hint| {
                    const x = hint.rect.x.snap();
                    const y = hint.rect.y.snap();
                    if ((x >= wb.cols / 2) != modified or hint.rect.w.snap() != 1 or hint.rect.h.snap() != 1) continue;
                    if (grid.cluster[grid.index(x, y)] == '▾') break hint.label;
                } else return error.MissingFoldGlyphHint;
                for (label) |ch| {
                    var key = ui.KeyEvent{ .key = .{ .char = ch } };
                    try std.testing.expect(wb.dispatchFocusedDomKey(&key));
                }
                try wb.applyHintAction(wb.takeHintAction() orelse return error.ExpectedHintClick, .{ .context = wb, .dispatch = struct {
                    fn click(context: *anyopaque, x: usize, y: usize) !void {
                        const workbench: *terminal.TerminalWorkbench = @ptrCast(@alignCast(context));
                        inline for (.{ .down, .up }) |kind| {
                            var target = terminal.editorMouseEvent(workbench, .{ .kind = kind, .button = .left, .x = x, .y = y }) orelse return error.ExpectedEditorTarget;
                            _ = try target.tab.handleDiffMouse(&target.event);
                        }
                    }
                }.click });
                try std.testing.expect(control.view_model.unchangedRegions()[0].getHiddenModifiedRange().length() > 0);
            }
        }
    };
}
