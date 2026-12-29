// Terminal workbench integration tests, driven through the host and service APIs.
const ITextModel = @import("../vs/editor/common/model.zig").ITextModel;
const folding_contribution = @import("../vs/editor/contrib/folding/browser/folding.zig").FoldingController;
const expectLine = window_fixture.expectLine;
const TestWindow = window_fixture.TestWindow(@import("../vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("../vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
const DesktopMain = @import("../vs/workbench/electron-browser/desktop.main.zig").DesktopMain;
const createEditorHandle = @import("../vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle;
const git_fixture = @import("gitTestFixture.zig");
const terminal_workbench = @import("../vs/workbench/electron-browser/terminalHost.zig");
const renderFrame = terminal_workbench.renderFrame;
const cursorCell = @import("../vs/workbench/electron-browser/terminalHost.zig").cursorCell;
const shell = @import("../vs/workbench/electron-browser/terminalWorkbench.zig");
const Focus = shell.Focus;
const GroupPane = shell.GroupPane;
const Workbench = shell.TerminalWorkbench;
const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
const theme_colors_mod = @import("../vs/workbench/browser/themeColors.zig");
const terminal_ids = @import("../vs/workbench/contrib/terminal/common/terminal.zig").TerminalCommandId;
const editor_part = @import("../vs/workbench/browser/parts/editor/editorPart.zig");
const sidebar_part_mod = @import("../vs/workbench/browser/parts/sidebar/sidebarPart.zig");
const sash_css = @import("../vs/base/browser/ui/sash/sash_css.zig");
const layout_service_mod = @import("../vs/workbench/services/layout/browser/layoutService.zig");
const workbench_layout = @import("../vs/workbench/browser/layout.zig");
const WorkbenchGrid = workbench_layout.WorkbenchGrid;
const outline_pane_mod = @import("../vs/workbench/contrib/outline/browser/outlinePane.zig");
const abstract_tree_mod = @import("../vs/base/browser/ui/tree/abstractTree.zig");
const OutlinePane = outline_pane_mod.OutlinePane;
const tui_editor_mod = @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = tui_editor_mod.Editor;
const std = @import("std");

const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const editor_css = @import("../vs/editor/browser/editorCss.zig");
const workbench_css = @import("../vs/workbench/browser/workbenchCss.zig");
const editor_factory = @import("../vs/workbench/common/editor/editorFactory.zig");
const outline_mod = @import("../vs/workbench/services/outline/browser/outline.zig");
const OutlineEditor = outline_mod.OutlineEditor;
const markers_common = @import("../vs/workbench/contrib/markers/common/markers.zig");
const PROBLEMS_CONTAINER_ID = markers_common.Markers.MARKERS_CONTAINER_ID;
const TERMINAL_CONTAINER_ID = "terminal";
const panel_part_mod = @import("../vs/workbench/browser/parts/panel/panelPart.zig");
const extensions_enablement = @import("../vs/workbench/services/extensionManagement/browser/extensionEnablementService.zig");
const extensions_service_mod = @import("../vs/workbench/contrib/extensions/browser/extensionsWorkbenchService.zig");
const time_compat = @import("../vs/base/common/timeCompat.zig");
const Range = @import("../vs/editor/common/core/range.zig").Range;
const languages = @import("../vs/editor/common/languages.zig");
const CancellationToken = @import("../vs/base/common/cancellation.zig").CancellationToken;
const ImagePreviewEditorInput = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInput;
const ImagePreviewEditorInputSerializer = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInputSerializer;
const std_uri = @import("../vs/base/common/stdUri.zig");
const Position = @import("../vs/editor/common/core/position.zig").Position;
const terminal_service_mod = @import("../vs/workbench/contrib/terminal/browser/terminalService.zig");
const terminal_view = @import("../vs/workbench/contrib/terminal/browser/terminalRenderer.test.zig");
const TerminalService = terminal_service_mod.TerminalService;
const list_service = @import("../vs/platform/list/browser/listService.zig");
const list_commands = @import("../vs/workbench/browser/actions/listCommands.zig");

const closeQuickAccess = TestWindow.closeQuickAccess;
const frameText = @import("windowTestFixture.zig").frameText;

const WorkspaceWatcher = @import("../vs/workbench/contrib/files/browser/workspaceWatcher.zig").WorkspaceWatcher;

const restoreContributions = TestWindow.restoreContributions;
const eventuallyContributions = TestWindow.eventuallyContributions;

const dispatchWindowKey = TestWindow.dispatchWindowKey;

// A native editor default (such as Home) can still run after the window
// declined the shortcut. Only the listener cancels the keydown.
const dispatchWindowShortcut = @import("windowTestFixture.zig").dispatchWindowShortcut;

const pumpDiffForTests = git_fixture.pumpDiffForTests;

const pumpOpenForTests = TestWindow.pumpOpenForTests;

const test_png_1x1 = window_fixture.test_png_1x1;

fn writeKeybindingsFile(
    tmp: *std.testing.TmpDir,
    io: Io,
    path: []const u8,
    allocator: Allocator,
    contents: []const u8,
) !void {
    _ = path;
    _ = allocator;
    var file = try tmp.dir.createFile(io, "keybindings.json", .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
}

test "Workbench: threaded tokenizer shuts down after tabs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "tokenized.zig", "const value = 1; // comment\n");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.enableAsyncTokenization();
    try std.testing.expect(workbench.textmate_background != null);
}

test "Workbench: native markdown outline, sticky sections and folding" {
    const StickyWidgetState = @import("../vs/editor/contrib/stickyScroll/browser/stickyScrollWidget.zig").StickyScrollWidgetState;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "# Installation\n");
    for (0..8) |index| {
        var line_buf: [64]u8 = undefined;
        try source.appendSlice(allocator, try std.fmt.bufPrint(&line_buf, "installation prose {d}\n", .{index}));
    }
    try source.appendSlice(allocator, "## Requirements\n");
    for (0..8) |index| {
        var line_buf: [64]u8 = undefined;
        try source.appendSlice(allocator, try std.fmt.bufPrint(&line_buf, "requirement prose {d}\n", .{index}));
    }
    try source.appendSlice(allocator, "### Dependencies\n");
    for (0..8) |index| {
        var line_buf: [64]u8 = undefined;
        try source.appendSlice(allocator, try std.fmt.bufPrint(&line_buf, "dependency prose {d}\n", .{index}));
    }
    try source.appendSlice(allocator, "## Configuration\n");
    for (0..8) |index| {
        var line_buf: [64]u8 = undefined;
        try source.appendSlice(allocator, try std.fmt.bufPrint(&line_buf, "configuration prose {d}\n", .{index}));
    }
    try source.appendSlice(allocator, "# Troubleshooting\n");
    for (0..8) |index| {
        var line_buf: [64]u8 = undefined;
        try source.appendSlice(allocator, try std.fmt.bufPrint(&line_buf, "troubleshooting prose {d}\n", .{index}));
    }
    for (0..25) |index| {
        var line_buf: [64]u8 = undefined;
        try source.appendSlice(allocator, try std.fmt.bufPrint(&line_buf, "more troubleshooting prose {d}\n", .{index}));
    }

    const path = try seedFile(allocator, io, &tmp, "guide.md", source.items);
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try eventuallyContributions(workbench);

    const tab = workbench.activeTab().?;
    try tab.ensureControllers();
    try std.testing.expectEqualStrings("markdown", tab.editor.languageId());

    const pane = OutlineEditor{
        .context = tab,
        .control = tab.editor,
        .resource = path,
        .language_id = tab.editor.languageId(),
    };
    const outlines = try workbench.instantiation.invokeFunction(outline_mod.getOutlineService, .{});
    const outline = (try outlines.createOutline(pane, .OutlinePane)).?;
    defer outline.dispose();

    try std.testing.expect(outline.is_empty);

    // Let the initial sticky model finish before Markdown registers its
    // providers. Late activation must replace the indentation fallback.
    const sticky = tab.editor.getContribution(@import("../vs/editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController).?;
    _ = sticky.onTick(std.math.maxInt(i64));
    try std.testing.expect(sticky.getStickyScrollWidgetState() != null);

    try workbench.language_extensions.enable();
    try std.testing.expect(workbench.language_extensions.markdown_extension != null);
    const deadline = time_compat.milliTimestamp(io) + 10000;
    var roots: []const outline_mod.TreeElement = &.{};
    while (time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        if (outline.config.tree_data_source) |data_source| {
            roots = data_source.get_roots(data_source.context);
        }
        if (roots.len > 0 and roots[0].children.len >= 2) break;
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expectEqual(@as(usize, 2), roots.len);
    try std.testing.expectEqualStrings("# Installation", roots[0].label);
    try std.testing.expectEqual(@as(usize, 2), roots[0].children.len);
    try std.testing.expectEqualStrings("## Requirements", roots[0].children[0].label);
    try std.testing.expectEqualStrings("### Dependencies", roots[0].children[0].children[0].label);
    try std.testing.expectEqualStrings("## Configuration", roots[0].children[1].label);
    try std.testing.expectEqualStrings("# Troubleshooting", roots[1].label);

    // Sticky scroll consumes the same document symbols through the real
    // editor contribution: at the Dependencies prose the open section chain is
    // Installation / Requirements / Dependencies.
    _ = tab.editor.setTopViewLine(21);
    _ = sticky.onTick(std.math.maxInt(i64));
    const sticky_deadline = time_compat.milliTimestamp(io) + 10000;
    var state: ?*const StickyWidgetState = null;
    while (time_compat.milliTimestamp(io) < sticky_deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        state = sticky.getStickyScrollWidgetState();
        if (state) |value| {
            if (value.start_line_numbers.len >= 3) break;
        }
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(state != null);
    try std.testing.expect(state.?.start_line_numbers.len >= 3);
    try std.testing.expectEqualSlices(usize, &.{ 1, 10, 19 }, state.?.start_line_numbers[0..3]);

    // The rendered sticky rows, not only the widget state, contain the
    // Markdown headings that have scrolled off the viewport.
    var frame_out: std.Io.Writer.Allocating = .init(allocator);
    defer frame_out.deinit();
    try renderFrame(workbench, &frame_out.writer);
    const painted = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(painted);
    try std.testing.expect(std.mem.indexOf(u8, painted, "# Installation") != null);
    try std.testing.expect(std.mem.indexOf(u8, painted, "## Requirements") != null);
    try std.testing.expect(std.mem.indexOf(u8, painted, "### Dependencies") != null);

    // Moving into Configuration drops the finished Requirements/Dependencies
    // sections but keeps the enclosing Installation section.
    _ = tab.editor.setTopViewLine(31);
    _ = sticky.onTick(std.math.maxInt(i64));
    const configuration_deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < configuration_deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        state = sticky.getStickyScrollWidgetState();
        if (state) |value| {
            if (value.start_line_numbers.len == 2 and value.start_line_numbers[0] == 1 and value.start_line_numbers[1] == 28) break;
        }
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(state != null);
    try std.testing.expectEqualSlices(usize, &.{ 1, 28 }, state.?.start_line_numbers);

    // The next top-level section replaces Installation once it begins.
    _ = tab.editor.setTopViewLine(40);
    _ = sticky.onTick(std.math.maxInt(i64));
    const troubleshooting_deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < troubleshooting_deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        state = sticky.getStickyScrollWidgetState();
        if (state) |value| {
            if (value.start_line_numbers.len == 1 and value.start_line_numbers[0] == 37) break;
        }
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(state != null);
    try std.testing.expectEqualSlices(usize, &.{37}, state.?.start_line_numbers);

    // Folding ranges from the same provider become real editor folding
    // regions (the heading line reports an expanded region).
    _ = try folding_contribution.get(tab.editor).?.state.?.requestSyntax();
    const fold_deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < fold_deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        if (tab.editor.foldStateAtModelLine(1) != .none) break;
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expectEqual(@import("../vs/editor/contrib/folding/browser/folding.zig").FoldState.expanded, tab.editor.foldStateAtModelLine(1));
    try std.testing.expectEqual(@import("../vs/editor/contrib/folding/browser/folding.zig").FoldState.expanded, tab.editor.foldStateAtModelLine(10));

    // Changing a heading level while scrolled inside its section recomputes
    // the symbol hierarchy: Dependencies becomes a sibling of Requirements,
    // so Requirements leaves the sticky chain.
    _ = tab.editor.setTopViewLine(21);
    try tab.editor.applyTextEdits(&.{.{ .range = Range.init(19, 1, 19, 4), .text = "##" }}, &.{});
    _ = tab.editor.setTopViewLine(21);
    _ = sticky.onTick(std.math.maxInt(i64));
    const edit_deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < edit_deadline) {
        _ = sticky.onTick(std.math.maxInt(i64));
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        state = sticky.getStickyScrollWidgetState();
        if (state) |value| {
            if (value.start_line_numbers.len >= 2 and
                value.start_line_numbers[0] == 1 and
                value.start_line_numbers[1] == 19) break;
        }
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(state != null);
    try std.testing.expect(state.?.start_line_numbers.len >= 2);
    try std.testing.expectEqualSlices(usize, &.{ 1, 19 }, state.?.start_line_numbers[0..2]);
    try std.testing.expect(std.mem.indexOfScalar(usize, state.?.start_line_numbers, 10) == null);
}

test "Workbench: opening a new file rebuilds its view once" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "one.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "two.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{path_a}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    try workbench.openPath(path_b);
    const tab = workbench.activeTab().?;
    const view = @import("../vs/editor/standalone/browser/terminalEditorView.zig").View.nativeView(tab.view);
    try std.testing.expectEqual(@as(usize, 0), view.renderCount());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var host = try terminal_workbench.TerminalHostLoop.init(workbench, &out.writer, null, null);
    defer host.deinit();
    try host.render();
    try std.testing.expectEqual(@as(usize, 1), view.renderCount());
    try host.render();
    try std.testing.expectEqual(@as(usize, 1), view.renderCount());
}

test "Workbench: resize repaints the editor when the final grid is unchanged" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "resize.txt", "first line\nResizeSentinel\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
    defer window.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var host = try terminal_workbench.TerminalHostLoop.init(window.workbench, &out.writer, null, null);
    defer host.deinit();
    host.scheduleFrames();
    try host.render();
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ResizeSentinel") != null);

    // Pixel-only changes and coalesced SIGWINCH can leave the grid unchanged.
    // Check the bytes sent to the PTY, since the in-memory grid stays intact
    // even if the host mistakenly erases the physical terminal.
    for ([_]usize{ 80, 62, 62, 80, 80 }) |width| {
        out.clearRetainingCapacity();
        host.resize(.{ .width = width, .height = 24 });
        if (host.failure) |err| return err;
        try std.testing.expect(host.frame_requested);
        try std.testing.expectEqual(@as(usize, 0), out.written().len);
        try host.render();
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "ResizeSentinel") != null);
    }
}

test "Workbench: split copy shares rendered edits after changing focus" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "split_edit.txt", "alpha\nbeta");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const left = workbench.activePane().?;
    _ = try workbench.commands.execute("workbench.action.splitEditorRight");
    const right = workbench.activePane().?;
    try std.testing.expect(right != left);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const NativeView = @import("../vs/editor/standalone/browser/terminalEditorView.zig").View;
    const left_root = NativeView.nativeView(left.activeTab().?.view).root_node.?;
    const right_root = NativeView.nativeView(right.activeTab().?.view).root_node.?;
    try std.testing.expect(left_root != right_root);
    try std.testing.expectEqual(left_root.ownerDocument(), right_root.ownerDocument());
    try std.testing.expectEqual(right_root, right_root.ownerDocument().focusedElement().?);
    try std.testing.expect(right.activeTab().?.editor.hasViewFocus());
    try std.testing.expect(!left.activeTab().?.editor.hasViewFocus());
    // Let sticky scroll complete its initial update before changing focus.
    const inactive = right.activeTab().?;
    _ = inactive.editor.getContribution(@import("../vs/editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController).?.onTick(std.math.maxInt(i64));
    _ = try workbench.commands.execute("workbench.action.focusLeftGroup");
    try std.testing.expectEqual(left, workbench.activePane().?);
    try renderFrame(workbench, &out.writer);

    try std.testing.expectEqual(left_root, right_root.ownerDocument().focusedElement().?);
    try std.testing.expect(left.activeTab().?.editor.hasViewFocus());
    try std.testing.expect(!right.activeTab().?.editor.hasViewFocus());

    const active = workbench.activeTab().?;
    try std.testing.expect(!@import("../vs/editor/standalone/browser/terminalEditorView.zig").View.nativeView(inactive.view).needsRender());
    try active.editor.deleteRight();
    // The input loop refreshes the active view before painting the workbench.
    try active.view.refresh();
    try renderFrame(workbench, &out.writer);

    const grid = workbench.ui_window.grid();
    for ([_]*GroupPane{ left, right }) |pane| {
        const x = pane.rect.x.snap() + pane.activeTab().?.editor.gutterWidth();
        const y = pane.rect.y.snap() + pane.chromeHeight();
        for ("lpha", 0..) |ch, col| {
            try std.testing.expectEqual(@as(u32, ch), grid.cluster[grid.index(x + col, y)]);
        }
        for ("beta", 0..) |ch, col| {
            try std.testing.expectEqual(@as(u32, ch), grid.cluster[grid.index(x + col, y + 1)]);
        }
    }
}

test "Workbench: a split pane copies and flashes with Ctrl+C" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "split_copy.txt", "alpha\nbeta");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const workbench = window.workbench;
    _ = try workbench.commands.execute("workbench.action.splitEditorRight");
    const tab = workbench.activeTab().?;
    const editor = tab.editor;
    workbench.focusEditor();
    try editor.setSelection(.{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 1, .endColumn = 6 });
    var copy = ui.KeyEvent{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    try tab.handleEditorKey(&copy, 0, null);
    try std.testing.expectEqualStrings("alpha", workbench.clipboard_service.text.?);
    try std.testing.expect(editor.range_flash.active());
    try std.testing.expectEqual(@as(usize, 1), editor.flash_ranges.items.len);
}

test "Workbench: editor group focus stays put when wheeling over another pane" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(
        allocator,
        io,
        &tmp,
        "wheel.txt",
        "first\nsecond\nthird\nfourth\nfifth\nsixth\nseventh\neighth\n" ++
            "ninth\ntenth\neleventh\ntwelfth\nthirteenth\nfourteenth\nfifteenth\n",
    );
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const left = workbench.activePane().?;
    try workbench.commands.execute("workbench.action.splitEditorRight");
    const right = workbench.activePane().?;
    const left_tab = left.activeTab().?;
    const right_tab = right.activeTab().?;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(right_tab.view.isFocused());
    const surface = workbench.ui_window;
    try std.testing.expectEqual(surface.document(), @import("../vs/editor/standalone/browser/terminalEditorView.zig").View.nativeView(left_tab.view).root_node.?.ownerDocument());
    try std.testing.expectEqual(surface.document(), @import("../vs/editor/standalone/browser/terminalEditorView.zig").View.nativeView(right_tab.view).root_node.?.ownerDocument());
    try std.testing.expectEqual(left.dom.?.editor_container, left_tab.element.?.parent.?);
    try std.testing.expectEqual(right.dom.?.editor_container, right_tab.element.?.parent.?);
    try std.testing.expect(left.dom.?.split_view.hasClass(workbench_css.splitview.Class.split_view_view));
    try std.testing.expect(@import("../vs/editor/standalone/browser/terminalEditorView.zig").View.nativeView(left_tab.view).root_node.?.hasClass(editor_css.code_editor.Class.monaco_editor));

    const x = left.rect.x.snap() + left_tab.editor.gutterWidth();
    const y = left.rect.y.snap() + left.chromeHeight();
    var wheel = ui.MouseEvent{ .kind = .wheel, .x = x, .y = y, .delta_y = 3 };
    try std.testing.expect(dispatchDomPointer(workbench, &wheel));
    try renderFrame(workbench, &out.writer);

    try std.testing.expectEqual(@as(usize, 4), left_tab.editor.topViewLine());
    try std.testing.expectEqual(@as(usize, 1), right_tab.editor.topViewLine());
    try std.testing.expectEqual(right_tab, workbench.activeTab().?);
    try std.testing.expect(right_tab.view.isFocused());
    try std.testing.expect(!left_tab.view.isFocused());
    const grid = workbench.ui_window.grid();
    try std.testing.expectEqual(@as(u32, 'f'), grid.cluster[grid.index(x, y)]);
    try std.testing.expectEqual(@as(u32, 'o'), grid.cluster[grid.index(x + 1, y)]);
}

test "Workbench: sash drag resizes the split" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "sash_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "sash_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorRight");
    workbench.setCellBorders(true);

    try std.testing.expectEqual(@as(usize, 25), workbench.part.root.kind.split.first.rect.w.snap());
    const boundary = workbench.part.root.kind.split.first.rect.right().snap();

    const down = ui.MouseEvent{ .kind = .down, .x = boundary, .y = 2, .button = .left };
    try dispatchWindowPointer(workbench, down);
    try std.testing.expect(workbench.part.active_sash != null);

    const move = ui.MouseEvent{ .kind = .move, .x = 30, .y = 2, .button = .left };
    try dispatchWindowPointer(workbench, move);
    try std.testing.expectEqual(@as(f64, 0.6), workbench.part.root.kind.split.ratio);
    try std.testing.expectEqual(@as(usize, 30), workbench.part.root.kind.split.first.rect.w.snap());

    const up = ui.MouseEvent{ .kind = .up, .x = 30, .y = 2, .button = .left };
    try dispatchWindowPointer(workbench, up);
    try std.testing.expect(workbench.part.active_sash == null);

    // Blur and resize have no mouseup coordinates. Keep the last width and
    // clear the root listener before any later motion can reach the sash.
    for ([_]bool{ true, false }) |blur| {
        try dispatchWindowPointer(workbench, .{ .kind = .down, .x = 30, .y = 2, .button = .left });
        try std.testing.expect(workbench.part.active_sash != null);
        try workbench.resize(workbench.cols, workbench.rows);
        try std.testing.expect(workbench.part.active_sash != null);
        if (blur) {
            try workbench.host_service.setFocus(false);
            try workbench.host_service.setFocus(true);
        } else {
            try workbench.resize(50, 12);
        }
        try std.testing.expect(workbench.part.active_sash == null);
        try std.testing.expect(workbench.ui_window.document().pointer_capture == null);
        try dispatchWindowPointer(workbench, .{ .kind = .move, .x = 5, .y = 2 });
        try std.testing.expectEqual(@as(f64, 0.6), workbench.part.root.kind.split.ratio);
    }
}

test "Workbench: tabs and editor content resolve pointer shapes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "pointer_shape.txt", "abc");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const pane = workbench.activePane().?;
    const tab = pane.activeTab().?;
    const tab_x = pane.hits.items[0].start;
    const title_y = pane.rect.y.snap();

    var over_tab = ui.MouseEvent{ .kind = .move, .x = tab_x, .y = title_y };
    try std.testing.expect(dispatchDomPointer(workbench, &over_tab));
    try std.testing.expectEqual(ui.Pointer.pointer, workbench.pointerShape());

    var empty_strip = over_tab;
    empty_strip.x = pane.rect.right().snap() - 1;
    try std.testing.expect(dispatchDomPointer(workbench, &empty_strip));
    try std.testing.expectEqual(ui.Pointer.default, workbench.pointerShape());

    const content = ui.MouseEvent{
        .kind = .move,
        .x = pane.rect.x.snap() + tab.editor.gutterWidth() + 1,
        .y = title_y + pane.chromeHeight(),
    };
    try std.testing.expect(dispatchDomPointer(workbench, &content));
    try std.testing.expectEqual(ui.Pointer.text, workbench.pointerShape());
}

test "Workbench: render emits OSC 22 only when the pointer changes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "pointer_render.txt", "abc");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 8);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.setPointerShapes(true);
    try std.testing.expect(workbench.ui_window.pointerShapes());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // The initial default shape adds no bytes to the first frame.
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b]22;") == null);

    out.clearRetainingCapacity();
    workbench.setPointer(.pointer);
    try std.testing.expectEqual(ui.Pointer.pointer, workbench.ui_window.pointer);
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b]22;pointer\x1b\\") != null);

    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b]22;") == null);

    out.clearRetainingCapacity();
    workbench.setPointer(.default);
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b]22;default\x1b\\") != null);
}

const setWideSidebar = @import("windowTestFixture.zig").setWideSidebar;

const waitForSaveCompletion = @import("windowTestFixture.zig").waitForSaveCompletion;

test "Workbench: zen mode keybindings toggle and exit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const ctrl_k = ui.KeyEvent{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_k));
    const z = ui.KeyEvent{ .key = .{ .char = 'z' } };
    try std.testing.expect(dispatchWindowKey(workbench, &z));
    try std.testing.expect(workbench.layout.isZenModeActive());

    const escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(dispatchWindowKey(workbench, &escape));
    try std.testing.expect(dispatchWindowKey(workbench, &escape));
    try std.testing.expect(!workbench.layout.isZenModeActive());
}

test "Workbench: Output mounted link click opens its file and wheel scrolls once" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "output-target.txt", .data = "target" });
    const path = try tmp.dir.realPathFileAlloc(io, "output-target.txt", allocator);
    defer allocator.free(path);

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    for (0..24) |index| {
        var line: [64]u8 = undefined;
        try content.appendSlice(allocator, try std.fmt.bufPrint(&line, "line {d}\n", .{index}));
    }
    const link_line = try std.fmt.allocPrint(allocator, "{s}:1:2: error", .{path});
    defer allocator.free(link_line);
    try content.appendSlice(allocator, link_line);
    try content.append(allocator, '\n');

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 200, 24);
    defer workbench_window.deinit();
    const workbench = workbench_window.workbench;
    _ = try workbench.output_service.registerChannel(.{ .id = "links", .label = "Links" });
    _ = try workbench.output_service.setActiveChannel("links");
    try workbench.output_service.append("links", content.items);
    try std.testing.expect(try workbench.output_service.showChannel("links", false));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const view = workbench.views_api.getActiveViewWithId(@import("../vs/workbench/contrib/output/browser/outputView.zig").OutputViewPane).?;
    try std.testing.expect(view.body.element != null);
    try std.testing.expect(workbench.geometry().panelShown());

    // The host only forwards the wheel event into the mounted view. The view
    // listener owns the one scroll and the host must not add a second.
    const body_bounds = view.body.element.?.boundingRect();
    const wheel = ui.MouseEvent{
        .kind = .wheel,
        .x = body_bounds.x.snap() + 2,
        .y = body_bounds.y.snap() + 2,
        .delta_y = -1,
    };
    try dispatchWindowPointer(workbench, wheel);
    const output_editor = view.output_editor orelse return error.ExpectedOutputEditor;
    const editor_control = output_editor.editor orelse return error.ExpectedOutputEditor;
    try std.testing.expect(editor_control.scrollTop() > 0 or editor_control.topViewLine() > 1);
    try renderFrame(workbench, &out.writer);

    const grid = workbench_window.ui_window.grid();
    var link_row: ?usize = null;
    for (0..grid.rows) |row| {
        const text = try grid.rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "output-target.txt") != null) {
            link_row = row;
            break;
        }
    }
    const y = link_row orelse return error.ExpectedOutputLinkRow;
    const hit = (try workbench_window.ui_window.elementFromPoint(3, y)) orelse return error.ExpectedOutputLinkTarget;
    try std.testing.expect(hit != view.body.element.?);

    var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 3, .y = y };
    _ = try workbench_window.ui_window.dispatchMouseAt(&click);
    pumpOpenForTests(workbench);
    const tab = workbench.activeTab() orelse return error.ExpectedOutputTargetTab;
    try std.testing.expectEqualStrings("output-target.txt", tab.input.getName());
    try std.testing.expect(click.default_prevented);
}

test "Workbench: Output word wrap defaults on and honors the [Log] override" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"editor.wordWrap\":\"off\"}" });
    const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", allocator);
    defer allocator.free(settings);
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    defer workbench_window.deinit();
    const wb = workbench_window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    _ = try wb.output_service.registerChannel(.{ .id = "wrap", .label = "Wrap" });
    _ = try wb.output_service.setActiveChannel("wrap");
    try wb.output_service.append("wrap", "output\n");
    try std.testing.expect(try wb.output_service.showChannel("wrap", false));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const view = wb.views_api.getActiveViewWithId(@import("../vs/workbench/contrib/output/browser/outputView.zig").OutputViewPane).?;
    const editor_control = view.output_editor.?.editor orelse return error.ExpectedOutputEditor;
    try std.testing.expectEqual(@import("../vs/editor/common/config/editorOptions.zig").WordWrap.on, editor_control.configured_wrap_mode);

    try tmp.dir.writeFile(io, .{ .sub_path = "override.json", .data = "{\"[Log]\":{\"editor.wordWrap\":\"off\"}}" });
    const override_settings = try tmp.dir.realPathFileAlloc(io, "override.json", allocator);
    defer allocator.free(override_settings);
    const override_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    defer override_window.deinit();
    const override_wb = override_window.workbench;
    try override_wb.setUserSettingsPaths(&.{override_settings});
    _ = try override_wb.output_service.registerChannel(.{ .id = "wrap-log", .label = "Wrap Log", .log = true });
    _ = try override_wb.output_service.setActiveChannel("wrap-log");
    try override_wb.output_service.append("wrap-log", "output\n");
    try std.testing.expect(try override_wb.output_service.showChannel("wrap-log", false));
    var override_out: std.Io.Writer.Allocating = .init(allocator);
    defer override_out.deinit();
    try renderFrame(override_wb, &override_out.writer);
    const override_view = override_wb.views_api.getActiveViewWithId(@import("../vs/workbench/contrib/output/browser/outputView.zig").OutputViewPane).?;
    const override_editor = override_view.output_editor.?.editor orelse return error.ExpectedOutputEditor;
    try std.testing.expectEqual(@import("../vs/editor/common/config/editorOptions.zig").WordWrap.off, override_editor.configured_wrap_mode);
}

test "Workbench: Output keyboard filtering and editor focus route through the mounted pane" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    defer workbench_window.deinit();
    const workbench = workbench_window.workbench;
    _ = try workbench.output_service.registerChannel(.{ .id = "keys", .label = "Keys" });
    _ = try workbench.output_service.setActiveChannel("keys");
    try workbench.output_service.append("keys", "keep first\nskip middle\nkeep last\n");
    try std.testing.expect(try workbench.output_service.showChannel("keys", false));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const view = workbench.views_api.getActiveViewWithId(@import("../vs/workbench/contrib/output/browser/outputView.zig").OutputViewPane).?;
    const output_editor = view.output_editor orelse return error.ExpectedOutputEditor;
    try std.testing.expect(output_editor.view.?.hasWidgetFocus());

    var ctrl_f: ui.KeyEvent = .{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
    _ = workbench.ui_window.document().dispatchEvent(&ctrl_f);
    try std.testing.expect(ctrl_f.default_prevented);
    const filter_widget = view.filter_widget orelse return error.ExpectedOutputFilter;
    try std.testing.expect(filter_widget.hasFocus());
    try std.testing.expect(workbench.context_keys.interface().getContextKeyValue("outputFilterFocus").boolean);
    var text: ui.KeyEvent = .{ .key = .{ .text = "keep" } };
    _ = workbench.ui_window.document().dispatchEvent(&text);
    const task = &filter_widget.delayed_filter_update;
    const due = task.at orelse return error.MissingFilterDeadline;
    for (0..256) |_| {
        if (task.at == null) break;
        _ = try workbench.window_events.dispatchChecked(due);
    }
    try std.testing.expectEqualStrings("keep", workbench.output_service.filterText().?);

    var escape: ui.KeyEvent = .{ .key = .escape };
    _ = workbench.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(workbench.output_service.filterText() == null);
    try std.testing.expectEqualStrings("", filter_widget.getFilterText());

    const parts_editor = output_editor.editor orelse return error.ExpectedOutputEditor;
    const before = parts_editor.topViewLine();
    var page_up: ui.KeyEvent = .{ .key = .page_up };
    _ = workbench.ui_window.document().dispatchEvent(&page_up);
    try std.testing.expect(page_up.default_prevented or parts_editor.topViewLine() <= before);
}

