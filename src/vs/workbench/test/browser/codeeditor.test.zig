// Port of the `RangeHighlightDecorations` cases in
// `src/vs/workbench/test/browser/codeeditor.test.ts`, adapted to the terminal
// host callback instead of a browser editor service.

const std = @import("std");
const codeeditor = @import("../../browser/codeeditor.zig");
const Range = @import("../../../editor/common/core/range.zig").Range;

const State = struct {
    active: []const u8 = "/active.zig",
    range: ?Range = null,
    removals: usize = 0,

    fn activeResource(context: *anyopaque) ?[]const u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.active;
    }

    fn setRange(context: *anyopaque, range: ?Range) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.range = range;
    }

    fn removed(_: void, context: *@This()) !void {
        context.removals += 1;
    }
};

test "rangeHighlight: inactive resource does not clear a previous highlight" {
    var state = State{};
    var highlights = codeeditor.RangeHighlightDecorations.init(std.testing.allocator, .{
        .context = &state,
        .active_resource = State.activeResource,
        .set_range_highlight = State.setRange,
    });
    defer highlights.deinit();
    _ = try highlights.on_highlight_removed.listen(&state, State.removed);

    const range = Range.init(1, 1, 1, 4);
    highlights.highlightRange("/active.zig", range);
    try std.testing.expect(Range.equalsRange(state.range.?, range));

    highlights.highlightRange("/other.zig", Range.init(2, 1, 2, 2));
    try std.testing.expect(Range.equalsRange(state.range.?, range));
    try std.testing.expectEqual(@as(usize, 0), state.removals);

    state.active = "/other.zig";
    highlights.onActiveEditorChanged();
    try std.testing.expect(state.range == null);
    try std.testing.expectEqual(@as(usize, 1), state.removals);
}

