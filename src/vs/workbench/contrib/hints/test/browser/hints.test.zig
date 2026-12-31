// Workbench integration coverage for the Helix `gw` word-hints overlay and the
// `F4` focus-hints contribution. Instantiated from `src/tui_tests.zig` with the
// terminal workbench host so `src/vs/` does not import `src/tui/`.
const std = @import("std");
const ui = @import("ui");
const seedFile = @import("../../../../test/browser/workbenchTestServices.zig").seedFile;
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const HelixRuntime = @import("../../../../../../extensions/helix/src/helixRuntime.zig").HelixRuntime;
const multi_diff = @import("../../../multiDiffEditor/browser/multiDiffEditor.zig");

pub fn Tests(comptime terminal: type, comptime createView: anytype) type {
    const TestWindow = @import("../../../../test/browser/workbenchTestServices.zig").TestWindow(
        terminal.TerminalWorkbench,
        createView,
    );

    const Helpers = struct {
        fn expectMixed(overlay: anytype) !void {
            var words: usize = 0;
            var controls: usize = 0;
            for (overlay.level) |node| switch (node.action) {
                .word => words += 1,
                .dom, .click => controls += 1,
                else => {},
            };
            try std.testing.expect(words > 0);
            try std.testing.expect(controls > 0);
        }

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

            var g = ui.KeyEvent{ .key = .{ .char = 'g' } };
            var w = ui.KeyEvent{ .key = .{ .char = 'w' } };
            try std.testing.expect(workbench.builtin_host.dispatchKey(&g));
            try std.testing.expect(workbench.builtin_host.dispatchKey(&w));

            const overlay = &(workbench.focus_hints.?.overlay orelse return error.TestUnexpectedResult);
            try std.testing.expect(overlay.active);
            try Helpers.expectMixed(overlay);
            var tab = ui.KeyEvent{ .key = .tab };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &tab, null));
            try std.testing.expect(!overlay.active);

            g = .{ .key = .{ .char = 'g' } };
            w = .{ .key = .{ .char = 'w' } };
            try std.testing.expect(workbench.builtin_host.dispatchKey(&g));
            try std.testing.expect(workbench.builtin_host.dispatchKey(&w));
            try std.testing.expect(overlay.active);
            var word = for (overlay.level) |hint| {
                if (hint.action == .word) break hint;
            } else return error.MissingWordHint;
            for (overlay.level) |candidate| {
                if (candidate.action != .word) continue;
                if (candidate.rect.floatY() > word.rect.floatY() or
                    (candidate.rect.floatY() == word.rect.floatY() and candidate.rect.floatX() > word.rect.floatX()))
                {
                    word = candidate;
                }
            }
            try std.testing.expectEqual(@as(u8, 2), word.label_len);
            const target_line = word.action.word.range.getStartPosition().lineNumber;
            const before_top = workbench.activeTab().?.editor.topViewLine();
            var first_label_buffer = [1]u8{word.label[0]};
            var first_key = ui.KeyEvent{ .key = .{ .text = first_label_buffer[0..] } };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &first_key, null));
            try std.testing.expectEqual(@as(u8, 1), word.matched_len);
            var second_label_buffer = [1]u8{word.label[1]};
            var second_key = ui.KeyEvent{ .key = .{ .text = second_label_buffer[0..] } };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &second_key, null));
            try std.testing.expect(!overlay.active);
            const selection = workbench.activeTab().?.editor.getSelection();
            try std.testing.expectEqual(target_line, selection.startLineNumber);
            try std.testing.expect(workbench.activeTab().?.editor.topViewLine() != before_top);

            var f4 = ui.KeyEvent{ .key = .f4 };
            _ = try workbench.window_keybindings.get();
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &f4, null));
            try std.testing.expect(overlay.active);
            try std.testing.expectEqual(overlay.root.?, workbench.ui_window.document().focusedElement().?);
            tab = .{ .key = .tab };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &tab, null));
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
                // A click in the gap between view lines must reach the
                // mounted zone button, even inside a virtualized diff.
                try terminal.renderFrame(wb, &out.writer);
                const folded = wb.ui_window.grid();
                const label_text = "Show all";
                const point = find: for (0..wb.rows) |row| {
                    const start = if (modified) wb.cols / 2 else 0;
                    const end = if (modified) wb.cols else wb.cols / 2;
                    for (start..end - label_text.len + 1) |col| {
                        for (label_text, 0..) |ch, index| {
                            if (folded.cluster[folded.index(col + index, row)] != ch) break;
                        } else break :find .{ .x = col, .y = row };
                    }
                } else return error.MissingUnfoldButton;
                try TestWindow.dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = point.x, .y = point.y });
                try TestWindow.dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = point.x, .y = point.y });
                try std.testing.expect(control.view_model.unchangedRegions()[0].getHiddenModifiedRange().isEmpty());
                const now = time_compat.milliTimestamp(io);
                while (wb.window_events.nextTimeout(now, 1) == 0) _ = try wb.window_events.dispatchChecked(now);
                try terminal.renderFrame(wb, &out.writer);
                const grid = wb.ui_window.grid();
                _ = try wb.window_keybindings.get();
                var f4 = ui.KeyEvent{ .key = .f4 };
                try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &f4, null));
                const overlay = &wb.focus_hints.?.overlay.?;
                const label = for (overlay.level) |hint| {
                    const x = hint.rect.x.snap();
                    const y = hint.rect.y.snap();
                    if ((x >= wb.cols / 2) != modified or hint.rect.w.snap() != 1 or hint.rect.h.snap() != 1) continue;
                    if (grid.cluster[grid.index(x, y)] == '▾') break hint.label[0..hint.label_len];
                } else return error.MissingFoldGlyphHint;
                for (label) |ch| {
                    var key = ui.KeyEvent{ .key = .{ .char = ch } };
                    try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &key, null));
                }
                try std.testing.expect(!overlay.active);
                try std.testing.expect(control.view_model.unchangedRegions()[0].getHiddenModifiedRange().length() > 0);
            }
        }

        test "Workbench: F4 skips inline deletions and jumps to the labeled word" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.init(a, io, &.{}, 88, 24);
            defer window.deinit();
            const wb = window.workbench;
            const left = try std.Uri.parse("test:/before.txt");
            const right = try std.Uri.parse("test:/after.txt");
            const prefix = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n";
            var before = try wb.text_model_api.createModelFromText(left, "before.txt", prefix ++ "deleted\nremoved\n  target\n", null, true);
            defer before.dispose();
            var after = try wb.text_model_api.createModelFromText(right, "after.txt", prefix ++ "  target\n", null, true);
            defer after.dispose();
            try wb.editor_api.openDiff(.{ .resource = left }, .{ .resource = right });
            for (0..5000) |_| {
                if (!wb.editor_opening.isResolvingDiff()) break;
                _ = try wb.window_events.dispatchChecked(time_compat.milliTimestamp(io));
                try io.sleep(.fromMilliseconds(1), .awake);
            } else return error.DiffTimeout;
            const widget = wb.activeTab().?.diff.?.widget;
            var options = widget.currentOptions();
            options.render_side_by_side = false;
            options.hide_unchanged_regions = true;
            _ = try widget.updateOptions(options);
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try terminal.renderFrame(wb, &out.writer);
            try std.testing.expect(widget.inlineMode());
            try std.testing.expect(!widget.modified_editor.isModelLineVisible(1));
            const grid = wb.ui_window.grid();
            try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .f4 }));
            const overlay = &wb.focus_hints.?.overlay.?;
            var target: ?*const @import("../../browser/focusHints.zig").HintNode = null;
            for (overlay.level) |hint| {
                if (hint.action != .word) continue;
                try std.testing.expect(hint.action.word.view == widget.modified_view);
                if (hint.action.word.range.startLineNumber == 17) target = hint;
            }
            const node = target orelse return error.MissingWordHint;
            for ("target", 0..) |ch, i| {
                try std.testing.expectEqual(ch, grid.cluster[grid.index(node.label_x + i, node.label_y)]);
            }
            for (node.label[0..node.label_len]) |ch| {
                try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = ch } }));
            }
            const cursor = widget.modified_editor.modelCursorPosition();
            try std.testing.expectEqual(17, cursor.lineNumber);
            try std.testing.expectEqual(3, cursor.column);
        }

        test "Workbench: Vim normal gw opens mixed focus hints" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, std.testing.io, &tmp, "vim.txt", "hello world");
            defer a.free(path);
            const window = try TestWindow.init(a, std.testing.io, &.{path}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const vim = try @import("../../../../../../extensions/vim/src/vimRuntime.zig").VimRuntime.init(a, wb.builtin_host);
            defer vim.deinit();
            try vim.enable();
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try terminal.renderFrame(wb, &out.writer);
            for ("gw") |ch| try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = ch } }));
            try std.testing.expect(wb.focus_hints.?.isActive());
            try Helpers.expectMixed(&wb.focus_hints.?.overlay.?);
        }

        test "Workbench: focus hints activate the split that owns the word" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, std.testing.io, &tmp, "split.txt", "hello world");
            defer a.free(path);
            const window = try TestWindow.init(a, std.testing.io, &.{path}, 132, 24);
            defer window.deinit();
            const wb = window.workbench;
            const left = wb.activeTab().?;
            try wb.commands.execute("workbench.action.splitEditorRight");
            const right = wb.activeTab().?;
            try std.testing.expect(right != left);
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try terminal.renderFrame(wb, &out.writer);
            try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .f4 }));
            const overlay = &wb.focus_hints.?.overlay.?;
            var left_word: ?*const @import("../../browser/focusHints.zig").HintNode = null;
            var right_word: ?*const @import("../../browser/focusHints.zig").HintNode = null;
            for (overlay.level) |hint| {
                if (hint.action != .word or hint.action.word.range.startColumn != 7) continue;
                if (hint.action.word.view == left.view) left_word = hint;
                if (hint.action.word.view == right.view) right_word = hint;
            }
            const node = left_word orelse return error.MissingLeftHint;
            try std.testing.expect(node.rect.floatX() < (right_word orelse return error.MissingRightHint).rect.floatX());
            for (node.label[0..node.label_len]) |ch| {
                try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = ch } }));
            }
            try std.testing.expect(wb.activeTab() == left);
            try std.testing.expect(left.view.hasWidgetFocus());
            try std.testing.expectEqual(7, left.editor.modelCursorPosition().column);
            try std.testing.expectEqual(1, right.editor.modelCursorPosition().column);
        }

        test "Workbench: hint overlay starts closed" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "hints-idle.txt", "hello world");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer workbench_window.deinit();
            // Construction stores `undefined` before initializing fields. A missing
            // null initialization leaves allocator poison here on x86_64, and deinit
            // would then tear down an overlay that was never started.
            try std.testing.expect(workbench_window.workbench.focus_hints.?.overlay == null);
        }

        test "Workbench: F4 hint overlay owns DOM focus and Tab exits" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "hints.txt", "hello world");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer workbench_window.deinit();
            const workbench = workbench_window.workbench;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try terminal.renderFrame(workbench, &out.writer);

            _ = try workbench.commands.execute("minecode.action.focusHints");
            try std.testing.expect(workbench.focus_hints.?.overlay != null);
            const overlay = &workbench.focus_hints.?.overlay.?;
            try std.testing.expect(overlay.active);
            const doc = workbench.ui_window.document();
            try std.testing.expectEqual(overlay.root.?, doc.focusedElement().?);
            try terminal.renderFrame(workbench, &out.writer);
            try std.testing.expect(terminal.cursorCell(workbench) == null);

            var tab = ui.KeyEvent{ .key = .tab };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &tab, null));
            try std.testing.expect(!overlay.active);
            try std.testing.expect(doc.focusedElement() != null);
            try std.testing.expect(workbench.activeTab().?.view.hasWidgetFocus());
            try terminal.renderFrame(workbench, &out.writer);
            try std.testing.expect(terminal.cursorCell(workbench) != null);
        }

        test "F4 cancellation restores Activity Bar focus after overlay blur" {
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 120, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try terminal.renderFrame(wb, &out.writer);
            wb.layout_api.focusPart(.activitybar);
            try std.testing.expect(wb.layout_api.hasFocus(.activitybar));
            try wb.commands.execute("minecode.action.focusHints");
            try std.testing.expect(wb.focus_hints.?.isActive());
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
            try std.testing.expect(!wb.focus_hints.?.isActive());
            try std.testing.expect(wb.layout_api.hasFocus(.activitybar));
        }

        test "Workbench: focus hints jump to a word without a modal extension" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "words.txt", "hello world");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer workbench_window.deinit();
            const workbench = workbench_window.workbench;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try terminal.renderFrame(workbench, &out.writer);

            try workbench.commands.execute("minecode.action.focusHints");
            const overlay = &(workbench.focus_hints.?.overlay orelse return error.TestUnexpectedResult);
            try std.testing.expect(overlay.active);
            try std.testing.expect(overlay.level.len > 0);
            const node = for (overlay.level) |hint| {
                if (hint.action == .word and hint.action.word.range.startColumn == 7) break hint;
            } else return error.MissingWordHint;
            try std.testing.expectEqual(@as(u8, 2), node.label_len);
            const hint_pane = workbench.activePane().?;
            const hint_view: *@import("../../../../../editor/standalone/browser/terminalEditorView.zig").View = @ptrCast(@alignCast(hint_pane.activeTab().?.view.context));
            try std.testing.expect(node.rect.floatX() >= hint_pane.rect.floatX() + @as(f64, @floatFromInt(hint_view.editor.gutterWidth())));
            const doc = workbench.ui_window.document();
            var first_label_buffer = [1]u8{node.label[0]};
            var first_key = ui.KeyEvent{ .key = .{ .text = first_label_buffer[0..] } };
            doc.dispatchEvent(&first_key);
            try std.testing.expect(overlay.active);
            try std.testing.expectEqual(@as(u8, 1), node.matched_len);
            var second_label_buffer = [1]u8{node.label[1]};
            var second_key = ui.KeyEvent{ .key = .{ .text = second_label_buffer[0..] } };
            doc.dispatchEvent(&second_key);
            try std.testing.expect(!overlay.active);
            try std.testing.expect(overlay.pending_action == null);
            const pane = workbench.activePane().?;
            const tab = pane.activeTab().?;
            const selection = tab.editor.getSelection();
            try std.testing.expectEqual(@as(usize, 1), selection.startLineNumber);
            try std.testing.expectEqual(@as(usize, 7), selection.startColumn);
            try std.testing.expectEqual(@as(usize, 1), selection.endLineNumber);
            try std.testing.expectEqual(@as(usize, 7), selection.endColumn);
        }

        test "Workbench: focus hints respect shortcut removal and reassignment" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "keybindings.json",
                \\[
                \\  { "key": "f4", "command": "-minecode.action.focusHints" },
                \\  { "key": "shift+f4", "command": "minecode.action.focusHints" }
                \\]
            );
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{}, 80, 20);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.setKeybindingsPaths(&.{path});
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try terminal.renderFrame(workbench, &out.writer);
            try std.testing.expect(!TestWindow.dispatchWindowKey(workbench, &.{ .key = .f4 }));
            try std.testing.expect(!workbench.focus_hints.?.isActive());
            try std.testing.expect(TestWindow.dispatchWindowKey(workbench, &.{ .key = .f4, .mods = .{ .shift = true } }));
            try std.testing.expect(workbench.focus_hints.?.isActive());
            var dismiss = ui.KeyEvent{ .key = .f4 };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &dismiss, null));
            try std.testing.expect(!workbench.focus_hints.?.isActive());
        }

        test "Workbench: F4 gives each breadcrumb item one clickable hint" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "src/example.txt", "hello world");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setWorkspaceFolders(&.{root});
            try wb.openPath(path);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try terminal.renderFrame(wb, &out.writer);

            const control = wb.breadcrumbs.activeControl().?;
            const row = control.dom_row.?.boundingRect();
            const items = control.widget.item_nodes.items;
            try std.testing.expectEqual(2, items.len);
            try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .f4 }));
            const overlay = &wb.focus_hints.?.overlay.?;
            var count: usize = 0;
            for (overlay.level) |hint| {
                if (hint.rect.y.snap() == row.y.snap() and !ui.Rect.intersect(row, hint.rect).isEmpty()) count += 1;
            }
            try std.testing.expectEqual(items.len, count);
            var labels: [2][2]u8 = undefined;
            for (items, &labels) |item, *label| {
                const rect = item.boundingRect();
                label.* = for (overlay.level) |hint| {
                    if (std.meta.eql(rect, hint.rect)) {
                        try std.testing.expectEqual(2, hint.label_len);
                        break hint.label[0..2].*;
                    }
                } else return error.MissingBreadcrumbHint;
            }
            for (labels[1]) |ch| {
                var key = ui.KeyEvent{ .key = .{ .char = ch } };
                try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &key, null));
            }
            try std.testing.expect(!overlay.active);
            try std.testing.expect(wb.breadcrumbs.pickerVisible());
            try std.testing.expectEqual(@as(?usize, 1), control.widget.selected);
        }

        test "Workbench: F4 in Zen Mode omits hidden controls" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "build.zig", "const x = 1;");
            defer a.free(path);
            const settings = try seedFile(a, io, &tmp, "settings.json",
                \\{"zenMode.showTabs":"none","zenMode.centerLayout":false,"zenMode.hideLineNumbers":false}
            );
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{}, 80, 29);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.initSidebar(std.fs.path.dirname(path).?);
            try wb.openPath(path);
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try terminal.renderFrame(wb, &out.writer);
            try wb.layout_api.toggleZenMode();
            try terminal.renderFrame(wb, &out.writer);
            try std.testing.expect(!wb.layout_api.isVisible(.sidebar));
            try std.testing.expect(!wb.layout_api.isVisible(.statusbar));
            const control = wb.breadcrumbs.activeControl().?;
            const row = control.dom_row.?.boundingRect();
            try std.testing.expectEqual(1, control.widget.itemCount());

            // Zen Mode keeps the Explorer and status bar mounted in clipped
            // parts. Neither should place hints over the frame or file name.
            try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .f4 }));
            const overlay = &wb.focus_hints.?.overlay.?;
            var count: usize = 0;
            for (overlay.level) |hint| {
                try std.testing.expect(hint.rect.y.snap() >= row.y.snap());
                if (hint.rect.y.snap() == row.y.snap()) {
                    try std.testing.expectEqual(control.widget.item_nodes.items[0].boundingRect(), hint.rect);
                    count += 1;
                }
            }
            try std.testing.expectEqual(1, count);
        }

        test "Workbench: F4 labels all visible focusable targets at once" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "flat-hints.txt", "hello world");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 26);
            defer workbench_window.deinit();
            const workbench = workbench_window.workbench;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try terminal.renderFrame(workbench, &out.writer);

            _ = try workbench.commands.execute("minecode.action.focusHints");
            const overlay = &(workbench.focus_hints.?.overlay orelse return error.TestUnexpectedResult);
            try std.testing.expect(overlay.active);
            try Helpers.expectMixed(overlay);
            const doc = workbench.ui_window.document();
            for (overlay.level) |node| try std.testing.expectEqual(@as(u8, 2), node.label_len);
            const target = overlay.level[0];
            for (target.label[0..target.label_len]) |label| {
                var label_buffer = [1]u8{label};
                var key = ui.KeyEvent{ .key = .{ .text = label_buffer[0..] } };
                doc.dispatchEvent(&key);
            }
            try std.testing.expect(!overlay.active);
            try std.testing.expect(overlay.pending_action == null);
            workbench.layout_api.focusPart(.editor);
            try std.testing.expectEqual(.editor, workbench.focus);
        }

        test "Workbench: gw word hints handle non-ASCII text" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "unicode-words.txt", "héllo 世界");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer workbench_window.deinit();
            const workbench = workbench_window.workbench;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try terminal.renderFrame(workbench, &out.writer);

            try workbench.commands.execute("minecode.action.focusHints");
            const overlay = &(workbench.focus_hints.?.overlay orelse return error.TestUnexpectedResult);
            try std.testing.expect(overlay.active);
            var words: usize = 0;
            for (overlay.level) |hint| if (hint.action == .word) {
                words += 1;
            };
            try std.testing.expectEqual(@as(usize, 2), words);
            var tab = ui.KeyEvent{ .key = .tab };
            _ = ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &tab, null);
            try std.testing.expect(!overlay.active);
        }

        test "Workbench: Escape, scroll and resize close hints and restore the cursor" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "hint-close.txt", "hello world");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer workbench_window.deinit();
            const workbench = workbench_window.workbench;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try terminal.renderFrame(workbench, &out.writer);

            _ = try workbench.commands.execute("minecode.action.focusHints");
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
            try std.testing.expect(!workbench.focus_hints.?.isActive());
            try std.testing.expect(workbench.ui_window.document().focusedElement() != null);
            try std.testing.expect(workbench.activeTab().?.view.hasWidgetFocus());
            try terminal.renderFrame(workbench, &out.writer);
            try std.testing.expect(terminal.cursorCell(workbench) != null);

            _ = try workbench.commands.execute("minecode.action.focusHints");
            var scroll = ui.MouseEvent{ .kind = .wheel, .x = 5, .y = 4, .delta_y = 1 };
            _ = try workbench.ui_window.dispatchMouseAt(&scroll);
            try std.testing.expect(scroll.default_prevented);
            try std.testing.expect(!workbench.focus_hints.?.isActive());
            try std.testing.expect(workbench.ui_window.document().focusedElement() != null);
            try std.testing.expect(workbench.activeTab().?.view.hasWidgetFocus());
            try terminal.renderFrame(workbench, &out.writer);
            try std.testing.expect(terminal.cursorCell(workbench) != null);

            const listeners = workbench.window_events.window_events.?.listenerCount();
            _ = try workbench.commands.execute("minecode.action.focusHints");
            try std.testing.expect(workbench.focus_hints.?.isActive());
            workbench.window_events.fireWindowEvent(.resize);
            try std.testing.expect(!workbench.focus_hints.?.isActive());
            try std.testing.expect(workbench.activeTab().?.view.hasWidgetFocus());
            try terminal.renderFrame(workbench, &out.writer);
            try std.testing.expect(terminal.cursorCell(workbench) != null);

            try workbench.commands.execute("minecode.action.focusHints");
            try workbench.resize(80, 20);
            try std.testing.expect(workbench.focus_hints.?.isActive());
            try workbench.resize(82, 21);
            try std.testing.expect(!workbench.focus_hints.?.isActive());
            try std.testing.expectEqual(listeners, workbench.window_events.window_events.?.listenerCount());
            try std.testing.expect(workbench.activeTab().?.view.hasWidgetFocus());
            try terminal.renderFrame(workbench, &out.writer);
            try std.testing.expect(terminal.cursorCell(workbench) != null);
        }
    };
}