test "Workbench: Output panel title hosts filter, channel select and view actions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 160, 24);
    defer workbench_window.deinit();
    const wb = workbench_window.workbench;
    const OutputViewPane = @import("../vs/workbench/contrib/output/browser/outputView.zig").OutputViewPane;
    _ = try wb.output_service.registerChannel(.{ .id = "alpha", .label = "Alpha Channel" });
    _ = try wb.output_service.registerChannel(.{ .id = "beta", .label = "Beta Channel" });
    try std.testing.expect(try wb.output_service.setActiveChannel("alpha"));
    try wb.output_service.append("alpha", "alpha output\n");
    try std.testing.expect(try wb.output_service.showChannel("alpha", false));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);

    const panel = &wb.panel_part;
    const rect = wb.geometry().panelRect();
    const title_y = ui.cell.snap(rect.y);
    const grid = workbench_window.ui_window.grid();
    const title_text = try grid.rowText(allocator, title_y);
    defer allocator.free(title_text);
    try std.testing.expect(std.mem.indexOf(u8, title_text, "Filter (e.g.") != null);
    try std.testing.expect(std.mem.indexOf(u8, title_text, "Alpha Channel") != null);

    const view = wb.views_api.getActiveViewWithId(OutputViewPane).?;
    const filter = view.filter_widget orelse return error.ExpectedOutputFilter;
    const filter_bounds = filter.element.?.boundingRect();
    try std.testing.expectEqual(title_y, filter_bounds.y.snap());
    try std.testing.expect(filter_bounds.w.snap() > 0);
    try std.testing.expectEqual(title_y + 1, ui.cell.snap(view.body.element.?.boundingRect().y));
    const select = panel.title_select orelse return error.ExpectedOutputChannelSelect;
    const select_node = select.currentElement() orelse return error.ExpectedOutputChannelSelect;
    try std.testing.expectEqual(title_y, select_node.boundingRect().y.snap());
    const selected_index = select.selectedIndex() orelse return error.ExpectedOutputChannelSelect;
    try std.testing.expectEqualStrings("Alpha Channel", panel.title_select_actions.items[selected_index].label());

    try std.testing.expect(TestWindow.findPanelTitleActionCell(wb, "workbench.output.action.clearOutput") != null);
    try std.testing.expect(TestWindow.findPanelTitleActionCell(wb, "workbench.output.action.toggleAutoScroll") != null);
    try std.testing.expect(TestWindow.findPanelTitleActionCell(wb, "toolbar.toggle.more") != null);
    try std.testing.expect(TestWindow.findPanelTitleActionCell(wb, "workbench.action.togglePanel") != null);
    try std.testing.expect(TestWindow.findPanelTitleActionCell(wb, "workbench.action.openActiveLogOutputFile") == null);
    try std.testing.expect(TestWindow.findPanelTitleActionCell(wb, "workbench.action.saveActiveLogOutputAs") == null);

    // The channel select control switches the active channel.
    _ = select_node.focus();
    var down: ui.KeyEvent = .{ .key = .down };
    _ = workbench_window.ui_window.document().dispatchEvent(&down);
    try std.testing.expectEqualStrings("beta", wb.output_service.active.?.descriptor.id);
    try std.testing.expectEqualStrings("beta", wb.context_keys.interface().getContextKeyValue("activeOutputChannel").string);
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    const updated_text = try grid.rowText(allocator, title_y);
    defer allocator.free(updated_text);
    try std.testing.expect(std.mem.indexOf(u8, updated_text, "Beta Channel") != null);

    // More actions collects hidden primary actions and secondary actions.
    try panel.runTitleAction("toolbar.toggle.more");
    try std.testing.expect(wb.context_menu_service.current != null);
    var found_save = false;
    var found_open = false;
    for (wb.context_menu_service.current.?.items.items) |item| {
        if (item.type == .normal and std.mem.eql(u8, item.label, "Save Output As...")) found_save = true;
        if (item.type == .normal and std.mem.eql(u8, item.label, "Open Output in Editor")) found_open = true;
    }
    try std.testing.expect(found_save);
    try std.testing.expect(found_open);
    wb.context_menu_service.hideContextMenu();
    try std.testing.expect(wb.context_menu_service.current == null);

    // Auto scrolling toggles the lock action state through the context key.
    try wb.commands.execute("workbench.output.action.toggleAutoScroll");
    try std.testing.expect(wb.context_keys.interface().getContextKeyValue("outputView.scrollLock").boolean);
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    try std.testing.expectEqualStrings("Turn Auto Scrolling On", panel.titleActionTooltip("workbench.output.action.toggleAutoScroll").?);
    try wb.commands.execute("workbench.output.action.toggleAutoScroll");

    // Unregistering a channel removes its option and menu action.
    try std.testing.expect(try wb.output_service.setActiveChannel("alpha"));
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    wb.output_service.removeChannel("beta");
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    try std.testing.expectEqualStrings("alpha", wb.output_service.active.?.descriptor.id);
    try std.testing.expect(panel.title_select != null);
    var has_beta = false;
    for (panel.title_select_actions.items) |action| {
        if (std.mem.eql(u8, action.label(), "Beta Channel")) has_beta = true;
    }
    try std.testing.expect(!has_beta);

    // Log channels expose the log-level gear submenu and update level context.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ext.log", .data = "" });
    const log_dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(log_dir);
    const log_path = try std.fs.path.join(allocator, &.{ log_dir, "ext.log" });
    defer allocator.free(log_path);
    var uri_arena = std.heap.ArenaAllocator.init(allocator);
    defer uri_arena.deinit();
    const encoded_log = try @import("../vs/base/common/stdUri.zig").encodedResource(uri_arena.allocator(), .{ .scheme = "file", .path = .{ .raw = log_path } });
    const log_resource = try std.Uri.parse(encoded_log);
    _ = try wb.output_service.loggers.registerLogger(log_resource, .{ .id = "ext-log", .name = "Ext Log", .extension_id = "ext", .level = .info });
    try std.testing.expect(try wb.output_service.setActiveChannel("ext-log"));
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    const gear_id = "submenuitem.workbench.output.menu.logLevel";
    try std.testing.expect(TestWindow.findPanelTitleActionCell(wb, gear_id) != null);
    try std.testing.expect(wb.context_keys.interface().getContextKeyValue("activeLogOutput.levelSettable").boolean);
    try std.testing.expectEqualStrings("info", wb.context_keys.interface().getContextKeyValue("activeLogOutput.level").string);
    try std.testing.expectEqual(@as(usize, 5), filter.button.?.boundingRect().w.snap());
    try std.testing.expectEqual(title_y, filter.button.?.boundingRect().y.snap());
    _ = filter.button.?.focus();
    var button_enter: ui.KeyEvent = .{ .key = .enter };
    _ = workbench_window.ui_window.document().dispatchEvent(&button_enter);
    try std.testing.expect(wb.context_menu_service.current != null);
    try TestWindow.chooseContextMenuItem(wb, "Info");
    try std.testing.expect(!wb.context_keys.interface().getContextKeyValue("output.filter.info").boolean);
    try std.testing.expect(filter.more_filters_checked);
    try wb.commands.execute("workbench.actions.workbench.panel.output.toggle.info");
    try std.testing.expect(!filter.more_filters_checked);
    try wb.commands.execute("workbench.action.output.activeOutputLogLevel.4");
    try std.testing.expectEqualStrings("warn", wb.context_keys.interface().getContextKeyValue("activeLogOutput.level").string);
    const level = (try wb.output_service.loggers.getLogLevel(log_resource)).?;
    try std.testing.expectEqual(@import("../vs/platform/log/common/log.zig").LogLevel.warning, level);
    try panel.runTitleAction(gear_id);
    try std.testing.expect(wb.context_menu_service.current != null);
    var found_warning = false;
    for (wb.context_menu_service.current.?.items.items) |item| {
        if (item.type != .separator and std.mem.eql(u8, item.label, "Warning")) found_warning = true;
    }
    try std.testing.expect(found_warning);
    wb.context_menu_service.hideContextMenu();
}

test "Workbench: Ctrl-P opens a file and Alt-P runs a command" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    var file = try tmp.dir.createFile(io, "src/alpha.txt", .{});
    try file.writeStreamingAll(io, "alpha");
    file.close(io);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setWorkspaceFolders(&.{root});

    var ctrl_p = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    _ = try workbench.window_keybindings.get();
    workbench.ui_window.document().dispatchEvent(&ctrl_p);
    try std.testing.expect(ctrl_p.default_prevented);
    try std.testing.expect(workbench.isQuickAccessOpen());

    const picker = workbench.quick_access.controller.pickerRef();
    try picker.setValue("alp");
    var guard: usize = 0;
    while (picker.activeItem() == null and guard < 2000) : (guard += 1) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (picker.activeItem() == null) time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expectEqualStrings("alpha.txt", picker.activeItem().?.label);

    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.isQuickAccessOpen());
    var open_guard: usize = 0;
    while (workbench.tabCount() == 0 and open_guard < 2000) : (open_guard += 1) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expectEqualStrings("alpha.txt", workbench.activeTab().?.input.getName());
    try std.testing.expectEqual(@as(usize, 1), workbench.history.getHistory().len);

    // Alt-P opens the command palette directly; "split" runs the split command.
    var alt_p = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .alt = true } };
    _ = try workbench.window_keybindings.get();
    workbench.ui_window.document().dispatchEvent(&alt_p);
    try std.testing.expect(alt_p.default_prevented);
    try std.testing.expect(workbench.isQuickAccessOpen());
    try picker.setValue(">split");
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.isQuickAccessOpen());
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
}

test "Workbench: list keybindings route to the focused sidebar" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const path_a = try std.fmt.allocPrint(allocator, "{s}/a.txt", .{root});
    defer allocator.free(path_a);
    var file_a = try tmp.dir.createFile(io, "a.txt", .{});
    try file_a.writeStreamingAll(io, "a");
    file_a.close(io);
    var file_b = try tmp.dir.createFile(io, "b.txt", .{});
    try file_b.writeStreamingAll(io, "b");
    file_b.close(io);
    var file_c = try tmp.dir.createFile(io, "c.txt", .{});
    try file_c.writeStreamingAll(io, "c");
    file_c.close(io);

    const keybindings_path = try std.fmt.allocPrint(allocator, "{s}/list-keybindings.json", .{root});
    defer allocator.free(keybindings_path);
    var keybindings = try std.Io.Dir.cwd().createFile(io, keybindings_path, .{});
    try keybindings.writeStreamingAll(io,
        \\[ { "key": "y", "command": "list.focusDown", "when": "listFocus" } ]
    );
    keybindings.close(io);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    // This test exercises keybinding reloads rather than printable type-ahead;
    // pin trigger mode so an unbound printable key stays a no-op.
    const context_keys = &workbench.context_keys;
    const automatic_keyboard_navigation = try context_keys.createKey("listAutomaticKeyboardNavigation", .{ .boolean = true });
    automatic_keyboard_navigation.set(.{ .boolean = false });
    try workbench.setWorkspaceFolders(&.{root});
    try workbench.initSidebarFromWorkspace();
    pumpSidebarForTests(workbench);
    try workbench.setKeybindingsPaths(&.{keybindings_path});
    try workbench.openPath(path_a);
    pumpSidebarForTests(workbench);
    workbench.focusSidebar();
    try std.testing.expectEqualStrings("a.txt", workbench.explorer.view.?.selectedNode().?.name);

    var y = ui.KeyEvent{ .key = .{ .char = 'y' } };
    // The binding is gated by `listFocus`; the editor does not match it.
    workbench.focusEditor();
    try std.testing.expect(dispatchWindowKey(workbench, &y));
    const first_y = try workbench.activeTab().?.editor.model.getLineContent(1);
    defer first_y.deinit();
    try std.testing.expectEqualStrings("ya", first_y.items);
    workbench.focusSidebar();
    // Unhandled side bar keys reach the keybinding resolver, like DOM bubbling.
    try std.testing.expect(dispatchWindowKey(workbench, &y));
    try std.testing.expectEqualStrings("b.txt", workbench.explorer.view.?.selectedNode().?.name);

    const Observer = struct {
        bindings: *@import("../vs/workbench/services/keybinding/browser/keybindingService.zig").WindowKeybindings,
        updates: usize = 0,
        invalidated: bool = false,

        fn changed(_: void, self: *@This()) !void {
            self.updates += 1;
            self.invalidated = self.bindings.current == null;
        }
    };
    const bindings = &workbench.window_keybindings;
    try std.testing.expect(bindings.current != null);
    var observer = Observer{ .bindings = bindings };
    const listener = try bindings.on_did_update_keybindings.listenDisposable(&observer, Observer.changed);
    defer listener.dispose();
    workbench.user_keybindings.reloadSync();
    try std.testing.expectEqual(0, observer.updates);
    try std.testing.expect(bindings.current != null);

    // File-service notifications schedule the user-keybinding owner's reload
    // independently of settings.json, even while the editor is idle.
    const old = workbench.user_keybindings.current;
    try workbench.file_service_api.writeFile(.{ .scheme = "file", .path = .{ .raw = keybindings_path } }, "[{ \"key\": \"z\", \"command\": \"list.focusDown\", \"when\": \"listFocus\" }]", .{ .create = true, .overwrite = true });
    var guard: usize = 0;
    while (old == workbench.user_keybindings.current and guard < 1000) : (guard += 1) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(old != workbench.user_keybindings.current);
    try std.testing.expect(workbench.window_keybindings.current == null);
    try std.testing.expectEqual(1, observer.updates);
    try std.testing.expect(observer.invalidated);
    workbench.focusEditor();
    try std.testing.expect(dispatchWindowKey(workbench, &y));
    const second_y = try workbench.activeTab().?.editor.model.getLineContent(1);
    defer second_y.deinit();
    try std.testing.expectEqualStrings("yb", second_y.items);
    workbench.focusSidebar();
    // The removed user binding no longer moves the selection; the reloaded one does.
    try std.testing.expect(!dispatchWindowKey(workbench, &y));
    try std.testing.expectEqualStrings("b.txt", workbench.explorer.view.?.selectedNode().?.name);
    var z = ui.KeyEvent{ .key = .{ .char = 'z' } };
    try std.testing.expect(dispatchWindowKey(workbench, &z));
    try std.testing.expectEqualStrings("c.txt", workbench.explorer.view.?.selectedNode().?.name);
}

test "Workbench: modal list navigation requires an explicit search trigger" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const seed = try window_fixture.seedFile(allocator, io, &tmp, "example.txt", "text");
    defer allocator.free(seed);
    const settings = try window_fixture.seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{seed}, 70, 16);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    try wb.initSidebar(std.fs.path.dirname(seed).?);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    const modal = try @import("../vs/workbench/workbench.desktop.main.zig").ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    const search = &wb.list_search_controller;
    const unbound = ui.KeyEvent{ .key = .{ .char = 'q' } };
    const escape = ui.KeyEvent{ .key = .escape };
    try modal.vim.enable();
    _ = dispatchWindowKey(wb, &unbound);
    try std.testing.expect(!search.listSearchActive());
    try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .char = '/' } }));
    try std.testing.expect(dispatchWindowKey(wb, &unbound));
    try std.testing.expectEqualStrings("q", search.list_search.query[0..search.list_search.query_len]);
    try std.testing.expect(dispatchWindowKey(wb, &escape));

    try modal.helix.enable();
    try std.testing.expect(!modal.vim.isEnabled());
    _ = dispatchWindowKey(wb, &unbound);
    try std.testing.expect(!search.listSearchActive());
    try wb.configuration_api.updateValue("workbench.list.typeNavigationMode", .{ .string = "automatic" }, .USER);
    _ = dispatchWindowKey(wb, &unbound);
    try std.testing.expect(search.listSearchActive());
    try std.testing.expect(dispatchWindowKey(wb, &escape));
    try wb.configuration_api.updateValue("workbench.list.typeNavigationMode", null, .USER);
    try std.testing.expectEqual(.trigger, search.typeNavigationMode());

    try wb.commands.execute("outline.focus");
    try std.testing.expect(wb.outline_pane.view.?.list_focus.focused);
    _ = dispatchWindowKey(wb, &unbound);
    try std.testing.expect(!search.listSearchActive());
    modal.helix.disable();
    _ = dispatchWindowKey(wb, &unbound);
    try std.testing.expect(search.listSearchActive());
    try std.testing.expect(dispatchWindowKey(wb, &escape));
}

test "Workbench: modal list navigation centers the selected Explorer row with zz" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dir");
    for (0..32) |i| {
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "dir/f{d:0>2}.txt", .{i});
        var file = try tmp.dir.createFile(io, name, .{});
        file.close(io);
    }
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const middle = try std.fs.path.join(allocator, &.{ root, "dir", "f16.txt" });
    defer allocator.free(middle);
    const window = try TestWindow.init(allocator, io, &.{}, 70, 15);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const sidebar = wb.explorer.view.?;
    try sidebar.revealPath(middle);
    pumpSidebarForTests(wb);
    try renderFrame(wb, &out.writer);
    const tree = sidebar.tree.tree.view;
    const view = &tree.widget.view;
    const index = tree.focusIndex().?;
    const before = view.scroll_top;
    const z = ui.KeyEvent{ .key = .{ .text = "z" } };
    try std.testing.expect(dispatchWindowKey(wb, &z));
    try std.testing.expect(!wb.list_search_controller.listSearchActive());
    try std.testing.expectEqual(before, view.scroll_top);
    try std.testing.expect(dispatchWindowKey(wb, &z));
    try renderFrame(wb, &out.writer);
    try std.testing.expectEqual(@as(f64, 1), tree.stickyScrollHeight());
    try std.testing.expectEqual(view.viewport_height / 2, view.range_map.positionAt(@intCast(index)) - view.scroll_top);
    try std.testing.expectEqualStrings("f16.txt", sidebar.selectedNode().?.name);
    try std.testing.expectEqual(index, tree.focusIndex().?);
    try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
    try std.testing.expectEqual(.sidebar, wb.focus);

    const modal = try @import("../vs/workbench/workbench.desktop.main.zig").ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.vim.enable();
    try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .text = "r" } }));
    const edit = sidebar.activeInlineEdit() orelse return error.MissingInlineEdit;
    try std.testing.expect(dispatchWindowKey(wb, &z));
    try std.testing.expect(dispatchWindowKey(wb, &z));
    try std.testing.expectEqualStrings("zz.txt", edit.getValue());
    try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .escape }));

    // The focused row is the second selected item. Centering keeps both.
    const centered = view.scroll_top;
    tree.setSelectionIndices(&.{ index - 1, index });
    view.setScrollTop(0);
    try std.testing.expect(dispatchWindowKey(wb, &z));
    try std.testing.expect(dispatchWindowKey(wb, &z));
    try std.testing.expectEqual(centered, view.scroll_top);
    try std.testing.expectEqualSlices(usize, &.{ index - 1, index }, tree.widget.getSelection());
    try std.testing.expectEqual(index, tree.focusIndex().?);
    tree.setSelectionIndices(&.{index});
    modal.vim.disable();
    try modal.helix.enable();
    for ([_][]const u8{ "list.focusFirst", "list.focusLast" }, 0..) |command, i| {
        try wb.commands.execute(command);
        view.setScrollTop(centered);
        try std.testing.expect(dispatchWindowKey(wb, &z));
        try std.testing.expect(dispatchWindowKey(wb, &z));
        try std.testing.expectEqual(if (i == 0) @as(f64, 0) else view.maxScroll(), view.scroll_top);
    }
}

test "Workbench: Vim list keys navigate the focused Explorer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const names = [_][]const u8{
        "f00.txt", "f01.txt", "f02.txt", "f03.txt", "f04.txt", "f05.txt",
        "f06.txt", "f07.txt", "f08.txt", "f09.txt", "f10.txt", "f11.txt",
    };
    for (names) |name| {
        var file = try tmp.dir.createFile(io, name, .{});
        try file.writeStreamingAll(io, "x");
        file.close(io);
    }
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const first_path = try std.fmt.allocPrint(allocator, "{s}/f00.txt", .{root});
    defer allocator.free(first_path);

    const window = try TestWindow.init(allocator, io, &.{}, 70, 10);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    try wb.openPath(first_path);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    try std.testing.expectEqualStrings("f00.txt", wb.explorer.view.?.selectedNode().?.name);

    var j = ui.KeyEvent{ .key = .{ .char = 'j' } };
    try std.testing.expect(dispatchWindowKey(wb, &j));
    try std.testing.expectEqualStrings("f01.txt", wb.explorer.view.?.selectedNode().?.name);
    var k = ui.KeyEvent{ .key = .{ .char = 'k' } };
    try std.testing.expect(dispatchWindowKey(wb, &k));
    try std.testing.expectEqualStrings("f00.txt", wb.explorer.view.?.selectedNode().?.name);

    var shift_g = ui.KeyEvent{ .key = .{ .char = 'G' } };
    try std.testing.expect(dispatchWindowKey(wb, &shift_g));
    try std.testing.expectEqualStrings("f11.txt", wb.explorer.view.?.selectedNode().?.name);
    var g = ui.KeyEvent{ .key = .{ .char = 'g' } };
    try std.testing.expect(dispatchWindowKey(wb, &g));
    try std.testing.expectEqualStrings("f11.txt", wb.explorer.view.?.selectedNode().?.name);
    try std.testing.expect(dispatchWindowKey(wb, &g));
    try std.testing.expectEqualStrings("f00.txt", wb.explorer.view.?.selectedNode().?.name);

    var ctrl_d = ui.KeyEvent{ .key = .{ .char = 'd' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(wb, &ctrl_d));
    const after_page_down = wb.explorer.view.?.selectedNode().?.name;
    try std.testing.expect(std.mem.order(u8, "f00.txt", after_page_down) == .lt);
    var ctrl_u = ui.KeyEvent{ .key = .{ .char = 'u' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(wb, &ctrl_u));
    const after_page_up = wb.explorer.view.?.selectedNode().?.name;
    try std.testing.expect(std.mem.order(u8, after_page_up, after_page_down) == .lt);

    // The list actions are shared, but only Helix binds ge instead of G.
    const modal = try @import("../vs/workbench/workbench.desktop.main.zig").ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    try std.testing.expect(dispatchWindowKey(wb, &g));
    try std.testing.expect(dispatchWindowKey(wb, &g));
    try std.testing.expect((wb.window_keybindings.softDispatch(shift_g) orelse return error.NoResolver).kind == .NoMatchingKb);
    try std.testing.expect(dispatchWindowKey(wb, &g));
    try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .char = 'e' } }));
    try std.testing.expectEqualStrings("f11.txt", wb.explorer.view.?.selectedNode().?.name);
    modal.helix.disable();
    try modal.vim.enable();
    try std.testing.expect(dispatchWindowKey(wb, &g));
    try std.testing.expect(dispatchWindowKey(wb, &g));
    try std.testing.expect(dispatchWindowKey(wb, &shift_g));
    try std.testing.expectEqualStrings("f11.txt", wb.explorer.view.?.selectedNode().?.name);

    // l is list.select: on a file it opens the editor.
    try std.testing.expect(dispatchWindowKey(wb, &g));
    try std.testing.expect(dispatchWindowKey(wb, &g));
    try std.testing.expect(dispatchWindowKey(wb, &j));
    var l = ui.KeyEvent{ .key = .{ .char = 'l' } };
    try std.testing.expect(dispatchWindowKey(wb, &l));
    pumpOpenForTests(wb);
    try std.testing.expect(wb.activeTab() != null);
    try std.testing.expectEqualStrings("f01.txt", wb.activeTab().?.input.getName());
}

test "Workbench: Vim list keys collapse and expand Explorer folders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "dir");
    var inside = try tmp.dir.createFile(io, "dir/inside.txt", .{});
    try inside.writeStreamingAll(io, "i");
    inside.close(io);
    var file_a = try tmp.dir.createFile(io, "a.txt", .{});
    try file_a.writeStreamingAll(io, "a");
    file_a.close(io);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const path_a = try std.fmt.allocPrint(allocator, "{s}/a.txt", .{root});
    defer allocator.free(path_a);

    const window = try TestWindow.init(allocator, io, &.{}, 70, 10);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    try wb.openPath(path_a);
    pumpSidebarForTests(wb);
    wb.focusSidebar();

    // Directories sort first, so `k` from a.txt selects the folder.
    var k = ui.KeyEvent{ .key = .{ .char = 'k' } };
    try std.testing.expect(dispatchWindowKey(wb, &k));
    try std.testing.expectEqualStrings("dir", wb.explorer.view.?.selectedNode().?.name);
    var l = ui.KeyEvent{ .key = .{ .char = 'l' } };
    try std.testing.expect(dispatchWindowKey(wb, &l));
    try std.testing.expect(wb.explorer.view.?.isExpanded(wb.explorer.view.?.selectedNode().?));
    pumpSidebarForTests(wb);

    var j = ui.KeyEvent{ .key = .{ .char = 'j' } };
    try std.testing.expect(dispatchWindowKey(wb, &j));
    try std.testing.expectEqualStrings("inside.txt", wb.explorer.view.?.selectedNode().?.name);
    var h = ui.KeyEvent{ .key = .{ .char = 'h' } };
    try std.testing.expect(dispatchWindowKey(wb, &h));
    try std.testing.expectEqualStrings("dir", wb.explorer.view.?.selectedNode().?.name);
    try std.testing.expect(dispatchWindowKey(wb, &h));
    try std.testing.expect(!wb.explorer.view.?.isExpanded(wb.explorer.view.?.selectedNode().?));

    var o = ui.KeyEvent{ .key = .{ .char = 'o' } };
    try std.testing.expect(dispatchWindowKey(wb, &o));
    try std.testing.expect(wb.explorer.view.?.isExpanded(wb.explorer.view.?.selectedNode().?));
    try std.testing.expect(dispatchWindowKey(wb, &o));
    try std.testing.expect(!wb.explorer.view.?.isExpanded(wb.explorer.view.?.selectedNode().?));

    // `o` on a file only selects; it does not open an editor.
    try std.testing.expect(dispatchWindowKey(wb, &j));
    try std.testing.expectEqualStrings("a.txt", wb.explorer.view.?.selectedNode().?.name);
    const tabs = wb.tabCount();
    try std.testing.expect(dispatchWindowKey(wb, &o));
    try std.testing.expectEqual(tabs, wb.tabCount());
}

test "Workbench: Vim list keys ignore text inputs and unregistered lists" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const path_a = try std.fmt.allocPrint(allocator, "{s}/a.txt", .{root});
    defer allocator.free(path_a);
    var file_a = try tmp.dir.createFile(io, "a.txt", .{});
    try file_a.writeStreamingAll(io, "a");
    file_a.close(io);
    var file_b = try tmp.dir.createFile(io, "b.txt", .{});
    try file_b.writeStreamingAll(io, "b");
    file_b.close(io);

    const window = try TestWindow.init(allocator, io, &.{}, 70, 12);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    try wb.openPath(path_a);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    try std.testing.expectEqualStrings("a.txt", wb.explorer.view.?.selectedNode().?.name);

    const keys = &wb.context_keys;
    var j = ui.KeyEvent{ .key = .{ .char = 'j' } };

    try std.testing.expect(keys.getValue("explorerViewletVisible").boolean);
    try std.testing.expect(keys.getValue("filesExplorerFocus").boolean);
    // The search input owns the keyboard; the list bindings do not match.
    _ = try wb.showActivityById("search");
    wb.focusSidebar();
    try std.testing.expect(keys.getValue("inputFocus").boolean);
    try std.testing.expect(!keys.getValue("explorerViewletVisible").boolean);
    try std.testing.expect(keys.getValue("searchViewletVisible").boolean);
    try std.testing.expect(!keys.getValue("searchViewFocus").boolean);
    try std.testing.expect(dispatchWindowKey(wb, &j));
    try std.testing.expectEqualStrings("a.txt", wb.explorer.view.?.selectedNode().?.name);

    // The Extensions view is registered, but its search input owns focus and
    // the list bindings leave the previously focused Explorer selection alone.
    _ = try wb.showActivityById("extensions");
    wb.focusSidebar();
    try std.testing.expect(!keys.getValue("explorerViewletFocus").boolean);
    try std.testing.expect(!keys.getValue("searchViewFocus").boolean);
    try std.testing.expect(dispatchWindowKey(wb, &j));
    try std.testing.expectEqualStrings("a.txt", wb.explorer.view.?.selectedNode().?.name);
}

test "Workbench: unhandled sidebar keys reach global shortcuts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var file_a = try tmp.dir.createFile(io, "a.txt", .{});
    try file_a.writeStreamingAll(io, "a");
    file_a.close(io);

    const window = try TestWindow.init(allocator, io, &.{}, 70, 12);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();

    const shown = wb.geometry().panelShown();
    var ctrl_j = ui.KeyEvent{ .key = .{ .char = 'j' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(wb, &ctrl_j));
    try std.testing.expect(shown != wb.geometry().panelShown());
}

test "Workbench: opening a themed file initializes the editor controllers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "themed.txt", "themed");
    defer allocator.free(path);

    var theme_file = try tmp.dir.createFile(io, "theme.json", .{});
    try theme_file.writeStreamingAll(io,
        \\{ "colors": { "editor.background": "#101010", "editor.foreground": "#e0e0e0" } }
    );
    theme_file.close(io);
    var settings_file = try tmp.dir.createFile(io, "settings.json", .{});
    try settings_file.writeStreamingAll(io,
        \\{ "workbench.colorTheme": "Test Theme" }
    );
    settings_file.close(io);

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = try allocator.dupe(u8, buffer[0..root_len]);
    defer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    defer allocator.free(settings_path);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.theme_controller.registerThemeSources(&.{
        .{
            .root = root,
            .id = "Test Theme",
            .settings_id = "Test Theme",
            .label = "Test Theme",
            .ui_theme = "vs",
            .path = "theme.json",
        },
    });
    try workbench.setUserSettingsPaths(&.{settings_path});
    workbench.theme_controller.applyThemeSettings();
    try std.testing.expect(workbench.theme_controller.theme_palette != null);

    // `openPath` applies the palette to the new view and then initializes its
    // controllers; the suggest/hover widgets must already exist by that point.
    const changes = &workbench.theme_controller.on_did_change_colors;
    const before = changes.listenerCount();
    try workbench.openPath(path);
    const first = workbench.activeTab().?;
    try std.testing.expect(first.controllers != null);
    try std.testing.expectEqual(before + 1, changes.listenerCount());
    try workbench.openPath(settings_path);
    const second = workbench.activeTab().?;
    try std.testing.expect(first != second);
    try std.testing.expectEqual(before + 2, changes.listenerCount());

    // The inactive pane receives the new palette before it is shown again.
    var colors: std.json.ObjectMap = .empty;
    defer colors.deinit(allocator);
    try colors.put(allocator, "editor.background", .{ .string = "#123456" });
    try workbench.setUserConfigurationValue("workbench.colorCustomizations", .{ .object = colors });
    const current = workbench.theme_controller.theme_palette.?;
    try std.testing.expectEqual(@as(u8, 0x12), current.background.r);
    for ([_]*@TypeOf(first.*){ first, second }) |pane| {
        try std.testing.expectEqual(current.interface().context, pane.view.themeColors().?.context);
    }
    _ = try workbench.closeActive();
    try std.testing.expectEqual(before + 1, changes.listenerCount());
    try workbench.setUserConfigurationValue("workbench.colorCustomizations", null);
    try std.testing.expectEqual(workbench.theme_controller.theme_palette.?.interface().context, first.view.themeColors().?.context);
}

test "Workbench: a diff returns to side by side after widening the window" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "file.txt", "two\n");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{}, 70, 30);
    defer window.deinit();
    const wb = window.workbench;
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\n", "two\n", "left", "right");
    const widget = wb.activeTab().?.diff.?.widget;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    try std.testing.expect(widget.inlineMode());

    wb.window_events.fireWindowEvent(.pointer_down);
    try wb.resize(140, 30);
    try renderFrame(wb, &out.writer);
    try std.testing.expect(widget.width_based_layout.temporaryInlineMode());
    wb.window_events.fireWindowEvent(.pointer_up);
    try renderFrame(wb, &out.writer);
    try std.testing.expect(widget.sideBySide());
    try std.testing.expect(widget.paneWidths().original > 40);

    try wb.resize(70, 30);
    try renderFrame(wb, &out.writer);
    try std.testing.expect(widget.inlineMode());
}

test "Workbench: runCommands validates before executing and waits for each result" {
    const command_api = @import("../vs/platform/commands/common/commands.zig");
    const Probe = struct {
        value: usize = 0,
        pending: ?command_api.Completion = null,

        fn append(ctx: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.value = 10 * self.value + 1;
        }

        fn appendArgs(ctx: *anyopaque, input: command_api.CommandArgument) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            for (input.jsonArguments() orelse return error.InvalidArgument) |arg| {
                const digit = if (arg == .object) arg.object.get("digit").? else arg;
                self.value = 10 * self.value + @as(usize, @intCast(digit.integer));
            }
        }

        fn start(ctx: *anyopaque, _: []const std.json.Value, done: command_api.Completion) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.pending = done;
        }

        fn fail(_: *anyopaque) !void {
            return error.CommandFailed;
        }

        fn run(action: command_api.Command, json: []const u8) !void {
            const input = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
            defer input.deinit();
            try action.executeJson(std.testing.allocator, &.{input.value});
        }
    };

    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    var probe = Probe{};
    try wb.commands.platform.register(.{ .context = &probe, .id = "test.append", .run = Probe.append, .run_with_argument = Probe.appendArgs });
    try wb.commands.platform.register(.{ .context = &probe, .id = "test.wait", .run = Probe.fail, .run_async = Probe.start });
    try wb.commands.platform.register(.{ .context = &probe, .id = "test.fail", .run = Probe.fail });
    const action = wb.commands.get("runCommands") orelse return error.MissingCommand;
    const notifications = &wb.notification_service.model.notifications;
    const initial = notifications.items.len;
    try Probe.run(action,
        \\{"commands":["test.append",null]}
    );
    try std.testing.expectEqual(initial + 1, notifications.items.len);
    try std.testing.expectEqual(.Error, notifications.items[0].severity);
    try Probe.run(action,
        \\{"commands":[]}
    );
    try std.testing.expectEqual(.Warning, notifications.items[0].severity);
    try std.testing.expectEqual(0, probe.value);
    try Probe.run(action,
        \\{"commands":["test.append",{"command":"test.append","args":{"digit":2}},
        \\ {"command":"runCommands","args":{"commands":["test.wait",{"command":"test.append","args":[3,4]}]}},
        \\ {"command":"test.append","args":5}]}
    );
    try std.testing.expectEqual(12, probe.value);
    const pending = probe.pending orelse return error.MissingCompletion;
    pending.finish(pending.context, null);
    try std.testing.expectEqual(12345, probe.value);
    try Probe.run(action,
        \\{"commands":["test.fail","test.append"]}
    );
    try Probe.run(action,
        \\{"commands":["test.unknown","test.append"]}
    );
    try Probe.run(action,
        \\{"commands":["test.wait","test.append"]}
    );
    probe.pending.?.finish(probe.pending.?.context, error.Canceled);
    try std.testing.expectEqual(12345, probe.value);
    try std.testing.expectEqual(initial + 4, notifications.items.len);
}

test "Workbench: user keybindings override defaults, honor when and removals" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const keybindings_path = try std.fmt.allocPrint(allocator, "{s}/keybindings.json", .{buffer[0..root_len]});
    defer allocator.free(keybindings_path);

    try writeKeybindingsFile(&tmp, io, keybindings_path, allocator,
        \\[
        \\  { "key": "ctrl+alt+g", "command": "workbench.action.showCommands" },
        \\  { "key": "ctrl+b", "command": "workbench.action.showCommands" },
        \\  { "key": "ctrl+alt+n", "command": "workbench.action.showCommands", "when": "editorTextFocus" },
        \\  { "key": "ctrl+alt+m", "command": "workbench.action.showCommands", "when": "!editorTextFocus" },
        \\  { "key": "ctrl+alt+u", "command": "" },
        \\  { "command": "-workbench.action.toggleSidebarVisibility" }
        \\]
    );

    const path = try seedFile(allocator, io, &tmp, "file.txt", "");
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setKeybindingsPaths(&.{keybindings_path});
    workbench.focusEditor();

    const ctrl_alt_g = ui.KeyEvent{ .key = .{ .char = 'g' }, .mods = .{ .ctrl = true, .alt = true } };
    try std.testing.expect(dispatchWindowShortcut(workbench, &ctrl_alt_g));
    try std.testing.expect(workbench.isQuickAccessOpen());
    try closeQuickAccess(workbench);

    // A user binding with the same chord as a default wins.
    var ctrl_b = ui.KeyEvent{ .key = .{ .char = 'b' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowShortcut(workbench, &ctrl_b));
    try std.testing.expect(workbench.isQuickAccessOpen());
    try closeQuickAccess(workbench);

    // `when` clauses use the shared context keys.
    const ctrl_alt_n = ui.KeyEvent{ .key = .{ .char = 'n' }, .mods = .{ .ctrl = true, .alt = true } };
    try std.testing.expect(dispatchWindowShortcut(workbench, &ctrl_alt_n));
    try std.testing.expect(workbench.isQuickAccessOpen());
    try closeQuickAccess(workbench);
    const ctrl_alt_m = ui.KeyEvent{ .key = .{ .char = 'm' }, .mods = .{ .ctrl = true, .alt = true } };
    try std.testing.expect(!dispatchWindowShortcut(workbench, &ctrl_alt_m));
    try std.testing.expect(!workbench.isQuickAccessOpen());

    // Empty-command user unbindings pass through without swallowing input.
    const ctrl_alt_u = ui.KeyEvent{ .key = .{ .char = 'u' }, .mods = .{ .ctrl = true, .alt = true } };
    try std.testing.expect(!dispatchWindowShortcut(workbench, &ctrl_alt_u));

    // Reloading applies removals: Ctrl+B no longer resolves globally.
    try writeKeybindingsFile(&tmp, io, keybindings_path, allocator,
        \\[
        \\  { "command": "-workbench.action.toggleSidebarVisibility" }
        \\]
    );
    try workbench.setKeybindingsPaths(&.{keybindings_path});
    try std.testing.expect(!dispatchWindowShortcut(workbench, &ctrl_b));
    try std.testing.expect(!dispatchWindowShortcut(workbench, &ctrl_alt_g));
}