const RegisteredFind = @import("../../../editor/contrib/find/browser/findController.zig").FindController;
const ui = @import("ui");
const time_compat = @import("../../../base/common/timeCompat.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const waitForContributions = TestWindow.waitForContributions;
    const finishConfigurationUpdates = native.finishConfigurationUpdates;
    return struct {
        test "line actions resolve the active code editor when focus leaves it and honor read-only state" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "line-actions.txt", "one");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 16);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const tab = workbench.activeTab().?;
            _ = tab.view.setFocused(false);
            try std.testing.expect(workbench.code_editor_api.getFocusedCodeEditor() == null);
            try std.testing.expectEqual(tab.editor.interface(), workbench.code_editor_api.getActiveCodeEditor().?);
            try workbench.commands.execute("editor.action.copyLinesDownAction");
            var value = try tab.editor.model.getValue(null, false);
            defer value.deinit();
            try std.testing.expectEqualStrings("one\none", value.items);
            try workbench.commands.execute("editor.action.insertFinalNewLine");
            try std.testing.expectEqual(@as(usize, 3), tab.editor.model.getLineCount());
            tab.editor.setReadOnly(true);
            try workbench.commands.execute("editor.action.copyLinesDownAction");
            try workbench.commands.execute("editor.action.indentLines");
            try std.testing.expectEqual(@as(usize, 3), tab.editor.model.getLineCount());
            var read_only_value = try tab.editor.model.getValue(null, false);
            defer read_only_value.deinit();
            try std.testing.expectEqualStrings("one\none\n", read_only_value.items);
            try workbench.commands.execute("expandLineSelection");
            try std.testing.expect(!tab.editor.modelSelection().isEmpty());
        }

        test "Editor: actions resolve the same mounted contribution through getContribution" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "contributions.txt", "alpha beta alpha\n");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            const Find = @import("../../../editor/contrib/find/browser/findController.zig").FindController;
            const Sticky = @import("../../../editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController;
            const Words = @import("../../../editor/contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution;
            const Hover = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            const Suggest = @import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;
            try std.testing.expectEqual(tab.view, tab.editor.getInstantiatedContribution(Find).?.mounted_view.?);
            try std.testing.expect(tab.editor.getInstantiatedContribution(Sticky) == null);
            try std.testing.expect(tab.editor.getInstantiatedContribution(Hover) == null);
            try std.testing.expect(tab.editor.getInstantiatedContribution(Suggest) == null);
            const sticky = tab.editor.getContribution(Sticky).?;
            try std.testing.expectEqual(tab.view, sticky.mounted_view.?);
            try std.testing.expectEqual(tab.view, tab.editor.getInstantiatedContribution(Words).?.mounted_view.?);
            const hover = tab.editor.getContribution(Hover).?;
            try std.testing.expectEqual(tab.view, hover.mounted.?.view);
            try std.testing.expect(tab.editor.getInstantiatedContribution(Suggest) == null);
            const Toolbar = @import("../../../editor/contrib/floatingMenu/browser/floatingMenu.zig").FloatingEditorToolbar;
            const menu_id = @import("../../../platform/actions/common/actions.zig").menu_ids.EditorContent;
            const toolbar = tab.editor.getContribution(Toolbar).?;
            try std.testing.expect(!toolbar.widget.overlay.visible);
            {
                const item = try wb.commands.menus.appendMenuItemTracked(menu_id, .{ .command = .{ .id = "actions.find", .title = "Find" }, .group = "navigation" });
                defer item.dispose();
                try std.testing.expect(toolbar.widget.overlay.visible);
                try std.testing.expectEqual(1, toolbar.widget.count);
                try std.testing.expectEqual(tab.view, toolbar.widget.overlay.attached.?);
            }
            try std.testing.expect(!toolbar.widget.overlay.visible);
            try wb.commands.execute("editor.action.showOrFocusStandaloneColorPicker");
            try std.testing.expect(tab.editor.standalone_color_picker_visible);
            try wb.commands.execute("editor.action.showOrFocusStandaloneColorPicker");
            try std.testing.expect(tab.editor.standalone_color_picker_focused);
            try wb.commands.execute("editor.action.hideColorPicker");
            try std.testing.expect(!tab.editor.standalone_color_picker_visible);
            var key: ui.KeyEvent = .{ .key = .right };
            try tab.handleEditorKey(&key, time_compat.milliTimestamp(std.testing.io), null);
            try std.testing.expectEqual(tab.view, tab.editor.getInstantiatedContribution(Suggest).?.mounted_view.?);
            try wb.commands.execute("actions.find");
            try std.testing.expect(tab.editor.getContribution(RegisteredFind).?.state.is_revealed);
        }

        test "Workbench: View: Toggle Word Wrap command, Alt+Z keybinding, split and diff sync" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const long_line = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyz";
            const path = try seedFile(allocator, io, &tmp, "wrap.txt", long_line);
            defer allocator.free(path);

            const window = try TestWindow.init(allocator, io, &.{}, 40, 12);
            defer window.deinit();
            const wb = window.workbench;
            const keys = wb.context_keys.interface();

            // Reach LifecyclePhase.Restored so WorkbenchPhase.after_restored starts EditorWordWrapContextKeyTracker.
            const Clock = struct {
                ms: i64 = 0,
                fn now(context: *anyopaque) i64 {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    return self.ms;
                }
            };
            var clock = Clock{};
            var restore_timer = @import("../../../base/common/async.zig").WindowTimer{ .clock = .{ .context = &clock, .now = Clock.now } };
            try wb.core.provideRestoreState(&restore_timer, null);
            try waitForContributions(wb);

            // Without an editor, View: Toggle Word Wrap is hidden from the palette and context keys are false.
            try std.testing.expect(!keys.getContextKeyValue("canToggleWordWrap").boolean);
            try std.testing.expect(!keys.getContextKeyValue("editorWordWrap").boolean);

            try wb.openPath(path);
            const tab = wb.activeTab().?;
            try std.testing.expect(tab.editor.viewLineCount() > 1);
            try std.testing.expect(keys.getContextKeyValue("canToggleWordWrap").boolean);
            try std.testing.expect(keys.getContextKeyValue("editorWordWrap").boolean);

            // Command Palette exposes "View: Toggle Word Wrap".
            const picks = try wb.commands.source().get_picks(wb.commands.source().context, allocator);
            defer allocator.free(picks);
            var found = false;
            for (picks) |pick| {
                if (std.mem.eql(u8, pick.command_id, "editor.action.toggleWordWrap")) {
                    try std.testing.expectEqualStrings("View: Toggle Word Wrap", pick.label);
                    found = true;
                }
            }
            try std.testing.expect(found);

            // Executing the command toggles wrapping off immediately and updates context keys before render.
            try wb.commands.execute("editor.action.toggleWordWrap");
            try std.testing.expectEqual(@as(usize, 1), tab.editor.viewLineCount());
            try std.testing.expect(keys.getContextKeyValue("canToggleWordWrap").boolean);
            try std.testing.expect(!keys.getContextKeyValue("editorWordWrap").boolean);

            // Pressing Alt+Z toggles wrapping back on.
            const alt_z = ui.KeyEvent{ .key = .{ .char = 'z' }, .mods = .{ .alt = true } };
            const global = try wb.window_keybindings.get();
            try std.testing.expect(global.dispatch(alt_z));
            try std.testing.expect(tab.editor.viewLineCount() > 1);
            try std.testing.expect(keys.getContextKeyValue("editorWordWrap").boolean);

            // Split editor shares the model's transient word wrap toggle.
            try wb.commands.execute("workbench.action.splitEditorRight");
            const right_tab = wb.activeTab().?;
            try std.testing.expect(right_tab.editor != tab.editor);
            try wb.commands.execute("editor.action.toggleWordWrap");
            try std.testing.expectEqual(@as(usize, 1), right_tab.editor.viewLineCount());
            try std.testing.expectEqual(@as(usize, 1), tab.editor.viewLineCount());

            // Side-by-side diff editor syncs word wrap toggle across original and modified panes.
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, long_line, long_line, "Original", "Modified");
            const diff_tab = wb.activeTab().?;
            const diff_widget = diff_tab.diff.?.widget;
            diff_widget.layout(100, 12);
            try std.testing.expect(diff_widget.sideBySide());
            try std.testing.expect(diff_widget.original_editor.viewLineCount() > 1);
            try std.testing.expect(diff_widget.modified_editor.viewLineCount() > 1);

            try wb.commands.execute("editor.action.toggleWordWrap");
            try std.testing.expectEqual(@as(usize, 1), diff_widget.original_editor.viewLineCount());
            try std.testing.expectEqual(@as(usize, 1), diff_widget.modified_editor.viewLineCount());
        }

        test "Missing commands: core editing, comment and folding dispatch through the registry" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "commands.zig", "fn first() {\n    const a = 1;\n}\nfn second() {\n    const b = 2;\n}\n");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const editor = wb.activeTab().?.editor;
            try wb.commands.execute("editor.action.selectAll");
            try std.testing.expect(!editor.getSelection().isEmpty());
            try wb.commands.execute("cancelSelection");
            try std.testing.expect(editor.getSelection().isEmpty());
            try editor.setCursorPosition(.{ .lineNumber = 2, .column = 5 });
            try wb.commands.execute("editor.action.addCommentLine");
            const commented = try editor.model.getLineContent(2);
            defer commented.deinit();
            try std.testing.expectEqualStrings("    // const a = 1;", commented.items);
            try wb.commands.execute("editor.action.removeCommentLine");
            const original = try editor.model.getLineContent(2);
            defer original.deinit();
            try std.testing.expectEqualStrings("    const a = 1;", original.items);
            try wb.commands.execute("undo");
            const undone = try editor.model.getLineContent(2);
            defer undone.deinit();
            try std.testing.expectEqualStrings(commented.items, undone.items);
            try wb.commands.execute("redo");
            try wb.commands.execute("cursorEnd");
            try std.testing.expectEqual(editor.model.getLineMaxColumn(2), editor.modelCursorPosition().column);

            try wb.commands.execute("editor.gotoParentFold");
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
            const host = wb.commands.commandHost();
            const empty = try std.json.parseFromSlice(std.json.Value, allocator, "[{\"selectionLines\":[]}]", .{});
            defer empty.deinit();
            try host.execute(host.context, .{ .id = "editor.fold", .arguments = empty.value });
            try std.testing.expect(editor.isModelLineVisible(2));
            const selected = try std.json.parseFromSlice(std.json.Value, allocator, "[{\"selectionLines\":[3],\"levels\":1}]", .{});
            defer selected.deinit();
            try host.execute(host.context, .{ .id = "editor.fold", .arguments = selected.value });
            try std.testing.expect(editor.isModelLineVisible(2));
            try std.testing.expect(!editor.isModelLineVisible(5));
            try host.execute(host.context, .{ .id = "editor.unfold", .arguments = selected.value });
            try std.testing.expect(editor.isModelLineVisible(5));
            try wb.commands.execute("editor.foldLevel1");
            try std.testing.expect(editor.isModelLineVisible(2));
            try std.testing.expect(!editor.isModelLineVisible(5));
            try wb.commands.execute("editor.unfoldAll");
            try wb.commands.execute("editor.gotoNextFold");
            try std.testing.expectEqual(@as(usize, 4), editor.modelCursorPosition().lineNumber);
            try wb.commands.execute("editor.toggleFoldRecursively");
            try std.testing.expect(!editor.isModelLineVisible(5));
            try wb.commands.execute("editor.toggleFoldRecursively");
            try std.testing.expect(editor.isModelLineVisible(5));
        }

        test "Missing commands: render whitespace and control characters update the editor options" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "whitespace.txt", "a  b  \n");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            const options = &wb.activeTab().?.view.terminal_view_host.options;
            const Mode = @import("../../../editor/common/config/editorOptions.zig").RenderWhitespace;
            for ([_]Mode{ .none, .boundary, .selection, .trailing, .all }) |mode| {
                const id = try std.fmt.allocPrint(allocator, "editor.action.renderWhitespace.{s}", .{@tagName(mode)});
                defer allocator.free(id);
                try wb.commands.execute(id);
                try finishConfigurationUpdates(wb);
                try std.testing.expectEqual(mode, options.get(.renderWhitespace));
            }
            try wb.commands.execute("editor.action.toggleRenderWhitespace");
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqual(Mode.none, options.get(.renderWhitespace));
            try wb.commands.execute("editor.action.toggleRenderWhitespace");
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqual(Mode.all, options.get(.renderWhitespace));
            try std.testing.expect(options.get(.renderControlCharacters));
            try wb.commands.execute("editor.action.toggleRenderControlCharacter");
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!options.get(.renderControlCharacters));
        }
    };
}