test "Workbench: a menu opened before the first key uses the window shortcut" {
    const allocator = std.testing.allocator;
    const window = try TestWindow.init(allocator, std.testing.io, &.{}, 80, 8);
    defer window.deinit();
    const wb = window.workbench;
    const id = @import("../vs/platform/actions/common/actions.zig").MenuId{ .id = "test.window.shortcuts" };
    const command = "workbench.action.focusStatusBar";
    try wb.commands.menus.appendMenuItem(id, .{ .command = .{ .id = command, .title = "Focus Status Bar" } });
    var menu = try wb.menu_service.getMenuActions(allocator, id, wb.core.context_keys.getContext());
    defer menu.deinit();
    const item = @import("../vs/platform/actions/common/menuService.zig").MenuItemAction.from(menu.groups[0].actions[0]).?;
    const label = item.keybindingLabel() orelse return error.MissingShortcut;
    try std.testing.expect(label.len > 0);
    const global = try wb.window_keybindings.get();
    const resolved = (try global.service.lookupKeybinding(allocator, command, false)).?;
    try std.testing.expectEqualStrings(resolved.getLabel().?, label);
}

test "Workbench: Ctrl-Alt-S toggles status bar focus" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "focus.txt", "x");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 8);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    _ = try workbench.window_keybindings.get();
    const toggle = ui.KeyEvent{ .key = .{ .char = 's' }, .mods = .{ .ctrl = true, .alt = true } };
    var key = toggle;
    workbench.ui_window.document().dispatchEvent(&key);
    try std.testing.expect(key.default_prevented);
    try std.testing.expectEqual(Focus.statusbar, workbench.focus);
    key = toggle;
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &key, null));
    try std.testing.expect(key.default_prevented);
    try std.testing.expectEqual(Focus.editor, workbench.focus);
}

test "Workbench: editor keydown can cancel the original key and Tab before defaults" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, std.testing.io, &tmp, "keydown.txt", "alpha");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, std.testing.io, &.{path}, 70, 14);
    defer window.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(window.workbench, &out.writer);
    const tab = window.workbench.activeTab().?;
    const observer = struct {
        fn cancel(event: *ui.KeyEvent, calls: *usize) !void {
            if (event.default_prevented or event.propagation_stopped) return;
            calls.* += 1;
            event.preventDefault();
        }
    };
    var count: usize = 0;
    const listener = try tab.editor.on_did_key_down.listen(&count, observer.cancel);
    defer tab.editor.on_did_key_down.unlisten(listener);
    var key = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    const document = window.workbench.ui_window.document();
    _ = try window.workbench.window_keybindings.get();
    document.dispatchEvent(&key);
    try std.testing.expectEqual(document, key.document.?);
    try std.testing.expectEqual(document.focusedElement(), key.target);
    try std.testing.expect(key.default_prevented);
    try std.testing.expect(!window.workbench.quick_access.isOpen());
    try std.testing.expectEqual(1, count);
    const doc = window.workbench.ui_window.document();
    const focused = doc.focusedElement() orelse return error.ExpectedFocusedEditor;
    key.key = .tab;
    key.mods = .{};
    try std.testing.expect(tab.view.dispatchTabFocus(&key, .forward));
    try std.testing.expect(key.default_prevented);
    try std.testing.expectEqual(focused, doc.focusedElement().?);
    try std.testing.expectEqual(2, count);
}

test "workbench: unhandled keydown bubbles from a child to the window keybinding listener" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 70, 14);
    defer window.deinit();
    const workbench = window.workbench;
    _ = try workbench.window_keybindings.get();
    const doc = workbench.ui_window.document();
    const child = try doc.root.?.appendChild(try doc.createElement(.div));
    var ctrl_p = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!child.dispatchEvent(&ctrl_p));
    try std.testing.expect(workbench.isQuickAccessOpen());
}

test "workbench: global shortcuts dispatch through the keybinding registry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    var ctrl_p = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_p));
    try std.testing.expect(workbench.isQuickAccessOpen());

    // The open picker owns Ctrl+P for navigation.
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_p));
    try std.testing.expect(workbench.isQuickAccessOpen());
}

test "Workbench: starts a workspace file watcher for absolute folders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setWorkspaceFolders(&.{root});
    try std.testing.expect(workbench.contributions.getIfCreated(WorkspaceWatcher) == null);
    try restoreContributions(workbench);
    const watcher = workbench.contributions.getIfCreated(WorkspaceWatcher) orelse return error.MissingWatcher;
    try std.testing.expect(workbench.disk_resource_provider.client != null);
    const settings = try std.fs.path.join(allocator, &.{ root, "settings.json" });
    defer allocator.free(settings);
    try workbench.setUserSettingsPaths(&.{settings});
    try workbench.setWorkspaceFolders(&.{});
    try workbench.setWorkspaceFolders(&.{root});
    try std.testing.expectEqual(watcher, workbench.contributions.getIfCreated(WorkspaceWatcher).?);
}

test "Workbench: workspace watcher honors watcherExclude and watcherInclude" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".minecode");
    var settings = try tmp.dir.createFile(io, ".minecode/settings.json", .{});
    try settings.writeStreamingAll(
        io,
        "{\"files.watcherExclude\": {\"ignored/**\": true}, \"files.watcherInclude\": [\"included\"]}",
    );
    settings.close(io);
    try tmp.dir.createDirPath(io, "ignored");
    try tmp.dir.createDirPath(io, "included");

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setWorkspaceFolders(&.{root});
    try restoreContributions(workbench);

    const disk = &workbench.disk_resource_provider;
    const included = try std.fs.path.join(allocator, &.{ root, "included" });
    defer allocator.free(included);

    var found_root = false;
    var found_included = false;
    for (disk.watches.items) |entry| {
        const request = entry.owned.requests[0];
        const path = request.path;
        if (std.mem.eql(u8, path, root)) {
            found_root = true;
            const excludes = request.excludes;
            var has_custom = false;
            var has_default = false;
            for (excludes) |exclude| {
                if (std.mem.eql(u8, exclude, "ignored/**")) has_custom = true;
                if (std.mem.eql(u8, exclude, ".git/objects/**")) has_default = true;
            }
            try std.testing.expect(has_custom);
            try std.testing.expect(has_default);
        }
        if (std.mem.eql(u8, path, included)) found_included = true;
    }
    try std.testing.expect(found_root);
    try std.testing.expect(found_included);
}

test "Workbench: decoded divider drag resizes the split" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "sash_decoded_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "sash_decoded_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorRight");

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const first = workbench.part.root.kind.split.first;
    try std.testing.expect(!workbench.part.cell_borders);
    const boundary = first.rect.right().snap();
    try std.testing.expectEqual(@as(usize, 24), boundary);

    // Press on the gutter divider, drag it six cells right and release.
    var buf: [160]u8 = undefined;
    const seq = try std.fmt.bufPrint(
        &buf,
        "\x1b[<0;{d};3M\x1b[<32;{d};3M\x1b[<0;{d};3m",
        .{ boundary + 1, boundary + 7, boundary + 7 },
    );
    var items = try ui.input.decode(allocator, seq);
    defer items.deinit(allocator);
    for (items.items) |*item| {
        switch (item.*) {
            .key, .focus => return error.TestUnexpectedResult,
            .mouse => |*mouse| {
                if (dispatchCapturedPointer(workbench, mouse)) continue;
                if (workbench.quick_access.isOpen()) {
                    const doc = workbench.ui_window.document();
                    doc.dispatchMouse(doc.root.?, mouse);
                    continue;
                }
                _ = try workbench.ui_window.dispatchMouseAt(mouse);
            },
        }
    }

    try std.testing.expectEqual(@as(f64, 30.0 / 49.0), workbench.part.root.kind.split.ratio);
    try std.testing.expectEqual(@as(usize, 30), first.rect.w.snap());
    try std.testing.expect(workbench.part.active_sash == null);
}

test "Workbench: sash follows drag motion without button bits" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "sash_buttonless_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "sash_buttonless_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorRight");

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const first = workbench.part.root.kind.split.first;
    const boundary = first.rect.right().snap();

    const down = ui.MouseEvent{ .kind = .down, .x = boundary, .y = 2, .button = .left };
    try dispatchWindowPointer(workbench, down);
    try std.testing.expect(workbench.part.active_sash != null);

    // Mode 1003 terminals may report drag motion with button `none`; the
    // grabbed sash still follows the pointer instead of ending the drag.
    const move = ui.MouseEvent{ .kind = .move, .x = boundary + 6, .y = 2, .button = .none };
    try dispatchWindowPointer(workbench, move);
    try std.testing.expect(workbench.part.active_sash != null);
    try std.testing.expectEqual(@as(f64, 30.0 / 49.0), workbench.part.root.kind.split.ratio);

    const up = ui.MouseEvent{ .kind = .up, .x = boundary + 6, .y = 2, .button = .left };
    try dispatchWindowPointer(workbench, up);
    try std.testing.expect(workbench.part.active_sash == null);
}

test "Workbench: decoded divider drag resizes a vertical split" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "sash_vertical_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "sash_vertical_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorDown");

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const first = workbench.part.root.kind.split.first;
    try std.testing.expectEqual(@as(usize, 6), first.rect.bottom().snap());

    var buf: [160]u8 = undefined;
    const seq = try std.fmt.bufPrint(&buf, "\x1b[<0;3;7M\x1b[<32;3;10M\x1b[<0;3;10m", .{});
    var items = try ui.input.decode(allocator, seq);
    defer items.deinit(allocator);
    for (items.items) |*item| {
        switch (item.*) {
            .key, .focus => return error.TestUnexpectedResult,
            .mouse => |*mouse| {
                if (dispatchCapturedPointer(workbench, mouse)) continue;
                if (workbench.quick_access.isOpen()) {
                    const doc = workbench.ui_window.document();
                    doc.dispatchMouse(doc.root.?, mouse);
                    continue;
                }
                _ = try workbench.ui_window.dispatchMouseAt(mouse);
            },
        }
    }

    try std.testing.expectEqual(@as(f64, 9.0 / 12.0), workbench.part.root.kind.split.ratio);
    try std.testing.expectEqual(@as(usize, 9), first.rect.h.snap());
}

test "Workbench: Vim list keys navigate the breadcrumb picker" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The picker opens on `src`; directories sort first, then files by name.
    try tmp.dir.createDirPath(io, "src/dir");
    var inner = try tmp.dir.createFile(io, "src/dir/inner.ts", .{});
    inner.close(io);
    const path_a = try seedFile(allocator, io, &tmp, "src/a.ts", "a");
    defer allocator.free(path_a);
    for ([_][]const u8{ "b", "c", "d", "e", "f", "g", "h", "i", "j" }) |name| {
        const relative = try std.fmt.allocPrint(allocator, "src/{s}.ts", .{name});
        defer allocator.free(relative);
        var file = try tmp.dir.createFile(io, relative, .{});
        file.close(io);
    }
    const base = try tmp.dir.realPathFileAlloc(io, "src", allocator);
    defer allocator.free(base);
    const path_a_expected = try std.fs.path.join(allocator, &.{ base, "a.ts" });
    defer allocator.free(path_a_expected);
    const path_b = try std.fs.path.join(allocator, &.{ base, "b.ts" });
    defer allocator.free(path_b);
    const path_j = try std.fs.path.join(allocator, &.{ base, "j.ts" });
    defer allocator.free(path_j);
    const path_dir = try std.fs.path.join(allocator, &.{ base, "dir" });
    defer allocator.free(path_dir);
    const path_inner = try std.fs.path.join(allocator, &.{ base, "dir", "inner.ts" });
    defer allocator.free(path_inner);

    const window = try TestWindow.init(allocator, io, &.{path_a}, 90, 20);
    defer window.deinit();
    const wb = window.workbench;
    const keys = wb.context_keys.interface();
    try wb.commands.execute("breadcrumbs.focusAndSelect");
    try std.testing.expect(wb.breadcrumbs.pickerVisible());
    const picker = wb.breadcrumbs.picker.?.file.?;
    try std.testing.expectEqualStrings(path_a_expected, picker.selectedPath().?);
    // The picker tree is the registered focused list, so the shared list
    // bindings (and user keybindings) apply while it is open.
    try std.testing.expect(keys.getContextKeyValue("listFocus").boolean);
    try std.testing.expect(keys.getContextKeyValue("breadcrumbsPickerFocus").boolean);
    try std.testing.expect(wb.lists.lastFocusedList() != null);
    try std.testing.expect(wb.lists.lastFocusedList().?.focus.focused);
    const collapsed_count = picker.count();

    // The terminal decoder emits printable input as a one-character text run.
    var j = ui.KeyEvent{ .key = .{ .text = "j" } };
    wb.ui_window.document().dispatchEvent(&j);
    try std.testing.expectEqualStrings(path_b, picker.selectedPath().?);
    var k = ui.KeyEvent{ .key = .{ .text = "k" } };
    wb.ui_window.document().dispatchEvent(&k);
    try std.testing.expectEqualStrings(path_a_expected, picker.selectedPath().?);
    // The direct `Key.char` shape resolves through the same bindings.
    var char_j = ui.KeyEvent{ .key = .{ .char = 'j' } };
    wb.ui_window.document().dispatchEvent(&char_j);
    try std.testing.expectEqualStrings(path_b, picker.selectedPath().?);

    // `g g` is a real resolver chord and lands on the first row.
    var first_g = ui.KeyEvent{ .key = .{ .text = "g" } };
    var second_g = ui.KeyEvent{ .key = .{ .text = "g" } };
    wb.ui_window.document().dispatchEvent(&first_g);
    try std.testing.expect((try wb.window_keybindings.get()).inChordMode());
    wb.ui_window.document().dispatchEvent(&second_g);
    try std.testing.expect(!(try wb.window_keybindings.get()).inChordMode());
    try std.testing.expectEqualStrings(path_dir, picker.selectedPath().?);

    // `l` expands a folder; `j` enters it, `h` selects the parent and then
    // collapses it again, exactly like the Explorer's list bindings.
    var l = ui.KeyEvent{ .key = .{ .text = "l" } };
    wb.ui_window.document().dispatchEvent(&l);
    try std.testing.expectEqual(collapsed_count + 1, picker.count());
    wb.ui_window.document().dispatchEvent(&j);
    try std.testing.expectEqualStrings(path_inner, picker.selectedPath().?);
    var h = ui.KeyEvent{ .key = .{ .text = "h" } };
    wb.ui_window.document().dispatchEvent(&h);
    try std.testing.expectEqualStrings(path_dir, picker.selectedPath().?);
    wb.ui_window.document().dispatchEvent(&h);
    try std.testing.expectEqual(collapsed_count, picker.count());

    // `G` is the last row; `o` toggles the folder but never opens a file.
    var shift_g = ui.KeyEvent{ .key = .{ .text = "G" } };
    wb.ui_window.document().dispatchEvent(&shift_g);
    try std.testing.expectEqualStrings(path_j, picker.selectedPath().?);
    const tabs_before = wb.tabCount();
    var o = ui.KeyEvent{ .key = .{ .text = "o" } };
    wb.ui_window.document().dispatchEvent(&o);
    try std.testing.expectEqual(tabs_before, wb.tabCount());
    try std.testing.expect(wb.breadcrumbs.pickerVisible());
    try std.testing.expectEqualStrings(path_j, picker.selectedPath().?);
    wb.ui_window.document().dispatchEvent(&first_g);
    wb.ui_window.document().dispatchEvent(&second_g);
    wb.ui_window.document().dispatchEvent(&o);
    try std.testing.expectEqual(collapsed_count + 1, picker.count());
    wb.ui_window.document().dispatchEvent(&o);
    try std.testing.expectEqual(collapsed_count, picker.count());

    // Ctrl-D/Ctrl-U page through the registered list.
    wb.ui_window.document().dispatchEvent(&first_g);
    wb.ui_window.document().dispatchEvent(&second_g);
    var ctrl_d = ui.KeyEvent{ .key = .{ .char = 'd' }, .mods = .{ .ctrl = true } };
    wb.ui_window.document().dispatchEvent(&ctrl_d);
    const page_down_node = picker.tree.selectionNode().?;
    var page_down_index: usize = picker.count();
    for (0..picker.count()) |index| {
        if (picker.tree.renderedNode(index)) |node| {
            if (node == page_down_node) {
                page_down_index = index;
                break;
            }
        }
    }
    var ctrl_u = ui.KeyEvent{ .key = .{ .char = 'u' }, .mods = .{ .ctrl = true } };
    wb.ui_window.document().dispatchEvent(&ctrl_u);
    const page_up_node = picker.tree.selectionNode().?;
    var page_up_index: usize = picker.count();
    for (0..picker.count()) |index| {
        if (picker.tree.renderedNode(index)) |node| {
            if (node == page_up_node) {
                page_up_index = index;
                break;
            }
        }
    }
    try std.testing.expect(page_up_index < page_down_index);

    // A pasted "j" is text input and does not move the tree.
    wb.ui_window.document().dispatchEvent(&first_g);
    wb.ui_window.document().dispatchEvent(&second_g);
    wb.ui_window.document().dispatchEvent(&j);
    const before_paste = picker.tree.selectionNode().?;
    var pasted_j = ui.KeyEvent{ .key = .{ .text = "j" }, .from_paste = true };
    wb.ui_window.document().dispatchEvent(&pasted_j);
    try std.testing.expectEqual(before_paste, picker.tree.selectionNode().?);

    // `l` on a file opens it and leaves the list registration inert.
    wb.ui_window.document().dispatchEvent(&l);
    try std.testing.expect(!wb.breadcrumbs.pickerVisible());
    try std.testing.expect(!keys.getContextKeyValue("listFocus").boolean);
    try std.testing.expect(!keys.getContextKeyValue("breadcrumbsPickerFocus").boolean);
    if (wb.lists.lastFocusedList()) |list| try std.testing.expect(!list.focus.focused);
}

test "Workbench: Ctrl-W on a dirty tab opens the save confirmation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "ctrl-w.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.activeTab().?.ensureControllers();
    try workbench.activeTab().?.editor.insertText("x");

    var ctrl_w = ui.KeyEvent{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_w));
    try std.testing.expect(workbench.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());

    const Probe = struct {
        attempts: usize = 0,
        fn before(_: @import("../vs/workbench/services/lifecycle/common/lifecycle.zig").BeforeShutdownEvent, self: *@This()) !void {
            self.attempts += 1;
        }
    };
    var probe = Probe{};
    const listener = try workbench.lifecycle.on_before_shutdown.listenDisposable(&probe, Probe.before);
    defer listener.dispose();
    try workbench.host_api.reload();
    try workbench.host_api.shutdown();
    try std.testing.expectEqual(0, probe.attempts);
    try std.testing.expect(workbench.isDialogOpen());

    var escape = ui.KeyEvent{ .key = .escape };
    workbench.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!workbench.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
}

test "Workbench: Alt-Q quits clean through the lifecycle" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "clean.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.activeTab().?.ensureControllers();

    var did_shutdown = false;
    const Listener = struct {
        fn onDidShutdown(_: void, value: *bool) !void {
            value.* = true;
        }
    };
    _ = try workbench.core.on_did_shutdown.listen(&did_shutdown, Listener.onDidShutdown);

    const ctrl_q = ui.KeyEvent{ .key = .{ .char = 'q' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatchWindowShortcut(workbench, &ctrl_q));
    try std.testing.expect(!did_shutdown);
    const alt_q = ui.KeyEvent{ .key = .{ .char = 'q' }, .mods = .{ .alt = true } };
    try std.testing.expect(dispatchWindowShortcut(workbench, &alt_q));
    try std.testing.expect(!workbench.isDialogOpen());
    try std.testing.expect(workbench.lifecycle.will_shutdown);
    try std.testing.expect(did_shutdown);
    // The window closes; upstream never closes the open editors itself.
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
}

test "Workbench: quit binding respects user overrides while quick access is open" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "keybindings.json",
        \\[
        \\  { "key": "alt+q", "command": "-workbench.action.quit" },
        \\  { "key": "alt+x", "command": "workbench.action.quit" }
        \\]
    );
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{}, 70, 14);
    defer window.deinit();
    const workbench = window.workbench;
    try workbench.setKeybindingsPaths(&.{path});
    try workbench.commands.execute("workbench.action.showCommands");
    try std.testing.expect(workbench.isQuickAccessOpen());
    const alt_q = ui.KeyEvent{ .key = .{ .char = 'q' }, .mods = .{ .alt = true } };
    // The picker consumes the former binding and stays open.
    try std.testing.expect(dispatchWindowKey(workbench, &alt_q));
    try std.testing.expect(!workbench.lifecycle.will_shutdown);
    try std.testing.expect(workbench.isQuickAccessOpen());
    // Reload can invalidate the resolver while the picker owns capture.
    try workbench.window_keybindings.updateResolver();
    try std.testing.expect(workbench.window_keybindings.current == null);
    const alt_x = ui.KeyEvent{ .key = .{ .char = 'x' }, .mods = .{ .alt = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &alt_x));
    try std.testing.expect(workbench.lifecycle.will_shutdown);
}

test "Workbench: quit waits for an explicit save before asking about dirty files" {
    try verifyQuitWithPendingSave(false);
    try verifyQuitWithPendingSave(true);
}

fn verifyQuitWithPendingSave(edit_after_write: bool) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "quit_pending.txt", "alpha");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    try editor.insertText("x");
    const Edit = struct {
        fn afterSave(context: *anyopaque, saved: anyerror!bool) void {
            if (!(saved catch false)) return;
            const workbench: *Workbench = @ptrCast(@alignCast(context));
            workbench.activeTab().?.editor.insertText("y") catch unreachable;
        }
    };
    try editor.document.requestSave(if (edit_after_write) .{ .context = wb, .complete = Edit.afterSave } else null);
    try std.testing.expect(editor.document.hasPendingSave());
    try wb.commands.execute("workbench.action.quit");
    try std.testing.expect(!wb.isDialogOpen());
    if (edit_after_write) {
        try waitForSaveCompletion(wb, .next_dialog);
        try std.testing.expect(!wb.lifecycle.will_shutdown);
        try std.testing.expect(editor.isDirty());
        var escape = ui.KeyEvent{ .key = .escape };
        wb.ui_window.document().dispatchEvent(&escape);
        try std.testing.expect(escape.default_prevented);
    } else {
        try waitForSaveCompletion(wb, .quit);
    }
    const saved = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024));
    defer allocator.free(saved);
    try std.testing.expectEqualStrings("xalpha", saved);
}

test "Workbench: Quit Minecode confirms one dirty tab and saves on shutdown" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "quit_one.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.activeTab().?.ensureControllers();

    try workbench.activeTab().?.editor.insertText("x");
    try workbench.commands.execute("workbench.action.quit");
    try std.testing.expect(workbench.isDialogOpen());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const dialog_text = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(dialog_text);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "Do you want to save the changes") != null);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "quit_one.txt?") != null);

    // Cancel vetoes the shutdown and keeps the dirty tab.
    var escape = ui.KeyEvent{ .key = .escape };
    workbench.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!workbench.lifecycle.will_shutdown);
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(workbench.activeTab().?.editor.isDirty());

    // Save All resolves the lifecycle's final before-shutdown veto.
    try workbench.commands.execute("workbench.action.quit");
    try std.testing.expect(workbench.isDialogOpen());
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(enter.default_prevented);
    try waitForSaveCompletion(workbench, .quit);
    try std.testing.expect(!workbench.isDialogOpen());
    try std.testing.expect(workbench.lifecycle.will_shutdown);
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(!workbench.activeTab().?.editor.isDirty());

    const saved = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024));
    defer allocator.free(saved);
    try std.testing.expectEqualStrings("xalpha", saved);
}

test "Workbench: Quit Minecode lists every dirty tab and Don't Save reverts on shutdown" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "quit_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "quit_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(0);
    try workbench.activeTab().?.editor.insertText("a");
    try workbench.group_actions.activateIndex(1);
    try workbench.activeTab().?.editor.insertText("b");

    try workbench.commands.execute("workbench.action.quit");
    try std.testing.expect(workbench.isDialogOpen());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const dialog_text = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(dialog_text);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "following 2 files?") != null);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "quit_a.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "quit_b.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "Save All") != null);

    // Down moves focus to Don't Save; Enter reverts both copies and allows the
    // shutdown. Upstream does not close the editors as part of the window close.
    var down = ui.KeyEvent{ .key = .down };
    workbench.ui_window.document().dispatchEvent(&down);
    try std.testing.expect(down.default_prevented);
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(enter.default_prevented);
    try std.testing.expect(workbench.lifecycle.will_shutdown);
    try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
    try std.testing.expectEqual(@as(usize, 0), workbench.workingCopyService().modifiedCount());

    const saved_a = try Io.Dir.cwd().readFileAlloc(io, path_a, allocator, .limited(1024));
    defer allocator.free(saved_a);
    const saved_b = try Io.Dir.cwd().readFileAlloc(io, path_b, allocator, .limited(1024));
    defer allocator.free(saved_b);
    try std.testing.expectEqualStrings("alpha", saved_a);
    try std.testing.expectEqualStrings("beta", saved_b);
}

test "Workbench: LSP navigation, references and symbol picker" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "lsp/sample.ts",
        \\const value = 1;
        \\value;
        \\value;
    );
    defer allocator.free(path);

    const Fake = struct {
        fn definition(_: *anyopaque, allocator_: Allocator, model: ITextModel, _: Position, _: CancellationToken) ![]languages.LocationLink {
            const uri = try std_uri.resourceKey(allocator_, model.uri());
            const links = try allocator_.alloc(languages.LocationLink, 1);
            const range = Range.init(2, 1, 2, 6);
            links[0] = .{ .uri = uri, .range = range, .target_selection_range = range };
            return links;
        }
        fn references(_: *anyopaque, allocator_: Allocator, model: ITextModel, _: Position, _: languages.ReferenceContext, _: CancellationToken) ![]languages.Location {
            const uri = try std_uri.resourceKey(allocator_, model.uri());
            const locations = try allocator_.alloc(languages.Location, 2);
            locations[0] = .{ .uri = try allocator_.dupe(u8, uri), .range = Range.init(1, 1, 1, 6) };
            locations[1] = .{ .uri = try allocator_.dupe(u8, uri), .range = Range.init(2, 1, 2, 6) };
            allocator_.free(uri);
            return locations;
        }
        fn symbols(context: *anyopaque, allocator_: Allocator, model: ITextModel, _: CancellationToken) ![]languages.DocumentSymbol {
            const requests: *usize = @ptrCast(@alignCast(context));
            requests.* += 1;
            _ = model;
            const result = try allocator_.alloc(languages.DocumentSymbol, 1);
            result[0] = .{
                .name = try allocator_.dupe(u8, "value"),
                .kind = 13,
                .range = Range.init(1, 1, 3, 6),
                .selection_range = Range.init(2, 1, 2, 6),
            };
            return result;
        }
    };

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try eventuallyContributions(workbench);
    try workbench.language_extensions.enable();
    const features = workbench.language_extensions.features.?;
    var context: usize = 0;
    const definition_registration = try features.definition_provider.register(.{ .language = "*" }, .{
        .context = &context,
        .provide_definition = Fake.definition,
    });
    defer definition_registration.dispose();
    const reference_registration = try features.reference_provider.register(.{ .language = "*" }, .{
        .context = &context,
        .provide_references = Fake.references,
    });
    defer reference_registration.dispose();
    const symbol_registration = try features.document_symbol_provider.register(.{ .language = "*" }, .{
        .context = &context,
        .display_name = "fake",
        .provide_document_symbols = Fake.symbols,
    });
    defer symbol_registration.dispose();

    const tab = workbench.activeTab().?;
    try tab.editor.setCursorPosition(Position.init(3, 1));
    try std.testing.expect(try workbench.symbol_navigation.runEditorCommand(&@import("../vs/editor/contrib/gotoSymbol/browser/goToCommands.zig").definition));
    try std.testing.expectEqual(@as(usize, 2), tab.editor.modelCursorPosition().lineNumber);

    const editor = tab.editor;
    editor.onBeforeInteractionEvent();
    var frame: std.Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();
    try renderFrame(workbench, &frame.writer);
    const hit = @import("../vs/editor/browser/editorBrowser.zig").MouseTarget{ .type = .content_text, .position = Position.init(3, 2) };
    var press = ui.MouseEvent{ .kind = .down, .button = .left, .mods = .{ .ctrl = true } };
    var release = ui.MouseEvent{ .kind = .up, .button = .left, .mods = .{ .ctrl = true } };
    try editor.setCursorPosition(Position.init(3, 1));
    try editor.on_did_mouse_event.fire(.{ .target = hit, .event = &press });
    try editor.on_did_mouse_event.fire(.{ .target = .{ .type = .content_text, .position = Position.init(1, 3) }, .event = &release });
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
    try editor.on_did_mouse_event.fire(.{ .target = hit, .event = &press });
    try editor.on_did_mouse_event.fire(.{ .target = hit, .event = &release });
    try std.testing.expect(release.default_prevented);
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
    try editor.setSelections(&.{@import("../vs/editor/common/core/selection.zig").Selection.init(3, 1, 3, 6)});
    var right = ui.MouseEvent{ .kind = .down, .button = .right, .x = 4, .y = 2 };
    try editor.on_did_mouse_event.fire(.{ .target = hit, .event = &right });
    try std.testing.expect(right.default_prevented and workbench.context_menu_service.current != null);
    try std.testing.expect(!editor.getSelection().isEmpty());
    try chooseContextMenuItem(workbench, "Go to Definition");
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
    try workbench.commands.execute("editor.action.showContextMenu");
    try std.testing.expect(workbench.context_menu_service.current != null);
    var wheel = ui.MouseEvent{ .kind = .wheel, .delta_y = 1 };
    try editor.on_did_mouse_event.fire(.{ .target = hit, .event = &wheel });
    try std.testing.expect(workbench.context_menu_service.current == null);

    const pane = @import("../vs/workbench/services/outline/browser/outline.zig").OutlineEditor{
        .context = tab,
        .control = tab.editor,
        .resource = path,
        .language_id = tab.editor.languageId(),
    };
    const outlines = try workbench.instantiation.invokeFunction(outline_mod.getOutlineService, .{});
    const outline = (try outlines.createOutline(pane, .OutlinePane)).?;
    defer outline.dispose();
    const breadcrumbs = (try outlines.createOutline(pane, .Breadcrumbs)).?;
    defer breadcrumbs.dispose();
    try std.testing.expect(!outline.is_empty);
    try std.testing.expect(breadcrumbs.config.collapse_by_default);
    try std.testing.expect(!outline.config.collapse_by_default);
    const control = workbench.editor_api.activeTextEditorControl() orelse return error.MissingTextControl;
    try std.testing.expect(control == .code);
    try std.testing.expect(control.getCodeEditor().?.context == tab.editor.interface().context);
    try std.testing.expect(try workbench.commands.platform.execute("workbench.action.gotoSymbol"));
    try std.testing.expect(workbench.quick_access.isOpen());
    try std.testing.expectEqual(@as(usize, 1), context);
    const picker = workbench.quick_access.inputService().pickerRef();
    try std.testing.expectEqual(@as(usize, 1), picker.items.items.len);
    try std.testing.expect(workbench.symbol_quick_access.editor_listener != null);
    picker.accept();
    try std.testing.expect(workbench.symbol_quick_access.editor_listener == null);
    try std.testing.expectEqual(@as(usize, 2), tab.editor.modelCursorPosition().lineNumber);

    try tab.editor.setCursorPosition(Position.init(3, 1));
    try std.testing.expect(try workbench.symbol_navigation.runEditorCommand(&@import("../vs/editor/contrib/gotoSymbol/browser/goToCommands.zig").go_to_references));
    try std.testing.expect(!workbench.quick_access.isOpen());
    const References = @import("../vs/editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController;
    const reference_controller = tab.editor.getContribution(References).?;
    try std.testing.expect(reference_controller.widget != null);
    try std.testing.expectEqualStrings("sample.ts", reference_controller.widget.?.peek.title);
    try std.testing.expectEqualStrings("References (2)", reference_controller.widget.?.peek.meta);
    try std.testing.expectEqual(@as(usize, 2), reference_controller.model.?.references.len);
    try std.testing.expectEqual(@as(usize, 2), reference_controller.getFocusedReference().?.range().startLineNumber);
    try workbench.commands.execute("closeReferenceSearch");
    try std.testing.expect(reference_controller.widget == null);
    try std.testing.expectEqual(@as(usize, 3), tab.editor.modelCursorPosition().lineNumber);

    try tab.editor.setCursorPosition(Position.init(3, 1));
    try workbench.commands.execute("references-view.findReferences");
    try std.testing.expect(workbench.quick_access.isOpen());
    const reference_picker = workbench.quick_access.inputService().pickerRef();
    try std.testing.expectEqual(@as(usize, 3), reference_picker.items.items.len);
    reference_picker.accept();
    try workbench.commands.execute("references-view.pickFromHistory");
    try std.testing.expectEqualStrings("value", picker.items.items[0].item.label);
    picker.accept();
    try std.testing.expectEqual(@as(usize, 3), reference_picker.items.items.len);
    reference_picker.accept();
    try std.testing.expectEqual(@as(usize, 1), workbench.references_view.history.entries.items.len);
    try workbench.commands.execute("references-view.clearHistory");
    try std.testing.expectEqual(@as(usize, 0), workbench.references_view.history.entries.items.len);

    try std.testing.expect(try workbench.commands.platform.execute("editor.action.showHover"));
    // A language with other providers but no hover provider must not synthesize a hover.
    try std.testing.expect(!tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isVisible());
}

test "Workbench: LSP no-result message keeps the word" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "lsp/empty.ts", "value");
    defer allocator.free(path);

    const Fake = struct {
        fn empty(_: *anyopaque, _: Allocator, _: ITextModel, _: Position, _: CancellationToken) ![]languages.LocationLink {
            return &.{};
        }
    };

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.language_extensions.enable();
    const features = workbench.language_extensions.features.?;
    var context: u8 = 0;
    const registration = try features.definition_provider.register(.{ .language = "*" }, .{
        .context = &context,
        .provide_definition = Fake.empty,
    });
    defer registration.dispose();

    try std.testing.expect(!(try workbench.symbol_navigation.runEditorCommand(&@import("../vs/editor/contrib/gotoSymbol/browser/goToCommands.zig").definition)));
    try std.testing.expect(std.mem.indexOf(u8, workbench.activeTab().?.editor.message(), "No definition found for 'value'") != null);
}

test "Workbench: F12 and Shift+F12 dispatch through keybindings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "lsp/keys.ts",
        \\\alpha
        \\\beta
    );
    defer allocator.free(path);

    const Fake = struct {
        fn definition(_: *anyopaque, allocator_: Allocator, model: ITextModel, _: Position, _: CancellationToken) ![]languages.LocationLink {
            const uri = try std_uri.resourceKey(allocator_, model.uri());
            const links = try allocator_.alloc(languages.LocationLink, 1);
            links[0] = .{ .uri = uri, .range = Range.init(2, 1, 2, 5), .target_selection_range = Range.init(2, 1, 2, 5) };
            return links;
        }
        fn references(_: *anyopaque, allocator_: Allocator, model: ITextModel, _: Position, _: languages.ReferenceContext, _: CancellationToken) ![]languages.Location {
            const uri = try std_uri.resourceKey(allocator_, model.uri());
            const locations = try allocator_.alloc(languages.Location, 2);
            locations[0] = .{ .uri = try allocator_.dupe(u8, uri), .range = Range.init(1, 1, 1, 5) };
            locations[1] = .{ .uri = try allocator_.dupe(u8, uri), .range = Range.init(2, 1, 2, 5) };
            allocator_.free(uri);
            return locations;
        }
    };

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.language_extensions.enable();
    const features = workbench.language_extensions.features.?;
    var context: u8 = 0;
    const definition_registration = try features.definition_provider.register(.{ .language = "*" }, .{
        .context = &context,
        .provide_definition = Fake.definition,
    });
    defer definition_registration.dispose();
    const reference_registration = try features.reference_provider.register(.{ .language = "*" }, .{
        .context = &context,
        .provide_references = Fake.references,
    });
    defer reference_registration.dispose();

    const tab = workbench.activeTab().?;
    var f12 = ui.KeyEvent{ .key = .f12 };
    try std.testing.expect(dispatchWindowKey(workbench, &f12));
    try std.testing.expectEqual(@as(usize, 2), tab.editor.modelCursorPosition().lineNumber);

    try tab.editor.setCursorPosition(Position.init(1, 1));
    var shift_f12 = ui.KeyEvent{ .key = .f12, .mods = .{ .shift = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &shift_f12));
    try std.testing.expect(!workbench.quick_access.isOpen());
    const References = @import("../vs/editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController;
    const controller = tab.editor.getContribution(References).?;
    try std.testing.expect(controller.widget != null);
    try std.testing.expectEqual(@as(usize, 2), controller.model.?.references.len);
    try std.testing.expectEqualStrings("References (2)", controller.widget.?.peek.meta);
    try workbench.commands.execute("closeReferenceSearch");
    try std.testing.expect(controller.widget == null);
}

test "Workbench: wheel scrolls the terminal viewport without moving focus" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
    try workbench.terminal_controller.attachService(service);
    workbench.terminal_controller.newTerminal() catch |err| switch (err) {
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };

    const instance = service.at(0).?;
    try std.testing.expect(instance.view_focused);
    const content = workbench.terminal_controller.tabbed_view.layoutForService(workbench.geometry().panelRect(), service).terminal;
    const local_rect = ui.Rect.fromFloats(0, 0, content.floatW(), content.floatH());

    var frame = std.Io.Writer.Allocating.init(allocator);
    defer frame.deinit();
    instance.emulator.feed("\x1b[2;3H");
    try renderFrame(workbench, &frame.writer);
    try std.testing.expectEqual(ui.screen.TextCursor{
        .col = content.x.snap() + 2,
        .row = content.y.snap() + 1,
        .shape = .block,
    }, workbench.ui_window.textCursor().?);
    instance.emulator.feed("\x1b[?25l");
    try renderFrame(workbench, &frame.writer);
    try std.testing.expect(workbench.ui_window.resolveCursor() == null);
    instance.emulator.feed("\x1b[?25h\x1b[H");

    var line_buffer: [64]u8 = undefined;
    var index: usize = 0;
    while (index < 60) : (index += 1) {
        const line = try std.fmt.bufPrint(&line_buffer, "line-{d}\r\n", .{index});
        instance.emulator.feed(line);
    }

    var terminal_window = try ui.Window.init(allocator, .{ .cols = content.w.snap(), .rows = content.h.snap() });
    defer terminal_window.deinit();
    try terminal_view.paint(&instance.emulator, &terminal_window, local_rect);
    const active_top = try terminal_window.grid().rowText(allocator, 0);
    defer allocator.free(active_top);

    // Wheel-up over the content scrolls into the scrollback but must not steal
    // keyboard focus from the editor.
    workbench.setFocus(.editor);
    try std.testing.expect(!instance.view_focused);
    var wheel_up = ui.MouseEvent{
        .kind = .wheel,
        .x = content.x.snap() + 1,
        .y = content.y.snap() + 1,
        .delta_y = -3,
    };
    _ = try workbench.ui_window.dispatchMouseAt(&wheel_up);
    try std.testing.expect(wheel_up.default_prevented);
    try std.testing.expect(workbench.focus == .editor);
    try terminal_view.paint(&instance.emulator, &terminal_window, local_rect);
    const scrolled_top = try terminal_window.grid().rowText(allocator, 0);
    defer allocator.free(scrolled_top);
    try std.testing.expect(!std.mem.eql(u8, active_top, scrolled_top));

    // Wheel-down returns to the active viewport.
    var wheel_down = ui.MouseEvent{
        .kind = .wheel,
        .x = content.x.snap() + 1,
        .y = content.y.snap() + 1,
        .delta_y = 3,
    };
    _ = try workbench.ui_window.dispatchMouseAt(&wheel_down);
    try std.testing.expect(wheel_down.default_prevented);
    try terminal_view.paint(&instance.emulator, &terminal_window, local_rect);
    const returned_top = try terminal_window.grid().rowText(allocator, 0);
    defer allocator.free(returned_top);
    try std.testing.expectEqualStrings(active_top, returned_top);

    // A click focuses the terminal; the wheel alone does not.
    var click = ui.MouseEvent{
        .kind = .down,
        .button = .left,
        .x = content.x.snap() + 1,
        .y = content.y.snap() + 1,
    };
    _ = try workbench.ui_window.dispatchMouseAt(&click);
    try std.testing.expect(click.default_prevented);
    try std.testing.expect(workbench.focus == .panel);
    try std.testing.expect(workbench.panel_part.hasCompositeFocus(TERMINAL_CONTAINER_ID));
    try std.testing.expect(instance.view_focused);
}

fn collectImageNodes(node: *ui.Node, out: []*ui.Node, count: *usize) void {
    if (node.isElement() and node.tag() == .img and node.imageContent() != null and count.* < out.len) {
        out[count.*] = node;
        count.* += 1;
    }
    var child = node.firstChild();
    while (child) |next| : (child = next.nextSibling()) collectImageNodes(next, out, count);
}

test "Workbench: extension detail shows README images" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The extension-detail webview allows `img-src https: data:` only, so a
    // data URL is the deterministic displayable source in a test.
    const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(test_png_1x1.len));
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, &test_png_1x1);
    const image_url = try std.fmt.allocPrint(allocator, "data:image/png;base64,{s}", .{encoded});
    defer allocator.free(image_url);
    // Two 2x2 frames, repeating. Place it below the initial viewport.
    const gif_url = "data:image/gif;base64,R0lGODlhAgACAIEAAP8AAAD/AAAA/////yH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAgACAAACBARDcQUAIfkEABkAAAAsAAAAAAIAAgAAAgQURzAFADs=";
    const readme = try std.fmt.allocPrint(allocator,
        \\# Image guide
        \\
        \\- <img src="{s}" alt="shot" width=16 height=16/> <a href="https://example.com/linux">Linux</a> `Ctrl+P`
        \\
        \\![local](shot.png)
        \\
        \\- Step 1
        \\- Step 2
        \\- Step 3
        \\- Step 4
        \\- Step 5
        \\- Step 6
        \\- Step 7
        \\- Step 8
        \\- Step 9
        \\- Step 10
        \\- Step 11
        \\- Step 12
        \\
        \\![walkthrough]({s})
    , .{ image_url, gif_url });
    defer allocator.free(readme);

    try tmp.dir.createDirPath(io, "system");
    try tmp.dir.createDirPath(io, "user/pub.image-ext-1.0.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.image-ext-1.0.0/package.json", .data =
        \\{"name":"image-ext","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"Image Ext","description":"Image extension.","icon":"shot.png"}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.image-ext-1.0.0/README.md", .data = readme });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.image-ext-1.0.0/shot.png", .data = &test_png_1x1 });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_length = try tmp.dir.realPath(io, &path_buffer);
    const root = try allocator.dupe(u8, path_buffer[0..path_length]);
    defer allocator.free(root);
    const system_dir = try std.fs.path.join(allocator, &.{ root, "system" });
    defer allocator.free(system_dir);
    const user_dir = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user_dir);

    var enablement = try extensions_enablement.ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    var service = try extensions_service_mod.ExtensionsWorkbenchService.init(allocator, io, .{
        .system_location = system_dir,
        .user_location = user_dir,
        .enablement = enablement,
    });
    defer service.deinit();

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.setExtensionsService(service);

    const detail_mod = @import("../vs/workbench/contrib/extensions/browser/extensionEditor.zig");
    try detail_mod.openExtension(&workbench.editor_opening, service, "pub.image-ext");
    pumpOpenForTests(workbench);
    const detail = detail_mod.fromTab(workbench.activeTab() orelse return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;

    // Before the terminal image probe the Markdown alt text is laid out and no
    // image cells are reserved.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(detail.content_layout != null);
    try std.testing.expectEqual(@as(usize, 0), detail.content_layout.?.images.len);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "shot") != null);
    const logo = detail.template.?.icon_widget.image;
    try std.testing.expect(logo.imageContent() == null);
    const grid_before = workbench.ui_window.grid();
    const bullet = std.mem.indexOfScalar(u32, grid_before.cluster, '•') orelse return error.MissingListMarker;
    const marker_x = bullet % grid_before.cols;

    // The protocol and cell-size change invalidates the pane through the
    // registered-pane hook, which re-syncs the store and reserves the rows.
    terminal_workbench.setImageProtocol(workbench, .unicode_placeholders);
    terminal_workbench.setCellPixelSize(workbench, 8, 16);
    out.clearRetainingCapacity();
    for (0..2000) |_| {
        while (workbench.window_events.nextTimeout(time_compat.milliTimestamp(std.testing.io), 1) == 0) _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        try renderFrame(workbench, &out.writer);
        if (logo.imageContent() == null or (ui.image_decode.magickwand_available and detail.content_layout.?.images.len < 2)) {
            try io.sleep(.fromMilliseconds(1), .awake);
            continue;
        }
        if (std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null) break;
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null);

    // The README's data image is reserved in the row layout and published as
    // the ui replaced `img` element; the local relative image stays alt text
    // because the detail webview's CSP only allows `https:` and `data:`.
    try std.testing.expect(detail.content_layout != null);
    try std.testing.expectEqual(@as(usize, if (ui.image_decode.magickwand_available) 2 else 1), detail.content_layout.?.images.len);
    const placement = detail.content_layout.?.images[0];
    try std.testing.expectEqualStrings(image_url, placement.url);
    try std.testing.expectEqual(2, placement.cols);
    try std.testing.expectEqual(1, placement.rows);
    try std.testing.expect(detail.images.entryForSrc(image_url) != null);
    var image_node_list: [4]*ui.Node = undefined;
    var image_nodes: usize = 0;
    // The header may use a local manifest icon. The README referencing the
    // very same file must still show alt text under its webview image policy.
    try std.testing.expect(logo.imageContent() != null);
    const logo_rect = logo.boundingRect();
    try std.testing.expectEqual(8, logo_rect.w.snap());
    try std.testing.expectEqual(4, logo_rect.h.snap());
    const logo_grid = workbench.ui_window.grid();
    try std.testing.expectEqual(ui.image.placeholder_codepoint, logo_grid.cluster[logo_grid.index(logo_rect.x.snap(), logo_rect.y.snap())]);
    collectImageNodes(detail.template.?.content, &image_node_list, &image_nodes);
    try std.testing.expectEqual(@as(usize, 1), image_nodes);
    const candidate = image_node_list[0];
    try std.testing.expectEqual(@as(f64, @floatFromInt(placement.cols)), candidate.boundingRect().floatW());
    try std.testing.expectEqual(@as(f64, @floatFromInt(placement.rows)), candidate.boundingRect().floatH());
    const grid = workbench.ui_window.grid();
    const x = candidate.boundingRect().x.snap();
    const y = candidate.boundingRect().y.snap();
    try std.testing.expectEqual(marker_x, x - 2);
    try std.testing.expectEqual(@as(u32, '•'), grid.cluster[grid.index(x - 2, y)]);
    for (0..2) |col| try std.testing.expectEqual(ui.image.placeholder_codepoint, grid.cluster[grid.index(x + col, y)]);
    for (" Linux Ctrl+P", 0..) |ch, col| try std.testing.expectEqual(ch, grid.cluster[grid.index(x + 2 + col, y)]);
    try std.testing.expect(grid.attrs[grid.index(x + 3, y)] & ui.cell.Attr.underline != 0);

    // Changing the cell metrics alone must reflow the same README. The
    // authored icon is now three columns by two rows, then one cell.
    terminal_workbench.setCellPixelSize(workbench, 6, 12);
    try renderFrame(workbench, &out.writer);
    const small_cells = detail.content_layout.?.images[0];
    try std.testing.expectEqual(3, small_cells.cols);
    try std.testing.expectEqual(2, small_cells.rows);
    try std.testing.expectEqualStrings("https://example.com/linux", detail.content_layout.?.linkAt(small_cells.row + 1, small_cells.col + 4).?);
    terminal_workbench.setCellPixelSize(workbench, 18, 36);
    try renderFrame(workbench, &out.writer);
    const large_cells = detail.content_layout.?.images[0];
    try std.testing.expectEqual(1, large_cells.cols);
    try std.testing.expectEqual(1, large_cells.rows);
    try std.testing.expectEqualStrings("https://example.com/linux", detail.content_layout.?.linkAt(large_cells.row, large_cells.col + 2).?);

    if (!ui.image_decode.magickwand_available) return;
    const gif = detail.images.entryForSrc(gif_url) orelse return error.MissingGif;
    try std.testing.expect(!gif.uploaded and !gif.animation_started);
    const body = detail.body.?.boundingRect();
    out.clearRetainingCapacity();
    for (0..16) |_| {
        var wheel = ui.MouseEvent{ .kind = .wheel, .x = body.x.snap() + 1, .y = body.y.snap() + 1, .delta_y = 3 };
        _ = try workbench.ui_window.dispatchMouseAt(&wheel);
        try renderFrame(workbench, &out.writer);
        if (gif.uploaded) break;
    }
    try std.testing.expect(detail.scroll > 0 and gif.uploaded);
    for (0..2000) |_| {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        if (gif.animation_complete) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(1, std.mem.count(u8, out.written(), "a=f,f=100,r=1,"));
    try std.testing.expect(std.mem.indexOfScalar(u32, workbench.ui_window.grid().cluster, ui.image.placeholder_codepoint) != null);
}

test "startup opens files at the laid-out pane width with one wrapping pass" {
    const allocator = std.testing.allocator;
    const wb_window = try TestWindow.initWithOptions(allocator, std.testing.io, &.{}, 140, 44, .{ .initial_workspace_folders = &.{"."} }, null);
    const wb = wb_window.workbench;
    defer wb_window.deinit();
    try wb.prepareSidebarFromWorkspace();
    try wb.layout.initializeSidebarVisibility(null);
    try wb.openPath("src/vs/workbench/electron-browser/terminalWorkbench.zig");
    try wb.layout.restoreParts(null, &wb.part.when_restored);
    const editor = wb.activeTab().?.editor;
    const pane = wb.activePane().?;
    try std.testing.expectEqual(pane.panes.page_position.?.width, editor.screen_width);
    try std.testing.expect(editor.screen_width < wb.cols);
    try std.testing.expectEqual(@as(usize, 1), editor.view_lines.rebuildAllCount());
}

test "terminal F1 executes ShowAllCommandsAction through quick input" {
    const workbench_window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    var pending = try ui.input.decodeWithRemainder(std.testing.allocator, "\x1bO");
    defer pending.items.deinit(std.testing.allocator);
    try std.testing.expectEqual(0, pending.consumed);
    for ([_][]const u8{ "\x1bOP", "\x1b[11~" }) |sequence| {
        var decoded = try ui.input.decodeKeys(std.testing.allocator, sequence);
        defer decoded.deinit(std.testing.allocator);
        try std.testing.expectEqual(1, decoded.items.len);
        try std.testing.expect(dispatchWindowKey(workbench, &decoded.items[0]));
        try std.testing.expect(workbench.isQuickAccessOpen());
        try std.testing.expectEqualStrings(">", workbench.quick_access.controller.pickerRef().value.items);
        workbench.quick_access.controller.hide();
    }
}

test "command palette preserves registration order, metadata and editor preconditions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "palette.txt", "palette");
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    // ShowMultipleEditorTabsAction is disabled in the default mode,
    // including before the first editor opens.
    try std.testing.expectEqualStrings("multiple", workbench.context_keys.getValue("config.workbench.editor.showTabs").string);
    const source = workbench.commands.source();
    const empty = try source.get_picks(source.context, allocator);
    defer allocator.free(empty);
    try workbench.openPath(path);
    const editing = try source.get_picks(source.context, allocator);
    defer allocator.free(editing);
    var snapshot: std.Io.Writer.Allocating = .init(allocator);
    defer snapshot.deinit();
    var empty_index: usize = 0;
    var editing_index: usize = 0;
    var commands_iter = workbench.commands.platform.iterator();
    while (commands_iter.next()) |command| {
        const registration = workbench.commands.getRegistration(command.id) orelse continue;
        const descriptor = registration.descriptor;
        if (descriptor.category) |category| {
            if (category.len > 0 and std.mem.startsWith(u8, descriptor.title, category)) {
                try std.testing.expect(!std.mem.startsWith(u8, descriptor.title[category.len..], ":"));
            }
        }
        const in_empty = empty_index < empty.len and std.mem.eql(u8, empty[empty_index].command_id, command.id);
        const in_editing = editing_index < editing.len and std.mem.eql(u8, editing[editing_index].command_id, command.id);
        const menu_item = workbench.commands.menus.getMenuItemPtr(@import("../vs/platform/actions/common/actions.zig").menu_ids.CommandPalette, command.id);
        const has_precondition = descriptor.precondition != null or (menu_item != null and menu_item.?.command.precondition != null);
        const entry = .{ command.id, descriptor.title, descriptor.category orelse "", descriptor.tooltip orelse "", registration.isInPalette(), registration.requires_editor, has_precondition, in_empty, in_editing };
        try std.json.Stringify.value(entry, .{}, &snapshot.writer);
        try snapshot.writer.writeByte('\n');
        empty_index += @intFromBool(in_empty);
        editing_index += @intFromBool(in_editing);
    }
    try std.testing.expectEqual(empty.len, empty_index);
    try std.testing.expectEqual(editing.len, editing_index);
    const fixture = @embedFile("fixtures/workbench-palette.jsonl");
    const mac_open = "[\"workbench.action.files.openFileFolder\",\"Open...\",\"File\",\"\",true,false,false,true,true]\n";
    const without_mac = try std.mem.replaceOwned(u8, allocator, fixture, mac_open, if (@import("builtin").os.tag == .macos) mac_open else "");
    defer allocator.free(without_mac);
    // POSIX job control only; the Windows palette has no Suspend action.
    const suspend_line = "[\"workbench.action.suspend\",\"Suspend\",\"\",\"\",true,false,false,true,true]\n";
    const expected = try std.mem.replaceOwned(u8, allocator, without_mac, suspend_line, if (@import("builtin").os.tag == .windows) "" else suspend_line);
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, snapshot.written());
}

test "Workbench: clicking a pane body focuses its group" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "click_focus.txt", "alpha\nbeta");
    defer allocator.free(path);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    defer allocator.free(settings_path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});
    try workbench.commands.execute("workbench.action.splitEditorRight");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const first = workbench.part.group_views.items[0];
    const second = workbench.part.group_views.items[1];
    try std.testing.expect(workbench.activePane().? == second);
    try std.testing.expect(first.tabs_visible and second.tabs_visible);

    // Tabs visible: a press on the group body (not its title control) focuses
    // the group and is translated for the group's active editor.
    var click = ui.MouseEvent{
        .kind = .down,
        .x = first.rect.x.snap() + first.activeTab().?.editor.gutterWidth() + 1,
        .y = first.rect.y.snap() + first.chromeHeight() + 1,
        .button = .left,
    };
    try std.testing.expect(dispatchDomPointer(workbench, &click));
    try std.testing.expect(workbench.activePane().? == first);
    try std.testing.expect(workbench.activeTab() == first.activeTab());
    const first_cursor = first.activeTab().?.editor.modelCursorPosition();
    try std.testing.expectEqual(@as(usize, 2), first_cursor.lineNumber);
    try std.testing.expectEqual(@as(usize, 2), first_cursor.column);

    // `workbench.editor.showTabs: single` hides a one-tab strip; the body press
    // must still focus the group (the regression this guards).
    try workbench.setUserConfigurationValue("workbench.editor.showTabs", .{ .string = "single" });
    try std.testing.expect(!first.tabs_visible and !second.tabs_visible);
    try renderFrame(workbench, &out.writer);

    click = .{
        .kind = .down,
        .x = second.rect.x.snap() + second.activeTab().?.editor.gutterWidth() + 1,
        .y = second.rect.y.snap() + second.chromeHeight() + 1,
        .button = .left,
    };
    try std.testing.expect(dispatchDomPointer(workbench, &click));
    try std.testing.expect(workbench.activePane().? == second);
    try std.testing.expect(workbench.activeTab() == second.activeTab());
    const second_cursor = second.activeTab().?.editor.modelCursorPosition();
    try std.testing.expectEqual(@as(usize, 2), second_cursor.lineNumber);
    try std.testing.expectEqual(@as(usize, 2), second_cursor.column);
}

test "Workbench: cell borders remove the split gutter" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "border_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "border_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorRight");

    const first = workbench.part.group_views.items[0];
    const second = workbench.part.group_views.items[1];
    // The fallback reserves one gutter column between the panes.
    try std.testing.expectEqual(first.rect.right().snap() + 1, second.rect.x.snap());

    workbench.setCellBorders(true);
    try std.testing.expectEqual(first.rect.right().snap(), second.rect.x.snap());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const grid = workbench.ui_window.grid();
    const left_edge = first.rect.right().snap() - 1;
    const right_edge = second.rect.x.snap();
    const row: usize = 2;
    const edge = ui.cell_border.Segment;
    const left_stroke = grid.borderSetAt(left_edge, row).strokeAt(edge.right) orelse return error.MissingSashStroke;
    const right_stroke = grid.borderSetAt(right_edge, row).strokeAt(edge.left) orelse return error.MissingSashStroke;
    try std.testing.expect(left_stroke.eql(right_stroke));
    try std.testing.expectEqual(@as(u8, 16), left_stroke.width);
    try std.testing.expectEqual(.centered, left_stroke.placement);
}

test "Workbench: mixed editor splits join inside a single rounded frame" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "round.txt", "text");
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const first = workbench.activePane().?;
    try workbench.commands.execute("workbench.action.splitEditorRight");
    _ = try workbench.part.splitGroup(first, .vertical, false);
    workbench.part.layout(workbench.part.viewport);

    const rounded = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,half,center,palette,round,outside,radius\x1b\\").?;
    const basic = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,half,center,palette\x1b\\").?;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    for ([_]?ui.cell_border.Capabilities{ null, basic, rounded }) |caps| {
        workbench.setCellBorderCapabilities(caps);
        try renderFrame(workbench, &out.writer);
        const outer = workbench.part.base.bounds.?;
        const x = outer.x.snap();
        const right = outer.right().snap() - 1;
        const top = outer.y.snap();
        const bottom = outer.bottom().snap() - 1;
        const sides = workbench.part.root.kind.split;
        const stack = sides.first.kind.split;
        const column = sides.first.rect.right().snap();
        const row = stack.first.rect.bottom().snap();
        const cells = workbench.ui_window.grid();
        if (caps) |native| {
            try std.testing.expectEqual(outer, workbench.part.root.rect);
            try std.testing.expectEqual(column, sides.second.rect.x.snap());
            try std.testing.expectEqual(row, stack.second.rect.y.snap());
            const joint = ui.cell_border.Joint;
            const has_round = native.has(.round);
            try std.testing.expectEqual(if (has_round) joint.top_left else 0, cells.borderSetAt(x, top).joints);
            try std.testing.expectEqual(if (has_round) joint.top_right else 0, cells.borderSetAt(right, top).joints);
            try std.testing.expectEqual(if (has_round) joint.bottom_left else 0, cells.borderSetAt(x, bottom).joints);
            try std.testing.expectEqual(if (has_round) joint.bottom_right else 0, cells.borderSetAt(right, bottom).joints);
            const edge = ui.cell_border.Segment;
            const frame_join = cells.borderSetAt(column, top);
            try std.testing.expectEqual(@as(u8, 0), frame_join.joints);
            try std.testing.expect(frame_join.strokeAt(edge.top) != null);
            try std.testing.expect(frame_join.strokeAt(edge.left) != null);
            const split_join = cells.borderSetAt(column - 1, row);
            try std.testing.expectEqual(@as(u8, 0), split_join.joints);
            try std.testing.expect(split_join.strokeAt(edge.top) != null);
            try std.testing.expect(split_join.strokeAt(edge.right) != null);
            try std.testing.expect(cells.borderSetAt(column, row).strokeAt(edge.top) == null);
        } else {
            try std.testing.expectEqual(x + 1, first.rect.x.snap());
            try std.testing.expectEqual(column + 1, sides.second.rect.x.snap());
            try std.testing.expectEqual(row + 1, stack.second.rect.y.snap());
            try std.testing.expectEqual(@as(u32, '╭'), cells.cluster[cells.index(x, top)]);
            try std.testing.expectEqual(@as(u32, '╮'), cells.cluster[cells.index(right, top)]);
            try std.testing.expectEqual(@as(u32, '╰'), cells.cluster[cells.index(x, bottom)]);
            try std.testing.expectEqual(@as(u32, '╯'), cells.cluster[cells.index(right, bottom)]);
            try std.testing.expectEqual(@as(u32, '┬'), cells.cluster[cells.index(column, top)]);
            try std.testing.expectEqual(@as(u32, '┴'), cells.cluster[cells.index(column, bottom)]);
            try std.testing.expectEqual(@as(u32, '├'), cells.cluster[cells.index(x, row)]);
            try std.testing.expectEqual(@as(u32, '┤'), cells.cluster[cells.index(column, row)]);
        }
    }
}

test "Workbench: Quick Access overlaps the native title bar without moving parts or covering controls" {
    const allocator = std.testing.allocator;
    const window = try TestWindow.initWithTestIds(allocator, std.testing.io, &.{}, 120, 30, .{}, null, true);
    defer window.deinit();
    const wb = window.workbench;
    wb.layout.titlebar_rows = 2;
    wb.layout.window_controls_width = 10;
    wb.layout.layout();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const viewport = wb.part.viewport;
    try std.testing.expectEqual(@as(usize, 2), viewport.y.snap());
    try std.testing.expectEqual(wb.rows, wb.geometry().statusBarRect().bottom().snap());
    try wb.quick_access.showCommandPicker();
    try renderFrame(wb, &out.writer);
    try std.testing.expectEqualDeep(viewport, wb.part.viewport);
    for ([_]usize{ 120, 104, 62, 36, 120 }) |cols| {
        try wb.resize(cols, 30);
        try renderFrame(wb, &out.writer);
        const rects = try wb.ui_window.testIdRects(allocator);
        defer allocator.free(rects);
        const rect = for (rects) |entry| {
            if (std.mem.eql(u8, entry.test_id, "quick-input")) break entry.rect;
        } else return error.MissingQuickInput;
        const popup = wb.quick_access.widget.layout;
        try std.testing.expectEqual(popup.x, rect.x);
        try std.testing.expectEqual(popup.y, rect.y);
        try std.testing.expectEqual(cols - rect.right, rect.x);
        if (cols == 36) {
            try std.testing.expectEqual(wb.part.viewport.y.snap(), rect.y);
        } else {
            try std.testing.expect(rect.x >= wb.layout.window_controls_width);
            try std.testing.expect(rect.y + popup.inset < wb.part.viewport.y.snap());
        }
    }
    wb.quick_access.controller.hide();
    try renderFrame(wb, &out.writer);
    try std.testing.expectEqualDeep(viewport, wb.part.viewport);
}

test "Workbench: desktop surround leaves each border on its own part's background" {
    const allocator = std.testing.allocator;
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme_data = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    const theme = try theme_data.ColorThemeData.createUnloadedTheme(allocator, &registry, "vs-dark", &.{
        .{ "sideBar.background", "#191a1b" },
        .{ "editor.background", "#121314" },
    });
    defer theme.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, std.testing.io, &tmp, "frame.txt", "text");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const window = try TestWindow.init(allocator, std.testing.io, &.{path}, 84, 28);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.statusbar.main_part.desktop_frame = true;
    wb.layout.desktop_frame = true;
    wb.layout.titlebar_rows = 2;
    wb.layout.layout();
    wb.theme_controller.theme_palette = try allocator.create(theme_colors_mod.ThemeColors);
    wb.theme_controller.theme_palette.?.* = theme_colors_mod.ThemeColors.init(theme);
    try wb.theme_controller.on_did_change_colors.fire(wb.theme_controller.theme_palette);
    try wb.layout.setPartHidden(false, .sidebar);
    try wb.commands.execute("workbench.action.splitEditorDown");
    try std.testing.expect(wb.part.root.kind == .split);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const frame = ui.cell.packColor(.{ .r = 25, .g = 26, .b = 27 });
    const editor = ui.cell.packColor(.{ .r = 18, .g = 19, .b = 20 });
    try renderFrame(wb, &out.writer);
    const cells = wb.ui_window.grid();
    const rect = wb.part.viewport;
    const side = wb.sidebar_part.base.bounds.?;
    const x = rect.x.snap() + 4;
    const split = wb.part.root.kind.split;
    try std.testing.expectEqual(wb.layout.titlebar_rows, rect.y.snap());
    try std.testing.expectEqual(frame, cells.bg[cells.index(x, 0)]);
    try std.testing.expectEqual(editor, cells.bg[cells.index(x, rect.y.snap())]);
    try std.testing.expectEqual(editor, cells.bg[cells.index(rect.right().snap() - 1, 4)]);
    try std.testing.expectEqual(editor, cells.bg[cells.index(x, rect.bottom().snap() - 1)]);
    try std.testing.expectEqual(editor, cells.bg[cells.index(x, split.first.rect.bottom().snap())]);
    try std.testing.expectEqual(frame, cells.bg[cells.index(side.x.snap(), side.y.snap())]);
    try std.testing.expectEqual(frame, cells.bg[cells.index(10, cells.rows - 1)]);
}

test "Workbench: stacked editor dividers use the editor background and sash color with and without cell borders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "sash.txt", "text");
    defer allocator.free(path);

    const theme_data = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try theme_data.ColorThemeData.createUnloadedTheme(allocator, &registry, "vs-dark", &.{
        .{ "editor.background", "#283038" },
        .{ "editorGroup.border", "#505860" },
        .{ "sash.hoverBorder", "#1267a0" },
    });
    defer theme.deinit();
    const expected_bg = ui.cell.packColor(.{ .r = 0x28, .g = 0x30, .b = 0x38 });
    const expected_idle = ui.cell.packColor(.{ .r = 0x50, .g = 0x58, .b = 0x60 });
    const expected_highlight = ui.cell.packColor(.{ .r = 0x12, .g = 0x67, .b = 0xa0 });

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.theme_controller.theme_palette = try allocator.create(theme_colors_mod.ThemeColors);
    workbench.theme_controller.theme_palette.?.* = theme_colors_mod.ThemeColors.init(theme);
    try workbench.commands.execute("workbench.action.splitEditorDown");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const split = workbench.part.root.kind.split;
    for ([_]bool{ false, true }) |borders| {
        workbench.setCellBorders(borders);
        const x = split.first.rect.x.snap() + 10;
        const y = split.first.rect.bottom().snap();
        try renderFrame(workbench, &out.writer);
        const cells = workbench.ui_window.grid();
        const at = cells.index(x, y);
        const background_at = cells.index(x, if (borders) y - 1 else y);
        const idle_background = cells.bg[background_at];
        if (!borders) {
            try std.testing.expectEqual(@as(u32, '─'), cells.cluster[at]);
            try std.testing.expectEqual(expected_bg, cells.bg[at]);
            try std.testing.expectEqual(expected_idle, cells.fg[at]);
        }

        try dispatchWindowPointer(workbench, .{ .kind = .move, .x = x, .y = y });
        try std.testing.expectEqual(ui.Pointer.ns_resize, workbench.pointerShape());
        try renderFrame(workbench, &out.writer);
        try std.testing.expectEqual(idle_background, cells.bg[background_at]);
        if (borders) {
            const stroke = cells.borderSetAt(x, y).strokeAt(ui.cell_border.Segment.top) orelse return error.MissingSashStroke;
            try std.testing.expectEqual(@as(u8, 16), stroke.width);
            try std.testing.expectEqual(expected_idle, ui.cell.packColor(stroke.color.rgb));
        } else {
            try std.testing.expectEqual(expected_idle, cells.fg[at]);
        }

        try dispatchWindowPointer(workbench, .{ .kind = .down, .x = x, .y = y, .button = .left });
        try renderFrame(workbench, &out.writer);
        try std.testing.expectEqual(expected_highlight, cells.bg[background_at]);
        if (borders) {
            const stroke = cells.borderSetAt(x, y).strokeAt(ui.cell_border.Segment.top) orelse return error.MissingSashStroke;
            try std.testing.expectEqual(@as(u8, 64), stroke.width);
            try std.testing.expectEqual(expected_highlight, ui.cell.packColor(stroke.color.rgb));
        } else {
            try std.testing.expectEqual(@as(u32, '─'), cells.cluster[at]);
            try std.testing.expectEqual(expected_bg, cells.fg[at]);
        }

        try dispatchWindowPointer(workbench, .{ .kind = .up, .x = x, .y = y, .button = .left });
        try std.testing.expectEqual(ui.Pointer.ns_resize, workbench.pointerShape());
        try renderFrame(workbench, &out.writer);
        try std.testing.expectEqual(idle_background, cells.bg[background_at]);
        // Outside the sash the editor body supplies the text cursor.
        try dispatchWindowPointer(workbench, .{ .kind = .move, .x = x, .y = y - 2 });
        try std.testing.expectEqual(ui.Pointer.text, workbench.pointerShape());
        try renderFrame(workbench, &out.writer);
        try std.testing.expectEqual(idle_background, cells.bg[background_at]);
        if (borders) {
            const stroke = cells.borderSetAt(x, y).strokeAt(ui.cell_border.Segment.top) orelse return error.MissingSashStroke;
            try std.testing.expectEqual(@as(u8, 16), stroke.width);
            try std.testing.expectEqual(expected_idle, ui.cell.packColor(stroke.color.rgb));
        } else {
            try std.testing.expectEqual(expected_idle, cells.fg[at]);
        }
    }
}

test "Workbench: bottom panel has a rounded outline with and without cell borders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 90, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.showProblems();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const caps = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?;
    for ([_]bool{ false, true }) |native| {
        workbench.setCellBorderCapabilities(if (native) caps else null);
        try renderFrame(workbench, &out.writer);

        const cells = workbench.ui_window.grid();
        const left = workbench.part.base.bounds.?.x.snap();
        const right = workbench.cols - 1;
        const top = workbench.part.base.bounds.?.h.snap();
        const bottom = ui.cell.snap(workbench.geometry().statusBarRect().y) - 1;
        const joint = ui.cell_border.Joint;
        const corners = [_]struct { x: usize, y: usize, glyph: u32, round_joint: u8 }{
            .{ .x = left, .y = top, .glyph = '╭', .round_joint = joint.top_left },
            .{ .x = right, .y = top, .glyph = '╮', .round_joint = joint.top_right },
            .{ .x = left, .y = bottom, .glyph = '╰', .round_joint = joint.bottom_left },
            .{ .x = right, .y = bottom, .glyph = '╯', .round_joint = joint.bottom_right },
        };
        for (corners) |corner| {
            if (native) {
                try std.testing.expectEqual(corner.round_joint, cells.borderSetAt(corner.x, corner.y).joints);
            } else {
                try std.testing.expectEqual(corner.glyph, cells.cluster[cells.index(corner.x, corner.y)]);
            }
        }

        const inset: usize = if (native) 0 else 1;
        const title = try cells.rowText(allocator, top + inset);
        defer allocator.free(title);
        try std.testing.expect(std.mem.indexOf(u8, title, "PROBLEMS") != null);
        const content = workbench.geometry().panelContentRect();
        try std.testing.expectEqual(left + inset, content.x.snap());
        try std.testing.expectEqual(top + inset + 1, content.y.snap());
        try std.testing.expectEqual(bottom + 1 - inset, content.bottom().snap());
    }

    workbench.setCellBorderCapabilities(null);
    try workbench.resize(90, 7);
    try renderFrame(workbench, &out.writer);
    const title = try workbench.ui_window.grid().rowText(allocator, workbench.part.base.bounds.?.h.snap());
    defer allocator.free(title);
    try std.testing.expect(std.mem.indexOf(u8, title, "PROBLEMS") != null);
    try std.testing.expect(workbench.geometry().panelContentRect().h.raw >= ui.LayoutUnit.scale);
}

test "Workbench: list commands follow last focused list without a render or activity scan" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "last-list.txt", "alpha");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    const explorer = wb.explorer.view.?;
    try std.testing.expect(wb.lists.lastFocusedList().?.focus == &explorer.list_focus);
    try wb.showActivity(1); // the search input, not the results list
    try std.testing.expect(wb.lists.lastFocusedList().?.focus == &explorer.list_focus);
    try wb.commands.execute("list.focusLast");
    try std.testing.expect(explorer.selectedNode() != null);
    const search = wb.search_window.view.?;
    search.focusResults();
    try std.testing.expect(wb.lists.lastFocusedList().?.focus == &search.list_focus);
    wb.focusEditor();
    try std.testing.expect(wb.lists.lastFocusedList().?.focus == &search.list_focus);
    try wb.setWorkspaceFolders(&.{root});
    try std.testing.expect(wb.lists.lastFocusedList() == null);
}

test "Workbench: listHasSelectionOrFocus follows list selection and focus events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "list-selection.txt", "alpha");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    const keys = wb.context_keys.interface();
    wb.focusSidebar();
    const explorer = wb.explorer.view.?;

    // DOM list focus (`listFocus`) is not a focused row: clearing the tree
    // selection and focus trait leaves `listHasSelectionOrFocus` false.
    explorer.tree.setSelectionElement(null);
    try std.testing.expect(keys.getContextKeyValue("listFocus").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listHasSelectionOrFocus").boolean);
    wb.focusEditor();
    try std.testing.expect(!keys.getContextKeyValue("listFocus").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listHasSelectionOrFocus").boolean);

    wb.focusSidebar();
    try wb.commands.execute("list.focusLast");
    try std.testing.expect(explorer.selectedNode() != null);
    try std.testing.expect(keys.getContextKeyValue("listHasSelectionOrFocus").boolean);
    wb.focusEditor();
    try std.testing.expect(!keys.getContextKeyValue("listFocus").boolean);
    try std.testing.expect(keys.getContextKeyValue("listHasSelectionOrFocus").boolean);

    // A selection change notifies the registered list and updates the
    // context key without waiting for focus movement or a render pass.
    explorer.tree.setSelectionElement(null);
    try std.testing.expect(!keys.getContextKeyValue("listHasSelectionOrFocus").boolean);
}

test "Workbench: list selection and capability context keys follow the focused list" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "list-state-a.txt", "alpha");
    defer allocator.free(path);
    const second_path = try seedFile(allocator, io, &tmp, "list-state-b.txt", "beta");
    defer allocator.free(second_path);
    const third_path = try seedFile(allocator, io, &tmp, "list-state-c.txt", "gamma");
    defer allocator.free(third_path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    const keys = wb.context_keys.interface();
    wb.focusSidebar();
    const explorer = wb.explorer.view.?;
    const explorer_list = &explorer.tree.tree.view.widget;
    try std.testing.expect(explorer.tree.count() >= 3);
    try std.testing.expect(keys.getContextKeyValue("listSupportsMultiselect").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listSelectionNavigation").boolean);

    // The ListWidget selection callback must distinguish array lengths even
    // when the primary selected index does not change.
    explorer_list.selectOnlyArray(&.{0});
    try std.testing.expect(!keys.getContextKeyValue("listDoubleSelection").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listMultiSelection").boolean);
    explorer_list.selectOnlyArray(&.{ 0, 1 });
    try std.testing.expect(keys.getContextKeyValue("listDoubleSelection").boolean);
    try std.testing.expect(keys.getContextKeyValue("listMultiSelection").boolean);
    explorer_list.selectOnlyArray(&.{ 0, 1, 2 });
    try std.testing.expect(!keys.getContextKeyValue("listDoubleSelection").boolean);
    try std.testing.expect(keys.getContextKeyValue("listMultiSelection").boolean);
    explorer_list.selectOnlyArray(&.{0});
    try std.testing.expect(!keys.getContextKeyValue("listDoubleSelection").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listMultiSelection").boolean);

    try wb.showActivity(1);
    const search = wb.search_window.view.?;
    search.focusResults();
    try std.testing.expect(keys.getContextKeyValue("listSelectionNavigation").boolean);
    try std.testing.expect(keys.getContextKeyValue("listSupportsMultiselect").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listDoubleSelection").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listMultiSelection").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listHasSelectionOrFocus").boolean);
}

test "Workbench: multiSelectModifier configuration updates registered list mouse toggles" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try seedFile(allocator, io, &tmp, "list-modifier-a.txt", "alpha");
    defer allocator.free(first);
    const second = try seedFile(allocator, io, &tmp, "list-modifier-b.txt", "beta");
    defer allocator.free(second);
    const third = try seedFile(allocator, io, &tmp, "list-modifier-c.txt", "gamma");
    defer allocator.free(third);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    defer allocator.free(settings_path);
    const window = try TestWindow.init(allocator, io, &.{first}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings_path});
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    const explorer = wb.explorer.view.?;
    const list = &explorer.tree.tree.view.widget;
    try std.testing.expect(list.count() >= 3);
    try std.testing.expect(list.multiple_selection_controller != null);
    try std.testing.expect(!wb.lists.multiple_selection_controller.use_alt_as_multiple_selection_modifier);

    list.view.setScrollTop(0);
    list.prepareRender(ui.Rect.fromFloats(0, 0, 40, 10));
    list.selectOnly(0);
    var alt_click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left, .mods = .{ .alt = true } };
    try std.testing.expect(list.handleMouse(&alt_click));
    try std.testing.expectEqualSlices(usize, &.{1}, list.getSelection());

    try wb.setUserConfigurationValue("workbench.list.multiSelectModifier", .{ .string = "alt" });
    try std.testing.expect(wb.lists.multiple_selection_controller.use_alt_as_multiple_selection_modifier);
    alt_click.y = 2;
    try std.testing.expect(list.handleMouse(&alt_click));
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, list.getSelection());

    var ctrl_click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 0, .button = .left, .mods = .{ .ctrl = true } };
    try std.testing.expect(list.handleMouse(&ctrl_click));
    try std.testing.expectEqualSlices(usize, &.{0}, list.getSelection());

    try wb.setUserConfigurationValue("workbench.list.multiSelectModifier", .{ .string = "ctrlCmd" });
    try std.testing.expect(!wb.lists.multiple_selection_controller.use_alt_as_multiple_selection_modifier);
    ctrl_click.y = 2;
    try std.testing.expect(list.handleMouse(&ctrl_click));
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, list.getSelection());
}

test "Workbench: horizontalScrolling configuration updates registered list views" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "list-horizontal-scrolling.txt", "alpha");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    defer allocator.free(settings_path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings_path});
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    const explorer = wb.explorer.view.?;
    const list = &explorer.tree.tree.view.widget;
    try std.testing.expect(!list.view.horizontal_scrolling);

    try wb.setUserConfigurationValue("workbench.list.horizontalScrolling", .{ .bool = true });
    try std.testing.expect(list.view.horizontal_scrolling);

    try wb.setUserConfigurationValue("workbench.list.horizontalScrolling", .{ .bool = false });
    try std.testing.expect(!list.view.horizontal_scrolling);

    try std.testing.expect(!list.view.scroll_by_page);
    try wb.setUserConfigurationValue("workbench.list.scrollByPage", .{ .bool = true });
    try std.testing.expect(list.view.scroll_by_page);
    try wb.setUserConfigurationValue("workbench.list.scrollByPage", .{ .bool = false });
    try std.testing.expect(!list.view.scroll_by_page);
}

test "Workbench: wheel scroll sensitivity configuration updates registered list views" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "list-wheel-scroll-sensitivity.txt", "alpha");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    defer allocator.free(settings_path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings_path});
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    const explorer = wb.explorer.view.?;
    const list = &explorer.tree.tree.view.widget;
    try std.testing.expectEqual(@as(f64, 1), list.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 5), list.view.fast_scroll_sensitivity);

    try wb.setUserConfigurationValue("workbench.list.mouseWheelScrollSensitivity", .{ .float = 2.5 });
    try wb.setUserConfigurationValue("workbench.list.fastScrollSensitivity", .{ .float = 4 });
    try std.testing.expectEqual(@as(f64, 2.5), list.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 4), list.view.fast_scroll_sensitivity);

    try wb.setUserConfigurationValue("workbench.list.mouseWheelScrollSensitivity", .{ .float = 1 });
    try wb.setUserConfigurationValue("workbench.list.fastScrollSensitivity", .{ .float = 5 });
    try std.testing.expectEqual(@as(f64, 1), list.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 5), list.view.fast_scroll_sensitivity);
}

test "Workbench: shared workbench.tree settings update AbstractTree owners" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "tree-expand-mode.txt", "alpha");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    defer allocator.free(settings_path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings_path});
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    const explorer = wb.explorer.view.?;
    try std.testing.expect(!explorer.tree.tree.view.options.expand_only_on_twistie_click);

    try wb.setUserConfigurationValue("workbench.tree.expandMode", .{ .string = "doubleClick" });
    try std.testing.expect(explorer.tree.tree.view.options.expand_only_on_twistie_click);

    try wb.setUserConfigurationValue("workbench.tree.expandMode", .{ .string = "singleClick" });
    try std.testing.expect(!explorer.tree.tree.view.options.expand_only_on_twistie_click);

    try wb.setUserConfigurationValue("workbench.tree.indent", .{ .integer = 4 });
    try std.testing.expectEqual(@as(usize, 4), explorer.tree.tree.view.options.indent);
    // First reveal picks up existing settings before listening for changes.
    try std.testing.expect(wb.search_window.view == null);
    try std.testing.expect(try wb.showActivityById("search"));
    const search_view = wb.search_window.view.?;
    try std.testing.expectEqual(@as(usize, 4), search_view.tree.tree.view.options.indent);
    try std.testing.expectEqual(@as(usize, 4), wb.testing_contribution.view.tree.view.options.indent);

    try wb.setUserConfigurationValue("workbench.tree.renderIndentGuides", .{ .string = "always" });
    try std.testing.expectEqual(abstract_tree_mod.RenderIndentGuides.always, explorer.tree.tree.view.options.render_indent_guides);
    try std.testing.expectEqual(abstract_tree_mod.RenderIndentGuides.always, search_view.tree.tree.view.options.render_indent_guides);
    try std.testing.expectEqual(abstract_tree_mod.RenderIndentGuides.always, wb.testing_contribution.view.tree.view.options.render_indent_guides);
    try std.testing.expect(explorer.tree.tree.view.options.enable_sticky_scroll);
    try std.testing.expect(search_view.tree.tree.view.options.enable_sticky_scroll);
    try std.testing.expect(wb.testing_contribution.view.tree.view.options.enable_sticky_scroll);

    try wb.setUserConfigurationValue("workbench.tree.enableStickyScroll", .{ .bool = false });
    try std.testing.expect(!explorer.tree.tree.view.options.enable_sticky_scroll);
    try std.testing.expect(!search_view.tree.tree.view.options.enable_sticky_scroll);
    try std.testing.expect(!wb.testing_contribution.view.tree.view.options.enable_sticky_scroll);
}

test "Workbench: listScrollAtBoundary follows the focused list scroll position" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var first_path: []u8 = undefined;
    for (0..30) |index| {
        var name_buf: [48]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "scroll-boundary-{d}.txt", .{index});
        const file_path = try seedFile(allocator, io, &tmp, name, "row");
        if (index == 0) first_path = file_path else allocator.free(file_path);
    }
    defer allocator.free(first_path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const window = try TestWindow.init(allocator, io, &.{first_path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const keys = wb.context_keys.interface();
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const explorer = wb.explorer.view.?;
    const view = &explorer.tree.tree.view.widget.view;
    try std.testing.expect(view.maxScroll() > 2);
    try std.testing.expect(keys.getContextKeyValue("listSupportsFind").boolean);

    view.setScrollTop(0);
    try std.testing.expectEqualStrings("top", keys.getContextKeyValue("listScrollAtBoundary").string);
    try std.testing.expect(keys.contextMatchesRules(&list_service.scroll_at_top_context_key));
    try std.testing.expect(!keys.contextMatchesRules(&list_service.scroll_at_bottom_context_key));

    view.setScrollTop(view.maxScroll());
    try std.testing.expectEqualStrings("bottom", keys.getContextKeyValue("listScrollAtBoundary").string);
    try std.testing.expect(!keys.contextMatchesRules(&list_service.scroll_at_top_context_key));
    try std.testing.expect(keys.contextMatchesRules(&list_service.scroll_at_bottom_context_key));

    view.setScrollTop(view.maxScroll() / 2);
    try std.testing.expectEqualStrings("none", keys.getContextKeyValue("listScrollAtBoundary").string);
    try std.testing.expect(!keys.contextMatchesRules(&list_service.scroll_at_top_context_key));
    try std.testing.expect(!keys.contextMatchesRules(&list_service.scroll_at_bottom_context_key));
}

test "Workbench: tree find state, filter, commands and default settings" {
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
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    defer allocator.free(settings_path);
    const window = try TestWindow.init(allocator, io, &.{alpha}, 70, 16);
    defer window.deinit();
    const wb = window.workbench;
    const keys = wb.context_keys.interface();
    try wb.setUserSettingsPaths(&.{settings_path});
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    const explorer = wb.explorer.view.?;
    const tree = explorer.tree.tree.view;
    const initial_count = tree.count();
    try std.testing.expect(initial_count >= 3);
    try std.testing.expect(!keys.getContextKeyValue("treeFindOpen").boolean);
    try std.testing.expectEqual(list_service.TreeFindMode.highlight, tree.find_mode);
    try std.testing.expectEqual(list_service.TreeFindMatchType.fuzzy, tree.find_match_type);

    try wb.commands.execute("list.find");
    try std.testing.expect(tree.isFindOpen());
    try std.testing.expect(keys.getContextKeyValue("treeFindOpen").boolean);

    try wb.setUserConfigurationValue("workbench.list.defaultFindMode", .{ .string = "filter" });
    try std.testing.expectEqual(list_service.TreeFindMode.filter, tree.find_mode);
    try wb.setUserConfigurationValue("workbench.list.defaultFindMode", .{ .string = "highlight" });
    try std.testing.expectEqual(list_service.TreeFindMode.highlight, tree.find_mode);
    try wb.setUserConfigurationValue("workbench.list.defaultFindMatchType", .{ .string = "contiguous" });
    try std.testing.expectEqual(list_service.TreeFindMatchType.contiguous, tree.find_match_type);
    try wb.setUserConfigurationValue("workbench.list.defaultFindMatchType", .{ .string = "fuzzy" });
    try std.testing.expectEqual(list_service.TreeFindMatchType.fuzzy, tree.find_match_type);

    try tree.setFindPattern("alpha");
    const input = &wb.list_search_controller.tree_find;
    try std.testing.expectEqualStrings("alpha", input.query[0..input.query_len]);
    try std.testing.expectEqual(@as(usize, 2), tree.find_match_count);
    try std.testing.expectEqual(initial_count, tree.count());
    try wb.commands.execute("list.toggleFindMode");
    try std.testing.expectEqual(list_service.TreeFindMode.filter, tree.find_mode);
    try std.testing.expectEqual(@as(usize, 2), tree.find_match_count);
    try std.testing.expect(tree.count() < initial_count);
    try wb.commands.execute("list.toggleFindMatchType");
    try std.testing.expectEqual(list_service.TreeFindMatchType.contiguous, tree.find_match_type);

    try wb.commands.execute("list.closeFind");
    try std.testing.expect(!tree.isFindOpen());
    try std.testing.expect(!keys.getContextKeyValue("treeFindOpen").boolean);
    try std.testing.expectEqual(@as(usize, 0), tree.find_pattern.items.len);
    try std.testing.expectEqual(initial_count, tree.count());

    try wb.commands.execute("list.find");
    try std.testing.expect(tree.isFindOpen());
    try std.testing.expectEqualStrings("alpha", tree.find_pattern.items);
    try std.testing.expect(keys.getContextKeyValue("treeFindOpen").boolean);
    try std.testing.expectEqualStrings("alpha", input.query[0..input.query_len]);
    var long_pattern: [258]u8 = undefined;
    @memset(long_pattern[0..255], 'x');
    @memcpy(long_pattern[255..], "界");
    try tree.setFindPattern(&long_pattern);
    try std.testing.expectEqualStrings(long_pattern[0..255], input.query[0..input.query_len]);
}

test "Workbench: list.clear clears the focused list selection and anchor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "list-clear-a.txt", "alpha");
    defer allocator.free(path);
    const second = try seedFile(allocator, io, &tmp, "list-clear-b.txt", "beta");
    defer allocator.free(second);
    const third = try seedFile(allocator, io, &tmp, "list-clear-c.txt", "gamma");
    defer allocator.free(third);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const keys = wb.context_keys.interface();
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    const explorer = wb.explorer.view.?;
    const list = &explorer.tree.tree.view.widget;
    try std.testing.expect(list.count() >= 2);

    list.selectOnlyArray(&.{ 0, 1 });
    list.anchor = 0;
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, list.getSelection());
    try std.testing.expect(keys.contextMatchesRules(list_commands.clear_selection.command.precondition));
    try std.testing.expectEqualStrings("list.clear", list_commands.clear_selection.command.id);
    try std.testing.expectEqual(@as(usize, 1), list_commands.clear_selection.keybindings.len);
    try std.testing.expectEqual(
        @as(?u32, @backingInt(@import("../vs/base/common/keyCodes.zig").KeyCode.Escape)),
        list_commands.clear_selection.keybindings[0].bindings.primary,
    );

    try wb.commands.execute("list.clear");
    try std.testing.expectEqualSlices(usize, &.{}, list.getSelection());
    try std.testing.expect(list.anchor == null);
    try std.testing.expect(!keys.getContextKeyValue("listMultiSelection").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listDoubleSelection").boolean);
}

test "Workbench: terminal splits share one group and preserve panel geometry on resize" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 96, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
    try workbench.terminal_controller.attachService(service);
    const keys = &workbench.context_keys;
    try std.testing.expectEqual(@as(f64, 0), keys.getValue("terminalCount").number);
    workbench.commands.execute(terminal_ids.new) catch |err| switch (err) {
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };

    try workbench.commands.execute(terminal_ids.split);
    try std.testing.expectEqual(@as(usize, 1), service.group.groupCount());
    try std.testing.expectEqual(@as(usize, 2), service.count());
    try std.testing.expectEqual(@as(f64, 2), keys.getValue("terminalCount").number);
    try std.testing.expectEqual(@as(f64, 1), keys.getValue("terminalGroupCount").number);
    try std.testing.expect(keys.getValue("terminalSplitPaneActive").boolean);
    try std.testing.expect(keys.getValue("terminalViewShowing").boolean);
    const source = workbench.commands.source();
    const picks = try source.get_picks(source.context, allocator);
    defer allocator.free(picks);
    try std.testing.expect(for (picks) |pick| {
        if (std.mem.eql(u8, pick.command_id, terminal_ids.focus_next_pane)) break true;
    } else false);
    const view = &workbench.terminal_controller.tabbed_view;
    const layout = view.layoutForService(workbench.geometry().panelRect(), service);
    const first = service.group.paneRect(layout.terminal, 0);
    const second = service.group.paneRect(layout.terminal, 1);
    try std.testing.expectEqual(first.floatRight() + 1, second.floatX());
    try std.testing.expectEqual(layout.terminal.floatRight(), second.floatRight());
    try std.testing.expectEqual(first.w.snap(), service.at(0).?.cols);

    const divider = first.right().snap();
    const y = first.y.snap();
    const initial_capture_count = workbench.ui_window.document().active_capture_listeners;
    var divider_down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = divider, .y = y };
    _ = try workbench.ui_window.dispatchMouseAt(&divider_down);
    try std.testing.expect(divider_down.default_prevented);
    try std.testing.expectEqual(initial_capture_count + 1, workbench.ui_window.document().active_capture_listeners);
    var divider_move: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = divider + 5, .y = y };
    _ = try workbench.ui_window.dispatchMouseAt(&divider_move);
    try std.testing.expect(divider_move.default_prevented);
    var divider_up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = divider + 5, .y = y };
    _ = try workbench.ui_window.dispatchMouseAt(&divider_up);
    try std.testing.expect(divider_up.default_prevented);
    try std.testing.expectEqual(initial_capture_count, workbench.ui_window.document().active_capture_listeners);
    try std.testing.expect(service.at(0).?.cols > first.w.snap());
    try std.testing.expect(service.at(1).?.cols < second.w.snap());

    const first_instance = service.at(0).?;
    const second_instance = service.at(1).?;
    try service.group.unsplitInstance(1);
    try std.testing.expectEqual(@as(usize, 2), service.group.groupCount());
    try std.testing.expectEqual(@as(f64, 2), keys.getValue("terminalGroupCount").number);
    try std.testing.expect(!keys.getValue("terminalSplitPaneActive").boolean);
    try service.group.joinInstances(&.{ first_instance, second_instance });
    try std.testing.expectEqual(@as(usize, 1), service.group.groupCount());
    try std.testing.expectEqual(first_instance, service.active().?);

    // Hiding a split terminal during a drag must release the window even
    // if no further mouse-up arrives.
    // The group event must resize the PTY and mounted sash before paint.
    try std.testing.expectEqual(service.group.paneRect(layout.terminal, 0).w.snap(), first_instance.cols);
    const split_x = service.group.paneRect(layout.terminal, 0).right().snap();
    var press: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = split_x, .y = y };
    _ = try workbench.ui_window.dispatchMouseAt(&press);
    try std.testing.expect(view.capture != null);
    workbench.hidePanel();
    try std.testing.expect(view.capture == null);
    try std.testing.expect(workbench.ui_window.document().pointer_capture == null);
    try std.testing.expectEqual(initial_capture_count, workbench.ui_window.document().active_capture_listeners);

    // A visible panel with another active body does not size hidden PTYs.
    try workbench.showProblems();
    const hidden_cols = first_instance.cols;
    try workbench.resize(136, 32);
    try std.testing.expectEqual(hidden_cols, first_instance.cols);
    try workbench.terminal_controller.showTerminal();
    const resized = view.layoutForService(workbench.geometry().panelRect(), service);
    try std.testing.expect(first_instance.cols > hidden_cols);
    try std.testing.expectEqual(service.group.paneRect(resized.terminal, 0).w.snap(), first_instance.cols);
    try std.testing.expectEqual(service.group.paneRect(resized.terminal, 1).w.snap(), second_instance.cols);
}

test "terminal host flushes final output and fires one exit before removing panel and editor instances" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const Exit = @import("../vs/platform/terminal/node/pty.zig").Exit;
    const Observer = struct {
        service: *TerminalService,
        instance: *terminal_service_mod.TerminalInstance,
        count: usize = 0,
        code: ?i32 = null,
        saw_final_output: bool = false,
        still_registered: bool = false,

        fn onExit(exit: Exit, self: *@This()) !void {
            self.count += 1;
            self.code = exit.code;
            self.saw_final_output = std.mem.eql(u8, self.instance.sequence orelse "", "last-output");
            self.still_registered = self.service.getInstanceFromId(self.instance.id) == self.instance;
        }
    };
    const workbench_window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var host = try @import("../vs/workbench/electron-browser/terminalHost.zig").TerminalHostLoop.init(workbench, &output.writer, null, null);
    try host.attachReadiness();
    defer host.deinit();
    const script = "read line; printf '\\033]2;last-output\\007'; exit ";
    const editor = workbench.terminal_controller.launchProcess("editor", "/bin/sh", &.{ "-c", script ++ "17" }, null) catch |err| switch (err) {
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };
    try workbench.commands.execute(terminal_ids.move_to_editor);
    const panel = try workbench.terminal_controller.launchProcess("panel", "/bin/sh", &.{ "-c", script ++ "0" }, null);
    const service = workbench.terminal_controller.service.?;
    try std.testing.expectEqual(@as(usize, 1), service.editor.instances.items.len);
    var editor_exit = Observer{ .service = service, .instance = editor };
    var panel_exit = Observer{ .service = service, .instance = panel };
    try editor.onExit.event(&editor_exit, Observer.onExit);
    try panel.onExit.event(&panel_exit, Observer.onExit);
    editor.writeInput("\n");
    panel.writeInput("\n");
    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (workbench.terminal_controller.count() != 0 and time_compat.milliTimestamp(std.testing.io) < deadline) _ = try host.wait(1000);
    try std.testing.expectEqual(@as(usize, 0), workbench.terminal_controller.count());
    try std.testing.expectEqual(@as(?i32, 17), editor_exit.code);
    try std.testing.expectEqual(@as(?i32, 0), panel_exit.code);
    for ([_]Observer{ editor_exit, panel_exit }) |observer| {
        try std.testing.expectEqual(@as(usize, 1), observer.count);
        try std.testing.expect(observer.saw_final_output);
        try std.testing.expect(observer.still_registered);
    }
}

test "Workbench: sidebar sash and editor outlines with and without cell borders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "framed.txt", "hello");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 90, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);
    const caps = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    for ([_]bool{ false, true }) |native| {
        workbench.setCellBorderCapabilities(if (native) caps else null);
        try workbench.layout.setPartHidden(false, .sidebar);

        try renderFrame(workbench, &out.writer);
        const grid_cells = workbench.ui_window.grid();
        const side = workbench.sidebar_part.base.bounds.?;
        const side_x = side.x.snap();
        const side_right = side.right().snap() - 1;
        try std.testing.expectEqual(side_right + 1, workbench.part.base.bounds.?.x.snap());
        try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
        if (native) {
            try std.testing.expectEqual(ui.cell_border.Joint.top_left, grid_cells.borderSetAt(side_x, 0).joints);
            try std.testing.expectEqual(ui.cell_border.Joint.top_right, grid_cells.borderSetAt(side_right, 0).joints);
            try std.testing.expect(std.meta.eql(side, sidebar_part_mod.SidebarPart.innerRect(workbench.sidebar_part.base.bounds.?, workbench.part.cell_borders, workbench.layout.getSideBarPosition())));
        } else {
            try std.testing.expectEqual(@as(u32, '╭'), grid_cells.cluster[grid_cells.index(side_x, 0)]);
            try std.testing.expectEqual(@as(u32, '╮'), grid_cells.cluster[grid_cells.index(side_right, 0)]);
        }

        // The sidebar and editor frames meet at the sash. Either cell should
        // offer the same resize gesture, including with an expanded editor.
        workbench.part.arrangeGroups(.MAXIMIZE);
        for (0..2) |cell| {
            const width = workbench.layout.size(.sidebar);
            const x = ui.cell.snap(workbench.sidebar_part.base.bounds.?.right()) - 1 + cell;
            const border_x = x - cell;
            const background_at = grid_cells.index(border_x, 3);
            // The previous drag can finish over the resized sash. Move
            // back into the editor before sampling its idle appearance.
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = x + 4, .y = 3 });
            try std.testing.expect(!workbench.layout.isSashHighlighted(.sidebar));
            try renderFrame(workbench, &out.writer);
            const idle_background = grid_cells.bg[background_at];
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = x, .y = 3 });
            try std.testing.expectEqual(ui.Pointer.ew_resize, workbench.pointerShape());
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(idle_background, grid_cells.bg[background_at]);

            try dispatchWindowPointer(workbench, .{ .kind = .down, .x = x, .y = 3, .button = .left });
            try renderFrame(workbench, &out.writer);
            const highlight = ui.cell.packColor(sash_css.activeColor(if (workbench.theme_controller.theme_palette) |theme| theme.sashHoverBorder() else null));
            try std.testing.expectEqual(highlight, grid_cells.bg[background_at]);
            if (native) {
                const stroke = grid_cells.borderSetAt(border_x, 3).strokeAt(ui.cell_border.Segment.right) orelse return error.MissingSashStroke;
                try std.testing.expectEqual(highlight, ui.cell.packColor(stroke.color.rgb));
            }
            try dispatchWindowPointer(workbench, .{ .kind = .up, .x = x, .y = 3, .button = .left });
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(idle_background, grid_cells.bg[background_at]);
            try std.testing.expectEqual(width, workbench.layout.size(.sidebar));

            try dispatchWindowPointer(workbench, .{ .kind = .down, .x = x, .y = 3, .button = .left });
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = x + 2, .y = 3 });
            try dispatchWindowPointer(workbench, .{ .kind = .up, .x = x + 2, .y = 3, .button = .left });
            try std.testing.expectEqual(width + 2, workbench.layout.size(.sidebar));
        }
        workbench.part.restoreGroupSizes();

        try workbench.commands.execute("workbench.action.splitEditorRight");
        const editor_split = workbench.part.root.kind.split;
        const editor_sash_x = editor_split.first.rect.right().snap();
        const sidebar_sash_x = ui.cell.snap(workbench.sidebar_part.base.bounds.?.right()) - 1;
        const initial_capture_count = workbench.ui_window.document().active_capture_listeners;
        try dispatchWindowPointer(workbench, .{ .kind = .down, .x = editor_sash_x, .y = 3, .button = .left });
        try std.testing.expectEqual(initial_capture_count + 1, workbench.ui_window.document().active_capture_listeners);
        try dispatchWindowPointer(workbench, .{ .kind = .move, .x = sidebar_sash_x, .y = 3 });
        try std.testing.expect(editor_split.first.rect.right().snap() < editor_sash_x);
        try dispatchWindowPointer(workbench, .{ .kind = .up, .x = sidebar_sash_x, .y = 3, .button = .left });
        try std.testing.expectEqual(initial_capture_count, workbench.ui_window.document().active_capture_listeners);
        try workbench.group_actions.joinAllGroups();

        try workbench.layout.setPartHidden(true, .sidebar);

        try renderFrame(workbench, &out.writer);
        const editor_x = ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w);
        const editor_right = workbench.cols - 1;
        const editor = workbench.activePane().?;
        try std.testing.expectEqual(editor_x, workbench.part.base.bounds.?.x.snap());
        if (native) {
            try std.testing.expectEqual(ui.cell_border.Joint.top_left, grid_cells.borderSetAt(editor_x, 0).joints);
            try std.testing.expectEqual(ui.cell_border.Joint.top_right, grid_cells.borderSetAt(editor_right, 0).joints);
        } else {
            try std.testing.expectEqual(@as(u32, '╭'), grid_cells.cluster[grid_cells.index(editor_x, 0)]);
            try std.testing.expectEqual(@as(u32, '╮'), grid_cells.cluster[grid_cells.index(editor_right, 0)]);
            try std.testing.expectEqual(editor_x + 1, editor.rect.x.snap());
        }
    }
}

test "Workbench: dragging the sash above the bottom panel resizes it" {
    const workbench_window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 90, 36);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.showProblems();
    workbench.focusEditor();
    const caps = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?;
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();

    for ([_]bool{ false, true }) |native| {
        workbench.setCellBorderCapabilities(if (native) caps else null);
        for (0..2) |inset| {
            try workbench.layout.setSize(.panel, 10);

            try renderFrame(workbench, &output.writer);
            const panel = workbench.panel_part.base.bounds.?;
            const x = ui.cell.snap(panel.floatX() + panel.floatW() / 2);
            const y = panel.y.snap() - inset;
            const grid = workbench.ui_window.grid();
            const background_at = grid.index(x, panel.y.snap());
            const idle_background = grid.bg[background_at];
            var event = ui.MouseEvent{ .kind = .move, .x = x, .y = y };
            try dispatchWindowPointer(workbench, event);
            try std.testing.expectEqual(ui.Pointer.ns_resize, workbench.ui_window.pointer);
            try renderFrame(workbench, &output.writer);
            try std.testing.expectEqual(idle_background, grid.bg[background_at]);

            event.kind = .down;
            event.button = .left;
            try dispatchWindowPointer(workbench, event);
            try renderFrame(workbench, &output.writer);
            try std.testing.expectEqual(ui.cell.packColor(sash_css.activeColor(if (workbench.theme_controller.theme_palette) |theme| theme.sashHoverBorder() else null)), grid.bg[background_at]);
            try std.testing.expectEqual(@as(usize, 10), ui.cell.snap(workbench.panel_part.base.bounds.?.h));
            event.kind = .move;
            event.button = .none;
            event.y -= 3;
            try dispatchWindowPointer(workbench, event);
            try std.testing.expectEqual(@as(usize, 13), ui.cell.snap(workbench.panel_part.base.bounds.?.h));
            event.kind = .up;
            event.y += 5;
            try dispatchWindowPointer(workbench, event);
            try std.testing.expectEqual(@as(usize, 8), ui.cell.snap(workbench.panel_part.base.bounds.?.h));
            try std.testing.expectEqual(Focus.editor, workbench.focus);
        }
    }

    const title = workbench.geometry().panelRect();
    const x = ui.cell.snap(title.x) + 2;
    const y = ui.cell.snap(title.y);
    try std.testing.expect(panel_part_mod.hitTest(&workbench.panel_part, title, x, y) != null);
    const title_press = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
    try std.testing.expect(workbench.layout.workbench_grid.sashes.target(try workbench.ui_window.elementFromPoint(x, y)) == null);
    try dispatchWindowPointer(workbench, title_press);

    const panel = workbench.panel_part.base.bounds.?;
    const divider_x = ui.cell.snap(panel.floatX() + panel.floatW() / 2);
    var drag = ui.MouseEvent{ .kind = .down, .x = divider_x, .y = panel.y.snap(), .button = .left };
    try dispatchWindowPointer(workbench, drag);
    var wheel = ui.MouseEvent{ .kind = .wheel, .x = drag.x, .y = drag.y, .delta_y = 3 };
    _ = try workbench.ui_window.dispatchMouseAt(&wheel);
    try std.testing.expect(!wheel.default_prevented);
    drag.kind = .move;
    drag.y = 0;
    try dispatchWindowPointer(workbench, drag);
    try std.testing.expectEqual(editor_part.min_pane_height, workbench.part.base.bounds.?.h.snap());
    try std.testing.expectEqual(workbench.layout.workbenchRows(workbench.rows) - editor_part.min_pane_height, ui.cell.snap(workbench.panel_part.base.bounds.?.h));
    drag.y = workbench.layout.workbenchRows(workbench.rows);
    try dispatchWindowPointer(workbench, drag);
    try std.testing.expectEqual(workbench.panel_part.minimum_height, ui.cell.snap(workbench.panel_part.base.bounds.?.h));
    try std.testing.expect(workbench.ui_window.cancelPointer());
    try std.testing.expect(workbench.ui_window.document().pointer_capture == null);
    try std.testing.expect(workbench.layout.workbench_grid.activeSash() == null);
}

test "Workbench: right sidebar moves its rail, hit targets and snapping sash together" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "right.txt", "right sidebar");
    defer allocator.free(path);
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{path}, 90, 12);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    try wb.initSidebar(std.fs.path.dirname(path).?);
    pumpSidebarForTests(wb);
    try wb.setUserConfigurationValue("workbench.sideBar.location", .{ .string = "right" });
    const rects = wb.geometry().workbenchGridLayout();
    try std.testing.expectEqual(workbench_layout.Position.right, wb.layout_api.getSideBarPosition());
    try std.testing.expectEqual(@as(f64, 0), rects.editor.floatX());
    try std.testing.expectEqual(rects.editor.floatRight(), rects.sidebar.floatX());
    try std.testing.expectEqual(rects.sidebar.right(), rects.activity_bar.x);
    try std.testing.expectEqual(@as(f64, 90), rects.activity_bar.floatRight());
    try std.testing.expectEqual(rects.sidebar, wb.sidebar_part.base.bounds.?);
    var frame = std.Io.Writer.Allocating.init(allocator);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    try dispatchWindowPointer(wb, .{ .x = 1, .y = 2, .kind = .move });
    const rail = wb.activity_bar_part.dom_root.?;
    try std.testing.expect(!rail.contains(wb.ui_window.document().hoverTarget()));
    try dispatchWindowPointer(wb, .{ .x = 89, .y = 1, .kind = .move });
    try std.testing.expect(rail.contains(wb.ui_window.document().hoverTarget()));
    const edge = rects.sidebar.x.snap();
    const initial = wb.layout.size(.sidebar);
    try sidebarMouseForTest(wb, .down, edge);
    try sidebarMouseForTest(wb, .move, edge - 4);
    try std.testing.expectEqual(initial + 4, wb.layout.size(.sidebar));
    try sidebarMouseForTest(wb, .up, edge - 4);
    const minimum = wb.sidebar_part.minimum_width + 1;
    const collapse = edge + rects.sidebar.w.snap() - minimum + minimum / 2;
    try sidebarMouseForTest(wb, .down, edge - 4);
    try sidebarMouseForTest(wb, .move, collapse - 1);
    try std.testing.expect(wb.layout.isVisible(.sidebar));
    try sidebarMouseForTest(wb, .move, collapse);
    try std.testing.expect(!wb.layout.isVisible(.sidebar));
    try std.testing.expectEqual(ui.Pointer.w_resize, wb.pointerShape());
    try sidebarMouseForTest(wb, .up, collapse);
    const hidden_edge = ui.cell.snap(wb.geometry().workbenchGridLayout().activity_bar.floatX()) - 1;
    try sidebarMouseForTest(wb, .down, hidden_edge);
    try sidebarMouseForTest(wb, .move, hidden_edge - minimum);
    try std.testing.expect(wb.layout.isVisible(.sidebar));
    try sidebarMouseForTest(wb, .up, hidden_edge - minimum);
    const alt_edge = wb.geometry().workbenchGridLayout().sidebarSashCell();
    try dispatchWindowPointer(wb, .{ .kind = .down, .x = alt_edge, .y = 2, .button = .left, .mods = .{ .alt = true } });
    try dispatchWindowPointer(wb, .{ .kind = .move, .x = 89, .y = 2, .mods = .{ .alt = true } });
    try std.testing.expect(wb.layout.isVisible(.sidebar));
    try sidebarMouseForTest(wb, .up, 89);
    try wb.setUserConfigurationValue("workbench.sideBar.location", .{ .string = "left" });
    try std.testing.expectEqual(@as(f64, 0), wb.geometry().workbenchGridLayout().activity_bar.floatX());
}

test "Workbench: dragging the sidebar divider resizes the side bar" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const filename = "a_long_filename_for_the_resize_test.txt";
    const path = try seedFile(allocator, io, &tmp, filename, "alpha");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);

    const before = workbench.layout.size(.sidebar);
    const divider = ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w) + before;
    try std.testing.expect(workbench.layout.isVisible(.sidebar));

    const doc = workbench.ui_window.document();
    const captures = doc.active_capture_listeners;
    var down = ui.MouseEvent{ .kind = .down, .x = divider, .y = 2, .button = .left };
    _ = try workbench.ui_window.dispatchMouseAt(&down);
    try std.testing.expectEqualStrings("separator", down.target.?.getAttribute("role").?);
    try std.testing.expectEqual(captures + 1, doc.active_capture_listeners);
    try std.testing.expectEqual(WorkbenchGrid.Sash.sidebar, workbench.layout.workbench_grid.activeSash().?);

    var move = ui.MouseEvent{ .kind = .move, .x = divider + 4, .y = 2, .button = .left };
    _ = try workbench.ui_window.dispatchMouseAt(&move);
    try std.testing.expectEqual(before + 4, workbench.layout.size(.sidebar));

    var up = ui.MouseEvent{ .kind = .up, .x = divider + 4, .y = 2, .button = .left };
    _ = try workbench.ui_window.dispatchMouseAt(&up);
    try std.testing.expect(workbench.layout.workbench_grid.activeSash() == null);
    try std.testing.expectEqual(captures, doc.active_capture_listeners);

    // The editor minimum, not a fraction of the window, stops the sash.
    const far = ui.MouseEvent{ .kind = .down, .x = ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w) + workbench.layout.size(.sidebar), .y = 2, .button = .left };
    try dispatchWindowPointer(workbench, far);
    const drag_far = ui.MouseEvent{ .kind = .move, .x = 10_000, .y = 2, .button = .left };
    try dispatchWindowPointer(workbench, drag_far);
    try std.testing.expect(workbench.layout.size(.sidebar) > workbench.cols / 2);
    try std.testing.expectEqual(editor_part.min_pane_width, workbench.part.base.bounds.?.w.snap());

    try std.testing.expectEqual(ui.Pointer.w_resize, workbench.pointerShape());
    try sidebarMouseForTest(workbench, .up, drag_far.x);
    const maximum = workbench.layout.size(.sidebar);
    const rail = ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w);
    const minimum = workbench.sidebar_part.minimum_width + @as(usize, @intFromBool(!workbench.part.cell_borders));
    const half = minimum / 2;
    const start = rail + maximum;
    const threshold = start - ui.cell.snap(workbench.sidebar_part.base.bounds.?.w) + minimum - half;
    workbench.focusSidebar();
    try sidebarMouseForTest(workbench, .down, start);
    try sidebarMouseForTest(workbench, .move, threshold);
    try std.testing.expectEqual(workbench.sidebar_part.minimum_width, workbench.layout.size(.sidebar));
    try std.testing.expectEqual(ui.Pointer.e_resize, workbench.pointerShape());
    try sidebarMouseForTest(workbench, .move, threshold - 1);
    try std.testing.expect(!workbench.layout.isVisible(.sidebar));
    try std.testing.expectEqual(Focus.editor, workbench.focus);
    try std.testing.expectEqual(rail, workbench.part.base.bounds.?.x.snap());

    // The same captured press can cross the threshold in either direction.
    try sidebarMouseForTest(workbench, .move, threshold);
    try std.testing.expect(workbench.layout.isVisible(.sidebar));
    try std.testing.expectEqual(workbench.sidebar_part.minimum_width, workbench.layout.size(.sidebar));
    try sidebarMouseForTest(workbench, .up, threshold - 1);
    try std.testing.expect(!workbench.sidebar_part.isVisible());
    try workbench.toggleSidebar();
    try std.testing.expectEqual(maximum, workbench.layout.size(.sidebar));
    try workbench.toggleSidebar();

    // A fresh press on the hidden sash snaps open at half the minimum.
    try sidebarMouseForTest(workbench, .down, rail);
    try sidebarMouseForTest(workbench, .move, rail + half - 1);
    try std.testing.expect(!workbench.layout.isVisible(.sidebar));
    try sidebarMouseForTest(workbench, .move, rail + half);
    try std.testing.expect(workbench.layout.isVisible(.sidebar));
    try std.testing.expectEqual(workbench.sidebar_part.minimum_width, workbench.layout.size(.sidebar));
    try sidebarMouseForTest(workbench, .up, rail + minimum + 4);
    try std.testing.expectEqual(minimum + 4, ui.cell.snap(workbench.sidebar_part.base.bounds.?.w));

    // Double-click measures the full label even while its paint is clipped.
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try renderFrame(workbench, &output.writer);
    const click_x = ui.cell.snap(workbench.sidebar_part.base.bounds.?.right()) - 1;
    for (0..2) |_| {
        try sidebarMouseForTest(workbench, .down, click_x);
        try sidebarMouseForTest(workbench, .up, click_x);
    }
    try std.testing.expectEqual(6 + filename.len + 1, workbench.layout.size(.sidebar));

    // Alt-drag keeps the sidebar visible and applies the last-sash half bound.
    const alt_start = workbench.layout.size(.sidebar);
    const alt_edge = ui.cell.snap(workbench.sidebar_part.base.bounds.?.right()) - 1;
    for ([_]ui.MouseKind{ .down, .move, .up }) |kind| {
        try dispatchWindowPointer(workbench, .{
            .kind = kind,
            .x = if (kind == .down) alt_edge else 0,
            .y = 2,
            .button = .left,
            .mods = .{ .alt = true },
        });
    }
    try std.testing.expectEqual(alt_start - (alt_start - workbench.sidebar_part.minimum_width) / 2, workbench.layout.size(.sidebar));

    try workbench.showProblems();
    try workbench.layout.resizeEditorPart(-100, 0);
    try std.testing.expectEqual(@as(usize, 18), ui.cell.snap(workbench.panel_part.base.bounds.?.w));
    try workbench.commands.execute("workbench.action.closePanel");

    // An uneven editor split must still reserve each group's minimum.
    try workbench.commands.execute("workbench.action.splitEditorRight");
    workbench.part.root.kind.split.ratio = 0.8;
    try workbench.layout.resizeEditorPart(-100, 0);
    const split = workbench.part.root.kind.split;
    try std.testing.expectEqual(editor_part.min_pane_width, split.first.rect.w.snap());
    try std.testing.expectEqual(editor_part.min_pane_width, split.second.rect.w.snap());
    try workbench.resize(50, 12);
    try std.testing.expectEqual(editor_part.min_pane_width, split.first.rect.w.snap());
    try std.testing.expectEqual(editor_part.min_pane_width, split.second.rect.w.snap());
    workbench.part.arrangeGroups(.MAXIMIZE);
    try workbench.layout.resizeEditorPart(-100, 0);
    try std.testing.expectEqual(editor_part.min_pane_width, workbench.part.base.bounds.?.w.snap());
}

const finishConfigurationUpdates = @import("windowTestFixture.zig").finishConfigurationUpdates;

const window_fixture = @import("../vs/workbench/test/browser/workbenchTestServices.zig");
const seedFile = window_fixture.seedFile;

const pumpSidebarForTests = @import("windowTestFixture.zig").pumpSidebarForTests;

const dispatchWindowPointer = TestWindow.dispatchWindowPointer;

const dispatchDomPointer = TestWindow.dispatchDomPointer;

const dispatchCapturedPointer = TestWindow.dispatchCapturedPointer;

const sendDragMouse = @import("windowTestFixture.zig").sendDragMouse;

fn sidebarMouseForTest(workbench: *Workbench, kind: ui.MouseKind, x: usize) !void {
    try dispatchWindowPointer(workbench, .{ .kind = kind, .x = x, .y = 2, .button = .left });
}

const launchTestTerminal = @import("windowTestFixture.zig").launchTestTerminal;
const launchFakeTerminal = @import("windowTestFixture.zig").launchFakeTerminal;

test "Simple Browser command and API apply the same URL restrictions before terminal launch" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "browser.txt", "");
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 72, 16);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try std.testing.expectError(error.InvalidBrowserAddress, workbench.simple_browser.show("file:///etc/hosts"));
    try std.testing.expectError(error.InvalidBrowserAddress, workbench.simple_browser.show("https://example.org/a\rb"));
    try workbench.commands.execute("simpleBrowser.show");
    const picker = workbench.quick_access.inputService().pickerRef();
    try picker.setValue("file:///etc/hosts");
    picker.accept();
    try std.testing.expectEqualStrings("Simple Browser requires an HTTP or HTTPS URL.", workbench.activeTab().?.editor.message());
    try std.testing.expectEqual(@as(usize, 0), workbench.terminal_controller.count());
}

test "Ports commands use the registered workspace tunnel provider" {
    const api = @import("../vs/workbench/api/common/extensionApi.zig");
    const Terminal = struct {
        launches: usize = 0,
        alive: bool = false,
        interrupted: bool = false,

        fn create(context: *anyopaque, options: api.TerminalOptions) !usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqualStrings("devtunnel", options.shell_path);
            try std.testing.expectEqualStrings("Forward Port 3000", options.name);
            try std.testing.expectEqual(@as(usize, 3), options.shell_args.len);
            try std.testing.expectEqualStrings("host", options.shell_args[0]);
            try std.testing.expectEqualStrings("-p", options.shell_args[1]);
            try std.testing.expectEqualStrings("3000", options.shell_args[2]);
            self.launches += 1;
            self.alive = true;
            return 42;
        }

        fn running(context: *anyopaque, id: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return id == 42 and self.alive;
        }

        fn send(context: *anyopaque, id: usize, message: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.interrupted = id == 42 and std.mem.eql(u8, message, "\x03");
            self.alive = false;
        }
    };
    var terminal = Terminal{};
    const w_window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    const w = w_window.workbench;
    defer w_window.deinit();
    w.builtin_host.tunnel_provider.terminals = .{ .context = &terminal, .create = Terminal.create, .running = Terminal.running, .send_text = Terminal.send };
    const picker = w.quick_access.inputService().pickerRef();
    try w.commands.execute("remote.tunnel.closeCommandPalette");
    picker.accept();
    try std.testing.expectEqualStrings("Port number or address (eg. 3000 or 10.10.10.10:2000).", picker.placeholder);
    try picker.setValue("localhost:3000");
    picker.accept();
    try std.testing.expectEqual(@as(usize, 1), terminal.launches);
    for ([_][]const u8{ "3000", "127.0.0.1:3000", "65536", "host..invalid:80", "outside.example:3000" }) |input| {
        try w.commands.execute("remote.tunnel.forwardCommandPalette");
        try picker.setValue(input);
        picker.accept();
        try std.testing.expectEqual(@as(usize, 1), terminal.launches);
    }
    try w.commands.execute("remote.tunnel.closeCommandPalette");
    try std.testing.expectEqualStrings("Port 3000", picker.items.items[0].item.label);
    picker.accept();
    try std.testing.expect(terminal.interrupted);
    try w.commands.execute("remote.tunnel.closeCommandPalette");
    try std.testing.expectEqualStrings("No ports currently forwarded. Try running the Forward a Port command", picker.items.items[0].item.label);
}

test "workbench restores after editor completion or two seconds and eventually waits for idle" {
    const allocator = std.testing.allocator;
    const WindowTimer = @import("../vs/base/common/async.zig").WindowTimer;
    const Phase = @import("../vs/workbench/services/lifecycle/common/lifecycle.zig").LifecyclePhase;
    const Clock = struct {
        ms: i64 = 0,

        fn now(context: *anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.ms;
        }
    };
    for ([_]bool{ false, true }) |slow| {
        const wb_window = try TestWindow.init(allocator, std.testing.io, &.{}, 80, 24);
        const wb = wb_window.workbench;
        defer wb_window.deinit();
        // Model an editor group whose visible editor has not resolved yet.
        if (slow) wb.part.when_restored = .{};
        var clock = Clock{};
        var timer = WindowTimer{ .clock = .{ .context = &clock, .now = Clock.now } };
        // Workbench.startup has already initiated restore and attached its
        // continuation, while native profile/storage input is still pending.
        try std.testing.expectEqual(@as(usize, 1), wb.core.restore_state_ready.pending.items.len);
        try std.testing.expect(!wb.layout.when_ready.is_open);
        try wb.core.provideRestoreState(&timer, null);
        try std.testing.expectError(error.WorkbenchAlreadyRestoring, wb.core.provideRestoreState(&timer, null));
        try std.testing.expect(wb.layout.when_ready.is_open);
        try std.testing.expectEqual(!slow, wb.layout.isRestored());
        if (slow) {
            try std.testing.expectEqual(Phase.Ready, wb.lifecycle.phase);
            clock.ms = 1999;
            try timer.dispatch(true);
            try std.testing.expectEqual(Phase.Ready, wb.lifecycle.phase);
            try std.testing.expectEqual(1, timer.nextTimeout(250));
            clock.ms = 2000;
            try timer.dispatch(false);
        }
        try std.testing.expectEqual(Phase.Restored, wb.lifecycle.phase);
        if (slow) {
            clock.ms += 200;
            try wb.part.when_restored.open(allocator);
            try std.testing.expect(wb.layout.isRestored());
        }
        clock.ms = if (slow) 4499 else 2499;
        try timer.dispatch(true);
        try std.testing.expectEqual(Phase.Restored, wb.lifecycle.phase);
        clock.ms += 1;
        try timer.dispatch(false);
        try std.testing.expectEqual(Phase.Restored, wb.lifecycle.phase);
        if (slow) {
            clock.ms += 2499;
            try timer.dispatch(false);
            try std.testing.expectEqual(Phase.Restored, wb.lifecycle.phase);
            clock.ms += 1;
        }
        try timer.dispatch(!slow);
        try std.testing.expectEqual(Phase.Eventually, wb.lifecycle.phase);
        try std.testing.expectEqual(250, timer.nextTimeout(250));
    }
}

test "workbench shutdown cancels outstanding restore and idle callbacks" {
    const allocator = std.testing.allocator;
    const WindowTimer = @import("../vs/base/common/async.zig").WindowTimer;
    const Phase = @import("../vs/workbench/services/lifecycle/common/lifecycle.zig").LifecyclePhase;
    for ([_]bool{ false, true }) |restoring| {
        const wb_window = try TestWindow.init(allocator, std.testing.io, &.{}, 80, 24);
        const wb = wb_window.workbench;
        defer wb_window.deinit();
        if (restoring) wb.part.when_restored = .{};
        var now_ms: i64 = 0;
        var timer = WindowTimer{ .clock = .{ .context = &now_ms, .now = struct {
            fn now(ctx: *anyopaque) i64 {
                const time: *i64 = @ptrCast(@alignCast(ctx));
                return time.*;
            }
        }.now } };
        try wb.core.provideRestoreState(&timer, null);
        now_ms = 2500;
        if (!restoring) try timer.dispatch(false);
        wb.lifecycle.shutdown(.quit);
        try wb.part.when_restored.open(allocator);
        now_ms = 5000;
        try timer.dispatch(true);
        try std.testing.expect(timer.callback == null);
        try std.testing.expectEqual(if (restoring) Phase.Ready else Phase.Restored, wb.lifecycle.phase);
    }
}

test "workbench releases the service collection once if registration fails" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var services = try @import("../vs/workbench/workbench.desktop.main.zig").createServices(allocator);
            services.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "desktop releases storage if construction fails before adopting services" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 48, .rows = 16 });
    defer surface.deinit();
    var desktop = try DesktopMain.init(allocator, std.testing.io, &surface);
    defer desktop.deinit();
    try std.testing.expectError(error.MissingWorkbenchParent, desktop.createWorkbench(createEditorHandle, null, .{}));
    const storage = @import("../vs/platform/storage/common/storage.zig");
    try std.testing.expect(!desktop.services.has(storage.storage_service_id));
}

test "disposing a constructed workbench before startup leaves the window empty" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings = try seedFile(allocator, io, &tmp, "settings.json",
        \\{"workbench.iconMode":"plain","git.enabled":false,"terminal.integrated.allowChords":false,"terminal.integrated.commandsToSkipShell":["-workbench.action.quickOpen","teardown.only"],"breadcrumbs.enabled":false}
    );
    defer allocator.free(settings);
    var surface: ui.Window = undefined;
    try @import("../vs/workbench/electron-browser/terminalHost.zig").initUiWindow(&surface, allocator, 48, 16);
    defer surface.deinit();
    var desktop = try DesktopMain.init(allocator, io, &surface);
    defer desktop.deinit();
    const wb = try desktop.createWorkbench(createEditorHandle, null, .{ .initial_user_settings_paths = &.{settings} });
    try std.testing.expectEqual(.Starting, wb.lifecycle.phase);
    const configuration = wb.configuration.?;
    try std.testing.expect(wb.theme_controller.configuration == configuration);
    const themes = try wb.theme_controller.ensureThemeService();
    try std.testing.expect(themes.configuration == configuration);
    try std.testing.expectEqual(.plain, wb.theme_controller.icon_presentation.font_mode);
    try std.testing.expect(wb.workspace_extensions.git.model.configuration_service == configuration);
    try std.testing.expect(wb.workspace_extensions.git.model.configuration_listener != null);
    try std.testing.expect(wb.terminal_controller.configuration.configuration_service == configuration);
    try std.testing.expect(wb.terminal_controller.configuration.listener != null);
    try std.testing.expect(!wb.terminal_controller.configuration.allow_chords);
    try std.testing.expect(wb.terminal_controller.skipsShell("teardown.only"));
    try std.testing.expectEqual(configuration.interface().context, wb.breadcrumbs.configuration.?.context);
    try std.testing.expect(wb.breadcrumbs.configuration_listener != null);
    try std.testing.expect(!wb.breadcrumbs.settings.enabled);
    try std.testing.expect(wb.configuration_migrations.configuration == configuration);
    try std.testing.expect(!wb.configuration_migrations.started);
    const storage = @import("../vs/platform/storage/common/storage.zig");
    const registered = wb.services.get(storage.storage_service_id).?;
    try std.testing.expectEqual(@as(*anyopaque, &wb.storage_service.api), registered.value.instance);
    try std.testing.expect(wb.storage_service.initialized);
    const outlines = wb.services.get(outline_mod.outline_service_id).?;
    try std.testing.expect(outlines.value == .descriptor);
    try std.testing.expect(outlines.value.descriptor.supports_delayed_instantiation);
    wb.deinit();
    try std.testing.expect(surface.document().root.?.firstChild() == null);
}

test "desktop JSON activation observes existing models and releases trust on shutdown" {
    const a = std.testing.allocator;
    var surface: ui.Window = undefined;
    try @import("../vs/workbench/electron-browser/terminalHost.zig").initUiWindow(&surface, a, 48, 16);
    defer surface.deinit();
    var desktop = try DesktopMain.init(a, std.testing.io, &surface);
    defer desktop.deinit();
    var changes = @import("../vs/base/common/event.zig").Emitter(bool).init(a);
    defer changes.deinit();
    {
        const wb = try desktop.createWorkbench(createEditorHandle, null, .{});
        defer wb.deinit();
        wb.trust_management_api.on_did_change_trust = &changes;
        try std.testing.expect(wb.language_extensions.json == null);
        var reference = try wb.text_model_resolver.createResolvedModelReference(try std.Uri.parse("test-language:/before.json"), "before.json", "{}", true);
        defer reference.dispose();
        try @TypeOf(wb.text_model_resolver).documentOf(reference).setLanguage("json");
        _ = try DesktopMain.startup(wb);
        const json = &wb.language_extensions.json.?;
        const registry_id = @import("../vs/platform/configuration/common/configurationRegistry.zig").configuration_registry_id;
        const registry = try (try wb.instantiation.getDelayed(registry_id)).get();
        try std.testing.expectEqual(registry, wb.preferences.registry.?);
        try std.testing.expectEqual(registry, json.registry);
        try std.testing.expectEqual(wb.configuration_api.context, json.settings.context);
        try std.testing.expectEqual(wb.model_service_api.context, json.model_service.context);
        try std.testing.expect(json.activation != null or json.client != null);
        try std.testing.expect(json.trust_listener != null);
        try changes.fire(true);
    }
    try std.testing.expect(!changes.hasListeners());
}

test "workbench mounts and disposes only its subtree in the terminal window" {
    var surface: ui.Window = undefined;
    try @import("../vs/workbench/electron-browser/terminalHost.zig").initUiWindow(&surface, std.testing.allocator, 48, 16);
    defer surface.deinit();
    const doc = surface.document();
    const parent = doc.root.?;
    const sibling = try doc.createElement(.div);
    _ = try parent.appendChild(sibling);
    {
        const models = @import("../vs/editor/contrib/documentSymbols/browser/outlineModel.zig");
        var supplied_models = models.OutlineModelService.init(std.testing.allocator, std.testing.io);
        defer supplied_models.deinit();
        var desktop = try DesktopMain.init(std.testing.allocator, std.testing.io, &surface);
        defer desktop.deinit();
        _ = try desktop.services.set(models.outline_model_service_id, &supplied_models);
        var outlines = @import("../vs/workbench/services/outline/browser/outlineService.zig").OutlineService.init(std.testing.allocator);
        defer outlines.deinit();
        var api = outlines.interface();
        _ = try desktop.services.set(outline_mod.outline_service_id, &api);
        const wb = try desktop.createWorkbench(createEditorHandle, null, .{});
        defer wb.deinit();
        try std.testing.expect(wb.layout.main_container == null);
        try std.testing.expect(sibling.nextSibling() == null);
        try std.testing.expect(wb.native_window == null);
        const instantiation = try DesktopMain.startup(wb);
        try std.testing.expectEqual(wb.instantiation, instantiation);
        try std.testing.expect(wb.native_window != null);
        try std.testing.expect(instantiation.strict);
        try std.testing.expectError(error.WorkbenchAlreadyStarted, DesktopMain.startup(wb));
        try std.testing.expectEqual(&supplied_models, try wb.instantiation.invokeFunction(models.getOutlineModelService, .{}));
        try std.testing.expectEqual(&api, try wb.instantiation.invokeFunction(outline_mod.getOutlineService, .{}));
        try std.testing.expectEqual(&api, try wb.outline_pane.outlines.get());
        const main = wb.layout.main_container.?;
        try std.testing.expectEqual(parent, main.parent.?);
        try std.testing.expectEqual(main, sibling.nextSibling().?);
        try std.testing.expectEqual(parent, doc.root.?);
        try std.testing.expectEqual(@as(u2, 2), doc.measure_width('界'));
    }
    try std.testing.expectEqual(parent, doc.root.?);
    try std.testing.expectEqual(sibling, parent.firstChild().?);
    try std.testing.expectEqual(@as(?*ui.Node, null), sibling.nextSibling());
}

test "workbench starts contribution and editor factory registries before context keys and parts" {
    const allocator = std.testing.allocator;
    var surface: ui.Window = undefined;
    try @import("../vs/workbench/electron-browser/terminalHost.zig").initUiWindow(&surface, allocator, 48, 16);
    defer surface.deinit();
    var desktop = try DesktopMain.init(allocator, std.testing.io, &surface);
    defer desktop.deinit();
    var registry = editor_factory.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings = try seedFile(allocator, std.testing.io, &tmp, "settings.json", "{\"workbench.editor.showTabs\":\"single\"}");
    defer allocator.free(settings);
    const wb = try desktop.createWorkbench(createEditorHandle, .{ .registry = &registry }, .{ .initial_user_settings_paths = &.{settings} });
    defer wb.deinit();
    // DesktopMain initializes workspace settings before any contribution
    // starts. The first consumer must see the same service as a late one.
    const settings_id = @import("../vs/platform/configuration/common/configuration.zig").configuration_service_id;
    const workspace_id = @import("../vs/workbench/services/workspaces/common/workspaceContextService.zig").workspace_context_service_id;
    const configuration = wb.configuration orelse return error.ConfigurationNotInitialized;
    try std.testing.expectEqual(@as(*anyopaque, wb.workspace), wb.services.get(workspace_id).?.value.instance);
    try std.testing.expectEqual(@as(*anyopaque, &wb.configuration_api), wb.services.get(settings_id).?.value.instance);
    try std.testing.expectEqual(configuration.interface().context, wb.configuration_api.context);
    try std.testing.expectEqualStrings("single", wb.configuration_api.getValue("workbench.editor.showTabs").?.string);
    const Probe = struct {
        window: *Workbench,
        serializer: ImagePreviewEditorInputSerializer,
        stage: usize = 0,

        fn contribution(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqual(@as(usize, 0), self.stage);
            try std.testing.expectEqual(.Ready, self.window.lifecycle.phase);
            try std.testing.expect(self.window.configuration != null);
            try std.testing.expect(self.window.native_listeners.window_focus != null);
            try std.testing.expect(self.window.native_listeners.editor_focus != null);
            try std.testing.expectEqual(layout_service_mod.EditorTabsMode.single, self.window.part.part_options.show_tabs);
            try std.testing.expect(self.window.layout.main_container == null);
            self.stage = 1;
        }

        fn factory(context: *anyopaque, accessor: @import("../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) !editor_factory.IEditorSerializer {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqual(@as(usize, 1), self.stage);
            const layout = try accessor.get(@import("../vs/workbench/services/layout/browser/layoutService.zig").layout_service_id);
            try std.testing.expect(layout.getContainer(.editor) == null);
            try std.testing.expect(self.window.panel_part.title_menu == null);
            const keys = try accessor.get(@import("../vs/platform/contextkey/common/contextkey.zig").context_key_service_id);
            try std.testing.expect(keys.context == @as(*anyopaque, &self.window.context_keys));
            try std.testing.expect(keys.getContextKeyValue("mainEditorAreaVisible") == .undefined_value);
            try std.testing.expect(self.window.history.editor_host == null);
            try std.testing.expect(self.window.core.context_handler == null);
            try std.testing.expect(self.window.native_window == null);
            self.stage = 2;
            return self.serializer.interface();
        }
    };
    var probe = Probe{ .window = wb, .serializer = ImagePreviewEditorInputSerializer.init(allocator) };
    try wb.contributions.register(.block_restore, &probe, Probe.contribution);
    try registry.registerEditorSerializerFactory(ImagePreviewEditorInput.ID, .{ .context = &probe, .create = Probe.factory });
    try std.testing.expectEqual(@as(usize, 0), probe.stage);
    _ = try DesktopMain.startup(wb);
    try std.testing.expectEqual(@as(usize, 2), probe.stage);
    try std.testing.expectEqual(configuration, wb.configuration.?);
    try std.testing.expectEqual(configuration.interface().on_did_change_configuration, wb.configuration_api.on_did_change_configuration);
    try std.testing.expect(wb.history.editor_host != null);
    try std.testing.expect(wb.history.save_listener != null);
    try std.testing.expect(wb.panel_part.title_menu != null);
    try std.testing.expectEqual(0, wb.panel_part.view_title_menus.count());
    try std.testing.expect(wb.context_keys.getValue("mainEditorAreaVisible").boolean);
    try std.testing.expect(wb.core.context_handler != null);
    try std.testing.expect(wb.layout.main_container != null);
    try std.testing.expect(wb.core.notification_controller != null);
    try std.testing.expect(wb.part.when_restored.is_open);
    try std.testing.expectEqual(@as(usize, 1), wb.core.restore_state_ready.pending.items.len);
}

test "workbench delivers initial profile settings to feature owners before startup and refreshes once" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings = try seedFile(allocator, io, &tmp, "settings.json",
        \\{"workbench.iconMode":"plain","git.enabled":false,"terminal.integrated.allowChords":false,"terminal.integrated.commandsToSkipShell":["-workbench.action.quickOpen","initial.only"],"breadcrumbs.enabled":false,"diffEditor.experimental.collapseUnchangedRegions":true}
    );
    defer allocator.free(settings);

    var surface: ui.Window = undefined;
    try @import("../vs/workbench/electron-browser/terminalHost.zig").initUiWindow(&surface, allocator, 48, 16);
    defer surface.deinit();
    var desktop = try DesktopMain.init(allocator, io, &surface);
    defer desktop.deinit();
    const wb = try desktop.createWorkbench(createEditorHandle, null, .{ .initial_user_settings_paths = &.{settings} });
    defer wb.deinit();
    try std.testing.expectEqual(.Starting, wb.lifecycle.phase);
    const configuration = wb.configuration.?;

    // Feature owners hold the live settings service before startup.
    try std.testing.expect(wb.theme_controller.configuration == configuration);
    try std.testing.expect(wb.theme_controller.theme_service == null);
    try std.testing.expect(wb.workspace_extensions.git.model.configuration_service == configuration);
    try std.testing.expect(wb.workspace_extensions.git.model.configuration_listener != null);
    try std.testing.expectEqual(false, configuration.getBool("git.enabled", true));
    try std.testing.expect(wb.terminal_controller.configuration.configuration_service == configuration);
    try std.testing.expect(wb.terminal_controller.configuration.listener != null);
    try std.testing.expect(!wb.terminal_controller.configuration.allow_chords);
    try std.testing.expect(!wb.terminal_controller.skipsShell("workbench.action.quickOpen"));
    try std.testing.expect(wb.terminal_controller.skipsShell("initial.only"));
    try std.testing.expectEqual(configuration.interface().context, wb.breadcrumbs.configuration.?.context);
    try std.testing.expect(wb.breadcrumbs.configuration_listener != null);
    try std.testing.expect(!wb.breadcrumbs.settings.enabled);
    try std.testing.expect(wb.configuration_migrations.configuration == configuration);
    try std.testing.expect(!wb.configuration_migrations.started);
    try std.testing.expect(configuration.getValue("diffEditor.experimental.collapseUnchangedRegions", .{}) != null);

    // Theme creation attaches the same service once for the service and controller.
    const before_theme = configuration.change_emitter.listenerCount();
    const themes = try wb.theme_controller.ensureThemeService();
    try std.testing.expect(themes.configuration == configuration);
    try std.testing.expect(themes.configuration_listener != null);
    try std.testing.expect(wb.theme_controller.configuration_listener != null);
    try std.testing.expectEqual(.plain, wb.theme_controller.icon_presentation.font_mode);
    try std.testing.expectEqual(before_theme + 2, configuration.change_emitter.listenerCount());
    try std.testing.expectEqual(themes, try wb.theme_controller.ensureThemeService());
    try std.testing.expectEqual(before_theme + 2, configuration.change_emitter.listenerCount());

    const git_listener = wb.workspace_extensions.git.model.configuration_listener;
    const terminal_listener = wb.terminal_controller.configuration.listener;
    const breadcrumbs_listener = wb.breadcrumbs.configuration_listener;
    const theme_service_listener = themes.configuration_listener;
    const theme_controller_listener = wb.theme_controller.configuration_listener.?.listener_id;

    _ = try DesktopMain.startup(wb);
    try std.testing.expectEqual(git_listener, wb.workspace_extensions.git.model.configuration_listener);
    try std.testing.expectEqual(terminal_listener, wb.terminal_controller.configuration.listener);
    try std.testing.expectEqual(breadcrumbs_listener, wb.breadcrumbs.configuration_listener);
    try std.testing.expectEqual(theme_service_listener, themes.configuration_listener);
    try std.testing.expectEqual(theme_controller_listener, wb.theme_controller.configuration_listener.?.listener_id);

    // The first settings edit refreshes icon consumers exactly once.
    const Counter = struct {
        count: usize = 0,
        fn changed(self: *@This()) !void {
            self.count += 1;
        }
    };
    var icons: Counter = .{};
    const icon_listener = try wb.theme_controller.on_did_change_icons.listenSignal(&icons, Counter.changed);
    defer icon_listener.dispose();
    const listeners_before_edit = configuration.change_emitter.listenerCount();
    try wb.setUserConfigurationValue("workbench.iconMode", .{ .string = "nerd" });
    try std.testing.expectEqual(@as(usize, 1), icons.count);
    try std.testing.expectEqual(.nerd, wb.theme_controller.icon_presentation.font_mode);
    try std.testing.expectEqual(listeners_before_edit, configuration.change_emitter.listenerCount());
    try std.testing.expectEqual(theme_controller_listener, wb.theme_controller.configuration_listener.?.listener_id);
    try std.testing.expectEqual(theme_service_listener, themes.configuration_listener);

    // Migrations stay at their registered Eventually phase.
    try eventuallyContributions(wb);
    try std.testing.expect(wb.configuration_migrations.started);
    try std.testing.expect(configuration.getValue("diffEditor.experimental.collapseUnchangedRegions", .{}) == null);
    try std.testing.expectEqual(true, configuration.getValue("diffEditor.hideUnchangedRegions.enabled", .{}).?.bool);
}

test "workbench startup creates the live editor part and applies extraClasses before the first frame" {
    const extra: u16 = 0x00ef;
    const wb_window = try TestWindow.initWithOptions(std.testing.allocator, std.testing.io, &.{}, 80, 24, .{ .extra_classes = &.{extra} }, null);
    const wb = wb_window.workbench;
    defer wb_window.deinit();
    const main = wb.layout.main_container.?;
    try std.testing.expect(main.hasClass(workbench_css.workbench.Class.monaco_workbench));
    try std.testing.expect(main.hasClass(extra));
    var child = main.firstChild();
    inline for (.{ .activitybar, .sidebar, .editor, .panel, .statusbar }) |id| {
        const container = (try wb.layout.getPart(id)).getContainer().?;
        try std.testing.expectEqual(child, container);
        try std.testing.expect(container.hasClass(@field(workbench_css.part.Class, @tagName(id))));
        try std.testing.expectEqualStrings("workbench.parts." ++ @tagName(id), container.getAttribute("id").?);
        child = container.nextSibling();
    }
    try std.testing.expect(child == null);
    for ([_]workbench_layout.Parts{ .activitybar, .sidebar }) |id| {
        const node = (try wb.layout.getPart(id)).getContainer().?;
        try std.testing.expect(node.hasClass(workbench_css.part.Class.left));
    }
    try wb.layout.setSideBarPosition(.right);
    const sidebar_node = (try wb.layout.getPart(.sidebar)).getContainer().?;
    try std.testing.expect(sidebar_node.hasClass(workbench_css.part.Class.right));
    try std.testing.expect(!sidebar_node.hasClass(workbench_css.part.Class.left));
    try wb.layout.setSideBarPosition(.left);
    const status = (try wb.layout.getPart(.statusbar)).getContainer().?;
    try std.testing.expectEqual(.footer, status.tag());
    try std.testing.expectEqualStrings("status", status.getAttribute("role").?);
    try std.testing.expectEqualStrings("off", status.getAttribute("aria-live").?);
    const part = try wb.layout.getPart(.editor);
    const editor = part.getContainer().?;
    try std.testing.expectEqual(main, editor.parent.?);
    try std.testing.expect(editor.hasClass(workbench_css.part.Class.part));
    try std.testing.expect(editor.hasClass(workbench_css.part.Class.editor));
    try std.testing.expectEqualStrings("workbench.parts.editor", editor.getAttribute("id").?);
    try std.testing.expectEqualStrings("main", editor.getAttribute("role").?);
    try std.testing.expectEqual(editor, part.content_area.?.parent.?);
    try std.testing.expectEqual(part.content_area.?, wb.part.grid_element.?.parent.?);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    try std.testing.expectEqual(wb.part.grid_element.?, wb.activePane().?.dom.?.split_view.parent.?);
    const tree = wb.ui_window.box_tree;
    for ([_]workbench_layout.Parts{ .activitybar, .sidebar, .editor, .panel, .statusbar }) |id| {
        const registered = try wb.layout.getPart(id);
        try std.testing.expectEqual(registered.bounds.?, tree.find(registered.getContainer().?).?.rect);
    }
    try std.testing.expectEqual(wb.activePane().?.rect, tree.find(wb.activePane().?.dom.?.split_view).?.rect);
    try wb.resize(95, 30);
    try renderFrame(wb, &out.writer);
    try std.testing.expectEqual(@as(f64, 95), tree.find(main).?.rect.floatW());
    try std.testing.expectEqual(@as(f64, 30), tree.find(main).?.rect.floatH());
    try std.testing.expectEqual(part.bounds.?, tree.find(editor).?.rect);
    try std.testing.expectEqual(main, wb.layout.main_container.?);
}

test "built-in extension active editor event follows mounted controls without an input pump" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try seedFile(allocator, io, &tmp, "first.txt", "one");
    defer allocator.free(first);
    const second = try seedFile(allocator, io, &tmp, "second.txt", "two");
    defer allocator.free(second);
    const window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    const State = struct {
        first: []const u8,
        second: []const u8,
        count: usize = 0,
        last: enum { none, first, second, unexpected } = .none,
        fn changed(context: *anyopaque, editor: ?@import("../vs/workbench/api/common/extensionApi.zig").ITextEditor) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            self.last = if (editor) |value| (if (std.mem.eql(u8, value.path, self.first)) .first else if (std.mem.eql(u8, value.path, self.second)) .second else .unexpected) else .none;
        }
    };
    var state = State{ .first = first, .second = second };
    const registration = try wb.builtin_host.context.editors.onDidChangeActiveEditor(.{ .context = &state, .callback = State.changed });
    defer registration.dispose();
    try wb.openPath(first);
    try std.testing.expectEqual(@as(usize, 1), state.count);
    try std.testing.expect(state.last == .first);
    try wb.openPath(second);
    try std.testing.expectEqual(@as(usize, 2), state.count);
    try std.testing.expect(state.last == .second);
    try wb.group_actions.activateIndex(0);
    try std.testing.expect(state.last == .first);
    try std.testing.expectEqual(@as(usize, 3), state.count);
}

test "editor and quick input focus events precede the next terminal frame" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try seedFile(allocator, io, &tmp, "first.txt", "one");
    defer allocator.free(first);
    const second = try seedFile(allocator, io, &tmp, "second.txt", "two");
    defer allocator.free(second);
    const window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.openPath(first);
    const a = wb.activeTab().?;
    try std.testing.expect(a.view.isFocused());
    try wb.openPath(second);
    const b = wb.activeTab().?;
    try std.testing.expect(!a.view.isFocused());
    try std.testing.expect(b.view.isFocused());
    try wb.group_actions.activateIndex(0);
    try std.testing.expect(a.view.isFocused());
    try std.testing.expect(!b.view.isFocused());

    const group = wb.service.activeGroup();
    const keys = &wb.context_keys;
    try std.testing.expect(keys.getValue("editorTextFocus").boolean);
    try wb.quick_access.showCommandPicker();
    try std.testing.expectEqual(group, wb.service.activeGroup());
    try std.testing.expectEqual(a, wb.activeTab().?);
    try std.testing.expect(!keys.getValue("editorTextFocus").boolean);
    try std.testing.expect(!a.view.isFocused());
    const target = wb.ui_window.document().focusedElement() orelse return error.TestExpectedQuickInput;
    try std.testing.expect(wb.layout.isOverlayTarget(target));
    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!wb.quick_access.isOpen());
    try std.testing.expect(a.view.isFocused());

    wb.focusStatusBar();
    try std.testing.expectEqual(group, wb.service.activeGroup());
    try std.testing.expect(!a.view.isFocused());
    try std.testing.expect(!keys.getValue("editorTextFocus").boolean);
    wb.focusEditor();
    try std.testing.expect(a.view.isFocused());
}

test "Workbench listens to window focus and dialog visibility through services" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 60, 15);
    defer window.deinit();
    const wb = window.workbench;
    const storage = @import("../vs/platform/storage/common/storage.zig");
    const dialogs = @import("../vs/platform/dialogs/common/dialogs.zig");
    const Listener = struct {
        count: usize = 0,
        fn saved(event: storage.IWillSaveStateEvent, self: *@This()) !void {
            try std.testing.expectEqual(storage.WillSaveStateReason.none, event.reason);
            self.count += 1;
        }
        fn confirmed(_: *anyopaque, _: dialogs.IConfirmationResult) void {}
    };
    var listener: Listener = .{};
    const id = try wb.core.storage_api.on_will_save_state.listen(&listener, Listener.saved);
    defer wb.core.storage_api.on_will_save_state.unlisten(id);
    const toasts = wb.core.notification_controller.?.toasts;
    try wb.host_service.setFocus(false);
    try std.testing.expect(!toasts.window_focused);
    try std.testing.expectEqual(@as(usize, 1), listener.count);
    // Identical focus reports are not new window transitions.
    try wb.host_service.setFocus(false);
    try std.testing.expectEqual(@as(usize, 1), listener.count);
    try wb.host_service.setFocus(true);
    try std.testing.expect(toasts.window_focused);
    try wb.host_service.setFocus(false);
    try std.testing.expectEqual(@as(usize, 2), listener.count);

    const main = wb.layout.main_container.?;
    const class = workbench_css.workbench.Class.modal_dialog_visible;
    try std.testing.expect(!main.hasClass(class));
    const handle = try wb.dialog_api.confirm(.{ .message = "Confirm" }, .{ .context = &listener, .complete = Listener.confirmed });
    try std.testing.expect(main.hasClass(class));
    try std.testing.expect(wb.ui_window.hasModalOverlay());
    _ = try wb.window_keybindings.get();
    var shortcut = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    wb.ui_window.document().dispatchEvent(&shortcut);
    try std.testing.expect(shortcut.default_prevented and shortcut.propagation_stopped);
    try std.testing.expect(!wb.isQuickAccessOpen());
    try std.testing.expect(wb.isDialogOpen());
    handle.cancel();
    try std.testing.expect(!wb.ui_window.hasModalOverlay());
    try std.testing.expect(!main.hasClass(class));
}

test "Built-in window actions switch and force-close only in the active group" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try seedFile(allocator, std.testing.io, &tmp, "first.txt", "first");
    defer allocator.free(first);
    const second = try seedFile(allocator, std.testing.io, &tmp, "second.txt", "second");
    defer allocator.free(second);
    const window = try TestWindow.init(allocator, std.testing.io, &.{first}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    const actions = wb.builtin_host.context.window;
    const left = wb.activePane().?;
    try wb.commands.execute("workbench.action.splitEditorRight");
    const right = wb.activePane().?;
    try wb.openPath(second);
    try wb.activeTab().?.editor.insertText("changed");
    try actions.switchTab(1);
    try std.testing.expectEqual(right, wb.activePane().?);
    try std.testing.expectEqualStrings("first.txt", wb.activeTab().?.input.getName());
    try actions.switchTab(-1);
    try std.testing.expectEqualStrings("second.txt", wb.activeTab().?.input.getName());
    try actions.forceCloseActive();
    try std.testing.expect(!wb.isDialogOpen());
    try std.testing.expectEqual(1, right.tabs.items.len);
    try wb.openPath(second);
    try wb.activeTab().?.editor.insertText("change again");
    try actions.forceCloseActiveGroup();
    try std.testing.expect(!wb.isDialogOpen());
    try std.testing.expectEqual(1, wb.groupCount());
    try std.testing.expectEqual(left, wb.activePane().?);
    try std.testing.expectEqualStrings("first.txt", wb.activeTab().?.input.getName());
}

test "Markdown client follows workspace and configuration events without an editor" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, std.testing.io, &tmp, "notes.md", "# Notes");
    defer a.free(path);
    const root = std.fs.path.dirname(path).?;
    const window = try TestWindow.init(a, std.testing.io, &.{}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const settings = try seedFile(a, std.testing.io, &tmp, "settings.json", "{}");
    defer a.free(settings);
    try wb.setUserSettingsPaths(&.{settings});
    try wb.language_extensions.enable();
    const markdown = wb.language_extensions.markdown_extension.?.adapter.features;
    try std.testing.expectEqual(0, markdown.workspace_folders.len);
    try wb.workspace.addFolder(root);
    try std.testing.expectEqual(@as(f64, 1), wb.context_keys.getValue("workspaceFolderCount").number);
    try std.testing.expectEqual(1, markdown.workspace_folders.len);
    try std.testing.expectEqualStrings(root, markdown.workspace_folders[0]);
    try wb.setWorkspaceFolders(&.{});
    try std.testing.expectEqual(@as(f64, 0), wb.context_keys.getValue("workspaceFolderCount").number);
    try std.testing.expectEqual(0, markdown.workspace_folders.len);
    try wb.setUserConfigurationValue("markdown.preferredMdPathExtensionStyle", .{ .string = "removeExtension" });
    try std.testing.expectEqual(.remove_extension, markdown.preferred_md_path_extension_style);
}

test "In-process language clients track shared models without an editor" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const resolver = &wb.text_model_resolver;
    const uri = try std.Uri.parse("test-language:/first.txt");
    var first = try resolver.createResolvedModelReference(uri, "first.txt", "one", true);
    try wb.language_extensions.enable();
    const json = wb.language_extensions.json.?.features.?;
    const markdown = wb.language_extensions.markdown_extension.?.adapter.features;
    try std.testing.expectEqual(1, json.documents.items.len);
    try std.testing.expectEqual(1, markdown.documents.items.len);
    var shared = try resolver.acquireModelReference(uri);
    first.dispose();
    var second = try resolver.createResolvedModelReference(try std.Uri.parse("test-language:/second.txt"), "second.txt", "two", true);
    defer second.dispose();
    try std.testing.expectEqual(2, json.documents.items.len);
    try std.testing.expectEqual(2, markdown.documents.items.len);
    shared.dispose();
    _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
    try std.testing.expectEqual(1, json.documents.items.len);
    try std.testing.expectEqual(1, markdown.documents.items.len);
    try std.testing.expectEqual(0, wb.tabCount());
}

test "Copy metadata follows text focus across both diff editors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "file.txt", "one");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{}, 100, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one", "two", "original", "modified");
    const diff = wb.activeTab().?.diff.?.widget;
    var frame: std.Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();
    for ([_]*Editor{ diff.modified_editor, diff.original_editor }, [_][]const u8{ "two", "one" }) |editor, expected| {
        if (diff.focusedEditor() != editor) try diff.switchSide();
        try renderFrame(wb, &frame.writer);
        try std.testing.expect(editor.hasViewFocus());
        try editor.setSelection(Range.init(1, 1, 1, 4));
        for ([_]bool{ false, true }) |keyboard| {
            try wb.clipboard_api.writeText("before");
            if (keyboard) {
                try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } }));
            } else {
                try wb.commands.execute("editor.action.clipboardCopyAction");
            }
            try std.testing.expectEqualStrings(expected, wb.clipboard_service.text.?);
            try std.testing.expect(wb.clipboard_service.metadataFor(expected, "application/vnd.code.copymetadata") != null);
        }
    }
}

const chooseContextMenuItem = TestWindow.chooseContextMenuItem;

test "Workbench: window Io yields through the native dispatcher and resumes on the window thread" {
    const allocator = std.testing.allocator;
    const workbench_window = try TestWindow.init(allocator, std.testing.io, &.{}, 40, 10);
    defer workbench_window.deinit();
    const wb = workbench_window.workbench;
    const io = wb.asyncIo();
    const Probe = struct {
        owner: std.Thread.Id,
        phase: u8 = 0,
        reply: Io.Event = .unset,
        complete: bool = false,
        fn request(self: *@This(), serial: Io) !void {
            try std.testing.expectEqual(self.owner, std.Thread.getCurrentId());
            self.phase = 1;
            try self.reply.wait(serial);
            try std.testing.expectEqual(self.owner, std.Thread.getCurrentId());
            try std.testing.expectEqual(@as(u8, 2), self.phase);
            self.complete = true;
        }
        fn respond(self: *@This(), serial: Io) !void {
            try std.testing.expectEqual(self.owner, std.Thread.getCurrentId());
            try std.testing.expectEqual(@as(u8, 1), self.phase);
            self.phase = 2;
            self.reply.set(serial);
        }
    };
    var probe: Probe = .{ .owner = std.Thread.getCurrentId() };
    var request = try io.concurrent(Probe.request, .{ &probe, io });
    defer request.cancel(io) catch {};
    _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
    try std.testing.expectEqual(@as(u8, 1), probe.phase);
    var response = try io.concurrent(Probe.respond, .{ &probe, io });
    defer response.cancel(io) catch {};
    const deadline = time_compat.milliTimestamp(std.testing.io) + 3000;
    while (!probe.complete and time_compat.milliTimestamp(std.testing.io) < deadline) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (!probe.complete) try wb.worker_io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expect(probe.complete);
    try request.await(io);
    try response.await(io);
}

test "Workbench: closing a diff cancels its outstanding JSON hover" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "hover.json", "{}");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 120, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "{\"word\":1}", "{\"word\":2}", "Original", "Modified");
    const deadline = time_compat.milliTimestamp(io) + 5000;
    while (wb.language_extensions.json.?.client == null and time_compat.milliTimestamp(io) < deadline) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 1);
    }
    const client = wb.language_extensions.json.?.client orelse return error.JsonClientDidNotStart;
    const editor = wb.activeTab().?.diff.?.widget.modified_editor;
    const HoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    const controller = editor.getContribution(HoverController).?;
    controller.showContentHover(Range.init(1, 3, 1, 4), .immediate, .keyboard, true);
    // Close before the window dispatches the worker's reply.
    var handlers = client.handlers.valueIterator();
    while (handlers.next()) |handler| {
        if (handler.* == .hover) return;
    }
    return error.ExpectedPendingJsonHover;
}

test "Workbench: JSON activation follows a language change on an unmounted model" {
    const io = std.testing.io;
    const window = try TestWindow.init(std.testing.allocator, io, &.{}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    var reference = try wb.text_model_resolver.createResolvedModelReference(try std.Uri.parse("test-language:/activation.txt"), "activation.txt", "{}", true);
    defer reference.dispose();
    try std.testing.expectEqual(0, wb.tabCount());
    try std.testing.expect(wb.language_extensions.json.?.activation == null and wb.language_extensions.json.?.client == null);
    const document = @TypeOf(wb.text_model_resolver).documentOf(reference);
    try document.setLanguage("jsonc");
    try std.testing.expect(wb.language_extensions.json.?.activation != null);
    const job = wb.language_extensions.json.?.activation;
    try document.setLanguage("json");
    try std.testing.expectEqual(job, wb.language_extensions.json.?.activation);
    const deadline = time_compat.milliTimestamp(io) + 5000;
    while (wb.language_extensions.json.?.client == null and time_compat.milliTimestamp(io) < deadline) {
        const redraw = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        if (wb.language_extensions.json.?.client != null) {
            try std.testing.expect(redraw);
            break;
        }
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(wb.language_extensions.json.?.client != null);
    try std.testing.expectEqual(0, wb.tabCount());
}

test "Workbench: JSON lazy activation, completion, and formatting use the window dispatcher" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "format.json", "{\"a\":1}");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();

    // Lazy in-process JSON activation completes via the window dispatcher without blocking.
    const start_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (wb.language_extensions.json.?.client == null and time_compat.milliTimestamp(std.testing.io) < start_deadline) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expect(wb.language_extensions.json.?.client != null);

    const editor = wb.activeTab().?.editor;
    try editor.formatDocument();
    try std.testing.expect(editor.pending_format != null);
    try expectLine(editor.model, 1, "{\"a\":1}");
    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (editor.pending_format != null and time_compat.milliTimestamp(std.testing.io) < deadline) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expect(editor.pending_format == null);
    var formatted = try editor.model.getValue(.TextDefined, false);
    defer formatted.deinit();
    try std.testing.expect(std.mem.indexOf(u8, formatted.items, ": 1") != null);

    // The deferred provider must not run its reply callback from the server
    // thread or while the initiating editor command is on the stack.
    const Completion = @import("../vs/editor/common/languages/completion.zig");
    const Probe = struct {
        done: bool = false,
        count: usize = 0,
        owner: std.Thread.Id,
        fn ready(context: *anyopaque, _: *anyopaque, result: anyerror!Completion.CompletionList) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(self.owner == std.Thread.getCurrentId());
            self.done = true;
            if (result) |list| self.count = list.items.len else |_| {}
        }
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var probe: Probe = .{ .owner = std.Thread.getCurrentId() };
    const providers = try wb.language_extensions.features.?.completion_provider.ordered(a, editor.model, false);
    defer a.free(providers);
    var json_provider: ?Completion.CompletionItemProvider = null;
    for (providers) |provider| {
        if (provider.provide_completion_items_deferred != null) json_provider = provider;
    }
    const active_provider = json_provider orelse return error.MissingDeferredCompletionProvider;
    const request = (try active_provider.provide_completion_items_deferred.?(active_provider.context, arena.allocator(), editor.model.interface(), Position.init(2, 4), .{}, .None)).?;
    defer request.cancel(request.context);
    request.on_complete(request.context, &probe, Probe.ready);
    try std.testing.expect(!probe.done);
    const completion_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (!probe.done and time_compat.milliTimestamp(std.testing.io) < completion_deadline) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expect(probe.done);
}

test "Workbench: JSON settings refresh diagnostics on open tabs without polling" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings_path = try seedFile(a, io, &tmp, "settings.json", "{}");
    defer a.free(settings_path);
    const json_path = try seedFile(a, io, &tmp, "broken.json", "{\"a\": }");
    defer a.free(json_path);

    const window = try TestWindow.init(a, io, &.{json_path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings_path});
    try wb.language_extensions.enable();

    const editor = wb.activeTab().?.editor;
    const json_features = wb.language_extensions.json.?.features orelse return error.MissingJsonFeatures;
    // Wait for lazy activation + initial diagnostics pull
    const deadline1 = time_compat.milliTimestamp(io) + 5000;
    while ((wb.language_extensions.json.?.client == null or json_features.errorCount(editor.document) == 0) and time_compat.milliTimestamp(io) < deadline1) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(wb.language_extensions.json.?.client != null);
    try std.testing.expect(json_features.errorCount(editor.document) > 0);

    // Disabling validation clears the diagnostics through the language client.
    try wb.configuration_api.updateValue("json.validate.enable", .{ .bool = false }, .USER);
    const deadline2 = time_compat.milliTimestamp(io) + 5000;
    while (json_features.errorCount(editor.document) > 0 and time_compat.milliTimestamp(io) < deadline2) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expectEqual(@as(usize, 0), json_features.errorCount(editor.document));

    // Re-enable validation -> diagnostics return
    try wb.configuration_api.updateValue("json.validate.enable", .{ .bool = true }, .USER);
    const deadline3 = time_compat.milliTimestamp(io) + 5000;
    while (json_features.errorCount(editor.document) == 0 and time_compat.milliTimestamp(io) < deadline3) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(json_features.errorCount(editor.document) > 0);
}

test "Workbench: semantic token foreground and font style reach terminal cells" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "semantic.txt", .data = "semanticX" });
    const path = try tmp.dir.realPathFileAlloc(io, "semantic.txt", a);
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 80, 24);
    defer window.deinit();
    const workbench = window.workbench;
    const model = workbench.activeTab().?.editor.model;
    const registry = @import("../vs/editor/common/tokenizationRegistry.zig").TokenizationRegistry;
    const Color = @import("../vs/base/common/color.zig").Color;
    const attributes = @import("../vs/editor/common/encodedTokenAttributes.zig");
    const sparse = @import("../vs/editor/common/tokens/sparseMultilineTokens.zig");
    const old = registry.instance.getColorMap();
    defer if (old) |map| registry.instance.setColorMap(map) else registry.instance.clearColorMap();
    const semantic_color: Color = .{ .r = 0x12, .g = 0xab, .b = 0x34, .a = 255 };
    const palette = [_]Color{ .black, .{ .r = 204, .g = 204, .b = 204, .a = 255 }, semantic_color };
    registry.instance.setColorMap(&palette);
    var metadata: attributes.TokenMetadata = @bitCast(@as(u32, 0));
    var control: attributes.SemanticMetadata = @bitCast(@as(u8, 0));
    control.useForeground = true;
    control.useBold = true;
    metadata.languageId = @bitCast(control);
    metadata.foreground = 2;
    metadata.fontStyle.bold = true;
    var tokens: std.ArrayList(sparse.SparseToken) = .empty;
    try tokens.append(a, .init(0, 8, 9, metadata));
    var pieces = [_]sparse.SparseMultilineTokens{.create(a, 1, tokens)};
    try model.setSemanticTokens(&pieces, true);
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try renderFrame(workbench, &output.writer);
    const grid = workbench.ui_window.grid();
    const wanted = ui.cell.packColor(.{ .r = semantic_color.r, .g = semantic_color.g, .b = semantic_color.b });
    var found = false;
    for (grid.cluster, 0..) |glyph, index| {
        if (glyph == 'X' and grid.fg[index] == wanted and (grid.attrs[index] & ui.cell.Attr.bold) != 0) found = true;
    }
    try std.testing.expect(found);
}

test "Workbench: ExtensionHostRuntime.startAsync fails fast when extensionHost.mjs is missing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    const window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    defer window.deinit();
    const workbench = window.workbench;
    const enablement = try @import("../vs/workbench/services/extensionManagement/browser/extensionEnablementService.zig").ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    const service = try extensions_service_mod.ExtensionsWorkbenchService.init(allocator, io, .{ .enablement = enablement });
    defer service.deinit();

    const Extensions = @import("../vs/workbench/api/browser/extensionHostAdapter.zig").Extensions;
    var host: ?*Extensions = null;
    defer if (host) |ext| ext.deinit();
    var runtime: @import("../vs/workbench/electron-browser/extensionHostRuntime.zig").ExtensionHostRuntime = .{
        .runtime_host = workbench.extensionHostRuntimeHost(),
        .service = service,
        .host = &host,
        .user_data_dir = root,
        .runtime_dir = root,
    };
    try runtime.attach();
    defer runtime.detach();

    try std.testing.expectError(
        error.ExtensionHostBundleMissing,
        runtime.startAsync(&.{.{ .path = root }}, null, null),
    );
    try std.testing.expect(host == null);
    try std.testing.expect(runtime.pending_start == null);
}

test "workbench paints ordinary DOM children and hit-tests the same stacking order" {
    const allocator = std.testing.allocator;
    const fixture = try TestWindow.init(allocator, std.testing.io, &.{}, 40, 10);
    defer fixture.deinit();
    const wb = fixture.workbench;
    const main = wb.layout.main_container.?;
    const doc = main.ownerDocument();
    const top = try main.appendChild(try doc.createElement(.div));
    const bottom = try main.appendChild(try doc.createElement(.div));
    for ([_]*ui.Node{ top, bottom }, [_]i32{ 3, 2 }, [_][]const u8{ "A", "B" }) |node, level, label| {
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 3 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = 1 },
            .z_index = level,
        });
        try node.setTextContent(label);
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_]*ui.Node{ top, bottom }, [_]u32{ 'A', 'B' }) |expected, cp| {
        try renderFrame(wb, &out.writer);
        try std.testing.expectEqual(cp, wb.ui_window.grid().cluster[3]);
        try std.testing.expectEqual(expected, (try wb.ui_window.elementFromPoint(3, 0)).?);
        expected.remove();
    }
}

test "overlay surface paints popups above the UI surface and cell content" {
    const allocator = std.testing.allocator;
    const wb_window = try TestWindow.init(allocator, std.testing.io, &.{}, 40, 10);
    defer wb_window.deinit();
    const wb = wb_window.workbench;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const before = try wb.ui_window.grid().rowText(allocator, 0);
    defer allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "OVERLAY") == null);

    const doc = wb.ui_window.document();
    const popup = try doc.createElement(.div);
    try popup.setStyle(.{
        .position = .absolute,
        .z_index = std.math.maxInt(i32), // Same stacking level as ui.Select popups.
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
    });
    _ = try popup.appendChild(try doc.createText("OVERLAY"));
    _ = try doc.root.?.appendChild(popup);

    try renderFrame(wb, &out.writer);
    const painted = try wb.ui_window.grid().rowText(allocator, 0);
    defer allocator.free(painted);
    try std.testing.expect(std.mem.indexOf(u8, painted, "OVERLAY") != null);

    // Removing the node restores the pre-popup frame.
    popup.remove();
    try renderFrame(wb, &out.writer);
    const after = try wb.ui_window.grid().rowText(allocator, 0);
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "OVERLAY") == null);
}

test "golden frame: empty workbench chrome at 80x24" {
    const wb_window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    defer wb_window.deinit();
    try @import("test/goldenFrame.zig").expectFrame(std.testing.allocator, wb_window.workbench, "chrome-empty-80x24");
}

test "golden frame: workspace chrome at 80x24" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "alpha.txt", .data = "hello golden\nsecond line\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "beta.txt", .data = "beta\n" });
    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "const x = 1;\n" });

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const file = try std.fmt.allocPrint(allocator, "{s}/alpha.txt", .{root});
    defer allocator.free(file);

    const wb_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    defer wb_window.deinit();
    const wb = wb_window.workbench;
    try wb.setWorkspaceFolders(&.{root});
    try setWideSidebar(wb);
    try wb.initSidebarFromWorkspace();
    pumpSidebarForTests(wb);
    try wb.openPath(file);
    pumpOpenForTests(wb);

    const golden = @import("test/goldenFrame.zig");
    const replacements = [_]golden.Replacement{
        .{ .from = root, .to = "<ws>" },
        .{ .from = &tmp.sub_path, .to = "<tmp>" },
    };
    try golden.expectFrameNormalized(allocator, wb, "chrome-workspace-80x24", &replacements);
}

test "golden frame: dirty close dialog over the workspace chrome" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "close.txt", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "other\n" });

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const file = try std.fmt.allocPrint(allocator, "{s}/close.txt", .{root});
    defer allocator.free(file);

    const wb_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    defer wb_window.deinit();
    const wb = wb_window.workbench;
    try wb.setWorkspaceFolders(&.{root});
    try setWideSidebar(wb);
    try wb.initSidebarFromWorkspace();
    pumpSidebarForTests(wb);
    try wb.openPath(file);
    pumpOpenForTests(wb);
    try wb.activeTab().?.ensureControllers();
    try wb.activeTab().?.editor.insertText("x");
    _ = try wb.closeTab(wb.activePane().?, wb.activeTab().?);
    try std.testing.expect(wb.isDialogOpen());

    const golden = @import("test/goldenFrame.zig");
    const replacements = [_]golden.Replacement{
        .{ .from = root, .to = "<ws>" },
        .{ .from = &tmp.sub_path, .to = "<tmp>" },
    };
    try golden.expectFrameNormalized(allocator, wb, "chrome-dialog-80x24", &replacements);
}

test "Workbench: status bar renders Nerd Font codicons and updates on iconMode change" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "status_icons.txt", "hello");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const settings_file = try std.fs.path.join(allocator, &.{ root, "settings.json" });
    defer allocator.free(settings_file);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try restoreContributions(workbench);
    try workbench.setUserSettingsPaths(&.{settings_file});
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);
    try workbench.language_extensions.enable();
    workbench.theme_controller.applyThemeSettings();

    // Entries added after applyThemeSettings() must inherit the active theme
    // and its IIconPresenter so inline codicons resolve to Nerd Font glyphs.
    const repo_entry = try workbench.statusbar.addEntry(.{ .name = "Provider", .text = "$(repo) repo" }, "status.scm.provider", .left, .{ .number = 10001 });
    defer repo_entry.dispose();
    const branch_entry = try workbench.statusbar.addEntry(.{ .name = "Branch", .text = "$(git-branch) main" }, "status.scm.0", .left, .{ .number = 10000 });
    defer branch_entry.dispose();
    const sync_entry = try workbench.statusbar.addEntry(.{ .name = "Sync", .text = "$(sync)" }, "status.scm.1", .left, .{ .location = .{ .location = .{ .id = "status.scm.0", .priority = 10000 }, .alignment = .right, .compact = true } });
    defer sync_entry.dispose();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const nerd_row = try workbench.ui_window.grid().rowText(allocator, workbench.statusbar.main_part.rect.y.snap());
    defer allocator.free(nerd_row);
    try std.testing.expect(std.mem.indexOf(u8, nerd_row, "\u{ea62} repo") != null);
    try std.testing.expect(std.mem.indexOf(u8, nerd_row, "\u{ea68} main") != null);
    try std.testing.expect(std.mem.indexOf(u8, nerd_row, "\u{ea77}") != null);
    try std.testing.expect(std.mem.indexOf(u8, nerd_row, "\u{ea87} 0 \u{ea6c} 0") != null);

    // An open popup and the status bar must observe the same icon event.
    try workbench.commands.execute("editor.action.showContextMenu");
    const menu = workbench.context_menu_service.current orelse return error.MissingMenu;
    const popup = menu.popup orelse return error.MissingPopup;
    const focused = workbench.ui_window.document().activeElement();
    try std.testing.expectEqualStrings("\u{eab2}", popup.options.theme.check_text);
    try std.testing.expectEqualStrings("\u{eab6}", popup.options.theme.submenu_text);

    // Switching iconMode to plain invalidates the cached status bar and
    // repaints the plain fallback glyphs.
    try workbench.setUserConfigurationValue("workbench.iconMode", .{ .string = "plain" });
    try std.testing.expectEqual(.plain, workbench.theme_controller.icon_presentation.font_mode);
    try std.testing.expectEqual(menu, workbench.context_menu_service.current.?);
    try std.testing.expectEqual(popup, menu.popup.?);
    try std.testing.expectEqual(focused, workbench.ui_window.document().activeElement());
    try std.testing.expectEqualStrings("✓", popup.options.theme.check_text);
    try std.testing.expectEqualStrings("●", popup.options.theme.radio_text);
    try std.testing.expectEqualStrings("›", popup.options.theme.submenu_text);
    workbench.context_menu_service.hideContextMenu();
    try renderFrame(workbench, &out.writer);

    const plain_row = try workbench.ui_window.grid().rowText(allocator, workbench.statusbar.main_part.rect.y.snap());
    defer allocator.free(plain_row);
    try std.testing.expect(std.mem.indexOf(u8, plain_row, "\u{25a3} repo") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_row, "\u{2387} main") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_row, "\u{21bb}") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_row, "\u{2716} 0 \u{26a0} 0") != null);
}

test "Workbench: switching to the terminal view creates a terminal before paint" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    const service = try TerminalService.init(std.testing.allocator, std.testing.io, .{ .launch = launchFakeTerminal });
    try wb.terminal_controller.attachService(service);
    try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
    try std.testing.expect(try wb.openPanelContainer(TERMINAL_CONTAINER_ID));
    try std.testing.expectEqual(@as(usize, 1), service.count());
    try std.testing.expect(wb.terminal_controller.service == service);
    const message = wb.panel_part.base.placeholder orelse return error.MissingEmptyMessage;
    try std.testing.expect(message.style().display == .none);
    try wb.resize(96, 32);
    try std.testing.expect(wb.geometry().panelShown());
    try std.testing.expectEqual(wb.geometry().panelRect(), wb.terminal_controller.tabbed_view.panel_rect);

    // Switching away and back does not create a second terminal.
    try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
    try std.testing.expect(try wb.openPanelContainer(TERMINAL_CONTAINER_ID));
    try std.testing.expectEqual(@as(usize, 1), service.count());
}

test "Workbench: list-search and empty-view host overlays render through DOM" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const window = try TestWindow.init(allocator, io, &.{}, 64, 16);
    defer window.deinit();
    const wb = window.workbench;
    if (!wb.geometry().sidebarShown()) try wb.commands.execute("workbench.action.toggleSidebarVisibility");
    try std.testing.expect(wb.geometry().sidebarShown());
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "abc.txt", "hello");
    defer allocator.free(path);
    try setWideSidebar(wb);
    try wb.initSidebar(std.fs.path.dirname(path).?);
    pumpSidebarForTests(wb);
    wb.focusSidebar();
    var slash = ui.KeyEvent{ .key = .{ .text = "/" } };
    try std.testing.expect(dispatchWindowKey(wb, &slash));
    var type_abc = ui.KeyEvent{ .key = .{ .text = "abc" } };
    try std.testing.expect(dispatchWindowKey(wb, &type_abc));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const text = try frameText(allocator, wb.ui_window.grid());
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "/abc") != null);
    const search_label = wb.list_search_controller.title_bar.?;
    const content = wb.sidebar_part.pane.content_area.?;
    try std.testing.expect(content.parent == wb.layout.getContainer(.sidebar));
    try std.testing.expect(search_label.parent == content);
    const search_segment = search_label.firstChild().?;
    try std.testing.expect(wb.ui_window.document().focusedElement() == search_segment.nextSibling().?);
    const query_bounds = search_segment.nextSibling().?.boundingRect();
    const cursor = terminal_workbench.cursorCell(wb) orelse return error.MissingSearchCursor;
    try std.testing.expectEqual(query_bounds.y.snap(), cursor.row);
    try std.testing.expectEqual(query_bounds.x.snap() + 3, cursor.col);
    var backspace = ui.KeyEvent{ .key = .backspace };
    try std.testing.expect(dispatchWindowKey(wb, &backspace));
    var type_d = ui.KeyEvent{ .key = .{ .text = "d" } };
    try std.testing.expect(dispatchWindowKey(wb, &type_d));
    try std.testing.expectEqualStrings("abd", search_segment.nextSibling().?.firstChild().?.textData());
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    try std.testing.expect(wb.list_search_controller.title_bar.? == search_label);
    try std.testing.expect(search_label.firstChild().? == search_segment);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "/abd") != null);

    // A registered composite without a body shows the sidebar placeholder.
    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(dispatchWindowKey(wb, &escape));
    const previous = wb.sidebar_part.pane.activeContainer().?;
    try wb.sidebar_part.pane.addPaneComposite(.{ .id = "phase6-placeholder", .name = "Empty" });
    try std.testing.expect(try wb.sidebar_part.openPaneComposite("phase6-placeholder"));
    try std.testing.expect(previous.parent == null);
    const empty = wb.sidebar_part.base.placeholder orelse return error.MissingEmptyMessage;
    try std.testing.expectEqualStrings("Nothing to show here", empty.firstChild().?.textData());
    const Probe = struct {
        fn layout(_: *anyopaque, _: *ui.Node, _: @import("../vs/workbench/browser/parts/paneCompositePart.zig").CompositeLayout) !bool {
            return true;
        }
    };
    try wb.sidebar_part.pane.registerBody("phase6-placeholder", .{ .context = wb, .layout = Probe.layout });
    try std.testing.expectEqual(.none, empty.style().display.?);
    wb.sidebar_part.pane.unregisterBody("phase6-placeholder");
    try std.testing.expect(empty.style().display == null);
    try std.testing.expect(wb.sidebar_part.base.placeholder.? == empty);
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    const placeholder = try frameText(allocator, wb.ui_window.grid());
    defer allocator.free(placeholder);
    try std.testing.expect(std.mem.indexOf(u8, placeholder, "Nothing to show here") != null);
    try std.testing.expect(wb.sidebar_part.base.placeholder.?.parent == wb.layout.getContainer(.sidebar));
    try std.testing.expect(wb.list_search_controller.title_bar.? == search_label);
    try std.testing.expect(wb.list_search_controller.title_bar.?.style().display == .none);
    const placeholder_node = wb.sidebar_part.base.placeholder.?;
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    try std.testing.expect(wb.sidebar_part.base.placeholder.? == placeholder_node);
}

test "Remaining commands: clipboard and caret edits use model undo and UTF-8 ranges" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "clipboard.txt", "éabc\nsecond");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    try editor.setSelection(.{ .startLineNumber = 1, .startColumn = 3, .endLineNumber = 1, .endColumn = 4 });
    try wb.commands.execute("editor.action.moveCarretLeftAction");
    const moved = try editor.model.getLineContent(1);
    defer moved.deinit();
    try std.testing.expectEqualStrings("aébc", moved.items);
    try wb.commands.execute("editor.action.clipboardCutAction");
    try std.testing.expectEqualStrings("a", wb.clipboard_service.text.?);
    try wb.commands.execute("editor.action.clipboardPasteAction");
    const pasted = try editor.model.getLineContent(1);
    defer pasted.deinit();
    try std.testing.expectEqualStrings("aébc", pasted.items);
    try editor.setCursorPosition(.{ .lineNumber = 2, .column = 1 });
    try wb.commands.execute("editor.action.clipboardCopyAction");
    try std.testing.expectEqualStrings("second\n", wb.clipboard_service.text.?);
    try wb.commands.execute("editor.action.clipboardPasteAction");
    try std.testing.expectEqual(@as(usize, 3), editor.model.getLineCount());
    try wb.commands.execute("undo");
    try std.testing.expectEqual(@as(usize, 2), editor.model.getLineCount());
}

test "Workbench: Ctrl+C copies the selection and flashes its range" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "copy-flash.txt", "alpha needle\nbravo needle");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const tab = wb.activeTab().?;
    const editor = tab.editor;
    wb.focusEditor();
    try editor.setSelection(.{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 1, .endColumn = 6 });
    // Dispatch through the editor shortcut path; this is the chord the window
    // resolves before the editor's own `dispatchShortcut` fallback.
    var copy = ui.KeyEvent{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    try tab.handleEditorKey(&copy, 0, null);
    try std.testing.expectEqualStrings("alpha", wb.clipboard_service.text.?);
    try std.testing.expect(editor.range_flash.active());
    try std.testing.expectEqual(@as(usize, 1), editor.flash_ranges.items.len);
    try std.testing.expectEqual(Range.init(1, 1, 1, 6), editor.flash_ranges.items[0]);
}

test "Workbench: default editor keybindings resolve through the ported registry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "keybindings.txt", "alpha");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const KeybindingService = @import("../vs/workbench/services/keybinding/browser/keybindingService.zig").KeybindingService;
    const Expect = struct {
        fn binding(service: *KeybindingService, alloc: std.mem.Allocator, command_id: []const u8, expected: []const u8) !void {
            const found = (try service.service.lookupKeybinding(alloc, command_id, false)) orelse
                return error.MissingDefaultBinding;
            const label = found.getUserSettingsLabel() orelse return error.MissingKeybindingLabel;
            try std.testing.expectEqualStrings(expected, label);
        }
    };

    // Unified workbench resolver contains both editor and workbench defaults.
    const global = try wb.window_keybindings.get();
    try Expect.binding(global, allocator, "editor.action.clipboardCopyAction", "ctrl+c");
    try Expect.binding(global, allocator, "editor.action.clipboardCutAction", "ctrl+x");
    try Expect.binding(global, allocator, "editor.action.clipboardPasteAction", "ctrl+v");
    // On POSIX, `workbench.action.suspend` (WorkbenchContrib, `!terminalFocus`)
    // shadows `undo` (EditorCore, `textInputFocus && !terminalFocus`) on Ctrl+Z.
    if (builtin.os.tag == .windows) {
        try Expect.binding(global, allocator, "undo", "ctrl+z");
    } else {
        try Expect.binding(global, allocator, "workbench.action.suspend", "ctrl+z");
    }
    try Expect.binding(global, allocator, "redo", "ctrl+y");
    try Expect.binding(global, allocator, "editor.action.selectAll", "ctrl+a");
    try Expect.binding(global, allocator, "editor.action.commentLine", "ctrl+/");
    try Expect.binding(global, allocator, "editor.fold", "ctrl+shift+[");
    try Expect.binding(global, allocator, "editor.action.jumpToBracket", "ctrl+shift+\\");
    try Expect.binding(global, allocator, "editor.action.removeBrackets", "ctrl+alt+backspace");
    try Expect.binding(global, allocator, "editor.action.selectNextOccurrence", "ctrl+d");
    try Expect.binding(global, allocator, "editor.action.selectAllOccurrences", "ctrl+shift+l");
    try Expect.binding(global, allocator, "cursorWordLeft", "ctrl+left");
    try Expect.binding(global, allocator, "actions.find", "ctrl+f");
    try Expect.binding(global, allocator, "editor.action.startFindReplaceAction", "ctrl+r");
    try Expect.binding(global, allocator, "workbench.action.files.save", "ctrl+s");
    try Expect.binding(global, allocator, "workbench.action.quickOpen", "ctrl+p");
}

test "Workbench: suspend is bound to ctrl+z unless the terminal has focus" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // POSIX job control.
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "suspend.txt", "alpha");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;

    const global = try wb.window_keybindings.get();
    const found = (try global.service.lookupKeybinding(allocator, "workbench.action.suspend", false)) orelse
        return error.MissingDefaultBinding;
    try std.testing.expectEqualStrings("ctrl+z", found.getUserSettingsLabel().?);

    // The native window supplies the real SIGTSTP stop; the command only
    // routes to it, so a counting handler proves the whole path.
    var suspends: usize = 0;
    wb.host_api.request_suspend = .{ .context = &suspends, .run = struct {
        fn run(context: *anyopaque) !void {
            const count: *usize = @ptrCast(@alignCast(context));
            count.* += 1;
        }
    }.run };
    defer wb.host_api.request_suspend = null;

    const ctrl_z = ui.KeyEvent{ .key = .{ .char = 'z' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowShortcut(wb, &ctrl_z));
    try std.testing.expectEqual(@as(usize, 1), suspends);

    // A focused integrated terminal keeps Ctrl+Z for the process running in
    // it, matching the shell's own job control on the same chord.
    const keys = &wb.context_keys;
    const terminal_focus = try keys.createKey("terminalFocus", .{ .boolean = true });
    terminal_focus.set(.{ .boolean = true });
    defer terminal_focus.set(.{ .boolean = false });
    try std.testing.expect(!dispatchWindowShortcut(wb, &ctrl_z));
    try std.testing.expectEqual(@as(usize, 1), suspends);
}

test "Remaining commands: terminal scroll extremes and persisted default profile" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{}, 70, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    const service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
    try wb.terminal_controller.attachService(service);
    if (service.profiles.items.len == 0) return error.SkipZigTest;
    try wb.commands.execute("workbench.action.terminal.selectDefaultProfile");
    const picker = wb.quick_access.inputService().pickerRef();
    picker.setActiveIndex(0);
    const expected_name = try allocator.dupe(u8, picker.activeItem().?.id);
    defer allocator.free(expected_name);
    var enter = ui.KeyEvent{ .key = .enter };
    wb.ui_window.document().dispatchEvent(&enter);
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqualStrings(expected_name, service.defaultProfile().?.profile_name);
    try std.testing.expectEqual(@as(usize, 0), service.count());
    wb.terminal_controller.newTerminal() catch |err| switch (err) {
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };
    const instance = service.at(0).?;
    var line_buffer: [64]u8 = undefined;
    for (0..60) |index| {
        const line = try std.fmt.bufPrint(&line_buffer, "line-{d}\r\n", .{index});
        instance.emulator.feed(line);
    }
    const content = wb.terminal_controller.tabbed_view.layoutForService(wb.geometry().panelRect(), service).terminal;
    const local = ui.Rect.fromFloats(0, 0, content.floatW(), content.floatH());
    var terminal_window = try ui.Window.init(allocator, .{ .cols = content.w.snap(), .rows = content.h.snap() });
    defer terminal_window.deinit();
    try terminal_view.paint(&instance.emulator, &terminal_window, local);
    const bottom = try terminal_window.grid().rowText(allocator, 0);
    defer allocator.free(bottom);
    try wb.commands.execute("workbench.action.terminal.scrollToTop");
    try terminal_view.paint(&instance.emulator, &terminal_window, local);
    const top = try terminal_window.grid().rowText(allocator, 0);
    defer allocator.free(top);
    try std.testing.expect(!std.mem.eql(u8, top, bottom));
    try wb.commands.execute("workbench.action.terminal.scrollToBottom");
    try terminal_view.paint(&instance.emulator, &terminal_window, local);
    const restored = try terminal_window.grid().rowText(allocator, 0);
    defer allocator.free(restored);
    try std.testing.expectEqualStrings(bottom, restored);
}

test "Workbench: host blur hides context menu and cancels active drags via focus listener" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "blur.txt", "hello world\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;

    const focus = wb.host_api.on_did_change_focus;
    const before = focus.listenerCount();
    const doc = wb.ui_window.document();
    try wb.commands.execute("editor.action.showContextMenu");
    try std.testing.expectEqual(before + 1, focus.listenerCount());
    try std.testing.expect(wb.ui_window.hasModalOverlay());
    var escape = ui.KeyEvent{ .key = .escape };
    doc.dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented and escape.propagation_stopped);
    try std.testing.expect(wb.context_menu_service.current == null);
    try std.testing.expectEqual(before, focus.listenerCount());

    try wb.commands.execute("editor.action.showContextMenu");
    var move = ui.MouseEvent{ .kind = .move, .x = 1, .y = 1 };
    _ = try wb.ui_window.dispatchMouseAt(&move);
    try std.testing.expectEqual(doc.root, move.target);
    try std.testing.expect(move.default_prevented and move.propagation_stopped);
    try std.testing.expect(wb.context_menu_service.current != null);
    try wb.host_service.setFocus(false);
    try std.testing.expect(wb.context_menu_service.current == null);
    try std.testing.expectEqual(before, focus.listenerCount());
    try std.testing.expect(!wb.ui_window.hasModalOverlay());

    // A tab drag must release capture even if no button-up arrives.
    try wb.host_service.setFocus(true);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const pane = wb.activePane().?;
    try sendDragMouse(wb, 0, pane.hits.items[0].start, pane.rect.y.snap(), false);
    try sendDragMouse(wb, 32, pane.rect.right().snap() - 1, pane.rect.y.snap() + 4, false);
    try std.testing.expect(wb.window_events.pointer_capture != null);
    try wb.host_service.setFocus(false);
    try std.testing.expect(wb.window_events.pointer_capture == null);
    try std.testing.expect(wb.editor_drop_target.editor_drag.source == null);

    // Regaining focus leaves the menu closed and allows reopening.
    try wb.host_service.setFocus(true);
    try wb.commands.execute("editor.action.showContextMenu");
    try std.testing.expect(wb.context_menu_service.current != null);
    try wb.host_service.setFocus(false);
    try std.testing.expect(wb.context_menu_service.current == null);
}

test "Workbench: ui.Window.render presents parts directly without terminalHost.renderFrame" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "direct.txt", "alpha\nbeta\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    wb.preparePresentation();
    try wb.ui_window.render(&out.writer, .{});
    const first_text = try frameText(allocator, wb.ui_window.grid());
    defer allocator.free(first_text);
    try std.testing.expect(std.mem.indexOf(u8, first_text, "direct.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_text, "alpha") != null);
    try std.testing.expect(wb.ui_window.resolveCursor() != null);

    // An idle re-render emits no ANSI delta.
    out.clearRetainingCapacity();
    try wb.ui_window.render(&out.writer, .{});
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "Workbench: retained editor layout updates inactive splits and tab targets on events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path_a = try seedFile(allocator, io, &tmp, "layout-a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "layout-b.txt", "beta");
    defer allocator.free(path_b);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    defer allocator.free(settings_path);
    const window = try TestWindow.init(allocator, io, &.{path_a}, 90, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings_path});
    try wb.openPath(path_b);
    try wb.commands.execute("workbench.action.splitEditorRight");
    try std.testing.expectEqual(@as(usize, 2), wb.part.group_views.items.len);
    const first = wb.part.group_views.items[0];
    const second = wb.part.group_views.items[1];

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    wb.preparePresentation();
    wb.preparePresentation();
    try wb.ui_window.render(&out.writer, .{});
    try std.testing.expect(first.hits.items.len > 0);
    try std.testing.expect(second.hits.items.len > 0);
    const first_before = first.rect;
    const second_before = second.rect;
    const chrome_with_tabs = first.chromeHeight();
    out.clearRetainingCapacity();
    wb.preparePresentation();
    try wb.ui_window.render(&out.writer, .{});
    try std.testing.expectEqual(@as(usize, 0), out.written().len);

    // Focusing another split changes the active group without discarding
    // either pane's geometry or hit targets.
    wb.part.service.activateGroup(first.group);
    wb.preparePresentation();
    try wb.ui_window.render(&out.writer, .{});
    try std.testing.expectEqual(first.group, wb.part.service.activeGroup());
    try std.testing.expect(first.hits.items.len > 0 and second.hits.items.len > 0);
    try std.testing.expectEqual(first_before, first.rect);
    try std.testing.expectEqual(second_before, second.rect);

    // Configuration events update chrome height before the next paint and the
    // rebuilt paint clears or restores the tab hit targets accordingly.
    try wb.setUserConfigurationValue("workbench.editor.showTabs", .{ .string = "none" });
    try std.testing.expect(!first.tabs_visible and !second.tabs_visible);
    try std.testing.expect(first.chromeHeight() < chrome_with_tabs);
    wb.preparePresentation();
    try wb.ui_window.render(&out.writer, .{});
    try std.testing.expectEqual(@as(usize, 0), first.hits.items.len);
    try std.testing.expectEqual(@as(usize, 0), second.hits.items.len);
    try wb.setUserConfigurationValue("workbench.editor.showTabs", .{ .string = "multiple" });
    try std.testing.expect(first.tabs_visible and second.tabs_visible);
    wb.preparePresentation();
    try wb.ui_window.render(&out.writer, .{});
    try std.testing.expect(first.hits.items.len > 0 and second.hits.items.len > 0);
    for (first.hits.items) |hit| {
        try std.testing.expect(hit.start < hit.end);
        try std.testing.expect(hit.end <= first.rect.x.snap() + first.rect.w.snap());
    }

    // Resizing updates retained split geometry and hit targets.
    try wb.resize(64, 14);
    try std.testing.expect(first.rect.w != first_before.w or second.rect.w != second_before.w);
    wb.preparePresentation();
    try wb.ui_window.render(&out.writer, .{});
    for (wb.part.group_views.items) |pane| {
        const dimensions = pane.contentDimensions();
        try std.testing.expect(dimensions.width > 0 and dimensions.height > 0);
        for (pane.hits.items) |hit| try std.testing.expect(hit.end <= pane.rect.x.snap() + pane.rect.w.snap());
    }
}

test "Workbench: dirty close dialog cancellation restores focus and closing releases the copy" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "close-focus.txt", "alpha");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    defer window.deinit();
    const wb = window.workbench;
    const tab = wb.activeTab().?;
    try tab.ensureControllers();
    try tab.editor.insertText("dirty ");
    wb.focusEditor();
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(wb.isDialogOpen());
    var escape = ui.KeyEvent{ .key = .escape };
    wb.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!wb.isDialogOpen());
    try std.testing.expect(!wb.lifecycle.will_shutdown);
    try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
    try std.testing.expect(wb.activeTab().?.editor.isDirty());
    const focused = wb.ui_window.document().focusedElement() orelse return error.TestExpectedFocusedEditor;
    const element = wb.activeTab().?.pointerElement() orelse return error.TestExpectedEditorElement;
    try std.testing.expect(element.contains(focused));

    // Discarding through the dialog releases the dirty working copy and leaves
    // the window open on its empty editor group.
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(wb.isDialogOpen());
    var down = ui.KeyEvent{ .key = .down };
    wb.ui_window.document().dispatchEvent(&down);
    var enter = ui.KeyEvent{ .key = .enter };
    wb.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!wb.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
    try std.testing.expectEqual(@as(usize, 0), wb.workingCopyService().modifiedCount());
    try std.testing.expect(!wb.lifecycle.will_shutdown);
    try std.testing.expect(wb.ui_window.document().root != null);
}

test "Workbench: closing a split's last tab restores focus to the remaining group" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path_a = try seedFile(allocator, io, &tmp, "split-close-a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "split-close-b.txt", "beta");
    defer allocator.free(path_b);
    const window = try TestWindow.init(allocator, io, &.{path_a}, 70, 14);
    defer window.deinit();
    const wb = window.workbench;
    try wb.openPath(path_b);
    try wb.commands.execute("workbench.action.splitEditorRight");
    try std.testing.expectEqual(@as(usize, 2), wb.part.group_views.items.len);
    const source = wb.part.activeView().?;
    const remaining = wb.part.group_views.items[0];
    source.focus();
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expectEqual(@as(usize, 1), wb.part.group_views.items.len);
    try std.testing.expectEqual(remaining, wb.part.activeView().?);
    const focused = wb.ui_window.document().focusedElement() orelse return error.TestExpectedFocusedEditor;
    const element = remaining.activeTab().?.pointerElement() orelse return error.TestExpectedEditorElement;
    try std.testing.expect(element.contains(focused));
}

test "Workbench: unsupported split reports through the registered status bar" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.commands.execute("workbench.files.action.compareNewUntitledTextFiles");
    try pumpDiffForTests(wb);
    const comparison = wb.activeTab().?;
    try std.testing.expect(comparison.diff != null);
    try wb.commands.execute("workbench.action.splitEditor");
    try std.testing.expectEqual(@as(usize, 1), wb.part.group_views.items.len);
    try std.testing.expectEqual(comparison, wb.activeTab().?);
    const hint = wb.statusbar.model().findEntry("workbench.hint").?;
    try std.testing.expectEqualStrings("Split Editor is unavailable for this editor type", hint.item.text());
}

test "Workbench: e2e test ids mark parts, editor groups and clear when disabled" {
    const allocator = std.testing.allocator;
    const window = try TestWindow.initWithTestIds(allocator, std.testing.io, &.{}, 100, 24, .{}, null, true);
    defer window.deinit();
    const wb = window.workbench;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    const doc = wb.ui_window.document();
    for ([_][]const u8{ "activitybar", "status", "sidebar", "panel", "editor" }) |id| {
        try std.testing.expect(doc.findByTestId(id) != null);
    }
    const rects = try wb.ui_window.testIdRects(allocator);
    defer allocator.free(rects);
    var saw_status = false;
    var saw_editor = false;
    for (rects) |entry| {
        try std.testing.expect(entry.rect.right > entry.rect.x and entry.rect.bottom > entry.rect.y);
        if (std.mem.eql(u8, entry.test_id, "status")) saw_status = true;
        if (std.mem.eql(u8, entry.test_id, "editor")) saw_editor = true;
    }
    try std.testing.expect(saw_status and saw_editor);
    var enabled_out: std.Io.Writer.Allocating = .init(allocator);
    defer enabled_out.deinit();
    var enabled_host = try terminal_workbench.TerminalHostLoop.init(wb, &enabled_out.writer, null, null);
    defer enabled_host.deinit();
    try enabled_host.render();
    try std.testing.expect(std.mem.indexOf(u8, enabled_out.written(), "\x1b]777;minecode-testids;[") != null);
    try std.testing.expect(std.mem.indexOf(u8, enabled_out.written(), "[\"status\",") != null);

    const disabled = try TestWindow.initWithTestIds(allocator, std.testing.io, &.{}, 60, 12, .{}, null, false);
    defer disabled.deinit();
    try terminal_workbench.renderFrame(disabled.workbench, &out.writer);
    try std.testing.expect(disabled.workbench.ui_window.document().findByAttribute("data-testid", "status") == null);
    try std.testing.expect(disabled.workbench.ui_window.document().findByAttribute("data-testid", "editor") == null);
    var disabled_out: std.Io.Writer.Allocating = .init(allocator);
    defer disabled_out.deinit();
    var disabled_host = try terminal_workbench.TerminalHostLoop.init(disabled.workbench, &disabled_out.writer, null, null);
    defer disabled_host.deinit();
    try disabled_host.render();
    try std.testing.expect(std.mem.indexOf(u8, disabled_out.written(), "minecode-testids") == null);
}

test "Workbench: integrated terminal kitty images reach the window image runtime" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const service = try TerminalService.init(allocator, io, .{});
    try workbench.terminal_controller.attachService(service);
    const host = struct {
        fn request(_: *anyopaque, _: usize, _: @import("../vs/workbench/contrib/terminal/browser/terminalProcessExtHostProxy.zig").Request) anyerror!void {}
    };
    const instance = try service.createExtensionTerminal(.{
        .extension_pty = .{ .context = undefined, .request = host.request },
        .name = "images",
    });
    try workbench.terminal_controller.showTerminal();
    workbench.layout.layout();
    terminal_workbench.setImageProtocol(workbench, .unicode_placeholders);
    terminal_workbench.setCellPixelSize(workbench, 10, 10);
    const content = workbench.terminal_controller.tabbed_view.layoutForService(workbench.geometry().panelRect(), service).terminal;
    try std.testing.expect(content.w.snap() >= 4 and content.h.snap() >= 2);

    const pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255 };
    var encoded: [std.base64.standard.Encoder.calcSize(pixels.len)]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&encoded, &pixels);
    var command: std.ArrayList(u8) = .empty;
    defer command.deinit(allocator);
    try command.appendSlice(allocator, "\x1b_Ga=t,f=32,s=2,v=2,i=1;");
    try command.appendSlice(allocator, b64);
    try command.appendSlice(allocator, "\x1b\\\x1b_Ga=p,U=1,i=1,p=1,c=2,r=2;\x1b\\");
    try command.appendSlice(allocator, "\x1b[38;5;1m\x1b[58;5;1m");
    try command.appendSlice(allocator, "\u{10EEEE}\u{0305}\u{0305}\u{10EEEE}\u{0305}\u{030D}");
    instance.emulator.feed(command.items);

    var frame = std.Io.Writer.Allocating.init(allocator);
    defer frame.deinit();
    try renderFrame(workbench, &frame.writer);
    // The image transmission and virtual placement are flushed before the
    // frame's placeholder cells.
    const placement_at = std.mem.indexOf(u8, frame.written(), "\x1b_Ga=p,U=1") orelse return error.MissingImagePlacement;
    const placeholder_at = std.mem.indexOf(u8, frame.written(), "\u{10EEEE}") orelse return error.MissingPlaceholder;
    try std.testing.expect(placement_at < placeholder_at);
    const grid = workbench.ui_window.grid();
    const cell = grid.index(content.x.snap(), content.y.snap());
    try std.testing.expectEqual(@as(u32, 0x1000001), grid.fg[cell]);
    try std.testing.expectEqualStrings("\u{10EEEE}\u{0305}\u{0305}", grid.graphemeAt(content.x.snap(), content.y.snap()));
}

test "Workbench: terminal content follows OSC 22 pointers and opens a right click menu" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const service = try TerminalService.init(allocator, io, .{ .launch = launchFakeTerminal });
    try workbench.terminal_controller.attachService(service);
    try workbench.terminal_controller.newTerminal();
    workbench.setPointerShapes(true);
    try workbench.terminal_controller.showTerminal();
    workbench.layout.layout();

    const instance = service.at(0).?;
    var frame = std.Io.Writer.Allocating.init(allocator);
    defer frame.deinit();
    try renderFrame(workbench, &frame.writer);
    const content = workbench.terminal_controller.tabbed_view.layoutForService(workbench.geometry().panelRect(), service).terminal;
    try std.testing.expect(content.w.snap() >= 2 and content.h.snap() >= 2);
    const x = content.x.snap();
    const y = content.y.snap();

    // OSC 22 sets the pointer the view resolves under terminal cells and the
    // pointer the host reports to the outer terminal.
    instance.emulator.feed("\x1b]22;pointer\x1b\\");
    try renderFrame(workbench, &frame.writer);
    var move: ui.MouseEvent = .{ .kind = .move, .x = x, .y = y };
    _ = try workbench.ui_window.dispatchMouseAt(&move);
    try std.testing.expectEqual(ui.Pointer.pointer, workbench.pointerShape());
    try std.testing.expectEqual(@as(?ui.Pointer, .pointer), try workbench.ui_window.pointerAt(x, y));

    // Right click without mouse reporting opens the terminal context menu.
    var right: ui.MouseEvent = .{ .kind = .down, .button = .right, .x = x, .y = y };
    _ = try workbench.ui_window.dispatchMouseAt(&right);
    try std.testing.expect(right.default_prevented);
    const menu = workbench.context_menu_service.current orelse return error.MissingTerminalContextMenu;
    var has_paste = false;
    var has_clear = false;
    var has_kill = false;
    for (menu.items.items) |item| {
        if (std.mem.eql(u8, item.label, "Paste")) has_paste = true;
        if (std.mem.eql(u8, item.label, "Clear")) has_clear = true;
        if (std.mem.eql(u8, item.label, "Kill Terminal")) has_kill = true;
    }
    try std.testing.expect(has_paste and has_clear and has_kill);
    workbench.context_menu_service.hideContextMenu();
    try std.testing.expect(workbench.context_menu_service.current == null);

    // An application that captured mouse reporting receives right clicks
    // instead of the context menu.
    instance.emulator.feed("\x1b[?1000h");
    var tracked: ui.MouseEvent = .{ .kind = .down, .button = .right, .x = x, .y = y };
    _ = try workbench.ui_window.dispatchMouseAt(&tracked);
    try std.testing.expect(tracked.default_prevented);
    try std.testing.expect(workbench.context_menu_service.current == null);
    try std.testing.expectEqual(ui.Pointer.pointer, workbench.pointerShape());

    // Shift forces the menu even while mouse reporting is active.
    var forced = tracked;
    forced.mods.shift = true;
    _ = try workbench.ui_window.dispatchMouseAt(&forced);
    try std.testing.expect(workbench.context_menu_service.current != null);
    workbench.context_menu_service.hideContextMenu();

    // Moving the terminal into an editor keeps the right click menu: the
    // editor path uses the same clipboard/clear instance menu.
    instance.emulator.feed("\x1b[?1000l");
    try workbench.commands.execute(terminal_ids.move_to_editor);
    try renderFrame(workbench, &frame.writer);
    const pane = workbench.activePane().?;
    try std.testing.expect(pane.activeTab().?.terminal_control != null);
    var editor_right: ui.MouseEvent = .{
        .kind = .down,
        .button = .right,
        .x = pane.rect.x.snap(),
        .y = pane.rect.y.snap() + pane.chromeHeight(),
    };
    _ = try workbench.ui_window.dispatchMouseAt(&editor_right);
    try std.testing.expect(editor_right.default_prevented);
    try std.testing.expect(workbench.context_menu_service.current != null);
    workbench.context_menu_service.hideContextMenu();
}

test "TerminalService: cell pixel size reaches existing and new terminals" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const service = try TerminalService.init(allocator, io, .{});
    try workbench.terminal_controller.attachService(service);
    const host = struct {
        fn request(_: *anyopaque, _: usize, _: @import("../vs/workbench/contrib/terminal/browser/terminalProcessExtHostProxy.zig").Request) anyerror!void {}
    };

    const first = try service.createExtensionTerminal(.{
        .extension_pty = .{ .context = undefined, .request = host.request },
        .name = "first",
    });
    try std.testing.expectEqual(@as(u16, 0), first.cell_width_px);
    service.setCellPixelSize(18, 44);
    try std.testing.expectEqual(@as(u16, 18), first.cell_width_px);
    try std.testing.expectEqual(@as(u16, 44), first.cell_height_px);

    const second = try service.createExtensionTerminal(.{
        .extension_pty = .{ .context = undefined, .request = host.request },
        .name = "second",
    });
    try std.testing.expectEqual(@as(u16, 18), second.cell_width_px);
    try std.testing.expectEqual(@as(u16, 44), second.cell_height_px);
}
