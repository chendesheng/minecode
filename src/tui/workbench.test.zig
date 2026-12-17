// Terminal workbench integration tests, driven through the host and service APIs.
const ITextModel = @import("../vs/editor/common/model.zig").ITextModel;
const folding_contribution = @import("../vs/editor/contrib/folding/browser/folding.zig").FoldingController;
const multi_diff_editor_mod = @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.zig");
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
const scm_view_mod = @import("../vs/workbench/contrib/scm/browser/scmViewPane.zig");
const scm_history_view_mod = @import("../vs/workbench/contrib/scm/browser/scmHistoryViewPane.zig");
const scm_common = @import("../vs/workbench/contrib/scm/common/scm.zig");
const editor_part = @import("../vs/workbench/browser/parts/editor/editorPart.zig");
const sidebar_part_mod = @import("../vs/workbench/browser/parts/sidebar/sidebarPart.zig");
const sash_css = @import("../vs/base/browser/ui/sash/sash_css.zig");
const search_command_ids = @import("../vs/workbench/contrib/search/common/constants.zig").SearchCommandIds;
const layout_service_mod = @import("../vs/workbench/services/layout/browser/layoutService.zig");
const workbench_layout = @import("../vs/workbench/browser/layout.zig");
const WorkbenchGrid = workbench_layout.WorkbenchGrid;
const outline_pane_mod = @import("../vs/workbench/contrib/outline/browser/outlinePane.zig");
const abstract_tree_mod = @import("../vs/base/browser/ui/tree/abstractTree.zig");
const OutlinePane = outline_pane_mod.OutlinePane;
const tui_editor_mod = @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = tui_editor_mod.Editor;
const std = @import("std");
const RegisteredFind = @import("../vs/editor/contrib/find/browser/findController.zig").FindController;

const terminal_markdown_preview = @import("../extensions/markdown-language-features/src/preview/previewTerminal.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const editor_css = @import("../vs/editor/browser/editorCss.zig");
const workbench_css = @import("../vs/workbench/browser/workbenchCss.zig");
const editor_group_watermark = @import("../vs/workbench/browser/parts/editor/editorGroupWatermark.zig");
const Tab = @import("../vs/workbench/browser/parts/editor/editorPane.zig").Tab;
const FileEditorInput = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const FileEditorSerializer = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer;
const editor_factory = @import("../vs/workbench/common/editor/editorFactory.zig");
const editor_options = @import("../vs/editor/common/config/editorOptions.zig");
const file_icon = @import("../vs/workbench/services/themes/browser/fileIconThemeData.zig");
const Sidebar = @import("../vs/workbench/contrib/files/browser/views/explorerView.zig").Sidebar;
const zen_mode_contribution = @import("../vs/workbench/browser/workbench.zenMode.contribution.zig");
const outline_mod = @import("../vs/workbench/services/outline/browser/outline.zig");
const OutlineEditor = outline_mod.OutlineEditor;
const markers_common = @import("../vs/workbench/contrib/markers/common/markers.zig");
const PROBLEMS_CONTAINER_ID = markers_common.Markers.MARKERS_CONTAINER_ID;
const TERMINAL_CONTAINER_ID = "terminal";
const DEBUG_CONTAINER_ID = @import("../vs/workbench/contrib/debug/browser/debug.contribution.zig").DEBUG_PANEL_ID;
const Repl = @import("../vs/workbench/contrib/debug/browser/repl.zig").Repl;
const OUTPUT_CONTAINER_ID = @import("../vs/workbench/services/output/common/output.zig").OUTPUT_VIEW_ID;
const panel_part_mod = @import("../vs/workbench/browser/parts/panel/panelPart.zig");
const search_widget_mod = @import("../vs/workbench/contrib/search/browser/searchWidget.zig");
const editor_groups = @import("../vs/workbench/services/editor/common/editorGroupsService.zig");
const extensions_registry = @import("../vs/workbench/services/extensions/common/extensionsRegistry.zig");
const extensions_enablement = @import("../vs/workbench/services/extensionManagement/browser/extensionEnablementService.zig");
const extensions_service_mod = @import("../vs/workbench/contrib/extensions/browser/extensionsWorkbenchService.zig");
const time_compat = @import("../vs/base/common/timeCompat.zig");
const editor_input = @import("../vs/workbench/common/editor/editorInput.zig");
const EditorInput = editor_input.EditorInput;
const Range = @import("../vs/editor/common/core/range.zig").Range;
const languages = @import("../vs/editor/common/languages.zig");
const CancellationToken = @import("../vs/base/common/cancellation.zig").CancellationToken;
const ImagePreviewEditorInput = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInput;
const ImagePreviewEditorInputSerializer = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInputSerializer;
const std_uri = @import("../vs/base/common/stdUri.zig");
const markers_mod = @import("../vs/platform/markers/common/markers.zig");
const Position = @import("../vs/editor/common/core/position.zig").Position;
const EOL = @import("../vs/editor/common/core/misc/eolCounter.zig").EOL;
const encoding_mod = @import("../vs/workbench/services/textfile/common/encoding.zig");
const terminal_service_mod = @import("../vs/workbench/contrib/terminal/browser/terminalService.zig");
const terminal_view = @import("../vs/workbench/contrib/terminal/browser/terminalRenderer.test.zig");
const TerminalService = terminal_service_mod.TerminalService;
const list_service = @import("../vs/platform/list/browser/listService.zig");
const list_commands = @import("../vs/workbench/browser/actions/listCommands.zig");

// The lifetime test compares an editor pointer against currently owned tabs
// without dereferencing a closed editor; production listeners use disposal.
fn ownsEditor(workbench: *const Workbench, editor: *const Editor) bool {
    for (workbench.part.group_views.items) |pane| {
        for (pane.tabs.items) |tab| if (tab.editor == editor) return true;
    }
    return false;
}

fn clickActivity(workbench: *Workbench, y: usize) !void {
    var event = ui.MouseEvent{ .kind = .down, .button = .left, .x = 1, .y = y };
    try dispatchWindowPointer(workbench, event);
    event.kind = .up;
    try dispatchWindowPointer(workbench, event);
}

const clickStatusEntry = TestWindow.clickStatusEntry;
const closeQuickAccess = TestWindow.closeQuickAccess;
const frameText = @import("windowTestFixture.zig").frameText;

fn paneTextAlloc(allocator: Allocator, pane: *@import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").ImagePreviewPane) ![]u8 {
    const root = pane.body.element orelse return allocator.alloc(u8, 0);
    return root.textContentAlloc(allocator);
}

const WorkspaceWatcher = @import("../vs/workbench/contrib/files/browser/workspaceWatcher.zig").WorkspaceWatcher;

const waitForContributions = TestWindow.waitForContributions;
const restoreContributions = TestWindow.restoreContributions;
const findPanelTitleActionCell = TestWindow.findPanelTitleActionCell;
const eventuallyContributions = TestWindow.eventuallyContributions;

const dispatchWindowKey = TestWindow.dispatchWindowKey;

// A native editor default (such as Home) can still run after the window
// declined the shortcut. Only the listener cancels the keydown.
fn dispatchWindowShortcut(workbench: *Workbench, key: *const ui.KeyEvent) bool {
    var event = key.*;
    workbench.ui_window.document().dispatchEvent(&event);
    return event.default_prevented;
}

const pumpDiffForTests = git_fixture.pumpDiffForTests;

const pumpOpenForTests = TestWindow.pumpOpenForTests;

fn seedBinary(
    allocator: Allocator,
    io: Io,
    tmp: *std.testing.TmpDir,
    name: []const u8,
    contents: []const u8,
) ![]u8 {
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = contents });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(io, name, &buffer);
    return allocator.dupe(u8, buffer[0..length]);
}

fn tagScale(scale: @import("../vs/workbench/contrib/mediaPreview/browser/imageViewer.zig").Scale) f64 {
    return switch (scale) {
        .fit => 1,
        .number => |value| value,
    };
}

const test_png_1x1 = [_]u8{
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
    0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
    0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
    0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
    0x44, 0xAE, 0x42, 0x60, 0x82,
};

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

test "Workbench: empty editor renders the watermark and runs its shortcuts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "watermark.txt", "");
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 90, 32);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try renderFrame(workbench, &out.writer);
    const initial = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(initial);
    try std.testing.expect(std.mem.indexOf(u8, initial, "▟████▙▄  ▗▄████████▀▘▐██████") != null);
    const commands = std.mem.indexOf(u8, initial, "Show All Commands").?;
    const terminal = std.mem.indexOf(u8, initial, "Toggle Terminal").?;
    const search = std.mem.indexOf(u8, initial, "Find in Files").?;
    try std.testing.expect(commands < terminal and terminal < search);
    try std.testing.expect(std.mem.indexOf(u8, initial, "Ctrl+Shift+P") != null);

    const pane = workbench.activePane().?;
    const group = pane.dom.?.group;
    try std.testing.expect(group.isFocusableFlag());
    try std.testing.expectEqualStrings("Editor Group 1 (empty)", group.getAttribute("aria-label").?);
    const watermark = &pane.watermark.?;
    const commands_row = watermark.shortcuts.?.firstChild().?;
    const terminal_row = commands_row.next.?;
    const search_row = terminal_row.next.?;
    const label_x = commands_row.firstChild().?.next.?.boundingRect().floatX();
    try std.testing.expectEqual(label_x, terminal_row.firstChild().?.next.?.boundingRect().floatX());
    try std.testing.expectEqual(label_x, search_row.firstChild().?.next.?.boundingRect().floatX());
    const doc = workbench.ui_window.document();
    var tab_key = ui.KeyEvent{ .key = .tab };
    try std.testing.expectEqual(group, doc.focusedElement() orelse return error.ExpectedEmptyGroupFocus);
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &tab_key, null));
    try std.testing.expectEqual(group, tab_key.target.?);
    try std.testing.expectEqual(commands_row, watermark.root.ownerDocument().focusedElement().?);
    var leave = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &leave, null));
    try std.testing.expectEqual(group, doc.focusedElement().?);
    tab_key = .{ .key = .tab };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &tab_key, null));
    var down_key = ui.KeyEvent{ .key = .down };
    doc.dispatchEvent(&down_key);
    try std.testing.expect(down_key.default_prevented);
    try std.testing.expectEqual(terminal_row, watermark.root.ownerDocument().focusedElement().?);
    var up_key = ui.KeyEvent{ .key = .up };
    doc.dispatchEvent(&up_key);
    try std.testing.expect(up_key.default_prevented);
    try std.testing.expectEqual(commands_row, watermark.root.ownerDocument().focusedElement().?);
    var enter_key = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(workbench.quick_access.before_paint == null);
    doc.dispatchEvent(&enter_key);
    try std.testing.expect(enter_key.default_prevented);
    try std.testing.expect(workbench.quick_access.before_paint != null);
    try std.testing.expect(workbench.quick_access.isOpen());
    var escape = ui.KeyEvent{ .key = .escape };
    workbench.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(workbench.quick_access.before_paint == null);

    const hit = search_row.firstChild().?.prev.?.boundingRect();
    var mouse = ui.MouseEvent{ .kind = .move, .x = hit.x.snap(), .y = hit.y.snap() };
    _ = try workbench.ui_window.dispatchMouseAt(&mouse);
    try std.testing.expectEqual(ui.Pointer.pointer, (try workbench.ui_window.pointerAt(mouse.x, mouse.y)).?);
    mouse.kind = .down;
    mouse.button = .left;
    _ = try workbench.ui_window.dispatchMouseAt(&mouse);
    try std.testing.expect(mouse.default_prevented);
    try std.testing.expectEqualStrings("search", workbench.activity_bar_part.active_id.?);

    try workbench.openPath(path);
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(!group.isFocusableFlag());
    try std.testing.expect(group.getAttribute("aria-label") == null);
    try std.testing.expectEqual(ui.style.Display.none, watermark.root.declaredDisplay());
    try std.testing.expect(workbench.activeTab() != null);
    _ = try workbench.closeActive();
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(ui.style.Display.block, watermark.root.declaredDisplay());
}

test "Workbench: context view renders on show and relayouts only on container layout" {
    const Probe = struct {
        renders: usize = 0,
        layouts: usize = 0,
        hides: usize = 0,
        parent: ?*ui.Node = null,
        fn render(ctx: *anyopaque, parent: *ui.Node) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.renders += 1;
            self.parent = parent;
        }
        fn layout(ctx: *anyopaque, parent: *ui.Node) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.parent == parent) self.layouts += 1;
        }
        fn hide(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.hides += 1;
        }
    };
    var probe = Probe{};
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 22);
    defer window.deinit();
    const wb = window.workbench;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const service = wb.context_view_api;
    try service.showContextView(.{ .context = &probe, .render = Probe.render, .layout = Probe.layout, .on_hide = Probe.hide });
    try renderFrame(wb, &out.writer);
    try renderFrame(wb, &out.writer);
    try std.testing.expectEqual(1, probe.renders);
    try std.testing.expectEqual(0, probe.layouts);
    try wb.resize(92, 25);
    try std.testing.expect(probe.layouts > 0);
    const count = probe.layouts;
    service.hideContextView();
    try wb.resize(80, 22);
    try std.testing.expectEqual(count, probe.layouts);
    try std.testing.expectEqual(1, probe.hides);
}

test "Workbench: container layout publishes main and active dimensions before overlays" {
    const api = @import("../vs/platform/layout/browser/layoutService.zig");
    const Probe = struct {
        stage: usize = 0,
        dimension: api.Dimension = undefined,
        container: ?*ui.Node = null,

        fn main(size: api.Dimension, self: *@This()) !void {
            self.dimension = size;
            self.stage = 1;
        }

        fn active(size: api.Dimension, self: *@This()) !void {
            if (self.stage == 1 and std.meta.eql(size, self.dimension)) self.stage = 2;
        }

        fn layout(event: api.ContainerLayout, self: *@This()) !void {
            if (self.stage == 2 and std.meta.eql(event.dimension, self.dimension)) self.container = event.container;
        }
    };
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 20);
    defer window.deinit();
    const service = window.workbench.layout.interface().base;
    var probe = Probe{};
    const main = try service.on_did_layout_main_container.listenDisposable(&probe, Probe.main);
    defer main.dispose();
    const active = try service.on_did_layout_active_container.listenDisposable(&probe, Probe.active);
    defer active.dispose();
    const layout = try service.on_did_layout_container.listenDisposable(&probe, Probe.layout);
    defer layout.dispose();
    try window.workbench.resize(93, 22);
    try std.testing.expectEqual(api.Dimension{ .width = 93, .height = 22 }, probe.dimension);
    try std.testing.expectEqual(service.activeContainer().?, probe.container.?);
}

test "Workbench: watermark tips respond to resized panes, settings, and keybindings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "watermark-keybindings.json",
        \\[
        \\  { "key": "ctrl+alt+g", "command": "workbench.action.showCommands" },
        \\  { "key": "alt+shift+t", "command": "-workbench.action.terminal.toggleTerminal" }
        \\]
    );
    defer allocator.free(path);
    const settings_path = try seedFile(allocator, io, &tmp, "watermark-settings.json", "{}");
    defer allocator.free(settings_path);
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 90, 32);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const watermark = &workbench.activePane().?.watermark.?;
    const old_rows = watermark.shortcuts.?;
    try workbench.setKeybindingsPaths(&.{path});
    // The service event replaces the rows before the next layout or paint.
    try std.testing.expect(watermark.shortcuts != null and watermark.shortcuts != old_rows);
    try workbench.resize(90, 12);
    try renderFrame(workbench, &out.writer);
    const short = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(short);
    try std.testing.expect(std.mem.indexOf(u8, short, "Ctrl+Alt+G") != null);
    try std.testing.expect(std.mem.indexOf(u8, short, "Find in Files") != null);
    try std.testing.expect(std.mem.indexOf(u8, short, "Toggle Terminal") == null);
    try std.testing.expect(std.mem.indexOf(u8, short, "▗▄██▙▄▖") == null);

    workbench.ensureConfigurationReady();
    try workbench.setUserConfigurationValue(editor_group_watermark.settings_key, .{ .bool = false });
    try workbench.resize(90, 32);
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(watermark.subscription == null);
    const inactive = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(inactive);
    try std.testing.expect(std.mem.indexOf(u8, inactive, "▗▄██▙▄▖") != null);
    try std.testing.expect(std.mem.indexOf(u8, inactive, "Show All Commands") == null);
    const doc = workbench.ui_window.document();
    var tab_key = ui.KeyEvent{ .key = .tab };
    doc.dispatchEvent(&tab_key);
    try std.testing.expect(workbench.activePane().?.watermark.?.rowAt(doc.focusedElement()) == null);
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

test "Workbench: sticky scroll paints scope headers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "async function stickyScope() {\n");
    var line_buffer: [64]u8 = undefined;
    for (0..30) |index| {
        const line = try std.fmt.bufPrint(&line_buffer, "\tconst value{d} = {d};\n", .{ index, index });
        try source.appendSlice(allocator, line);
    }
    try source.appendSlice(allocator, "}\n");

    const path = try seedFile(allocator, io, &tmp, "sticky.js", source.items);
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const tab = workbench.activeTab().?;
    try tab.ensureControllers();
    if (tab.controllers) |controllers| {
        const sticky = controllers.editor.getContribution(@import("../vs/editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController).?;
        _ = sticky.onTick(std.math.maxInt(i64));
    }
    _ = tab.editor.setTopViewLine(5);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const text = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "async function stickyScope") != null);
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
    const sticky = tab.editor.getContribution(@import("../vs/editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController).?;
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

test "Workbench: declarative markdown configuration applies to open tabs" {
    const allocator = std.testing.allocator;
    var registry = extensions_registry.scan(allocator, std.testing.io, &.{"vscode/extensions/markdown-basics"}) catch return error.SkipZigTest;
    defer registry.deinit();
    if (registry.language("markdown") == null) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "README.md", .data = "# Hello\n" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(std.testing.io, "README.md", &buffer);

    const workbench_window = try TestWindow.init(allocator, std.testing.io, &.{buffer[0..length]}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.setDeclarativeExtensions(&registry);

    workbench.ensureConfigurationReady();
    const key = "diffEditor.ignoreTrimWhitespace";
    const markdown = @import("../vs/platform/configuration/common/configuration.zig").Overrides{ .override_identifier = "markdown" };
    try std.testing.expectEqual(false, workbench.configuration.?.getValue(key, markdown).?.bool);
    try workbench.setUserSettingsPaths(&.{});
    try std.testing.expectEqual(false, workbench.configuration.?.getValue(key, markdown).?.bool);

    const tab = workbench.activeTab().?;
    try std.testing.expectEqualStrings("markdown", tab.editor.languageId());
    const config = tab.editor.language_service.getLanguageConfiguration("markdown") orelse return error.TestUnexpectedResult;
    try std.testing.expect(config.comments != null);
    try std.testing.expectEqualStrings("<!--", config.comments.?.blockComment.?[0]);
    try std.testing.expect(config.folding.?.offSide orelse false);
}

test "Workbench: extension configuration contributions reload as one delta" {
    const a = std.testing.allocator;
    const window = try TestWindow.init(a, std.testing.io, &.{}, 40, 9);
    defer window.deinit();
    const workbench = window.workbench;
    workbench.ensureConfigurationReady();
    const config = workbench.configuration.?;
    const Change = @import("../vs/platform/configuration/common/configuration.zig").Change;
    const Listener = struct {
        count: usize = 0,
        fn changed(_: Change, self: *@This()) !void {
            self.count += 1;
        }
    };
    var listener = Listener{};
    const id = try config.listenConfigurationChange(&listener, Listener.changed);
    var listening = true;
    defer if (listening) config.unlistenConfigurationChange(id);
    const first = try std.json.parseFromSlice(std.json.Value, a, "{\"contributes\":{\"configuration\":{\"properties\":{\"test.first\":{\"type\":\"boolean\",\"default\":true}}}}}", .{});
    defer first.deinit();
    const second = try std.json.parseFromSlice(std.json.Value, a, "{\"contributes\":{\"configuration\":{\"properties\":{\"test.second\":{\"type\":\"boolean\",\"default\":true}}}}}", .{});
    defer second.deinit();
    const Description = @import("../vs/workbench/services/extensions/common/extensionHostManager.zig").ExtensionDescription;
    const descriptions = [_]Description{
        .{ .path = "", .parsed = first, .manifest = first.value, .identifier = "test.one", .activation_events = &.{} },
        .{ .path = "", .parsed = second, .manifest = second.value, .identifier = "test.two", .activation_events = &.{} },
    };
    try @import("../vs/workbench/services/extensions/common/abstractExtensionService.zig").doHandleExtensionPoints(&workbench.extension_points, null, &descriptions);
    try config.reload();
    try std.testing.expectEqual(@as(usize, 1), listener.count);
    try std.testing.expect(config.getBool("test.first", false));
    try std.testing.expect(config.getBool("test.second", false));
    // The same extension-point handler removes the first extension's
    // properties without disturbing the other extension.
    try @import("../vs/workbench/services/extensions/common/abstractExtensionService.zig").doHandleExtensionPoints(&workbench.extension_points, &descriptions, descriptions[1..]);
    try config.reload();
    try std.testing.expectEqual(@as(usize, 2), listener.count);
    try std.testing.expect(!config.getBool("test.first", false));
    try std.testing.expect(config.getBool("test.second", false));

    // Rebuilding the configuration models for a different settings path or
    // workspace does not recreate the window's extension-point registry.
    config.unlistenConfigurationChange(id);
    listening = false;
    const registry = config.registry;
    try workbench.setUserSettingsPaths(&.{});
    try std.testing.expect(workbench.configuration.?.registry == registry);
    try std.testing.expect(!workbench.configuration.?.getBool("test.first", false));
    try std.testing.expect(workbench.configuration.?.getBool("test.second", false));
    try workbench.setWorkspaceFolders(&.{});
    try std.testing.expect(workbench.configuration.?.registry == registry);
    try std.testing.expect(workbench.configuration.?.getBool("test.second", false));
}

test "Workbench: resource tab focus option is ORed with the global toggle" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "tab-focus.txt", "alpha\nbeta");
    defer a.free(path);
    const settings = try seedFile(a, io, &tmp, "tab-focus-settings.json", "{\"editor.tabFocusMode\":false,\"[plaintext]\":{\"editor.tabFocusMode\":true}}");
    defer a.free(settings);
    const window = try TestWindow.init(a, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();
    const tab = wb.activeTab().?;
    try std.testing.expectEqualStrings("plaintext", tab.editor.languageId());
    try std.testing.expect(!wb.tab_focus.getTabFocusMode());
    try std.testing.expect(tab.editor.getTabFocusMode());
    try std.testing.expect(tab.view.terminal_view_host.options.get(.tabFocusMode));
    const keys = &wb.context_keys;
    try std.testing.expect(keys.getValue("editorTabMovesFocus").boolean);
    try wb.commands.execute("editor.action.toggleTabFocusMode");
    try std.testing.expect(wb.tab_focus.getTabFocusMode());
    try wb.commands.execute("editor.action.toggleTabFocusMode");
    try std.testing.expect(!wb.tab_focus.getTabFocusMode());
    try std.testing.expect(tab.view.terminal_view_host.options.get(.tabFocusMode));
    try std.testing.expect(keys.getValue("editorTabMovesFocus").boolean);
    const version = tab.editor.model.getVersionId();
    const key: ui.KeyEvent = .{ .key = .tab };
    try std.testing.expect(dispatchWindowKey(wb, &key));
    try std.testing.expectEqual(version, tab.editor.model.getVersionId());

    try wb.setUserConfigurationValue("editor.tabFocusMode", .{ .bool = true });
    try std.testing.expect(wb.tab_focus.getTabFocusMode());
    try std.testing.expect(wb.editor_status.?.tab_focus_accessor != null);
    try wb.setUserConfigurationValue("editor.tabFocusMode", .{ .bool = false });
    try std.testing.expect(!wb.tab_focus.getTabFocusMode());
    try std.testing.expect(wb.editor_status.?.tab_focus_accessor == null);
    try std.testing.expect(tab.editor.getTabFocusMode());
}

test "Workbench: opens two files, switches tabs and closes them" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
    try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
    try std.testing.expectEqualStrings("b.txt", workbench.activeTab().?.input.getName());

    try workbench.activeTab().?.ensureControllers();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "a.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "b.txt") != null);
    try std.testing.expectEqual(@as(usize, 2), cursorCell(workbench).?.row);
    const doc = workbench.ui_window.document();
    try std.testing.expectEqual(doc.focusedElement().?, doc.text_cursor.?.owner);

    try workbench.group_actions.activateIndex(0);
    try std.testing.expectEqualStrings("a.txt", workbench.activeTab().?.input.getName());
    try workbench.commands.execute("workbench.action.nextEditorInGroup");
    try std.testing.expectEqualStrings("b.txt", workbench.activeTab().?.input.getName());

    const ctrl_w = ui.KeyEvent{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_w));
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expectEqualStrings("a.txt", workbench.activeTab().?.input.getName());
    const title = &workbench.activePane().?.title_control;
    try std.testing.expect(title.menu != null);
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_w));
    try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
    try std.testing.expect(title.menu == null);
    try workbench.openPath(path_b);
    try std.testing.expect(title.menu != null);
}

test "Workbench: ownsEditor follows tab ownership across close" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "owned-a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "owned-b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const closed = workbench.activeTab().?.editor;
    const kept = workbench.part.group_views.items[0].tabs.items[0].editor;
    try std.testing.expect(ownsEditor(workbench, closed));
    try std.testing.expect(ownsEditor(workbench, kept));

    try workbench.activeTab().?.ensureControllers();
    const ctrl_w = ui.KeyEvent{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_w));
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    // `closed` is only compared, never dereferenced: the tab close freed it.
    try std.testing.expect(!ownsEditor(workbench, closed));
    try std.testing.expect(ownsEditor(workbench, kept));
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

test "Workbench: markdown reopen commands replace selected tabs and retain their inputs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = try seedFile(allocator, io, &tmp, "first.md", "# First");
    defer allocator.free(a);
    const b = try seedFile(allocator, io, &tmp, "second.md", "# Second");
    defer allocator.free(b);
    const c = try seedFile(allocator, io, &tmp, "third.md", "# Third");
    defer allocator.free(c);
    const window = try TestWindow.init(allocator, io, &.{ a, b, c }, 90, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.group_actions.activateIndex(0);
    const pane = wb.activePane().?;
    const first = pane.activeTab().?;
    const second = pane.tabs.items[1];
    const third = pane.tabs.items[2];
    const input = first.input;
    try pane.group.model.setSelection(input, &.{second.input});
    try std.testing.expect(try wb.commands.platform.execute("markdown.reopenAsPreview"));
    try std.testing.expect(first.markdown_preview != null and second.markdown_preview != null);
    try std.testing.expect(third.markdown_preview == null);
    try std.testing.expect(try wb.commands.platform.execute("markdown.reopenAsSource"));
    try std.testing.expect(first.markdown_preview == null and second.markdown_preview == null);
    try std.testing.expect(pane.activeTab().?.input == input);
    try std.testing.expectEqual(3, pane.group.model.count());
}

test "Workbench: markdown preview toggle changes the current editor in place" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "preview.md", "# Title\n\nHello **world**\n");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const pane = workbench.activePane().?;
    const tab = pane.activeTab().?;
    try std.testing.expect(tab.isMarkdown());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(2, pane.toolbar_hits.items.len);
    const hit = pane.toolbar_hits.items[0];
    try std.testing.expectEqualStrings("markdown.showPreviewToSide", hit.id);
    try std.testing.expectEqualStrings("markdown.reopenAsPreview", pane.toolbar_hits.items[1].id);
    const row = pane.rect.y.snap();
    const grid = workbench.ui_window.grid();
    try std.testing.expectEqual(@as(u32, 0x25EB), grid.cluster[grid.index(hit.start + 1, row)]);
    try std.testing.expectEqual(@as(u32, 0x2315), grid.cluster[grid.index(hit.start + 2, row)]);

    try workbench.markdown_previews.togglePreview(pane);
    try std.testing.expect(tab.markdown_preview != null);
    try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
    try std.testing.expectEqualStrings("markdown.reopenAsSource", pane.title_control.primaryActions()[0].id());

    var close_key = ui.KeyEvent{ .key = .{ .char = 'v' }, .mods = .{ .ctrl = true, .shift = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &close_key));
    try std.testing.expect(tab.markdown_preview == null);
    try std.testing.expect(dispatchWindowKey(workbench, &close_key));
    try std.testing.expect(tab.markdown_preview != null);
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Title") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "world") != null);

    const preview_surface = workbench.ui_window;
    var saw_title = false;
    var saw_world = false;
    var preview_row: usize = 0;
    while (preview_row < preview_surface.grid().rows) : (preview_row += 1) {
        const text = try preview_surface.grid().rowText(allocator, preview_row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "Title") != null) saw_title = true;
        if (std.mem.indexOf(u8, text, "world") != null) saw_world = true;
    }
    try std.testing.expect(saw_title);
    try std.testing.expect(saw_world);
}

// Exercise the same completed pointer gesture and extension delegate as the TUI.
fn clickMarkdownLink(wb: *Workbench, href: []const u8) !void {
    const tab = wb.activeTab().?;
    const preview = terminal_markdown_preview.fromTab(tab).?;
    var frame: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    for (preview.document.?.links) |link| {
        if (!std.mem.eql(u8, href, link.href)) continue;
        var event = ui.MouseEvent{ .kind = .down, .button = .left, .x = 1 + link.start, .y = link.row - preview.scroll };
        try std.testing.expect(try tab.dispatchPaneMouse(&event, false));
        event.kind = .up;
        try std.testing.expect(try tab.dispatchPaneMouse(&event, false));
        return;
    }
    return error.LinkNotRendered;
}

fn waitForMarkdownLink(wb: *Workbench) !void {
    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (terminal_markdown_preview.fromTab(wb.activeTab().?)) |preview| {
        if (preview.pending_link == null) break;
        if (time_compat.milliTimestamp(std.testing.io) >= deadline) return error.LinkNavigationTimeout;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    pumpOpenForTests(wb);
}

test "Workbench: markdown preview link follows relative files and fragments from both preview types" {
    const text_files = @import("../vs/workbench/services/textfile/common/textFileService.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedBinary(a, io, &tmp, "README.md", "| Docs |\n| --- |\n| [Usage](guide%20file#usage) |");
    defer a.free(path);
    var content: std.Io.Writer.Allocating = .init(a);
    defer content.deinit();
    for (0..25) |_| try content.writer.writeAll("before\n\n");
    try content.writer.writeAll("# Usage\n\n[license](LICENSE#L2)\n\n");
    for (0..25) |_| try content.writer.writeAll("after\n\n");
    const guide = try seedBinary(a, io, &tmp, "guide file.md", content.written());
    defer a.free(guide);
    const license = try seedBinary(a, io, &tmp, "LICENSE", "one\ntwo\n");
    defer a.free(license);
    for ([_]bool{ false, true }) |side| {
        const window = try TestWindow.init(a, io, &.{path}, 100, 18);
        defer window.deinit();
        const wb = window.workbench;
        if (side) try wb.markdown_previews.openDynamicPreview(true) else try wb.markdown_previews.togglePreview(wb.activePane().?);
        const panel = wb.activeTab().?;
        try clickMarkdownLink(wb, "guide%20file#usage");
        try waitForMarkdownLink(wb);
        const target = wb.activeTab().?;
        if (side) try std.testing.expectEqual(panel, target);
        const preview = terminal_markdown_preview.fromTab(target) orelse return error.ExpectedPreview;
        try std.testing.expect(text_files.samePath(a, io, guide, preview.source_document.path));
        try std.testing.expectEqual(@as(usize, @intFromFloat(preview.document.?.anchorElement("usage").?.top)), preview.scroll);
        const before = preview.scroll;
        try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .up }));
        try std.testing.expectEqual(before - 1, preview.scroll);
        try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .down }));
        try std.testing.expectEqual(before, preview.scroll);
        try clickMarkdownLink(wb, "LICENSE#L2");
        try waitForMarkdownLink(wb);
        try std.testing.expect(text_files.samePath(a, io, license, wb.activeTab().?.editor.path));
        try std.testing.expectEqual(@as(usize, 2), wb.activeTab().?.editor.modelCursorPosition().lineNumber);
    }
}

test "Workbench: markdown preview sends external README links to the opener" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const notes = "https://example.org/releases?from=README&view=full#latest";
    const badge = "https://example.org/releases?ref=badge#latest";
    const path = try seedFile(a, io, &tmp, "README.md", "[Release notes](" ++ notes ++ ")\n\n[![Release](badge.svg)](" ++ badge ++ ")");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 80, 15);
    defer window.deinit();
    const wb = window.workbench;
    try wb.markdown_previews.togglePreview(wb.activePane().?);
    const Capture = struct {
        expected: []const u8,
        calls: usize = 0,
        fn open(ctx: *anyopaque, url: []const u8, options: @import("../vs/platform/opener/common/opener.zig").OpenOptions) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expect(!options.allow_commands);
            try std.testing.expectEqualStrings(self.expected, url);
            self.calls += 1;
        }
    };
    var opened: Capture = .{ .expected = notes };
    const opener = @import("../vs/platform/opener/common/opener.zig").IOpenerService{ .context = &opened, .open_url = Capture.open };
    wb.markdown_previews.link_host.opener = &opener;
    try clickMarkdownLink(wb, notes);
    try std.testing.expectEqual(@as(usize, 1), opened.calls);
    opened.expected = badge;
    try clickMarkdownLink(wb, badge);
    try std.testing.expectEqual(@as(usize, 2), opened.calls);
}

test "Workbench: markdown preview links honor inEditor and commands stay inert" {
    const text_files = @import("../vs/workbench/services/textfile/common/textFileService.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedBinary(a, io, &tmp, "README.md", "[command](command:workbench.action.closeActiveEditor) [Guide](guide.md#usage)");
    defer a.free(path);
    const guide = try seedBinary(a, io, &tmp, "guide.md", "First\n\n# Usage\n");
    defer a.free(guide);
    const window = try TestWindow.init(a, io, &.{path}, 100, 20);
    defer window.deinit();
    const wb = window.workbench;
    const settings = try seedBinary(a, io, &tmp, "settings.json", "{}");
    defer a.free(settings);
    try wb.setUserSettingsPaths(&.{settings});
    try wb.setUserConfigurationValue("markdown.preview.openMarkdownLinks", .{ .string = "inEditor" });
    try wb.markdown_previews.togglePreview(wb.activePane().?);
    try clickMarkdownLink(wb, "command:workbench.action.closeActiveEditor");
    try std.testing.expectEqualStrings(path, wb.activeTab().?.editor.path);
    try clickMarkdownLink(wb, "guide.md#usage");
    try waitForMarkdownLink(wb);
    try std.testing.expect(wb.activeTab().?.markdown_preview == null);
    try std.testing.expect(text_files.samePath(a, io, guide, wb.activeTab().?.editor.path));
    try std.testing.expectEqual(@as(usize, 3), wb.activeTab().?.editor.modelCursorPosition().lineNumber);
}

test "Workbench: markdown preview title action is absent for plain text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "plain.txt", "plain\n");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const pane = workbench.activePane().?;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(0, pane.toolbar_hits.items.len);
    try workbench.markdown_previews.togglePreview(pane);
    try std.testing.expect(pane.activeTab().?.markdown_preview == null);
}

test "Workbench: markdown preview follows editor scroll and can reveal the editor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    var line: usize = 0;
    while (line < 80) : (line += 1) {
        try body.writer.print("paragraph {d}\n\n", .{line});
    }
    const path = try seedFile(allocator, io, &tmp, "scroll.md", body.written());
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 18);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const pane = workbench.activePane().?;
    const tab = pane.activeTab().?;
    try workbench.markdown_previews.openDynamicPreview(true);
    const preview_tab = workbench.activeTab().?;
    try std.testing.expect(preview_tab.markdown_preview != null);

    _ = tab.editor.setTopViewLine(31);
    const preview = terminal_markdown_preview.fromTab(preview_tab).?;
    const monitor_due = preview.monitor.due_ms;
    while (workbench.window_events.nextTimeout(monitor_due, 1) == 0) _ = workbench.window_events.dispatch(monitor_due);
    try std.testing.expect(preview.scroll > 0);
    // The monitor callback starts a second timer to re-enable preview input.
    const wheel_time = if (preview.scroll_disabled_timer.pending) |timer| @max(monitor_due, timer.deadline_ms) else monitor_due;
    while (workbench.window_events.nextTimeout(wheel_time, 1) == 0) _ = workbench.window_events.dispatch(wheel_time);

    const before = tab.editor.topViewLine();
    var wheel = ui.MouseEvent{
        .kind = .wheel,
        .x = 2,
        .y = 1,
        .delta_y = 20,
    };
    _ = preview.handleMouse(&wheel);
    try std.testing.expect(tab.editor.topViewLine() != before);
}

test "Workbench: split duplicates the active editor and shares its buffer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "split_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "split_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);

    try workbench.commands.execute("workbench.action.splitEditorRight");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    try std.testing.expectEqual(@as(usize, 3), workbench.tabCount());
    try std.testing.expectEqualStrings("split_b.txt", workbench.activeTab().?.input.getName());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    // Both panes paint the shared buffer; tab labels may be clipped.
    try std.testing.expect(std.mem.count(u8, out.written(), "beta") >= 2);

    // The source group keeps its tabs; the new group gets a copy of the active
    // editor, not an empty pane.
    const first_pane = workbench.part.group_views.items[0];
    const second_pane = workbench.part.group_views.items[1];
    try std.testing.expectEqual(@as(usize, 2), first_pane.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 1), second_pane.tabs.items.len);
    try std.testing.expect(first_pane.activeTab() != null);
    try std.testing.expect(second_pane.activeTab() != null);
    try std.testing.expectEqualStrings("split_b.txt", first_pane.activeTab().?.input.getName());
    try std.testing.expectEqualStrings("split_b.txt", second_pane.tabs.items[0].input.getName());

    // The inactive tab in the original group is open but not visible.
    var visible = workbench.editor_api.visibleEditors();
    try std.testing.expect(visible.next() == first_pane.activeEditor().?);
    try std.testing.expect(visible.next() == second_pane.activeEditor().?);
    try std.testing.expect(visible.next() == null);
    try std.testing.expect(first_pane.tabs.items[1].editor.model == second_pane.tabs.items[0].editor.model);

    // Editing either pane updates the shared model and dirty state.
    try workbench.activeTab().?.editor.insertText("X");
    const first_text = try first_pane.tabs.items[1].editor.model.getLineContent(1);
    defer first_text.deinit();
    try std.testing.expectEqualStrings("Xbeta", first_text.items);
    try std.testing.expect(workbench.activeTab().?.editor.isDirty());
    try std.testing.expect(first_pane.tabs.items[1].editor.isDirty());
    try workbench.activeTab().?.editor.undo();

    // Splitting again duplicates the active tab into a third group.
    try workbench.commands.execute("workbench.action.splitEditorDown");
    try std.testing.expectEqual(@as(usize, 3), workbench.groupCount());
    try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());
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

test "Workbench: editor group focus, new group and close group commands" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "group_focus.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const first = workbench.activePane().?;

    _ = try workbench.commands.execute("workbench.action.newGroupRight");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    const second = workbench.activePane().?;
    try std.testing.expect(second != first);
    try std.testing.expect(second.activeTab() == null);

    const first_group = ui.KeyEvent{ .key = .{ .char = '1' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &first_group));
    try std.testing.expectEqual(first, workbench.activePane().?);
    const chord = ui.KeyEvent{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
    const right = ui.KeyEvent{ .key = .right, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &chord));
    try std.testing.expect(dispatchWindowKey(workbench, &right));
    try std.testing.expectEqual(second, workbench.activePane().?);

    _ = try workbench.commands.execute("workbench.action.focusLeftGroup");
    try std.testing.expect(workbench.activePane().? == first);
    _ = try workbench.commands.execute("workbench.action.focusRightGroup");
    try std.testing.expect(workbench.activePane().? == second);
    _ = try workbench.commands.execute("workbench.action.focusFirstEditorGroup");
    try std.testing.expect(workbench.activePane().? == first);
    _ = try workbench.commands.execute("workbench.action.focusLastEditorGroup");
    try std.testing.expect(workbench.activePane().? == second);
    _ = try workbench.commands.execute("workbench.action.focusPreviousGroup");
    try std.testing.expect(workbench.activePane().? == first);
    _ = try workbench.commands.execute("workbench.action.focusNextGroup");
    try std.testing.expect(workbench.activePane().? == second);
    _ = try workbench.commands.execute("workbench.action.focusActiveEditorGroup");
    try std.testing.expect(workbench.activePane().? == second);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    _ = try workbench.commands.execute("workbench.action.closeGroup");
    try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
    try std.testing.expect(workbench.activePane().? == first);
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());

    // Ctrl-W / closeActiveEditor on an empty group closes the group.
    _ = try workbench.commands.execute("workbench.action.newGroupRight");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    _ = try workbench.closeActive();
    try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
}

test "Workbench: new editor group preserves sidebar focus" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "new_group_focus.txt", "alpha");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const workbench = window.workbench;
    try workbench.setWorkspaceFolders(&.{std.fs.path.dirname(path).?});
    try workbench.showExplorer();
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);
    const source = workbench.activePane().?;
    try workbench.commands.execute("workbench.action.newGroupRight");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    try std.testing.expect(workbench.activePane().? != source);
    try std.testing.expect(workbench.activePane().?.activeTab() == null);
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);
}

test "Workbench: new group below and above focus commands" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "group_vertical.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const first = workbench.activePane().?;
    _ = try workbench.commands.execute("workbench.action.newGroupBelow");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    const below = workbench.activePane().?;
    try std.testing.expect(below.rect.y.snap() > first.rect.y.snap());
    _ = try workbench.commands.execute("workbench.action.focusAboveGroup");
    try std.testing.expect(workbench.activePane().? == first);
    _ = try workbench.commands.execute("workbench.action.focusBelowGroup");
    try std.testing.expect(workbench.activePane().? == below);
}

test "Workbench: move and duplicate editor group commands" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "group_move_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "group_move_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorRight");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    const source = workbench.activePane().?;

    _ = try workbench.commands.execute("workbench.action.moveActiveEditorGroupLeft");
    const moved = try workbench.part.orderedViews(allocator);
    defer allocator.free(moved);
    try std.testing.expectEqual(@as(usize, 2), moved.len);
    try std.testing.expect(moved[0] == source);
    try std.testing.expect(workbench.activePane().? == source);

    _ = try workbench.commands.execute("workbench.action.duplicateActiveEditorGroupRight");
    try std.testing.expectEqual(@as(usize, 3), workbench.groupCount());
    try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());
    const copy = workbench.activePane().?;
    try std.testing.expect(copy != source);
    try std.testing.expect(copy.activeTab() != null);
    try std.testing.expectEqualStrings("group_move_b.txt", copy.activeTab().?.input.getName());
    try std.testing.expect(copy.activeTab().?.editor.model == source.activeTab().?.editor.model);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
}

test "Workbench: move editor into group and split editor into group" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "into_group_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "into_group_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorRight");
    const first = workbench.part.group_views.items[0];
    const second = workbench.part.group_views.items[1];
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    try std.testing.expectEqual(@as(usize, 3), workbench.tabCount());

    // Split the non-active tab from the source group into the right group.
    workbench.service.activateGroup(first.group);
    try workbench.group_actions.activateIndex(0);
    try std.testing.expectEqualStrings("into_group_a.txt", workbench.activeTab().?.input.getName());
    _ = try workbench.commands.execute("workbench.action.splitEditorToRightGroup");
    try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());
    try std.testing.expect(workbench.activePane().? == second);
    try std.testing.expectEqualStrings("into_group_a.txt", workbench.activeTab().?.input.getName());
    try std.testing.expect(second.tabs.items.len == 2);

    // Move the active editor back into the left group; the matching input
    // already open there wins, so no duplicate tab is created.
    _ = try workbench.commands.execute("workbench.action.moveEditorToLeftGroup");
    try std.testing.expectEqual(@as(usize, 3), workbench.tabCount());
    try std.testing.expect(workbench.activePane().? == first);
    try std.testing.expectEqual(@as(usize, 2), first.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 1), second.tabs.items.len);

    // Join the two remaining groups.
    _ = try workbench.commands.execute("workbench.action.joinTwoGroups");
    try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
    try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
}

test "Workbench: splitEditorToRightGroup creates a group without a neighbour" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "split_into_new_group.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const source = workbench.activePane().?;
    _ = try workbench.commands.execute("workbench.action.splitEditorToRightGroup");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
    const target = workbench.activePane().?;
    try std.testing.expect(target != source);
    try std.testing.expect(target.activeTab().?.editor.model == source.activeTab().?.editor.model);
    try std.testing.expect(target.rect.x.snap() > source.rect.x.snap());
}

test "Workbench: directional split commands place the copy on each side" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "directional.txt", "alpha");
    defer allocator.free(path);

    const DirectionCase = struct {
        command: []const u8,
        expected: editor_groups.GroupDirection,
    };
    const cases = [_]DirectionCase{
        .{ .command = "workbench.action.splitEditorLeft", .expected = .LEFT },
        .{ .command = "workbench.action.splitEditorRight", .expected = .RIGHT },
        .{ .command = "workbench.action.splitEditorUp", .expected = .UP },
        .{ .command = "workbench.action.splitEditorDown", .expected = .DOWN },
    };
    for (cases) |case| {
        const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
        const workbench = workbench_window.workbench;
        defer workbench_window.deinit();
        const source = workbench.part.group_views.items[0];
        _ = try workbench.commands.execute(case.command);
        try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
        try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
        const copy = workbench.part.group_views.items[1];
        switch (case.expected) {
            .LEFT => try std.testing.expect(copy.rect.x.snap() < source.rect.x.snap()),
            .RIGHT => try std.testing.expect(copy.rect.x.snap() > source.rect.x.snap()),
            .UP => try std.testing.expect(copy.rect.y.snap() < source.rect.y.snap()),
            .DOWN => try std.testing.expect(copy.rect.y.snap() > source.rect.y.snap()),
        }
        try std.testing.expect(copy.activeTab() != null);
        try std.testing.expect(copy.activeTab().?.editor.model == source.activeTab().?.editor.model);
    }
}

test "Workbench: splitEditor follows openSideBySideDirection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "direction_setting.txt", "alpha");
    defer allocator.free(path);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    defer allocator.free(settings_path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});
    workbench.ensureConfigurationReady();
    try workbench.setUserConfigurationValue("workbench.editor.openSideBySideDirection", .{ .string = "down" });
    try std.testing.expectEqual(editor_groups.GroupDirection.DOWN, workbench.group_actions.preferredSideBySideDirection());

    const source = workbench.part.group_views.items[0];
    _ = try workbench.commands.execute("workbench.action.splitEditor");
    const copy = workbench.part.group_views.items[1];
    try std.testing.expect(copy.rect.y.snap() > source.rect.y.snap());
}

test "Workbench: directional group navigation and join all groups" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "nav_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "nav_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorRight");
    try std.testing.expectEqualStrings("nav_b.txt", workbench.activeTab().?.input.getName());

    try workbench.commands.execute("workbench.action.focusLeftGroup");
    try std.testing.expectEqualStrings("nav_b.txt", workbench.activeTab().?.input.getName());
    // Switch the source group to its other tab, then navigate across groups.
    try workbench.group_actions.activateIndex(0);
    try std.testing.expectEqualStrings("nav_a.txt", workbench.activeTab().?.input.getName());
    try workbench.commands.execute("workbench.action.focusRightGroup");
    try std.testing.expectEqualStrings("nav_b.txt", workbench.activeTab().?.input.getName());
    try workbench.commands.execute("workbench.action.focusLeftGroup");
    try std.testing.expectEqualStrings("nav_a.txt", workbench.activeTab().?.input.getName());

    // Joining drops the split copy whose model is already open in the target.
    try workbench.group_actions.joinAllGroups();
    try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
    try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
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

test "Workbench: editor group indices follow grid order and notify only on change" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 90, 32);
    defer window.deinit();
    const wb = window.workbench;
    const first = wb.activePane().?;
    const Observer = struct {
        fn changed(event: @import("../vs/workbench/common/editor/editorGroupModel.zig").GroupModelChangeEvent, count: *usize) !void {
            if (event == .GROUP_INDEX) count.* += 1;
        }
    };
    var count: usize = 0;
    const subscription = try first.group.model.on_did_model_change.listen(&count, Observer.changed);
    defer first.group.model.on_did_model_change.unlisten(subscription);
    const second = try wb.part.addGroupInactive(first, .LEFT);
    try std.testing.expectEqualStrings("Editor Group 2 (empty)", first.dom.?.group.getAttribute("aria-label").?);
    try std.testing.expectEqual(0, second.group_index);
    try std.testing.expectEqual(1, first.group_index);
    try std.testing.expectEqual(1, count);
    try wb.part.moveGroupView(second, first, .horizontal, false);
    try std.testing.expectEqualStrings("Editor Group 1 (empty)", first.dom.?.group.getAttribute("aria-label").?);
    try std.testing.expectEqual(1, second.group_index);
    try std.testing.expectEqual(0, first.group_index);
    try std.testing.expectEqual(2, count);
    try std.testing.expect(wb.part.removeView(second));
    try std.testing.expectEqual(2, count);
}

test "Workbench: closing the last tab collapses the empty group" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "collapse_a.txt", "alpha");
    defer allocator.free(path_a);

    const workbench_window = try TestWindow.init(allocator, io, &.{path_a}, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.commands.execute("workbench.action.splitEditorRight");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    try std.testing.expectEqual(@as(usize, 2), workbench.part.group_views.items.len);

    _ = try workbench.closeActive();
    try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
    try std.testing.expectEqual(@as(usize, 1), workbench.part.group_views.items.len);
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expectEqual(@as(usize, 50), workbench.part.root.rect.w.snap());
}

test "Workbench: serialize and restore a group" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "restore_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "restore_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);

    var serializer = TestWindow.createFileSerializer(workbench);
    defer serializer.deinit();
    var registry = editor_factory.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, serializer.interface());

    var data = try workbench.service.activeGroup().model.serialize(allocator, &registry);
    defer data.deinit(allocator);

    var groups = [_]@TypeOf(data){data};
    const restored_window = try TestWindow.initWithOptions(allocator, io, &.{}, 60, 9, .{}, .{ .data = .{ .groups = &groups, .active_group = 0 }, .registry = &registry });
    const restored = restored_window.workbench;
    defer restored_window.deinit();

    try std.testing.expectEqual(@as(usize, 2), restored.tabCount());
    try std.testing.expectEqualStrings("restore_b.txt", restored.activeTab().?.input.getName());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(restored, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "restore_a.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "restore_b.txt") != null);

    const Observer = struct {
        active: ?*EditorInput = null,

        fn changed(active: ?*EditorInput, state: *@This()) !void {
            state.active = active;
        }
    };
    var observer = Observer{};
    const listener = try restored.service.on_did_active_editor_change.listen(&observer, Observer.changed);
    defer restored.service.on_did_active_editor_change.unlisten(listener);
    try restored.group_actions.activateIndex(0);
    try std.testing.expect(observer.active == restored.activeTab().?.input);
}

test "Workbench: serialize and restore multiple groups" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "part_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "part_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 70, 26);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorDown");
    workbench.part.resizeSash(workbench.part.root, 20, 9);
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());

    var serializer = TestWindow.createFileSerializer(workbench);
    defer serializer.deinit();
    var registry = editor_factory.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, serializer.interface());

    var data = try workbench.part.createState(allocator, &registry);
    defer data.deinit(allocator);

    const session = @import("../vs/workbench/browser/parts/editor/editorSession.zig");
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/groups.json", .{tmp.sub_path});
    defer allocator.free(path);
    try session.savePart(allocator, io, path, &data);
    var loaded = (try session.loadPart(allocator, io, path)).?;
    defer loaded.deinit(allocator);
    const restored_window = try TestWindow.initWithOptions(allocator, io, &.{}, 70, 26, .{}, .{ .data = loaded, .registry = &registry });
    const restored = restored_window.workbench;
    defer restored_window.deinit();

    try std.testing.expectEqual(@as(usize, 2), restored.groupCount());
    try std.testing.expectEqual(.vertical, restored.part.root.kind.split.direction);
    try std.testing.expectEqual(workbench.part.root.kind.split.first.rect.floatH(), restored.part.root.kind.split.first.rect.floatH());
    // Group one restores A + B and group two restores the split copy of B.
    try std.testing.expectEqual(@as(usize, 3), restored.tabCount());
    try std.testing.expectEqualStrings("part_b.txt", restored.activeTab().?.input.getName());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(restored, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "part_a.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "part_b.txt") != null);
}

test "Workbench: API commands open resource components and compare files" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "first #1.txt", .data = "original" });
    const left = try tmp.dir.realPathFileAlloc(io, "first #1.txt", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "modified" });
    const right = try tmp.dir.realPathFileAlloc(io, "second.txt", a);
    const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    const host = wb.commands.commandHost();
    var args = std.json.Array.init(a);
    try args.append(try std_uri.jsonComponents(a, .{ .scheme = "file", .path = .{ .raw = left } }));
    try host.execute(host.context, .{ .id = "_workbench.open", .arguments = .{ .array = args } });
    pumpOpenForTests(wb);
    try std.testing.expectEqualStrings(left, wb.activeTab().?.editor.path);
    try std.testing.expectError(error.InvalidArgument, host.execute(host.context, .{ .id = "_workbench.diff" }));
    try std.testing.expectError(error.InvalidArgument, host.execute(host.context, .{ .id = "_workbench.diff", .arguments = .{ .array = args } }));
    try args.append(try std_uri.jsonComponents(a, .{ .scheme = "file", .path = .{ .raw = right } }));
    try args.append(.{ .string = "Comparison" });
    try host.execute(host.context, .{ .id = "_workbench.diff", .arguments = .{ .array = args } });
    try pumpDiffForTests(wb);
    const diff = wb.activeTab().?.diff orelse return error.ExpectedDiff;
    try expectLine(diff.widget.original_editor.model, 1, "original");
    try expectLine(diff.widget.modified_editor.model, 1, "modified");
}

test "Workbench: serialize and restore multiple editor inputs including a real file diff" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const DiffView = @import("../vs/workbench/browser/parts/editor/editorPane.zig").DiffView;
    const diff_input = @import("../vs/workbench/common/editor/diffEditorInput.zig");
    const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var original: std.ArrayList(u8) = .empty;
    defer original.deinit(allocator);
    var modified: std.ArrayList(u8) = .empty;
    defer modified.deinit(allocator);
    for (0..40) |index| {
        var line: [32]u8 = undefined;
        const content = try std.fmt.bufPrint(&line, "line {d}\n", .{index});
        try original.appendSlice(allocator, content);
        try modified.appendSlice(allocator, if (index == 18) "changed content\n" else content);
    }
    const path_a = try seedFile(allocator, io, &tmp, "diff_a.txt", original.items);
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "diff_b.txt", modified.items);
    defer allocator.free(path_b);
    const window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 120, 12);
    defer window.deinit();
    const wb = window.workbench;
    const pane = wb.activePane().?;
    const original_file = pane.tabs.items[0].file_input.?;
    const modified_file = pane.tabs.items[1].file_input.?;
    const dimensions = pane.contentDimensions();
    const diff = try DiffView.createWithSources(.{ .view_factory = wb.view_factory, .window = &wb.window_events }, allocator, io, .{ .original_path = path_a, .modified_path = path_b, .original_label = "A", .modified_label = "B" }, original.items, modified.items, dimensions.width, dimensions.height, .{}, .{ .original = .{ .file = original_file }, .modified = .{ .file = modified_file } }, null);
    const tab = try Tab.initDiff(allocator, diff);
    _ = try wb.service.openEditor(tab.input, pane.group, .{ .open = .{ .pinned = true, .active = true } });
    try pane.addTab(tab);
    try wb.editor_opening.configureRestoredTab(tab);
    try pane.activateTab(tab);
    tab.layoutCells(dimensions.width, dimensions.height);
    const left = Selection.init(19, 6, 19, 2);
    const right = Selection.init(19, 2, 19, 5);
    try diff.widget.original_editor.setSelections(&.{left});
    try diff.widget.modified_editor.setSelections(&.{right});
    _ = diff.widget.modified_editor.setScrollTop(16);
    var before = try diff.widget.saveViewState(allocator);
    defer before.deinit(allocator);
    var registry = editor_factory.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    var file_serializer = TestWindow.createFileSerializer(wb);
    defer file_serializer.deinit();
    var diff_serializer = diff_input.DiffEditorSerializer.init(allocator, &registry);
    try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, file_serializer.interface());
    try registry.registerEditorSerializer(diff_input.ID, diff_serializer.interface());
    var data = try wb.part.createState(allocator, &registry);
    defer data.deinit(allocator);
    try std.testing.expectEqual(1, data.editor_view_states.len);
    const session = @import("../vs/workbench/browser/parts/editor/editorSession.zig");
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/diff-session.json", .{tmp.sub_path});
    defer allocator.free(path);
    try session.savePart(allocator, io, path, &data);
    var loaded = (try session.loadPart(allocator, io, path)).?;
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(1, loaded.editor_view_states.len);
    const restored_window = try TestWindow.initWithOptions(allocator, io, &.{}, 120, 12, .{}, .{ .data = loaded, .registry = &registry });
    defer restored_window.deinit();
    const restored = restored_window.workbench;
    try std.testing.expectEqual(3, restored.tabCount());
    const restored_diff = restored.activeTab().?.diff orelse return error.DiffNotRestored;
    try std.testing.expect(restored_diff.original_input == .file and restored_diff.modified_input == .file);
    const restored_pane = restored.activePane().?;
    try std.testing.expectEqual(restored_pane.tabs.items[0].editor.model, restored_diff.widget.originalModel());
    try std.testing.expectEqual(restored_pane.tabs.items[1].editor.model, restored_diff.widget.modifiedModel());
    try std.testing.expectEqualStrings(path_a, restored_diff.model.original_path);
    try std.testing.expectEqualStrings(path_b, restored_diff.model.modified_path);
    try std.testing.expect(!restored_diff.widget.original_editor.isReadOnly());
    try std.testing.expect(!restored_diff.widget.modified_editor.isReadOnly());
    const left_selections = try restored_diff.widget.original_editor.getSelections();
    defer allocator.free(left_selections);
    const right_selections = try restored_diff.widget.modified_editor.getSelections();
    defer allocator.free(right_selections);
    try std.testing.expectEqualSlices(Selection, &.{left}, left_selections);
    try std.testing.expectEqualSlices(Selection, &.{right}, right_selections);
    var after = try restored_diff.widget.saveViewState(allocator);
    defer after.deinit(allocator);
    try std.testing.expectEqual(before.modified.viewState.firstPosition, after.modified.viewState.firstPosition);
    try std.testing.expectEqual(before.modified.viewState.firstPositionDeltaTop, after.modified.viewState.firstPositionDeltaTop);
}

// Full-label checks and the 80x24 reference frames use a 28-column sash.
// Fresh windows exercise Layout's client-dependent default separately.
fn setWideSidebar(wb: *Workbench) !void {
    try wb.layout.setSize(.sidebar, 28);
}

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
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);

    const ctrl_b = ui.KeyEvent{ .key = .{ .char = 'b' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_b));
    try std.testing.expect(!workbench.layout.isVisible(.sidebar));
    // A hidden sidebar cannot receive the shortcut that shows it again.
    var show = ctrl_b;
    workbench.ui_window.document().dispatchEvent(&show);
    try std.testing.expect(show.default_prevented);
    try std.testing.expect(workbench.layout.isVisible(.sidebar));
}

fn waitForSaveCompletion(workbench: *Workbench, completion: enum { closed, next_dialog, quit }) !void {
    const clock = @import("../vs/base/common/timeCompat.zig");
    const deadline = clock.milliTimestamp(std.testing.io) + 5000;
    while (clock.milliTimestamp(std.testing.io) < deadline) {
        const done = switch (completion) {
            .closed => workbench.tabCount() == 0,
            .next_dialog => workbench.isDialogOpen(),
            .quit => workbench.lifecycle.will_shutdown,
        };
        if (done) return;
        _ = workbench.window_events.dispatch(clock.milliTimestamp(std.testing.io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return error.SaveTimeout;
}

const waitForSearch = @import("windowTestFixture.zig").waitForSearch;

test "Workbench: activity bar switches view containers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "activity.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    try setWideSidebar(workbench);
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);
    workbench.focusSidebar();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const search_click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 2, .button = .left };
    try dispatchWindowPointer(workbench, search_click);
    try std.testing.expectEqual(@as(usize, 0), workbench.activeActivity());
    try dispatchWindowPointer(workbench, .{ .kind = .up, .x = 1, .y = 3, .button = .left });
    try std.testing.expectEqual(@as(usize, 0), workbench.activeActivity());
    try clickActivity(workbench, 2);
    try std.testing.expectEqual(@as(usize, 1), workbench.activeActivity());
    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "SEARCH") != null);
    const search_frame = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(search_frame);
    try std.testing.expect(std.mem.indexOf(u8, search_frame, "No results") != null or
        std.mem.indexOf(u8, search_frame, "Search") != null);

    try clickActivity(workbench, 3);
    try std.testing.expectEqual(@as(usize, 2), workbench.activeActivity());
    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Source Control") != null);

    // The fourth activity opens the Extensions container. The view has no
    // inventory in this fixture, so it renders the empty state.
    try clickActivity(workbench, 4);
    try std.testing.expectEqual(@as(usize, 3), workbench.activeActivity());
    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "EXTENSIONS") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "No extensions found") != null);

    // A click below the last entry changes nothing.
    const empty_rail_click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 5 };
    try dispatchWindowPointer(workbench, empty_rail_click);
    try std.testing.expectEqual(@as(usize, 3), workbench.activeActivity());
    try std.testing.expectEqual(@as(usize, 4), workbench.activity_bar_part.count());

    workbench.layout_api.focusPart(.activitybar);
    const doc = workbench.ui_window.document();
    try std.testing.expectEqualStrings("explorer", doc.focusedElement().?.getAttribute("data-activity").?);
    var down = ui.KeyEvent{ .key = .down };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &down, null));
    workbench.activity_bar_part.markDirty();
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqualStrings("search", doc.focusedElement().?.getAttribute("data-activity").?);
    var enter = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &enter, null));
    try std.testing.expectEqual(@as(usize, 1), workbench.activeActivity());

    // The overflowing rail resolves its selection through the pane-composite
    // service, without invoking a native window menu-action dispatcher.
    try workbench.activity_bar_part.showOverflowMenu(ui.Rect.fromFloats(0, 0, 3, 2), workbench.pane_composite_api, workbench.context_menu_api, .{ .x = 1, .y = 1 });
    try chooseContextMenuItem(workbench, "Search");
    try std.testing.expectEqualStrings("search", workbench.pane_composite_api.getActivePaneComposite(.sidebar).?.id);

    // Problems is a panel container: no activity-bar entry and no sidebar
    // container (upstream registers it in `ViewContainerLocation.Panel`).
    try std.testing.expect(!try workbench.showActivityById("problems"));
    try std.testing.expect(!workbench.geometry().panelShown());

    const alt_1 = ui.KeyEvent{ .key = .{ .char = '1' }, .mods = .{ .alt = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &alt_1));
    try std.testing.expectEqual(@as(usize, 0), workbench.activeActivity());
}

test "Workbench: zen mode restores a status bar that was hidden before" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "zen_status.txt", "alpha\n");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.layout.setPartHidden(true, .statusbar);
    try std.testing.expect(!workbench.geometry().statusBarVisible());

    try workbench.toggleZenMode(false, false);
    try std.testing.expect(!workbench.geometry().statusBarVisible());
    try workbench.toggleZenMode(false, false);
    try std.testing.expect(!workbench.layout.isZenModeActive());
    try std.testing.expect(!workbench.geometry().statusBarVisible());
}

test "Workbench: zen tab actions are only available in zen mode" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var settings_file = try tmp.dir.createFile(io, "zen-action-settings.json", .{});
    try settings_file.writeStreamingAll(io, "{}");
    settings_file.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/zen-action-settings.json", .{buffer[0..root_len]});
    defer allocator.free(settings_path);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});
    workbench.ensureConfigurationReady();

    const menu_id = @import("../vs/platform/actions/common/actions.zig").menu_ids.CommandPalette;
    const keys = &workbench.context_keys;
    const hide = workbench.commands.menus.getMenuItemPtr(menu_id, zen_mode_contribution.zen_hide_editor_tabs_id).?;
    const multiple = workbench.commands.menus.getMenuItemPtr(menu_id, zen_mode_contribution.zen_show_multiple_editor_tabs_id).?;
    const single = workbench.commands.menus.getMenuItemPtr(menu_id, zen_mode_contribution.zen_show_single_editor_tab_id).?;
    try std.testing.expect(!keys.contextMatchesRules(hide.command.precondition.?));
    try std.testing.expect(!keys.contextMatchesRules(multiple.command.precondition.?));
    try std.testing.expect(!keys.contextMatchesRules(single.command.precondition.?));

    try workbench.toggleZenMode(false, false);
    try std.testing.expect(keys.contextMatchesRules(hide.command.precondition.?));
    try std.testing.expect(!keys.contextMatchesRules(multiple.command.precondition.?));
    try std.testing.expect(keys.contextMatchesRules(single.command.precondition.?));

    try workbench.commands.execute(zen_mode_contribution.zen_hide_editor_tabs_id);
    try finishConfigurationUpdates(workbench);
    try std.testing.expect(!keys.contextMatchesRules(hide.command.precondition.?));
    try std.testing.expect(keys.contextMatchesRules(multiple.command.precondition.?));
    try std.testing.expect(keys.contextMatchesRules(single.command.precondition.?));

    try workbench.commands.execute(zen_mode_contribution.zen_show_single_editor_tab_id);
    try finishConfigurationUpdates(workbench);
    try std.testing.expect(keys.contextMatchesRules(hide.command.precondition.?));
    try std.testing.expect(keys.contextMatchesRules(multiple.command.precondition.?));
    try std.testing.expect(!keys.contextMatchesRules(single.command.precondition.?));
}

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
    try std.testing.expectEqual(@as(usize, 1), view.scroll);
    try std.testing.expect(!view.auto_scroll);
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
    try std.testing.expect(hit.getAttribute("data-index") != null);
    try std.testing.expect(hit.firstChild() != null and !hit.firstChild().?.isElement());

    var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 3, .y = y };
    _ = try workbench_window.ui_window.dispatchMouseAt(&click);
    pumpOpenForTests(workbench);
    const tab = workbench.activeTab() orelse return error.ExpectedOutputTargetTab;
    try std.testing.expectEqualStrings("output-target.txt", tab.input.getName());
    try std.testing.expect(click.default_prevented);
}

test "Workbench: panel composite bar hosts Problems beside the Terminal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "panel.txt", "one\ntwo");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 140, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);
    try workbench.language_extensions.enable();
    try std.testing.expect(!workbench.geometry().panelShown());

    const service = &workbench.marker_service;
    const tab = workbench.activeTab() orelse return error.TestExpectedTab;
    var resource = markers_mod.Resource.fromUri(allocator, tab.editor.model.uri()) catch return error.TestUnexpectedResult;
    defer resource.deinit(allocator);
    try service.changeOne("test", resource, &.{
        .{
            .severity = markers_mod.MarkerSeverity.Warning,
            .message = "careful",
            .start_line_number = 1,
            .start_column = 1,
            .end_line_number = 1,
            .end_column = 2,
        },
    }, null);

    // Diagnostics may arrive before ActivityUpdater is restored. Its initial
    // badge must include them even when Problems has never been opened.
    try restoreContributions(workbench);
    try std.testing.expectEqualStrings("✖ 0 ⚠ 1", workbench.activity_service.getContainerBadgeDescription(PROBLEMS_CONTAINER_ID).?);

    // The four built-in panel views have no `when`, so their `hideIfEmpty`
    // containers are active even when the view bodies are empty.
    try std.testing.expect(!workbench.geometry().panelShown());
    for ([_][]const u8{ PROBLEMS_CONTAINER_ID, OUTPUT_CONTAINER_ID, DEBUG_CONTAINER_ID, TERMINAL_CONTAINER_ID }) |id|
        try std.testing.expect(workbench.panel_part.pane.bar.findItemConst(id).?.visible);
    try workbench.showProblems();
    try std.testing.expect(workbench.geometry().panelShown());
    try std.testing.expect(workbench.panel_part.pane.bar.findItemConst(PROBLEMS_CONTAINER_ID).?.visible);

    // Toggling Problems while it owns focus hides the panel; toggling again
    // reveals the same container.
    try std.testing.expect(workbench.views_api.isViewVisible(markers_common.Markers.MARKERS_VIEW_ID));
    try workbench.toggleProblems();
    try std.testing.expect(!workbench.geometry().panelShown());
    try std.testing.expect(!workbench.views_api.isViewVisible(markers_common.Markers.MARKERS_VIEW_ID));
    try workbench.toggleProblems();
    try std.testing.expect(workbench.views_api.isViewVisible(markers_common.Markers.MARKERS_VIEW_ID));
    try std.testing.expect(workbench.geometry().panelShown());
    try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, workbench.geometry().activePanelId());

    // Ctrl-J closes and re-opens the panel with its last active container.
    const ctrl_j = ui.KeyEvent{ .key = .{ .char = 'j' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_j));
    try std.testing.expect(!workbench.geometry().panelShown());
    try std.testing.expect(workbench.pane_composite_api.getActivePaneComposite(.panel) == null);
    try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, workbench.pane_composite_api.getLastActivePaneCompositeId(.panel).?);
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_j));
    try std.testing.expect(workbench.geometry().panelShown());
    try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, workbench.pane_composite_api.getActivePaneComposite(.panel).?.id);

    // Ctrl-Shift-M toggles Problems through the registered keybinding.
    const ctrl_shift_m = ui.KeyEvent{ .key = .{ .char = 'm' }, .mods = .{ .ctrl = true, .shift = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_shift_m));
    try std.testing.expect(!workbench.geometry().panelShown());
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_shift_m));
    try std.testing.expect(workbench.geometry().panelShown());
    try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, workbench.geometry().activePanelId());

    // The Terminal container shares the panel title; upstream order puts
    // Problems (order 0) before Terminal (order 3).
    const terminal_service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
    try workbench.terminal_controller.attachService(terminal_service);
    workbench.terminal_controller.newTerminal() catch |err| switch (err) {
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectEqualStrings(TERMINAL_CONTAINER_ID, workbench.geometry().activePanelId());
    try std.testing.expect(workbench.terminal_controller.terminalVisible());
    try workbench.commands.execute("workbench.action.previousPanelView");
    try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
    try workbench.commands.execute("workbench.action.nextPanelView");
    try std.testing.expectEqualStrings(TERMINAL_CONTAINER_ID, workbench.geometry().activePanelId());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const problems_index = std.mem.indexOf(u8, out.written(), "PROBLEMS") orelse return error.TestUnexpectedResult;
    const output_index = std.mem.indexOf(u8, out.written(), "OUTPUT") orelse return error.TestUnexpectedResult;
    const debug_index = std.mem.indexOf(u8, out.written(), "DEBUG CONSOLE") orelse return error.TestUnexpectedResult;
    const terminal_index = std.mem.indexOf(u8, out.written(), "TERMINAL") orelse return error.TestUnexpectedResult;
    try std.testing.expect(problems_index < output_index);
    try std.testing.expect(output_index < debug_index);
    try std.testing.expect(debug_index < terminal_index);

    // Clearing the markers keeps the built-in tab: Problems has no `when`.
    try service.changeOne("test", resource, &.{}, null);
    try std.testing.expect(workbench.panel_part.pane.bar.findItemConst(PROBLEMS_CONTAINER_ID).?.visible);
    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "TERMINAL") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "PROBLEMS") != null);
}

test "Workbench: panel title hosts the four upstream panel tabs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "four_tabs.txt", "one\ntwo");
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 140, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const DebugView = @import("../vs/workbench/contrib/debug/browser/repl.zig").Repl;
    try std.testing.expect(workbench.views_api.getViewWithId(DebugView) == null);
    try std.testing.expect(try workbench.openPanelContainer(DEBUG_CONTAINER_ID));
    const debug = workbench.views_api.getActiveViewWithId(DebugView).?;
    try std.testing.expect(try workbench.openPanelContainer(OUTPUT_CONTAINER_ID));
    try std.testing.expect(workbench.views_api.getActiveViewWithId(DebugView) == null);
    try std.testing.expectEqual(debug, try workbench.views_api.openView(DebugView, true));
    try std.testing.expect(workbench.geometry().panelShown());
    try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
    try std.testing.expectEqual(Focus.panel, workbench.focus);
    try std.testing.expect(workbench.panel_part.hasCompositeFocus(DEBUG_CONTAINER_ID));

    for ([_][]const u8{ PROBLEMS_CONTAINER_ID, OUTPUT_CONTAINER_ID, DEBUG_CONTAINER_ID, TERMINAL_CONTAINER_ID, "refactorPreview" }) |id| {
        const descriptors = try workbench.views_registry.getViews(id, allocator);
        defer allocator.free(descriptors);
        try std.testing.expectEqual(1, descriptors.len);
        const conditional = std.mem.eql(u8, id, "refactorPreview");
        try std.testing.expectEqual(conditional, descriptors[0].when != null);
        try std.testing.expectEqual(!conditional, descriptors[0].can_move);
        try std.testing.expectEqual(!conditional, descriptors[0].can_toggle_visibility);
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const title = try findPanelTitleRow(allocator, workbench);
    defer allocator.free(title);
    const problems_index = std.mem.indexOf(u8, title, "PROBLEMS") orelse return error.TestUnexpectedResult;
    const output_index = std.mem.indexOf(u8, title, "OUTPUT") orelse return error.TestUnexpectedResult;
    const debug_index = std.mem.indexOf(u8, title, "DEBUG CONSOLE") orelse return error.TestUnexpectedResult;
    const terminal_index = std.mem.indexOf(u8, title, "TERMINAL") orelse return error.TestUnexpectedResult;
    try std.testing.expect(problems_index < output_index);
    try std.testing.expect(output_index < debug_index);
    try std.testing.expect(debug_index < terminal_index);

    // The Debug Console view shell shows the upstream no-session placeholder
    // because the read-only REPL input owns focus.
    const content = panel_part_mod.contentRect(workbench.geometry().panelRect());
    const input_row = try workbench.ui_window.grid().rowText(allocator, content.bottom().snap() -| 1);
    defer allocator.free(input_row);
    try std.testing.expect(std.mem.indexOf(u8, input_row, "Please start a debug session to evaluate expressions") != null);

    // Tabs activate on release, like the browser action bar: pressing Output
    // only arms the drag.
    const output_bounds = workbench.panel_part.title_nodes.items[1].node.boundingRect();
    const tab_down = ui.MouseEvent{ .kind = .down, .button = .left, .x = output_bounds.x.snap() + 1, .y = output_bounds.y.snap() };
    try dispatchWindowPointer(workbench, tab_down);
    try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
    var tab_up = tab_down;
    tab_up.kind = .up;
    try std.testing.expect(!dispatchCapturedPointer(workbench, &tab_up));
    try dispatchWindowPointer(workbench, tab_up);
    try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, workbench.geometry().activePanelId());
    try std.testing.expectEqual(Focus.panel, workbench.focus);
    try std.testing.expect(workbench.panel_part.hasCompositeFocus(OUTPUT_CONTAINER_ID));

    // Moving DOM focus across the action bar does not activate the tab
    // until Enter. Redrawing a hovered label must preserve that focus.
    try renderFrame(workbench, &out.writer);
    _ = workbench.panel_part.title_nodes.items[1].node.focus();
    var right = ui.KeyEvent{ .key = .right };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &right, null));
    try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, workbench.geometry().activePanelId());
    const debug_bounds = workbench.panel_part.title_nodes.items[2].node.boundingRect();
    try dispatchWindowPointer(workbench, .{ .kind = .move, .x = debug_bounds.x.snap() + 1, .y = debug_bounds.y.snap() });
    try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.panel_part.hovered_id.?);
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(workbench.panel_part.title_nodes.items[2].node, workbench.ui_window.document().focusedElement().?);
    try dispatchWindowPointer(workbench, .{ .kind = .move, .x = debug_bounds.x.snap() + 1, .y = debug_bounds.y.snap() + 1 });
    try std.testing.expect(workbench.panel_part.hovered_id == null);
    var activate = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &activate, null));
    try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
    try std.testing.expectEqual(Focus.panel, workbench.focus);
    try std.testing.expect(workbench.panel_part.hasCompositeFocus(DEBUG_CONTAINER_ID));
    try workbench.commands.execute("workbench.debug.action.toggleRepl");
    try std.testing.expect(!workbench.geometry().panelShown());

    // Return to the Debug Console for the keyboard assertions.
    try workbench.commands.execute("workbench.debug.action.toggleRepl");
    try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
    try std.testing.expectEqual(Focus.panel, workbench.focus);
    try std.testing.expect(workbench.panel_part.hasCompositeFocus(DEBUG_CONTAINER_ID));

    // Escape hands focus back to the editor, then the toggle command hides and
    // re-reveals the Debug Console container.
    try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .escape }));
    try std.testing.expectEqual(Focus.editor, workbench.focus);
    try workbench.commands.execute("workbench.debug.action.toggleRepl");
    try std.testing.expect(!workbench.geometry().panelShown());
    try workbench.commands.execute("workbench.debug.action.toggleRepl");
    try std.testing.expect(workbench.geometry().panelShown());
    try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
    try std.testing.expectEqual(Focus.panel, workbench.focus);
    try std.testing.expect(workbench.panel_part.hasCompositeFocus(DEBUG_CONTAINER_ID));

    // Ctrl-Shift-Y is the upstream Debug Console binding.
    const ctrl_y = ui.KeyEvent{ .key = .{ .char = 'y' }, .mods = .{ .ctrl = true, .shift = true } };
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_y));
    try std.testing.expect(!workbench.geometry().panelShown());
    try std.testing.expect(dispatchWindowKey(workbench, &ctrl_y));
    try std.testing.expect(workbench.geometry().panelShown());
}

test "Workbench: panel tabs reorder by drag and persist" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "drag_tabs.txt", "one");
    defer allocator.free(path);
    const profile_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/profile.vscdb", .{tmp.sub_path});
    defer allocator.free(profile_path);
    const options: shell.IWorkbenchOptions = .{ .profile_storage_path = profile_path };

    {
        const window = try TestWindow.initWithOptions(allocator, io, &.{path}, 140, 20, options, null);
        defer window.deinit();
        const wb = window.workbench;
        try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try renderFrame(wb, &out.writer);

        try std.testing.expectEqualStrings("workbench.panel.markers", wb.panel_part.title_nodes.items[0].id);
        try std.testing.expectEqualStrings("terminal", wb.panel_part.title_nodes.items[3].id);
        const first = wb.panel_part.title_nodes.items[0].node.boundingRect();
        const last = wb.panel_part.title_nodes.items[3].node.boundingRect();
        const direct = wb.panel_part.dragTargetAt(wb.geometry().panelRect(), "workbench.panel.markers", last.x.snap() + 1, last.y.snap()) orelse return error.TestExpectedDragTarget;
        try std.testing.expectEqualStrings("terminal", direct.id);
        var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = first.x.snap() + 1, .y = first.y.snap() };
        wb.panel_part.pressTitleTab("workbench.panel.markers", &down);
        var moved = ui.MouseEvent{ .kind = .move, .button = .left, .x = down.x + 3, .y = down.y };
        try std.testing.expect(dispatchCapturedPointer(wb, &moved));
        try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .escape }));
        try std.testing.expect(!wb.panel_part.dragActive());
        try std.testing.expect(wb.window_events.pointer_capture == null);
        wb.panel_part.pressTitleTab("workbench.panel.markers", &down);
        try std.testing.expect(dispatchCapturedPointer(wb, &moved));
        moved.x = last.x.snap() + 1;
        try std.testing.expect(dispatchCapturedPointer(wb, &moved));
        try std.testing.expectEqualStrings("terminal", wb.panel_part.drag_target.?.id);
        var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = moved.x, .y = moved.y };
        try std.testing.expect(dispatchCapturedPointer(wb, &up));

        // Dragging Problems before Terminal leaves Output/Debug Console first.
        try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, wb.panel_part.pane.bar.items.items[0].id);
        try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, wb.panel_part.pane.bar.items.items[1].id);
        try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, wb.panel_part.pane.bar.items.items[2].id);
        try std.testing.expectEqualStrings(TERMINAL_CONTAINER_ID, wb.panel_part.pane.bar.items.items[3].id);
        try std.testing.expect(wb.core.storage_api.get(panel_part_mod.pinned_containers_key, .profile, null) != null);
        try wb.core.storage_api.flush(.shutdown);
    }

    // A fresh window restores the pinned order from profile storage.
    {
        const window = try TestWindow.initWithOptions(allocator, io, &.{path}, 140, 20, options, null);
        defer window.deinit();
        const wb = window.workbench;
        try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try renderFrame(wb, &out.writer);
        const title = try findPanelTitleRow(allocator, wb);
        defer allocator.free(title);
        const output_index = std.mem.indexOf(u8, title, "OUTPUT") orelse return error.TestUnexpectedResult;
        const debug_index = std.mem.indexOf(u8, title, "DEBUG CONSOLE") orelse return error.TestUnexpectedResult;
        const problems_index = std.mem.indexOf(u8, title, "PROBLEMS") orelse return error.TestUnexpectedResult;
        const terminal_index = std.mem.indexOf(u8, title, "TERMINAL") orelse return error.TestUnexpectedResult;
        try std.testing.expect(output_index < debug_index);
        try std.testing.expect(debug_index < problems_index);
        try std.testing.expect(problems_index < terminal_index);
    }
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
    try std.testing.expectEqual(Focus.sidebar, wb.focus);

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
    try std.testing.expectEqual(Focus.sidebar, wb.focus);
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
    _ = try workbench.ensureGlobalService();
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
    _ = try workbench.ensureGlobalService();
    workbench.ui_window.document().dispatchEvent(&alt_p);
    try std.testing.expect(alt_p.default_prevented);
    try std.testing.expect(workbench.isQuickAccessOpen());
    try picker.setValue(">split");
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.isQuickAccessOpen());
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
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

test "Workbench: moveActiveEditor honors counts, center and selected tabs across groups" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = try seedFile(allocator, io, &tmp, "move-a.txt", "a");
    defer allocator.free(a);
    const b = try seedFile(allocator, io, &tmp, "move-b.txt", "b");
    defer allocator.free(b);
    const c = try seedFile(allocator, io, &tmp, "move-c.txt", "c");
    defer allocator.free(c);
    const d = try seedFile(allocator, io, &tmp, "move-d.txt", "d");
    defer allocator.free(d);
    const window = try TestWindow.init(allocator, io, &.{ a, b, c, d }, 90, 24);
    defer window.deinit();
    const wb = window.workbench;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const execute = struct {
        fn run(host: @import("../vs/editor/common/languages.zig").CommandHost, alloc: std.mem.Allocator, id: []const u8, json: []const u8) !void {
            const args = try std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{});
            try host.execute(host.context, .{ .id = id, .arguments = args });
        }
    }.run;
    const host = wb.commands.commandHost();
    try execute(host, arena.allocator(), "workbench.action.openEditorAtIndex", "[2]");
    try std.testing.expectEqualStrings("move-c.txt", wb.activeTab().?.input.getName());
    try execute(host, arena.allocator(), "workbench.action.openEditorAtIndex", "[-1]");
    try std.testing.expectEqualStrings("move-c.txt", wb.activeTab().?.input.getName());
    try execute(host, arena.allocator(), "workbench.action.openEditorAtIndex1", "[2]");
    const input = wb.activeTab().?.input;
    try std.testing.expectEqualStrings("move-a.txt", input.getName());
    const source = wb.activePane().?;
    try std.testing.expectError(error.InvalidCommandArgument, execute(host, arena.allocator(), "moveActiveEditor", "[{}]"));
    try execute(host, arena.allocator(), "moveActiveEditor", "[{\"to\":\"right\",\"value\":2}]");
    try std.testing.expectEqual(@as(usize, 2), source.group.model.indexOf(.{ .input = input }).?);
    try execute(host, arena.allocator(), "moveActiveEditor", "[{\"to\":\"center\"}]");
    try std.testing.expectEqual(@as(usize, 1), source.group.model.indexOf(.{ .input = input }).?);
    const other = source.group.model.getEditorByIndex(2).?;
    try source.group.model.setSelection(input, &.{other});
    try execute(host, arena.allocator(), "moveActiveEditor", "[{\"to\":\"right\",\"by\":\"group\"}]");
    try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
    try std.testing.expectEqual(@as(usize, 2), source.group.model.count());
    const target = wb.activePane().?;
    try std.testing.expect(target != source);
    try std.testing.expectEqual(@as(usize, 2), target.group.model.count());
    try std.testing.expect(target.group.model.activeEditor() == input);
    try std.testing.expect(target.group.model.indexOf(.{ .input = other }) != null);
}

fn findQuickPart(node: *ui.Node, part: []const u8, index_value: ?usize) ?*ui.Node {
    if (node.getAttribute("data-part")) |value| {
        if (std.mem.eql(u8, value, part)) {
            if (index_value) |wanted| {
                const raw = node.getAttribute("data-action-index") orelse node.getAttribute("data-button-index");
                if (raw) |text| {
                    if ((std.fmt.parseInt(usize, text, 10) catch return null) == wanted) return node;
                }
            } else return node;
        }
    }
    var child = node.firstChild();
    while (child) |current| : (child = current.nextSibling()) {
        if (findQuickPart(current, part, index_value)) |found| return found;
    }
    return null;
}

fn clickQuickPart(workbench: *Workbench, out: *std.Io.Writer.Allocating, quick: anytype, part: []const u8, index_value: ?usize) !ui.MouseEvent {
    try renderFrame(workbench, &out.writer);
    out.clearRetainingCapacity();
    const root = quick.widget.controller.container.?;
    const node = findQuickPart(root, part, index_value) orelse return error.MissingQuickPart;
    const rect = node.boundingRect();
    // Mouse coordinates are cells: a one-cell-high box's top row is its cell,
    // and a 3-cell action's middle cell is x + 1.
    return .{
        .kind = .down,
        .button = .left,
        .x = ui.cell.snap(rect.floatX() + (rect.floatW() - 1) / 2),
        .y = rect.y.snap(),
    };
}

test "Workbench: quick access row buttons open to the side, configure shortcuts and remove history" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try seedFile(allocator, io, &tmp, "CPU.hs", "");
    defer allocator.free(file);
    const bindings = try seedFile(allocator, io, &tmp, "keybindings.json",
        \\[{"key":"ctrl+alt+b","command":"workbench.action.splitEditor"}]
    );
    defer allocator.free(bindings);
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 90, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setKeybindingsPaths(&.{bindings});
    try workbench.openPath(file);
    const quick = workbench.quick_access;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try quick.showFilePicker();
    var open_click = try clickQuickPart(workbench, &out, quick, "action", 0);
    workbench.ui_window.document().dispatchMouse(workbench.ui_window.document().root.?, &open_click);
    try std.testing.expect(open_click.default_prevented);
    try std.testing.expect(!quick.isOpen());
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    try std.testing.expectEqualStrings("CPU.hs", workbench.activeTab().?.input.getName());

    try quick.showFilePicker();
    var remove_click = try clickQuickPart(workbench, &out, quick, "action", 1);
    workbench.ui_window.document().dispatchMouse(workbench.ui_window.document().root.?, &remove_click);
    try std.testing.expect(remove_click.default_prevented);
    try std.testing.expect(quick.isOpen());
    try std.testing.expectEqual(@as(usize, 0), workbench.history.getHistory().len);
    try std.testing.expectEqual(@as(usize, 0), quick.controller.pickerRef().rows.items.len);

    const command = "workbench.action.splitEditor";
    try (try quick.commandsProvider()).base.history.push(command);
    try quick.showCommandPicker();
    const picker = quick.controller.pickerRef();
    try picker.setValue(">" ++ command);
    var configure_click = try clickQuickPart(workbench, &out, quick, "action", 1);
    try renderFrame(workbench, &out.writer);
    const keys = picker.activeItem().?.keycaps;
    try std.testing.expectEqual(@as(usize, 3), keys.len);
    try std.testing.expectEqualStrings("Ctrl", keys[0]);
    try std.testing.expectEqualStrings("Alt", keys[1]);
    try std.testing.expectEqualStrings("B", keys[2]);
    workbench.ui_window.document().dispatchMouse(workbench.ui_window.document().root.?, &configure_click);
    try std.testing.expect(configure_click.default_prevented);
    try std.testing.expect(quick.isOpen());
    try std.testing.expectEqual(@as(?usize, null), (try quick.commandsProvider()).base.history.rank(command));
    try renderFrame(workbench, &out.writer);
    var tab_key = ui.KeyEvent{ .key = .tab };
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&tab_key);
    try std.testing.expect(tab_key.default_prevented);
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(enter.default_prevented);
    try std.testing.expect(!quick.isOpen());
    try std.testing.expectEqualStrings("keybindings.json", workbench.activeTab().?.input.getName());
    try std.testing.expectEqualStrings(command, workbench.activeTab().?.editor.getContribution(RegisteredFind).?.state.search_string);
}

test "Workbench: quick open renders and an outside click only closes it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(io, "outside.txt", .{});
    try file.writeStreamingAll(io, "outside");
    file.close(io);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setWorkspaceFolders(&.{root});

    var ctrl_p = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    _ = try workbench.ensureGlobalService();
    workbench.ui_window.document().dispatchEvent(&ctrl_p);
    try std.testing.expect(ctrl_p.default_prevented);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const frame = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(frame);
    try std.testing.expect(std.mem.indexOf(u8, frame, "Search files") != null);
    const caret = cursorCell(workbench) orelse return error.MissingInputCursor;
    const grid = workbench.ui_window.grid();
    try std.testing.expectEqual(@as(u32, 'S'), grid.cluster[grid.index(caret.col, caret.row)]);

    var click = ui.MouseEvent{ .kind = .down, .x = 0, .y = 9 };
    workbench.ui_window.document().dispatchMouse(workbench.ui_window.document().root.?, &click);
    try std.testing.expect(click.default_prevented);
    try std.testing.expect(!workbench.isQuickAccessOpen());
    try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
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
    try std.testing.expectEqual(Focus.sidebar, wb.focus);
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
            self.invalidated = self.bindings.current == null and self.bindings.editor_resolver == null;
        }
    };
    const bindings = &workbench.window_keybindings;
    _ = try bindings.getEditorResolver();
    try std.testing.expect(bindings.current != null);
    var observer = Observer{ .bindings = bindings };
    const listener = try bindings.on_did_update_keybindings.listenDisposable(&observer, Observer.changed);
    defer listener.dispose();
    workbench.user_keybindings.reloadSync();
    try std.testing.expectEqual(0, observer.updates);
    try std.testing.expect(bindings.current != null and bindings.editor_resolver != null);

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
    try std.testing.expect(workbench.window_keybindings.editor_resolver == null);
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
    try std.testing.expect(@import("../vs/base/browser/ui/viewBody.zig").ViewBody.dispatchKeyTo(body.firstChild() orelse body, &gamma_text));
    try std.testing.expect(wb.list_search_controller.listSearchActive());
    try std.testing.expectEqualStrings("gamma.txt", wb.explorer.view.?.selectedNode().?.name);

    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(dispatchWindowKey(wb, &escape));
    try std.testing.expect(!wb.list_search_controller.listSearchActive());
    try std.testing.expectEqualStrings("alpha.txt", wb.explorer.view.?.selectedNode().?.name);

    var delta_char = ui.KeyEvent{ .key = .{ .char = 'd' } };
    try std.testing.expect(dispatchWindowKey(wb, &delta_char));
    try std.testing.expect(wb.list_search_controller.listSearchActive());
    try std.testing.expectEqualStrings("delta.txt", wb.explorer.view.?.selectedNode().?.name);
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

test "Workbench: color theme settings load a registered theme palette" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var theme_file = try tmp.dir.createFile(io, "theme.json", .{});
    try theme_file.writeStreamingAll(io,
        \\{ "colors": { "editor.background": "#ffffff", "editor.foreground": "#101010", "statusBar.background": "#eeeeee" } }
    );
    theme_file.close(io);
    var settings_file = try tmp.dir.createFile(io, "settings.json", .{});
    try settings_file.writeStreamingAll(io,
        \\{ "workbench.colorTheme": "Test Theme", "workbench.iconTheme": null }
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
    try workbench.registerThemeSources(&.{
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
    workbench.applyThemeSettings();

    const service = workbench.theme_controller.theme_service.?;
    const theme = @import("../vs/platform/theme/common/themeService.zig");
    const api = try workbench.instantiation.invokeFunction(struct {
        fn resolve(accessor: @import("../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) !*theme.IThemeService {
            return accessor.get(theme.theme_service_id);
        }
    }.resolve, .{});
    try std.testing.expectEqual(@as(*anyopaque, service), api.context);
    try std.testing.expectEqual(&service.onDidColorThemeChange, api.on_did_color_theme_change);
    try std.testing.expectEqualStrings("Test Theme", service.getActiveThemeId());
    try std.testing.expect(service.getFileIconTheme().disabled);
    var changes: usize = 0;
    const listener = try service.onDidFileIconThemeChange.listen(&changes, struct {
        fn changed(data: file_icon.FileIconThemeData, count: *usize) !void {
            try std.testing.expect(!data.disabled);
            count.* += 1;
        }
    }.changed);
    defer service.onDidFileIconThemeChange.unlisten(listener);
    try workbench.setUserConfigurationValue("workbench.iconTheme", .{ .string = "vs-seti" });
    try std.testing.expect(!service.getFileIconTheme().disabled);
    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expectEqualStrings("light", service.getFileIconTheme().variant);
    const palette = workbench.theme_controller.theme_palette.?;
    try std.testing.expectEqual(@as(u8, 0xff), palette.background.r);
    try std.testing.expectEqual(@as(u8, 0x10), palette.foreground.g);
    const status = palette.color("statusBar.background", .{ 0, 0, 0 });
    try std.testing.expectEqual(@as(u8, 0xee), status.r);

    // The service applies customizations through the configuration event
    // without an explicit host reload or a frame.
    var colors: std.json.ObjectMap = .empty;
    defer colors.deinit(allocator);
    try colors.put(allocator, "editor.background", .{ .string = "#123456" });
    try workbench.setUserConfigurationValue("workbench.colorCustomizations", .{ .object = colors });
    try std.testing.expectEqual(@as(u8, 0x12), workbench.theme_controller.theme_palette.?.background.r);
    try workbench.setUserConfigurationValue("workbench.colorCustomizations", null);
    try std.testing.expectEqual(@as(u8, 0xff), workbench.theme_controller.theme_palette.?.background.r);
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
    try workbench.registerThemeSources(&.{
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
    workbench.applyThemeSettings();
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

const PickerThemeSetup = struct {
    root: []u8,
    settings_path: []u8,
    themes: [3]extensions_registry.Theme,

    fn deinit(self: *PickerThemeSetup, allocator: Allocator) void {
        allocator.free(self.root);
        allocator.free(self.settings_path);
    }
};

/// Writes the three picker fixture themes plus a settings file and returns the
/// absolute root, the settings path and the theme contributions.
fn seedPickerThemes(allocator: Allocator, io: Io, tmp: *std.testing.TmpDir, settings_text: []const u8) !PickerThemeSetup {
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = settings_text });
    try tmp.dir.writeFile(io, .{ .sub_path = "test-dark.json", .data = "{\"colors\":{\"editor.background\":\"#111111\",\"editor.foreground\":\"#dddddd\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "test-light.json", .data = "{\"colors\":{\"editor.background\":\"#ffffff\",\"editor.foreground\":\"#101010\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "test-hc.json", .data = "{\"colors\":{\"editor.background\":\"#000000\",\"editor.foreground\":\"#ffffff\"}}" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = try allocator.dupe(u8, buffer[0..root_len]);
    errdefer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
    errdefer allocator.free(settings_path);
    return .{
        .root = root,
        .settings_path = settings_path,
        .themes = .{
            .{ .root = root, .id = "Test Light", .settings_id = "Test Light", .label = "Test Light", .ui_theme = "vs", .path = "test-light.json" },
            .{ .root = root, .id = "Test Dark", .settings_id = "Test Dark", .label = "Test Dark", .ui_theme = "vs-dark", .path = "test-dark.json" },
            .{ .root = root, .id = "Test HC", .settings_id = "Test HC", .label = "Test HC", .ui_theme = "hc-black", .path = "test-hc.json" },
        },
    };
}

fn pickerItemIndex(picker: anytype, id: []const u8) ?usize {
    for (picker.items.items, 0..) |item, index| {
        if (item == .item and std.mem.eql(u8, item.item.id, id)) return index;
    }
    return null;
}

fn runThemePreviewDeadline(workbench: *Workbench, io: Io) void {
    const deadline = time_compat.milliTimestamp(io) + 1000;
    for (0..64) |_| {
        if (workbench.window_events.nextTimeout(deadline, 1) != 0) break;
        _ = workbench.window_events.dispatch(deadline);
    }
}

fn readSettingsFile(allocator: Allocator, io: Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
}

test "Workbench: color theme picker previews, restores and persists" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try seedPickerThemes(allocator, io, &tmp,
        \\{ "workbench.colorTheme": "Test Dark" }
    );
    defer fixture.deinit(allocator);

    const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 20, .{
        .initial_user_settings_paths = &.{fixture.settings_path},
    }, null);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.registerThemeSources(&fixture.themes);
    workbench.applyThemeSettings();
    try std.testing.expectEqual(@as(u8, 0x11), workbench.theme_controller.theme_palette.?.background.r);

    try workbench.commands.execute("workbench.action.selectTheme");
    try std.testing.expect(workbench.quick_access.isPickOpen());
    const picker = workbench.quick_access.inputService().pickerRef();
    try std.testing.expectEqualStrings("Test Dark", picker.activeItem().?.id);
    try std.testing.expect(pickerItemIndex(picker, "__install") != null);
    try std.testing.expect(pickerItemIndex(picker, "Test HC") != null);

    var down = ui.KeyEvent{ .key = .down };
    workbench.ui_window.document().dispatchEvent(&down);
    try std.testing.expectEqualStrings("Test HC", picker.activeItem().?.id);
    runThemePreviewDeadline(workbench, io);
    try std.testing.expectEqual(@as(u8, 0x00), workbench.theme_controller.theme_palette.?.background.r);
    {
        const settings = try readSettingsFile(allocator, io, fixture.settings_path);
        defer allocator.free(settings);
        try std.testing.expect(std.mem.indexOf(u8, settings, "Test Dark") != null);
        try std.testing.expect(std.mem.indexOf(u8, settings, "Test HC") == null);
    }

    var escape = ui.KeyEvent{ .key = .escape };
    workbench.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(!workbench.quick_access.isOpen());
    try std.testing.expectEqual(@as(u8, 0x11), workbench.theme_controller.theme_palette.?.background.r);

    try workbench.commands.execute("workbench.action.selectTheme");
    workbench.ui_window.document().dispatchEvent(&down);
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.quick_access.isOpen());
    try std.testing.expectEqual(@as(u8, 0x00), workbench.theme_controller.theme_palette.?.background.r);
    const accepted = try readSettingsFile(allocator, io, fixture.settings_path);
    defer allocator.free(accepted);
    try std.testing.expect(std.mem.indexOf(u8, accepted, "Test HC") != null);
}

test "Workbench: color theme picker writes the preferred setting when detection is enabled" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try seedPickerThemes(allocator, io, &tmp,
        \\{ "window.autoDetectColorScheme": true, "workbench.preferredDarkColorTheme": "Test Dark" }
    );
    defer fixture.deinit(allocator);

    const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 20, .{
        .initial_user_settings_paths = &.{fixture.settings_path},
    }, null);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.registerThemeSources(&fixture.themes);
    workbench.applyThemeSettings();
    try std.testing.expectEqualStrings("Test Dark", workbench.theme_controller.theme_service.?.getActiveThemeId());

    try workbench.commands.execute("workbench.action.selectTheme");
    const picker = workbench.quick_access.inputService().pickerRef();
    try std.testing.expectEqualStrings("Select Color Theme for System Dark Mode", picker.placeholder);
    try std.testing.expectEqualStrings("Test Dark", picker.activeItem().?.id);

    var down = ui.KeyEvent{ .key = .down };
    workbench.ui_window.document().dispatchEvent(&down);
    try std.testing.expectEqualStrings("Test Light", picker.activeItem().?.id);
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.quick_access.isOpen());
    try std.testing.expectEqualStrings("Test Light", workbench.theme_controller.theme_service.?.getActiveThemeId());
    const settings = try readSettingsFile(allocator, io, fixture.settings_path);
    defer allocator.free(settings);
    try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.preferredDarkColorTheme") != null);
    try std.testing.expect(std.mem.indexOf(u8, settings, "Test Light") != null);
    try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.colorTheme") == null);
}

test "Workbench: file icon theme picker previews, persists and None writes null" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "icons-ext");
    try tmp.dir.writeFile(io, .{ .sub_path = "icons-ext/package.json", .data =
        \\{
        \\  "name": "icons",
        \\  "version": "1.0.0",
        \\  "publisher": "example",
        \\  "engines": { "vscode": "*" },
        \\  "contributes": {
        \\    "iconThemes": [
        \\      { "id": "alpha-icons", "label": "Alpha Icons", "path": "./alpha.json" },
        \\      { "id": "beta-icons", "label": "Beta Icons", "path": "./beta.json" }
        \\    ]
        \\  }
        \\}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "icons-ext/alpha.json", .data =
        \\{
        \\  "iconDefinitions": { "javascript": { "fontCharacter": "\\E60C" } },
        \\  "fileExtensions": { "txt": "javascript" }
        \\}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "icons-ext/beta.json", .data =
        \\{
        \\  "iconDefinitions": { "python": { "fontCharacter": "\\E606" } },
        \\  "fileExtensions": { "txt": "python" }
        \\}
    });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const extension_root = try std.fmt.allocPrint(allocator, "{s}/icons-ext", .{buffer[0..root_len]});
    defer allocator.free(extension_root);
    const settings_path = try seedFile(allocator, io, &tmp, "icon-settings.json", "{\"workbench.iconTheme\":\"alpha-icons\"}");
    defer allocator.free(settings_path);

    var registry = try extensions_registry.scan(allocator, io, &.{extension_root});
    defer registry.deinit();

    const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 90, 20, .{
        .initial_user_settings_paths = &.{settings_path},
    }, null);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.setDeclarativeExtensions(&registry);
    workbench.applyThemeSettings();
    const service = workbench.theme_controller.theme_service.?;
    try std.testing.expectEqualStrings("alpha-icons", service.getFileIconTheme().settings_id.?);
    const alpha_glyph = service.getFileIconTheme().forFile("a.txt", "plaintext").?.glyph;
    try std.testing.expectEqual(@as(u21, 0xE60C), alpha_glyph);

    try workbench.commands.execute("workbench.action.selectIconTheme");
    try std.testing.expect(workbench.quick_access.isPickOpen());
    const picker = workbench.quick_access.inputService().pickerRef();
    try std.testing.expectEqualStrings("alpha-icons", picker.activeItem().?.id);
    try std.testing.expect(pickerItemIndex(picker, "__none") != null);

    var down = ui.KeyEvent{ .key = .down };
    workbench.ui_window.document().dispatchEvent(&down);
    try std.testing.expectEqualStrings("beta-icons", picker.activeItem().?.id);
    runThemePreviewDeadline(workbench, io);
    try std.testing.expectEqualStrings("beta-icons", service.getFileIconTheme().settings_id.?);
    try std.testing.expectEqual(@as(u21, 0xE606), service.getFileIconTheme().forFile("a.txt", "plaintext").?.glyph);
    {
        const settings = try readSettingsFile(allocator, io, settings_path);
        defer allocator.free(settings);
        try std.testing.expect(std.mem.indexOf(u8, settings, "alpha-icons") != null);
    }

    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.quick_access.isOpen());
    {
        const settings = try readSettingsFile(allocator, io, settings_path);
        defer allocator.free(settings);
        try std.testing.expect(std.mem.indexOf(u8, settings, "beta-icons") != null);
    }

    // Selecting "None" persists an explicit JSON null, which disables icons.
    try workbench.commands.execute("workbench.action.selectIconTheme");
    const reopened = workbench.quick_access.inputService().pickerRef();
    const none_index = pickerItemIndex(reopened, "__none") orelse return error.TestUnexpectedResult;
    reopened.setActiveIndex(none_index);
    runThemePreviewDeadline(workbench, io);
    try std.testing.expect(service.getFileIconTheme().disabled);
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(service.getFileIconTheme().disabled);
    const settings = try readSettingsFile(allocator, io, settings_path);
    defer allocator.free(settings);
    try std.testing.expect(std.mem.indexOf(u8, settings, "\"workbench.iconTheme\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, settings, "null") != null);
}

test "Workbench: product icon theme picker offers and persists Default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings_path = try seedFile(allocator, io, &tmp, "product-settings.json", "{}");
    defer allocator.free(settings_path);

    const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 90, 20, .{
        .initial_user_settings_paths = &.{settings_path},
    }, null);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.applyThemeSettings();

    try workbench.commands.execute("workbench.action.selectProductIconTheme");
    const picker = workbench.quick_access.inputService().pickerRef();
    try std.testing.expectEqualStrings("__default", picker.activeItem().?.id);
    try std.testing.expect(pickerItemIndex(picker, "__install") != null);
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.quick_access.isOpen());
    const settings = try readSettingsFile(allocator, io, settings_path);
    defer allocator.free(settings);
    try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.productIconTheme") != null);
    try std.testing.expect(std.mem.indexOf(u8, settings, "Default") != null);
}

test "Workbench: toggle light/dark themes follows the preferred setting" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try seedPickerThemes(allocator, io, &tmp,
        \\{ "workbench.colorTheme": "Test Dark", "workbench.preferredLightColorTheme": "Test Light" }
    );
    defer fixture.deinit(allocator);

    const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 20, .{
        .initial_user_settings_paths = &.{fixture.settings_path},
    }, null);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.registerThemeSources(&fixture.themes);
    workbench.applyThemeSettings();

    try workbench.commands.execute("workbench.action.toggleLightDarkThemes");
    try std.testing.expectEqualStrings("Test Light", workbench.theme_controller.theme_service.?.getActiveThemeId());
    {
        const settings = try readSettingsFile(allocator, io, fixture.settings_path);
        defer allocator.free(settings);
        try std.testing.expect(std.mem.indexOf(u8, settings, "Test Light") != null);
    }

    // With system color mode detection the command explains instead of toggling.
    try workbench.setUserConfigurationValue("window.autoDetectColorScheme", .{ .bool = true });
    const active_before = try allocator.dupe(u8, workbench.theme_controller.theme_service.?.getActiveThemeId());
    defer allocator.free(active_before);
    const notifications_before = workbench.notification_service.model.notifications.items.len;
    try workbench.commands.execute("workbench.action.toggleLightDarkThemes");
    try std.testing.expectEqual(notifications_before + 1, workbench.notification_service.model.notifications.items.len);
    try std.testing.expectEqualStrings(active_before, workbench.theme_controller.theme_service.?.getActiveThemeId());
}

test "Workbench: try new default themes previews and persists defaults" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try seedPickerThemes(allocator, io, &tmp,
        \\{ "workbench.colorTheme": "Dark 2026" }
    );
    defer fixture.deinit(allocator);
    const default_themes = [_]extensions_registry.Theme{
        .{ .root = fixture.root, .id = "Dark 2026", .settings_id = "Dark 2026", .label = "Dark 2026", .ui_theme = "vs-dark", .path = "test-dark.json" },
        .{ .root = fixture.root, .id = "Light 2026", .settings_id = "Light 2026", .label = "Light 2026", .ui_theme = "vs", .path = "test-light.json" },
    };

    const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 20, .{
        .initial_user_settings_paths = &.{fixture.settings_path},
    }, null);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.registerThemeSources(&default_themes);
    workbench.applyThemeSettings();
    try std.testing.expectEqualStrings("Dark 2026", workbench.theme_controller.theme_service.?.getActiveThemeId());

    try workbench.commands.execute("workbench.action.tryNewDefaultThemes");
    try std.testing.expect(workbench.quick_access.isPickOpen());
    const picker = workbench.quick_access.inputService().pickerRef();
    try std.testing.expectEqual(@as(usize, 2), picker.items.items.len);
    try std.testing.expectEqualStrings("Dark 2026", picker.activeItem().?.id);

    var down = ui.KeyEvent{ .key = .down };
    workbench.ui_window.document().dispatchEvent(&down);
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.quick_access.isOpen());
    try std.testing.expectEqualStrings("Light 2026", workbench.theme_controller.theme_service.?.getActiveThemeId());
    const settings = try readSettingsFile(allocator, io, fixture.settings_path);
    defer allocator.free(settings);
    try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.preferredLightColorTheme") != null);
    try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.preferredDarkColorTheme") != null);
}

test "Workbench: Preferences JSON commands create and open the TUI layer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/config/settings.json", .{buffer[0..root_len]});
    defer allocator.free(settings_path);
    const keybindings_path = try std.fmt.allocPrint(allocator, "{s}/config/keybindings.json", .{buffer[0..root_len]});
    defer allocator.free(keybindings_path);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const profile_settings = try seedFile(allocator, io, &tmp, "profile-settings.json", "{\"editor.tabSize\":2}");
    defer allocator.free(profile_settings);
    const profile_keybindings = try seedFile(allocator, io, &tmp, "profile-keybindings.json", "[]");
    defer allocator.free(profile_keybindings);
    try workbench.setUserSettingsPaths(&.{ profile_settings, settings_path });
    try workbench.setKeybindingsPaths(&.{ profile_keybindings, keybindings_path });

    try workbench.commands.execute("workbench.action.openSettingsJson");
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expectEqualStrings("settings.json", workbench.activeTab().?.input.getName());
    var settings_content = try workbench.activeTab().?.editor.model.getValue(.TextDefined, false);
    defer settings_content.deinit();
    try std.testing.expectEqualStrings("{\n}\n", settings_content.items);

    try workbench.commands.execute("workbench.action.openGlobalKeybindingsFile");
    try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
    try std.testing.expectEqualStrings("keybindings.json", workbench.activeTab().?.input.getName());
    var keybindings_content = try workbench.activeTab().?.editor.model.getValue(.TextDefined, false);
    defer keybindings_content.deinit();
    try std.testing.expectEqualStrings("[\n]\n", keybindings_content.items);
    const profile_contents = try workbench.text_file_service.read(profile_settings, allocator);
    defer allocator.free(profile_contents);
    try std.testing.expectEqualStrings("{\"editor.tabSize\":2}", profile_contents);
    // Opening the same editable resource must preserve existing contents.
    try workbench.commands.execute("workbench.action.openSettingsJson");
    try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
    try std.testing.expectEqualStrings("settings.json", workbench.activeTab().?.input.getName());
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

test "Workbench: openDefaultKeybindingsFile shows the generated defaults" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const window = try TestWindow.init(allocator, io, &.{}, 110, 24);
    defer window.deinit();
    const wb = window.workbench;

    try wb.commands.execute("workbench.action.openDefaultKeybindingsFile");
    const tab = wb.activeTab() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("keybindings.json", tab.input.getName());
    try std.testing.expectEqualStrings("Default Keybindings", tab.input.getDescription(.SHORT) orelse "");
    try std.testing.expect(tab.input.isReadonly());

    var content = try tab.editor.model.getValue(.TextDefined, false);
    defer content.deinit();
    const text = content.items;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"editor.action.clipboardCopyAction\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"key\": \"ctrl+c\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"editor.action.selectAll\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"editor.action.commentLine\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"workbench.action.files.save\"") != null);
    // The read-only view mirrors upstream's resource-backed editor: it has no
    // dirty state and no save path.
    try std.testing.expect(!tab.input.isDirty());

    // Re-running the command focuses the same virtual resource instead of
    // registering a second model for it.
    const tabs_before = wb.tabCount();
    try wb.commands.execute("workbench.action.openDefaultKeybindingsFile");
    try std.testing.expectEqual(tabs_before, wb.tabCount());
}

test "Workbench: openDefaultSettings shows the read-only defaults" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings_path = try seedFile(allocator, io, &tmp, "config/settings.json", "{}\n");
    defer allocator.free(settings_path);
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 110, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});
    try workbench.commands.execute("workbench.action.openDefaultSettings");
    const pane = @import("../vs/workbench/contrib/preferences/browser/settingsEditor2.zig").fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;
    try std.testing.expect(pane.show_defaults);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Default Settings (read-only)") != null);
    // The expanded editor option catalog no longer fits in the first viewport.
    const defaults = pane.defaults_text.?;
    try std.testing.expect(std.mem.indexOf(u8, defaults, "\"editor.tabSize\": 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, defaults, "\"editor.guides.bracketPairs\": false") != null);
    const found = for (0..std.mem.count(u8, defaults, "\n")) |_| {
        const visible = try frameText(allocator, workbench.ui_window.grid());
        defer allocator.free(visible);
        if (std.mem.indexOf(u8, visible, "editor.tabSize") != null) break true;
        try std.testing.expect(try pane.handleKey(&.{ .key = .page_down }));
        out.clearRetainingCapacity();
        try renderFrame(workbench, &out.writer);
    } else false;
    try std.testing.expect(found);

    var key = ui.KeyEvent{ .key = .escape };
    _ = try pane.handleKey(&key);
    try std.testing.expect(!pane.show_defaults);
    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Text Editor") != null);
}

test "Workbench: activity bar gear opens the manage menu" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 18);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);

    const rect = workbench.geometry().activityRect();
    // The gear leaves one blank cell below it at the bottom of the rail.
    const gear_y = rect.y.snap() + rect.h.snap() - 2;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const gear_row = try workbench.ui_window.grid().rowText(allocator, gear_y);
    defer allocator.free(gear_row);
    try std.testing.expect(std.mem.indexOf(u8, gear_row, "⚙") != null);
    const gap_row = try workbench.ui_window.grid().rowText(allocator, gear_y + 1);
    defer allocator.free(gap_row);
    try std.testing.expect(std.mem.indexOf(u8, gap_row, "⚙") == null);

    const click = ui.MouseEvent{ .kind = .down, .x = 1, .y = gear_y };
    try dispatchWindowPointer(workbench, click);
    const popup = workbench.context_menu_service.current.?.popup.?;
    // The rail menu opens beside the gear row like upstream's right-aligned
    // activity action instead of covering the rail.
    const anchor = popup.options.anchor.?;
    try std.testing.expectEqual(rect.x.snap(), anchor.x);
    try std.testing.expectEqual(gear_y, anchor.y);
    try std.testing.expectEqual(rect.w.snap(), anchor.width);
    try std.testing.expectEqual(@as(usize, 1), anchor.height);
    try std.testing.expectEqual(ui.contextmenu.AnchorAxisAlignment.horizontal, popup.options.anchor_axis);
    try std.testing.expectEqual(ui.contextmenu.AnchorAlignment.right, popup.options.anchor_alignment);
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(rect.x.snap() + rect.w.snap(), popup.levels.items[0].rect.x);
    try chooseContextMenuItem(workbench, "Settings");
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(@import("../vs/workbench/contrib/preferences/browser/settingsEditor2.zig").fromTab(workbench.activeTab().?) != null);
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
        \\  { "key": "ctrl+alt+u", "command": "no.such.command" },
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

    // Unknown commands are filtered so they cannot swallow typing.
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

test "Find reads language options before paint and observes settings changes immediately" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "file.json", "{}");
    defer allocator.free(path);
    const settings = try seedFile(allocator, io, &tmp, "settings.json",
        \\{
        \\    "[json]": { "editor.find.cursorMoveOnType": false, "editor.find.history": "never" },
        \\    "editor.find.seedSearchStringFromSelection": false,
        \\    "editor.find.autoFindInSelection": true
        \\}
    );
    defer allocator.free(settings);
    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings});
    const find = workbench.activeTab().?.editor.getContribution(RegisteredFind).?;
    try std.testing.expect(!find.model.cursor_move_on_type);
    try std.testing.expect(!find.widget().history_enabled);
    try std.testing.expectEqual(.never, find.seed_search_string_from_selection);
    try std.testing.expectEqual(.always, find.auto_find_in_selection);

    try workbench.setUserConfigurationValue("editor.find.loop", .{ .bool = false });
    try std.testing.expect(!find.state.loop);
    try workbench.setUserConfigurationValue("editor.find.loop", null);
    try std.testing.expect(find.state.loop);
}

test "Workbench: editor settings apply to open editors and reload" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "settings_editor.txt", "alpha beta\nbeta\n");
    defer allocator.free(path);
    var settings_file = try tmp.dir.createFile(io, "editor-settings.json", .{});
    try settings_file.writeStreamingAll(io, "{\"editor.lineNumbers\":\"relative\",\"editor.renderWhitespace\":\"all\",\"editor.matchBrackets\":\"never\"}");
    settings_file.close(io);

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/editor-settings.json", .{buffer[0..root_len]});
    defer allocator.free(settings_path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});

    const tab = workbench.activeTab().?;
    try std.testing.expectEqual(
        editor_options.RenderLineNumbersType.Relative,
        tab.view.terminal_view_host.options.get(.lineNumbers).render_type,
    );
    try std.testing.expectEqual(
        editor_options.RenderWhitespace.all,
        tab.view.terminal_view_host.options.get(.renderWhitespace),
    );
    try std.testing.expectEqual(
        editor_options.MatchBrackets.never,
        tab.view.terminal_view_host.options.get(.matchBrackets),
    );
    try std.testing.expectEqual(editor_options.MatchBrackets.never, tab.editor.contribution_options.get(.matchBrackets));

    // The settings change must reach the view-line options, not just the
    // computed-options store: the open editor renders middle dots for spaces.
    var rendered: std.Io.Writer.Allocating = .init(allocator);
    defer rendered.deinit();
    try renderFrame(workbench, &rendered.writer);
    const frame = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(frame);
    try std.testing.expect(std.mem.indexOf(u8, frame, "\u{00B7}") != null);

    // Editing the file and re-applying the layer updates the open editor.
    var reloaded_settings = try tmp.dir.createFile(io, "editor-settings.json", .{ .truncate = true });
    try reloaded_settings.writeStreamingAll(io, "{\"editor.lineNumbers\":\"off\"}");
    reloaded_settings.close(io);
    try workbench.setUserSettingsPaths(&.{settings_path});
    try std.testing.expectEqual(
        editor_options.RenderLineNumbersType.Off,
        tab.view.terminal_view_host.options.get(.lineNumbers).render_type,
    );
}

test "Workbench: status bar context menu hides an entry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "status_menu.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const model = &workbench.statusbar.main_part.model;
    const entry = if (model.findEntry("status.editor.mode")) |found| found else &model.entries()[0];
    const id = entry.id;
    try workbench.statusbar.main_part.showContextMenu(entry.handle, workbench.context_menu_api, .{ .x = 4, .y = 11, .opening_press = true }, .{ .layout_service = workbench.layout_api, .configuration_service = workbench.configuration_api });
    try std.testing.expect(!workbench.isQuickAccessOpen());
    try std.testing.expect(workbench.context_menu_service.current != null);
    for (workbench.context_menu_service.current.?.popup.?.items) |item| {
        if (item.type == .checkbox) try std.testing.expect(item.label.len > 0);
    }
    try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .end }));
    try std.testing.expect(std.mem.startsWith(u8, workbench.context_menu_service.current.?.popup.?.focusedItem().?.label, "Hide"));

    var enter = ui.KeyEvent{ .key = .enter };
    _ = workbench.context_menu_service.handleKey(&enter);
    try std.testing.expect(model.isHidden(id));
}

test "Workbench: status bar spans the window and shows editor state" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "status.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 120, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    try std.testing.expect(workbench.geometry().statusBarVisible());
    try std.testing.expectEqual(@as(usize, 9), ui.cell.snap(workbench.geometry().statusBarRect().y));

    const pane = workbench.part.group_views.items[0];
    try std.testing.expectEqual(@as(usize, 9), pane.rect.h.snap());
    try std.testing.expectEqual(@as(usize, 7), workbench.activeTab().?.editor.screen_height);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const status = try workbench.ui_window.grid().rowText(allocator, 9);
    defer allocator.free(status);
    // The status bar mirrors VS Code: no quit hint is rendered.
    try std.testing.expect(std.mem.indexOf(u8, status, "Alt-Q") == null);
    try std.testing.expect(std.mem.indexOf(u8, status, "status.txt") == null);
    try std.testing.expect(std.mem.indexOf(u8, status, "Ln 1, Col 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "Spaces: 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "LF") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "UTF-8") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "Plain Text") != null);

    // Active editor subscriptions update the status before the next frame,
    // without a workbench status refresh.
    try workbench.activeTab().?.editor.setCursorPosition(Position.init(1, 3));
    workbench.activeTab().?.editor.setEncoding("utf8_with_bom");
    try renderFrame(workbench, &out.writer);
    const updated_status = try workbench.ui_window.grid().rowText(allocator, 9);
    defer allocator.free(updated_status);
    try std.testing.expect(std.mem.indexOf(u8, updated_status, "Ln 1, Col 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated_status, "UTF-8 with BOM") != null);

    workbench.focusStatusBar();
    try std.testing.expectEqual(Focus.statusbar, workbench.focus);
    try std.testing.expect(workbench.statusbar.main_part.focusedHandle() != null);
    try std.testing.expect(workbench.ui_window.document().text_cursor == null);
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(cursorCell(workbench) == null);

    _ = try workbench.ensureGlobalService();
    var right = ui.KeyEvent{ .key = .right };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &right, null));
    try std.testing.expect(right.default_prevented);
    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
    try std.testing.expect(workbench.statusbar.main_part.focusedHandle() == null);
    try std.testing.expect(workbench.statusbar.main_part.element == workbench.ui_window.document().focusedElement());

    var unbound = ui.KeyEvent{ .key = .{ .char = 'x' } };
    const status_target = workbench.statusbar.main_part.element;
    workbench.ui_window.document().dispatchEvent(&unbound);
    try std.testing.expectEqual(status_target, unbound.target);
    try std.testing.expect(!unbound.default_prevented);
    escape = .{ .key = .escape };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
    try std.testing.expectEqual(Focus.editor, workbench.focus);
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
    const global = try wb.ensureGlobalService();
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

    _ = try workbench.ensureGlobalService();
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

test "Workbench: clicking a status entry focuses it and runs its command" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "click.txt", "x");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 8);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const State = struct {
        hits: usize = 0,
        fn run(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.hits += 1;
        }
    };
    var state = State{};
    try workbench.commands.registerCommand(.{ .id = "test.statusbar.command", .context = &state, .run = State.run }, .{ .id = "test.statusbar.command", .title = "Status Command" }, .{});
    const accessor = try workbench.statusbar.addEntry(.{
        .name = "Status command",
        .text = "CMD",
        .command = .{ .id = "test.statusbar.command" },
    }, "test.statusbar.command", .right, .{ .number = 50 });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const y = ui.cell.snap(workbench.geometry().statusBarRect().y);
    var hit_x: ?usize = null;
    var x: usize = 0;
    while (x < 100) : (x += 1) {
        const hit = workbench.statusbar.main_part.hitAt(x, y) catch null;
        if (hit) |value| {
            switch (value) {
                .entry => |handle| if (handle == accessor.handle) {
                    hit_x = x;
                    break;
                },
                .part => {},
            }
        }
    }
    const click_x = hit_x orelse return error.StatusEntryNotFound;
    var move = ui.MouseEvent{ .kind = .move, .x = click_x, .y = y };
    _ = try workbench.ui_window.dispatchMouseAt(&move);
    try std.testing.expectEqual(accessor.handle, workbench.statusbar.main_part.hovered.?);
    try renderFrame(workbench, &out.writer);
    _ = dispatchWindowKey(workbench, &.{ .key = .left });
    try std.testing.expect(workbench.statusbar.main_part.hovered == null);
    _ = try workbench.ui_window.dispatchMouseAt(&move);
    try std.testing.expectEqual(accessor.handle, workbench.statusbar.main_part.hovered.?);
    move.y -|= 1;
    _ = try workbench.ui_window.dispatchMouseAt(&move);
    try std.testing.expect(workbench.statusbar.main_part.hovered == null);

    var click = ui.MouseEvent{ .kind = .down, .x = click_x, .y = y, .button = .left };
    _ = try workbench.ui_window.dispatchMouseAt(&click);
    try std.testing.expectEqual(@as(usize, 0), state.hits);
    try renderFrame(workbench, &out.writer);
    click.kind = .up;
    _ = try workbench.ui_window.dispatchMouseAt(&click);
    try std.testing.expectEqual(@as(usize, 1), state.hits);
    var enter = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &enter, null));
    var space = ui.KeyEvent{ .key = .{ .char = ' ' } };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &space, null));
    try std.testing.expectEqual(@as(usize, 3), state.hits);
    try std.testing.expectEqual(Focus.statusbar, workbench.focus);
    try std.testing.expectEqual(accessor.handle, workbench.statusbar.main_part.focusedHandle().?);
}

test "Workbench: status values open the matching pickers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "pick.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 120, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.indentation"));
    try std.testing.expect(workbench.quick_access.isPickOpen());
    try std.testing.expectEqualStrings("Indent Using Spaces", workbench.quick_access.inputService().pickerRef().activeItem().?.label);
    var escape = ui.KeyEvent{ .key = .escape };
    workbench.ui_window.document().dispatchEvent(&escape);

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.encoding"));
    try std.testing.expect(workbench.quick_access.isPickOpen());
    try std.testing.expectEqualStrings("UTF-8", workbench.quick_access.inputService().pickerRef().activeItem().?.label);
    workbench.ui_window.document().dispatchEvent(&escape);

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.eol"));
    try std.testing.expect(workbench.quick_access.isPickOpen());
    try std.testing.expectEqualStrings("LF", workbench.quick_access.inputService().pickerRef().activeItem().?.label);
    workbench.ui_window.document().dispatchEvent(&escape);

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.mode"));
    try std.testing.expect(workbench.quick_access.isPickOpen());
    workbench.ui_window.document().dispatchEvent(&escape);

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.selection"));
    try std.testing.expect(workbench.quick_access.isPickOpen());
    try std.testing.expectEqual(@as(usize, 0), workbench.quick_access.inputService().pickerRef().items.items.len);
    workbench.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(!workbench.quick_access.isOpen());
}

test "Workbench: EOL and language pickers update the editor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "pick-actions.txt", "alpha\nbeta\ngamma");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 120, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.encoding"));
    var down = ui.KeyEvent{ .key = .down };
    workbench.ui_window.document().dispatchEvent(&down);
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expectEqualStrings(
        "utf8_with_bom",
        workbench.activeTab().?.editor.getEncoding(),
    );
    try std.testing.expectEqualStrings(
        "UTF-8 with BOM",
        workbench.statusbar.main_part.model.findEntry("status.editor.encoding").?.item.text(),
    );

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.eol"));
    workbench.ui_window.document().dispatchEvent(&down);
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.quick_access.isOpen());
    try std.testing.expectEqual(EOL.CRLF, workbench.activeTab().?.editor.model.getEOL());
    try std.testing.expectEqualStrings(
        "CRLF",
        workbench.statusbar.main_part.model.findEntry("status.editor.eol").?.item.text(),
    );

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.mode"));
    for ("zig") |ch| {
        var typed = ui.KeyEvent{ .key = .{ .char = ch } };
        workbench.ui_window.document().dispatchEvent(&typed);
    }
    try std.testing.expectEqualStrings("zig", workbench.quick_access.inputService().pickerRef().activeItem().?.id);
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expectEqualStrings("zig", workbench.activeTab().?.editor.languageId());
    try std.testing.expectEqualStrings(
        "Zig",
        workbench.statusbar.main_part.model.findEntry("status.editor.mode").?.item.text(),
    );

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.selection"));
    for ("2:3") |ch| {
        var typed = ui.KeyEvent{ .key = .{ .char = ch } };
        workbench.ui_window.document().dispatchEvent(&typed);
    }
    workbench.ui_window.document().dispatchEvent(&enter);
    const selections = try workbench.activeTab().?.editor.getSelections();
    defer allocator.free(selections);
    try std.testing.expectEqual(@as(usize, 2), selections[0].startLineNumber);
    try std.testing.expectEqual(@as(usize, 3), selections[0].startColumn);

    try std.testing.expect(try clickStatusEntry(workbench, "status.editor.indentation"));
    workbench.ui_window.document().dispatchEvent(&down);
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!workbench.activeTab().?.editor.model.getOptions().insertSpaces);
    try std.testing.expectEqualStrings(
        "Tab Size: 4",
        workbench.statusbar.main_part.model.findEntry("status.editor.indentation").?.item.text(),
    );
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
    _ = try window.workbench.ensureGlobalService();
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
    _ = try workbench.ensureGlobalService();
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

test "Workbench: files.associations change the opened editor language" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var settings_file = try tmp.dir.createFile(io, "settings.json", .{});
    try settings_file.writeStreamingAll(io, "{\"files.associations\":{\"*.custom\":\"zig\"}}");
    settings_file.close(io);
    var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const settings_dir_len = try tmp.dir.realPath(io, &settings_buffer);
    const settings_path = try std.fs.path.join(allocator, &.{ settings_buffer[0..settings_dir_len], "settings.json" });
    defer allocator.free(settings_path);

    const path = try seedFile(allocator, io, &tmp, "sample.custom", "body");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});
    try workbench.openPath(path);

    try std.testing.expectEqualStrings("zig", workbench.activeTab().?.editor.languageId());
    // Removing the key reclassifies the already-open editor immediately,
    // before a key press, frame or filesystem watcher notification.
    try workbench.setUserConfigurationValue("files.associations", null);
    try std.testing.expectEqualStrings("plaintext", workbench.activeTab().?.editor.languageId());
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

test "Workbench: standalone file watches follow tab and workspace changes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "first" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "second" });
    const first = try tmp.dir.realPathFileAlloc(io, "first.txt", a);
    defer a.free(first);
    const second = try tmp.dir.realPathFileAlloc(io, "second.txt", a);
    defer a.free(second);

    const window = try TestWindow.init(a, io, &.{first}, 40, 9);
    defer window.deinit();
    const wb = window.workbench;
    const Watch = struct {
        fn has(workbench: *Workbench, path: []const u8) bool {
            for (workbench.disk_resource_provider.watches.items) |entry| {
                const request = entry.owned.requests[0];
                if (!request.recursive and std.mem.eql(u8, request.path, path)) return true;
            }
            return false;
        }
    };
    try std.testing.expect(Watch.has(wb, first));
    try wb.openPath(second);
    try std.testing.expect(!Watch.has(wb, first));
    try std.testing.expect(Watch.has(wb, second));
    try wb.setWorkspaceFolders(&.{std.fs.path.dirname(second).?});
    try std.testing.expect(!Watch.has(wb, second));
    try wb.setWorkspaceFolders(&.{});
    try std.testing.expect(Watch.has(wb, second));
    _ = try wb.closeActive();
    try std.testing.expect(!Watch.has(wb, second));
}

test "Workbench: AfterRestored watcher reloads a clean editor" {
    try expectWatcherReload(.workspace);
}

test "Workbench: standalone file watcher reloads a clean editor" {
    try expectWatcherReload(.standalone);
}

test "Workbench: standalone file changes before native watch registration" {
    try expectWatcherReload(.standalone_before_ready);
}

fn expectWatcherReload(scenario: enum { workspace, standalone, standalone_before_ready }) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "watched.txt", "before");
    defer allocator.free(path);
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const tab = workbench.activeTab().?;

    if (scenario == .workspace) try workbench.setWorkspaceFolders(&.{root});
    const disk = &workbench.disk_resource_provider;
    if (scenario == .standalone_before_ready) {
        // Write before dispatching the first idle slice or native watcher reply.
        try workbench.lifecycle.setPhase(.Restored);
        try std.testing.expect(!disk.isWatchReady());
    } else {
        try restoreContributions(workbench);
        const ready_deadline = time_compat.milliTimestamp(io) + 3000;
        while (time_compat.milliTimestamp(io) < ready_deadline and !disk.isWatchReady()) {
            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        try std.testing.expect(disk.isWatchReady());
    }

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "after" });

    const deadline = time_compat.milliTimestamp(std.testing.io) + 3000;
    var reloaded = false;
    while (time_compat.milliTimestamp(std.testing.io) < deadline and !reloaded) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        var value = tab.editor.model.getValue(.TextDefined, true) catch break;
        reloaded = std.mem.eql(u8, value.items, "after");
        value.deinit();
        if (!reloaded) io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(reloaded);
}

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

test "Workbench: working copy service tracks dirty editors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "working-copy.txt", "content");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const service = workbench.workingCopyService();
    try std.testing.expectEqual(@as(usize, 0), service.dirtyCount());
    try std.testing.expect(service.hasResource(path));

    const tab = workbench.activeTab().?;
    try tab.editor.insertText("X");
    try std.testing.expectEqual(@as(usize, 1), service.dirtyCount());
    try std.testing.expect(service.isDirty(path, null));

    try tab.editor.save();
    try std.testing.expectEqual(@as(usize, 0), service.dirtyCount());
    try std.testing.expect(!service.isDirty(path, null));

    _ = try workbench.closeActive();
    try std.testing.expect(!service.hasResource(path));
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

test "Workbench: breadcrumb row shows the workspace-relative path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "crumbs/src/http-proxy.js", "function parseAuthority() {}");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/crumbs", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setWorkspaceFolders(&.{root});
    try workbench.openPath(path);
    try workbench.activeTab().?.ensureControllers();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const pane = workbench.activePane().?;
    try std.testing.expectEqual(@as(usize, 2), pane.chromeHeight());
    const row = try workbench.ui_window.grid().rowText(allocator, 1);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "src") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "http-proxy.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, ">") != null);
    try std.testing.expectEqual(@as(usize, 2), cursorCell(workbench).?.row);

    // The first breadcrumb item opens the folder picker.
    const control = workbench.breadcrumbs.activeControl().?;
    try std.testing.expect(control.widget.itemCount() >= 2);

    var needs_frame = false;
    var host = try @import("../vs/workbench/electron-browser/terminalHost.zig").TerminalHostLoop.init(workbench, &out.writer, null, null);
    try host.attachReadiness();
    defer host.deinit();
    host.scheduleFrames(&needs_frame);
    try control.model.?.refresh();
    try std.testing.expect(needs_frame);
    try host.render();

    // The tab header and the breadcrumb file segment use the Explorer's icon.
    const expected_icon = workbench.theme_controller.theme_service.?.getFileIconTheme().forFile("http-proxy.js", "javascript").?;
    const tab_row = pane.rect.y.snap();
    const tab_icon_cell = pane.hits.items[0].start + 1;
    try std.testing.expectEqual(
        @as(u32, expected_icon.glyph),
        workbench.ui_window.grid().cluster[workbench.ui_window.grid().index(tab_icon_cell, tab_row)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(expected_icon.color),
        workbench.ui_window.grid().fg[workbench.ui_window.grid().index(tab_icon_cell, tab_row)],
    );
    const file_item = control.widget.items.items[control.widget.itemCount() - 1];
    const breadcrumb_icon = switch (file_item.icon) {
        .glyph => |glyph| glyph,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(expected_icon.glyph, breadcrumb_icon.codepoint);
    try std.testing.expectEqual(expected_icon.color, breadcrumb_icon.color);

    const start = control.widget.hitStart(0).?;
    // A model change can publish items before the next frame is drawn.
    try control.rebuildItems();
    var click = ui.MouseEvent{ .kind = .down, .x = start, .y = 1, .button = .left };
    try std.testing.expect(dispatchDomPointer(workbench, &click));
    try std.testing.expect(!workbench.quick_access.inputService().isVisible());
    try std.testing.expect(workbench.breadcrumbs.pickerVisible());
    try std.testing.expect(workbench.breadcrumbs.picker.?.file != null);
    const picker = workbench.breadcrumbs.picker.?.file.?;
    try std.testing.expect(picker.selectedPath() != null);
    const rounded = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?;
    for ([_]?ui.cell_border.Capabilities{ null, rounded }) |caps| {
        workbench.setCellBorderCapabilities(caps);
        try renderFrame(workbench, &out.writer);
        const left = picker.rect.x.snap();
        const right = picker.rect.right().snap() - 1;
        const top = picker.rect.y.snap();
        const bottom = picker.rect.bottom().snap() - 1;
        const cells = workbench.ui_window.grid();
        const top_edge = cells.cluster[cells.index(left + 1, top)..cells.index(right, top)];
        try std.testing.expect(std.mem.indexOfScalar(u32, top_edge, '▲') == null);
        if (caps != null) {
            const joint = ui.cell_border.Joint;
            try std.testing.expectEqual(joint.top_left, cells.borderSetAt(left, top).joints);
            try std.testing.expectEqual(joint.top_right, cells.borderSetAt(right, top).joints);
            try std.testing.expectEqual(joint.bottom_left, cells.borderSetAt(left, bottom).joints);
            try std.testing.expectEqual(joint.bottom_right, cells.borderSetAt(right, bottom).joints);
        } else {
            try std.testing.expectEqual(@as(u32, '╭'), cells.cluster[cells.index(left, top)]);
            try std.testing.expectEqual(@as(u32, '╮'), cells.cluster[cells.index(right, top)]);
            try std.testing.expectEqual(@as(u32, '╰'), cells.cluster[cells.index(left, bottom)]);
            try std.testing.expectEqual(@as(u32, '╯'), cells.cluster[cells.index(right, bottom)]);
        }
    }
    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expectEqual(picker.rootNode(), workbench.ui_window.document().focusedElement());
    workbench.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
    try std.testing.expect(!picker.rootNode().?.contains(workbench.ui_window.document().focusedElement()));
    // Reopening creates a fresh data tree before reclaiming the old nodes.
    try std.testing.expect(dispatchDomPointer(workbench, &click));
    try std.testing.expect(workbench.breadcrumbs.pickerVisible());
    try std.testing.expect(workbench.breadcrumbs.picker.?.file.?.selectedPath() != null);
    var outside = ui.MouseEvent{ .kind = .down, .button = .left, .x = 0, .y = 0 };
    try std.testing.expect(try TestWindow.dispatchOverlayPointer(workbench, &outside));
    try std.testing.expect(outside.default_prevented);
    try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
    try std.testing.expect(dispatchDomPointer(workbench, &click));
    try std.testing.expect(workbench.breadcrumbs.pickerVisible());
    const other = try workbench.ui_window.document().createElement(.div);
    _ = try workbench.layout.main_container.?.appendChild(other);
    other.setFocusable(true);
    try std.testing.expect(other.focus());
    try std.testing.expect(workbench.ui_window.document().focusedElement() == other);
    try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
    try std.testing.expect(dispatchDomPointer(workbench, &click));
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
    try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
    try workbench.commands.execute("breadcrumbs.focus");
    try std.testing.expectEqual(Focus.breadcrumbs, workbench.focus);
    try std.testing.expectEqual(control.widget.itemCount() - 1, control.widget.getFocused().?);
    try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
    const doc = workbench.ui_window.document();
    try std.testing.expectEqual(control.dom_row, doc.focusedElement());
    const resolver = try workbench.ensureGlobalService();
    var left = ui.KeyEvent{ .key = .left };
    doc.blur();
    try std.testing.expect(resolver.softDispatch(left).commandId == null);
    try workbench.commands.execute("breadcrumbs.focus");
    try std.testing.expectEqualStrings("breadcrumbs.focusPrevious", resolver.softDispatch(left).commandId.?);
    doc.dispatchEvent(&left);
    try std.testing.expect(left.default_prevented);
    try std.testing.expectEqual(control.widget.itemCount() - 2, control.widget.getFocused().?);
    var right = ui.KeyEvent{ .key = .right };
    doc.dispatchEvent(&right);
    try std.testing.expectEqual(control.widget.itemCount() - 1, control.widget.getFocused().?);
    var exit_bar = ui.KeyEvent{ .key = .escape };
    doc.dispatchEvent(&exit_bar);
    try std.testing.expectEqual(Focus.editor, workbench.focus);
    try std.testing.expect(resolver.softDispatch(.{ .key = .left }).commandId == null);
    try workbench.commands.execute("breadcrumbs.focus");
    var enter = ui.KeyEvent{ .key = .enter };
    doc.dispatchEvent(&enter);
    try std.testing.expect(enter.default_prevented);
    try std.testing.expect(workbench.breadcrumbs.pickerVisible());
    workbench.breadcrumbs.closePicker();
    try workbench.commands.execute("breadcrumbs.focusAndSelect");
    try std.testing.expect(workbench.breadcrumbs.pickerVisible());
    try std.testing.expect(workbench.breadcrumbs.picker.?.file.?.selectedPath() != null);
    workbench.ui_window.document().dispatchEvent(&escape);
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
    try std.testing.expect((try wb.ensureGlobalService()).inChordMode());
    wb.ui_window.document().dispatchEvent(&second_g);
    try std.testing.expect(!(try wb.ensureGlobalService()).inChordMode());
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

test "Workbench: breadcrumb picker highlights tree find matches" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "src/alpha.ts", "alpha");
    defer allocator.free(path);
    const alphabet = try seedFile(allocator, io, &tmp, "src/alphabet.ts", "alphabet");
    defer allocator.free(alphabet);
    const beta = try seedFile(allocator, io, &tmp, "src/beta.ts", "beta");
    defer allocator.free(beta);

    const window = try TestWindow.init(allocator, io, &.{path}, 90, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.commands.execute("breadcrumbs.focusAndSelect");
    try std.testing.expect(wb.breadcrumbs.pickerVisible());
    const picker = wb.breadcrumbs.picker.?.file.?;
    const view = picker.tree.tree.view;
    try view.setFindPattern("alpha");
    try std.testing.expectEqual(@as(usize, 2), view.find_match_count);
    try std.testing.expectEqual(@as(usize, 2), view.widget.view.find_matches.len);
    try std.testing.expect(view.widget.view.find_current != null);
    try std.testing.expect(wb.breadcrumbs.picker.?.render_request != null);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const layer = picker.dom.node orelse return error.TestUnexpectedResult;
    try std.testing.expect(wb.breadcrumbs.picker.?.render_request == null);
    try std.testing.expect(wb.breadcrumbs.pickerVisible());
    try std.testing.expect(wb.ui_window.document().focusedElement() == layer);

    const RowLookup = struct {
        fn find(node: *ui.Node, index: usize) ?*ui.Node {
            if (node.getAttribute("data-index")) |value| {
                if (std.fmt.parseInt(usize, value, 10) catch null) |parsed| {
                    if (parsed == index) return node;
                }
            }
            var child = node.firstChild();
            while (child) |current| : (child = current.nextSibling()) {
                if (find(current, index)) |found| return found;
            }
            return null;
        }
    };

    const current_index = view.widget.view.find_current.?;
    const other_index = for (view.widget.view.find_matches) |index| {
        if (index != current_index) break index;
    } else return error.TestUnexpectedResult;
    var regular_index: usize = 0;
    while (regular_index < picker.count()) : (regular_index += 1) {
        if (std.mem.indexOfScalar(usize, view.widget.view.find_matches, regular_index) == null) break;
    }
    try std.testing.expect(regular_index < picker.count());
    const current_row = RowLookup.find(layer, current_index) orelse return error.TestUnexpectedResult;
    const other_row = RowLookup.find(layer, other_index) orelse return error.TestUnexpectedResult;
    const regular_row = RowLookup.find(layer, regular_index) orelse return error.TestUnexpectedResult;
    const regular_bg = regular_row.style().background orelse return error.TestUnexpectedResult;
    try std.testing.expect(current_row.style().background != null);
    try std.testing.expect(!current_row.style().background.?.eql(regular_bg));
    try std.testing.expect(other_row.style().background != null);
    try std.testing.expect(!other_row.style().background.?.eql(regular_bg));
}

test "Workbench: breadcrumb symbols come from a registered outline provider" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "symbols/file.ts", "class A {}");
    defer allocator.free(path);

    const Fake = struct {
        var labels = [_][]const u8{ "parseAuthority", "port" };
        var elements: [2]outline_mod.OutlineElement = undefined;
        var outline: outline_mod.IOutline = undefined;

        fn matches(_: *anyopaque, _: OutlineEditor) bool {
            return true;
        }
        fn create(_: *anyopaque, _: OutlineEditor, _: outline_mod.OutlineTarget) !?*outline_mod.IOutline {
            return &outline;
        }
        fn getElements(_: *anyopaque) []const outline_mod.OutlineElement {
            return &elements;
        }
        fn reveal(_: *anyopaque, _: *anyopaque, _: outline_mod.RevealOptions) !void {}
        fn dispose(_: *anyopaque) void {}
    };
    var context: u8 = 0;
    Fake.elements[0] = .{ .element = @ptrCast(@constCast(&Fake.labels[0])), .label = Fake.labels[0] };
    Fake.elements[1] = .{ .element = @ptrCast(@constCast(&Fake.labels[1])), .label = Fake.labels[1] };
    Fake.outline = .{
        .context = @ptrCast(&context),
        .uri = path,
        .outline_kind = "test",
        .config = .{ .breadcrumbs_data_source = .{
            .context = @ptrCast(&context),
            .get_breadcrumb_elements = Fake.getElements,
        } },
        .on_did_change = null,
        .revealFn = Fake.reveal,
        .disposeFn = Fake.dispose,
    };

    // The initial reveal must keep the symbol chain visible even when the
    // absolute file path overflows the breadcrumb row.
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const outlines = try workbench.instantiation.invokeFunction(outline_mod.getOutlineService, .{});
    const registration = try outlines.registerOutlineCreator(.{
        .context = @ptrCast(&context),
        .matches = Fake.matches,
        .create_outline = Fake.create,
    });
    defer registration.dispose();
    try workbench.openPath(path);
    try workbench.activeTab().?.ensureControllers();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const row = try workbench.ui_window.grid().rowText(allocator, 1);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "parseAuthority") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "port") != null);
}

test "Workbench: closing a dirty tab asks, cancel keeps it and save closes it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "close.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.activeTab().?.ensureControllers();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const pane = workbench.activePane().?;
    const hit = pane.hits.items[0];
    var click = ui.MouseEvent{
        .kind = .down,
        .x = hit.close_start.?,
        .y = pane.rect.y.snap(),
        .button = .left,
    };
    try std.testing.expect(dispatchDomPointer(workbench, &click));
    try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());

    // A dirty tab opens the save confirmation instead of closing.
    try workbench.openPath(path);
    try workbench.activeTab().?.ensureControllers();
    try workbench.activeTab().?.editor.insertText("x");
    try renderFrame(workbench, &out.writer);
    const pane2 = workbench.activePane().?;
    var click2 = ui.MouseEvent{
        .kind = .down,
        .x = pane2.hits.items[0].close_start.?,
        .y = pane2.rect.y.snap(),
        .button = .left,
    };
    try std.testing.expect(dispatchDomPointer(workbench, &click2));
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(workbench.isDialogOpen());

    try renderFrame(workbench, &out.writer);
    const dialog_text = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(dialog_text);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "Do you want to save the changes") != null);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "close.txt?") != null);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "Your changes will be lost") != null);
    try std.testing.expect(std.mem.indexOf(u8, dialog_text, "Don't Save") != null);

    // Escape cancels the close and leaves the buffer dirty.
    var escape = ui.KeyEvent{ .key = .escape };
    workbench.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!workbench.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(workbench.activeTab().?.editor.isDirty());

    // Enter activates the focused primary button, saves, then closes.
    try renderFrame(workbench, &out.writer);
    const pane3 = workbench.activePane().?;
    var click3 = ui.MouseEvent{
        .kind = .down,
        .x = pane3.hits.items[0].close_start.?,
        .y = pane3.rect.y.snap(),
        .button = .left,
    };
    try std.testing.expect(dispatchDomPointer(workbench, &click3));
    try std.testing.expect(workbench.isDialogOpen());
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(enter.default_prevented);
    try waitForSaveCompletion(workbench, .closed);
    try std.testing.expect(!workbench.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());

    const saved = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024));
    defer allocator.free(saved);
    try std.testing.expectEqualStrings("xalpha", saved);
}

test "Workbench: don't save closes a dirty tab without writing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "discard.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.activeTab().?.ensureControllers();
    try workbench.activeTab().?.editor.insertText("local ");

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const pane = workbench.activePane().?;
    var click = ui.MouseEvent{
        .kind = .down,
        .x = pane.hits.items[0].close_start.?,
        .y = pane.rect.y.snap(),
        .button = .left,
    };
    try std.testing.expect(dispatchDomPointer(workbench, &click));
    try std.testing.expect(workbench.isDialogOpen());

    var down = ui.KeyEvent{ .key = .down };
    workbench.ui_window.document().dispatchEvent(&down);
    try std.testing.expect(down.default_prevented);
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(enter.default_prevented);
    try std.testing.expect(!workbench.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());

    const unchanged = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024));
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings("alpha", unchanged);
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

test "Workbench: preview replacement and dirty pin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "preview_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "preview_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.openPreviewPath(path_a);
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(!workbench.activePane().?.group.model.isPinned(.{ .editor = workbench.activeTab().?.input }));

    try workbench.openPreviewPath(path_b);
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(std.mem.endsWith(u8, workbench.activeTab().?.editor.path, "preview_b.txt"));

    try workbench.activeTab().?.ensureControllers();
    try workbench.activeTab().?.editor.insertText("x");
    try std.testing.expect(workbench.activePane().?.group.model.isPinned(.{ .editor = workbench.activeTab().?.input }));

    try workbench.openPreviewPath(path_a);
    try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
}

test "Workbench: disabling breadcrumbs removes the row and shifts content" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var settings_file = try tmp.dir.createFile(io, "settings.json", .{});
    try settings_file.writeStreamingAll(io, "{\"breadcrumbs.enabled\":false}");
    settings_file.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &buffer);
    const settings_path = try std.fs.path.join(allocator, &.{ buffer[0..dir_len], "settings.json" });
    defer allocator.free(settings_path);

    const path = try seedFile(allocator, io, &tmp, "no_crumbs.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});
    try workbench.activeTab().?.ensureControllers();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const pane = workbench.activePane().?;
    try std.testing.expectEqual(@as(usize, 1), pane.chromeHeight());
    try std.testing.expectEqual(@as(usize, 1), cursorCell(workbench).?.row);
}

test "Workbench: symbol navigation anchor resolves another document without changing the source cursor" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try seedFile(a, io, &tmp, "source.txt", "one\nsecond");
    defer a.free(source);
    const seeded = try seedFile(a, io, &tmp, "anchor.txt", "first\n😀 target");
    defer a.free(seeded);
    const target = try tmp.dir.realPathFileAlloc(io, "anchor.txt", a);
    defer a.free(target);
    const uri = try std_uri.resourceKeyFromComponents(a, .{ .scheme = "file", .path = target });
    defer a.free(uri);
    const window = try TestWindow.init(a, io, &.{source}, 90, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    const Probe = struct {
        calls: usize = 0,
        position: Position = .init(1, 1),
        fn definition(ctx: *anyopaque, alloc: Allocator, model: ITextModel, position: Position, _: CancellationToken) ![]languages.LocationLink {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.position = position;
            const links = try alloc.alloc(languages.LocationLink, 1);
            const range = Range.init(2, 6, 2, 12);
            links[0] = .{ .uri = try std_uri.resourceKey(alloc, model.uri()), .range = range, .target_selection_range = range };
            return links;
        }
    };
    var probe = Probe{};
    const registration = try wb.language_extensions.features.?.definition_provider.register(.{ .language = "*" }, .{ .context = &probe, .provide_definition = Probe.definition });
    defer registration.dispose();
    const editor = wb.activeTab().?.editor;
    try editor.setCursorPosition(.init(1, 2));
    const action = @import("../vs/editor/contrib/gotoSymbol/browser/goToCommands.zig").peek_definition;
    const controller = editor.getContribution(@import("../vs/editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController).?;
    // A second request supersedes the first before delivery.
    for ([_]usize{ 1, 4 }) |column| {
        try wb.symbol_navigation.runAtLocation(editor, action, wb.text_model_api, .{ .uri = uri, .range = .init(2, column, 2, column) }, .init(2, 1));
    }
    const deadline = time_compat.milliTimestamp(io) + 5000;
    while (controller.peek == null and time_compat.milliTimestamp(io) < deadline) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expectEqual(1, probe.calls);
    try std.testing.expectEqual(Position.init(2, "😀 ".len + 1), probe.position);
    try std.testing.expect(controller.peek != null);
    try std.testing.expect(std.mem.endsWith(u8, controller.peek.?.entries[0].link.uri, "anchor.txt"));
    try std.testing.expectEqual(Position.init(1, 2), editor.modelCursorPosition());
    try std.testing.expect(wb.activeTab().?.editor == editor);
}

test "Workbench: symbol navigation showReferences resumes after opening the requested file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const seeded = try seedFile(allocator, io, &tmp, "unopened.txt", "first\n😀 target");
    defer allocator.free(seeded);
    const path = try tmp.dir.realPathFileAlloc(io, "unopened.txt", allocator);
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{}, 90, 24);
    defer window.deinit();
    const wb = window.workbench;
    {
        const Args = @import("../vs/editor/contrib/gotoSymbol/browser/goToCommands.zig").GenericLocationsArgs;
        const uri = try std_uri.resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = path });
        defer allocator.free(uri);
        const range = @import("../vs/editor/common/core/range.zig").Range.init(2, 4, 2, 10);
        const args = Args{
            .resource = uri,
            .position = .init(2, 4),
            .locations = &.{.{ .uri = uri, .range = range, .target_selection_range = range, .target_selection_range_utf16 = range }},
        };
        try std.testing.expect(try wb.commands.platform.executeWithArgument("editor.action.showReferences", @import("../vs/platform/commands/common/commands.zig").CommandArgument.from(Args, &args)));
    }
    const deadline = time_compat.milliTimestamp(io) + 5000;
    while (wb.symbol_navigation.pending_references == null and time_compat.milliTimestamp(io) < deadline) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 1);
    }
    const references = wb.symbol_navigation.pending_references orelse return error.TestExpectedReferences;
    try std.testing.expectEqual(1, references.references.len);
    try std.testing.expect(std.mem.endsWith(u8, references.references[0].uri(), "unopened.txt"));
    const editor = wb.activeTab().?.editor;
    try std.testing.expectEqual(2, editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual("😀 ".len + 1, editor.modelCursorPosition().column);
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
    try std.testing.expect(workbench.quick_access.isOpen());
    const reference_picker = workbench.quick_access.inputService().pickerRef();
    try std.testing.expectEqual(@as(usize, 3), reference_picker.items.items.len);
    reference_picker.accept();
    try std.testing.expectEqual(@as(usize, 1), tab.editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(1, tab.editor.getSelection().startColumn);
    try std.testing.expectEqual(6, tab.editor.getSelection().endColumn);

    try tab.editor.setCursorPosition(Position.init(3, 1));
    try workbench.commands.execute("references-view.findReferences");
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
    try std.testing.expect(workbench.quick_access.isOpen());
    workbench.quick_access.inputService().hide();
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

    try std.testing.expect(try workbench.symbol_navigation.runEditorCommand(&@import("../vs/editor/contrib/gotoSymbol/browser/goToCommands.zig").definition));
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expectEqualStrings(path, workbench.activeTab().?.editor.path);
    try std.testing.expectEqual(@as(usize, 2), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);
}

test "terminal command overrides follow changes and detach on configuration replacement" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings = try seedFile(a, std.testing.io, &tmp, "terminal.json",
        \\{"terminal.integrated.commandsToSkipShell":["-workbench.action.quickOpen","test.add","-test.add","test.add"]}
    );
    defer a.free(settings);
    const window = try TestWindow.init(a, std.testing.io, &.{}, 70, 20);
    defer window.deinit();
    const wb = window.workbench;
    const controller = &wb.terminal_controller;
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();
    try std.testing.expect(!controller.skipsShell("workbench.action.quickOpen"));
    try std.testing.expect(controller.skipsShell("test.add"));
    try wb.configuration.?.updateValue("terminal.integrated.commandsToSkipShell", null, .USER);
    try std.testing.expect(controller.skipsShell("workbench.action.quickOpen"));
    try std.testing.expect(!controller.skipsShell("test.add"));
    try wb.setUserSettingsPaths(&.{});
    wb.ensureConfigurationReady();
    try std.testing.expect(controller.skipsShell("workbench.action.quickOpen"));
}

test "Workbench: new terminal creates one tab and hover does not act" {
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
    try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

    const TerminalView = @import("../vs/workbench/contrib/terminal/browser/terminalWindowController.zig").Controller;
    try std.testing.expect(workbench.views_api.getActiveViewWithId(TerminalView) == &workbench.terminal_controller);
    try workbench.views_api.closeView(TerminalView.ID);
    try std.testing.expect(!workbench.views_api.isViewVisible(TerminalView.ID));
    try std.testing.expect(workbench.views_api.getViewWithId(TerminalView) == &workbench.terminal_controller);

    // Toggling the panel with a terminal present must not create another.
    try workbench.terminal_controller.showTerminal();
    try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

    try workbench.terminal_controller.action_services.showMenu(.switch_instance, workbench.context_menu_api, .{ .x = 1, .y = 1 });
    const switch_menu = workbench.context_menu_service.current.?;
    try std.testing.expectEqual(@as(usize, 1), switch_menu.items.items.len);
    try std.testing.expect(switch_menu.items.items[0].checked);
    try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
    try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .enter }));
    try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

    const panel = workbench.geometry().panelRect();
    const view = &workbench.terminal_controller.tabbed_view;
    const layout = view.layoutForService(panel, service);
    try std.testing.expect(layout.sash_x == null);
    const expected_cols: u16 = @intCast(ui.cell.snap(layout.terminal.w));
    const expected_rows: u16 = @intCast(ui.cell.snap(layout.terminal.h));
    const first = service.at(0).?;
    try std.testing.expectEqual(expected_cols, first.cols);
    try std.testing.expectEqual(expected_rows, first.rows);

    const title_y = panel.y.snap();
    var plus_x = panel.x.snap();
    while (view.hitTest(service, plus_x, title_y) != .new_terminal) : (plus_x += 1) {
        if (plus_x >= panel.right().snap()) return error.TestUnexpectedResult;
    }
    var move = ui.MouseEvent{ .kind = .move, .x = plus_x, .y = title_y };
    _ = try workbench.ui_window.dispatchMouseAt(&move);
    try std.testing.expect(move.default_prevented);
    try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

    var right = ui.MouseEvent{ .kind = .down, .button = .right, .x = plus_x, .y = title_y };
    _ = try workbench.ui_window.dispatchMouseAt(&right);
    try std.testing.expect(right.default_prevented);
    try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

    var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = plus_x, .y = title_y };
    _ = try workbench.ui_window.dispatchMouseAt(&click);
    try std.testing.expect(click.default_prevented);
    try std.testing.expectEqual(@as(usize, 2), workbench.terminal_controller.count());
    // Both terminals resize when the second instance reveals the side list.
    const with_tabs = view.layoutForService(panel, service);
    try std.testing.expect(with_tabs.sash_x != null);
    try std.testing.expectEqual(with_tabs.terminal.right().add(ui.LayoutUnit.one), with_tabs.tabs.x);
    const resized_cols: u16 = @intCast(ui.cell.snap(with_tabs.terminal.w));
    try std.testing.expectEqual(resized_cols, first.cols);
    const second = service.at(1).?;
    try std.testing.expectEqual(resized_cols, second.cols);
    try std.testing.expectEqual(expected_rows, second.rows);

    // The tab strip switches on a left press only.
    try std.testing.expectEqual(@as(usize, 1), service.group.active);
    var tab_move = ui.MouseEvent{ .kind = .move, .x = ui.cell.snap(with_tabs.tabs.x) + 1, .y = ui.cell.snap(with_tabs.tabs.y) };
    _ = try workbench.ui_window.dispatchMouseAt(&tab_move);
    try std.testing.expect(tab_move.default_prevented);
    try std.testing.expectEqual(@as(usize, 1), service.group.active);
    var tab_right = ui.MouseEvent{ .kind = .down, .button = .right, .x = ui.cell.snap(with_tabs.tabs.x) + 1, .y = ui.cell.snap(with_tabs.tabs.y) };
    _ = try workbench.ui_window.dispatchMouseAt(&tab_right);
    try std.testing.expect(tab_right.default_prevented);
    try std.testing.expectEqual(@as(usize, 1), service.group.active);
    var escape: ui.KeyEvent = .{ .key = .escape };
    try std.testing.expect(workbench.context_menu_service.handleKey(&escape));
    var tab_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = ui.cell.snap(with_tabs.tabs.x) + 1, .y = ui.cell.snap(with_tabs.tabs.y) };
    _ = try workbench.ui_window.dispatchMouseAt(&tab_click);
    try std.testing.expect(tab_click.default_prevented);
    try std.testing.expectEqual(@as(usize, 0), service.group.active);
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

test "Workbench: image files open in an image preview tab without touching the file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedBinary(allocator, io, &tmp, "logo.png", &test_png_1x1);
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const tab = workbench.activeTab().?;
    try std.testing.expect(tab.isImage());
    try std.testing.expect(tab.image_input != null);
    try std.testing.expect(tab.file_input == null);
    try std.testing.expect(tab.editor.read_only);
    try std.testing.expectEqualStrings("logo.png", tab.input.getName());

    // No kitty support: the pane renders the message instead of alt/binary text.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const message_text = try paneTextAlloc(allocator, @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(tab).?);
    defer allocator.free(message_text);
    try std.testing.expect(std.mem.indexOf(u8, message_text, "kitty graphics") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "kitty graphics") != null);

    // Ctrl-S is a no-op for image tabs.
    try workbench.commands.execute("workbench.action.files.save");
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096));
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &test_png_1x1, bytes);

    // The message button acts on the pane's input even when another group
    // becomes active before the action finishes.
    const source = workbench.activePane().?;
    const message = tab.registered_pane.?.body.* orelse return error.ExpectedImageMessage;
    try std.testing.expectEqual(message, workbench.ui_window.document().focusedElement());
    _ = try workbench.group_actions.newEmptyGroup(.RIGHT);
    const other_path = try seedBinary(allocator, io, &tmp, "other.png", &test_png_1x1);
    defer allocator.free(other_path);
    try workbench.openPath(other_path);
    const other = workbench.activePane().?;
    var enter: ui.KeyEvent = .{ .key = .enter };
    try std.testing.expect(!ui.event.dispatchSyntheticKey(message, &enter));
    try std.testing.expect(!source.activeTab().?.isImage());
    try std.testing.expectEqualStrings("logo.png", source.activeTab().?.input.getName());
    try std.testing.expect(other.activeTab().?.isImage());
}

test "Workbench: a capable terminal uploads and paints the image" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedBinary(allocator, io, &tmp, "logo.png", &test_png_1x1);
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try restoreContributions(workbench);
    try std.testing.expect(workbench.context_keys.getValue("activeImagePreview").boolean);
    terminal_workbench.setImageProtocol(workbench, .unicode_placeholders);
    terminal_workbench.setCellPixelSize(workbench, 8, 16);
    const tab = workbench.activeTab().?;
    try std.testing.expect(tab.isImage());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_Ga=t,f=100") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null);
    var saw_placeholder = false;
    const surface = workbench.ui_window;
    var row: usize = 0;
    while (row < surface.grid().rows) : (row += 1) {
        var col: usize = 0;
        while (col < surface.grid().cols) : (col += 1) {
            if (surface.grid().cluster[surface.grid().index(col, row)] == ui.image.placeholder_codepoint) saw_placeholder = true;
        }
    }
    try std.testing.expect(saw_placeholder);

    // The zoom command updates the viewer and the status entries.
    try workbench.commands.execute("imagePreview.zoomIn");
    const media = workbench.contributions.getIfCreated(@import("../vs/workbench/contrib/mediaPreview/browser/mediaPreviewStatusBar.zig").MediaPreviewStatus) orelse return error.MissingMediaStatus;
    try std.testing.expect(media.last.scale != null);
    const scale = tagScale(media.last.scale.?);
    try std.testing.expect(scale > 1);

    // The registered Action2 resolves the mounted image pane through the
    // editor service and accepts a zoom value through IQuickInputService.
    try workbench.commands.execute("imagePreview.selectZoomLevel");
    const picker = workbench.quick_access.inputService().pickerRef();
    var zoom_index: ?usize = null;
    for (picker.items.items, 0..) |entry, index| {
        if (entry == .item and std.mem.eql(u8, entry.item.id, "2")) {
            zoom_index = index;
            break;
        }
    }
    picker.setActiveIndex(zoom_index orelse return error.TestExpectedZoomLevel);
    picker.accept();
    try std.testing.expectEqual(@as(f64, 2), tagScale(@import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(tab).?.currentScale()));

    // Activating the pane must not zoom it until the next click.
    const click = ui.MouseEvent{ .kind = .down, .button = .left, .x = 2, .y = 2 };
    const registered = tab.registered_pane.?;
    const image = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(tab).?;
    try std.testing.expect(try registered.mouse.?(registered.context, &click, true));
    try std.testing.expectEqual(@as(f64, 2), tagScale(image.currentScale()));
    try std.testing.expect(try registered.mouse.?(registered.context, &click, false));
    try std.testing.expect(tagScale(image.currentScale()) > 2);
}

test "Workbench: image files reload on change and open in a text editor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedBinary(allocator, io, &tmp, "logo.png", &test_png_1x1);
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    terminal_workbench.setImageProtocol(workbench, .unicode_placeholders);
    const tab = workbench.activeTab().?;
    const pane = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(tab).?;
    const before = pane.editor.load_id;

    var frame_requested = false;
    workbench.ui_window.setPresentationScheduler(.{ .context = &frame_requested, .request = struct {
        fn request(ctx: *anyopaque) void {
            const requested: *bool = @ptrCast(@alignCast(ctx));
            requested.* = true;
        }
    }.request });
    defer workbench.ui_window.setPresentationScheduler(null);
    workbench.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = path }});
    try std.testing.expect(pane.editor.load_id > before);
    try std.testing.expect(frame_requested);

    try @import("../vs/workbench/contrib/mediaPreview/browser/mediaPreviewActions.zig").reopenActiveImageAsText(workbench.editor_api);
    const text_tab = workbench.activeTab().?;
    try std.testing.expect(!text_tab.isImage());
    try std.testing.expectEqualStrings("logo.png", text_tab.input.getName());

    // The typed replacement targets its own group even when the text model
    // is already open in another group, instead of revealing that group.
    const source = workbench.activePane().?;
    _ = try workbench.group_actions.newEmptyGroup(.RIGHT);
    const target = workbench.activePane().?;
    try workbench.openPath(path);
    try std.testing.expect(workbench.activeTab().?.isImage());
    try workbench.commands.execute("imagePreview.openInTextEditor");
    try std.testing.expect(workbench.activePane().? == target);
    try std.testing.expect(!workbench.activeTab().?.isImage());
    try std.testing.expectEqual(@as(usize, 1), target.group.model.count());
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
    try std.testing.expect(source.activeTab().?.editor.model == workbench.activeTab().?.editor.model);
}

test "Workbench: session serialization restores image tabs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedBinary(allocator, io, &tmp, "logo.png", &test_png_1x1);
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    var registry = editor_factory.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    var file_serializer = FileEditorSerializer.init(allocator, io);
    defer file_serializer.deinit();
    _ = try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, file_serializer.interface());
    var image_serializer = ImagePreviewEditorInputSerializer.init(allocator);
    _ = try registry.registerEditorSerializer(ImagePreviewEditorInput.ID, image_serializer.interface());

    var serialized = try workbench.part.createState(allocator, &registry);
    defer serialized.deinit(allocator);

    const Probe = struct {
        serializer: *ImagePreviewEditorInputSerializer,
        started: bool = false,
        fn create(context: *anyopaque, accessor: @import("../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) !editor_factory.IEditorSerializer {
            const self: *@This() = @ptrCast(@alignCast(context));
            const lifecycle = try accessor.get(@import("../vs/workbench/services/lifecycle/common/lifecycle.zig").lifecycle_service_id);
            try std.testing.expectEqual(.Ready, lifecycle.phase());
            self.started = true;
            return self.serializer.interface();
        }
    };
    var probe = Probe{ .serializer = &image_serializer };
    var restore_registry = editor_factory.EditorFactoryRegistry.init(allocator);
    defer restore_registry.deinit();
    try restore_registry.registerEditorSerializerFactory(ImagePreviewEditorInput.ID, .{ .context = &probe, .create = Probe.create });
    try std.testing.expect(!probe.started);
    try std.testing.expect(restore_registry.getEditorSerializerByType(ImagePreviewEditorInput.ID) == null);
    const restored_window = try TestWindow.initWithOptions(allocator, io, &.{}, 40, 12, .{}, .{ .data = serialized, .registry = &restore_registry });
    const restored = restored_window.workbench;
    defer restored_window.deinit();
    try std.testing.expect(probe.started);
    const restored_tab = restored.activeTab().?;
    try std.testing.expect(restored_tab.isImage());
    try std.testing.expectEqualStrings("logo.png", restored_tab.input.getName());
}

test "Workbench: markdown preview shows displayable images" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try seedBinary(allocator, io, &tmp, "shot.png", &test_png_1x1);
    defer allocator.free(image_path);
    const markdown_path = try seedFile(allocator, io, &tmp, "with-image.md", "# Title\n\n![shot](shot.png)\n");
    defer allocator.free(markdown_path);

    const workbench_window = try TestWindow.init(allocator, io, &.{markdown_path}, 70, 18);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const pane = workbench.activePane().?;
    const tab = pane.activeTab().?;
    try workbench.markdown_previews.togglePreview(pane);
    try std.testing.expect(tab.markdown_preview != null);

    // Without placeholder support the alt text is preserved and no image is
    // loaded into the document.
    var plain: std.Io.Writer.Allocating = .init(allocator);
    defer plain.deinit();
    try renderFrame(workbench, &plain.writer);
    try std.testing.expectEqual(@as(usize, 0), terminal_markdown_preview.fromTab(tab).?.document.?.images.len);
    var saw_alt = false;
    const preview_surface = workbench.ui_window;
    var alt_row: usize = 0;
    while (alt_row < preview_surface.grid().rows) : (alt_row += 1) {
        const text = try preview_surface.grid().rowText(allocator, alt_row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "shot") != null) saw_alt = true;
    }
    try std.testing.expect(saw_alt);

    terminal_workbench.setImageProtocol(workbench, .unicode_placeholders);
    terminal_workbench.setCellPixelSize(workbench, 8, 16);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // The workbench loads preview images on its background I/O pool.
    for (0..2000) |_| {
        while (workbench.window_events.nextTimeout(time_compat.milliTimestamp(std.testing.io), 1) == 0) _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        try renderFrame(workbench, &out.writer);
        if (std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null) break;
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null);

    const preview = terminal_markdown_preview.fromTab(tab).?;
    try std.testing.expect(preview.document != null);
    try std.testing.expectEqual(@as(usize, 1), preview.document.?.images.len);

    // The placement is published as an `img` element whose explicit size is
    // the reserved grid; its source loads through the surface image store and
    // the ui painter writes the placeholder cells.
    const placement = preview.document.?.images[0];
    try std.testing.expectEqualStrings("shot.png", placement.url);
    try std.testing.expect(preview.images.entryForSrc("shot.png") != null);
    const preview_tree = preview.body.element.?.firstChild().?;
    var image_nodes: usize = 0;
    var child = preview_tree.firstChild();
    while (child) |node| : (child = node.next) {
        if (!node.isElement() or node.tag() != .img) continue;
        image_nodes += 1;
        const rect = node.boundingRect();
        try std.testing.expectEqual(preview_tree.boundingRect().floatX() + @as(f64, @floatFromInt(1 + placement.col)), rect.floatX());
        try std.testing.expectEqual(@as(f64, @floatFromInt(placement.cols)), rect.floatW());
        try std.testing.expectEqual(@as(f64, @floatFromInt(placement.rows)), rect.floatH());
    }
    try std.testing.expectEqual(@as(usize, 1), image_nodes);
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
    const readme = try std.fmt.allocPrint(allocator,
        \\# Image guide
        \\
        \\- <img src="{s}" alt="shot" width=16 height=16/> <a href="https://example.com/linux">Linux</a> `Ctrl+P`
        \\
        \\![local](shot.png)
    , .{image_url});
    defer allocator.free(readme);

    try tmp.dir.createDirPath(io, "system");
    try tmp.dir.createDirPath(io, "user/pub.image-ext-1.0.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.image-ext-1.0.0/package.json", .data =
        \\{"name":"image-ext","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"Image Ext","description":"Image extension."}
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
    try std.testing.expect(detail.layout != null);
    try std.testing.expectEqual(@as(usize, 0), detail.layout.?.images.len);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "shot") != null);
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
        if (std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null) break;
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null);

    // The README's data image is reserved in the row layout and published as
    // the ui replaced `img` element; the local relative image stays alt text
    // because the detail webview's CSP only allows `https:` and `data:`.
    try std.testing.expect(detail.layout != null);
    try std.testing.expectEqual(@as(usize, 1), detail.layout.?.images.len);
    const placement = detail.layout.?.images[0];
    try std.testing.expectEqualStrings(image_url, placement.url);
    try std.testing.expectEqual(2, placement.cols);
    try std.testing.expectEqual(1, placement.rows);
    try std.testing.expect(detail.images.entryForSrc(image_url) != null);
    var image_nodes: usize = 0;
    if (detail.body) |body| {
        var section = body.firstChild();
        while (section) |node| : (section = node.nextSibling()) {
            var child = node.firstChild();
            while (child) |candidate| : (child = candidate.nextSibling()) {
                if (!candidate.isElement() or candidate.tag() != .img) continue;
                image_nodes += 1;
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
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), image_nodes);

    // Changing the cell metrics alone must reflow the same README. The
    // authored icon is now three columns by two rows, then one cell.
    terminal_workbench.setCellPixelSize(workbench, 6, 12);
    try renderFrame(workbench, &out.writer);
    const small_cells = detail.layout.?.images[0];
    try std.testing.expectEqual(3, small_cells.cols);
    try std.testing.expectEqual(2, small_cells.rows);
    try std.testing.expectEqualStrings("https://example.com/linux", detail.layout.?.linkAt(small_cells.row + 1, small_cells.col + 4).?);
    terminal_workbench.setCellPixelSize(workbench, 18, 36);
    try renderFrame(workbench, &out.writer);
    const large_cells = detail.layout.?.images[0];
    try std.testing.expectEqual(1, large_cells.cols);
    try std.testing.expectEqual(1, large_cells.rows);
    try std.testing.expectEqualStrings("https://example.com/linux", detail.layout.?.linkAt(large_cells.row, large_cells.col + 2).?);
}

test "Workbench: closing an image tab releases the terminal image" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedBinary(allocator, io, &tmp, "logo.png", &test_png_1x1);
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    terminal_workbench.setImageProtocol(workbench, .unicode_placeholders);
    var first: std.Io.Writer.Allocating = .init(allocator);
    defer first.deinit();
    try renderFrame(workbench, &first.writer);
    try std.testing.expect(std.mem.indexOf(u8, first.written(), "a=t,f=100") != null);

    try workbench.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(workbench.images.hasPending());
    var second: std.Io.Writer.Allocating = .init(allocator);
    defer second.deinit();
    try renderFrame(workbench, &second.writer);
    try std.testing.expect(std.mem.indexOf(u8, second.written(), "a=d,d=I") != null);
}

test "Workbench: Explorer expands a directory symlink and opens a file inside" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const ExplorerItem = @import("../vs/workbench/contrib/files/common/explorerModel.zig").ExplorerItem;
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
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);

    // The next Escape runs `list.clear` and clears the single selection/focus
    // row; a further Escape then leaves the side bar for the editor.
    try std.testing.expect(sidebar.selectedNode() != null);
    try std.testing.expect(dispatchWindowKey(workbench, &escape));
    try std.testing.expect(sidebar.selectedNode() == null);
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);
    try std.testing.expect(dispatchWindowKey(workbench, &escape));
    try std.testing.expectEqual(Focus.editor, workbench.focus);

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
    const ExplorerItem = @import("../vs/workbench/contrib/files/common/explorerModel.zig").ExplorerItem;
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
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);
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
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);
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
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);
    try std.testing.expect(sidebar.tree.focused());

    const sticky_x = body_x + 10;
    const sticky_y = body_y + 1;
    try std.testing.expect((try workbench.ui_window.elementFromPoint(sticky_x, sticky_y)) != null);
    var sticky_click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = sticky_x, .y = sticky_y };
    _ = try workbench.ui_window.dispatchMouseAt(&sticky_click);
    try std.testing.expectEqualStrings("bbb", sidebar.selectedNode().?.name);
    try std.testing.expect(!sidebar.tree.stickyScrollFocused());
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);
    try std.testing.expect(sidebar.tree.focused());

    // A later reveal recycles the sticky-clicked row and the newly revealed
    // rows. The focused list still receives keyboard navigation afterwards.
    try sidebar.revealPath(deep);
    pumpSidebarForTests(workbench);
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqualStrings("f11.txt", sidebar.selectedNode().?.name);
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);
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
    wb.ensureConfigurationReady();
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
    try std.testing.expectEqual(Focus.sidebar, wb.focus);
    try std.testing.expect(!wb.activePane().?.group.model.isPinned(.{ .editor = wb.activeTab().?.input }));

    var enter = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(dispatchWindowKey(wb, &enter));
    pumpOpenForTests(wb);
    try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
    try std.testing.expect(wb.activePane().?.group.model.isPinned(.{ .editor = wb.activeTab().?.input }));
    try std.testing.expectEqual(Focus.editor, wb.focus);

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
    try std.testing.expectEqual(Focus.editor, wb.focus);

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
    try std.testing.expectEqual(Focus.sidebar, wb.focus);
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
    try std.testing.expectEqual(Focus.sidebar, wb.focus);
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
    try std.testing.expectEqual(Focus.sidebar, wb.focus);
    try std.testing.expect(before.len == 1);
    try std.testing.expectEqual(@as(usize, 2), selection.getSelection().len);
    try std.testing.expect(std.mem.indexOfScalar(usize, selection.getSelection(), Row.locate(sidebar, file_b).?) != null);

    // A second Ctrl-click removes the row again, still without opening it.
    try dispatchWindowPointer(wb, ctrl_click);
    pumpOpenForTests(wb);
    try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
    try std.testing.expectEqual(@as(usize, 1), selection.getSelection().len);
}

test "Workbench: inactive breadcrumbs reuse a persistent control" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "crumb_a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "crumb_b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    // The group factory and model update before any terminal frame is drawn.
    const original = workbench.breadcrumbs.activeControl().?;
    try workbench.group_actions.activateIndex(0);
    try std.testing.expectEqual(original, workbench.breadcrumbs.activeControl().?);
    // A relative launch argument still has an absolute file resource.
    const absolute = try tmp.dir.realPathFileAlloc(io, "crumb_a.txt", allocator);
    defer allocator.free(absolute);
    try std.testing.expectEqualStrings(absolute, original.model.?.resource);
    try std.testing.expect(!original.model.?.isRelative());
    try workbench.group_actions.activateIndex(1);
    try workbench.commands.execute("workbench.action.splitEditorRight");
    try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());

    try std.testing.expectEqual(@as(usize, 2), workbench.breadcrumbs.factories.count());
    const inactive = workbench.part.group_views.items[0];
    const first = workbench.breadcrumbs.getControl(inactive).?;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(@as(usize, 2), workbench.breadcrumbs.factories.count());
    try std.testing.expectEqual(first, workbench.breadcrumbs.getControl(inactive).?);
}

test "Workbench: content widgets show diagnostics in a rounded hover" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "hover-diagnostic.txt", "one\ntwo\nthree");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 16);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);
    try workbench.language_extensions.enable();
    const service = &workbench.marker_service;
    const tab = workbench.activeTab() orelse return error.TestExpectedTab;

    var resource = markers_mod.Resource.fromUri(allocator, tab.editor.model.uri()) catch return error.TestUnexpectedResult;
    defer resource.deinit(allocator);
    try service.changeOne("test", resource, &.{
        .{
            .severity = markers_mod.MarkerSeverity.Error,
            .message = "boom",
            .source = "test",
            .start_line_number = 2,
            .start_column = 1,
            .end_line_number = 2,
            .end_column = 4,
        },
    }, null);

    // Mount the workbench layout first. Its initial viewport may clamp the
    // scroll position; upstream hides an open hover on that scroll event.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try tab.editor.setCursorPosition(Position.init(2, 2));
    const keys = workbench.context_keys.interface();
    try std.testing.expect(!keys.getContextKeyValue("hoverVisible").boolean);
    try std.testing.expect(try workbench.commands.platform.execute("editor.action.showHover"));
    const controllers = tab.controllers orelse return error.TestUnexpectedResult;
    try std.testing.expect(controllers.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isVisible());
    try std.testing.expect(keys.getContextKeyValue("hoverVisible").boolean);
    try std.testing.expect(!keys.getContextKeyValue("hoverFocused").boolean);
    const content = controllers.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.widget().getWidgetContent() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, content, "Error: boom") != null);

    try renderFrame(workbench, &out.writer);
    const rendered = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "boom") != null);
    const fallback = workbench.ui_window.grid();
    for ([_]u32{ '╭', '╮', '╰', '╯' }) |corner| {
        try std.testing.expect(std.mem.indexOfScalar(u32, fallback.cluster, corner) != null);
    }

    workbench.setCellBorderCapabilities(ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?);
    try renderFrame(workbench, &out.writer);
    const native = workbench.ui_window.grid();
    var joints: u8 = 0;
    for (0..native.rows) |y| {
        for (0..native.cols) |x| joints |= native.borderSetAt(x, y).joints;
    }
    const corner = ui.cell_border.Joint;
    try std.testing.expectEqual(corner.top_left | corner.top_right | corner.bottom_left | corner.bottom_right, joints);
    const native_text = try frameText(allocator, workbench.ui_window.grid());
    defer allocator.free(native_text);
    try std.testing.expect(std.mem.indexOf(u8, native_text, "boom") != null);
    var prefix: ui.KeyEvent = .{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
    const hover = controllers.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?;
    try std.testing.expect(!hover.onKeyDown(&prefix));
    try std.testing.expect(!(try workbench.ensureGlobalService()).inChordMode());
    try std.testing.expect(keys.getContextKeyValue("hoverVisible").boolean);
    try std.testing.expect(dispatchWindowKey(workbench, &prefix));
    var show: ui.KeyEvent = .{ .key = .{ .char = 'i' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!hover.onKeyDown(&show));
    try std.testing.expect((try workbench.ensureGlobalService()).inChordMode());
    try std.testing.expect(keys.getContextKeyValue("hoverVisible").boolean);
    try std.testing.expect(dispatchWindowKey(workbench, &show));
    try std.testing.expect(keys.getContextKeyValue("hoverFocused").boolean);
    try workbench.commands.execute("editor.action.goToBottomHover");
    try workbench.commands.execute("editor.action.hideHover");
    try std.testing.expect(!keys.getContextKeyValue("hoverVisible").boolean);
    try std.testing.expect(!keys.getContextKeyValue("hoverFocused").boolean);
}

test "Workbench: close saved keeps dirty tabs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "dirty_saved_a.txt", "a");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "dirty_saved_b.txt", "b");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.group_actions.activateIndex(0);
    try workbench.activeTab().?.editor.insertText("x");
    try std.testing.expect(workbench.activeTab().?.editor.isDirty());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const pane = workbench.part.group_views.items[0];
    var down = ui.MouseEvent{
        .kind = .down,
        .x = pane.hits.items[0].start + 1,
        .y = pane.rect.y.snap(),
        .button = .right,
    };
    try std.testing.expect(dispatchDomPointer(workbench, &down));
    try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
    for (0..3) |_| try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .down }));
    var enter = ui.KeyEvent{ .key = .enter };
    _ = workbench.context_menu_service.handleKey(&enter);

    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expectEqualStrings("dirty_saved_a.txt", workbench.activeTab().?.input.getName());
    try std.testing.expect(workbench.activeTab().?.editor.isDirty());
}

test "Workbench: hiding the tab row reclaims it for content" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "hidden_tabs.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 50, 10);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const pane = workbench.part.group_views.items[0];
    pane.setBreadcrumbsVisible(false);
    pane.setTabsVisible(false);
    pane.layout();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const row = try workbench.ui_window.grid().rowText(allocator, pane.rect.y.snap());
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "hidden_tabs.txt") == null);
}

test "Workbench: the find bar reserves a view-zone row" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "find_zone.txt", "alpha\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const tab = workbench.activeTab().?;
    try tab.ensureControllers();
    const find = tab.editor.getContribution(RegisteredFind).?.widget();
    find.open();
    // The model-anchored zone is present before the next paint, rather than
    // being discovered by a top-inset comparison during Tab.paint.
    const zone = find.view_zone_id orelse return error.TestExpectedFindZone;
    try std.testing.expectEqual(@as(usize, 1), find.view_zone_height);
    try std.testing.expectEqual(@as(usize, 1), tab.editor.visibleRowOfViewLine(1).?);
    try std.testing.expectEqual(@as(usize, 0), tab.top_view_zone_rows);
    var saved = try tab.editor.saveViewState(allocator);
    defer saved.deinit(allocator);
    const find_json = (try saved.contributionsState.getJson(allocator, @import("../vs/editor/contrib/find/browser/findController.zig").FindController.ID)) orelse return error.MissingFindState;
    defer allocator.free(find_json);
    const find_state = try std.json.parseFromSlice(struct { widgetViewZoneVisible: bool, scrollTop: usize }, allocator, find_json, .{});
    defer find_state.deinit();
    try std.testing.expect(find_state.value.widgetViewZoneVisible);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const pane = workbench.part.group_views.items[0];
    const top = pane.rect.y.snap() + pane.chromeHeight();
    const row = try workbench.ui_window.grid().rowText(allocator, top + 1);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "alpha") != null);
    try std.testing.expectEqual(@as(usize, 0), tab.top_view_zone_rows);

    _ = tab.editor.scrollViewLines(3);
    try std.testing.expectEqualStrings(zone, find.view_zone_id.?);
    try std.testing.expect(!find.getViewState().widgetViewZoneVisible);
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(@as(usize, 0), tab.top_view_zone_rows);
    try tab.editor.restoreViewState(saved);
    try std.testing.expect(find.getViewState().widgetViewZoneVisible);
    try std.testing.expectEqual(@as(usize, 1), tab.editor.visibleRowOfViewLine(1).?);

    find.toggleReplace();
    try std.testing.expectEqualStrings(zone, find.view_zone_id.?);
    try std.testing.expectEqual(@as(usize, 2), find.view_zone_height);
    find.setAddExtraSpaceOnTop(false);
    try std.testing.expect(find.view_zone_id == null);
    try std.testing.expectEqual(@as(usize, 0), tab.editor.visibleRowOfViewLine(1).?);
    find.close();
}

test "Diff editor commands: each find overlay owns a real view zone on its model" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "find_diff.txt", "before\nline 2\nline 3\nline 4\nline 5\n");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{}, 120, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "before\nline 2\nline 3\nline 4\nline 5\n", "after\nline 2\nline 3\nline 4\nline 5\n", "Original", "Modified");
    const tab = wb.activeTab().?;
    const widget = tab.diff.?.widget;
    const original_model = widget.originalModel();
    const modified_model = widget.modifiedModel();
    try tab.ensureControllers();
    const modified = tab.editor.getContribution(RegisteredFind).?.widget();
    const original = tab.diff.?.widget.original_editor.getContribution(RegisteredFind).?.widget();
    widget.setFocus(.modified);
    try wb.commands.execute("actions.find");
    try std.testing.expect(modified.view_zone_id != null);
    try std.testing.expect(original.view_zone_id == null);
    try std.testing.expectEqual(@as(usize, 0), widget.modified_editor.top_inset_rows);
    widget.setFocus(.original);
    try wb.commands.execute("actions.find");
    try std.testing.expect(original.view_zone_id != null);
    try std.testing.expect(modified.view_zone_id != null);
    try std.testing.expectEqual(@as(usize, 0), widget.original_editor.top_inset_rows);
    modified.close();
    try std.testing.expect(modified.view_zone_id == null);
    try std.testing.expect(original.view_zone_id != null);
    try std.testing.expectEqual(original_model, widget.originalModel());
    try std.testing.expectEqual(modified_model, widget.modifiedModel());
}

test "startup sidebar visibility follows workspace state and stored layout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const WorkspaceState = @import("../vs/workbench/browser/layout.zig").Layout.WorkspaceState;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "README.md", "# Readme\n");
    defer allocator.free(path);
    const root = std.fs.path.dirname(path).?;
    const cases = [_]struct {
        folder: bool,
        saved: ?WorkspaceState = null,
        reset: bool = false,
        visible: bool,
    }{
        .{ .folder = false, .visible = false },
        .{ .folder = true, .visible = true },
        .{ .folder = false, .saved = .{ .@"workbench.sideBar.hidden" = false, .@"workbench.sidebar.activeviewletid" = "search" }, .visible = true },
        .{ .folder = true, .saved = .{ .@"workbench.sideBar.hidden" = true }, .visible = false },
        .{ .folder = false, .saved = .{}, .visible = false },
        .{ .folder = true, .saved = .{}, .visible = true },
        .{ .folder = false, .saved = .{ .@"workbench.sideBar.hidden" = false }, .reset = true, .visible = false },
        .{ .folder = true, .saved = .{ .@"workbench.sideBar.hidden" = true }, .reset = true, .visible = true },
    };
    for (cases) |case| {
        const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 24, .{
            .initial_workspace_folders = if (case.folder) &.{root} else &.{},
            .reset_layout = case.reset,
        }, null);
        defer window.deinit();
        const wb = window.workbench;
        try wb.prepareSidebarFromWorkspace();
        // Layout decides which view to create. Reserving the sidebar's
        // width must not start a directory listing in a hidden Explorer.
        try std.testing.expect(wb.explorer.view == null);
        try std.testing.expect(wb.pane_composite_api.getActivePaneComposite(.sidebar) == null);
        try wb.layout.initializeSidebarVisibility(case.saved);
        try std.testing.expectEqual(case.visible, wb.geometry().sidebarShown());
        try wb.openPath(path);
        try wb.layout.restoreParts(case.saved, &wb.part.when_restored);
        try std.testing.expectEqual(case.visible, wb.geometry().sidebarShown());
        if (case.visible) {
            const expected = if (!case.reset and case.saved != null) case.saved.?.@"workbench.sidebar.activeviewletid" orelse "explorer" else "explorer";
            try std.testing.expectEqualStrings(expected, wb.pane_composite_api.getActivePaneComposite(.sidebar).?.id);
            try std.testing.expectEqual(std.mem.eql(u8, expected, "explorer"), wb.explorer.view != null);
        } else {
            try std.testing.expect(wb.pane_composite_api.getActivePaneComposite(.sidebar) == null);
            try std.testing.expect(wb.explorer.view == null);
        }
        try std.testing.expectEqualStrings("README.md", wb.activeTab().?.input.getName());
    }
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

test "Workbench: markdown preview to the side uses an ordinary editor group and sash" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "source.md", "# First");
    defer allocator.free(path);
    const other = try seedFile(allocator, io, &tmp, "other.md", "# Second");
    defer allocator.free(other);

    for ([_]bool{ false, true }) |borders| {
        const wb_window = try TestWindow.init(allocator, io, &.{path}, 100, 22);
        const wb = wb_window.workbench;
        defer wb_window.deinit();
        wb.setCellBorders(borders);
        const source_group = wb.activePane().?;
        const source = source_group.activeTab().?;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try renderFrame(wb, &out.writer);
        const action = source_group.toolbar_hits.items[0];
        try std.testing.expectEqualStrings("markdown.showPreviewToSide", action.id);
        var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = action.start, .y = source_group.rect.y.snap() };
        try std.testing.expect(dispatchDomPointer(wb, &click));
        try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
        const target = wb.activePane().?;
        const preview = target.activeTab().?;
        try std.testing.expect(target != source_group and preview != source);
        try std.testing.expectEqualStrings("Preview source.md", preview.input.getName());
        try std.testing.expectEqualStrings("markdown.preview", preview.input.editor_id.?);
        try std.testing.expect(source.markdown_preview == null);
        try std.testing.expectEqual(source.editor, terminal_markdown_preview.fromTab(preview).?.editor);
        const boundary = source_group.rect.right().snap();
        const y = source_group.rect.y.snap() + source_group.chromeHeight() + 1;
        try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = boundary, .y = y });
        try std.testing.expect(wb.part.active_sash == wb.part.root);
        try dispatchWindowPointer(wb, .{ .kind = .move, .x = boundary + 6, .y = y });
        try dispatchWindowPointer(wb, .{ .kind = .up, .x = boundary + 6, .y = y });
        try std.testing.expectEqual(boundary + 6, source_group.rect.right().snap());
        try renderFrame(wb, &out.writer);
        try std.testing.expectEqual(target.rect.w.snap(), terminal_markdown_preview.fromTab(preview).?.width);

        try wb.commands.execute("markdown.showSource");
        try std.testing.expectEqual(source_group, wb.activePane().?);
        try source.editor.insertText("LiveEdit");
        while (wb.window_events.nextTimeout(time_compat.milliTimestamp(std.testing.io) + 350, 1) == 0) _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io) + 350);
        try renderFrame(wb, &out.writer);
        const rendered = try terminal_markdown_preview.fromTab(preview).?.body.element.?.textContentAlloc(allocator);
        defer allocator.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "LiveEdit") != null);
        try wb.openPath(other);
        try std.testing.expectEqualStrings("Preview other.md", preview.input.getName());
        try wb.commands.execute("markdown.showPreviewToSide");
        try std.testing.expectEqual(preview, wb.activeTab().?);
        try std.testing.expectEqual(@as(usize, 1), target.count());
        // Closing the active source retargets the unlocked panel to the
        // remaining Markdown tab, just like selecting it explicitly.
        try wb.markdown_previews.showSource();
        _ = try wb.closeActive();
        wb.service.activateGroup(target.group);
        try wb.commands.execute("workbench.action.focusActiveEditorGroup");
        try std.testing.expectEqualStrings("Preview source.md", preview.input.getName());
        try wb.markdown_previews.showSource();
        try std.testing.expect(wb.activeTab().?.file_input != null);
        wb.service.activateGroup(target.group);
        try wb.commands.execute("workbench.action.focusActiveEditorGroup");
        _ = try wb.closeActive();
        try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
        try std.testing.expect(wb.activeTab().?.isMarkdown());
    }
}

test "Workbench: markdown side preview reuses a group below and survives closing its only source" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "persist.md", "# Heading");
    defer allocator.free(path);
    const wb_window = try TestWindow.init(allocator, io, &.{path}, 100, 32);
    const wb = wb_window.workbench;
    defer wb_window.deinit();
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{\"workbench.editor.openSideBySideDirection\":\"down\"}");
    defer allocator.free(settings);
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();
    const source_group = wb.activePane().?;
    const below = try wb.group_actions.newEmptyGroup(.DOWN);
    wb.service.activateGroup(source_group.group);
    try wb.commands.execute("workbench.action.focusActiveEditorGroup");
    const ctrl_k = ui.KeyEvent{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
    const v = ui.KeyEvent{ .key = .{ .char = 'v' } };
    try std.testing.expect(dispatchWindowKey(wb, &ctrl_k));
    try std.testing.expect((try wb.ensureGlobalService()).inChordMode());
    try std.testing.expect(dispatchWindowKey(wb, &v));
    try std.testing.expectEqualStrings("markdown.showPreviewToSide", (try wb.ensureGlobalService()).lastCommand() orelse "<none>");
    try std.testing.expectEqual(below, wb.activePane().?);
    try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
    const preview = wb.activeTab().?;
    try wb.markdown_previews.showSource();
    const document = wb.activeTab().?.editor.model;
    _ = try wb.closeActive();
    try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
    try std.testing.expectEqual(preview, wb.activeTab().?);
    try std.testing.expectEqual(document, terminal_markdown_preview.fromTab(preview).?.source_document.model);
    try wb.markdown_previews.showSource();
    try std.testing.expect(wb.activeTab().?.isMarkdown());
    try std.testing.expectEqual(document, wb.activeTab().?.editor.model);
}

test "Workbench: breadcrumb symbol filtering survives editor group focus changes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "focus.ts", "one\ntwo");
    defer allocator.free(path);
    const settings = try seedFile(allocator, io, &tmp, "settings.json",
        \\{"breadcrumbs.filePath":"off","breadcrumbs.showFunctions":false}
    );
    defer allocator.free(settings);

    const Symbols = struct {
        fn provide(_: *anyopaque, arena: Allocator, _: ITextModel, _: CancellationToken) ![]languages.DocumentSymbol {
            return arena.dupe(languages.DocumentSymbol, &.{
                .{ .name = "VisibleClass", .kind = 5, .range = Range.init(1, 1, 1, 4), .selection_range = Range.init(1, 1, 1, 4) },
                .{ .name = "HiddenFunction", .kind = 12, .range = Range.init(2, 1, 2, 4), .selection_range = Range.init(2, 1, 2, 4) },
            });
        }
    };

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try eventuallyContributions(workbench);
    try workbench.setUserSettingsPaths(&.{settings});
    try workbench.language_extensions.enable();
    const registration = try workbench.language_extensions.features.?.document_symbol_provider.register(.{ .language = "*" }, .{
        .context = workbench,
        .provide_document_symbols = Symbols.provide,
    });
    defer registration.dispose();

    const first = workbench.activePane().?;
    try workbench.commands.execute("workbench.action.splitEditorRight");
    const second = workbench.activePane().?;
    try std.testing.expect(first != second);
    try second.activeTab().?.editor.setCursorPosition(Position.init(2, 1));
    workbench.service.activateGroup(first.group);
    try workbench.commands.execute("workbench.action.focusActiveEditorGroup");

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_]*GroupPane{ second, first }) |pane| {
        try workbench.commands.execute("workbench.action.navigateEditorGroups");
        try std.testing.expectEqual(pane, workbench.activePane().?);
        try renderFrame(workbench, &out.writer);
        const row = try workbench.ui_window.grid().rowText(allocator, 1);
        defer allocator.free(row);
        try std.testing.expect(std.mem.indexOf(u8, row, "VisibleClass") != null);
        try std.testing.expect(std.mem.indexOf(u8, row, "HiddenFunction") == null);
    }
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
    workbench.ensureConfigurationReady();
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
    workbench.ensureConfigurationReady();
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
        try std.testing.expectEqual(expected_highlight, cells.bg[background_at]);
        if (borders) {
            const stroke = cells.borderSetAt(x, y).strokeAt(ui.cell_border.Segment.top) orelse return error.MissingSashStroke;
            try std.testing.expectEqual(@as(u8, 64), stroke.width);
            try std.testing.expectEqual(expected_highlight, ui.cell.packColor(stroke.color.rgb));
        } else {
            try std.testing.expectEqual(expected_bg, cells.fg[at]);
        }

        try dispatchWindowPointer(workbench, .{ .kind = .down, .x = x, .y = y, .button = .left });
        try renderFrame(workbench, &out.writer);
        try std.testing.expectEqual(expected_highlight, cells.bg[background_at]);
        if (borders) {
            const stroke = cells.borderSetAt(x, y).strokeAt(ui.cell_border.Segment.top) orelse return error.MissingSashStroke;
            try std.testing.expectEqual(expected_highlight, ui.cell.packColor(stroke.color.rgb));
        } else {
            try std.testing.expectEqual(@as(u32, '─'), cells.cluster[at]);
            try std.testing.expectEqual(expected_bg, cells.fg[at]);
        }

        try dispatchWindowPointer(workbench, .{ .kind = .up, .x = x, .y = y, .button = .left });
        try std.testing.expectEqual(ui.Pointer.ns_resize, workbench.pointerShape());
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

test "Workbench: zen mode applies configuration changes while active" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "zen_config.txt", "alpha\nbeta\n");
    defer allocator.free(path);

    var settings_file = try tmp.dir.createFile(io, "zen-live-settings.json", .{});
    try settings_file.writeStreamingAll(io, "{}");
    settings_file.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/zen-live-settings.json", .{buffer[0..root_len]});
    defer allocator.free(settings_path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});
    try workbench.setUserConfigurationValue("editor.lineNumbers", .{ .string = "relative" });

    const tab = workbench.activeTab().?;
    try std.testing.expectEqual(editor_options.RenderLineNumbersType.Relative, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);

    try std.testing.expect(workbench.notification_api.getFilter(null) == .OFF);
    try workbench.toggleZenMode(false, false);
    try std.testing.expect(workbench.notification_api.getFilter(null) == .ERROR);
    try workbench.setUserConfigurationValue("zenMode.silentNotifications", .{ .bool = false });
    try std.testing.expect(workbench.notification_api.getFilter(null) == .OFF);
    try workbench.setUserConfigurationValue("zenMode.silentNotifications", .{ .bool = true });
    try std.testing.expect(workbench.notification_api.getFilter(null) == .ERROR);
    try workbench.setUserConfigurationValue("workbench.notifications.position", .{ .string = "bottom-left" });
    try std.testing.expect(workbench.core.notification_controller.?.position == .bottom_left);
    try std.testing.expectEqual(editor_options.RenderLineNumbersType.Off, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
    try std.testing.expect(workbench.layout.isMainEditorCentered());
    try std.testing.expect(!workbench.geometry().statusBarVisible());
    try std.testing.expect(!workbench.activity_bar_part.visible);

    try workbench.setUserConfigurationValue("zenMode.hideLineNumbers", .{ .bool = false });
    try std.testing.expectEqual(editor_options.RenderLineNumbersType.Relative, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);

    try workbench.setUserConfigurationValue("zenMode.hideStatusBar", .{ .bool = false });
    try std.testing.expect(workbench.geometry().statusBarVisible());

    try workbench.setUserConfigurationValue("zenMode.hideActivityBar", .{ .bool = false });
    try std.testing.expect(workbench.activity_bar_part.visible);

    const rail = &workbench.activity_bar_part;
    const normal = rail.minimumWidth();
    try workbench.setUserConfigurationValue("workbench.activityBar.compact", .{ .bool = true });
    try std.testing.expectEqual(@TypeOf(rail.*).compact_width, rail.minimumWidth());
    try std.testing.expectEqual(rail.minimumWidth(), rail.maximumWidth());
    try workbench.setUserConfigurationValue("workbench.activityBar.compact", .{ .bool = false });
    try std.testing.expectEqual(normal, rail.minimumWidth());

    try workbench.setUserConfigurationValue("zenMode.centerLayout", .{ .bool = false });
    try std.testing.expect(!workbench.layout.isMainEditorCenteredEffective());

    try workbench.toggleZenMode(false, false);
    try std.testing.expect(!workbench.layout.isZenModeActive());
    try std.testing.expect(workbench.notification_api.getFilter(null) == .OFF);
    try std.testing.expectEqual(editor_options.RenderLineNumbersType.Relative, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
    try std.testing.expect(workbench.geometry().statusBarVisible());
    try std.testing.expect(workbench.activity_bar_part.visible);

    // Exiting zen uses the current workbench preference, including an edit
    // made after entry while the status bar was temporarily hidden.
    try workbench.notification_api.setFilter(.{ .global = .ERROR });
    try workbench.commands.execute(zen_mode_contribution.toggle_zen_mode_id);
    try workbench.setUserConfigurationValue("workbench.statusBar.visible", .{ .bool = false });
    try workbench.commands.execute(zen_mode_contribution.exit_zen_mode_id);
    try std.testing.expect(workbench.notification_api.getFilter(null) == .ERROR);
    try std.testing.expect(!workbench.geometry().statusBarVisible());
}

test "Workbench: centered layout narrows and centers the editor part" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "centered.txt", "alpha\n");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const area = workbench.part.base.bounds.?;
    try workbench.commands.execute("workbench.action.toggleCenteredLayout");
    try std.testing.expect(workbench.layout.isMainEditorCentered());
    try std.testing.expect(workbench.layout.isMainEditorCenteredEffective());
    const centered = workbench.part.viewport;
    try std.testing.expect(centered.floatW() < area.floatW());
    try std.testing.expect(centered.floatX() > area.floatX());
    var rendered: std.Io.Writer.Allocating = .init(allocator);
    defer rendered.deinit();
    try renderFrame(workbench, &rendered.writer);
    const pane_rect = workbench.activePane().?.rect;
    try std.testing.expect(pane_rect.floatX() >= centered.floatX());
    try std.testing.expect(pane_rect.floatX() + pane_rect.floatW() <= centered.floatX() + centered.floatW());

    _ = try workbench.group_actions.newEmptyGroup(.DOWN);
    try std.testing.expect(workbench.layout.isMainEditorCenteredEffective());
    _ = try workbench.group_actions.newEmptyGroup(.RIGHT);
    try std.testing.expect(workbench.layout.isMainEditorCentered());
    try std.testing.expect(!workbench.layout.isMainEditorCenteredEffective());
    workbench.part.arrangeGroups(.MAXIMIZE);
    try std.testing.expect(workbench.layout.isMainEditorCenteredEffective());
    workbench.part.restoreGroupSizes();
    try std.testing.expect(!workbench.layout.isMainEditorCenteredEffective());

    try workbench.commands.execute("workbench.action.toggleCenteredLayout");
    try std.testing.expect(!workbench.layout.isMainEditorCentered());
    try std.testing.expectEqual(area.floatW(), workbench.part.viewport.floatW());
}

test "Workbench: Settings Manage gear moves to the title bar with the horizontal activity bar" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".vscode");
    const path = try seedFile(allocator, io, &tmp, "top_bar.txt", "alpha\n");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const profile = try seedFile(allocator, io, &tmp, ".vscode/profile.json", "{\"workbench.activityBar.location\": \"top\"}");
    defer allocator.free(profile);
    try workbench.setUserSettingsPaths(&.{profile});
    try setWideSidebar(workbench);
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);

    // The rail is gone and the side bar takes the left column.
    try std.testing.expectEqual(@as(usize, 0), ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w));
    try std.testing.expect(workbench.sidebar_part.shouldShowCompositeBar());
    try std.testing.expectEqual(@as(usize, 29), workbench.part.base.bounds.?.x.snap());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    // The title toolbar is above the sidebar composite bar and title.
    const grid = workbench.ui_window.grid();
    try std.testing.expectEqual(@as(u32, 'E'), grid.cluster[grid.index(1, 1)]);
    try std.testing.expectEqual(@as(u32, 'F'), grid.cluster[grid.index(4, 1)]);
    const title_row = try grid.rowText(allocator, 2);
    defer allocator.free(title_row);
    try std.testing.expect(std.mem.indexOf(u8, title_row, "EXPLORER") != null);
    // The tree is the first thing below the title (`.vscode` sorts first).
    var found_file = false;
    for (3..6) |row| {
        const content_row = try workbench.ui_window.grid().rowText(allocator, row);
        defer allocator.free(content_row);
        if (std.mem.indexOf(u8, content_row, "top_bar.txt") != null) found_file = true;
    }
    try std.testing.expect(found_file);

    // Clicking a composite bar item switches the view container.
    var search_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = 4, .y = 1 };
    try dispatchWindowPointer(workbench, search_click);
    try std.testing.expectEqual(@as(usize, 0), workbench.activeActivity());
    search_click.kind = .up;
    try dispatchWindowPointer(workbench, search_click);
    try std.testing.expectEqual(@as(usize, 1), workbench.activeActivity());

    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    const search_title = try workbench.ui_window.grid().rowText(allocator, 2);
    defer allocator.free(search_title);
    try std.testing.expect(std.mem.indexOf(u8, search_title, "SEARCH") != null);

    for ([_][]const u8{ "top", "bottom" }) |position| {
        if (std.mem.eql(u8, position, "bottom")) {
            try workbench.configuration_api.updateResourceValue("workbench.activityBar.location", .{ .string = position }, .{}, .USER);
        }
        try std.testing.expectEqualStrings(position, @tagName(workbench.sidebar_part.activity_bar_position));
        try workbench.setSidebarVisible(false);
        try renderFrame(workbench, &out.writer);
        const action = workbench.titlebar_part.manageRect();
        try std.testing.expectEqual(@as(f64, 70), action.floatRight());
        const gear_row = try workbench.ui_window.grid().rowText(allocator, 0);
        defer allocator.free(gear_row);
        try std.testing.expect(std.mem.indexOf(u8, gear_row, "⚙") != null);
        var manage = ui.MouseEvent{ .kind = .down, .button = .left, .x = 68, .y = 0 };
        _ = try workbench.ui_window.dispatchMouseAt(&manage);
        try chooseContextMenuItem(workbench, "Settings");
        try std.testing.expectEqualStrings("Settings", workbench.activeTab().?.input.getName());

        // The Settings modal covers the title bar. Dismiss it before testing
        // the other activity bar location, just as the app's input loop does.
        try renderFrame(workbench, &out.writer);
        const backdrop = workbench.part.modal.backdrop.?;
        try std.testing.expect(backdrop.hasClass(@import("../vs/workbench/browser/parts/editor/media/modalEditorPart_css.zig").Class.monaco_modal_editor_block));
        try std.testing.expectEqual(backdrop, (try workbench.ui_window.elementFromPoint(68, 0)).?);
        const dismiss = ui.MouseEvent{ .kind = .down, .button = .left, .x = 68, .y = 0 };
        try std.testing.expect(!workbench.titlebar_part.base.parent.?.contains(backdrop));
        try dispatchWindowPointer(workbench, dismiss);
        try std.testing.expect(workbench.part.modal.view == null);
    }
}

test "Workbench: titlebar Manage gear hovers and opens its menu below the icon" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".vscode");
    const path = try seedFile(allocator, io, &tmp, "title_gear.txt", "alpha\n");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const profile = try seedFile(allocator, io, &tmp, ".vscode/profile.json", "{\"workbench.activityBar.location\": \"top\"}");
    defer allocator.free(profile);
    try workbench.setUserSettingsPaths(&.{profile});
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const action = workbench.titlebar_part.manageRect();
    try std.testing.expectEqual(@as(f64, 70), action.floatRight());
    const gear_x = action.x.snap() + 1;
    const idle_background = workbench.ui_window.grid().bg[workbench.ui_window.grid().index(gear_x, 0)];

    // Hovering the gear paints the toolbar hover background and pointer shape.
    var move = ui.MouseEvent{ .kind = .move, .x = gear_x, .y = 0 };
    _ = try workbench.ui_window.dispatchMouseAt(&move);
    try std.testing.expectEqual(ui.Pointer.pointer, (try workbench.ui_window.pointerAt(move.x, move.y)).?);
    try renderFrame(workbench, &out.writer);
    const hovered_background = workbench.ui_window.grid().bg[workbench.ui_window.grid().index(gear_x, 0)];
    try std.testing.expect(hovered_background != idle_background);

    // Leaving the gear clears the background again.
    move.x = 1;
    _ = try workbench.ui_window.dispatchMouseAt(&move);
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(idle_background, workbench.ui_window.grid().bg[workbench.ui_window.grid().index(gear_x, 0)]);

    // The menu opens below the gear instead of covering its title-bar row.
    var manage = ui.MouseEvent{ .kind = .down, .button = .left, .x = gear_x, .y = 0 };
    _ = try workbench.ui_window.dispatchMouseAt(&manage);
    const popup = workbench.context_menu_service.current.?.popup.?;
    try renderFrame(workbench, &out.writer);
    const menu = workbench.ui_window.grid();
    try std.testing.expectEqual(@as(u32, '⚙'), menu.cluster[menu.index(gear_x, 0)]);
    try std.testing.expectEqual(action.y.snap() + 1, popup.levels.items[0].rect.y);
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
    wb.ensureConfigurationReady();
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
    wb.ensureConfigurationReady();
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
    wb.ensureConfigurationReady();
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
    wb.ensureConfigurationReady();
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
    wb.ensureConfigurationReady();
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

test "Workbench: panel positions, alignment and orthogonal sash sizes follow Layout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "panel-position.txt", "editor-position-content");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const window = try TestWindow.init(allocator, io, &.{path}, 100, 26);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    _ = try wb.openPanelContainer(PROBLEMS_CONTAINER_ID);
    try wb.layout_api.setSize(.panel, .{ .height = 6 });
    try wb.commands.execute("workbench.action.positionPanelTop");
    var rects = wb.geometry().workbenchGridLayout();
    try std.testing.expectEqual(@as(f64, 6), rects.panel.floatH());
    try std.testing.expectEqual(rects.panel.floatBottom(), rects.editor.floatY());
    try std.testing.expectEqual(rects.panel.floatW(), rects.editor.floatW());
    try std.testing.expectEqual(.top, wb.panel_part.getPosition());
    wb.focusEditor();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const cursor = terminal_workbench.cursorCell(wb) orelse return error.TestExpectedCursor;
    try std.testing.expect(cursor.row >= rects.editor.y.snap());
    try wb.commands.execute("workbench.action.positionPanelRight");
    try wb.layout_api.setSize(.panel, .{ .width = 24 });
    rects = wb.geometry().workbenchGridLayout();
    try std.testing.expectEqual(rects.editor.right(), rects.panel.x);
    try std.testing.expectEqual(@as(f64, 24), rects.panel.floatW());
    try std.testing.expectEqual(rects.editor.floatH(), rects.panel.floatH());
    const x = rects.panel.x.snap();
    const y = rects.panel.y.snap() + 4;
    try std.testing.expectEqual(@import("../vs/workbench/browser/layout.zig").WorkbenchGrid.Sash.panel, wb.layout.workbench_grid.sashes.target(try wb.ui_window.elementFromPoint(x, y)).?);
    try std.testing.expectEqual(ui.Pointer.ew_resize, (try wb.ui_window.pointerAt(x, y)).?);
    try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = x, .y = y });
    try dispatchWindowPointer(wb, .{ .kind = .move, .button = .left, .x = x - 3, .y = y });
    try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = x - 3, .y = y });
    try std.testing.expectEqual(@as(f64, 27), wb.geometry().workbenchGridLayout().panel.floatW());
    try wb.commands.execute("workbench.action.positionPanelLeft");
    rects = wb.geometry().workbenchGridLayout();
    try std.testing.expectEqual(rects.panel.floatRight(), rects.editor.floatX());
    try std.testing.expectEqual(@as(f64, 27), rects.panel.floatW());
    try wb.commands.execute("workbench.action.positionPanelBottom");
    rects = wb.geometry().workbenchGridLayout();
    try std.testing.expectEqual(@as(f64, 6), rects.panel.floatH());
    try wb.commands.execute("workbench.action.alignPanelJustify");
    rects = wb.geometry().workbenchGridLayout();
    try std.testing.expectEqual(rects.sidebar.floatX(), rects.panel.floatX());
    try std.testing.expectEqual(rects.editor.right(), rects.panel.right());
    try std.testing.expectEqual(rects.editor.bottom(), rects.sidebar.bottom());
    const keys = wb.context_keys.interface();
    try std.testing.expectEqualStrings("justify", keys.getContextKeyValue("panelAlignment").string);
    try std.testing.expectEqualStrings("bottom", keys.getContextKeyValue("panelPosition").string);
    const profile = wb.layout.profileState();
    try std.testing.expectEqual(@as(?usize, 27), profile.@"panel.lastNonMaximizedWidth");
    try std.testing.expectEqual(@as(?usize, 6), profile.@"panel.lastNonMaximizedHeight");
    try wb.commands.execute("workbench.action.alignPanelCenter");
    try wb.commands.execute("workbench.action.toggleMaximizedPanel");
    try std.testing.expect(wb.layout_api.isPanelMaximized());
    try wb.commands.execute("workbench.action.alignPanelLeft");
    try std.testing.expect(!wb.layout_api.isPanelMaximized());
    try std.testing.expect(wb.layout_api.isVisible(.editor));
    try wb.commands.execute("workbench.action.positionPanelRight");
    try wb.commands.execute("workbench.action.toggleMaximizedPanel");
    try std.testing.expect(wb.layout_api.isPanelMaximized());
    try wb.commands.execute("workbench.action.positionPanelTop");
    try std.testing.expect(!wb.layout_api.isPanelMaximized());
    try std.testing.expectEqual(@as(f64, 6), wb.geometry().workbenchGridLayout().panel.floatH());
}

test "Workbench: maximize panel hides editor and restores remembered height and visibility" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "panel-max.txt", "editor-only-content");
    defer allocator.free(path);
    const settings = try seedFile(allocator, io, &tmp, "panel-settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    _ = try wb.openPanelContainer(PROBLEMS_CONTAINER_ID);
    try wb.layout_api.setSize(.panel, .{ .height = 8 });
    const before = wb.geometry().panelHeight();
    try wb.commands.execute("workbench.action.toggleMaximizedPanel");
    try std.testing.expect(wb.layout_api.isPanelMaximized());
    const keys = wb.context_keys.interface();
    try std.testing.expect(keys.getContextKeyValue("panelMaximized").boolean);
    try std.testing.expect(!keys.getContextKeyValue("mainEditorAreaVisible").boolean);
    try std.testing.expect(!wb.layout_api.isVisible(.editor));
    try std.testing.expectEqual(wb.geometry().workbenchRows(), wb.geometry().panelHeight());
    try std.testing.expectEqual(@as(usize, 0), wb.layout_api.getSize(.editor).height);
    try std.testing.expectEqual(Focus.panel, wb.focus);
    try std.testing.expect(wb.panel_part.hasCompositeFocus(PROBLEMS_CONTAINER_ID));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const frame = try frameText(allocator, wb.ui_window.grid());
    defer allocator.free(frame);
    try std.testing.expect(std.mem.indexOf(u8, frame, "editor-only-content") == null);
    try wb.commands.execute("workbench.action.toggleMaximizedPanel");
    try std.testing.expect(wb.layout_api.isVisible(.editor));
    try std.testing.expectEqual(before, wb.geometry().panelHeight());
    try wb.commands.execute("workbench.action.toggleMaximizedPanel");
    try wb.commands.execute("workbench.action.closePanel");
    try std.testing.expect(wb.layout_api.isVisible(.editor));
    try std.testing.expect(!wb.layout_api.isVisible(.panel));
    _ = try wb.openPanelContainer(PROBLEMS_CONTAINER_ID);
    try std.testing.expect(wb.layout_api.isPanelMaximized());
    try wb.commands.execute("workbench.action.closePanel");
    try wb.setUserConfigurationValue("workbench.panel.opensMaximized", .{ .string = "never" });
    _ = try wb.openPanelContainer(PROBLEMS_CONTAINER_ID);
    try std.testing.expect(!wb.layout_api.isPanelMaximized());
    try std.testing.expectEqual(before, wb.geometry().panelHeight());
}

test "Workbench: closing the side bar keeps the activity bar" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "rail_closed.txt", "alpha\n");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    const grid = workbench.ui_window.grid();
    try std.testing.expectEqual(@as(u32, 'E'), grid.cluster[grid.index(1, 1)]);

    _ = try workbench.commands.execute("workbench.action.closeSidebar");
    try std.testing.expect(!workbench.sidebar_part.isVisible());
    try std.testing.expect(workbench.sidebar_part.activePaneComposite() == null);
    try std.testing.expectEqualStrings("explorer", workbench.sidebar_part.pane.last_active_id.?);
    try std.testing.expectEqual(@as(usize, 3), workbench.part.base.bounds.?.x.snap());

    // The activity bar stays visible and clickable while the side bar is
    // closed; an entry click reveals the side bar again.
    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    const closed_grid = workbench.ui_window.grid();
    try std.testing.expectEqual(@as(u32, 'E'), closed_grid.cluster[closed_grid.index(1, 1)]);
    try clickActivity(workbench, 1);
    try std.testing.expect(workbench.sidebar_part.isVisible());

    try workbench.showActivity(1);
    try std.testing.expectEqualStrings("search", workbench.sidebar_part.activePaneComposite().?.id);
    _ = try workbench.commands.execute("workbench.action.closeSidebar");
    try std.testing.expect(workbench.sidebar_part.activePaneComposite() == null);
    _ = try workbench.commands.execute("workbench.action.focusSideBar");
    try std.testing.expectEqualStrings("search", workbench.sidebar_part.activePaneComposite().?.id);
    try std.testing.expect(workbench.sidebar_part.isVisible());
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);

    // The owner navigation actions use Layout's visible grid neighbors; they
    // leave an editor group at the outer edge and return to its last focus.
    try workbench.commands.execute("workbench.action.navigateRight");
    try std.testing.expectEqual(Focus.editor, workbench.focus);
    try workbench.commands.execute("workbench.action.navigateLeft");
    try std.testing.expectEqual(Focus.sidebar, workbench.focus);
}

test "Workbench: status bar escape clears the hover tooltip" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "status_escape.txt", "alpha");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const part = workbench.statusbar.main_part;
    const entry = part.model.entries()[0];
    workbench.focusStatusBar();
    part.setHovered(entry.handle);
    try std.testing.expect(part.hovered != null);

    _ = try workbench.ensureGlobalService();
    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
    try std.testing.expect(part.hovered == null);
}

test "Workbench: external file changes reload clean editors only" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "external.txt", "before");
    defer allocator.free(path);
    const absolute = try tmp.dir.realPathFileAlloc(io, "external.txt", allocator);
    defer allocator.free(absolute);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const tab = workbench.activeTab().?;

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "after" });
    workbench.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = absolute }});
    var reload_guard: usize = 0;
    while (workbench.editor_opening.reload_jobs.items.len != 0 and reload_guard < 2000) : (reload_guard += 1) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(reload_guard < 2000);
    var reloaded = try tab.editor.model.getValue(.TextDefined, true);
    defer reloaded.deinit();
    try std.testing.expectEqualStrings("after", reloaded.items);

    // Dirty editors keep the in-memory content.
    try tab.editor.insertText("local ");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "external" });
    workbench.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = absolute }});
    var preserved = try tab.editor.model.getValue(.TextDefined, true);
    defer preserved.deinit();
    try std.testing.expectEqualStrings("local after", preserved.items);
    try std.testing.expect(tab.editor.hasConflict());
    try std.testing.expect(std.mem.indexOf(u8, tab.editor.message(), "Conflict") != null);
    try std.testing.expectError(error.FileModifiedSince, tab.editor.save());
    try std.testing.expect(tab.editor.isDirty());
    const disk_text = try tmp.dir.readFileAlloc(io, "external.txt", allocator, .unlimited);
    defer allocator.free(disk_text);
    try std.testing.expectEqualStrings("external", disk_text);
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

test "duplicate tab names with identical parent names show their distinguishing directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const left = try seedFile(allocator, io, &tmp, "left/src/main.txt", "left");
    defer allocator.free(left);
    const right = try seedFile(allocator, io, &tmp, "right/src/main.txt", "right");
    defer allocator.free(right);
    const workbench_window = try TestWindow.init(allocator, io, &.{ left, right }, 180, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    try renderFrame(workbench, &writer.writer);
    const title_y = ui.cell.snap(workbench.part.activeView().?.rect.floatY());
    const titles = try workbench.ui_window.grid().rowText(allocator, title_y);
    defer allocator.free(titles);
    try std.testing.expect(std.mem.indexOf(u8, titles, "left") != null);
    try std.testing.expect(std.mem.indexOf(u8, titles, "right") != null);
    _ = try workbench.closeActive();
    try renderFrame(workbench, &writer.writer);
    const remaining = try workbench.ui_window.grid().rowText(allocator, title_y);
    defer allocator.free(remaining);
    try std.testing.expect(std.mem.indexOf(u8, remaining, "main.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, remaining, "left") == null);
    try std.testing.expect(std.mem.indexOf(u8, remaining, "right") == null);
}

test "Workbench: terminal editor moves the live instance between hosts and closes it once" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workbench_window = try TestWindow.init(allocator, io, &.{}, 96, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
    try workbench.terminal_controller.attachService(service);
    workbench.commands.execute(terminal_ids.new) catch |err| switch (err) {
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };
    const instance = service.active().?;
    const doc = workbench.ui_window.document();
    const view = &workbench.terminal_controller.tabbed_view;
    var inputs: usize = 0;
    const listener = try instance.onDidInputData.?.listenSignal(&inputs, struct {
        fn count(n: *usize) !void {
            n.* += 1;
        }
    }.count);
    const key = ui.KeyEvent{ .key = .{ .char = 'x' } };
    try std.testing.expect(view.terminals.element != null and doc.focusedElement() == view.terminals.element);
    try std.testing.expect(dispatchWindowKey(workbench, &key));
    try std.testing.expectEqual(@as(usize, 1), inputs);
    instance.emulator.feed("session state");
    try workbench.commands.execute(terminal_ids.move_to_editor);
    const pane = workbench.activePane().?;
    const tab = pane.activeTab().?;
    try std.testing.expect(tab.element != null and doc.focusedElement() == tab.element);
    try std.testing.expect(dispatchWindowKey(workbench, &key));
    try std.testing.expectEqual(@as(usize, 2), inputs);
    try std.testing.expectEqual(instance, @import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input).?);
    try std.testing.expectEqual(@as(usize, 0), service.count());
    try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());
    const keys = &workbench.context_keys;
    try std.testing.expect(keys.getValue("terminalEditorActive").boolean);
    try std.testing.expectEqualStrings("vscode-terminal", keys.getValue("resourceScheme").string);
    try std.testing.expect(keys.getValue("terminalFocus").boolean);
    try std.testing.expectEqual(@as(f64, 1), keys.getValue("terminalCount").number);
    try std.testing.expectEqual(@as(f64, 0), keys.getValue("terminalGroupCount").number);
    try std.testing.expectEqual(instance, workbench.terminal_controller.focusedTerminal().?);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(1, pane.toolbar_hits.items.len);
    try std.testing.expectEqualStrings(terminal_ids.editor_same_group, pane.toolbar_hits.items[0].id);
    try std.testing.expect(pane.toolbar_hits.items[0].dropdown_start != null);
    try std.testing.expectEqualStrings(terminal_ids.split, pane.title_control.primaryActions()[0].alt.?.id());
    const line = try workbench.ui_window.grid().rowText(allocator, pane.rect.y.snap() + pane.chromeHeight());
    defer allocator.free(line);
    try std.testing.expect(std.mem.indexOf(u8, line, "session state") != null);
    const caret = workbench.ui_window.textCursor() orelse return error.MissingTerminalEditorCaret;
    try std.testing.expectEqual(ui.screen.CursorShape.block, caret.shape);
    try std.testing.expectEqual(pane.rect.y.snap() + pane.chromeHeight(), caret.row);
    try std.testing.expectEqual(pane.rect.x.snap() + "session state".len, caret.col);
    try std.testing.expect(doc.text_cursor.?.owner == tab.element.?);

    // The same element receives reports after repaint. Moving back to
    // the panel must detach the old listener even if its node is retained.
    const element = tab.element.?.retain();
    defer element.release();
    try renderFrame(workbench, &out.writer);
    try std.testing.expectEqual(element, tab.element.?);
    instance.emulator.feed("\x1b[?1000h");
    var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = pane.rect.x.snap() + 1, .y = pane.rect.y.snap() + pane.chromeHeight() };
    _ = try workbench.ui_window.dispatchMouseAt(&press);
    try std.testing.expect(press.default_prevented);
    try std.testing.expect(instance.input_encoder.button_down != null);
    var release = ui.MouseEvent{ .kind = .up, .button = .left, .x = press.x, .y = press.y };
    _ = try workbench.ui_window.dispatchMouseAt(&release);
    try std.testing.expect(release.default_prevented);
    try std.testing.expect(instance.input_encoder.button_down == null);

    // Both mouse reports above also write to the PTY.
    try std.testing.expectEqual(@as(usize, 4), inputs);
    try workbench.commands.execute(terminal_ids.move_to_panel);
    try std.testing.expect(view.terminals.element != null and doc.focusedElement() == view.terminals.element);
    try std.testing.expect(dispatchWindowKey(workbench, &key));
    try std.testing.expectEqual(@as(usize, 5), inputs);
    try std.testing.expect(keys.getValue("terminalFocus").boolean);
    listener.dispose();
    var detached = ui.MouseEvent{ .kind = .down, .button = .left, .x = press.x, .y = press.y };
    workbench.ui_window.document().dispatchMouse(element, &detached);
    try std.testing.expect(!detached.default_prevented);
    try std.testing.expectEqual(@as(usize, 0), service.editor.instances.items.len);
    try std.testing.expectEqual(instance, service.active().?);
    try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());
    try workbench.terminal_controller.killTerminal();
    try std.testing.expectEqual(@as(usize, 0), workbench.terminal_controller.count());
    try std.testing.expect(!keys.getValue("terminalFocus").boolean);
}

test "Workbench: sidebar and single editor have outlines with and without cell borders" {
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
            const highlight = ui.cell.packColor(sash_css.hoverStyle(if (workbench.theme_controller.theme_palette) |theme| theme.sashHoverBorder() else null).background.?);
            try std.testing.expectEqual(highlight, grid_cells.bg[background_at]);
            if (native) {
                const stroke = grid_cells.borderSetAt(border_x, 3).strokeAt(ui.cell_border.Segment.right) orelse return error.MissingSashStroke;
                try std.testing.expectEqual(highlight, ui.cell.packColor(stroke.color.rgb));
            }
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = x + 4, .y = 3 });
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(idle_background, grid_cells.bg[background_at]);

            try dispatchWindowPointer(workbench, .{ .kind = .down, .x = x, .y = 3, .button = .left });
            try dispatchWindowPointer(workbench, .{ .kind = .up, .x = x, .y = 3, .button = .left });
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
            var event = ui.MouseEvent{ .kind = .move, .x = x, .y = y };
            try dispatchWindowPointer(workbench, event);
            try std.testing.expectEqual(ui.Pointer.ns_resize, workbench.ui_window.pointer);
            try renderFrame(workbench, &output.writer);
            const grid = workbench.ui_window.grid();
            try std.testing.expectEqual(ui.cell.packColor(sash_css.hoverStyle(if (workbench.theme_controller.theme_palette) |theme| theme.sashHoverBorder() else null).background.?), grid.bg[grid.index(x, panel.y.snap())]);

            event.kind = .down;
            event.button = .left;
            try dispatchWindowPointer(workbench, event);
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

fn finishConfigurationUpdates(workbench: *Workbench) !void {
    const service = workbench.configuration orelse return;
    for (0..5000) |_| {
        if (service.update_group.token.load(.acquire) == null) return;
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return error.ConfigurationUpdateTimedOut;
}

test "Workbench: zen mode hides chrome, line numbers and tabs and restores them" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "zen.txt", "alpha\nbeta\n");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    var settings_file = try tmp.dir.createFile(io, "zen-settings.json", .{});
    try settings_file.writeStreamingAll(io, "{}");
    settings_file.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const settings_path = try std.fmt.allocPrint(allocator, "{s}/zen-settings.json", .{buffer[0..root_len]});
    defer allocator.free(settings_path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);
    _ = try workbench.showActivityById("explorer");
    _ = try workbench.panel_part.pane.openPaneComposite(PROBLEMS_CONTAINER_ID, false);
    try workbench.panel_part.setVisible(true);

    const pane = workbench.activePane().?;
    const tab = workbench.activeTab().?;
    try std.testing.expect(workbench.layout.isVisible(.sidebar));
    try std.testing.expect(workbench.geometry().panelShown());
    try std.testing.expect(workbench.activity_bar_part.visible);
    try std.testing.expect(workbench.geometry().statusBarVisible());
    try std.testing.expectEqual(editor_options.RenderLineNumbersType.On, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
    try std.testing.expectEqual(layout_service_mod.EditorTabsMode.multiple, workbench.part.part_options.show_tabs);
    try std.testing.expect(!workbench.layout.isMainEditorCentered());

    var zen_events: usize = 0;
    try workbench.layout.on_did_change_zen_mode.event(&zen_events, struct {
        fn callback(_: bool, context: *usize) !void {
            context.* += 1;
        }
    }.callback);

    try workbench.commands.execute(zen_mode_contribution.toggle_zen_mode_id);
    try std.testing.expect(workbench.layout.isZenModeActive());
    try std.testing.expectEqual(@as(usize, 1), zen_events);
    try std.testing.expect(!workbench.layout.isVisible(.sidebar));
    try std.testing.expect(!workbench.geometry().panelShown());
    try std.testing.expect(!workbench.activity_bar_part.visible);
    try std.testing.expect(!workbench.geometry().statusBarVisible());
    try std.testing.expectEqual(editor_options.RenderLineNumbersType.Off, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
    // The default `zenMode.centerLayout` centers the single editor group.
    try std.testing.expect(workbench.layout.isMainEditorCentered());
    try std.testing.expect(workbench.layout.isMainEditorCenteredEffective());
    try std.testing.expect(workbench.part.viewport.floatW() < workbench.part.base.bounds.?.floatW());
    try std.testing.expectEqual(Focus.editor, workbench.focus);
    var rendered: std.Io.Writer.Allocating = .init(allocator);
    defer rendered.deinit();
    try renderFrame(workbench, &rendered.writer);

    // The zen tab actions write `zenMode.showTabs` and take effect while zen
    // mode is active, without touching `workbench.editor.showTabs`.
    try workbench.commands.execute(zen_mode_contribution.zen_hide_editor_tabs_id);
    try finishConfigurationUpdates(workbench);
    try std.testing.expectEqual(layout_service_mod.EditorTabsMode.none, workbench.part.part_options.show_tabs);
    try std.testing.expect(!pane.tabs_visible);
    try workbench.commands.execute(zen_mode_contribution.zen_show_single_editor_tab_id);
    try finishConfigurationUpdates(workbench);
    try std.testing.expectEqual(layout_service_mod.EditorTabsMode.single, workbench.part.part_options.show_tabs);
    try workbench.commands.execute(zen_mode_contribution.zen_show_multiple_editor_tabs_id);
    try finishConfigurationUpdates(workbench);
    try std.testing.expectEqual(layout_service_mod.EditorTabsMode.multiple, workbench.part.part_options.show_tabs);

    try workbench.commands.execute(zen_mode_contribution.exit_zen_mode_id);
    try std.testing.expect(!workbench.layout.isZenModeActive());
    try std.testing.expectEqual(@as(usize, 2), zen_events);
    try std.testing.expect(workbench.layout.isVisible(.sidebar));
    try std.testing.expect(workbench.geometry().panelShown());
    try std.testing.expect(workbench.activity_bar_part.visible);
    try std.testing.expect(workbench.geometry().statusBarVisible());
    try std.testing.expectEqual(editor_options.RenderLineNumbersType.On, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
    try std.testing.expectEqual(layout_service_mod.EditorTabsMode.multiple, workbench.part.part_options.show_tabs);
    try std.testing.expect(!workbench.layout.isMainEditorCentered());
    try std.testing.expectEqual(Focus.editor, workbench.focus);
}

test "Workbench: side bar part paints the title and runs its actions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "title_action.txt", "alpha beta\n");
    defer allocator.free(path);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try setWideSidebar(workbench);
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    // The title row belongs to the side bar part and the label is uppercased.
    const explorer_title = try workbench.ui_window.grid().rowText(allocator, 0);
    defer allocator.free(explorer_title);
    try std.testing.expect(std.mem.indexOf(u8, explorer_title, "EXPLORER") != null);
    // The Explorer view has no header of its own: its first tree row follows
    // the title directly.
    const first_tree_row = try workbench.ui_window.grid().rowText(allocator, 1);
    defer allocator.free(first_tree_row);
    try std.testing.expect(std.mem.indexOf(u8, first_tree_row, "title_action.txt") != null);

    // The title row, the content and the divider column share the side bar
    // background; only the divider glyph gets the border foreground.
    const side_bar_bg = ui.cell.packColor(ui.Color{ .r = 30, .g = 30, .b = 33 });
    const presented = workbench.ui_window.grid();
    const title_right = ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w) + workbench.layout.size(.sidebar) - 1;
    try std.testing.expectEqual(side_bar_bg, presented.bg[presented.index(title_right, 0)]);
    const divider = ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w) + workbench.layout.size(.sidebar);
    try std.testing.expectEqual(side_bar_bg, presented.bg[presented.index(divider, 0)]);
    try std.testing.expectEqual(side_bar_bg, presented.bg[presented.index(divider, 5)]);
    try std.testing.expectEqual(
        ui.cell.packColor(ui.Color{ .r = 70, .g = 70, .b = 70 }),
        presented.fg[presented.index(divider, 5)],
    );

    try workbench.findInFiles();
    const view = workbench.search_window.view.?;
    try view.widget.setValue(.search, "alpha");
    try view.startSearch();
    try waitForSearch(workbench);
    try std.testing.expect(view.rows.items.len > 0);
    const details_before = view.widget.details_visible;

    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    const search_title = try workbench.ui_window.grid().rowText(allocator, 0);
    defer allocator.free(search_title);
    try std.testing.expect(std.mem.indexOf(u8, search_title, "SEARCH") != null);

    // Find the title action through the same hit testing as a mouse press.
    const sidebar_rect = sidebar_part_mod.SidebarPart.innerRect(workbench.sidebar_part.base.bounds.?, workbench.part.cell_borders, workbench.layout.getSideBarPosition());
    const title_y = sidebar_rect.y.snap();
    var clear_x: ?usize = null;
    for (sidebar_rect.x.snap()..sidebar_rect.right().snap()) |x| {
        if (sidebar_part_mod.hitTest(&workbench.sidebar_part, x, title_y)) |hit| {
            if (hit == .action and std.mem.eql(u8, hit.action, search_command_ids.clear_search_results)) {
                clear_x = x;
                break;
            }
        }
    }
    var clear_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = clear_x.?, .y = title_y };
    try dispatchWindowPointer(workbench, clear_click);
    clear_click.kind = .up;
    try dispatchWindowPointer(workbench, clear_click);
    try std.testing.expectEqual(@as(usize, 0), view.rows.items.len);

    const details = view.widget.controlRect(.more).?;
    const details_click = ui.MouseEvent{
        .kind = .down,
        .button = .left,
        .x = ui.cell.snap(view.last_rect.floatX() + details.floatX()),
        .y = ui.cell.snap(view.last_rect.floatY() + details.floatY()),
    };
    try std.testing.expect(details_click.y > title_y);
    try dispatchWindowPointer(workbench, details_click);
    try std.testing.expectEqual(!details_before, view.widget.details_visible);
    try std.testing.expectEqual(search_widget_mod.Field.includes, view.widget.focus_field);
}

test "Workbench: outline side panel shows provider symbols" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "outline/file.ts", "class A {}\nfunction b() {}\n");
    defer allocator.free(path);

    const Fake = struct {
        var labels = [_][]const u8{ "A", "b" };
        var nodes: [2]u8 = undefined;
        var elements: [2]outline_mod.TreeElement = undefined;
        var roots: [1]outline_mod.TreeElement = undefined;
        var outline: outline_mod.IOutline = undefined;
        var revealed: usize = 0;
        var creations: usize = 0;

        fn matches(_: *anyopaque, _: OutlineEditor) bool {
            return true;
        }
        fn create(_: *anyopaque, _: OutlineEditor, target: outline_mod.OutlineTarget) !?*outline_mod.IOutline {
            if (target == .OutlinePane) creations += 1;
            return &outline;
        }
        fn rootsFor(_: *anyopaque) []const outline_mod.TreeElement {
            return roots[0..];
        }
        fn breadcrumbs(_: *anyopaque) []const outline_mod.BreadcrumbsOutlineElement {
            return &.{};
        }
        fn reveal(_: *anyopaque, _: *anyopaque, _: outline_mod.RevealOptions) !void {
            revealed += 1;
        }
        fn dispose(_: *anyopaque) void {}
    };
    var context: u8 = 0;
    Fake.nodes = .{ 1, 2 };
    Fake.elements[0] = .{
        .element = @ptrCast(&Fake.nodes[0]),
        .label = Fake.labels[0],
        .symbol_kind = 5,
        .id = "a",
    };
    Fake.elements[1] = .{
        .element = @ptrCast(&Fake.nodes[1]),
        .label = Fake.labels[1],
        .symbol_kind = 12,
        .id = "b",
    };
    Fake.roots[0] = .{
        .element = @ptrCast(&Fake.nodes[0]),
        .label = Fake.labels[0],
        .symbol_kind = 5,
        .id = "a",
        .collapsible = true,
        .children = Fake.elements[1..2],
    };
    Fake.outline = .{
        .context = @ptrCast(&context),
        .uri = path,
        .outline_kind = "test",
        .config = .{
            .breadcrumbs_data_source = .{ .context = @ptrCast(&context), .get_breadcrumb_elements = Fake.breadcrumbs },
            .tree_data_source = .{ .context = @ptrCast(&context), .get_roots = Fake.rootsFor },
        },
        .revealFn = Fake.reveal,
        .disposeFn = Fake.dispose,
    };

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const outlines = try workbench.instantiation.invokeFunction(outline_mod.getOutlineService, .{});
    const registration = try outlines.registerOutlineCreator(.{
        .context = @ptrCast(&context),
        .matches = Fake.matches,
        .create_outline = Fake.create,
    });
    defer registration.dispose();
    try workbench.openPath(path);
    try workbench.activeTab().?.ensureControllers();
    _ = try workbench.showActivityById("explorer");
    try std.testing.expect(workbench.explorer.container.?.model.isCollapsed("outline"));
    workbench.explorer.container.?.model.setCollapsed("outline", false);
    workbench.explorer.container.?.setActive("outline");
    try workbench.commands.execute("outline.focus");

    const view = workbench.outline_pane.view.?;
    try std.testing.expectEqual(@as(usize, 2), view.rowCount());
    try std.testing.expectEqualStrings("A", view.rowLabel(0).?);
    try std.testing.expectEqualStrings("b", view.rowLabel(1).?);
    try std.testing.expectEqual(@as(usize, 2), view.rowDepth(1).?);

    // An arbitrary provider owns its own refresh event. A diagnostic
    // must not dispose and recreate the active outline behind its back.
    const creations = Fake.creations;
    const marker_types = @import("../vs/platform/markers/common/markers.zig");
    var resource = try marker_types.Resource.fromUri(allocator, workbench.activeTab().?.editor.model.uri());
    defer resource.deinit(allocator);
    try workbench.marker_service.changeOne("outline-test", resource, &.{.{
        .message = "warning",
        .severity = marker_types.MarkerSeverity.Warning,
        .start_line_number = 1,
        .start_column = 1,
        .end_line_number = 1,
        .end_column = 3,
    }}, null);
    try std.testing.expectEqual(creations, Fake.creations);

    view.setFocused(true);
    view.selectRow(1);
    try std.testing.expect(try view.handleKey(&.{ .key = .enter }));
    try std.testing.expectEqual(@as(usize, 1), Fake.revealed);

    try view.setFollowCursor(true);
    const actions = view.titleActions();
    try std.testing.expectEqual(@as(usize, 2), actions.len);
    try std.testing.expectEqualStrings("outline.collapse", actions[0].id);
    try std.testing.expectEqualStrings("collapse-all", actions[0].icon.?.theme_icon.id);
    try std.testing.expectEqualStrings("⊟", actions[0].icon.?.fallback);
    try std.testing.expectEqualStrings("…", actions[1].icon.?.fallback);
    try std.testing.expectEqualStrings(OutlinePane.more_actions_id, actions[1].id);
    try workbench.commands.execute(OutlinePane.more_actions_id);
    try std.testing.expect(!workbench.isQuickAccessOpen());
    const popup = workbench.context_menu_service.current.?.popup.?;
    try std.testing.expect(popup.items[0].checked);
    try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
    try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .enter }));
    try std.testing.expect(!view.view_state.follow_cursor);
    try std.testing.expect(workbench.context_menu_service.current == null);

    try workbench.commands.execute("outline.collapse");
    try std.testing.expectEqual(@as(usize, 1), view.rowCount());
    try std.testing.expectEqualStrings("outline.expand", view.titleActions()[0].id);
    try workbench.commands.execute("outline.expand");
    try std.testing.expectEqual(@as(usize, 2), view.rowCount());
    try workbench.commands.execute("outline.filterOnType");
    try std.testing.expect(!view.view_state.filter_on_type);
    try workbench.commands.execute("outline.filterOnType");
    try std.testing.expect(view.view_state.filter_on_type);
    try workbench.commands.execute("outline.sortByName");
    try std.testing.expectEqual(.ByName, view.view_state.sort_by);
    try workbench.commands.execute("outline.sortByKind");
    try std.testing.expectEqual(.ByKind, view.view_state.sort_by);
    try std.testing.expectEqualStrings("{\"followCursor\":false,\"sortBy\":2,\"filterOnType\":true}", workbench.storage_service.api.get("outline/state", .workspace, null).?);
    try workbench.commands.execute("outline.sortByPosition");
    try std.testing.expectEqual(.ByPosition, view.view_state.sort_by);

    // The native title menu also resolves contributions registered after startup.
    const Probe = struct {
        workbench: *Workbench,
        calls: std.ArrayList(u8) = .empty,
        fn show(_: void, probe: *@This()) !void {
            try probe.calls.append(std.testing.allocator, 's');
        }
        fn hide(_: void, probe: *@This()) !void {
            try probe.calls.append(std.testing.allocator, 'h');
        }
        fn run(ptr: *anyopaque) anyerror!void {
            const probe: *@This() = @ptrCast(@alignCast(ptr));
            try std.testing.expect(probe.workbench.context_menu_service.current == null);
            try probe.calls.append(std.testing.allocator, 'r');
            try probe.workbench.commands.execute(OutlinePane.more_actions_id);
        }
    };
    var probe = Probe{ .workbench = workbench };
    defer probe.calls.deinit(allocator);
    const menus = &workbench.context_menu_service;
    const show_listener = try menus.on_did_show_context_menu.listen(&probe, Probe.show);
    defer menus.on_did_show_context_menu.unlisten(show_listener);
    const hide_listener = try menus.on_did_hide_context_menu.listen(&probe, Probe.hide);
    defer menus.on_did_hide_context_menu.unlisten(hide_listener);
    const title = @import("../vs/platform/actions/common/actions.zig").menu_ids.ViewTitle;
    try workbench.commands.platform.register(.{ .id = "test.outline", .context = &probe, .run = Probe.run });
    try workbench.commands.menus.appendMenuGroup(title, "zz_test", "More");
    try workbench.commands.menus.appendMenuItem(title, .{ .command = .{ .id = "test.outline", .title = "$(symbol-method) Run Contribution" }, .group = "zz_test", .when = &.{ .Equals = .{ .key = "view", .value = .{ .string = "outline" } } } });
    try workbench.commands.menus.appendMenuItem(title, .{ .command = .{ .id = "test.hidden", .title = "Another View" }, .group = "zz_test", .when = &.{ .Equals = .{ .key = "view", .value = .{ .string = "elsewhere" } } } });
    try workbench.commands.execute(OutlinePane.more_actions_id);
    const rows = menus.current.?.popup.?.items;
    try std.testing.expectEqualStrings("More", rows[rows.len - 2].label);
    try std.testing.expect(!rows[rows.len - 2].enabled);
    try std.testing.expect(menus.handleKey(&.{ .key = .end }));
    try std.testing.expectEqualStrings("Run Contribution", menus.current.?.popup.?.focusedItem().?.label);
    try std.testing.expect(menus.handleKey(&.{ .key = .enter }));
    try std.testing.expectEqualStrings("shrs", probe.calls.items);
    try std.testing.expect(menus.handleKey(&.{ .key = .escape }));
    try std.testing.expectEqualStrings("shrsh", probe.calls.items);
}

test "Workbench: closing the active tab detaches the outline editor handler" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_a = try seedFile(allocator, io, &tmp, "outline-a.txt", "alpha");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "outline-b.txt", "beta");
    defer allocator.free(path_b);

    const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    _ = try workbench.showActivityById("explorer");
    workbench.explorer.container.?.model.setCollapsed("outline", false);
    try workbench.commands.execute("outline.focus");

    const view = workbench.outline_pane.view.?;
    const old_editor = workbench.activeTab().?.editor;
    try std.testing.expect(view.editor == old_editor);

    _ = try workbench.closeActive();
    try std.testing.expect(workbench.activeTab() != null);
    // The old editor is detached and the replacement active pane is bound
    // synchronously through the editor service, before any render/input.
    try std.testing.expect(view.editor != old_editor);
    try std.testing.expectEqual(workbench.activeTab().?.editor, view.editor.?);
    workbench.explorer.container.?.model.setCollapsed("outline", true);
    try std.testing.expect(!view.body_visible);
    try std.testing.expect(view.editor == null);
    try workbench.openPath(path_a);
    try std.testing.expect(view.editor == null);
    workbench.explorer.container.?.model.setCollapsed("outline", false);
    try std.testing.expect(view.body_visible);
    try std.testing.expectEqual(workbench.activeTab().?.editor, view.editor.?);
    try workbench.layout.setPartHidden(true, .sidebar);
    try std.testing.expect(!view.body_visible and view.editor == null);
    try workbench.layout.setPartHidden(false, .sidebar);
    try std.testing.expect(view.body_visible);
    try std.testing.expectEqual(workbench.activeTab().?.editor, view.editor.?);
}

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

const runGitTest = git_fixture.runGitTest;
const captureGitTest = git_fixture.captureGitTest;
const pumpGitOperations = git_fixture.pumpGitOperations;

fn launchTestTerminal(service: *TerminalService, allocator: Allocator) anyerror!*terminal_service_mod.TerminalInstance {
    const instance = try terminal_service_mod.TerminalInstance.create(allocator, service.io, service.next_id, .{
        .shell = "/bin/true",
        .profile_name = "true",
    });
    service.next_id += 1;
    return instance;
}

test "workbench context keys observe part visibility and dirty working copies between input events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "context.txt", "one");
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 16);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const keys = &workbench.context_keys;
    try std.testing.expect(keys.getValue("mainEditorAreaVisible").boolean);
    try std.testing.expect(!keys.getValue("dirtyWorkingCopies").boolean);
    try workbench.layout.setPartHidden(false, .panel);
    try std.testing.expect(keys.getValue("panelVisible").boolean);
    try workbench.layout.setPartHidden(true, .panel);
    try std.testing.expect(!keys.getValue("panelVisible").boolean);
    const editor = workbench.activeTab().?.editor;
    try editor.insertText("two");
    try std.testing.expect(keys.getValue("dirtyWorkingCopies").boolean);
    try editor.save();
    try std.testing.expect(!keys.getValue("dirtyWorkingCopies").boolean);

    // The portable owner can detach before its underlying services go away.
    workbench.core.disposeContextKeys();
    try std.testing.expect(workbench.core.context_handler == null);
    try workbench.layout.setPartHidden(false, .panel);
    try editor.insertText("three");
    try std.testing.expect(workbench.working_copy_service.hasDirty());
    try std.testing.expect(!keys.getValue("panelVisible").boolean);
    try std.testing.expect(!keys.getValue("dirtyWorkingCopies").boolean);
    try editor.save();
}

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

test "workbench restores scoped layout and honors zenMode.restore on reopening" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const LayoutStorage = @import("../vs/workbench/services/storage/browser/layoutStorage.zig").LayoutStorage;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try seedFile(allocator, io, &tmp, "notes.txt", "one");
    defer allocator.free(file);
    const root = std.fs.path.dirname(file).?;
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);

    {
        const wb_window = try TestWindow.init(allocator, io, &.{file}, 100, 40);
        const wb = wb_window.workbench;
        defer wb_window.deinit();
        try wb.setWorkspaceFolders(&.{root});
        try wb.initSidebarFromWorkspace();
        try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
        try wb.layout.setSize(.sidebar, 36);
        try wb.layout.setSize(.panel, 12);
        try wb.toggleZenMode(false, false);
        try std.testing.expect(wb.layout.isMainEditorCentered());
        var storage = try LayoutStorage.init(wb.allocator, wb.io, wb.layout, wb.workspace.getWorkspace().folders.items, root, null);
        defer storage.deinit();
        _ = try wb.core.on_will_shutdown.listen(&storage, LayoutStorage.save);
        wb.lifecycle.shutdown(.quit);
    }

    for ([_]bool{ true, false }) |restore_zen| {
        const wb_window = try TestWindow.init(allocator, io, &.{file}, 100, 40);
        const wb = wb_window.workbench;
        defer wb_window.deinit();
        try wb.setUserSettingsPaths(&.{settings});
        try wb.setWorkspaceFolders(&.{root});
        try wb.initSidebarFromWorkspace();
        try wb.setUserConfigurationValue("zenMode.restore", .{ .bool = restore_zen });
        var storage = try LayoutStorage.init(wb.allocator, wb.io, wb.layout, wb.workspace.getWorkspace().folders.items, root, null);
        defer storage.deinit();
        try std.testing.expect(try storage.load(true) == null);
        try std.testing.expect(!wb.layout.isZenModeActive());
        try std.testing.expectEqual(25, wb.sidebar_part.width);
        try wb.layout.restoreParts(try storage.load(false), &wb.part.when_restored);
        try std.testing.expectEqual(restore_zen, wb.layout.isZenModeActive());
        try std.testing.expectEqual(restore_zen, wb.layout.isMainEditorCentered());
        try std.testing.expectEqual(!restore_zen, wb.layout.isVisible(.sidebar));
        try std.testing.expectEqual(!restore_zen, wb.geometry().panelShown());
        if (restore_zen) try wb.toggleZenMode(false, false);
        try std.testing.expect(wb.layout.isVisible(.sidebar));
        try std.testing.expect(wb.geometry().panelShown());
        try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, wb.geometry().activePanelId());
        try std.testing.expect(!wb.layout.isMainEditorCentered());
        try std.testing.expectEqual(36, wb.sidebar_part.width);
        try std.testing.expectEqual(12, wb.panel_part.getSize());
    }

    // Another window in the profile gets the shared sizes and its own layout.
    const wb_window = try TestWindow.init(allocator, io, &.{}, 100, 40);
    const wb = wb_window.workbench;
    defer wb_window.deinit();
    var storage = try LayoutStorage.init(wb.allocator, wb.io, wb.layout, wb.workspace.getWorkspace().folders.items, root, "other.session");
    defer storage.deinit();
    try wb.layout.restoreParts(try storage.load(false), &wb.part.when_restored);
    try std.testing.expect(!wb.layout.isZenModeActive());
    try std.testing.expect(!wb.geometry().panelShown());
    try std.testing.expectEqual(36, wb.sidebar_part.width);
    try std.testing.expectEqual(12, wb.panel_part.getSize());
}

test "Layout reserves the restored panel before the terminal mounts" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 140, 40);
    defer window.deinit();
    const wb = window.workbench;
    try wb.layout.restoreParts(.{
        .@"workbench.panel.hidden" = false,
        .@"workbench.panelpart.activepanelid" = "terminal",
    }, &wb.part.when_restored);
    try std.testing.expectEqualStrings("terminal", wb.geometry().activePanelId());
    const panel = wb.geometry().panelFrameRect();
    try std.testing.expect(panel.floatH() > 0);
    try std.testing.expectEqual(panel.floatH(), wb.panel_part.base.bounds.?.floatH());
    try std.testing.expectEqual(panel.floatY(), wb.panel_part.base.bounds.?.floatY());
}

test "Layout initializes the sidebar from the client width once" {
    for ([_]usize{ 32, 60, 71, 72, 120, 140, 180 }, [_]usize{ 10, 15, 17, 18, 30, 35, 37 }) |cols, expected| {
        const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, cols, 24);
        defer window.deinit();
        const wb = window.workbench;
        try std.testing.expectEqual(expected, wb.layout.size(.sidebar));
        try std.testing.expectEqual(expected, wb.sidebar_part.width);
        try wb.resize(140, 24);
        try std.testing.expectEqual(expected, wb.layout.size(.sidebar));
    }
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
    var surface: ui.Window = undefined;
    try @import("../vs/workbench/electron-browser/terminalHost.zig").initUiWindow(&surface, allocator, 48, 16);
    defer surface.deinit();
    var desktop = try DesktopMain.init(allocator, std.testing.io, &surface);
    defer desktop.deinit();
    const wb = try desktop.createWorkbench(createEditorHandle, null, .{});
    try std.testing.expectEqual(.Starting, wb.lifecycle.phase);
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

test "workbench startup creates the live editor part and applies extraClasses before the first frame" {
    const extra: u16 = 0x00ef;
    const wb_window = try TestWindow.initWithOptions(std.testing.allocator, std.testing.io, &.{}, 80, 24, .{ .extra_classes = &.{extra} }, null);
    const wb = wb_window.workbench;
    defer wb_window.deinit();
    const main = wb.layout.main_container.?;
    try std.testing.expect(main.hasClass(workbench_css.workbench.Class.monaco_workbench));
    try std.testing.expect(main.hasClass(extra));
    var child = main.firstChild();
    inline for (.{ .titlebar, .activitybar, .sidebar, .editor, .panel, .statusbar }) |id| {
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

test "resetLayout ignores saved workspace visibility and profile sizes while restoring the editor" {
    const wb_window = try TestWindow.initWithOptions(std.testing.allocator, std.testing.io, &.{}, 80, 24, .{ .reset_layout = true }, null);
    const wb = wb_window.workbench;
    defer wb_window.deinit();
    const before = wb.layout.size(.sidebar);
    try wb.layout.restorePartSizes(.{ .@"workbench.sideBar.size" = before + 10 });
    try std.testing.expectEqual(before, wb.layout.size(.sidebar));
    const visible = wb.layout.isVisible(.sidebar);
    try wb.layout.restoreParts(.{ .@"workbench.sideBar.hidden" = visible, .@"workbench.editor.centered" = true }, &wb.part.when_restored);
    try std.testing.expectEqual(visible, wb.layout.isVisible(.sidebar));
    try std.testing.expect(!wb.layout.isMainEditorCentered());
    try std.testing.expect(wb.layout.isRestored());
}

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

test "Quick Input falls back to the primary component when the invoking element disappears" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
    const doc = wb.ui_window.document();
    const parent = wb.layout_api.base.activeContainer() orelse return error.MissingContainer;
    for ([_]bool{ false, true }) |maximized| {
        if (maximized) try wb.layout.toggleMaximizedPanel();
        wb.focusStatusBar();
        const invoking = try parent.appendChild(try doc.createElement(.div));
        invoking.setFocusable(true);
        try std.testing.expect(invoking.focus());
        try wb.quick_access.showCommandPicker();
        invoking.remove();
        var escape = ui.KeyEvent{ .key = .escape };
        try std.testing.expect(ui.event.dispatchEventInFocusScope(doc, &escape, null));
        try std.testing.expect(!wb.quick_access.isOpen());
        try std.testing.expect(wb.layout_api.hasFocus(if (maximized) .panel else .editor));
    }
}

test "HistoryService records active editor changes before a frame and detaches old pane listeners" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path_a = try seedFile(allocator, io, &tmp, "history-event-a.txt", "a");
    defer allocator.free(path_a);
    const path_b = try seedFile(allocator, io, &tmp, "history-event-b.txt", "b");
    defer allocator.free(path_b);
    const window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 15);
    defer window.deinit();
    const workbench = window.workbench;
    try workbench.group_actions.activateIndex(0);
    const first = workbench.activeTab().?;
    try first.editor.insertText("x");
    try std.testing.expectEqualStrings(first.editor.path, workbench.history.default_stacks.edits.current().?.path);
    try workbench.group_actions.activateIndex(1);
    const second = workbench.activeTab().?;
    try second.editor.insertText("y");
    try std.testing.expectEqualStrings(second.editor.path, workbench.history.default_stacks.edits.current().?.path);
    try first.editor.insertText("z");
    try std.testing.expectEqualStrings(second.editor.path, workbench.history.default_stacks.edits.current().?.path);
}

test "Layout resizePart changes the active group before resizing the editor part" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "resize.txt", "alpha\n");
    defer allocator.free(path);

    const window = try TestWindow.init(allocator, io, &.{path}, 100, 40);
    defer window.deinit();
    const wb = window.workbench;
    try wb.showProblems();
    try wb.commands.execute("workbench.action.splitEditorRight");
    const group = wb.activePane().?;
    const editor_size = wb.layout_api.getSize(.editor);
    const group_size = wb.part.getSize(group);
    const panel_size = wb.layout_api.getSize(.panel);
    try std.testing.expectEqual(wb.layout.main_container, wb.layout_api.getContainer(null));
    try std.testing.expectEqual(wb.part.base.getContainer(), wb.layout_api.getContainer(.editor));

    // A horizontal group sash can absorb the width change without changing
    // the size of the editor part or the neighboring workbench parts.
    try wb.commands.execute("workbench.action.increaseViewWidth");
    try std.testing.expectEqual(group_size.width + 4, wb.part.getSize(group).width);
    try std.testing.expectEqual(editor_size.width, wb.layout_api.getSize(.editor).width);

    // There is no vertical group sash. Grow the editor part instead.
    try wb.commands.execute("workbench.action.decreaseViewHeight");
    try std.testing.expectEqual(editor_size.height - 2, wb.layout_api.getSize(.editor).height);
    try std.testing.expectEqual(panel_size.height + 2, wb.layout_api.getSize(.panel).height);
    try std.testing.expectEqual(group_size.height - 2, wb.part.getSize(group).height);
}

test "Workbench: context keys follow language read-only and search focus events without key dispatch" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "context-a.txt", "alpha\n");
    defer allocator.free(path);
    const other = try seedFile(allocator, io, &tmp, "context-b.txt", "beta\n");
    defer allocator.free(other);
    const root_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root_path);

    const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    const keys = wb.context_keys.interface();
    const first = wb.activeTab().?.editor;
    try first.setLanguage("markdown");
    try std.testing.expectEqualStrings("markdown", keys.getContextKeyValue("editorLangId").string);
    first.setReadOnly(true);
    try std.testing.expect(keys.getContextKeyValue("editorReadonly").boolean);
    try std.testing.expect(keys.getContextKeyValue("editorReadOnly").boolean);
    first.setReadOnly(false);
    try std.testing.expect(!keys.getContextKeyValue("editorReadonly").boolean);

    try wb.openPath(other);
    try std.testing.expectEqualStrings("plaintext", keys.getContextKeyValue("editorLangId").string);
    first.setReadOnly(true);
    try first.setLanguage("json");
    try std.testing.expectEqualStrings("plaintext", keys.getContextKeyValue("editorLangId").string);
    try std.testing.expect(!keys.getContextKeyValue("editorReadonly").boolean);
    try std.testing.expect(!keys.getContextKeyValue("editorReadOnly").boolean);
    const second = wb.activeTab().?.editor;
    second.setReadOnly(true);
    try std.testing.expect(keys.getContextKeyValue("editorReadonly").boolean);
    second.setReadOnly(false);

    try wb.initSidebar(root_path);
    _ = try wb.showActivityById("search");
    const search_view = wb.search_window.view.?;
    search_view.focus();
    try std.testing.expect(keys.getContextKeyValue("inputFocus").boolean);
    try std.testing.expect(!keys.getContextKeyValue("listFocus").boolean);
    search_view.focusResults();
    try std.testing.expect(!keys.getContextKeyValue("inputFocus").boolean);
    try std.testing.expect(keys.getContextKeyValue("listFocus").boolean);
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
    const Find = @import("../vs/editor/contrib/find/browser/findController.zig").FindController;
    const Sticky = @import("../vs/editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController;
    const Words = @import("../vs/editor/contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution;
    const Hover = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    const Suggest = @import("../vs/editor/contrib/suggest/browser/suggestController.zig").SuggestController;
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
    const Toolbar = @import("../vs/editor/contrib/floatingMenu/browser/floatingMenu.zig").FloatingEditorToolbar;
    const menu_id = @import("../vs/platform/actions/common/actions.zig").menu_ids.EditorContent;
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

test "Workbench: configuration events update a mounted markdown preview" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "preview.md", "# Preview");
    defer allocator.free(path);
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{path}, 60, 15);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    const pane = wb.activePane().?;
    try wb.markdown_previews.togglePreview(pane);
    const preview = terminal_markdown_preview.fromTab(pane.activeTab().?).?;
    try std.testing.expect(preview.options.scroll_preview_with_editor);
    try wb.setUserConfigurationValue("markdown.preview.scrollPreviewWithEditor", .{ .bool = false });
    try std.testing.expect(!preview.options.scroll_preview_with_editor);
    try wb.setUserConfigurationValue("markdown.preview.scrollPreviewWithEditor", null);
    try std.testing.expect(preview.options.scroll_preview_with_editor);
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
    _ = try wb.ensureGlobalService();
    var shortcut = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    wb.ui_window.document().dispatchEvent(&shortcut);
    try std.testing.expect(shortcut.default_prevented and shortcut.propagation_stopped);
    try std.testing.expect(!wb.isQuickAccessOpen());
    try std.testing.expect(wb.isDialogOpen());
    handle.cancel();
    try std.testing.expect(!wb.ui_window.hasModalOverlay());
    try std.testing.expect(!main.hasClass(class));
}

test "Close All and Close Other Editors close the entire selected set but preserve sticky editors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try seedFile(allocator, io, &tmp, "sticky.txt", "one");
    defer allocator.free(first);
    const second = try seedFile(allocator, io, &tmp, "other.txt", "two");
    defer allocator.free(second);
    const third = try seedFile(allocator, io, &tmp, "active.txt", "three");
    defer allocator.free(third);
    const window = try TestWindow.init(allocator, io, &.{ first, second, third }, 60, 15);
    defer window.deinit();
    const wb = window.workbench;
    const pane = wb.activePane().?;
    const sticky = pane.tabs.items[0];
    _ = try pane.group.model.stick(sticky.input);
    try wb.commands.execute("workbench.action.closeOtherEditors");
    try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
    try std.testing.expect(pane.group.model.isSticky(.{ .editor = sticky.input }));
    try wb.openPath(second);
    try std.testing.expectEqual(@as(usize, 3), wb.tabCount());
    try wb.commands.execute("workbench.action.closeAllEditors");
    try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
    try std.testing.expectEqual(sticky, wb.activeTab().?);
    try std.testing.expect(!wb.isDialogOpen());
}

test "Close All Editors confirms all dirty editors together and records one reopen batch" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try seedFile(allocator, io, &tmp, "first.txt", "one");
    defer allocator.free(first);
    const second = try seedFile(allocator, io, &tmp, "second.txt", "two");
    defer allocator.free(second);
    const window = try TestWindow.init(allocator, io, &.{ first, second }, 60, 15);
    defer window.deinit();
    const wb = window.workbench;
    for (wb.activePane().?.tabs.items) |tab| try tab.editor.insertText("changed");
    try wb.commands.execute("workbench.action.closeAllEditors");
    try std.testing.expectEqual(@as(usize, 1), wb.dialog_service.model.dialogs.items.len);
    try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
    wb.dialog_service.model.close(2); // Cancel
    try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
    try std.testing.expect(!wb.isDialogOpen());
    try wb.commands.execute("workbench.action.closeAllEditors");
    wb.dialog_service.model.close(1); // Don't Save
    try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
    try std.testing.expect(!wb.isDialogOpen());
    try std.testing.expect(!wb.lifecycle.will_shutdown);
    try wb.commands.execute("workbench.action.reopenClosedEditor");
    try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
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

test "Open Previous and Next Editor traverse groups in grid order and skip empty groups" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = try seedFile(allocator, io, &tmp, "a.txt", "a");
    defer allocator.free(a);
    const b = try seedFile(allocator, io, &tmp, "b.txt", "b");
    defer allocator.free(b);
    const c = try seedFile(allocator, io, &tmp, "c.txt", "c");
    defer allocator.free(c);
    const window = try TestWindow.init(allocator, io, &.{ a, b }, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const left = wb.activePane().?;
    try wb.group_actions.activateIndex(1);
    try wb.commands.execute("workbench.action.splitEditorRight");
    const right = wb.activePane().?;
    try wb.openPath(c);
    try wb.group_actions.activateIndex(0);
    try std.testing.expectEqualStrings("b.txt", wb.activeTab().?.input.getName());
    try wb.commands.execute("workbench.action.previousEditor");
    try std.testing.expectEqual(left, wb.activePane().?);
    try std.testing.expectEqualStrings("b.txt", wb.activeTab().?.input.getName());
    try wb.group_actions.navigateEditor(false);
    try std.testing.expectEqual(right, wb.activePane().?);
    try std.testing.expectEqualStrings("b.txt", wb.activeTab().?.input.getName());

    // Terminal :tabprevious still wraps only inside the active group.
    try wb.commands.execute("workbench.action.previousEditorInGroup");
    try std.testing.expectEqual(right, wb.activePane().?);
    try std.testing.expectEqualStrings("c.txt", wb.activeTab().?.input.getName());
    const empty = try wb.group_actions.newEmptyGroup(.RIGHT);
    try std.testing.expectEqual(@as(usize, 0), empty.tabs.items.len);
    try wb.commands.execute("workbench.action.previousEditor");
    try std.testing.expectEqual(right, wb.activePane().?);
    try std.testing.expectEqualStrings("c.txt", wb.activeTab().?.input.getName());
    try wb.group_actions.navigateEditor(false);
    try std.testing.expectEqual(left, wb.activePane().?);
    try std.testing.expectEqualStrings("a.txt", wb.activeTab().?.input.getName());
}

test "Editor close event records the actual sequential index for reopen history" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = try seedFile(allocator, io, &tmp, "a.txt", "a");
    defer allocator.free(a);
    const b = try seedFile(allocator, io, &tmp, "b.txt", "b");
    defer allocator.free(b);
    const c = try seedFile(allocator, io, &tmp, "c.txt", "c");
    defer allocator.free(c);
    const window = try TestWindow.init(allocator, io, &.{ a, b, c }, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const pane = wb.activePane().?;
    const tab = pane.tabs.items[0];
    try std.testing.expectEqualStrings("a.txt", tab.input.getName());
    _ = try pane.group.model.moveEditor(tab.input, 2);
    try pane.activateTab(tab);
    const Event = @import("../vs/workbench/services/editor/common/editorService.zig").IEditorCloseEvent;
    const Observer = struct {
        count: usize = 0,
        index: usize = 0,
        correct_editor: bool = false,
        fn closed(event: Event, self: *@This()) !void {
            self.count += 1;
            self.index = event.index;
            self.correct_editor = std.mem.eql(u8, event.editor.getName(), "a.txt") and event.pinned and !event.sticky;
        }
    };
    var observer: Observer = .{};
    const listener = try wb.editor_api.on_did_close_editor.listen(&observer, Observer.closed);
    defer wb.editor_api.on_did_close_editor.unlisten(listener);
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expectEqual(@as(usize, 1), observer.count);
    try std.testing.expectEqual(@as(usize, 2), observer.index);
    try std.testing.expect(observer.correct_editor);
    const closed = wb.history.closed_editors.items[wb.history.closed_editors.items.len - 1];
    try std.testing.expectEqual(@as(usize, 2), closed.index);
    const reopen = ui.KeyEvent{ .key = .{ .char = 't' }, .mods = .{ .ctrl = true, .shift = true } };
    try std.testing.expect(dispatchWindowShortcut(wb, &reopen));
    try std.testing.expectEqualStrings("a.txt", pane.group.model.getEditorByIndex(2).?.getName());
}

test "Zen tab actions derive palette preconditions from configuration context events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try seedFile(allocator, io, &tmp, "sample.txt", "sample");
    defer allocator.free(file);
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const replacement = try seedFile(allocator, io, &tmp, "replacement.json", "{\"zenMode.showTabs\":\"single\"}");
    defer allocator.free(replacement);
    const window = try TestWindow.init(allocator, io, &.{file}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    const keys = &wb.context_keys;
    const config_key = "config.zenMode.showTabs";
    try std.testing.expectEqualStrings("multiple", keys.getValue(config_key).string);
    const zen = @import("../vs/workbench/browser/workbench.zenMode.contribution.zig");
    const menu_id = @import("../vs/platform/actions/common/actions.zig").menu_ids.CommandPalette;
    const hide = wb.commands.menus.getMenuItemPtr(menu_id, zen.zen_hide_editor_tabs_id).?;
    const multiple = wb.commands.menus.getMenuItemPtr(menu_id, zen.zen_show_multiple_editor_tabs_id).?;
    try std.testing.expect(!keys.contextMatchesRules(hide.command.precondition));
    try wb.toggleZenMode(false, false);
    try std.testing.expect(keys.contextMatchesRules(hide.command.precondition));
    try std.testing.expect(!keys.contextMatchesRules(multiple.command.precondition));
    try wb.commands.execute(zen.zen_hide_editor_tabs_id);
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqualStrings("none", keys.getValue(config_key).string);
    try std.testing.expect(!keys.contextMatchesRules(hide.command.precondition));
    try std.testing.expect(keys.contextMatchesRules(multiple.command.precondition));
    try wb.setUserSettingsPaths(&.{replacement});
    try std.testing.expectEqualStrings("single", keys.getValue(config_key).string);
    try std.testing.expect(keys.contextMatchesRules(hide.command.precondition));
}

test "Diff editor commands: cursor revert requires modified text focus" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try seedFile(a, io, &tmp, "a.txt", "disk");
    defer a.free(first);
    const window = try TestWindow.init(a, io, &.{first}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    const original = wb.activeTab().?.editor;
    try original.insertText("edited ");
    try wb.commands.execute("workbench.files.action.compareWithSaved");
    try pumpDiffForTests(wb);
    const widget = wb.activeTab().?.diff.?.widget;
    try std.testing.expect(!widget.modified_editor.isReadOnly());
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    try wb.commands.execute("editor.action.accessibleDiffViewer.next");
    try renderFrame(wb, &out.writer);
    try std.testing.expect(widget.accessible_viewer.visible());
    try std.testing.expect(!widget.modified_view.isFocused());
    try wb.commands.execute("diffEditor.revert");
    try expectLine(original.model, 1, "edited disk");
}

test "Diff editor commands: collapse toggle follows the workspace setting" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "file.txt", "one\ntwo\n");
    defer a.free(path);
    const settings = try seedFile(a, io, &tmp, "settings.json", "{}");
    defer a.free(settings);
    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecode/settings.json", .data = "{\"diffEditor.hideUnchangedRegions.enabled\":true}" });
    const window = try TestWindow.init(a, io, &.{}, 100, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    try wb.setWorkspaceFolders(&.{std.fs.path.dirname(path).?});
    wb.ensureConfigurationReady();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\n", "ONE\ntwo\nthree\n", "commit-a", "commit-b");
    const widget = wb.activeTab().?.diff.?.widget;
    try std.testing.expect(widget.currentOptions().hide_unchanged_regions);
    try wb.commands.execute("diffEditor.toggleCollapseUnchangedRegions");
    try finishConfigurationUpdates(wb);
    try std.testing.expect(!widget.currentOptions().hide_unchanged_regions);
    const user = try tmp.dir.readFileAlloc(io, "settings.json", a, .limited(1024));
    defer a.free(user);
    try std.testing.expectEqualStrings("{}", user);
}

test "Workbench: merge commands follow the active result pane and release it on close" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try seedFile(allocator, io, &tmp, "base.txt", "a\nb\nc\n");
    defer allocator.free(base);
    const left = try seedFile(allocator, io, &tmp, "left.txt", "a\nX\nc\n");
    defer allocator.free(left);
    const right = try seedFile(allocator, io, &tmp, "right.txt", "a\nY\nc\n");
    defer allocator.free(right);
    const result = try seedFile(allocator, io, &tmp, "result.txt", "a\n<<<<<<< HEAD\nX\n=======\nY\n>>>>>>> branch\nc\n");
    defer allocator.free(result);
    const window = try TestWindow.init(allocator, io, &.{result}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const session_mod = @import("../vs/workbench/contrib/mergeEditor/browser/mergeEditorSession.zig");
    var merge = @import("../vs/workbench/contrib/mergeEditor/browser/view/mergeEditor.zig").MergeEditor{};
    defer merge.deinit();
    const tab = wb.activeTab().?;
    const keys = &wb.context_keys;
    const resolver = try wb.ensureGlobalService();
    const events = wb.editor_api.on_did_active_editor_change;
    const before = events.listenerCount();
    {
        const session = try session_mod.MergeEditorSession.create(allocator, io, base, left, right, result, tab.editor.document, wb.configuration);
        errdefer session.deinit();
        try merge.mount(tab, session, wb.editor_api, keys.interface(), wb.statusbar_api);
    }
    try std.testing.expectEqualStrings("Merge: conflict 1/1, 1 unhandled", wb.statusbar.model().findEntry("workbench.hint").?.item.text());
    try std.testing.expectEqual(before + 1, events.listenerCount());
    const doc = wb.ui_window.document();
    const toggle = ui.KeyEvent{ .key = .{ .char = '1' }, .mods = .{ .alt = true } };
    try std.testing.expectEqualStrings("merge.toggleActiveConflictInput1", resolver.softDispatch(toggle).commandId.?);
    try std.testing.expectEqualStrings("merge.goToNextUnhandledConflict", resolver.softDispatch(.{ .key = .f8 }).commandId.?);
    try std.testing.expectEqualStrings("merge.goToPreviousUnhandledConflict", resolver.softDispatch(.{ .key = .f7 }).commandId.?);
    try wb.openPath(base);
    try std.testing.expect(!merge.active);
    try std.testing.expectEqualStrings("", wb.statusbar.model().findEntry("workbench.hint").?.item.text());
    try std.testing.expect(!std.mem.eql(u8, "merge.toggleActiveConflictInput1", resolver.softDispatch(toggle).commandId orelse ""));
    try wb.commands.execute("merge.toggleActiveConflictInput1");
    try std.testing.expectEqual(1, merge.session.unhandledConflictCount());
    try wb.openPath(result);
    var event = toggle;
    doc.dispatchEvent(&event);
    try std.testing.expect(event.default_prevented);
    try std.testing.expectEqual(0, merge.session.unhandledConflictCount());
    try std.testing.expectEqualStrings("Merge: conflict 1/1, 0 unhandled", wb.statusbar.model().findEntry("workbench.hint").?.item.text());
    var save = ui.KeyEvent{ .key = .{ .char = 's' }, .mods = .{ .ctrl = true } };
    doc.dispatchEvent(&save);
    try std.testing.expect(save.default_prevented);
    var guard: usize = 0;
    while (tab.editor.document.isDirty() and guard < 2000) : (guard += 1) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, result, allocator, .limited(1024));
    defer allocator.free(saved);
    try std.testing.expectEqualStrings("a\nX\nc\n", saved);
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(merge.tab == null);
    try std.testing.expectEqual(before, events.listenerCount());
    try std.testing.expect(!std.mem.eql(u8, "merge.goToNextUnhandledConflict", resolver.softDispatch(.{ .key = .f8 }).commandId orelse ""));
}

test "Workbench: history receives public disk deletes and ignores private watches" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, std.testing.io, &tmp, "folder with space/notes.md", "notes");
    defer a.free(path);
    const window = try TestWindow.init(a, std.testing.io, &.{}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.history.add(path);
    const folder = try tmp.dir.realPathFileAlloc(std.testing.io, "folder with space", a);
    defer a.free(folder);
    wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .DELETED, .resource = folder, .cId = 3 }});
    try std.testing.expectEqual(1, wb.history.getHistory().len);
    wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .DELETED, .resource = folder }});
    try std.testing.expectEqual(0, wb.history.getHistory().len);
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

test "Diff editor commands resolve the active snapshot pane through their service" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "file.txt", "one\ntwo\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{}, 100, 20);
    defer window.deinit();
    const wb = window.workbench;
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();

    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\n", "ONE\ntwo\nthree\n", "commit-a", "commit-b");
    const tab = wb.activeTab().?;
    const widget = tab.diff.?.widget;
    const count = widget.changeCount();
    try std.testing.expect(count > 0);
    const original_index = widget.current_change orelse count - 1;
    try wb.commands.execute("workbench.action.compareEditor.nextChange");
    try std.testing.expectEqual((original_index + 1) % count, widget.current_change.?);
    try wb.commands.execute("workbench.action.compareEditor.previousChange");
    try std.testing.expectEqual(original_index, widget.current_change.?);
    const next_f5: ui.KeyEvent = .{ .key = .f5, .mods = .{ .alt = true } };
    const previous_f5: ui.KeyEvent = .{ .key = .f5, .mods = .{ .alt = true, .shift = true } };
    try std.testing.expect(dispatchWindowKey(wb, &next_f5));
    try std.testing.expectEqual((original_index + 1) % count, widget.current_change.?);
    try std.testing.expect(dispatchWindowKey(wb, &previous_f5));
    try std.testing.expectEqual(original_index, widget.current_change.?);
    const original = widget.original_editor;
    try std.testing.expect(!widget.inlineMode());
    try wb.commands.execute("workbench.action.compareEditor.swapSides");
    try std.testing.expectEqual(original, widget.modified_editor);
    // Commit labels cannot be re-resolved as Git refs; refresh is a no-op.
    try wb.commands.execute("workbench.action.compareEditor.refreshDiff");
    try std.testing.expectEqual(tab, wb.activeTab().?);
    try wb.commands.execute("workbench.action.compareEditor.focusSecondarySide");
    try std.testing.expectEqual(widget.original_editor, widget.focusedEditor());
    // Generic delegated position/selection/reveal APIs remain on modified
    // even while editor contributions correctly target the focused original.
    const delegated = widget.interface().getModifiedEditor().?;
    try std.testing.expectEqual(widget.modified_editor.interface(), delegated);
    try std.testing.expectEqual(delegated, tab.codeEditorControl().?.interface());
    try delegated.setPosition(.{ .lineNumber = 2, .column = 1 });
    try std.testing.expectEqual(@as(usize, 2), delegated.getSelection().positionLineNumber);
    try std.testing.expectEqual(widget.original_editor, widget.focusedEditor());
    // Each inner editor owns its own find controller, including on read-only snapshots.
    var find_key = ui.KeyEvent{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(wb, &find_key));
    try std.testing.expect(tab.diff.?.widget.original_editor.getContribution(RegisteredFind).?.isOpen());
    try std.testing.expect(!tab.editor.getContribution(RegisteredFind).?.isOpen());
    try tab.diff.?.widget.original_editor.getContribution(RegisteredFind).?.startReplace();
    try std.testing.expect(!tab.diff.?.widget.original_editor.getContribution(RegisteredFind).?.state.is_replace_revealed);
    try wb.commands.execute("workbench.action.compareEditor.focusOtherSide");
    try std.testing.expectEqual(widget.modified_editor, widget.focusedEditor());
    find_key = .{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(dispatchWindowKey(wb, &find_key));
    try std.testing.expect(tab.editor.getContribution(RegisteredFind).?.isOpen());
    try wb.commands.execute("diffEditor.setViewMode.inline");
    try finishConfigurationUpdates(wb);
    try std.testing.expect(tab.diff.?.widget.inlineMode());
    try wb.commands.execute("diffEditor.setViewMode.sideBySide");
    try finishConfigurationUpdates(wb);
    try std.testing.expect(tab.diff.?.widget.sideBySide());
    try wb.commands.execute("toggle.diff.ignoreTrimWhitespace");
    try finishConfigurationUpdates(wb);
    try std.testing.expect(!tab.diff.?.widget.currentOptions().ignore_trim_whitespace);
    const current = tab.diff.?.widget;
    const diff_commands = @import("../vs/editor/browser/widget/diffEditor/commands.zig");
    const command_argument = @import("../vs/platform/commands/common/commands.zig").CommandArgument;
    var destination: ?@import("../vs/editor/common/core/range.zig").Range = null;
    const dry_run = diff_commands.SwitchSideArguments{ .dry_run = true, .destination_selection = &destination };
    try std.testing.expect(try wb.commands.platform.executeWithArgument("diffEditor.switchSide", command_argument.from(diff_commands.SwitchSideArguments, &dry_run)));
    try std.testing.expectEqual(current.mapToOtherSide(), destination.?);
    try std.testing.expectEqual(current.modified_editor, current.focusedEditor());
    try wb.commands.execute("diffEditor.switchSide");
    try std.testing.expectEqual(current.original_editor, current.focusedEditor());
    var next_review: ui.KeyEvent = .{ .key = .f7 };
    try std.testing.expect(dispatchWindowKey(wb, &next_review));
    try std.testing.expect(current.accessible_viewer.visible());
    var review_down: ui.KeyEvent = .{ .key = .down };
    try std.testing.expect(tab.handleDiffKey(&review_down));
    try std.testing.expect(current.accessible_viewer.model.?.current_element_index > 0);
    var review_close: ui.KeyEvent = .{ .key = .escape };
    try std.testing.expect(tab.handleDiffKey(&review_close));
    try std.testing.expect(!current.accessible_viewer.visible());
    try wb.commands.execute("editor.action.diffReview.next");
    try std.testing.expect(current.accessible_viewer.visible());
    try wb.commands.execute("editor.action.diffReview.prev");
    try std.testing.expect(current.accessible_viewer.visible());
    try std.testing.expect(tab.handleDiffKey(&review_close));
    try std.testing.expect(!current.accessible_viewer.visible());
    try wb.commands.execute("diffEditor.toggleCollapseUnchangedRegions");
    try std.testing.expect(tab.diff.?.widget.currentOptions().hide_unchanged_regions);
    try wb.commands.execute("diffEditor.showAllUnchangedRegions");
    try wb.commands.execute("diffEditor.collapseAllUnchangedRegions");

    // Open the focused revision as its own read-only editor over the very
    // same document, using the upstream Ctrl+K, Shift+O chord.
    current.setFocus(.original);
    const original_model = current.originalModel();
    const original_input = tab.diff.?.original_input.interface();
    const chord: ui.KeyEvent = .{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
    const open: ui.KeyEvent = .{ .key = .{ .char = 'o' }, .mods = .{ .shift = true } };
    try std.testing.expect(dispatchWindowKey(wb, &chord));
    try std.testing.expect(dispatchWindowKey(wb, &open));
    const resource_tab = wb.activeTab().?;
    try std.testing.expect(!resource_tab.isDiff());
    try std.testing.expect(resource_tab.text_resource_input != null);
    try std.testing.expectEqual(original_input, resource_tab.input);
    try std.testing.expectEqual(original_model, resource_tab.editor.model);
    try std.testing.expect(resource_tab.editor.isReadOnly());
    _ = try wb.closeActive();
    try std.testing.expectEqual(tab, wb.activeTab().?);
    current.setFocus(.modified);
    try wb.commands.execute("workbench.action.compareEditor.openSide");
    try std.testing.expectEqual(current.modifiedModel(), wb.activeTab().?.editor.model);
    try std.testing.expect(wb.activeTab().?.editor.isReadOnly());
}

test "Diff editor commands: CodeLens action uses the active provider context and command picker" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const Provider = struct {
        runs: usize = 0,
        refresh: bool = false,
        changed: @import("../vs/base/common/event.zig").Emitter(void),
        pending: ?struct { value: languages.CodeLens, callback: languages.CodeLensResolveCallback } = null,
        fn provide(context: *anyopaque, arena: Allocator, model: ITextModel, _: CancellationToken) !?languages.CodeLensList {
            const self: *@This() = @ptrCast(@alignCast(context));
            const line1 = try model.getLineContent(1);
            defer line1.deinit();
            return .{ .lenses = try arena.dupe(languages.CodeLens, &.{.{ .range = Range.init(1, 1, 1, 1), .command = if (self.refresh and std.mem.eql(u8, line1.items, "new")) null else .{ .id = "test.runLens", .title = "Run lens" } }}) };
        }
        fn requestResolve(context: *anyopaque, _: Allocator, _: ITextModel, symbol: languages.CodeLens, callback: languages.CodeLensResolveCallback) !?@import("../vs/base/common/lifecycle.zig").IDisposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.pending = .{ .value = symbol, .callback = callback };
            return .{ .context = self, .disposeFn = cancelResolve };
        }
        fn cancelResolve(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.pending = null;
        }
        fn run(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "lens.txt", "old");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{}, 100, 12);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old", "new", "Original", "Modified");
    const tab = wb.activeTab().?;
    const widget = tab.diff.?.widget;
    const Lens = @import("../vs/editor/contrib/codelens/browser/codelensController.zig").CodeLensContribution;
    try std.testing.expect(widget.original_editor.getInstantiatedContribution(Lens) == null);
    try std.testing.expect(widget.modified_editor.getInstantiatedContribution(Lens) == null);
    var options = widget.currentOptions();
    options.diff_code_lens = true;
    _ = try widget.updateOptions(options);
    var provider: Provider = .{ .changed = .init(a) };
    defer provider.changed.deinit();
    try wb.commands.registerCommand(.{ .id = "test.runLens", .context = &provider, .run = Provider.run }, .{ .id = "test.runLens", .title = "Run lens" }, .{ .show_in_palette = false });
    defer wb.commands.unregister("test.runLens");
    const registration = try wb.language_extensions.features.?.code_lens_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_code_lenses = Provider.provide, .on_did_change = &provider.changed, .request_resolve_code_lens = Provider.requestResolve });
    var registered = true;
    defer if (registered) registration.dispose();
    for (0..24) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
    try std.testing.expect(tab.editor.getInstantiatedContribution(Lens).?.enabled);
    try std.testing.expect(widget.original_editor.getInstantiatedContribution(Lens) != null);
    try std.testing.expect(widget.modified_editor.getInstantiatedContribution(Lens).?.editor == tab.editor);
    try std.testing.expect(tab.editor.has_code_lens_provider);
    const source = wb.commands.source();
    const picks = try source.get_picks(source.context, a);
    defer a.free(picks);
    for (picks) |pick| {
        if (std.mem.eql(u8, pick.command_id, "codelens.showLensesInCurrentLine")) break;
    } else return error.CodeLensCommandMissing;
    try wb.commands.execute("codelens.showLensesInCurrentLine");
    for (0..12) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
    try std.testing.expect(wb.quick_access.isPickOpen());
    const picker = wb.quick_access.inputService().pickerRef();
    try std.testing.expectEqualStrings("Run lens", picker.activeItem().?.label);
    // The provider refreshes while the quick picker still contains the
    // original resolved command. Its replacement hasn't resolved yet.
    const controller = tab.editor.getInstantiatedContribution(Lens).?;
    const picked_model = controller.model.?;
    provider.refresh = true;
    try provider.changed.fire({});
    for (0..24) |_| {
        _ = wb.window_events.dispatch(std.math.maxInt(i64));
        if (provider.pending != null and controller.model != picked_model) break;
    }
    try std.testing.expect(controller.model != picked_model);
    try std.testing.expect(provider.pending != null);
    try std.testing.expect(controller.model.?.lenses.items[0].symbol.command == null);
    try std.testing.expect(wb.quick_access.isPickOpen());
    picker.accept();
    try std.testing.expectEqual(1, provider.runs);
    const pending = provider.pending.?;
    provider.pending = null;
    var resolved = pending.value;
    resolved.command = .{ .id = "test.runLens", .title = "Run lens" };
    pending.callback.complete(pending.callback.context, resolved);
    registration.dispose();
    registered = false;
    try std.testing.expect(!tab.editor.has_code_lens_provider);
    const cached = tab.editor.getInstantiatedContribution(Lens).?;
    try std.testing.expectEqual(@as(usize, 1), cached.widgets.items.len);
    const expiry = cached.cache_expiry.at orelse return error.TestExpectedCodeLensExpiry;
    for (0..128) |_| {
        if (wb.window_events.nextTimeout(expiry - 1, 1) != 0) break;
        _ = wb.window_events.dispatch(expiry - 1);
    }
    try std.testing.expectEqual(@as(usize, 1), cached.widgets.items.len);
    for (0..128) |_| {
        if (cached.cache_expiry.at == null) break;
        _ = wb.window_events.dispatch(expiry);
    }
    try std.testing.expect(cached.cache_expiry.at == null);
    try std.testing.expectEqual(@as(usize, 0), cached.widgets.items.len);
    const cache = try wb.instantiation.invokeFunction(@import("../vs/editor/contrib/codelens/browser/codeLensCache.zig").getCodeLensCache, .{});
    try std.testing.expect((try cache.get(tab.editor.model)) == null);
    const after = try source.get_picks(source.context, a);
    defer a.free(after);
    for (after) |pick| try std.testing.expect(!std.mem.eql(u8, pick.command_id, "codelens.showLensesInCurrentLine"));
}

test "Diff editor commands: Quick Fix queries the focused real model and executes the selected action" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const Controller = @import("../vs/editor/contrib/codeAction/browser/codeActionController.zig").CodeActionController;
    const Provider = struct {
        last_invoked: ?ITextModel = null,
        runs: usize = 0,
        const kinds: []const []const u8 = &.{ "quickfix", "refactor" };
        fn provide(context: *anyopaque, arena: Allocator, model: ITextModel, _: Range, action_context: languages.CodeActionContext, _: CancellationToken) !languages.CodeActionList {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (action_context.trigger_kind == 1) self.last_invoked = model;
            const ranges = try arena.dupe(Range, &.{Range.init(1, 1, 1, 3)});
            return .{ .actions = try arena.dupe(languages.CodeAction, &.{ .{ .title = "Fix selection", .kind = "quickfix", .is_preferred = true, .ranges = ranges, .command = .{ .id = "test.runCodeAction", .title = "Fix selection" } }, .{ .title = "Refactor selection", .kind = "refactor", .command = .{ .id = "test.runCodeAction", .title = "Refactor selection" } } }) };
        }
        fn run(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "actions.txt", "old");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{}, 100, 12);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old", "new", "Original", "Modified");
    const tab = wb.activeTab().?;
    const widget = tab.diff.?.widget;
    var options = widget.currentOptions();
    options.original_editable = true;
    options.read_only = false;
    _ = try widget.updateOptions(options);
    var provider: Provider = .{};
    try wb.commands.registerCommand(.{ .id = "test.runCodeAction", .context = &provider, .run = Provider.run }, .{ .id = "test.runCodeAction", .title = "Run quick fix" }, .{ .show_in_palette = false });
    defer wb.commands.unregister("test.runCodeAction");
    const registration = try wb.language_extensions.features.?.code_action_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_code_actions = Provider.provide, .provided_kinds = Provider.kinds });
    defer registration.dispose();
    try std.testing.expect(widget.modified_editor.has_code_action_provider);
    try std.testing.expect(widget.original_editor.has_code_action_provider);
    for (0..24) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
    try std.testing.expect(widget.original_editor.getInstantiatedContribution(Controller) != null);
    try std.testing.expect(widget.modified_editor.getInstantiatedContribution(Controller) != null);
    try wb.commands.execute("editor.action.quickFix");
    for (0..12) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
    try std.testing.expect(provider.last_invoked.?.eql(widget.modified_editor.model.interface()));
    const menu = wb.context_menu_service.current orelse return error.MissingCodeActionMenu;
    try std.testing.expectEqualStrings("Quick Fix", menu.items.items[0].label);
    try std.testing.expectEqualStrings("Fix selection", menu.items.items[1].label);
    try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .home }));
    const controller = widget.modified_editor.getInstantiatedContribution(Controller).?;
    try std.testing.expect(wb.context_keys.interface().getContextKeyValue("codeActionMenuVisible").boolean);
    try std.testing.expectEqual(@as(usize, 1), controller.highlight_ids.len);
    try std.testing.expectEqual(Range.init(1, 1, 1, 3), widget.modified_editor.model.getDecorationRange(controller.highlight_ids[0]).?);
    try wb.commands.execute("selectNextCodeAction");
    try std.testing.expectEqual(@as(usize, 0), controller.highlight_ids.len);
    try wb.commands.execute("selectPrevCodeAction");
    try std.testing.expectEqual(@as(usize, 1), controller.highlight_ids.len);
    try wb.commands.execute("acceptSelectedCodeAction");
    try std.testing.expectEqual(@as(usize, 1), provider.runs);
    try std.testing.expectEqual(@as(usize, 0), controller.highlight_ids.len);
    try std.testing.expect(!wb.context_keys.interface().getContextKeyValue("codeActionMenuVisible").boolean);
    widget.setFocus(.original);
    try wb.commands.execute("editor.action.quickFix");
    for (0..12) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
    try std.testing.expect(provider.last_invoked.?.eql(widget.original_editor.model.interface()));
    try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .escape }));
    try std.testing.expectEqual(@as(usize, 1), provider.runs);
    // An unavailable scoped action uses the shared model-anchored message,
    // not the terminal status line. The registered Escape action clears it.
    const original_controller = widget.original_editor.getInstantiatedContribution(Controller).?;
    original_controller.manualTriggerAtCurrentPosition("No organize imports action available", .OrganizeImports, .{ .include = @import("../vs/editor/contrib/codeAction/common/types.zig").CodeActionKind.SourceOrganizeImports, .include_source_actions = true }, .IfSingle);
    for (0..12) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
    const MessageController = @import("../vs/editor/contrib/message/browser/messageController.zig").MessageController;
    const message = widget.original_editor.getInstantiatedContribution(MessageController) orelse return error.MissingEditorMessage;
    try std.testing.expect(message.isVisible());
    const LightBulb = @import("../vs/editor/contrib/codeAction/browser/lightBulbWidget.zig").LightBulbWidget;
    const bulb = widget.original_editor.getInstantiatedContribution(LightBulb) orelse return error.MissingLightBulb;
    try std.testing.expectEqual(1, bulb.on_click.listenerCount());
    try std.testing.expect(bulb != widget.modified_editor.getInstantiatedContribution(LightBulb).?);
    const mouse_listeners = widget.original_editor.on_did_mouse_event.listenerCount();
    try std.testing.expectEqualStrings("No organize imports action available", message.message.?);
    try std.testing.expect(wb.context_keys.interface().getContextKeyValue("messageVisible").boolean);
    try wb.commands.execute("leaveEditorMessage");
    try std.testing.expect(!message.isVisible());
    try std.testing.expectEqual(mouse_listeners - 1, widget.original_editor.on_did_mouse_event.listenerCount());
    try message.showMessage("Another message", widget.original_editor.modelCursorPosition());
    try std.testing.expectEqual(mouse_listeners, widget.original_editor.on_did_mouse_event.listenerCount());
    original_controller.unbind();
    try std.testing.expect(message.isVisible());
    try std.testing.expectEqual(0, bulb.on_click.listenerCount());
    try std.testing.expectEqual(bulb, widget.original_editor.getContribution(LightBulb).?);
    try wb.commands.execute("leaveEditorMessage");
    try std.testing.expect(!wb.context_keys.interface().getContextKeyValue("messageVisible").boolean);
}

test "Diff editor commands: refactor preview shows real multi-diff models and applies only checked changes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bulk = @import("../vs/editor/browser/services/bulkEditService.zig");
    const Pane = @import("../vs/workbench/contrib/bulkEdit/browser/preview/bulkEditPane.zig").BulkEditPane;
    const Probe = struct {
        result: ?bulk.IBulkEditResult = null,
        failure: ?anyerror = null,
        fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (reply) |value| self.result = value else |err| self.failure = err;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "preview.txt", "old");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    const original = wb.activeTab().?.editor.model;
    const initial_panel = wb.geometry().panelShown();
    try std.testing.expect(wb.bulk_edit_api.hasPreviewHandler());
    try std.testing.expect(wb.views_api.getViewWithId(Pane) == null);
    try std.testing.expect(try wb.views_api.openView(Pane, true) == null);
    try std.testing.expectEqual(initial_panel, wb.geometry().panelShown());
    const Reveal = struct {
        window: @TypeOf(wb),
        enabled_before_input: bool = false,

        fn opened(event: @import("../vs/workbench/browser/parts/paneCompositePart.zig").OpenEvent, self: *@This()) !void {
            if (std.mem.eql(u8, event.id, Pane.ID)) {
                self.enabled_before_input = self.window.context_keys.interface().getContextKeyValue("refactorPreview.enabled").boolean and !self.window.views_api.getViewWithId(Pane).?.hasInput();
            }
        }
    };
    var reveal = Reveal{ .window = wb };
    const opening = try wb.panel_part.pane.on_did_pane_composite_open.listenDisposable(&reveal, Reveal.opened);
    defer opening.dispose();
    const edits = [_]languages.WorkspaceResourceEdit{
        .{ .text = .{ .resource = original.uri(), .range = Range.init(1, 1, 1, 2), .text = "b", .metadata = .{ .label = "Change first", .needs_confirmation = true } } },
        .{ .text = .{ .resource = original.uri(), .range = Range.init(1, 2, 1, 3), .text = "a", .metadata = .{ .label = "Change second" } } },
    };
    var probe: Probe = .{};
    const pending = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{ .show_preview = true }, .{ .context = &probe, .complete = Probe.complete });
    try std.testing.expect(pending != null);
    const pane = wb.views_api.getViewWithId(Pane).?;
    try std.testing.expect(pane.hasInput());
    try std.testing.expectEqualStrings(Pane.ID, wb.geometry().activePanelId());
    try std.testing.expect(reveal.enabled_before_input);
    try std.testing.expectEqual(pane, wb.views_api.getActiveViewWithId(Pane).?);
    try std.testing.expect(wb.panel_part.pane.bar.findItem(Pane.ID).?.visible);
    try std.testing.expect(wb.view_descriptor_service.getViewContainerByViewId(Pane.ID) != null);
    for (0..32) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io) + 1000);
    const session = pane.session.?;
    try std.testing.expect(session.provider.ready and session.tree_view != null);
    try expectLine(original, 1, "old");
    try std.testing.expectEqual(@as(usize, 1), session.operations.checked.checked_count);
    // The pane's tree opens the registered transient multi-diff input.
    try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .enter }));
    for (0..32) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io) + 1000);
    const tab = wb.activeTab().?;
    try std.testing.expect(multi_diff_editor_mod.fromTab(tab) != null);
    try std.testing.expect(multi_diff_editor_mod.fromTab(tab).?.input.is_transient);
    const resources = try session.provider.resources(a);
    defer a.free(resources);
    const preview_model = wb.model_service_api.getModel(resources[0].modified.?).?.textEditorModel;
    try expectLine(preview_model, 1, "oad");
    session.operations.checked.updateChecked(0, true);
    session.operations.checked.updateChecked(1, false);
    for (0..32) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io) + 1000);
    try expectLine(preview_model, 1, "bld");
    try expectLine(original, 1, "old");
    try wb.commands.execute("refactorPreview.apply");
    for (0..32) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io) + 1000);
    try std.testing.expect(probe.failure == null and probe.result.?.is_applied);
    try std.testing.expectEqual(@as(usize, 1), probe.result.?.edit_count);
    try expectLine(original, 1, "bld");
    try std.testing.expect(!pane.hasInput());
    try std.testing.expectEqual(initial_panel, wb.geometry().panelShown());
    try std.testing.expect(!wb.context_keys.interface().getContextKeyValue("refactorPreview.enabled").boolean);
    try std.testing.expect(wb.view_descriptor_service.getViewContainerByViewId(Pane.ID) == null);
    try std.testing.expect(!wb.panel_part.pane.bar.findItem(Pane.ID).?.visible);
    try std.testing.expect(multi_diff_editor_mod.fromTab(wb.activeTab().?) == null);
}

test "Diff editor commands: refactor preview restores per-grouping tree state and uses registered title and context menus" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bulk = @import("../vs/editor/browser/services/bulkEditService.zig");
    const Probe = struct {
        result: ?bulk.IBulkEditResult = null,
        failure: ?anyerror = null,
        fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (reply) |value| self.result = value else |err| self.failure = err;
        }
    };
    const Title = struct {
        fn click(wb: *Workbench, id: []const u8) !void {
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const rect = wb.geometry().panelRect();
            const x = rect.x.snap();
            const y = rect.y.snap();
            for (x..x + rect.w.snap()) |column| {
                const hit = panel_part_mod.hitTitleAction(&wb.panel_part, rect, column, y) orelse continue;
                if (std.mem.eql(u8, hit, id)) {
                    try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = column, .y = y });
                    return;
                }
            }
            return error.ExpectedTitleAction;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var edits: [12]languages.WorkspaceResourceEdit = undefined;
    for (&edits, 0..) |*edit, i| {
        const filename = try std.fmt.allocPrint(scratch, "file-{d:0>2}.txt", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = "old" });
        const path = try tmp.dir.realPathFileAlloc(io, filename, scratch);
        edit.* = .{ .text = .{
            .resource = .{ .scheme = "file", .path = .{ .raw = path } },
            .range = Range.init(1, 1, 1, 4),
            .text = "new",
            .metadata = .{ .label = if (i < 6) "First category" else "Second category" },
        } };
    }
    const window = try TestWindow.init(a, io, &.{}, 110, 24);
    defer window.deinit();
    const wb = window.workbench;
    var probe: Probe = .{};
    _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{ .show_preview = true }, .{ .context = &probe, .complete = Probe.complete });
    const pane = wb.views_api.getViewWithId(@import("../vs/workbench/contrib/bulkEdit/browser/preview/bulkEditPane.zig").BulkEditPane).?;
    for (0..5000) |_| {
        if (pane.session.?.tree_view != null) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    const tree = pane.session.?.tree_view orelse return error.ExpectedPreviewTree;
    try std.testing.expect(pane.group_by_file);
    const root = try tree.tree.model.getNode(null);
    try std.testing.expectEqual(@as(usize, 12), root.children.items.len);
    for (root.children.items, 0..) |node, index| try std.testing.expectEqual(index >= 10, node.collapsed);
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    const initial_body = pane.body.element.?;
    const chosen = root.children.items[2];
    const chosen_key = chosen.element.?.file.operation.key;
    tree.tree.view.setSelectionNode(chosen);
    // The actual twisty cell collapses the file.
    const anchor = tree.selectedAnchor().?;
    try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = anchor.x + 1, .y = anchor.y });
    try std.testing.expect(chosen.collapsed);
    tree.tree.view.widget.view.setScrollTop(2);
    const file_scroll = tree.tree.view.widget.view.scroll_top;

    try Title.click(wb, "refactorPreview.groupByType");
    try std.testing.expect(!pane.group_by_file);
    const category_root = try tree.tree.model.getNode(null);
    try std.testing.expectEqual(@as(usize, 2), category_root.children.items.len);
    const category_first = category_root.children.items[0];
    try std.testing.expect(!category_first.collapsed);
    _ = try tree.tree.setCollapsed(category_first.element, true, false);
    tree.tree.view.setSelectionNode(category_root.children.items[1]);
    const category_key = tree.selected().?.category.category.key;
    try Title.click(wb, "refactorPreview.groupByFile");
    try std.testing.expect(pane.group_by_file);
    try std.testing.expectEqualStrings(chosen_key, tree.selected().?.file.operation.key);
    try std.testing.expect(tree.tree.selection().?.collapsed);
    try std.testing.expectEqual(file_scroll, tree.tree.view.widget.view.scroll_top);

    try Title.click(wb, "refactorPreview.groupByType");
    try std.testing.expect(!pane.group_by_file);
    try std.testing.expectEqualStrings(category_key, tree.selected().?.category.category.key);
    try std.testing.expect((try tree.tree.model.getNode(null)).children.items[0].collapsed);

    // The registered context menu exposes the same actions and toggle state.
    try renderFrame(wb, &frame.writer);
    const context_anchor = tree.selectedAnchor().?;
    try dispatchWindowPointer(wb, .{ .kind = .down, .button = .right, .x = context_anchor.x + 5, .y = context_anchor.y });
    const menu = wb.context_menu_service.current orelse return error.ExpectedPreviewContextMenu;
    var found_toggle = false;
    var found_apply = false;
    var found_discard = false;
    for (menu.items.items) |item| {
        if (std.mem.eql(u8, item.label, "Group Changes By Type")) {
            found_toggle = true;
            try std.testing.expect(item.checked and item.enabled);
        } else if (std.mem.eql(u8, item.label, "Apply Refactoring")) {
            found_apply = true;
        } else if (std.mem.eql(u8, item.label, "Discard Refactoring")) {
            found_discard = true;
        }
    }
    try std.testing.expect(found_toggle and found_apply and found_discard);
    try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .end }));
    try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .enter }));
    try std.testing.expect(pane.group_by_file);
    try std.testing.expectEqualStrings(chosen_key, tree.selected().?.file.operation.key);
    try wb.commands.execute("refactorPreview.discard");
    try std.testing.expect(!pane.hasInput());
    try std.testing.expect(probe.failure == null and !probe.result.?.is_applied);

    // A button activates on a matching release, even if the view redraws
    // between the two events. Moving from Apply to Discard cancels the click.
    probe = .{};
    _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{ .show_preview = true }, .{ .context = &probe, .complete = Probe.complete });
    try renderFrame(wb, &frame.writer);
    try std.testing.expectEqual(initial_body, pane.body.element.?);
    try std.testing.expectEqual(initial_body, pane.chrome_root.?.parent.?);
    const body = pane.body.element.?.boundingRect();
    var button: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = body.x.snap() + 2, .y = body.bottom().snap() - 1 };
    try dispatchWindowPointer(wb, button);
    try std.testing.expect(pane.hasInput());
    button.x = body.x.snap() + 11;
    button.kind = .up;
    try dispatchWindowPointer(wb, button);
    try std.testing.expect(pane.hasInput());
    button.kind = .down;
    try dispatchWindowPointer(wb, button);
    try renderFrame(wb, &frame.writer);
    button.kind = .up;
    try dispatchWindowPointer(wb, button);
    try std.testing.expect(!pane.hasInput());
    try std.testing.expect(probe.failure == null and !probe.result.?.is_applied);
}

test "Diff editor commands: workspace text and file edit groups share real model undo and redo" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bulk = @import("../vs/editor/browser/services/bulkEditService.zig");
    const Probe = struct {
        result: ?bulk.IBulkEditResult = null,
        failure: ?anyerror = null,
        fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (reply) |value| self.result = value else |err| self.failure = err;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "original.txt", "old");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    const model = wb.activeTab().?.editor.model;
    const absolute = try @import("../vs/workbench/services/textfile/common/textFileService.zig").absolutePath(a, io, path);
    defer a.free(absolute);
    const directory = std.fs.path.dirname(absolute).?;
    const created_path = try std.fs.path.join(a, &.{ directory, "created.txt" });
    defer a.free(created_path);
    const moved_path = try std.fs.path.join(a, &.{ directory, "moved.txt" });
    defer a.free(moved_path);
    const created: std.Uri = .{ .scheme = "file", .path = .{ .raw = created_path } };
    const moved: std.Uri = .{ .scheme = "file", .path = .{ .raw = moved_path } };
    const edits = [_]languages.WorkspaceResourceEdit{
        .{ .file = .{ .new_resource = created, .options = .{ .contents = "created" } } },
        .{ .text = .{ .resource = model.uri(), .range = Range.init(1, 1, 1, 4), .text = "new" } },
        .{ .file = .{ .old_resource = created, .new_resource = moved } },
    };
    var probe: Probe = .{};
    _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{}, .{ .context = &probe, .complete = Probe.complete });
    for (0..5000) |_| {
        if (probe.result != null or probe.failure != null) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.result.?.is_applied);
    try std.testing.expectEqual(@as(usize, 3), probe.result.?.edit_count);
    try expectLine(model, 1, "new");
    const bytes = try wb.file_service_api.readFile(a, moved);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("created", bytes);
    try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(created));
    try model.undo();
    try expectLine(model, 1, "old");
    try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(created));
    try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(moved));
    try model.redo();
    try expectLine(model, 1, "new");
    const redone = try wb.file_service_api.readFile(a, moved);
    defer a.free(redone);
    try std.testing.expectEqualStrings("created", redone);
}

test "Diff editor commands: multi-resource text edit installs one labeled workspace element" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bulk = @import("../vs/editor/browser/services/bulkEditService.zig");
    const Probe = struct {
        result: ?bulk.IBulkEditResult = null,
        failure: ?anyerror = null,
        fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (reply) |value| self.result = value else |err| self.failure = err;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first_path = try seedFile(a, io, &tmp, "first.txt", "first");
    defer a.free(first_path);
    const second_path = try seedFile(a, io, &tmp, "second.txt", "second");
    defer a.free(second_path);
    const window = try TestWindow.init(a, io, &.{ first_path, second_path }, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    const Model = @import("../vs/editor/common/model/textModel.zig").TextModel;
    var first: ?*Model = null;
    var second: ?*Model = null;
    for (wb.part.group_views.items) |pane| for (pane.tabs.items) |tab| {
        if (std.mem.eql(u8, std.fs.path.basename(tab.editor.path), "first.txt")) first = tab.editor.model;
        if (std.mem.eql(u8, std.fs.path.basename(tab.editor.path), "second.txt")) second = tab.editor.model;
    };
    const left = first orelse return error.FirstEditorMissing;
    const right = second orelse return error.SecondEditorMissing;
    const edits = [_]languages.WorkspaceResourceEdit{
        .{ .text = .{ .resource = left.uri(), .text = "replaced first" } },
        .{ .text = .{ .resource = right.uri(), .range = Range.init(1, 1, 1, 1), .text = "replaced " } },
    };
    var probe: Probe = .{};
    _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{ .label = "Refactor Both", .code = "test.refactor" }, .{ .context = &probe, .complete = Probe.complete });
    for (0..5000) |_| {
        if (probe.result != null or probe.failure != null) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.result.?.is_applied);
    const service = left.getUndoRedoService();
    const entry = (try service.getLastElement(left.uri())).?;
    const edit_stack = @import("../vs/editor/common/model/editStack.zig");
    try std.testing.expect(edit_stack.EditStackElement.fromPlatform(entry).? == .multi_model);
    try std.testing.expectEqual(entry, (try service.getLastElement(right.uri())).?);
    try std.testing.expectEqualStrings("Refactor Both", entry.label());
    try expectLine(left, 1, "replaced first");
    try expectLine(right, 1, "replaced second");
    try left.undo();
    try expectLine(left, 1, "first");
    try expectLine(right, 1, "second");
    try right.redo();
    try expectLine(left, 1, "replaced first");
    try expectLine(right, 1, "replaced second");
}

test "Diff editor commands: workspace undo and redo asynchronously reopen a closed affected model" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
    const bulk = @import("../vs/editor/browser/services/bulkEditService.zig");
    const models = @import("../vs/workbench/services/textmodelResolver/common/textModelResolverService.zig");
    const Probe = struct {
        result: ?bulk.IBulkEditResult = null,
        failure: ?anyerror = null,
        fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (reply) |value| self.result = value else |err| self.failure = err;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first_path = try seedFile(a, io, &tmp, "first.txt", "first");
    defer a.free(first_path);
    const second_path = try seedFile(a, io, &tmp, "second.txt", "second");
    defer a.free(second_path);
    const window = try TestWindow.init(a, io, &.{ first_path, second_path }, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    const pane = wb.activePane().?;
    const first_tab = pane.tabs.items[0];
    const second_tab = pane.tabs.items[1];
    try pane.activateTab(first_tab);
    const first = first_tab.editor;
    const second = second_tab.editor;
    try first.setSelections(&.{Selection.init(1, 3, 1, 3)});
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const second_uri = try @import("../vs/base/common/stdUri.zig").clone(arena.allocator(), second.model.uri());
    const edits = [_]languages.WorkspaceResourceEdit{
        .{ .text = .{ .resource = first.model.uri(), .text = "new first" } },
        .{ .text = .{ .resource = second_uri, .text = "new second" } },
    };
    var probe: Probe = .{};
    _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{ .editor = first, .label = "Edit Both" }, .{ .context = &probe, .complete = Probe.complete });
    for (0..5000) |_| {
        if (probe.result != null or probe.failure != null) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.result.?.is_applied);
    try second.save();
    try pane.activateTab(second_tab);
    try wb.commands.execute("workbench.action.closeActiveEditor");
    for (0..5000) |_| {
        if (wb.model_service_api.getModel(second_uri) == null) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);
    try pane.activateTab(first_tab);
    const undo_service = first.model.getUndoRedoService();
    try first.undo();
    try std.testing.expectEqual(@as(usize, 1), undo_service.pending_workspace_preparations.count());
    try expectLine(first.model, 1, "new first");
    // Grow the resource stack map while preparation is pending; the
    // continuation must relookup stack keys instead of retaining map pointers.
    const unrelated = try arena.allocator().alloc(std.Uri, 128);
    for (unrelated, 0..) |*resource, index| {
        resource.* = try std.Uri.parse(try std.fmt.allocPrint(arena.allocator(), "file:///unrelated-{d}.txt", .{index}));
    }
    const NoOp = struct {
        fn invoke(_: *anyopaque) !void {}
        fn dispose(_: *anyopaque) void {}
    };
    try undo_service.pushElement(.{ .workspace = .{ .context = @constCast(&{}), .resources = unrelated, .label = "Unrelated history", .code = "test", .undo_fn = NoOp.invoke, .redo_fn = NoOp.invoke, .dispose_fn = NoOp.dispose } }, null, null);
    for (0..5000) |_| {
        if (undo_service.pending_workspace_preparations.count() == 0) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expectEqual(@as(usize, 0), undo_service.pending_workspace_preparations.count());
    try expectLine(first.model, 1, "first");
    try std.testing.expectEqual(Selection.init(1, 3, 1, 3), first.modelSelection());
    {
        var reopened = try wb.text_model_api.acquireModelReference(second_uri);
        defer reopened.dispose();
        try expectLine(reopened.object.textEditorModel, 1, "second");
        // Save the unmounted undo result, allowing the resolver to release
        // that working copy again before the reverse operation.
        try models.TextModelResolverService.documentOf(reopened).save();
    }
    for (0..5000) |_| {
        if (wb.model_service_api.getModel(second_uri) == null) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);
    try first.redo();
    try std.testing.expectEqual(@as(usize, 1), undo_service.pending_workspace_preparations.count());
    for (0..5000) |_| {
        if (undo_service.pending_workspace_preparations.count() == 0) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try expectLine(first.model, 1, "new first");
    {
        var reopened = try wb.text_model_api.acquireModelReference(second_uri);
        defer reopened.dispose();
        try expectLine(reopened.object.textEditorModel, 1, "new second");
        try models.TextModelResolverService.documentOf(reopened).save();
    }
    for (0..5000) |_| {
        if (wb.model_service_api.getModel(second_uri) == null) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);

    // Closing an owner detaches a preparation, even if the worker's result
    // is already queued. It must not apply an edit after cancellation.
    try first.undo();
    try std.testing.expectEqual(@as(usize, 1), undo_service.pending_workspace_preparations.count());
    undo_service.cancelPendingPreparations();
    try std.testing.expectEqual(@as(usize, 0), undo_service.pending_workspace_preparations.count());
    for (0..20) |_| {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try expectLine(first.model, 1, "new first");
    try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);

    // If the closed resource can no longer be resolved, upstream splits the
    // workspace element and undoes only the initiating file.
    try tmp.dir.deleteFile(io, "second.txt");
    try first.undo();
    for (0..5000) |_| {
        if (undo_service.pending_workspace_preparations.count() == 0) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expectEqual(@as(usize, 0), undo_service.pending_workspace_preparations.count());
    try expectLine(first.model, 1, "first");
    try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);
}

test "Diff editor commands: active workspace snippet edits preserve tabstops and one workspace undo element" {
    const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bulk = @import("../vs/editor/browser/services/bulkEditService.zig");
    const Probe = struct {
        result: ?bulk.IBulkEditResult = null,
        failure: ?anyerror = null,
        fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (reply) |value| self.result = value else |err| self.failure = err;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
    _ = try runGitTest(a, root, &.{ "config", "user.name", "Test User" });
    _ = try runGitTest(a, root, &.{ "config", "user.email", "test@example.com" });
    try std.testing.expect(try runGitTest(a, root, &.{ "config", "core.autocrlf", "false" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "original\nplain" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "second" });
    try std.testing.expect(try runGitTest(a, root, &.{ "add", "first.txt", "second.txt" }));
    try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "base" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "working\nplain" });
    const first_path = try std.fs.path.join(a, &.{ root, "first.txt" });
    defer a.free(first_path);
    const second_path = try std.fs.path.join(a, &.{ root, "second.txt" });
    defer a.free(second_path);
    const window = try TestWindow.init(a, io, &.{second_path}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    const second = wb.activeTab().?.editor.model;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    try git_fixture.init(wb);
    try wb.openDiff(first_path, .head, .working);
    try pumpDiffForTests(wb);
    const widget = wb.activeTab().?.diff.?.widget;
    const editor = widget.modified_editor;
    const first = editor.model;
    widget.setFocus(.modified);
    try std.testing.expect(!editor.isReadOnly());
    const edits = [_]languages.WorkspaceResourceEdit{
        .{ .text = .{ .resource = first.uri(), .range = Range.init(1, 1, 1, 8), .text = "${1:name} ${2:value}$0", .insert_as_snippet = true } },
        .{ .text = .{ .resource = first.uri(), .range = Range.init(2, 1, 2, 6), .text = "$price", .keep_whitespace = true } },
        .{ .text = .{ .resource = second.uri(), .text = "${1:inactive}$0", .insert_as_snippet = true } },
    };
    var probe: Probe = .{};
    _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{ .editor = editor, .label = "Snippet refactor" }, .{ .context = &probe, .complete = Probe.complete });
    for (0..5000) |_| {
        if (probe.result != null or probe.failure != null) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.result.?.is_applied);
    try expectLine(first, 1, "name value");
    try expectLine(first, 2, "$price");
    try expectLine(second, 1, "inactive");
    try expectLine(widget.original_editor.model, 1, "original");
    try std.testing.expect(editor.snippet_state.in_snippet_mode);
    try std.testing.expectEqual(Selection.init(1, 1, 1, 5), editor.modelSelection());
    try std.testing.expect(wb.context_keys.interface().getContextKeyValue("inSnippetMode").boolean);
    try std.testing.expect(!(wb.context_keys.interface().getContextKeyValue("hasPrevTabstop").boolean));
    try wb.commands.execute("jumpToNextSnippetPlaceholder");
    try std.testing.expectEqual(Selection.init(1, 6, 1, 11), editor.modelSelection());
    try std.testing.expect(editor.snippet_state.has_prev_tabstop);
    try wb.commands.execute("jumpToPrevSnippetPlaceholder");
    try std.testing.expectEqual(Selection.init(1, 1, 1, 5), editor.modelSelection());
    const service = first.getUndoRedoService();
    const entry = (try service.getLastElement(first.uri())).?;
    const edit_stack = @import("../vs/editor/common/model/editStack.zig");
    try std.testing.expect(edit_stack.EditStackElement.fromPlatform(entry).? == .multi_model);
    try std.testing.expectEqual(entry, (try service.getLastElement(second.uri())).?);
    try std.testing.expectEqualStrings("Snippet refactor", entry.label());
    try first.undo();
    try std.testing.expect(!editor.snippet_state.in_snippet_mode);
    try expectLine(first, 1, "working");
    try expectLine(first, 2, "plain");
    try expectLine(second, 1, "second");
    try second.redo();
    try expectLine(first, 1, "name value");
    try expectLine(first, 2, "$price");
    try expectLine(second, 1, "inactive");
}

test "Diff editor commands: refactor auto-save saves only affected mounted and unmounted working copies" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bulk = @import("../vs/editor/browser/services/bulkEditService.zig");
    const Probe = struct {
        result: ?bulk.IBulkEditResult = null,
        failure: ?anyerror = null,
        fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (reply) |value| self.result = value else |err| self.failure = err;
        }
        fn apply(self: *@This(), wb: *Workbench, edits: []const languages.WorkspaceResourceEdit) !void {
            self.* = .{};
            _ = try wb.bulk_edit_api.apply(.{ .edits = edits }, .{ .respect_auto_save_config = true }, .{ .context = self, .complete = complete });
            for (0..5000) |_| {
                if (self.result != null or self.failure != null) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            if (self.failure) |err| return err;
            try std.testing.expect(self.result.?.is_applied);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first_path = try seedFile(a, io, &tmp, "first.txt", "first");
    defer a.free(first_path);
    const second_path = try seedFile(a, io, &tmp, "second.txt", "second");
    defer a.free(second_path);
    const unrelated_path = try seedFile(a, io, &tmp, "unrelated.txt", "unrelated");
    defer a.free(unrelated_path);
    const settings_path = try seedFile(a, io, &tmp, "refactor-settings.json", "{}");
    defer a.free(settings_path);
    const absolute_second = try @import("../vs/workbench/services/textfile/common/textFileService.zig").absolutePath(a, io, second_path);
    defer a.free(absolute_second);
    const window = try TestWindow.init(a, io, &.{ first_path, unrelated_path }, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings_path});
    wb.ensureConfigurationReady();
    const Model = @import("../vs/editor/common/model/textModel.zig").TextModel;
    var first: ?*Model = null;
    var unrelated: ?*Editor = null;
    for (wb.part.group_views.items) |pane| for (pane.tabs.items) |tab| {
        if (std.mem.eql(u8, std.fs.path.basename(tab.editor.path), "first.txt")) first = tab.editor.model;
        if (std.mem.eql(u8, std.fs.path.basename(tab.editor.path), "unrelated.txt")) unrelated = tab.editor;
    };
    const mounted = first orelse return error.FirstEditorMissing;
    const other_editor = unrelated orelse return error.UnrelatedEditorMissing;
    var changes = [_]@import("../vs/editor/common/model.zig").IdentifiedSingleEditOperation{.init(Range.init(1, 1, 1, 1), @import("../vs/base/common/strings.zig").String.initBorrowed("dirty "))};
    _ = try other_editor.model.pushEditOperations(null, &changes, null, null);
    const second: std.Uri = .{ .scheme = "file", .path = .{ .raw = absolute_second } };
    const edits = [_]languages.WorkspaceResourceEdit{
        .{ .text = .{ .resource = mounted.uri(), .text = "saved first" } },
        .{ .text = .{ .resource = second, .text = "saved second" } },
    };
    var probe: Probe = .{};
    try probe.apply(wb, &edits);
    for ([_]std.Uri{ mounted.uri(), second }, [_][]const u8{ "saved first", "saved second" }) |uri, expected| {
        const bytes = try wb.file_service_api.readFile(a, uri);
        defer a.free(bytes);
        try std.testing.expectEqualStrings(expected, bytes);
    }
    try std.testing.expect(other_editor.isDirty());
    const bytes = try wb.file_service_api.readFile(a, other_editor.model.uri());
    defer a.free(bytes);
    try std.testing.expectEqualStrings("unrelated", bytes);
    try wb.setUserConfigurationValue("files.refactoring.autoSave", .{ .bool = false });
    const next = [_]languages.WorkspaceResourceEdit{
        .{ .text = .{ .resource = mounted.uri(), .text = "not saved" } },
        .{ .text = .{ .resource = second, .text = "not saved" } },
    };
    try probe.apply(wb, &next);
    const unchanged = try wb.file_service_api.readFile(a, second);
    defer a.free(unchanged);
    try std.testing.expectEqualStrings("saved second", unchanged);
    try std.testing.expect(wb.working_copy_service.isDirty(absolute_second, null));
}

test "Diff editor commands: renaming a dirty file preserves contents and view state through workspace undo" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bulk = @import("../vs/editor/browser/services/bulkEditService.zig");
    const Probe = struct {
        result: ?bulk.IBulkEditResult = null,
        failure: ?anyerror = null,
        fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (reply) |value| self.result = value else |err| self.failure = err;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "before.txt", "first\nsecond");
    defer a.free(path);
    const absolute = try @import("../vs/workbench/services/textfile/common/textFileService.zig").absolutePath(a, io, path);
    defer a.free(absolute);
    const target_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(absolute).?, "after.txt" });
    defer a.free(target_path);
    const window = try TestWindow.init(a, io, &.{path}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    const original = wb.activeTab().?.editor;
    var changes = [_]@import("../vs/editor/common/model.zig").IdentifiedSingleEditOperation{.init(Range.init(2, 7, 2, 7), @import("../vs/base/common/strings.zig").String.initBorrowed("!"))};
    _ = try original.model.pushEditOperations(null, &changes, null, null);
    try original.setCursorPosition(.init(2, 3));
    try std.testing.expect(original.isDirty());
    const target: std.Uri = .{ .scheme = "file", .path = .{ .raw = target_path } };
    const edits = [_]languages.WorkspaceResourceEdit{.{ .file = .{ .old_resource = original.model.uri(), .new_resource = target } }};
    var probe: Probe = .{};
    _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{}, .{ .context = &probe, .complete = Probe.complete });
    // Applying file operations must yield to the native dispatcher.
    try std.testing.expect(probe.result == null);
    try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(target));
    for (0..5000) |_| {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (probe.result != null and std.mem.eql(u8, wb.activeTab().?.editor.path, target_path)) break;
        if (probe.failure != null) break;
        time_compat.sleepMillis(std.testing.io, 1);
    }
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.result.?.is_applied);
    const moved = wb.activeTab().?.editor;
    try std.testing.expectEqualStrings(target_path, moved.path);
    try expectLine(moved.model, 2, "second!");
    try std.testing.expect(moved.isDirty());
    try std.testing.expectEqual(@as(usize, 2), moved.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(@as(usize, 3), moved.modelCursorPosition().column);
    const disk = try wb.file_service_api.readFile(a, target);
    defer a.free(disk);
    try std.testing.expectEqualStrings("first\nsecond", disk);
    // Undo through the real CodeEditorWidget, not an isolated service call;
    // its replacement must not be destroyed until the dispatch turn.
    try moved.undo();
    for (0..5000) |_| {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (std.mem.eql(u8, wb.activeTab().?.editor.path, absolute)) break;
        time_compat.sleepMillis(std.testing.io, 1);
    }
    const restored = wb.activeTab().?.editor;
    try std.testing.expectEqualStrings(absolute, restored.path);
    try std.testing.expect(restored.isDirty());
    try expectLine(restored.model, 2, "second!");
    try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(target));
}

test "Diff editor commands: whitespace hint and timeout prompt use effective configuration" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "whitespace.txt", "a\n");
    defer a.free(path);
    const settings = try seedFile(a, io, &tmp, "settings.json", "{}");
    defer a.free(settings);
    const window = try TestWindow.init(a, io, &.{}, 120, 28);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "a \n", "a\n", "Original", "Modified");
    const tab = wb.activeTab().?;
    const widget = tab.diff.?.widget;
    try std.testing.expectEqual(@as(usize, 2), widget.contributions.items.len);
    try std.testing.expect(!widget.state().?.identical);
    try std.testing.expectEqual(@as(usize, 0), widget.changeCount());
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    const rendered = try frameText(a, wb.ui_window.grid());
    defer a.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Show Whitespace Differences") != null);
    const entries = widget.modified_view.terminal_view_host.viewRef().overlayWidgets().entries.items;
    const hint = for (entries) |entry| {
        if (entry.node.firstChild().?.getAttribute("aria-label")) |label| if (std.mem.eql(u8, label, "Show Whitespace Differences")) break entry;
    } else return error.WhitespaceHintMissing;
    var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = widget.paneWidths().modifiedLeft() + hint.left + 1, .y = hint.top };
    _ = try tab.handleDiffMouse(&click);
    try finishConfigurationUpdates(wb);
    try std.testing.expect(!widget.currentOptions().ignore_trim_whitespace);
    try std.testing.expect(!wb.configuration.?.getBool("diffEditor.ignoreTrimWhitespace", true));
    for (0..5000) |_| {
        if (widget.view_model.isDiffUpToDate()) break;
        const time = @import("../vs/base/common/timeCompat.zig");
        _ = wb.window_events.dispatch(time.milliTimestamp(std.testing.io));
        time.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expect(widget.view_model.isDiffUpToDate());
    try std.testing.expect(widget.changeCount() > 0);
    try renderFrame(wb, &frame.writer);
    const after = try frameText(a, wb.ui_window.grid());
    defer a.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "Show Whitespace Differences") == null);

    try wb.setUserConfigurationValue("diffEditor.maxComputationTime", .{ .integer = 7 });
    try widget.view_model.applyComputedDiff(.{ .identical = false, .quitEarly = true, .changes = &.{}, .moves = &.{} });
    const notification_item = for (wb.notification_service.model.notifications.items) |item| {
        if (item.actions.primary.len != 0 and std.mem.eql(u8, item.actions.primary[0].label(), "Remove Limit")) break item;
    } else return error.DiffTimeoutPromptMissing;
    try std.testing.expectEqual(@import("../vs/base/common/severity.zig").Severity.Warning, notification_item.severity);
    const action = notification_item.actions.primary[0];
    try action.run(action.context, null);
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqual(@as(i64, 0), widget.currentOptions().max_computation_time_ms);
    try std.testing.expectEqual(@as(i64, 0), wb.configuration.?.getValue("diffEditor.maxComputationTime", .{}).?.integer);
}

test "Diff editor commands: retained title menu exposes navigation, toggles and view modes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "title.txt", "a\nb\n");
    defer allocator.free(path);
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{}, 100, 25);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old\na\nb\nc\nd\ne\nf\ng\nlast", "new\na\nb\nc\nd\ne\nf\ng\nLAST", "old", "new");
    const pane = wb.activePane().?;
    const widget = pane.activeTab().?.diff.?.widget;
    var frame: std.Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    try std.testing.expectEqual(@as(usize, 6), pane.toolbar_hits.items.len);
    try std.testing.expectEqualStrings("workbench.action.compareEditor.previousChange", pane.toolbar_hits.items[0].id);
    try std.testing.expectEqualStrings("workbench.action.compareEditor.nextChange", pane.toolbar_hits.items[1].id);
    try std.testing.expect(pane.toolbar_hits.items[1].enabled);
    const before = widget.current_change.?;
    var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = pane.toolbar_hits.items[1].start + 1, .y = pane.rect.y.snap() };
    try std.testing.expect(dispatchDomPointer(wb, &click));
    try std.testing.expect(widget.current_change.? != before);
    try std.testing.expectEqualStrings("toggle.diff.ignoreTrimWhitespace", pane.toolbar_hits.items[3].id);
    click.x = pane.toolbar_hits.items[3].start + 1;
    try std.testing.expect(dispatchDomPointer(wb, &click));
    try finishConfigurationUpdates(wb);
    try std.testing.expect(!widget.currentOptions().ignore_trim_whitespace);
    try renderFrame(wb, &frame.writer);
    const overflow = pane.toolbar_hits.items[pane.toolbar_hits.items.len - 1];
    try std.testing.expectEqualStrings("editorTitle.overflow", overflow.id);
    click.x = overflow.start + 1;
    try std.testing.expect(dispatchDomPointer(wb, &click));
    const menu = wb.context_menu_service.current.?.popup.?;
    try std.testing.expectEqualStrings("Diff View", menu.items[0].label);
    const modes = menu.items[0].submenu;
    try std.testing.expectEqual(@as(usize, 3), modes.len);
    try std.testing.expectEqualStrings("Inline", modes[0].label);
    try std.testing.expectEqualStrings("Side by Side", modes[1].label);
    try std.testing.expectEqualStrings("Automatic (Currently Side by Side)", modes[2].label);
    try std.testing.expect(modes[2].checked);
    try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .home }));
    try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .right }));
    try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .enter }));
    try finishConfigurationUpdates(wb);
    try std.testing.expect(widget.inlineMode());

    // Both upstream secondary title actions are registered and use the
    // active diff's context, not a global menu switch.
    try renderFrame(wb, &frame.writer);
    click.x = pane.toolbar_hits.items[pane.toolbar_hits.items.len - 1].start + 1;
    try std.testing.expect(dispatchDomPointer(wb, &click));
    try chooseContextMenuItem(wb, "Show Moved Code Blocks");
    try std.testing.expect(widget.currentOptions().show_moves);
    try renderFrame(wb, &frame.writer);
    click.x = pane.toolbar_hits.items[pane.toolbar_hits.items.len - 1].start + 1;
    try std.testing.expect(dispatchDomPointer(wb, &click));
    const toggled_menu = wb.context_menu_service.current.?.popup.?;
    var checked = false;
    for (toggled_menu.items) |item| {
        if (std.mem.eql(u8, item.label, "Show Moved Code Blocks")) checked = item.checked;
    }
    try std.testing.expect(checked);
    try chooseContextMenuItem(wb, "Open Accessible Diff Viewer");
    try std.testing.expect(widget.accessible_viewer.visible());
    try renderFrame(wb, &frame.writer);
    click.x = pane.toolbar_hits.items[pane.toolbar_hits.items.len - 1].start + 1;
    try std.testing.expect(dispatchDomPointer(wb, &click));
    for (wb.context_menu_service.current.?.popup.?.items) |item| {
        try std.testing.expect(!std.mem.eql(u8, item.label, "Open Accessible Diff Viewer"));
    }
    try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .escape }));
    var close_review: ui.KeyEvent = .{ .key = .escape };
    try std.testing.expect(pane.activeTab().?.handleDiffKey(&close_review));

    // The inactive group's menu continues to use its own diff context.
    try wb.commands.execute("workbench.action.newGroupRight");
    try wb.openPath(path);
    const file_pane = wb.activePane().?;
    try std.testing.expect(file_pane != pane);
    try renderFrame(wb, &frame.writer);
    try std.testing.expectEqual(@as(usize, 0), file_pane.toolbar_hits.items.len);
    try std.testing.expect(pane.toolbar_hits.items.len > 0);
    click.x = pane.toolbar_hits.items[0].start + 1;
    try std.testing.expect(dispatchDomPointer(wb, &click));
    try std.testing.expectEqual(pane, wb.activePane().?);
}

const chooseContextMenuItem = TestWindow.chooseContextMenuItem;

test "Workbench: editor title context uses picked tab keys and sticky pinning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = try seedFile(allocator, io, &tmp, "pin_a.txt", "a");
    defer allocator.free(a);
    const b = try seedFile(allocator, io, &tmp, "pin_b.txt", "b");
    defer allocator.free(b);
    const window = try TestWindow.init(allocator, io, &.{ a, b }, 60, 12);
    defer window.deinit();
    const wb = window.workbench;
    try wb.group_actions.activateIndex(1);
    const pane = wb.activePane().?;
    const first = pane.tabAtIndex(allocator, 0).?;
    const second = pane.tabAtIndex(allocator, 1).?;
    const anchor = @import("../vs/platform/contextview/browser/contextMenuService.zig").Anchor{ .x = 1, .y = 1 };
    try wb.editor_tab_menus.onTabContextMenu(pane, first, anchor);
    try chooseContextMenuItem(wb, "Pin");
    try std.testing.expect(pane.group.model.isSticky(.{ .editor = first.input }));
    try std.testing.expect(!pane.group.model.isSticky(.{ .editor = second.input }));
    try wb.editor_tab_menus.onTabContextMenu(pane, second, anchor);
    const rows = wb.context_menu_service.current.?.items.items;
    var found = false;
    for (rows) |row| {
        if (std.mem.eql(u8, row.label, "Close to the Right")) {
            try std.testing.expect(!row.enabled);
            found = true;
        }
    }
    try std.testing.expect(found);
    try chooseContextMenuItem(wb, "Close All");
    try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
    try std.testing.expectEqual(first, wb.activeTab().?);
    try wb.editor_tab_menus.onTabContextMenu(pane, first, anchor);
    try chooseContextMenuItem(wb, "Unpin");
    try std.testing.expect(!pane.group.model.isSticky(.{ .editor = first.input }));
    try std.testing.expect(pane.group.model.isPinned(.{ .editor = first.input }));
}

test "Workbench: group close confirmation veto keeps the entire editor set" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = try seedFile(allocator, io, &tmp, "confirm_a.txt", "a");
    defer allocator.free(a);
    const b = try seedFile(allocator, io, &tmp, "confirm_b.txt", "b");
    defer allocator.free(b);
    const c = try seedFile(allocator, io, &tmp, "confirm_c.txt", "c");
    defer allocator.free(c);
    const window = try TestWindow.init(allocator, io, &.{ a, b, c }, 70, 15);
    defer window.deinit();
    const wb = window.workbench;
    for (0..2) |index| {
        try wb.group_actions.activateIndex(index);
        try wb.activeTab().?.editor.insertText("x");
    }
    try wb.group_actions.activateIndex(2);
    const pane = wb.activePane().?;
    const anchor = @import("../vs/platform/contextview/browser/contextMenuService.zig").Anchor{ .x = 1, .y = 1 };
    try wb.editor_tab_menus.onTabContextMenu(pane, wb.activeTab().?, anchor);
    try chooseContextMenuItem(wb, "Close All");
    try std.testing.expect(wb.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 3), wb.tabCount());
    var save = ui.KeyEvent{ .key = .enter };
    wb.ui_window.document().dispatchEvent(&save);
    try std.testing.expect(save.default_prevented);
    try waitForSaveCompletion(wb, .next_dialog);
    try std.testing.expect(wb.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 3), wb.tabCount());
    var cancel = ui.KeyEvent{ .key = .escape };
    wb.ui_window.document().dispatchEvent(&cancel);
    try std.testing.expect(cancel.default_prevented);
    try std.testing.expect(!wb.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 3), wb.tabCount());
    try wb.editor_tab_menus.onTabContextMenu(pane, wb.activeTab().?, anchor);
    try chooseContextMenuItem(wb, "Close All");
    try std.testing.expect(wb.isDialogOpen());
    wb.ui_window.document().dispatchEvent(&save);
    try std.testing.expect(save.default_prevented);
    try waitForSaveCompletion(wb, .closed);
    try std.testing.expect(!wb.isDialogOpen());
    try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
}

test "Workbench: restore remembers hidden composites without opening their views" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const LayoutStorage = @import("../vs/workbench/services/storage/browser/layoutStorage.zig").LayoutStorage;
    const OpenEvent = @import("../vs/workbench/browser/parts/paneCompositePart.zig").OpenEvent;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "restore_composites.txt", "one");
    defer allocator.free(path);
    const root = std.fs.path.dirname(path).?;
    {
        const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
        defer window.deinit();
        const wb = window.workbench;
        try wb.setWorkspaceFolders(&.{root});
        try wb.initSidebarFromWorkspace();
        try std.testing.expect(try wb.showActivityById("search"));
        try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
        try wb.layout.setPartHidden(true, .sidebar);
        try wb.layout.setPartHidden(true, .panel);
        var storage = try LayoutStorage.init(allocator, io, wb.layout, wb.workspace.getWorkspace().folders.items, root, null);
        defer storage.deinit();
        const lifecycle = @import("../vs/workbench/services/lifecycle/common/lifecycle.zig");
        const Dummy = struct {
            fn join(_: *anyopaque, _: lifecycle.WillShutdownJoiner) ?*lifecycle.WillShutdownJoin {
                return null;
            }
            fn force(_: *anyopaque) void {}
        };
        try LayoutStorage.save(.{ .reason = .quit, .context = undefined, .join_fn = Dummy.join, .force_fn = Dummy.force }, &storage);
    }
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setWorkspaceFolders(&.{root});
    try wb.initSidebarFromWorkspace();
    const Observer = struct {
        opens: usize = 0,
        fn onOpen(_: OpenEvent, self: *@This()) !void {
            self.opens += 1;
        }
    };
    var observer = Observer{};
    const sidebar_listener = try wb.sidebar_part.pane.on_did_pane_composite_open.listen(&observer, Observer.onOpen);
    defer wb.sidebar_part.pane.on_did_pane_composite_open.unlisten(sidebar_listener);
    const panel_listener = try wb.panel_part.pane.on_did_pane_composite_open.listen(&observer, Observer.onOpen);
    defer wb.panel_part.pane.on_did_pane_composite_open.unlisten(panel_listener);
    {
        var storage = try LayoutStorage.init(allocator, io, wb.layout, wb.workspace.getWorkspace().folders.items, root, null);
        defer storage.deinit();
        const saved = (try storage.load(false)).?;
        try std.testing.expectEqualStrings("search", saved.@"workbench.sidebar.activeviewletid".?);
        try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, saved.@"workbench.panelpart.activepanelid".?);
        try std.testing.expectEqual(@as(usize, 0), observer.opens);
        try wb.layout.restoreParts(saved, &wb.part.when_restored);
        try std.testing.expectEqual(@as(usize, 0), observer.opens);
    }
    try std.testing.expect(!wb.layout.isVisible(.sidebar));
    try std.testing.expect(!wb.layout.isVisible(.panel));
    try std.testing.expect(wb.pane_composite_api.getActivePaneComposite(.sidebar) == null);
    try std.testing.expect(wb.pane_composite_api.getActivePaneComposite(.panel) == null);
    try wb.layout.setPartHidden(false, .sidebar);
    try wb.layout.setPartHidden(false, .panel);
    try std.testing.expectEqualStrings("search", wb.pane_composite_api.getActivePaneComposite(.sidebar).?.id);
    try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, wb.pane_composite_api.getActivePaneComposite(.panel).?.id);
    try std.testing.expectEqual(@as(usize, 2), observer.opens);

    // A direct open while hidden must bypass restoration of the previous
    // composite and honor preserveFocus on the original request.
    try wb.layout.setPartHidden(true, .sidebar);
    try wb.layout.setPartHidden(true, .panel);
    wb.focusEditor();
    try std.testing.expect(try wb.pane_composite_api.openPaneComposite("explorer", .sidebar, false));
    try std.testing.expect(try wb.pane_composite_api.openPaneComposite(OUTPUT_CONTAINER_ID, .panel, false));
    try std.testing.expectEqual(@as(usize, 4), observer.opens);
    try std.testing.expectEqualStrings("explorer", wb.pane_composite_api.getActivePaneComposite(.sidebar).?.id);
    try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, wb.pane_composite_api.getActivePaneComposite(.panel).?.id);
    try std.testing.expectEqual(.editor, wb.focus);
}

test "Workbench: status bar navigation uses upstream context-key command registration" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "status_focus.txt", "x");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 12);
    defer window.deinit();
    const wb = window.workbench;
    const context = wb.context_keys.interface();
    wb.focusEditor();
    try std.testing.expect(!context.getContextKeyValue("statusBarFocused").boolean);
    try std.testing.expect(wb.commands.get("workbench.statusBar.focusFirst") != null);
    try std.testing.expect(!dispatchWindowShortcut(wb, &.{ .key = .home }));
    wb.focusStatusBar();
    try std.testing.expect(context.getContextKeyValue("statusBarFocused").boolean);
    try std.testing.expect(context.getContextKeyValue("statusBarFocus").boolean);
    try std.testing.expect(dispatchWindowShortcut(wb, &.{ .key = .end }));
    const last = wb.statusbar.main_part.focusedHandle().?;
    try std.testing.expect(dispatchWindowShortcut(wb, &.{ .key = .home }));
    try std.testing.expect(wb.statusbar.main_part.focusedHandle().? != last);
    // Both the upstream command and the legacy user-binding alias are
    // registered in the same command registry, not a native switch table.
    try wb.commands.execute("workbench.action.statusbar.focusLastEntry");
    try std.testing.expectEqual(last, wb.statusbar.main_part.focusedHandle().?);
    try wb.commands.execute("workbench.statusBar.clearFocus");
    try std.testing.expect(!wb.statusbar.main_part.isEntryFocused());
    try wb.commands.execute("workbench.statusBar.clearFocus");
    try std.testing.expectEqual(Focus.editor, wb.focus);
    try std.testing.expect(!context.getContextKeyValue("statusBarFocused").boolean);
    try std.testing.expect(!context.getContextKeyValue("statusBarFocus").boolean);
}

test "Workbench: panel title menu follows maximization and alignment context events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "panel_title.txt", "one");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
    const maximize_id = "workbench.action.toggleMaximizedPanel";
    const close_id = "workbench.action.togglePanel";
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const x = findPanelTitleActionCell(wb, maximize_id) orelse return error.TestUnexpectedResult;
    var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = ui.cell.snap(wb.geometry().panelRect().y) };
    try std.testing.expectEqualStrings("Maximize Panel", wb.panel_part.titleActionTooltip(maximize_id).?);
    // The title action must win over the panel sash in the compact border mode.
    try std.testing.expect(wb.layout.workbench_grid.sashes.target(try wb.ui_window.elementFromPoint(click.x, click.y)) == null);
    try dispatchWindowPointer(wb, click);
    try std.testing.expect(wb.layout.isPanelMaximized());
    try std.testing.expectEqualStrings("Restore Panel", wb.panel_part.titleActionTooltip(maximize_id).?);
    try renderFrame(wb, &out.writer);
    click.x = findPanelTitleActionCell(wb, maximize_id) orelse return error.TestUnexpectedResult;
    click.y = ui.cell.snap(wb.geometry().panelRect().y);
    try dispatchWindowPointer(wb, click);
    try std.testing.expect(!wb.layout.isPanelMaximized());
    try wb.layout.setPanelAlignment(.justify);
    try std.testing.expect(wb.panel_part.titleActionTooltip(maximize_id) == null);
    try renderFrame(wb, &out.writer);
    try std.testing.expect(findPanelTitleActionCell(wb, maximize_id) == null);
    click.x = findPanelTitleActionCell(wb, close_id) orelse return error.TestUnexpectedResult;
    click.y = ui.cell.snap(wb.geometry().panelRect().y);
    try dispatchWindowPointer(wb, click);
    try std.testing.expect(!wb.layout.isVisible(.panel));
}

test "Diff editor commands: legacy collapse configuration migrates at Eventually and updates the mounted diff" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "file.txt", "one\ntwo\nthree\n");
    defer a.free(path);
    const settings = try seedFile(a, io, &tmp, "settings.json", "{\n// retain this comment\n\"diffEditor.experimental.collapseUnchangedRegions\": true,\n}");
    defer a.free(settings);
    const window = try TestWindow.init(a, io, &.{}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\nthree\n", "ONE\ntwo\nthree\n", "left", "right");
    const widget = wb.activeTab().?.diff.?.widget;
    try std.testing.expect(!widget.currentOptions().hide_unchanged_regions);
    try std.testing.expect(wb.configuration.?.getBool("diffEditor.experimental.collapseUnchangedRegions", false));
    try restoreContributions(wb);
    try wb.lifecycle.setPhase(.Eventually);
    try waitForContributions(wb);
    try std.testing.expect(wb.configuration_migrations.started);
    try std.testing.expect(widget.currentOptions().hide_unchanged_regions);
    try std.testing.expect(wb.configuration.?.getValue("diffEditor.experimental.collapseUnchangedRegions", .{}) == null);
    const saved = try tmp.dir.readFileAlloc(io, "settings.json", a, .limited(1024));
    defer a.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "// retain this comment") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, "diffEditor.hideUnchangedRegions.enabled") != null);
}

test "Diff editor commands: registered accessibility help presents read-only navigation and restores the diff focus" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "file.txt", "one\ntwo\nthree\n");
    defer a.free(path);
    const settings = try seedFile(a, io, &tmp, "settings.json", "{}");
    defer a.free(settings);
    const window = try TestWindow.init(a, io, &.{}, 100, 30);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\nthree\n", "ONE\ntwo\nthree\n", "left", "right");
    const widget = wb.activeTab().?.diff.?.widget;
    widget.setFocus(.original);
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    try std.testing.expect(widget.currentOptions().accessibility_verbose);
    const native_view = @import("../vs/editor/standalone/browser/terminalEditorView.zig").View;
    const original_label = native_view.nativeView(widget.original_view).root_node.?.getAttribute("aria-label").?;
    const modified_label = native_view.nativeView(widget.modified_view).root_node.?.getAttribute("aria-label").?;
    try std.testing.expect(std.mem.indexOf(u8, original_label, "open the accessibility help") != null);
    try std.testing.expectEqualStrings(original_label, modified_label);
    try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .f1, .mods = .{ .alt = true } }));
    try std.testing.expect(wb.accessible_view.visible());
    const service = &wb.accessible_view;
    try std.testing.expectEqual(.DiffEditor, service.current.?.provider.id);
    try std.testing.expect(service.current.?.editor.isReadOnly());
    var content = try service.current.?.editor.model.getValue(null, false);
    defer content.deinit();
    try std.testing.expect(std.mem.indexOf(u8, content.items, "You are in a diff editor.") != null);
    try std.testing.expect(std.mem.indexOf(u8, content.items, "F7") != null);
    try std.testing.expect(std.mem.indexOf(u8, content.items, "<keybinding:") == null);
    try std.testing.expect(std.mem.indexOf(u8, content.items, "Disable accessibility verbosity") != null);
    try renderFrame(wb, &frame.writer);
    const title = service.current.?.caption.?.firstChild().?.retain();
    defer title.release();
    try renderFrame(wb, &frame.writer);
    try std.testing.expectEqual(title, service.current.?.caption.?.firstChild().?);
    const help_root = native_view.nativeView(service.current.?.view).root_node.?;
    try std.testing.expectEqual(help_root, wb.ui_window.document().focusedElement().?);
    try std.testing.expectEqual(help_root, wb.ui_window.document().text_cursor.?.owner);
    try std.testing.expectEqual(help_root.boundingRect().y.snap(), cursorCell(wb).?.row);
    const painted = try frameText(a, wb.ui_window.grid());
    defer a.free(painted);
    try std.testing.expect(std.mem.indexOf(u8, painted, "Accessibility Help") != null);
    try std.testing.expect(std.mem.indexOf(u8, painted, "You are in a diff editor.") != null);
    const keys = &wb.context_keys;
    try std.testing.expect(keys.getValue("accessibilityHelpIsShown").boolean);
    try std.testing.expect(!keys.getValue("editorTextFocus").boolean);
    var select: ui.KeyEvent = .{ .key = .{ .char = 'a' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &select, null));
    var copy: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &copy, null));
    try std.testing.expectEqualStrings(content.items, wb.clipboard_service.text.?);
    var verbosity: ui.KeyEvent = .{ .key = .f6, .mods = .{ .alt = true } };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &verbosity, null));
    try finishConfigurationUpdates(wb);
    try std.testing.expect(!wb.configuration.?.getBool("accessibility.verbosity.diffEditor", true));
    try std.testing.expect(!widget.currentOptions().accessibility_verbose);
    try renderFrame(wb, &frame.writer);
    try std.testing.expectEqualStrings("Editor content", native_view.nativeView(widget.modified_view).root_node.?.getAttribute("aria-label").?);
    try std.testing.expect(!keys.getValue("accessibleViewVerbosityEnabled").boolean);
    var shorter = try service.current.?.editor.model.getValue(null, false);
    defer shorter.deinit();
    try std.testing.expect(std.mem.indexOf(u8, shorter.items, "Disable accessibility verbosity") == null);
    var escape: ui.KeyEvent = .{ .key = .escape };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
    try std.testing.expect(!service.visible());
    try std.testing.expect(!keys.getValue("accessibilityHelpIsShown").boolean);
    try std.testing.expectEqual(.modified, widget.focused);
    try wb.commands.execute("editor.action.accessibilityHelp");
    try renderFrame(wb, &frame.writer);
    const bounds = service.current.?.bounds;
    var body = ui.MouseEvent{ .kind = .down, .button = .left, .x = bounds.x.snap() + 2, .y = bounds.y.snap() + 1 };
    try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &body));
    try std.testing.expect(service.visible());
    try std.testing.expectEqual(3, service.current.?.editor.modelSelection().startColumn);
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = body.x, .y = body.y };
    try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &up));
    var close = ui.MouseEvent{ .kind = .down, .button = .left, .x = bounds.right().snap() - 1, .y = bounds.y.snap() };
    try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &close));
    try std.testing.expect(!service.visible());
    try wb.commands.execute("editor.action.accessibilityHelp");
    try renderFrame(wb, &frame.writer);
    var outside = ui.MouseEvent{ .kind = .down, .button = .left, .x = 0, .y = 0 };
    try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &outside));
    try std.testing.expect(!service.visible());
    try std.testing.expectEqual(.modified, widget.focused);
    try wb.commands.execute("editor.action.accessibilityHelp");
    try std.testing.expect(service.visible());
    try wb.openPath(path);
    try std.testing.expect(!service.visible());
}

test "Workbench: serialize and restore multiple diff resources after the SCM provider activates" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const input_mod = @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditorInput.zig");
    const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
    try std.testing.expect(try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" }));
    _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
    _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "old A\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "old B\n" });
    try std.testing.expect(try runGitTest(allocator, root, &.{ "add", "-A" }));
    try std.testing.expect(try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "new A\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "new B\n" });

    var registry = editor_factory.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    var serializer = input_mod.MultiDiffEditorSerializer.init(allocator);
    try registry.registerEditorSerializer(input_mod.ID, serializer.interface());
    const settings_path = try std.fs.path.join(allocator, &.{ root, ".git", "test-settings.json" });
    defer allocator.free(settings_path);
    const session_path = try std.fs.path.join(allocator, &.{ root, ".git", "multi-session.json" });
    defer allocator.free(session_path);
    const desired_selection = Selection.init(1, 2, 1, 4);
    {
        const window = try TestWindow.init(allocator, io, &.{}, 120, 25);
        defer window.deinit();
        const wb = window.workbench;
        try wb.setUserSettingsPaths(&.{settings_path});
        try wb.initSidebar(root);
        pumpSidebarForTests(wb);
        try git_fixture.init(wb);
        try wb.commands.execute("git.viewChanges");
        for (0..6000) |_| {
            if (wb.activeTab()) |tab| if (multi_diff_editor_mod.fromTab(tab)) |multi| {
                if (!multi.widget.getViewModel().?.isLoading()) break;
            };
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
        }
        const multi = multi_diff_editor_mod.fromTab(wb.activeTab().?) orelse return error.TestExpectedMultiDiffTab;
        const vm = multi.widget.getViewModel().?;
        try std.testing.expectEqual(@as(usize, 2), vm.items().len);
        try vm.items()[0].setCollapsed(true);
        const expected_doc = vm.items()[1].documentDiffItem;
        try multi.widget.reveal(.{ .original = expected_doc.original.?.uri, .modified = expected_doc.modified.?.uri }, null);
        const control = multi.widget.activeControl() orelse return error.TestExpectedMultiDiffControl;
        try control.modified_editor.setSelections(&.{desired_selection});
        var state = try wb.part.createState(allocator, &registry);
        defer state.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), state.groups[0].editors.len);
        try std.testing.expectEqual(@as(usize, 1), state.editor_view_states.len);
        const session = @import("../vs/workbench/browser/parts/editor/editorSession.zig");
        try session.savePart(allocator, io, session_path, &state);
    }
    // Source metadata is restored but not resolved until the real extension
    // registers its repository. The working text must come from current disk.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "restored new B\n" });
    const session = @import("../vs/workbench/browser/parts/editor/editorSession.zig");
    var loaded = (try session.loadPart(allocator, io, session_path)).?;
    defer loaded.deinit(allocator);
    const restored = try TestWindow.initWithOptions(allocator, io, &.{}, 120, 25, .{}, .{ .data = loaded, .registry = &registry });
    defer restored.deinit();
    const wb = restored.workbench;
    try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
    const tab = wb.activeTab() orelse return error.TestExpectedMultiDiffTab;
    const multi = multi_diff_editor_mod.fromTab(tab) orelse return error.TestExpectedMultiDiffTab;
    try std.testing.expect(multi.widget.getViewModel().?.isLoading());
    try std.testing.expect(multi.input.source_binding != null);
    try wb.setUserSettingsPaths(&.{settings_path});
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    try git_fixture.init(wb);
    for (0..6000) |_| {
        if (!multi.widget.getViewModel().?.isLoading()) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
    }
    const vm = multi.widget.getViewModel().?;
    try std.testing.expect(!vm.isLoading());
    try std.testing.expectEqual(@as(usize, 2), vm.items().len);
    try std.testing.expect(vm.items()[0].collapsed());
    try std.testing.expectEqual(vm.items()[1], vm.activeDiffItem().?);
    try expectLine(vm.items()[1].modified.model, 1, "restored new B");
    const control = multi.widget.activeControl() orelse return error.TestExpectedMultiDiffControl;
    const selections = try control.modified_editor.getSelections();
    defer allocator.free(selections);
    try std.testing.expectEqualSlices(Selection, &.{desired_selection}, selections);
}

test "Workbench: serialize and restore multiple explicit file resources without an SCM provider" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "left.txt", .data = "left content\n" });
    const left = try tmp.dir.realPathFileAlloc(io, "left.txt", a);
    defer a.free(left);
    const utf16 = try encoding_mod.encode(a, "right content\n", .utf16le_with_bom);
    defer a.free(utf16);
    try tmp.dir.writeFile(io, .{ .sub_path = "right.txt", .data = utf16 });
    const right = try tmp.dir.realPathFileAlloc(io, "right.txt", a);
    defer a.free(right);
    try tmp.dir.writeFile(io, .{ .sub_path = "binary.bin", .data = "\x00\x01\x02" });
    const binary = try tmp.dir.realPathFileAlloc(io, "binary.bin", a);
    defer a.free(binary);
    const window = try TestWindow.init(a, io, &.{left}, 120, 25);
    defer window.deinit();
    const wb = window.workbench;
    const left_tab = wb.activeTab().?;
    try left_tab.editor.setCursorPosition(.init(1, 1));
    try left_tab.editor.insertText("unsaved ");
    const old_document = left_tab.editor.document;
    const source_uri = try std.Uri.parse("multi-diff-editor:explicit-files");
    const left_uri = old_document.model.uri();
    const URI = @import("../vs/base/common/uri.zig").URI;
    var right_file = try URI.file(a, right);
    defer right_file.deinit();
    var binary_file = try URI.file(a, binary);
    defer binary_file.deinit();
    const right_encoded = try right_file.toStringEncoded(a);
    defer a.free(right_encoded);
    const binary_encoded = try binary_file.toStringEncoded(a);
    defer a.free(binary_encoded);
    const right_uri = try std.Uri.parse(right_encoded);
    const binary_uri = try std.Uri.parse(binary_encoded);
    try wb.editor_api.openMultiDiffResources(.{
        .multiDiffSource = source_uri,
        .label = "Explicit files",
        .resources = &.{
            .{ .original = left_uri, .modified = right_uri, .goToFileResource = left_uri },
            .{ .modified = binary_uri },
            .{ .modified = try std.Uri.parse("unavailable:///virtual.txt") },
        },
    });
    for (0..6000) |_| {
        if (wb.activeTab()) |tab| if (multi_diff_editor_mod.fromTab(tab)) |multi| {
            if (!multi.widget.getViewModel().?.isLoading()) break;
        };
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
    }
    const tab = wb.activeTab() orelse return error.TestExpectedMultiDiffTab;
    const multi = multi_diff_editor_mod.fromTab(tab) orelse return error.TestExpectedMultiDiffTab;
    const vm = multi.widget.getViewModel().?;
    try std.testing.expectEqual(@as(usize, 2), vm.items().len);
    try std.testing.expectEqualStrings("Explicit files (3 files)", multi.input.base.getName());
    try std.testing.expectEqual(old_document, vm.items()[0].original);
    try expectLine(vm.items()[0].original.model, 1, "unsaved left content");
    try expectLine(vm.items()[0].modified.model, 1, "right content");
    try std.testing.expectEqualStrings("utf16le_with_bom", vm.items()[0].modified.encodingName());
    try std.testing.expect(vm.items()[1].isBinary());
    try std.testing.expect(multi.input.last_resolution_failure != null);
    try std.testing.expectEqual(@as(usize, 3), multi.input.initial_resources.?.len);
    try wb.editor_api.openMultiDiffResources(.{ .multiDiffSource = source_uri, .resources = &.{} });
    try std.testing.expectEqual(tab, wb.activeTab().?);
    try std.testing.expectEqual(@as(usize, 2), multi.input.entries.len);
    const control = multi.widget.activeControl() orelse return error.TestExpectedMultiDiffControl;
    const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
    const range = Selection.init(1, 2, 1, 5);
    try control.modified_editor.setSelections(&.{range});
    try wb.commands.execute("multiDiffEditor.goToFile");
    try std.testing.expectEqual(left_tab, wb.activeTab().?);
    const selections = try left_tab.editor.getSelections();
    defer a.free(selections);
    try std.testing.expectEqualSlices(Selection, &.{range}, selections);
}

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
    const URI = @import("../vs/base/common/uri.zig").URI;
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
    const res: [3]@import("../vs/workbench/common/editor.zig").IMultiDiffEditorResource = .{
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
    try std.testing.expectEqual(@import("../vs/editor/common/multiDiffEditor.zig").MultiDiffEditorVariant.cards, first.widget.impl.variant);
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
    var file_uri = try @import("../vs/base/common/uri.zig").URI.file(allocator, file_path);
    defer file_uri.deinit();
    const encoded = try file_uri.toStringEncoded(allocator);
    defer allocator.free(encoded);
    const input_mod = @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditorInput.zig");
    const registry_mod = @import("../vs/workbench/common/editor/editorFactory.zig");
    const session = @import("../vs/workbench/browser/parts/editor/editorSession.zig");
    const common = @import("../vs/workbench/contrib/multiDiffEditor/common/multiDiffEditor.zig");
    var registry = registry_mod.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    var serializer = input_mod.MultiDiffEditorSerializer.init(allocator);
    try registry.registerEditorSerializer(input_mod.ID, serializer.interface());
    const options: shell.IWorkbenchOptions = .{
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

test "Workbench: serialize and restore multiple diff layout debug log follows the source until disposal" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "changed.txt", .data = "new text\nsecond line\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "changed.txt", a);
    defer a.free(path);
    var uri = try @import("../vs/base/common/uri.zig").URI.file(a, path);
    defer uri.deinit();
    const encoded = try uri.toStringEncoded(a);
    defer a.free(encoded);
    const window = try TestWindow.init(a, io, &.{}, 120, 25);
    defer window.deinit();
    const wb = window.workbench;
    wb.ensureConfigurationReady();
    try wb.editor_api.openMultiDiffResources(.{ .multiDiffSource = try std.Uri.parse("multi-diff-editor:layout-debug"), .resources = &.{.{ .modified = try std.Uri.parse(encoded) }} });
    const source_group = wb.activePane().?;
    const multi = multi_diff_editor_mod.fromTab(wb.activeTab().?) orelse return error.TestExpectedMultiDiffTab;
    for (0..6000) |_| {
        if (!multi.widget.getViewModel().?.isLoading()) break;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
    }
    const vm = multi.widget.getViewModel().?;
    try std.testing.expectEqual(@as(usize, 1), vm.items().len);
    try wb.commands.execute("multiDiffEditor.openLayoutDebug");
    const debug_group = wb.activePane().?;
    try std.testing.expect(debug_group != source_group);
    const log = wb.activeTab().?.text_resource_input orelse return error.TestExpectedLayoutDebugInput;
    try std.testing.expectEqualStrings("inmemory", log.document.model.uri().scheme);
    try std.testing.expect(wb.activeTab().?.editor.isReadOnly());
    const log_line = try log.document.model.getLineContent(1);
    defer log_line.deinit();
    const initial = try std.json.parseFromSlice(std.json.Value, a, log_line.items, .{});
    defer initial.deinit();
    const state = initial.value.object.get("set").?.object;
    try std.testing.expect(state.contains("scrollDimensions"));
    try std.testing.expect(state.contains("layout"));
    try std.testing.expectEqual(@as(usize, 1), state.get("items").?.array.items.len);
    try std.testing.expectEqualStrings("changed.txt", state.get("items").?.array.items[0].object.get("label").?.string);
    const before = log.document.model.getLineCount();
    try vm.items()[0].setCollapsed(true);
    try std.testing.expect(log.document.model.getLineCount() > before);
    var contents = try log.document.model.getValue(null, false);
    defer contents.deinit();
    try std.testing.expect(std.mem.indexOf(u8, contents.items, "\"patch\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents.items, "/items/0/collapsed") != null);
    source_group.focus();
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(debug_group.activeTab().?.text_resource_input == log);
    debug_group.focus();
    try wb.commands.execute("workbench.action.closeActiveEditor");
}

test "Workbench: unopened virtual diff operands resolve together and detach on replacement" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
    for ([_][]const u8{ "original\n", "modified\n" }) |content| {
        try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = content });
        try std.testing.expect(try runGitTest(a, root, &.{ "add", "file.txt" }));
        try std.testing.expect(try runGitTest(a, root, &.{ "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "revision" }));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "working\n" });
    const window = try TestWindow.init(a, io, &.{}, 120, 25);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    try git_fixture.init(wb);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const path = try std.fs.path.join(scratch, &.{ root, "file.txt" });
    const uri = @import("../extensions/git/src/uri.zig");
    const original = try uri.toGitUri(scratch, path, "HEAD~1");
    const modified = try uri.toGitUri(scratch, path, "HEAD");
    const missing = try uri.toGitUri(scratch, path, "refs/heads/missing");
    try wb.editor_api.openDiff(.{ .resource = missing }, .{ .resource = original });
    try pumpDiffForTests(wb);
    try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
    try wb.editor_api.openDiff(.{ .resource = modified }, .{ .resource = original });
    try std.testing.expect(wb.editor_opening.pending_diff_models != null);
    try wb.editor_api.openDiff(.{ .labeled_resource = .{ .resource = original, .label = "before" } }, .{ .labeled_resource = .{ .resource = modified, .label = "after" } });
    const target = wb.activePane().?;
    const other = try wb.part.addGroup(target, .RIGHT);
    try std.testing.expectEqual(other, wb.activePane().?);
    try pumpDiffForTests(wb);
    try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
    try std.testing.expect(other.activeTab() == null);
    const tab = target.activeTab() orelse return error.TestExpectedDiff;
    const diff = tab.diff orelse return error.TestExpectedDiff;
    try expectLine(diff.widget.original_editor.model, 1, "original");
    try expectLine(diff.widget.modified_editor.model, 1, "modified");
    try std.testing.expect(diff.widget.modified_editor.isReadOnly());
}

test "Workbench: SCM Escape restores an editor hidden by the panel" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 100, 30);
    defer window.deinit();
    const wb = window.workbench;
    try wb.scm.mount();
    for ([_]bool{ false, true }) |history| {
        try wb.layout_api.setPartHidden(true, .editor);
        try std.testing.expect(wb.layout_api.isPanelMaximized());
        var escape = ui.KeyEvent{ .key = .escape };
        const handled = if (history) try wb.scm.history.?.handleKey(&escape) else try wb.scm.changes.?.handleKey(&escape);
        try std.testing.expect(handled);
        try std.testing.expect(wb.layout_api.isVisible(.editor));
        try std.testing.expect(wb.layout_api.hasFocus(.editor));
    }
}

test "Workbench: SCM owns both list registrations before provider activation" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 100, 30);
    defer window.deinit();
    const wb = window.workbench;
    const before = wb.lists.lists.items.len;
    for (0..2) |iteration| {
        try wb.scm.mount();
        if (iteration == 0) {
            wb.scm.history.?.setViewMode(.tree);
            try std.testing.expectEqualStrings("tree", wb.core.storage_api.get("scm.graphView.viewMode", .workspace, null).?);
        } else {
            try std.testing.expectEqual(.tree, wb.scm.history.?.viewMode());
        }
        try std.testing.expectEqual(before + 2, wb.lists.lists.items.len);
        try std.testing.expect(wb.sidebar_part.getViewPaneContainer("scm") == wb.scm.container.?);
        try std.testing.expect(wb.scm.history.?.ui_window == wb.ui_window);
        try std.testing.expect(wb.scm.history.?.hover_before_paint == null);
        try std.testing.expect(wb.scm.history.?.delayed_hover.deadline.at == null);
        try std.testing.expect(wb.scm.sidebar_menus == &wb.sidebar_menus);
        try std.testing.expect(wb.scm.changes.?.input_box.copy_support == &wb.copy_support);
        try std.testing.expectError(error.ProviderAlreadyExists, wb.scm.mount());
        wb.scm.detachProvider();
        try std.testing.expectEqual(before, wb.lists.lists.items.len);
        try std.testing.expect(wb.sidebar_part.getViewPaneContainer("scm") == null);
    }
}

fn expectGlyphHoverVisible(workbench: *Workbench, widget: *@import("../vs/editor/contrib/hover/browser/glyphHoverWidget.zig").GlyphHoverWidget) !void {
    const timeout = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (widget.timer.pending) |pending| {
        if (time_compat.milliTimestamp(std.testing.io) >= timeout) return error.TestExpectedGlyphHoverDeadline;
        _ = workbench.window_events.dispatch(pending.deadline_ms);
    }
    try std.testing.expect(widget.visible);
}

test "Diff editor glyph hover follows real pane mouse targets, settings and boundary leave events; markdown selection" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "hover.txt", "one\ntwo\nthree\n");
    defer a.free(path);
    const settings = try seedFile(a, io, &tmp, "hover-settings.json", "{}");
    defer a.free(settings);
    const window = try TestWindow.init(a, io, &.{}, 120, 28);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();
    try wb.setUserConfigurationValue("editor.hover.delay", .{ .integer = 10 });
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\nthree\n", "one\nchanged\nthree\n", "Original", "Modified");
    const tab = wb.activeTab().?;
    const diff = tab.diff.?.widget;
    try std.testing.expect(diff.sideBySide());
    const model = @import("../vs/editor/common/model.zig");
    var left = model.ModelDecorationOptions.init("left-hover", .AlwaysGrowsWhenTypingAtEdges);
    left.glyphMarginClassName = "glyph-error";
    left.glyphMarginHoverMessage = &.{"Original glyph hover"};
    var right = model.ModelDecorationOptions.init("right-hover", .AlwaysGrowsWhenTypingAtEdges);
    right.glyphMarginClassName = "glyph-error";
    right.glyphMarginHoverMessage = &.{"Modified glyph hover"};
    const left_ids = try diff.originalModel().deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 1), .options = &left }}, 91);
    defer a.free(left_ids);
    const right_ids = try diff.modifiedModel().deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 1), .options = &right }}, 91);
    defer a.free(right_ids);
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    const GlyphHoverController = @import("../vs/editor/contrib/hover/browser/glyphHoverController.zig").GlyphHoverController;
    try std.testing.expect(diff.original_editor.getInstantiatedContribution(GlyphHoverController) == null);
    var mouse: ui.MouseEvent = .{ .kind = .move, .x = 0, .y = 0 };
    _ = try tab.handleDiffMouse(&mouse);
    const original = diff.original_editor.getInstantiatedContribution(GlyphHoverController).?;
    try std.testing.expectEqual(@as(u64, 10), original.settings.delay);
    const original_widget = original.widget.?;
    try std.testing.expect(!original_widget.visible);
    try expectGlyphHoverVisible(wb, original_widget);
    try renderFrame(wb, &frame.writer);
    const rendered = try frameText(a, wb.ui_window.grid());
    defer a.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Original glyph hover") != null);
    mouse.x = diff.paneWidths().modifiedLeft();
    _ = try tab.handleDiffMouse(&mouse);
    try std.testing.expect(!original_widget.visible);
    const modified = diff.modified_editor.getInstantiatedContribution(GlyphHoverController).?;
    const modified_widget = modified.widget.?;
    try expectGlyphHoverVisible(wb, modified_widget);
    try wb.setUserConfigurationValue("editor.hover.enabled", .{ .string = "off" });
    try std.testing.expect(!modified_widget.visible);
    try std.testing.expectEqual(@as(@import("../vs/editor/contrib/hover/browser/hoverUtils.zig").HoverEnabled, .off), modified.settings.enabled);
    _ = try tab.handleDiffMouse(&mouse);
    try std.testing.expect(modified_widget.timer.pending == null);
    try wb.setUserConfigurationValue("editor.hover.enabled", .{ .string = "on" });
    _ = try tab.handleDiffMouse(&mouse);
    try expectGlyphHoverVisible(wb, modified_widget);
    // Leave the editor through the real document event path.
    var outside = ui.MouseEvent{ .kind = .move, .x = 1, .y = wb.rows - 1 };
    _ = try wb.ui_window.dispatchMouseAt(&outside);
    try std.testing.expect(!original_widget.visible and !modified_widget.visible);

    // The glyph hover uses the same selectable Markdown rows as content
    // hover, and keeps the range active while it owns focus.
    mouse.x = 0;
    _ = try tab.handleDiffMouse(&mouse);
    try expectGlyphHoverVisible(wb, original_widget);
    try renderFrame(wb, &frame.writer);
    const FindRow = struct {
        fn find(node: *ui.Node) ?*ui.Node {
            if (node.isSelectableTextRow()) return node;
            var child = node.firstChild();
            while (child) |next| : (child = next.nextSibling()) if (find(next)) |row| return row;
            return null;
        }
    };
    const row = FindRow.find(original_widget.root.?) orelse return error.ExpectedSelectableGlyphRow;
    const x = row.boundingRect().x.snap();
    const y = row.boundingRect().y.snap();
    var press: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = x + 9, .y = y };
    var release: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = x + 14, .y = y };
    row.ownerDocument().dispatchMouse(row, &press);
    row.ownerDocument().dispatchMouse(row, &release);
    var copy: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(diff.original_view.interface().dispatchTextSelectionCopy(&copy));
    try std.testing.expect(copy.default_prevented);
    try std.testing.expectEqualStrings("glyph", wb.clipboard_service.text.?);
}

test "Diff editor commands: marker hover opens related locations from both real diff resources" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const markers = @import("../vs/platform/markers/common/markers.zig");
    const HoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "marker-hover.txt", "original");
    defer a.free(path);
    const target = try seedFile(a, io, &tmp, "related file.txt", "header\n😀target\n");
    defer a.free(target);
    const absolute_target = try @import("../vs/workbench/services/textfile/common/textFileService.zig").absolutePath(a, io, target);
    defer a.free(absolute_target);
    const window = try TestWindow.init(a, io, &.{}, 120, 28);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original", "modified", "Original", "Modified");
    const tab = wb.activeTab().?;
    const diff = tab.diff.?.widget;
    const FindLink = struct {
        fn find(node: *ui.Node) ?*ui.Node {
            if (node.getAttribute("data-marker-hover-link")) |target_id| if (std.mem.eql(u8, target_id, "0")) return node;
            var child = node.firstChild();
            while (child) |value| : (child = value.nextSibling()) if (find(value)) |link| return link;
            return null;
        }
    };
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    for ([_]*Editor{ diff.original_editor, diff.modified_editor }) |editor| {
        try wb.part.activeView().?.activateTab(tab);
        if (diff.focusedEditor() != editor) try diff.switchSide();
        try renderFrame(wb, &frame.writer);
        var resource = try markers.Resource.fromUri(a, editor.model.uri());
        defer resource.deinit(a);
        try wb.marker_service.changeOne("related-test", resource, &.{.{
            .message = "Diagnostic message",
            .severity = markers.MarkerSeverity.Warning,
            .start_line_number = 1,
            .start_column = 1,
            .end_line_number = 1,
            .end_column = 5,
            .related_information = &.{.{ .resource = .{ .scheme = "file", .path = absolute_target }, .message = "Related declaration", .start_line_number = 2, .start_column = 3, .end_line_number = 2, .end_column = 4 }},
        }}, null);
        const decorations = try editor.model.getLineDecorations(1, 0, false);
        defer a.free(decorations);
        const marker_decorations = editor.marker_decorations orelse return error.MissingMarkerDecorations;
        for (decorations) |decoration| {
            if (marker_decorations.getMarker(editor.model, decoration.id) != null) break;
        } else return error.MissingMarkerDecoration;
        const controller = editor.getContribution(HoverController) orelse return error.MissingHover;
        controller.showContentHover(Range.init(1, 1, 1, 2), .immediate, .keyboard, true);
        try std.testing.expect(controller.widget().isVisible());
        try renderFrame(wb, &frame.writer);
        const hover = controller.widget().widget;
        try std.testing.expect(hover.isVisible());
        const accessible = hover.widgetContent() orelse return error.MissingMarkerHover;
        try std.testing.expect(std.mem.indexOf(u8, accessible, "related file.txt(2, 3): Related declaration") != null);
        const link = FindLink.find(hover.root orelse return error.MissingHoverRoot) orelse return error.MissingRelatedLink;
        var click: ui.MouseEvent = .{ .kind = .click, .x = 0, .y = 0 };
        link.ownerDocument().dispatchMouse(link, &click);
        // The link schedules editor activation after this event returns.
        try std.testing.expect(wb.activeTab().? == tab);
        for (0..5000) |_| {
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            if (wb.activeTab().? != tab) break;
            time_compat.sleepMillis(std.testing.io, 1);
        }
        const related = wb.activeTab().?;
        try std.testing.expect(related != tab and related.file_input != null);
        try std.testing.expect(!related.editor.isReadOnly());
        try std.testing.expectEqual(Position.init(2, 5), related.editor.modelCursorPosition());
        controller.hideContentHover();
    }
}

test "Diff editor commands: marker hover queries the full diagnostic and transfers quick fixes without a second invocation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const markers = @import("../vs/platform/markers/common/markers.zig");

    const HoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    const Disposable = @import("../vs/base/common/lifecycle.zig").IDisposable;
    const Provider = struct {
        calls: usize = 0,
        cancelled: usize = 0,
        runs: usize = 0,
        last_model: ?ITextModel = null,
        last_range: ?Range = null,
        only_quickfix: bool = false,
        callback: ?languages.CodeActionCallback = null,
        fn provide(_: *anyopaque, _: Allocator, _: ITextModel, _: Range, _: languages.CodeActionContext, _: CancellationToken) !languages.CodeActionList {
            return .{};
        }
        fn request(context: *anyopaque, _: Allocator, model: ITextModel, range: Range, action_context: languages.CodeActionContext, _: CancellationToken, callback: languages.CodeActionCallback) !?Disposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (action_context.trigger_kind != 1) {
                callback.complete(callback.context, .{});
                return null;
            }
            self.calls += 1;
            self.last_model = model;
            self.last_range = range;
            self.only_quickfix = std.mem.eql(u8, action_context.only orelse "", "quickfix");
            self.callback = callback;
            return Disposable.from(@This(), self, cancel);
        }
        fn cancel(self: *@This()) void {
            self.cancelled += 1;
            self.callback = null;
        }
        fn resolve(self: *@This(), actions: []const languages.CodeAction) void {
            const callback = self.callback orelse return;
            self.callback = null;
            callback.complete(callback.context, .{ .actions = actions });
        }
        fn run(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
        }
    };
    const FindStatusAction = struct {
        fn find(node: *ui.Node, wanted: usize) ?*ui.Node {
            var buffer: [32]u8 = undefined;
            const id = std.fmt.bufPrint(&buffer, "{d}", .{wanted}) catch unreachable;
            if (node.getAttribute("data-hover-status-action")) |value| if (std.mem.eql(u8, value, id)) return node;
            var child = node.firstChild();
            while (child) |value| : (child = value.nextSibling()) if (find(value, wanted)) |found| return found;
            return null;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "marker-fix.txt", "old line\nsecond line");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{}, 120, 28);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old line\nsecond line", "new line\nsecond line", "Original", "Modified");
    const tab = wb.activeTab().?;
    const diff = tab.diff.?.widget;
    var options = diff.currentOptions();
    options.read_only = false;
    _ = try diff.updateOptions(options);
    var provider: Provider = .{};
    try wb.commands.registerCommand(.{ .id = "test.markerQuickFix", .context = &provider, .run = Provider.run }, .{ .id = "test.markerQuickFix", .title = "Fix diagnostic" }, .{ .show_in_palette = false });
    defer wb.commands.unregister("test.markerQuickFix");
    const registered = try wb.language_extensions.features.?.code_action_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_code_actions = Provider.provide, .request_code_actions = Provider.request, .provided_kinds = &.{ "quickfix", "refactor" } });
    defer registered.dispose();
    const range = Range.init(1, 2, 2, 4);
    for ([_]*Editor{ diff.original_editor, diff.modified_editor }) |editor| {
        var resource = try markers.Resource.fromUri(a, editor.model.uri());
        defer resource.deinit(a);
        try wb.marker_service.changeOne("marker-fix", resource, &.{.{ .message = "Fix this diagnostic", .severity = markers.MarkerSeverity.Error, .start_line_number = 1, .start_column = 2, .end_line_number = 2, .end_column = 4 }}, null);
    }
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try diff.switchSide();
    try renderFrame(wb, &frame.writer);
    const original = diff.original_editor.getContribution(HoverController).?;
    original.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
    try std.testing.expect(original.widget().isVisible());
    try std.testing.expectEqual(@as(usize, 0), provider.calls);
    // Copy belongs to the diagnostic part, not the status bar.
    try std.testing.expectEqual(@as(usize, 1), original.widget().widget.rendered.?.status_bar.actions.items.len);
    try std.testing.expectEqualStrings("View Problem", original.widget().widget.rendered.?.status_bar.actions.items[0].label);
    try std.testing.expect(original.widget().widget.rendered.?.parts[0].can_copy);
    original.hideContentHover();
    try diff.switchSide();
    try renderFrame(wb, &frame.writer);
    const modified = diff.modified_editor.getContribution(HoverController).?;
    modified.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
    try std.testing.expectEqual(@as(usize, 1), provider.calls);
    try std.testing.expect(provider.last_model.?.eql(diff.modifiedModel().interface()));
    try std.testing.expectEqual(range, provider.last_range.?);
    try std.testing.expect(provider.only_quickfix);
    const status = modified.widget().widget.rendered.?.status_bar;
    try std.testing.expectEqualStrings(" ", status.message.?);
    const checking = time_compat.milliTimestamp(std.testing.io) + 250;
    for (0..64) |_| {
        if (std.mem.eql(u8, status.message orelse "", "Checking for quick fixes...")) break;
        _ = wb.window_events.dispatch(checking);
    }
    try std.testing.expectEqualStrings("Checking for quick fixes...", status.message.?);
    provider.resolve(&.{ .{ .title = "Fix diagnostic", .kind = "quickfix", .command = .{ .id = "test.markerQuickFix", .title = "Fix diagnostic" } }, .{ .title = "Not a quick fix", .kind = "refactor" } });
    try std.testing.expect(status.message == null);
    try std.testing.expectEqual(@as(usize, 2), status.actions.items.len);
    var saw_quick_fix = false;
    for (status.actions.items) |action| {
        if (std.mem.eql(u8, action.label, "Quick Fix...")) saw_quick_fix = true;
        try std.testing.expect(!std.mem.eql(u8, action.label, "Copy"));
    }
    try std.testing.expect(saw_quick_fix);
    try renderFrame(wb, &frame.writer);
    var quick_fix_index: ?usize = null;
    for (status.actions.items, 0..) |action, index| {
        if (std.mem.eql(u8, action.label, "Quick Fix...")) quick_fix_index = index;
    }
    const button = FindStatusAction.find(modified.widget().widget.root.?, quick_fix_index orelse return error.MissingQuickFixStatusButton) orelse return error.MissingQuickFixStatusButton;
    var click: ui.MouseEvent = .{ .kind = .click, .x = 0, .y = 0 };
    button.ownerDocument().dispatchMouse(button, &click);
    const menu = wb.context_menu_service.current orelse return error.MissingQuickFixMenu;
    try std.testing.expectEqualStrings("Fix diagnostic", menu.items.items[1].label);
    try std.testing.expectEqual(@as(usize, 1), provider.calls);
    try wb.commands.execute("acceptSelectedCodeAction");
    try std.testing.expectEqual(@as(usize, 1), provider.runs);
    modified.hideContentHover();
    modified.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
    try std.testing.expect(provider.callback != null);
    modified.hideContentHover();
    try std.testing.expect(provider.callback == null and provider.cancelled == 1);
    modified.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
    provider.resolve(&.{});
    try std.testing.expectEqualStrings("No quick fixes available", modified.widget().widget.rendered.?.status_bar.message.?);
    modified.hideContentHover();
    modified.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
    try std.testing.expectEqualStrings("No quick fixes available", modified.widget().widget.rendered.?.status_bar.message.?);
    modified.hideContentHover();
}

test "Diff editor commands: View Problem mounts marker navigation and follows live markers in each real pane" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const marker_types = @import("../vs/platform/markers/common/markers.zig");
    const HoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    const MarkerController = @import("../vs/editor/contrib/gotoError/browser/gotoError.zig").MarkerController;
    const FindButton = struct {
        fn find(node: *ui.Node) ?*ui.Node {
            if (node.getAttribute("data-hover-status-action")) |id| if (std.mem.eql(u8, id, "0")) return node;
            var child = node.firstChild();
            while (child) |value| : (child = value.nextSibling()) if (find(value)) |found| return found;
            return null;
        }
        fn title(node: *ui.Node, id: []const u8) ?*ui.Node {
            if (node.getAttribute("data-peek-action")) |value| if (std.mem.eql(u8, value, id)) return node;
            var child = node.firstChild();
            while (child) |value| : (child = value.nextSibling()) if (title(value, id)) |found| return found;
            return null;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "navigation.txt", "original\nsecond line\nthird");
    defer a.free(path);
    const other = try seedFile(a, io, &tmp, "other-diagnostic.txt", "header\nexternal diagnostic\n");
    defer a.free(other);
    const absolute_other = try @import("../vs/workbench/services/textfile/common/textFileService.zig").absolutePath(a, io, other);
    defer a.free(absolute_other);
    const window = try TestWindow.init(a, io, &.{}, 120, 32);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original\nsecond line\nthird", "modified\nsecond line\nthird", "Original", "Modified");
    const tab = wb.activeTab().?;
    const diff = tab.diff.?.widget;
    const keys = &wb.context_keys;
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    for ([_]*Editor{ diff.original_editor, diff.modified_editor }) |editor| {
        if (diff.focusedEditor() != editor) try diff.switchSide();
        try renderFrame(wb, &frame.writer);
        var resource = try marker_types.Resource.fromUri(a, editor.model.uri());
        defer resource.deinit(a);
        const first: marker_types.MarkerData = .{ .message = "First diagnostic", .severity = marker_types.MarkerSeverity.Error, .start_line_number = 1, .start_column = 2, .end_line_number = 1, .end_column = 5 };
        var second: marker_types.MarkerData = .{ .message = "Second diagnostic", .severity = marker_types.MarkerSeverity.Error, .start_line_number = 2, .start_column = 2, .end_line_number = 2, .end_column = 6 };
        try wb.marker_service.changeOne("navigation", resource, &.{ first, second }, null);
        const hover = editor.getContribution(HoverController).?;
        hover.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
        try renderFrame(wb, &frame.writer);
        const button = FindButton.find(hover.widget().widget.root.?) orelse return error.MissingViewProblemAction;
        var click: ui.MouseEvent = .{ .kind = .click, .x = 0, .y = 0 };
        button.ownerDocument().dispatchMouse(button, &click);
        try std.testing.expect(!hover.isVisible());
        const controller = editor.getInstantiatedContribution(MarkerController).?;
        const widget = controller.widget orelse return error.MissingMarkerNavigationWidget;
        try std.testing.expect(widget.peek.zone.zone_id != null);
        try std.testing.expectEqual(Position.init(1, 2), widget.position().?);
        try std.testing.expect(keys.getValue("markersNavigationVisible").boolean);
        try std.testing.expectEqualStrings("First diagnostic", widget.message.marker.?.message);
        try renderFrame(wb, &frame.writer);
        const painted = try frameText(a, wb.ui_window.grid());
        defer a.free(painted);
        try std.testing.expect(std.mem.indexOf(u8, painted, "First diagnostic") != null);
        try std.testing.expect(std.mem.indexOf(u8, painted, "1 of 2 problems") != null);
        const next_button = FindButton.title(widget.peek.action_bar.?, "editor.action.marker.next") orelse return error.MissingMarkerTitleAction;
        var press: ui.MouseEvent = .{ .kind = .down, .x = 0, .y = 0, .button = .left };
        next_button.ownerDocument().dispatchMouse(next_button, &press);
        for (0..64) |_| {
            if (widget.position().?.lineNumber == 2) break;
            _ = wb.window_events.dispatch(std.math.maxInt(i64));
        }
        try std.testing.expectEqual(Position.init(2, 2), widget.position().?);
        try wb.commands.execute("editor.action.marker.prev");
        try std.testing.expectEqual(Position.init(1, 2), widget.position().?);
        try wb.commands.execute("editor.action.marker.next");
        try std.testing.expectEqual(Position.init(2, 2), widget.position().?);
        second.message = "Updated live diagnostic";
        try wb.marker_service.changeOne("navigation", resource, &.{ first, second }, null);
        try std.testing.expectEqualStrings("Updated live diagnostic", widget.message.marker.?.message);
        try std.testing.expect(!widget.message.stale);
        try wb.marker_service.changeOne("navigation", resource, &.{first}, null);
        try std.testing.expect(widget.message.stale);
        try wb.commands.execute("closeMarkersNavigation");
        try std.testing.expect(controller.widget == null and controller.model == null);
        try std.testing.expect(!keys.getValue("markersNavigationVisible").boolean);
        try wb.marker_service.changeOne("navigation", resource, &.{}, null);
    }
    try wb.marker_service.changeOne("external-navigation", .{ .scheme = "file", .path = absolute_other }, &.{.{ .message = "External diagnostic", .severity = marker_types.MarkerSeverity.Error, .start_line_number = 2, .start_column = 3, .end_line_number = 2, .end_column = 7 }}, null);
    try wb.commands.execute("editor.action.marker.nextInFiles");
    const cross_file = diff.modified_editor.getInstantiatedContribution(MarkerController).?;
    if (cross_file.model) |list| {
        // Pinned upstream preserves the binary-search insertion index when
        // the current URI sorts after all markers; the next move wraps it.
        if (list.selected() == null and list.next_idx != null) try wb.commands.execute("editor.action.marker.nextInFiles");
    }
    for (0..5000) |_| {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (wb.activeTab().? != tab) break;
        time_compat.sleepMillis(std.testing.io, 1);
    }
    const opened = wb.activeTab().?;
    try std.testing.expect(opened != tab and opened.file_input != null);
    const external = opened.editor.getInstantiatedContribution(MarkerController).?;
    try std.testing.expectEqualStrings("External diagnostic", external.widget.?.message.marker.?.message);
    // Upstream opens the target with the complete marker selection, and the
    // marker widget anchors at its active end when that cursor is in range.
    try std.testing.expectEqual(Position.init(2, 7), external.widget.?.position().?);
}

test "Diff editor commands: marker hover menu actions inherit workbench context and select the owning pane range" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const marker_types = @import("../vs/platform/markers/common/markers.zig");
    const action_types = @import("../vs/platform/actions/common/actions.zig");
    const Expr = @import("../vs/platform/contextkey/common/contextkey.zig").Expr;
    const HoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    const Probe = struct {
        calls: usize = 0,
        fn run(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }
        fn find(node: *ui.Node) ?*ui.Node {
            if (node.getAttribute("data-hover-status-action")) |id| if (std.mem.eql(u8, id, "1")) return node;
            var child = node.firstChild();
            while (child) |value| : (child = value.nextSibling()) if (find(value)) |found| return found;
            return null;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "marker-menu.txt", "original");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{}, 120, 28);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original", "modified", "Original", "Modified");
    const diff = wb.activeTab().?.diff.?.widget;
    var options = diff.currentOptions();
    options.read_only = false;
    _ = try diff.updateOptions(options);
    var probe: Probe = .{};
    try wb.commands.registerCommand(.{ .id = "test.markerMenu", .context = &probe, .run = Probe.run }, .{ .id = "test.markerMenu", .title = "Marker Menu Action" }, .{ .show_in_palette = false });
    defer wb.commands.unregister("test.markerMenu");
    const readonly_when = Expr{ .Defined = "editorReadonly" };
    const writable_when = Expr{ .Not = "editorReadonly" };
    const readonly_item = try wb.commands.menus.appendMenuItemTracked(action_types.menu_ids.MarkerHoverStatusBar, .{ .command = .{ .id = "test.markerMenu", .title = "Read-only Diagnostic Action" }, .when = &readonly_when });
    defer readonly_item.dispose();
    const writable_item = try wb.commands.menus.appendMenuItemTracked(action_types.menu_ids.MarkerHoverStatusBar, .{ .command = .{ .id = "test.markerMenu", .title = "Writable Diagnostic Action" }, .when = &writable_when });
    defer writable_item.dispose();
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    const range = Range.init(1, 2, 1, 5);
    for ([_]*Editor{ diff.original_editor, diff.modified_editor }, [_][]const u8{ "Read-only Diagnostic Action", "Writable Diagnostic Action" }) |editor, label| {
        var resource = try marker_types.Resource.fromUri(a, editor.model.uri());
        defer resource.deinit(a);
        try wb.marker_service.changeOne("menu-marker", resource, &.{.{ .message = "Diagnostic", .severity = marker_types.MarkerSeverity.Warning, .start_line_number = 1, .start_column = 2, .end_line_number = 1, .end_column = 5 }}, null);
        const controller = editor.getContribution(HoverController).?;
        controller.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, false);
        const bar = controller.widget().widget.rendered.?.status_bar;
        try std.testing.expect(bar.message == null);
        try std.testing.expectEqual(@as(usize, 2), bar.actions.items.len);
        try std.testing.expectEqualStrings("View Problem", bar.actions.items[0].label);
        try std.testing.expectEqualStrings(label, bar.actions.items[1].label);
        try renderFrame(wb, &frame.writer);
        const node = Probe.find(controller.widget().widget.root.?) orelse return error.MissingMarkerMenuAction;
        var event: ui.MouseEvent = .{ .kind = .click, .x = 0, .y = 0 };
        node.ownerDocument().dispatchMouse(node, &event);
        try std.testing.expect(!controller.isVisible());
        const selection = editor.modelSelection();
        try std.testing.expectEqual(range, Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn));
    }
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
}

test "Diff editor commands: accessible hover uses the focused real pane and updates content through verbosity events" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const TextModel = @import("../vs/editor/common/model/textModel.zig").TextModel;
    const HoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    const Provider = struct {
        original: *TextModel,
        increased: usize = 0,
        fn provide(context: *anyopaque, model: ITextModel, _: Position, _: CancellationToken, hover_context: ?*const languages.HoverContext) !?languages.Hover {
            const self: *@This() = @ptrCast(@alignCast(context));
            const detailed = if (hover_context) |value| if (value.verbosity_request) |request| request.verbosity_delta > 0 else false else false;
            if (detailed) self.increased += 1;
            return .{
                .id = if (detailed) 2 else 1,
                .range = Range.init(1, 1, 1, 5),
                .contents = if (model.eql(self.original.interface()))
                    (if (detailed) &.{.{ .value = "Original details" }} else &.{.{ .value = "Original summary" }})
                else
                    (if (detailed) &.{.{ .value = "Modified details" }} else &.{.{ .value = "Modified summary" }}),
                .can_increase_verbosity = !detailed,
                .can_decrease_verbosity = detailed,
            };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "accessible-hover.txt", "original");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{}, 120, 28);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original", "modified", "Original", "Modified");
    const diff = wb.activeTab().?.diff.?.widget;
    var provider: Provider = .{ .original = diff.originalModel() };
    const registration = try wb.language_extensions.features.?.hover_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_hover = Provider.provide });
    defer registration.dispose();
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    const service = &wb.accessible_view;
    for ([_]*Editor{ diff.original_editor, diff.modified_editor }, [_][]const u8{ "Original", "Modified" }) |editor, name| {
        if (diff.focusedEditor() != editor) try diff.switchSide();
        try renderFrame(wb, &frame.writer);
        const controller = editor.getContribution(HoverController).?;
        controller.showContentHover(Range.init(1, 1, 1, 2), .immediate, .keyboard, true);
        const rendered = controller.widget().widget.rendered orelse return error.MissingHover;
        var focused_index: ?usize = null;
        for (rendered.parts, 0..) |part, index| {
            if (part.can_increase_verbosity) {
                focused_index = index;
                break;
            }
        }
        const index = focused_index orelse return error.NoVerbosityHover;
        controller.widget().focusHoverPartWithIndex(index);
        try wb.commands.execute("editor.action.accessibleView");
        try std.testing.expect(service.visible());
        try std.testing.expectEqual(.Hover, service.current.?.provider.id);
        try std.testing.expect(controller.should_keep_open_on_editor_mouse_move_or_leave);
        const summary = try std.fmt.allocPrint(a, "{s} summary\n", .{name});
        defer a.free(summary);
        var value = try service.current.?.editor.model.getValue(null, false);
        defer value.deinit();
        try std.testing.expectEqualStrings(summary, value.items);
        const keys = &wb.context_keys;
        try std.testing.expect(keys.getValue("accessibleViewIsShown").boolean);
        var tab_key: ui.KeyEvent = .{ .key = .tab };
        try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &tab_key, null));
        try std.testing.expectEqual(@as(?usize, 0), service.current.?.focused_action);
        var enter: ui.KeyEvent = .{ .key = .enter };
        try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &enter, null));
        const details = try std.fmt.allocPrint(a, "{s} details\n", .{name});
        defer a.free(details);
        var updated = try service.current.?.editor.model.getValue(null, false);
        defer updated.deinit();
        try std.testing.expectEqualStrings(details, updated.items);
        try wb.commands.execute("editor.action.accessibilityHelp");
        try std.testing.expectEqual(.Help, service.current.?.provider.kind);
        var help = try service.current.?.editor.model.getValue(null, false);
        defer help.deinit();
        try std.testing.expect(std.mem.indexOf(u8, help.items, "can be decreased") != null);
        var escape: ui.KeyEvent = .{ .key = .escape };
        try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
        try std.testing.expectEqual(.View, service.current.?.provider.kind);
        try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
        try std.testing.expect(!service.visible());
        try std.testing.expect(!controller.should_keep_open_on_editor_mouse_move_or_leave);
        try std.testing.expectEqual(index, controller.widget().focusedHoverPartIndex());
        controller.hideContentHover();
    }
    try std.testing.expectEqual(@as(usize, 2), provider.increased);
}

test "Word highlights drive the active editor context and upstream F7 action before rendering" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "highlights.txt", "word word word\n");
    defer a.free(path);
    const other = try seedFile(a, io, &tmp, "other.txt", "different\n");
    defer a.free(other);
    const window = try TestWindow.init(a, io, &.{path}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    const keys = wb.context_keys.interface();
    const tab = wb.activeTab().?;
    const contribution = tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution).?;
    try std.testing.expect(!keys.getContextKeyValue("hasWordHighlights").boolean);
    const f7: ui.KeyEvent = .{ .key = .f7 };
    try std.testing.expect(!dispatchWindowShortcut(wb, &f7));
    contribution.trigger();
    try std.testing.expect(tab.editor.has_word_highlights);
    try std.testing.expect(keys.getContextKeyValue("hasWordHighlights").boolean);
    try std.testing.expect(dispatchWindowShortcut(wb, &f7));
    try std.testing.expectEqual(Position.init(1, 6), tab.editor.modelCursorPosition());
    const previous: ui.KeyEvent = .{ .key = .f7, .mods = .{ .shift = true } };
    try std.testing.expect(dispatchWindowShortcut(wb, &previous));
    try std.testing.expectEqual(Position.init(1, 1), tab.editor.modelCursorPosition());
    contribution.stopHighlighting();
    try std.testing.expect(!keys.getContextKeyValue("hasWordHighlights").boolean);
    try wb.commands.execute("editor.action.wordHighlight.trigger");
    try std.testing.expect(contribution.word_highlighter.?.pending_deadline_ms != null);
    try std.testing.expect(!keys.getContextKeyValue("hasWordHighlights").boolean);
    contribution.trigger();
    try std.testing.expect(keys.getContextKeyValue("hasWordHighlights").boolean);
    try wb.openPath(other);
    try std.testing.expect(!keys.getContextKeyValue("hasWordHighlights").boolean);
}

test "Workbench: extensions panel lists, filters, opens and disables; markdown selection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // One installed system extension (with NLS display strings) and one user
    // extension.
    try tmp.dir.createDirPath(io, "system/pub.system-ext-1.0.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "system/pub.system-ext-1.0.0/package.json", .data =
        \\{"name":"system-ext","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"%displayName%","description":"%description%","contributes":{"commands":[{"command":"pub.run","title":"Run"}]}}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "system/pub.system-ext-1.0.0/package.nls.json", .data =
        \\{"displayName":"System Ext","description":"Built-in extension."}
    });
    try tmp.dir.createDirPath(io, "user/pub.user-ext-1.0.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.user-ext-1.0.0/package.json", .data =
        \\{"name":"user-ext","publisher":"pub","version":"2.0.0","engines":{"vscode":"*"},"displayName":"User Ext","description":"User extension.","extensionDependencies":["pub.system-ext"]}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.user-ext-1.0.0/README.md", .data = "# User extension guide\n\nHello from README." });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.user-ext-1.0.0/CHANGELOG.md", .data = "# Changes\n\nVersion two." });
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
    try service.attachUpdateChecks(workbench.configuration_api, workbench.lifecycle_api, workbench.core.storage_api);
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);

    try std.testing.expect(try workbench.showActivityById("extensions"));
    const ExtensionsListView = @import("../vs/workbench/contrib/extensions/browser/extensionsViews.zig").ExtensionsListView;
    const view = workbench.views_api.getActiveViewWithId(ExtensionsListView) orelse return error.ExpectedExtensionsView;
    var extension_list_registered = false;
    for (workbench.lists.lists.items) |entry| {
        if (entry.widget.focus == &view.paged_list.?.focus) {
            extension_list_registered = true;
            break;
        }
    }
    try std.testing.expect(extension_list_registered);
    try std.testing.expect(view.paged_list != null);
    try std.testing.expect(view.list == view.paged_list.?.paged.widget());
    try std.testing.expectEqual(@as(usize, 1), view.rows.len);
    try std.testing.expectEqual(view.rows.len, view.paged_list.?.paged.length());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "EXTENSIONS") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "System Ext") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "User Ext") != null);

    // Built-ins live in separate upstream view descriptors, rather than the default installed pane.
    try view.input_box.setValue("@builtin");
    try std.testing.expect(workbench.extensions_controller.view.?.model.isVisible("workbench.views.extensions.builtinFeatureExtensions"));
    try std.testing.expect(workbench.extensions_controller.view.?.model.isVisible("workbench.views.extensions.builtinThemeExtensions"));
    try std.testing.expectEqual(@as(usize, 1), view.rows.len);
    try std.testing.expectEqualStrings("pub.system-ext", view.rows[0].identifier);
    view.clearSearch();
    try view.input_box.setValue("@contribute:commands");
    try std.testing.expect(workbench.extensions_controller.view.?.model.isVisible("workbench.views.extensions.searchInstalled"));
    try std.testing.expectEqual(@as(usize, 1), view.rows.len);
    try std.testing.expectEqualStrings("pub.system-ext", view.rows[0].identifier);
    try view.input_box.setValue("@contribute:unknown");
    try std.testing.expectEqual(@as(usize, 0), view.rows.len);
    view.clearSearch();
    // Typing filters the list; local fixture searches need no network.
    const typed = "user";
    for (typed) |ch| {
        var event = ui.KeyEvent{ .key = .{ .char = ch } };
        _ = dispatchWindowKey(workbench, &event);
    }
    try std.testing.expectEqual(@as(usize, 1), view.rows.len);
    try std.testing.expectEqualStrings("pub.user-ext", view.rows[0].identifier);

    // The first Escape clears the search; a second Escape leaves the side bar.
    var escape = ui.KeyEvent{ .key = .escape };
    _ = dispatchWindowKey(workbench, &escape);
    try std.testing.expectEqual(@as(usize, 0), view.queryText().len);
    try std.testing.expectEqual(@as(usize, 1), view.rows.len);
    _ = dispatchWindowKey(workbench, &escape);
    try std.testing.expectEqual(Focus.editor, workbench.focus);

    // The F1 clear-search action resolves the view through the views service.
    _ = try workbench.showActivityById("extensions");
    for (typed) |ch| {
        var event = ui.KeyEvent{ .key = .{ .char = ch } };
        _ = dispatchWindowKey(workbench, &event);
    }
    _ = try workbench.commands.execute("workbench.extensions.action.clearExtensionsSearchResults");
    try std.testing.expectEqual(@as(usize, 0), view.queryText().len);

    // Disabling updates the service/model and the rendered row.
    try std.testing.expect(try service.setEnablement("pub.user-ext", .DisabledGlobally));
    try std.testing.expectEqual(@as(usize, 1), service.enabledDescriptions().len);
    _ = try workbench.showActivityById("extensions");
    try std.testing.expect(!view.rows[0].isEnabled());
    try std.testing.expectEqualStrings("pub.user-ext", view.rows[0].identifier);
    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "User Ext") != null);

    // Refresh and open the selected extension's detail editor. The user extension
    // sorts first, so one Down from the search box followed by Enter opens it.
    _ = try workbench.commands.execute("workbench.extensions.action.refreshExtension");
    try std.testing.expectEqual(@as(usize, 1), view.rows.len);
    var down = ui.KeyEvent{ .key = .down };
    try std.testing.expect(dispatchWindowKey(workbench, &down));
    try std.testing.expect(view.list_body.element.?.contains(workbench.ui_window.document().focusedElement()));
    var enter = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(dispatchWindowKey(workbench, &enter));
    pumpOpenForTests(workbench);
    const active = workbench.activeTab() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Extension: User Ext", active.input.getName());
    try std.testing.expectEqualStrings("extensions-editor-label-icon", active.input.getIcon().?.theme_icon.id);
    try std.testing.expect(workbench.icon_registry.getIcon(active.input.getIcon().?.theme_icon.id) != null);
    try std.testing.expectEqualStrings("pub.user-ext", @import("../vs/workbench/contrib/extensions/browser/extensionEditor.zig").fromTab(active).?.input.identifier);
    const detail = @import("../vs/workbench/contrib/extensions/browser/extensionEditor.zig").fromTab(active) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(detail)), active.interface().getControl().?);
    try std.testing.expectEqualStrings("# User extension guide\n\nHello from README.", detail.readme);
    // Select a substring of the rendered README instead of its Markdown
    // source. The existing clipboard service receives only that substring.
    try renderFrame(workbench, &out.writer);
    const layout = &detail.layout.?;
    for (layout.rows, 0..) |row, index| {
        const value = try layout.rowText(allocator, index);
        defer allocator.free(value);
        if (std.mem.indexOf(u8, value, "Hello from README.")) |column| {
            const start_x = 1 + row.indent + column + 6;
            const y = 7 + index - detail.scroll;
            const origin = detail.body.?.boundingRect();
            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = origin.x.snap() + start_x, .y = origin.y.snap() + y });
            try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = origin.x.snap() + start_x + 4, .y = origin.y.snap() + y });
            try std.testing.expectEqual(detail.body, workbench.ui_window.document().focusedElement());
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } }));
            try std.testing.expectEqualStrings("from", workbench.clipboard_service.text.?);
            break;
        }
    } else return error.ExpectedReadmeSelectionRow;

    try std.testing.expectEqual(@as(usize, 4), detail.tab_count);
    try detail.selectTab(.changelog);
    try std.testing.expectEqualStrings("# Changes\n\nVersion two.", detail.changelog.?);
    try @import("../vs/workbench/contrib/extensions/browser/extensionEditor.zig").openExtension(&workbench.editor_opening, service, "PUB.USER-EXT");
    try std.testing.expect(workbench.activeTab().? == active);
    try service.refresh();
    try std.testing.expectEqualStrings("User Ext", detail.extension.?.display_name);
    try std.testing.expect(try service.setEnablement("pub.user-ext", .EnabledGlobally));
    try std.testing.expect(service.isAutoUpdateEnabledFor(service.findLocal("pub.user-ext").?.*));
    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    // The action bar's management dropdown uses the same actions as the list.
    detail.focus_area = .body;
    try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .tab }));
    try std.testing.expect(detail.focus_area == .actions);
    // The focused action uses the focus background; cell text must not be
    // underlined (an underline there reads as link decoration).
    try renderFrame(workbench, &out.writer);
    const action_grid = workbench.ui_window.grid();
    var action_row: ?usize = null;
    for (0..action_grid.rows) |row| {
        const text = try action_grid.rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "Uninstall") != null) action_row = row;
    }
    const focused_action_row = action_row orelse return error.ExpectedExtensionActionRow;
    for (0..action_grid.cols) |column| {
        try std.testing.expectEqual(@as(u16, 0), action_grid.attrs[action_grid.index(column, focused_action_row)] & ui.cell.Attr.underline);
    }
    try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .right }));
    try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .right }));
    try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .enter }));
    const menu = workbench.context_menu_service.current orelse return error.ExpectedExtensionManagementMenu;
    var checked = false;
    for (menu.popup.?.items) |item| {
        if (std.mem.eql(u8, item.label, "Auto Update")) checked = item.checked;
    }
    try std.testing.expect(checked);
    try chooseContextMenuItem(workbench, "Auto Update");
    try std.testing.expect(!service.isAutoUpdateEnabledFor(service.findLocal("pub.user-ext").?.*));
    try std.testing.expectEqualStrings("[\"pub.user-ext\"]", workbench.core.storage_api.get("extensions.donotAutoUpdate", .application, null).?);
    try detail.selectTab(.dependencies);
    out.clearRetainingCapacity();
    try renderFrame(workbench, &out.writer);
    const link = detail.layout.?.links[0];
    try std.testing.expectEqualStrings("minecode-extension-id:pub.system-ext", link.href);
    try std.testing.expect(try detail.handleMouse(&.{ .kind = .down, .button = .left, .x = 1 + link.start, .y = 7 + link.row }));
    // Link activation is a click (release), not a press; the latter may
    // still become a text-selection drag.
    try std.testing.expect(workbench.activeTab().? == active);
    try std.testing.expect(try detail.handleMouse(&.{ .kind = .up, .button = .left, .x = 1 + link.start, .y = 7 + link.row }));
    // Opening a preview is deferred past the originating mouse handler.
    try std.testing.expect(workbench.activeTab().? == active);
    const deadline = time_compat.milliTimestamp(io) + 2_000;
    while (!std.mem.eql(u8, @import("../vs/workbench/contrib/extensions/browser/extensionEditor.zig").fromTab(workbench.activeTab().?).?.input.identifier, "pub.system-ext") and time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
    }
    try std.testing.expectEqualStrings("pub.system-ext", @import("../vs/workbench/contrib/extensions/browser/extensionEditor.zig").fromTab(workbench.activeTab().?).?.input.identifier);
    // Exact-ID search includes installed results before querying Marketplace.
    service.gallery_url = try allocator.dupe(u8, "http://127.0.0.1:1");
    try view.input_box.setValue("@id:pub.user-ext");
    try std.testing.expectEqual(@as(usize, 1), view.rows.len);
    try std.testing.expectEqualStrings("pub.user-ext", view.rows[0].identifier);
    try view.input_box.setValue("@sort:updateDate");
    try std.testing.expect(workbench.extensions_controller.view.?.model.isVisible("workbench.views.extensions.installed"));
    try std.testing.expectEqual(@as(usize, 1), view.rows.len);
    try std.testing.expectEqualStrings("pub.user-ext", view.rows[0].identifier);
}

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
    var tokens = std.array_list.Managed(sparse.SparseToken).init(a);
    try tokens.append(.init(0, 8, 9, metadata));
    var pieces = [_]sparse.SparseMultilineTokens{.create(1, tokens)};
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

test "Workbench: inlay decorations paint and hit-test injected text without changing the document" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "inlay.txt", .data = "abc" });
    const path = try tmp.dir.realPathFileAlloc(io, "inlay.txt", a);
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    const model = editor.model;
    const model_types = @import("../vs/editor/common/model.zig");
    const R = @import("../vs/editor/common/core/range.zig").Range;
    const P = @import("../vs/editor/common/core/position.zig").Position;
    var attached: u8 = 7;
    var options: model_types.ModelDecorationOptions = .init("InlayHint", .AlwaysGrowsWhenTypingAtEdges);
    options.after = .{ .content = " HintQ", .inlineClassName = "inlay-hint-type", .inlineClassNameAffectsLetterSpacing = false, .attachedData = &attached, .cursorStops = .Right };
    const ids = try model.deltaDecorations(&.{}, &.{.{ .range = R.init(1, 1, 1, 2), .options = &options }}, 0);
    defer a.free(ids);
    defer {
        const empty = model.deltaDecorations(ids, &.{}, 0) catch &.{};
        a.free(empty);
    }
    try expectLine(model, 1, "abc");
    const data = try editor.viewLineData(1);
    try std.testing.expectEqualStrings("a HintQbc", data.content);
    const injection = (try editor.injectedTextAtViewPoint(1, 4)).?;
    try std.testing.expectEqual(@as(?*anyopaque, &attached), injection.options.attachedData);
    try std.testing.expectEqual(P.init(1, 2), try editor.positionAtViewPoint(1, 4));
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const wanted = ui.cell.packColor(.{ .r = 170, .g = 170, .b = 170 });
    const grid = wb.ui_window.grid();
    var found = false;
    for (grid.cluster, 0..) |glyph, i| {
        if (glyph == 'Q' and grid.fg[i] == wanted) found = true;
    }
    try std.testing.expect(found);
    try editor.setCursorPosition(P.init(1, 3));
    try editor.insertText("!");
    try expectLine(model, 1, "ab!c");
}

test "Workbench: wrapping inlay hints retire inserted and deleted view line DOM and boxes before layout" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // More model lines than the viewport so a new wrapped view line ejects
    // a previously painted line. No source text changes in this scenario.
    var source: std.Io.Writer.Allocating = .init(a);
    defer source.deinit();
    for (0..60) |i| try source.writer.print("line {d}\n", .{i});
    try tmp.dir.writeFile(io, .{ .sub_path = "lines.txt", .data = source.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"editor.wordWrap\":\"wordWrapColumn\",\"editor.wordWrapColumn\":20}" });
    const path = try tmp.dir.realPathFileAlloc(io, "lines.txt", a);
    defer a.free(path);
    const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
    defer a.free(settings);
    const window = try TestWindow.initWithOptions(a, io, &.{path}, 100, 24, .{ .initial_user_settings_paths = &.{settings} }, null);
    defer window.deinit();
    const wb = window.workbench;
    const tab = wb.activeTab().?;
    const editor = tab.editor;
    const model = editor.model;
    const model_types = @import("../vs/editor/common/model.zig");
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try renderFrame(wb, &output.writer);
    const lines = tab.view.terminal_view_host.viewRef().getViewLines();
    try std.testing.expect(lines.windowEnd() > 4);
    const tree = wb.ui_window.box_tree;
    const old_tail = lines.lineAt(lines.windowEnd()).dom_node.?.retain();
    defer old_tail.release();
    try std.testing.expect(old_tail.parent != null and tree.find(old_tail) != null);
    const tail_text = try old_tail.textContentAlloc(a);
    defer a.free(tail_text);

    var options = model_types.ModelDecorationOptions.init("InlayHint", .AlwaysGrowsWhenTypingAtEdges);
    options.after = .{ .content = " a very long type hint which causes this previously short line to wrap into several visible rows", .inlineClassName = "inlay-hint-type", .inlineClassNameAffectsLetterSpacing = false, .attachedData = null, .cursorStops = .Right };
    const previous_count = editor.viewLineCount();
    const ids = try model.deltaDecorations(&.{}, &.{.{ .range = Range.init(2, 1, 2, 2), .options = &options }}, 0);
    defer a.free(ids);
    try std.testing.expect(editor.viewLineCount() > previous_count);
    // The injected-text ViewLinesInserted event must remove ejected lines
    // from both the DOM and the box tree before the next layout.
    try std.testing.expect(old_tail.parent == null);
    try std.testing.expect(tree.find(old_tail) == null);
    try renderFrame(wb, &output.writer);

    const removed = lines.lineAt(3).dom_node.?.retain();
    defer removed.release();
    try std.testing.expect(removed.parent != null and tree.find(removed) != null);
    const empty = try model.deltaDecorations(ids, &.{}, 0);
    defer a.free(empty);
    try std.testing.expectEqual(previous_count, editor.viewLineCount());
    // Removing the hint emits ViewLinesDeleted and detaches the wrapped row.
    try std.testing.expect(removed.parent == null);
    try std.testing.expect(tree.find(removed) == null);
    tree.markFullRebuild();
    try renderFrame(wb, &output.writer);
    const detached_text = try old_tail.textContentAlloc(a);
    defer a.free(detached_text);
    try std.testing.expectEqualStrings(tail_text, detached_text);
    try expectLine(model, 2, "line 1");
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

test "Workbench: workbench.editor.navigationScope selects the history stack" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const GoScope = @import("../vs/workbench/services/history/common/history.zig").GoScope;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const wb_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    const wb = wb_window.workbench;
    defer wb_window.deinit();
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();

    try wb.setUserConfigurationValue("workbench.editor.navigationScope", .{ .string = "editorGroup" });
    try wb.configuration.?.reload();
    try std.testing.expectEqual(GoScope.EDITOR_GROUP, wb.history.navigation_scope);
    try wb.setUserConfigurationValue("workbench.editor.navigationScope", .{ .string = "editor" });
    try wb.configuration.?.reload();
    try std.testing.expectEqual(GoScope.EDITOR, wb.history.navigation_scope);
    try wb.setUserConfigurationValue("workbench.editor.navigationScope", .{ .string = "default" });
    try wb.configuration.?.reload();
    try std.testing.expectEqual(GoScope.DEFAULT, wb.history.navigation_scope);

    const other = try seedFile(allocator, io, &tmp, "other.json", "{\"workbench.editor.navigationScope\":\"editorGroup\"}");
    defer allocator.free(other);
    try wb.setUserSettingsPaths(&.{other});
    try std.testing.expectEqual(GoScope.EDITOR_GROUP, wb.history.navigation_scope);
    try wb.setUserSettingsPaths(&.{settings});
    try std.testing.expectEqual(GoScope.DEFAULT, wb.history.navigation_scope);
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

test "Workbench: Refactor Preview panel uses labels by default and registered icons on request" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "icon_panel.txt", "icon");
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 16);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();

    const settings_path = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings_path);
    try workbench.setUserSettingsPaths(&.{settings_path});

    const BulkEditPane = @import("../vs/workbench/contrib/bulkEdit/browser/preview/bulkEditPane.zig").BulkEditPane;
    try std.testing.expect(try workbench.openPanelContainer(BulkEditPane.ID));

    // Install a palette so the panel takes the production presentation path;
    // the test host does not load a color theme on its own.
    const theme_data = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try theme_data.ColorThemeData.createUnloadedTheme(allocator, &registry, "vs-dark", &.{});
    defer theme.deinit();
    workbench.theme_controller.theme_palette = try allocator.create(theme_colors_mod.ThemeColors);
    workbench.theme_controller.theme_palette.?.* = theme_colors_mod.ThemeColors.init(theme);
    workbench.theme_controller.theme_palette.?.icons = workbench.theme_controller.icon_presentation.interface();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);

    const nerd_title = try findPanelTitleRow(allocator, workbench);
    defer allocator.free(nerd_title);
    try std.testing.expect(std.mem.indexOf(u8, nerd_title, "\u{ea61}") == null);
    try std.testing.expect(std.mem.indexOf(u8, nerd_title, "REFACTOR PREVIEW") != null);

    try workbench.setUserConfigurationValue("workbench.panel.showLabels", .{ .bool = false });
    try renderFrame(workbench, &out.writer);
    const icon_title = try findPanelTitleRow(allocator, workbench);
    defer allocator.free(icon_title);
    try std.testing.expect(std.mem.indexOf(u8, icon_title, "\u{ea61}") != null);
    try std.testing.expect(std.mem.indexOf(u8, icon_title, "REFACTOR PREVIEW") == null);

    // The presentation is shared with the palette, so switching the mode is
    // visible to the next resolve without rebuilding the panel.
    workbench.theme_controller.icon_presentation.font_mode = .plain;
    try renderFrame(workbench, &out.writer);
    const plain_title = try findPanelTitleRow(allocator, workbench);
    defer allocator.free(plain_title);
    try std.testing.expect(std.mem.indexOf(u8, plain_title, "≋") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_title, "\u{ea61}") == null);

    try workbench.setUserConfigurationValue("workbench.panel.showLabels", .{ .bool = true });
    try renderFrame(workbench, &out.writer);
    const restored_title = try findPanelTitleRow(allocator, workbench);
    defer allocator.free(restored_title);
    try std.testing.expect(std.mem.indexOf(u8, restored_title, "REFACTOR PREVIEW") != null);
    try std.testing.expect(std.mem.indexOf(u8, restored_title, "≋") == null);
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
    workbench.applyThemeSettings();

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

    // Switching iconMode to plain invalidates the cached status bar and
    // repaints the plain fallback glyphs.
    try workbench.setUserConfigurationValue("workbench.iconMode", .{ .string = "plain" });
    try std.testing.expectEqual(.plain, workbench.theme_controller.icon_presentation.font_mode);
    try renderFrame(workbench, &out.writer);

    const plain_row = try workbench.ui_window.grid().rowText(allocator, workbench.statusbar.main_part.rect.y.snap());
    defer allocator.free(plain_row);
    try std.testing.expect(std.mem.indexOf(u8, plain_row, "\u{25a3} repo") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_row, "\u{2387} main") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_row, "\u{21bb}") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_row, "\u{2716} 0 \u{26a0} 0") != null);
}

fn findPanelTitleRow(allocator: std.mem.Allocator, workbench: *@import("../vs/workbench/electron-browser/terminalWorkbench.zig").TerminalWorkbench) ![]u8 {
    const title = workbench.geometry().panelRect();
    return workbench.ui_window.grid().rowText(allocator, ui.cell.snap(title.y));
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
    var restore_timer = @import("../vs/base/common/async.zig").WindowTimer{ .clock = .{ .context = &clock, .now = Clock.now } };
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
    const global = try wb.ensureGlobalService();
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

test "Workbench: definitions peek lists targets with source previews" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "peek.txt", "first line\nsecond line\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const tab = wb.activeTab().?;
    const uri = try std_uri.resourceKey(allocator, tab.editor.model.uri());
    defer allocator.free(uri);
    const links = [_]languages.LocationLink{
        .{ .uri = uri, .range = Range.init(1, 1, 1, 6), .target_selection_range = Range.init(1, 1, 1, 6) },
        .{ .uri = uri, .range = Range.init(2, 1, 2, 7), .target_selection_range = Range.init(2, 1, 2, 7) },
    };
    const references = tab.editor.getContribution(@import("../vs/editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController).?;
    references.show(&links, Position.init(1, 1), "Definitions");
    defer references.dismiss();
    try std.testing.expect(references.peek != null);
    const preview = references.peek.?.preview.editor;
    try std.testing.expect(preview.in_reference_search_editor);
    try std.testing.expect(!tab.editor.in_reference_search_editor);
    try std.testing.expect(preview.model == tab.editor.model);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);
    const text = try frameText(allocator, wb.ui_window.grid());
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "peek.txt:1:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "peek.txt:2:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "first line") != null);
}

test "Workbench: attaching the terminal service replaces the empty panel message before paint" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
    try std.testing.expect(try wb.panel_part.openPaneCompositeWithFocus(TERMINAL_CONTAINER_ID, false));
    const message = wb.panel_part.base.placeholder.node orelse return error.MissingEmptyMessage;
    try std.testing.expect(message.style().display == null);
    try wb.resize(96, 32);
    try std.testing.expect(wb.geometry().panelShown());
    try std.testing.expect(wb.terminal_controller.service == null);
    try std.testing.expect(message.style().display == null);
    const service = try wb.terminal_controller.ensureService();
    try std.testing.expect(message.style().display == .none);
    try std.testing.expectEqual(wb.geometry().panelRect(), wb.terminal_controller.tabbed_view.panel_rect);
    try std.testing.expectEqual(0, service.count());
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
    const search_label = wb.list_search_controller.label.node.?;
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
    try std.testing.expect(wb.list_search_controller.label.node.? == search_label);
    try std.testing.expect(search_label.firstChild().? == search_segment);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "/abd") != null);

    // A registered composite without a body shows the sidebar placeholder.
    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(dispatchWindowKey(wb, &escape));
    const previous = wb.sidebar_part.pane.activeContainer().?;
    try wb.sidebar_part.pane.addPaneComposite(.{ .id = "phase6-placeholder", .name = "Empty" });
    try std.testing.expect(try wb.sidebar_part.openPaneComposite("phase6-placeholder"));
    try std.testing.expect(previous.parent == null);
    const empty = wb.sidebar_part.base.placeholder.node orelse return error.MissingEmptyMessage;
    try std.testing.expectEqualStrings("Nothing to show here", empty.firstChild().?.firstChild().?.textData());
    const Probe = struct {
        fn layout(_: *anyopaque, _: *ui.Node, _: @import("../vs/workbench/browser/parts/paneCompositePart.zig").CompositeLayout) !bool {
            return true;
        }
    };
    try wb.sidebar_part.pane.registerBody("phase6-placeholder", .{ .context = wb, .layout = Probe.layout });
    try std.testing.expectEqual(.none, empty.style().display.?);
    wb.sidebar_part.pane.unregisterBody("phase6-placeholder");
    try std.testing.expect(empty.style().display == null);
    try std.testing.expect(wb.sidebar_part.base.placeholder.node.? == empty);
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    const placeholder = try frameText(allocator, wb.ui_window.grid());
    defer allocator.free(placeholder);
    try std.testing.expect(std.mem.indexOf(u8, placeholder, "Nothing to show here") != null);
    try std.testing.expect(wb.sidebar_part.base.placeholder.node.?.parent == wb.layout.getContainer(.sidebar));
    try std.testing.expect(wb.list_search_controller.label.node.? == search_label);
    try std.testing.expect(wb.list_search_controller.label.node.?.style().display == .none);
    const placeholder_node = wb.sidebar_part.base.placeholder.node.?;
    out.clearRetainingCapacity();
    try renderFrame(wb, &out.writer);
    try std.testing.expect(wb.sidebar_part.base.placeholder.node.? == placeholder_node);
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

test "Missing commands: tab navigation uses the group actions and layout settings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try seedFile(allocator, io, &tmp, "first.txt", "first");
    defer allocator.free(first);
    const second = try seedFile(allocator, io, &tmp, "second.txt", "second");
    defer allocator.free(second);
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{ first, second }, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    try wb.commands.execute("workbench.action.firstEditorInGroup");
    try std.testing.expectEqualStrings(first, wb.activeTab().?.editor.path);
    try wb.commands.execute("workbench.action.nextEditor");
    try std.testing.expectEqualStrings(second, wb.activeTab().?.editor.path);
    try wb.commands.execute("workbench.action.nextEditorInGroup");
    try std.testing.expectEqualStrings(first, wb.activeTab().?.editor.path);
    try wb.commands.execute("workbench.action.openEditorAtIndex2");
    try std.testing.expectEqualStrings(second, wb.activeTab().?.editor.path);
    try wb.commands.execute("workbench.action.previousEditorInGroup");
    try std.testing.expectEqualStrings(first, wb.activeTab().?.editor.path);
    const keys = &wb.context_keys;
    try wb.commands.execute("workbench.action.hideEditorTabs");
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqualStrings("none", keys.getValue("config.workbench.editor.showTabs").string);
    try wb.commands.execute("workbench.action.showEditorTab");
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqualStrings("single", keys.getValue("config.workbench.editor.showTabs").string);
    try wb.commands.execute("workbench.action.showMultipleEditorTabs");
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqualStrings("multiple", keys.getValue("config.workbench.editor.showTabs").string);
    try wb.commands.execute("workbench.action.moveSideBarRight");
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqualStrings("right", keys.getValue("config.workbench.sideBar.location").string);
    try wb.commands.execute("workbench.action.toggleSidebarPosition");
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqualStrings("left", keys.getValue("config.workbench.sideBar.location").string);
    try wb.commands.execute("workbench.action.toggleStatusbarVisibility");
    try finishConfigurationUpdates(wb);
    try std.testing.expect(!keys.getValue("config.workbench.statusBar.visible").boolean);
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
    const Mode = @import("../vs/editor/common/config/editorOptions.zig").RenderWhitespace;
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

test "Missing commands: line insert above and below and delete line are undoable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "line.txt", "first\nsecond\nthird");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    try editor.setCursorPosition(.{ .lineNumber = 1, .column = 3 });
    try wb.commands.execute("editor.action.insertLineBefore");
    try std.testing.expectEqual(@as(usize, 4), editor.model.getLineCount());
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
    try wb.commands.execute("undo");
    try std.testing.expectEqual(@as(usize, 3), editor.model.getLineCount());
    try editor.setCursorPosition(.{ .lineNumber = 2, .column = 2 });
    try wb.commands.execute("editor.action.insertLineAfter");
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
    try wb.commands.execute("undo");
    try editor.setCursorPosition(.{ .lineNumber = 3, .column = 2 });
    try wb.commands.execute("editor.action.deleteLines");
    try std.testing.expectEqual(@as(usize, 2), editor.model.getLineCount());
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
    try wb.commands.execute("undo");
    try std.testing.expectEqual(@as(usize, 3), editor.model.getLineCount());
}

test "Missing commands: multi cursor selection and focus use the active editor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "cursors.txt", "one\none\none");
    defer allocator.free(path);
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    const editor = wb.activeTab().?.editor;
    try editor.setCursorPosition(.{ .lineNumber = 2, .column = 2 });
    try wb.commands.execute("editor.action.addCursorsToBottom");
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
    try wb.commands.execute("editor.action.focusNextCursor");
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
    try wb.commands.execute("editor.action.focusPreviousCursor");
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
    try wb.commands.execute("removeSecondaryCursors");
    try wb.commands.execute("editor.action.addCursorsToTop");
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
    try wb.commands.execute("removeSecondaryCursors");
    try editor.setSelection(.{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 3, .endColumn = 4 });
    try wb.commands.execute("editor.action.insertCursorAtEndOfEachLineSelected");
    try std.testing.expectEqual(@as(usize, 3), editor.cursorCount());
    try wb.commands.execute("workbench.action.toggleMultiCursorModifier");
    try finishConfigurationUpdates(wb);
    const keys = &wb.context_keys;
    try std.testing.expectEqualStrings("ctrlCmd", keys.getValue("config.editor.multiCursorModifier").string);
    try wb.commands.execute("workbench.action.toggleMultiCursorModifier");
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqualStrings("alt", keys.getValue("config.editor.multiCursorModifier").string);
}

test "Missing commands: word and word part edits use model commands" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "words.txt", "alpha beta\ncamelCase");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    try editor.setCursorPosition(.{ .lineNumber = 1, .column = 11 });
    try wb.commands.execute("deleteWordLeft");
    const remaining = try editor.model.getLineContent(1);
    defer remaining.deinit();
    try std.testing.expectEqualStrings("alpha ", remaining.items);
    try wb.commands.execute("undo");
    try editor.setCursorPosition(.{ .lineNumber = 1, .column = 1 });
    try wb.commands.execute("cursorWordEndRight");
    try std.testing.expectEqual(@as(usize, 6), editor.modelCursorPosition().column);
    try editor.setCursorPosition(.{ .lineNumber = 2, .column = 1 });
    try wb.commands.execute("cursorWordPartRight");
    try std.testing.expectEqual(@as(usize, 6), editor.modelCursorPosition().column);
    try wb.commands.execute("deleteWordPartRight");
    const part = try editor.model.getLineContent(2);
    defer part.deinit();
    try std.testing.expectEqualStrings("camel", part.items);
}

test "Remaining commands: column selection mode and cursor undo follow editor state" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "column.txt", "alpha\nbravo\ncharlie");
    defer allocator.free(path);
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    const editor = wb.activeTab().?.editor;
    try editor.setCursorPosition(.{ .lineNumber = 1, .column = 2 });
    try editor.setCursorPosition(.{ .lineNumber = 2, .column = 3 });
    try wb.commands.execute("cursorUndo");
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
    try wb.commands.execute("cursorRedo");
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
    try editor.setSelection(.{ .startLineNumber = 1, .startColumn = 2, .endLineNumber = 3, .endColumn = 4 });
    try wb.commands.execute("editor.action.toggleColumnSelection");
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqual(@as(usize, 3), editor.cursorCount());
    try wb.commands.execute("cursorColumnSelectRight");
    try std.testing.expectEqual(@as(usize, 4), editor.getCursorColumnSelectData().toViewVisualColumn);
    try wb.commands.execute("editor.action.toggleColumnSelection");
    try finishConfigurationUpdates(wb);
    try std.testing.expectEqual(@as(usize, 1), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 3), editor.getSelection().endLineNumber);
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

    // Upstream editor defaults: core commands and contribution kgOpts.
    const editor = try wb.window_keybindings.getEditorResolver();
    try Expect.binding(editor, allocator, "editor.action.clipboardCopyAction", "ctrl+c");
    try Expect.binding(editor, allocator, "editor.action.clipboardCutAction", "ctrl+x");
    try Expect.binding(editor, allocator, "editor.action.clipboardPasteAction", "ctrl+v");
    try Expect.binding(editor, allocator, "undo", "ctrl+z");
    try Expect.binding(editor, allocator, "redo", "ctrl+y");
    try Expect.binding(editor, allocator, "editor.action.selectAll", "ctrl+a");
    try Expect.binding(editor, allocator, "editor.action.commentLine", "ctrl+/");
    try Expect.binding(editor, allocator, "editor.fold", "ctrl+shift+[");
    try Expect.binding(editor, allocator, "editor.action.jumpToBracket", "ctrl+shift+\\");
    try Expect.binding(editor, allocator, "editor.action.removeBrackets", "ctrl+alt+backspace");
    try Expect.binding(editor, allocator, "editor.action.selectNextOccurrence", "ctrl+d");
    try Expect.binding(editor, allocator, "editor.action.selectAllOccurrences", "ctrl+shift+l");
    try Expect.binding(editor, allocator, "cursorWordLeft", "ctrl+left");
    try Expect.binding(editor, allocator, "actions.find", "ctrl+f");
    try Expect.binding(editor, allocator, "editor.action.startFindReplaceAction", "ctrl+r");

    // Workbench defaults stay in the workbench host; the clip chords are
    // editor-owned so focused widgets keep precedence.
    const global = try wb.ensureGlobalService();
    try Expect.binding(global, allocator, "workbench.action.files.save", "ctrl+s");
    try Expect.binding(global, allocator, "workbench.action.quickOpen", "ctrl+p");
    try std.testing.expect((try global.service.lookupKeybinding(allocator, "editor.action.clipboardCopyAction", false)) == null);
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

    const global = try wb.ensureGlobalService();
    const found = (try global.service.lookupKeybinding(allocator, "workbench.action.suspend", false)) orelse
        return error.MissingDefaultBinding;
    try std.testing.expectEqualStrings("ctrl+z", found.getUserSettingsLabel().?);

    // The native window supplies the real SIGTSTP stop; the command only
    // routes to it, so a counting handler proves the whole path.
    var suspends: usize = 0;
    wb.setSuspendHandler(.{ .context = &suspends, .run = struct {
        fn run(context: *anyopaque) !void {
            const count: *usize = @ptrCast(@alignCast(context));
            count.* += 1;
        }
    }.run });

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

test "Remaining commands: find navigation and replacement share the find controller" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "find.txt", "one ONE one");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    const FindController = @import("../vs/editor/contrib/find/browser/findController.zig").FindController;
    try editor.setSelection(.{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 1, .endColumn = 4 });
    try wb.commands.execute("actions.findWithSelection");
    const controller = editor.getContribution(FindController).?;
    try std.testing.expectEqualStrings("one", controller.state.search_string);
    try wb.commands.execute("toggleFindCaseSensitive");
    try std.testing.expect(controller.state.matchCase());
    try wb.commands.execute("editor.action.selectAllMatches");
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
    try controller.find_widget.replace_input.setValue("two");
    try wb.commands.execute("editor.action.replaceAll");
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("two ONE two", line.items);
    try wb.commands.execute("closeFindWidget");
    try std.testing.expect(!controller.isOpen());
}

test "Remaining commands: tab pin, move, close and group lock" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try seedFile(allocator, io, &tmp, "first.txt", "first");
    defer allocator.free(first);
    const second = try seedFile(allocator, io, &tmp, "second.txt", "second");
    defer allocator.free(second);
    const third = try seedFile(allocator, io, &tmp, "third.txt", "third");
    defer allocator.free(third);
    const window = try TestWindow.init(allocator, io, &.{ first, second, third }, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const pane = wb.activePane().?;
    try wb.commands.execute("workbench.action.openEditorAtIndex2");
    const tab = pane.activeTab().?;
    try wb.commands.execute("workbench.action.moveEditorToStart");
    try std.testing.expectEqual(@as(?usize, 0), pane.group.model.indexOfExact(tab.input));
    try wb.commands.execute("workbench.action.pinEditor");
    try std.testing.expect(pane.group.model.isSticky(.{ .editor = tab.input }));
    try wb.commands.execute("workbench.action.unpinEditor");
    try std.testing.expect(!pane.group.model.isSticky(.{ .editor = tab.input }));
    try wb.commands.execute("workbench.action.lockEditorGroup");
    try std.testing.expect(pane.group.model.isLocked());
    try wb.commands.execute("workbench.action.toggleEditorGroupLock");
    try std.testing.expect(!pane.group.model.isLocked());
    try wb.commands.execute("workbench.action.closeEditorsToTheRight");
    try std.testing.expectEqual(@as(usize, 1), pane.group.model.count());
}

test "Remaining commands: whole-line edits preserve selections and undo" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "lines.txt", "alpha  \nbeta\nbeta\nalpha  \nomicron\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
    try wb.commands.execute("editor.action.trimTrailingWhitespace");
    const trimmed = try editor.model.getValue(.LF, false);
    defer trimmed.deinit();
    try std.testing.expectEqualStrings("alpha\nbeta\nbeta\nalpha\nomicron\n", trimmed.items);
    try editor.setSelections(&.{Selection.init(1, 3, 5, 4)});
    try wb.commands.execute("editor.action.removeDuplicateLines");
    const unique = try editor.model.getValue(.LF, false);
    defer unique.deinit();
    try std.testing.expectEqualStrings("alpha\nbeta\nomicron\n", unique.items);
    try std.testing.expect(editor.getSelection().equalsSelection(&Selection.init(1, 1, 3, 8)));
    try editor.setCursorPosition(.{ .lineNumber = 3, .column = 3 });
    try wb.commands.execute("editor.action.reverseLines");
    const reversed = try editor.model.getValue(.LF, false);
    defer reversed.deinit();
    try std.testing.expectEqualStrings("omicron\nbeta\nalpha\n", reversed.items);
    try std.testing.expect(editor.getSelection().equalsSelection(&Selection.init(1, 3, 1, 3)));
    try wb.commands.execute("editor.action.joinLines");
    const joined = try editor.model.getLineContent(1);
    defer joined.deinit();
    try std.testing.expectEqualStrings("omicron beta", joined.items);
    try std.testing.expect(editor.getSelection().equalsSelection(&Selection.init(1, 8, 1, 8)));
    try wb.commands.execute("deleteAllLeft");
    const left = try editor.model.getLineContent(1);
    defer left.deinit();
    try std.testing.expectEqualStrings(" beta", left.items);
    try wb.commands.execute("deleteAllRight");
    try std.testing.expectEqual(@as(usize, 1), editor.model.getLineMaxColumn(1));
    try wb.commands.execute("undo");
    const undone = try editor.model.getLineContent(1);
    defer undone.deinit();
    try std.testing.expectEqualStrings(" beta", undone.items);
    try editor.setSelections(&.{Selection.init(2, 3, 2, 3)});
    try wb.commands.execute("editor.action.transpose");
    const transposed = try editor.model.getLineContent(2);
    defer transposed.deinit();
    try std.testing.expectEqualStrings("aplha", transposed.items);
}

test "Remaining commands: view toggles use configuration and layout services" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "view.txt", "alpha");
    defer allocator.free(path);
    const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings});
    const keys = &wb.context_keys;
    try wb.commands.execute("breadcrumbs.toggle");
    try finishConfigurationUpdates(wb);
    try std.testing.expect(!keys.getValue("config.breadcrumbs.enabled").boolean);
    try wb.commands.execute("breadcrumbs.toggle");
    try finishConfigurationUpdates(wb);
    try std.testing.expect(keys.getValue("config.breadcrumbs.enabled").boolean);
    try wb.commands.execute("tree.toggleStickyScroll");
    try finishConfigurationUpdates(wb);
    try std.testing.expect(!keys.getValue("config.workbench.tree.enableStickyScroll").boolean);
    try wb.commands.execute("workbench.files.action.focusFilesExplorer");
    try std.testing.expectEqualStrings("explorer", wb.pane_composite_api.getActivePaneComposite(.sidebar).?.id);
    try wb.commands.execute("workbench.action.toggleEditorVisibility");
    try std.testing.expect(wb.layout_api.isPanelMaximized());
    try wb.commands.execute("workbench.action.toggleEditorVisibility");
    try std.testing.expect(wb.layout_api.isVisible(.editor));
}

test "Remaining commands: close all groups includes sticky tabs and empty groups" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "sticky.txt", "alpha");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.commands.execute("workbench.action.pinEditor");
    try wb.commands.execute("workbench.action.newGroupRight");
    try wb.commands.execute("workbench.action.newGroupBelow");
    try std.testing.expectEqual(@as(usize, 3), wb.groupCount());
    try wb.commands.execute("workbench.action.closeAllGroups");
    try std.testing.expectEqual(@as(usize, 0), wb.tabCount());
    try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
    try wb.commands.execute("workbench.action.newGroupRight");
    try wb.commands.execute("workbench.action.closeAllGroups");
    try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
}

test "Remaining commands: history traverses filtered stops and previous index" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "history.txt", "one\ntwo\nthree\nfour");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    try editor.setCursorPosition(.{ .lineNumber = 1, .column = 2 });
    wb.history.recordActiveNavigation(.EDIT);
    try editor.setCursorPosition(.{ .lineNumber = 2, .column = 2 });
    wb.history.recordActiveNavigation(.EDIT);
    try editor.setCursorPosition(.{ .lineNumber = 3, .column = 2 });
    wb.history.recordActiveNavigation(.NAVIGATION);
    try wb.commands.execute("workbench.action.navigateToLastEditLocation");
    try std.testing.expectEqual(@as(usize, 2), editor.getSelection().positionLineNumber);
    try wb.commands.execute("workbench.action.navigateBackInEditLocations");
    try std.testing.expectEqual(@as(usize, 1), editor.getSelection().positionLineNumber);
    try wb.commands.execute("workbench.action.navigatePreviousInEditLocations");
    try std.testing.expectEqual(@as(usize, 2), editor.getSelection().positionLineNumber);
    try wb.commands.execute("workbench.action.navigateForwardInNavigationLocations");
    try std.testing.expectEqual(@as(usize, 3), editor.getSelection().positionLineNumber);
    const keys = &wb.context_keys;
    try std.testing.expect(keys.getValue("canNavigateBack").boolean);
    try wb.commands.execute("workbench.action.navigateBack");
    try std.testing.expectEqual(@as(usize, 2), editor.getSelection().positionLineNumber);
    try std.testing.expect(keys.getValue("canNavigateForward").boolean);
    try wb.commands.execute("workbench.action.navigateForward");
    try std.testing.expectEqual(@as(usize, 3), editor.getSelection().positionLineNumber);
}

test "Remaining commands: indentation pick changes model settings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "indent.txt", "alpha");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    const waitForPicker = struct {
        fn run(workbench: *Workbench) !void {
            try std.testing.expect(!workbench.quick_access.isPickOpen());
            for (0..24) |_| {
                if (workbench.quick_access.isPickOpen()) return;
                _ = workbench.window_events.dispatch(std.math.maxInt(i64));
            }
            return error.MissingTabSizePicker;
        }
    }.run;
    try wb.commands.execute("editor.action.indentUsingTabs");
    try waitForPicker(wb);
    const picker = wb.quick_access.inputService().pickerRef();
    try std.testing.expectEqualStrings("4", picker.activeItem().?.id);
    picker.setActiveIndex(1);
    var enter = ui.KeyEvent{ .key = .enter };
    wb.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!editor.model.getOptions().insertSpaces);
    try std.testing.expectEqual(@as(usize, 2), editor.model.getOptions().indentSize);
    try wb.commands.execute("editor.action.changeTabDisplaySize");
    try waitForPicker(wb);
    picker.setActiveIndex(5);
    wb.ui_window.document().dispatchEvent(&enter);
    try std.testing.expectEqual(@as(usize, 6), editor.model.getOptions().tabSize);
    try std.testing.expectEqual(@as(usize, 2), editor.model.getOptions().indentSize);
    try std.testing.expect(!editor.model.getOptions().insertSpaces);
    try wb.commands.execute("editor.action.indentUsingSpaces");
    try waitForPicker(wb);
    picker.setActiveIndex(2);
    wb.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(editor.model.getOptions().insertSpaces);
    try std.testing.expectEqual(@as(usize, 3), editor.model.getOptions().tabSize);
}

test "Remaining commands: find with arguments and match picker navigate live" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "findargs.txt", "one ONE one\none");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    const FindController = @import("../vs/editor/contrib/find/browser/findController.zig").FindController;
    const args = try std.json.parseFromSlice([]const std.json.Value, allocator, "[{\"searchString\":\"one\",\"replaceString\":\"two\",\"isCaseSensitive\":true}]", .{});
    defer args.deinit();
    const argument = @import("../vs/platform/commands/common/commands.zig").CommandArgument;
    try std.testing.expect(try wb.commands.platform.executeWithArgument("editor.actions.findWithArgs", argument.from([]const std.json.Value, &args.value)));
    const controller = editor.getContribution(FindController).?;
    try std.testing.expect(controller.isOpen());
    try std.testing.expect(controller.state.is_replace_revealed);
    try std.testing.expectEqualStrings("one", controller.find_widget.find_input.getValue());
    try std.testing.expectEqualStrings("two", controller.find_widget.replace_input.getValue());
    try std.testing.expectEqual(@as(usize, 3), controller.state.matches_count);
    const keys = &wb.context_keys;
    try std.testing.expect(keys.getValue("findWidgetVisible").boolean);
    try wb.commands.execute("editor.action.goToMatchFindAction");
    const picker = wb.quick_access.inputService().pickerRef();
    try picker.setValue("99");
    try std.testing.expect(picker.validation_message.len != 0);
    try picker.setValue("-1");
    try std.testing.expectEqual(@as(usize, 2), editor.getSelection().positionLineNumber);
    try std.testing.expectEqualStrings("", picker.validation_message);
    var enter = ui.KeyEvent{ .key = .enter };
    wb.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(!wb.quick_access.isOpen());
    try wb.commands.execute("closeFindWidget");
    try std.testing.expect(!keys.getValue("findWidgetVisible").boolean);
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
    const text_files = @import("../vs/workbench/services/textfile/common/textFileService.zig");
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
    const argument = @import("../vs/platform/commands/common/commands.zig").CommandArgument;
    try std.testing.expect(try wb.commands.platform.executeWithArgument("copyRelativeFilePath", argument.from(std.Uri, &uri)));
    const delimiter = if (@import("builtin").os.tag == .windows) "\r\n" else "\n";
    try std.testing.expectEqualStrings("a.txt" ++ delimiter ++ "b.txt", wb.clipboard_service.text.?);
    try wb.commands.execute("workbench.files.action.showActiveFileInExplorer");
    pumpSidebarForTests(wb);
    try std.testing.expectEqual(Focus.sidebar, wb.focus);
    try std.testing.expectEqualStrings("b.txt", wb.explorer.view.?.selectedNode().?.name);
    try wb.commands.execute("copyRelativeFilePath");
    try std.testing.expectEqualStrings("b.txt", wb.clipboard_service.text.?);
}

test "Remaining commands: F6 part cycle and focused view resizing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "layout.txt", "alpha");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.commands.execute("workbench.files.action.focusFilesExplorer");
    try std.testing.expectEqual(Focus.sidebar, wb.focus);
    const width = wb.layout_api.getSize(.sidebar).width;
    try wb.commands.execute("workbench.action.increaseViewSize");
    try std.testing.expect(wb.layout_api.getSize(.sidebar).width > width);
    try wb.commands.execute("workbench.action.decreaseViewSize");
    try std.testing.expectEqual(width, wb.layout_api.getSize(.sidebar).width);
    try wb.commands.execute("workbench.action.focusNextPart");
    try std.testing.expectEqual(Focus.editor, wb.focus);
    try wb.commands.execute("workbench.action.focusPreviousPart");
    try std.testing.expectEqual(Focus.sidebar, wb.focus);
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

test "Remaining commands: symbol peek and open to side use provider targets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "symbol.txt", "definition\nreference\ncall");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    const Fake = struct {
        fn definition(_: *anyopaque, a: Allocator, model: ITextModel, _: Position, _: CancellationToken) ![]languages.LocationLink {
            const links = try a.alloc(languages.LocationLink, 1);
            const range = Range.init(1, 1, 1, 11);
            links[0] = .{ .uri = try std_uri.resourceKey(a, model.uri()), .range = range, .target_selection_range = range };
            return links;
        }
    };
    var context: usize = 0;
    const registration = try wb.language_extensions.features.?.definition_provider.register(.{ .language = "*" }, .{ .context = &context, .provide_definition = Fake.definition });
    defer registration.dispose();
    const editor = wb.activeTab().?.editor;
    const keys = &wb.context_keys;
    const sticky = editor.getContribution(@import("../vs/editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController).?;
    try editor.setCursorPosition(.init(3, 1));
    sticky.onMouseClick(.{ .model_line = 2, .position = .init(2, 1), .end_line = 3, .folding_icon = false, .mods = .{ .ctrl = true }, .button = .left });
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
    const References = @import("../vs/editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController;
    const references = editor.getContribution(References).?;
    try editor.setCursorPosition(Position.init(3, 1));
    try wb.commands.execute("editor.action.peekDefinition");
    try std.testing.expect(references.peek != null);
    try std.testing.expect(keys.getValue("referenceSearchVisible").boolean);
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
    try wb.commands.execute("openReference");
    try std.testing.expect(references.peek == null);
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
    try std.testing.expect(!keys.getValue("referenceSearchVisible").boolean);
    try wb.commands.execute("editor.action.peekDefinition");
    try wb.commands.execute("closeReferenceSearch");
    try std.testing.expect(references.peek == null);
    try std.testing.expect(!keys.getValue("referenceSearchVisible").boolean);
    try editor.setCursorPosition(Position.init(3, 1));
    try wb.commands.execute("editor.action.revealDefinitionAside");
    try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
    try std.testing.expect(wb.activeTab().?.editor != editor);
    try std.testing.expectEqual(@as(usize, 1), wb.activeTab().?.editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
    try wb.commands.execute("editor.action.peekDefinition");
    const other = wb.activeTab().?.editor.getContribution(References).?;
    try std.testing.expect(other != references);
    try std.testing.expect(other.peek != null);
    try std.testing.expect(references.peek == null);
    const preview = other.peek.?.preview.editor;
    var disposed = false;
    _ = try preview.on_will_dispose.listen(&disposed, struct {
        fn closed(_: void, flag: *bool) !void {
            flag.* = true;
        }
    }.closed);
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(disposed);
    try std.testing.expect(references.peek == null);
}

test "Workbench: markdown document links navigate with the open link command" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(
        allocator,
        io,
        &tmp,
        "links.md",
        "# Guide\n\n[requirements](#requirements)\n\n## Requirements\n\nbody\n",
    );
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try eventuallyContributions(workbench);
    try workbench.language_extensions.enable();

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

    const deadline = time_compat.milliTimestamp(io) + 10000;
    var roots: []const outline_mod.TreeElement = &.{};
    while (time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        if (outline.config.tree_data_source) |data_source| {
            roots = data_source.get_roots(data_source.context);
        }
        if (roots.len > 0) break;
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(roots.len > 0);

    try tab.editor.setPosition(.{ .lineNumber = 3, .column = 18 });
    try workbench.commands.execute("editor.action.openLink");

    const navigation_deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < navigation_deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        const selection = tab.editor.getSelection();
        if (selection.positionLineNumber == 5) break;
        time_compat.sleepMillis(io, 1);
    }
    const selection = tab.editor.getSelection();
    try std.testing.expectEqual(@as(usize, 5), selection.positionLineNumber);
}

test "Workbench: markdown validation publishes and clears markers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(
        allocator,
        io,
        &tmp,
        "validate.md",
        "[bad][missing]\n\n# Head\n",
    );
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.ensureConfigurationReady();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
    var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const settings_length = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
    try workbench.setUserSettingsPaths(&.{settings_buffer[0..settings_length]});
    try workbench.language_extensions.enable();

    const tab = workbench.activeTab().?;
    try tab.ensureControllers();
    try std.testing.expectEqualStrings("markdown", tab.editor.languageId());

    const configuration = @import("../vs/platform/configuration/common/configuration.zig");
    try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = true }, configuration.ConfigurationTarget.USER);

    const deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        const stats = workbench.marker_service.getStatistics();
        if (stats.errors + stats.warnings > 0) break;
        time_compat.sleepMillis(io, 1);
    }
    const stats = workbench.marker_service.getStatistics();
    try std.testing.expect(stats.errors + stats.warnings > 0);

    try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = false }, configuration.ConfigurationTarget.USER);
    const clear_deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < clear_deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        const cleared = workbench.marker_service.getStatistics();
        if (cleared.errors + cleared.warnings == 0) break;
        time_compat.sleepMillis(io, 1);
    }
    const cleared = workbench.marker_service.getStatistics();
    try std.testing.expectEqual(@as(usize, 0), cleared.errors + cleared.warnings);
}

test "Workbench: deinit with active markdown diagnostics unregisters marker listener before disposing panel" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "validate_deinit.md", "[bad][missing]\n\n# Head\n");
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.ensureConfigurationReady();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
    var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const settings_length = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
    try workbench.setUserSettingsPaths(&.{settings_buffer[0..settings_length]});
    try workbench.language_extensions.enable();

    const tab = workbench.activeTab().?;
    try tab.ensureControllers();

    const configuration = @import("../vs/platform/configuration/common/configuration.zig");
    try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = true }, configuration.ConfigurationTarget.USER);

    const deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        const stats = workbench.marker_service.getStatistics();
        if (stats.errors + stats.warnings > 0) break;
        time_compat.sleepMillis(io, 1);
    }
    const stats = workbench.marker_service.getStatistics();
    try std.testing.expect(stats.errors + stats.warnings > 0);
}

test "Workbench: watched markdown target change revalidates open document diagnostics" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(
        allocator,
        io,
        &tmp,
        "source.md",
        "[link](./target.md#beta)\n",
    );
    defer allocator.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "target.md", .data = "# Beta\n" });

    var target_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target_length = try tmp.dir.realPath(io, &target_buffer);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    workbench.ensureConfigurationReady();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
    var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const settings_length = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
    try workbench.setUserSettingsPaths(&.{settings_buffer[0..settings_length]});
    try workbench.language_extensions.enable();

    const tab = workbench.activeTab().?;
    try tab.ensureControllers();
    try std.testing.expectEqualStrings("markdown", tab.editor.languageId());

    const configuration = @import("../vs/platform/configuration/common/configuration.zig");
    try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = true }, configuration.ConfigurationTarget.USER);

    // Wait for the initial validation to settle with no markers.
    const initial_deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < initial_deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        const stats = workbench.marker_service.getStatistics();
        if (stats.errors + stats.warnings == 0) break;
        time_compat.sleepMillis(io, 1);
    }
    {
        const stats = workbench.marker_service.getStatistics();
        try std.testing.expectEqual(@as(usize, 0), stats.errors + stats.warnings);
    }

    // Rewrite the linked target's heading and deliver the exact watcher event
    // shape the workspace watcher forwards.
    try tmp.dir.writeFile(io, .{ .sub_path = "target.md", .data = "# Gamma\n" });
    workbench.disk_resource_provider.emitFileChanges(&.{.{
        .type = .UPDATED,
        .resource = target_buffer[0..target_length],
    }});

    const revalidated_deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < revalidated_deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        const stats = workbench.marker_service.getStatistics();
        if (stats.errors + stats.warnings > 0) break;
        time_compat.sleepMillis(io, 1);
    }
    const stats = workbench.marker_service.getStatistics();
    try std.testing.expect(stats.errors + stats.warnings > 0);

    // Clear the owned markers before teardown so closing the Markdown document
    // does not publish into a partially disposed panel part.
    try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = false }, configuration.ConfigurationTarget.USER);
    const clear_deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < clear_deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        const cleared = workbench.marker_service.getStatistics();
        if (cleared.errors + cleared.warnings == 0) break;
        time_compat.sleepMillis(io, 1);
    }
}

test "Workbench: markdown workspace symbols provider answers quick access" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(
        allocator,
        io,
        &tmp,
        "guide.md",
        "# Guide\n\n## Needle Section\n",
    );
    defer allocator.free(path);
    const root = std.fs.path.dirname(path).?;

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setWorkspaceFolders(&.{root});
    try workbench.language_extensions.enable();

    const providers = try workbench.quick_access.workspace_symbols.all(allocator);
    defer allocator.free(providers);
    try std.testing.expect(providers.len >= 1);

    const Harness = struct {
        calls: usize = 0,
        value: anyerror![]const @import("../vs/workbench/contrib/search/common/search.zig").IWorkspaceSymbol = &.{},
        fn ready(context: *anyopaque, result: anyerror![]const @import("../vs/workbench/contrib/search/common/search.zig").IWorkspaceSymbol) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var harness = Harness{};
    const disposable = try providers[0].provide(providers[0].context, arena.allocator(), "Needle", .{ .context = &harness, .complete = Harness.ready });
    defer disposable.dispose();

    const deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        if (harness.calls > 0) break;
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expectEqual(@as(usize, 1), harness.calls);
    const symbols = try harness.value;
    try std.testing.expect(symbols.len >= 1);
    var found = false;
    for (symbols) |symbol| {
        if (std.mem.indexOf(u8, symbol.name, "Needle") != null) found = true;
    }
    try std.testing.expect(found);
}

test "Workbench: markdown find file references command shows workspace references" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const seeded_source = try seedFile(allocator, io, &tmp, "source.md", "[target](./target.md)\n");
    defer allocator.free(seeded_source);
    const seeded_target = try seedFile(allocator, io, &tmp, "target.md", "# Target\n\nbody\n");
    defer allocator.free(seeded_target);
    const source_path = try tmp.dir.realPathFileAlloc(io, "source.md", allocator);
    defer allocator.free(source_path);
    const target_path = try tmp.dir.realPathFileAlloc(io, "target.md", allocator);
    defer allocator.free(target_path);
    const root = std.fs.path.dirname(target_path).?;

    const workbench_window = try TestWindow.init(allocator, io, &.{target_path}, 100, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setWorkspaceFolders(&.{root});
    try workbench.language_extensions.enable();

    const file_references = @import("../extensions/markdown-language-features/src/languageFeatures/fileReferences.zig");
    try std.testing.expect(workbench.commands.get(file_references.id) != null);
    const registration = workbench.commands.getRegistration(file_references.id).?;
    try std.testing.expectEqualStrings("Find File References", registration.descriptor.title);
    try std.testing.expectEqualStrings("Markdown", registration.descriptor.category.?);
    try std.testing.expect(registration.descriptor.precondition != null);

    try workbench.commands.execute(file_references.id);
    const deadline = time_compat.milliTimestamp(io) + 10000;
    while (workbench.symbol_navigation.pending_references == null and time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 1);
    }
    const references = workbench.symbol_navigation.pending_references orelse return error.TestExpectedReferences;
    try std.testing.expectEqual(@as(usize, 1), references.references.len);
    try std.testing.expect(std.mem.endsWith(u8, references.references[0].uri(), "source.md"));
}

test "Workbench: markdown links open beside when configured" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const seeded_source = try seedFile(allocator, io, &tmp, "source.md", "# Source\n\n[target](target.md)\n");
    defer allocator.free(seeded_source);
    const seeded_target = try seedFile(allocator, io, &tmp, "target.md", "# Target\n\nbody\n");
    defer allocator.free(seeded_target);
    const source_path = try tmp.dir.realPathFileAlloc(io, "source.md", allocator);
    defer allocator.free(source_path);
    const target_path = try tmp.dir.realPathFileAlloc(io, "target.md", allocator);
    defer allocator.free(target_path);
    const root = std.fs.path.dirname(source_path).?;

    const workbench_window = try TestWindow.init(allocator, io, &.{source_path}, 100, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setWorkspaceFolders(&.{root});
    workbench.ensureConfigurationReady();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"markdown.links.openLocation\": \"beside\"}\n" });
    var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const settings_length = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
    try workbench.setUserSettingsPaths(&.{settings_buffer[0..settings_length]});
    const configuration = @import("../vs/platform/configuration/common/configuration.zig");
    try workbench.configuration_api.updateValue("markdown.links.openLocation", .{ .string = "beside" }, configuration.ConfigurationTarget.USER);
    try workbench.language_extensions.enable();

    const tab = workbench.activeTab().?;
    try tab.ensureControllers();
    try tab.editor.setPosition(.{ .lineNumber = 3, .column = 12 });

    const initial_groups = workbench.groupCount();
    const target_uri = try std_uri.resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = target_path });
    defer allocator.free(target_uri);
    try workbench.commands.execute("editor.action.openLink");
    const deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        if (workbench.groupCount() > initial_groups and workbench.activeTab() != null) {
            const active_uri = try std_uri.resourceKey(allocator, workbench.activeTab().?.editor.model.uri());
            defer allocator.free(active_uri);
            if (std.mem.eql(u8, active_uri, target_uri)) break;
        }
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(workbench.groupCount() > initial_groups);
    const active_uri = try std_uri.resourceKey(allocator, workbench.activeTab().?.editor.model.uri());
    defer allocator.free(active_uri);
    try std.testing.expectEqualStrings(target_uri, active_uri);
}

test "Workbench: markdown extract rename command opens rename at the definition" {
    try checkMarkdownRename("[link][ref]\n\n[ref]: https://example.com\n", 1, 2, false);
}

test "Workbench: markdown rename reopens its target and converts UTF-16 columns" {
    // The emoji occupies two UTF-16 units but four UTF-8 bytes.
    try checkMarkdownRename("[link][ref]\n\n😀 [link][ref]\n\n[ref]: https://example.com\n", 10, "😀 [link][".len + 1, true);
}

fn checkMarkdownRename(contents: []const u8, character: i64, column: usize, switch_editor: bool) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try seedFile(allocator, io, &tmp, "extract.md", contents);
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.language_extensions.enable();
    const tab = workbench.activeTab().?;
    try tab.ensureControllers();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const uri = try std_uri.resourceKey(scratch, tab.editor.model.uri());
    if (switch_editor) {
        const other = try seedFile(allocator, io, &tmp, "other.txt", "other");
        defer allocator.free(other);
        try workbench.openPath(other);
        try std.testing.expect(workbench.activeTab() != tab);
    }
    var arguments = std.json.Array.init(scratch);
    try arguments.append(.{ .string = try scratch.dupe(u8, uri) });
    var position: std.json.ObjectMap = .empty;
    try position.put(scratch, "line", .{ .integer = 2 });
    try position.put(scratch, "character", .{ .integer = character });
    try arguments.append(.{ .object = position });
    var value: std.json.Value = .{ .array = arguments };
    _ = try workbench.commands.platform.executeWithArgument(
        "vscodeMarkdownLanguageservice.rename",
        @import("../vs/platform/commands/common/commands.zig").CommandArgument.from(std.json.Value, &value),
    );

    const deadline = time_compat.milliTimestamp(io) + 10000;
    while (time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        if (tab.editor.getSelection().positionLineNumber == 3) break;
        time_compat.sleepMillis(io, 1);
    }
    try std.testing.expect(workbench.activeTab() == tab);
    try std.testing.expectEqual(@as(usize, 3), tab.editor.getSelection().positionLineNumber);
    try std.testing.expectEqual(column, tab.editor.getSelection().positionColumn);
}

fn pumpConfigUpdatesForTests(wb: *Workbench) !void {
    const config = wb.configuration orelse return;
    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (config.updates.items.len != 0 or config.update_group.token.load(.acquire) != null) {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (time_compat.milliTimestamp(std.testing.io) >= deadline) return error.TestExpectedOperationCompletion;
        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
    }
    _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
}

fn chooseContextMenuItemWithMods(wb: *Workbench, label: []const u8, mods: ui.Modifiers) !void {
    const service = &wb.context_menu_service;
    try std.testing.expect(service.handleKey(&.{ .key = .home }));
    const count = service.current.?.items.items.len;
    for (0..count) |_| {
        if (service.current.?.popup.?.focusedItem()) |item| {
            if (std.mem.eql(u8, item.label, label)) {
                try std.testing.expect(service.handleKey(&.{ .key = .enter, .mods = mods }));
                return;
            }
        }
        try std.testing.expect(service.handleKey(&.{ .key = .down }));
    }
    return error.TestUnexpectedResult;
}

fn chooseContextMenuSubmenuItem(wb: *Workbench, submenu_label: []const u8, item_label: []const u8) !void {
    const service = &wb.context_menu_service;
    try std.testing.expect(service.handleKey(&.{ .key = .home }));
    const count = service.current.?.items.items.len;
    var opened = false;
    for (0..count) |_| {
        if (service.current.?.popup.?.focusedItem()) |item| {
            if (std.mem.eql(u8, item.label, submenu_label)) {
                try std.testing.expect(service.handleKey(&.{ .key = .right }));
                opened = true;
                break;
            }
        }
        try std.testing.expect(service.handleKey(&.{ .key = .down }));
    }
    if (!opened) return error.TestUnexpectedResult;

    for (0..16) |_| {
        if (service.current.?.popup.?.focusedItem()) |item| {
            if (std.mem.eql(u8, item.label, item_label)) {
                try std.testing.expect(service.handleKey(&.{ .key = .enter }));
                return;
            }
        }
        try std.testing.expect(service.handleKey(&.{ .key = .down }));
    }
    return error.TestUnexpectedResult;
}

test "Workbench: breadcrumbs editor-type dropdown switches between Text Editor and Markdown Preview" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const md_path = try seedFile(allocator, io, &tmp, "notes.md", "# Heading\n\nBody text\n");
    defer allocator.free(md_path);
    const txt_path = try seedFile(allocator, io, &tmp, "plain.txt", "plain text\n");
    defer allocator.free(txt_path);
    const settings_path = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings_path);

    const window = try TestWindow.init(allocator, io, &.{ md_path, txt_path }, 80, 16);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings_path});

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // Activate notes.md (first tab): dropdown renders "Text Editor ⌄" at the right of the breadcrumbs row.
    const pane = wb.activePane().?;
    try pane.activateTab(pane.tabs.items[0]);
    try renderFrame(wb, &out.writer);

    const control = wb.breadcrumbs.getControl(pane).?;
    try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);
    const hit = control.editor_type_hit.?;
    const breadcrumb_y = pane.rect.y.snap() + pane.titleHeight();
    const row_text = try wb.ui_window.grid().rowText(allocator, breadcrumb_y);
    defer allocator.free(row_text);
    try std.testing.expect(std.mem.indexOf(u8, row_text, "Text Editor") != null);

    // Switch to plain.txt: no dropdown is shown.
    try pane.activateTab(pane.tabs.items[1]);
    try renderFrame(wb, &out.writer);
    try std.testing.expect(control.editor_type_label == null);
    try std.testing.expect(control.editor_type_hit == null);

    // Switch back to notes.md and click the dropdown button.
    try pane.activateTab(pane.tabs.items[0]);
    try renderFrame(wb, &out.writer);
    const click = ui.MouseEvent{ .kind = .down, .button = .left, .x = hit.start + 1, .y = breadcrumb_y };
    try std.testing.expect(dispatchDomPointer(wb, &click));
    try std.testing.expect(wb.context_menu_service.current != null);
    // Focus stays away from breadcrumbs bar when opening the editor-type picker.
    try std.testing.expect(wb.focus != .breadcrumbs);

    const menu_items = wb.context_menu_service.current.?.items.items;
    try std.testing.expectEqual(@as(usize, 4), menu_items.len);
    try std.testing.expectEqualStrings("Text Editor", menu_items[0].label);
    try std.testing.expect(menu_items[0].checked);
    try std.testing.expectEqualStrings("Markdown Preview", menu_items[1].label);
    try std.testing.expect(!menu_items[1].checked);
    try std.testing.expectEqual(ui.ContextMenuItemType.separator, menu_items[2].type);
    try std.testing.expectEqual(ui.ContextMenuItemType.submenu, menu_items[3].type);
    try std.testing.expectEqualStrings("Set Default for '*.md'", menu_items[3].label);
    try std.testing.expectEqual(@as(usize, 2), menu_items[3].submenu.len);
    try std.testing.expect(menu_items[3].submenu[0].checked);
    try std.testing.expect(!menu_items[3].submenu[1].checked);

    // Pick Markdown Preview: switches in-place and updates dropdown label.
    try chooseContextMenuItem(wb, "Markdown Preview");
    const md_tab = pane.tabs.items[0];
    try std.testing.expect(md_tab.markdown_preview != null);
    try std.testing.expectEqualStrings("vscode.markdown.preview.editor", md_tab.input.editor_id.?);
    try std.testing.expectEqualStrings("vscode.markdown.preview.editor", wb.context_keys.getValue("activeCustomEditorId").string);
    try std.testing.expectEqualStrings("Markdown Preview", control.editor_type_label.?);

    try renderFrame(wb, &out.writer);
    const preview_row = try wb.ui_window.grid().rowText(allocator, breadcrumb_y);
    defer allocator.free(preview_row);
    try std.testing.expect(std.mem.indexOf(u8, preview_row, "Markdown Preview") != null);

    // Reopen picker: Markdown Preview is now checked.
    const preview_hit = control.editor_type_hit.?;
    const click_preview = ui.MouseEvent{ .kind = .down, .button = .left, .x = preview_hit.start + 1, .y = breadcrumb_y };
    try std.testing.expect(dispatchDomPointer(wb, &click_preview));
    const reopened_items = wb.context_menu_service.current.?.items.items;
    try std.testing.expect(!reopened_items[0].checked);
    try std.testing.expect(reopened_items[1].checked);

    // Pick Text Editor: switches back to source editor.
    try chooseContextMenuItem(wb, "Text Editor");
    try std.testing.expect(md_tab.markdown_preview == null);
    try std.testing.expectEqualStrings("default", md_tab.input.editor_id.?);
    try std.testing.expectEqualStrings("", wb.context_keys.getValue("activeCustomEditorId").string);
    try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);

    // Ctrl+Shift+V (markdown.togglePreview) also updates the dropdown label.
    var toggle_key = ui.KeyEvent{ .key = .{ .char = 'v' }, .mods = .{ .ctrl = true, .shift = true } };
    try std.testing.expect(dispatchWindowKey(wb, &toggle_key));
    try std.testing.expect(md_tab.markdown_preview != null);
    try std.testing.expectEqualStrings("Markdown Preview", control.editor_type_label.?);
    try std.testing.expect(dispatchWindowKey(wb, &toggle_key));
    try std.testing.expect(md_tab.markdown_preview == null);
    try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);
}

test "Workbench: editor-type picker Set Default for '*.md', hiddenEditorTypes, showEditorType and Alt open to side" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const first_md = try seedFile(allocator, io, &tmp, "first.md", "# First\n");
    defer allocator.free(first_md);
    const second_md = try seedFile(allocator, io, &tmp, "second.md", "# Second\n");
    defer allocator.free(second_md);
    const settings_path = try seedFile(allocator, io, &tmp, "settings.json", "{}");
    defer allocator.free(settings_path);

    const window = try TestWindow.init(allocator, io, &.{first_md}, 80, 16);
    defer window.deinit();
    const wb = window.workbench;
    try wb.setUserSettingsPaths(&.{settings_path});

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(wb, &out.writer);

    const pane = wb.activePane().?;
    const control = wb.breadcrumbs.getControl(pane).?;
    const breadcrumb_y = pane.rect.y.snap() + pane.titleHeight();

    // Open picker and choose Set Default for '*.md' -> Markdown Preview.
    const hit1 = control.editor_type_hit.?;
    try std.testing.expect(dispatchDomPointer(wb, &.{ .kind = .down, .button = .left, .x = hit1.start + 1, .y = breadcrumb_y }));
    try chooseContextMenuSubmenuItem(wb, "Set Default for '*.md'", "Markdown Preview");
    try pumpConfigUpdatesForTests(wb);

    try std.testing.expect(pane.tabs.items[0].markdown_preview != null);
    try std.testing.expectEqualStrings("Markdown Preview", control.editor_type_label.?);

    // Opening a second .md file opens directly in Markdown Preview.
    try wb.openPath(second_md);
    const second_tab = pane.activeTab().?;
    try std.testing.expectEqualStrings(second_md, second_tab.editor.path);
    try std.testing.expect(second_tab.markdown_preview != null);
    try std.testing.expectEqualStrings("Markdown Preview", control.editor_type_label.?);

    // Setting workbench.editor.hiddenEditorTypes hides the dropdown only when not active.
    var hidden_arr = std.json.Array.init(allocator);
    defer hidden_arr.deinit();
    try hidden_arr.append(.{ .string = "vscode.markdown.preview.editor" });
    try wb.setUserConfigurationValue("workbench.editor.hiddenEditorTypes", .{ .array = hidden_arr });
    // Still visible because current tab is Markdown Preview.
    try std.testing.expectEqualStrings("Markdown Preview", control.editor_type_label.?);

    // Restore Set Default for '*.md' -> Text Editor.
    try renderFrame(wb, &out.writer);
    const hit2 = control.editor_type_hit.?;
    try std.testing.expect(dispatchDomPointer(wb, &.{ .kind = .down, .button = .left, .x = hit2.start + 1, .y = breadcrumb_y }));
    try chooseContextMenuSubmenuItem(wb, "Set Default for '*.md'", "Text Editor");
    try pumpConfigUpdatesForTests(wb);

    try std.testing.expect(second_tab.markdown_preview == null);
    // Now hidden because current tab is Text Editor and preview is in hiddenEditorTypes.
    try std.testing.expect(control.editor_type_label == null);

    // Clear hiddenEditorTypes -> dropdown returns.
    try wb.setUserConfigurationValue("workbench.editor.hiddenEditorTypes", null);
    try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);

    // breadcrumbs.showEditorType = false hides the dropdown.
    try wb.setUserConfigurationValue("breadcrumbs.showEditorType", .{ .bool = false });
    try std.testing.expect(control.editor_type_label == null);
    try wb.setUserConfigurationValue("breadcrumbs.showEditorType", null);
    try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);

    // Alt-activating Markdown Preview opens it in a side group while keeping Text Editor in original group.
    try second_tab.editor.setSelection(.{ .startLineNumber = 1, .startColumn = 2, .endLineNumber = 1, .endColumn = 5 });
    try renderFrame(wb, &out.writer);
    const hit3 = control.editor_type_hit.?;
    try std.testing.expect(dispatchDomPointer(wb, &.{ .kind = .down, .button = .left, .x = hit3.start + 1, .y = breadcrumb_y }));
    try chooseContextMenuItemWithMods(wb, "Markdown Preview", .{ .alt = true });

    try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
    const side_pane = wb.activePane().?;
    try std.testing.expect(side_pane != pane);
    try std.testing.expect(side_pane.activeTab().?.markdown_preview != null);
    try std.testing.expect(second_tab.markdown_preview == null);
    try std.testing.expectEqualDeep(second_tab.editor.getSelection(), side_pane.activeTab().?.editor.getSelection());
}

test "Workbench: build progress joins matching tasks and handles termination before inactive" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try restoreContributions(wb);
    const changes = &wb.task_host.?.service.?.on_did_state_change;
    const progress = &wb.progress_service;
    const before = progress.tasks.items.len;
    var event = @import("../vs/workbench/contrib/tasks/common/taskService.zig").TaskEvent{ .id = "one", .task = .null, .terminal_id = 1, .kind = .active, .group = .build };
    try changes.fire(event);
    try std.testing.expectEqual(before, progress.tasks.items.len);
    event.has_problem_matchers = true;
    try changes.fire(event);
    event.id = "two";
    try changes.fire(event);
    try std.testing.expectEqual(before + 1, progress.tasks.items.len);
    const task = progress.tasks.items[before];
    try std.testing.expectEqualStrings("Building...", task.text);
    try std.testing.expectEqualStrings("workbench.action.tasks.showTasks", task.command.?);
    event.kind = .inactive;
    try changes.fire(event);
    try std.testing.expectEqual(before + 1, progress.tasks.items.len);
    event.id = "one";
    event.kind = .terminated;
    try changes.fire(event);
    event.kind = .inactive;
    try changes.fire(event);
    try std.testing.expectEqual(before, progress.tasks.items.len);
}

test "Workbench: task status at Restored and one automatic task at Eventually" {
    try checkAutomaticTaskPermission("on", 1, false);
}

test "Workbench: a folder cannot authorize its automatic tasks or override a user opt-out" {
    try checkAutomaticTaskPermission(null, 0, true);
    try checkAutomaticTaskPermission("off", 0, false);
}

fn checkAutomaticTaskPermission(setting: ?[]const u8, expected_runs: usize, expect_prompt: bool) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".minecode/tasks.json",
        .data =
        \\{"version":"2.0.0","tasks":[{"label":"auto","type":"shell","command":"echo auto","runOptions":{"runOn":"folderOpen"}}]}
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecode/settings.json", .data = "{\"task.allowAutomaticTasks\":\"on\"}" });
    const contents = if (setting) |value| try std.fmt.allocPrint(a, "{{\"task.allowAutomaticTasks\":\"{s}\"}}", .{value}) else try a.dupe(u8, "{}");
    defer a.free(contents);
    const settings = try seedFile(a, io, &tmp, "settings.json", contents);
    defer a.free(settings);
    const window = try TestWindow.initWithOptions(a, io, &.{}, 100, 24, .{ .initial_workspace_folders = &.{root} }, null);
    defer window.deinit();
    const wb = window.workbench;
    const service = try wb.task_host.?.getService();
    const previous = service.on_did_state_change.listenerCount();
    try wb.setUserSettingsPaths(&.{settings});
    wb.ensureConfigurationReady();
    const Probe = struct {
        runs: usize = 0,
        fn run(context: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../vs/workbench/contrib/terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
            return null;
        }
    };
    var probe: Probe = .{};
    const real_host = service.host;
    defer service.host = real_host;
    service.host = .{ .context = &probe, .workspace = real_host.workspace, .run_terminal = Probe.run };
    try restoreContributions(wb);
    try std.testing.expectEqual(previous + 1, service.on_did_state_change.listenerCount());
    try std.testing.expectEqual(@as(usize, 0), probe.runs);
    try wb.lifecycle.setPhase(.Eventually);
    try waitForContributions(wb);
    try std.testing.expectEqual(expected_runs, probe.runs);
    try std.testing.expectEqual(expect_prompt, wb.dialog_service.model.dialogs.items.len != 0);
    if (expect_prompt) wb.dialog_service.model.close(null);
    try service.on_did_change_task_config.fire({});
    try std.testing.expectEqual(expected_runs, probe.runs);
    wb.lifecycle.shutdown(.quit);
    try std.testing.expectEqual(previous, service.on_did_state_change.listenerCount());
}

test "Workbench: shutdown disposes Quick Diff while the decorated editor is alive" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "pub fn main() void {}\n" });
    const path = try std.fs.path.join(a, &.{ root, "main.zig" });
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    const editor = wb.activeTab().?.editor;
    try std.testing.expect(wb.quick_diff.instance == null);
    try restoreContributions(wb);
    try std.testing.expect(wb.quick_diff.instance != null);
    try std.testing.expectEqual(@as(usize, 0), editor.lineDecorationsWidth());
    try git_fixture.init(wb);
    try std.testing.expect(editor.lineDecorationsWidth() > 0);
    wb.lifecycle.shutdown(.quit);
    try std.testing.expectEqual(@as(usize, 0), editor.lineDecorationsWidth());
    try std.testing.expect(wb.quick_diff.instance == null);
    try std.testing.expect(wb.core.instantiation_ready);
}

test "Workbench: viewport semantic tokens defer configuration reads on scroll" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "viewport.txt", .data = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "viewport.txt", a);
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 80, 12);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    const editor = wb.activeTab().?.editor;
    const viewport = editor.getContribution(@import("../vs/editor/contrib/semanticTokens/browser/viewportSemanticTokens.zig").ViewportSemanticTokensContribution).?;
    const feature = viewport.services.?.document;
    const previous = feature.configuration.?;
    try std.testing.expect(viewport.model == editor.model);
    const config = @import("../vs/platform/configuration/common/configuration.zig");
    const Model = @import("../vs/editor/common/model/textModel.zig").TextModel;
    const Probe = struct {
        delegate: @TypeOf(previous),
        calls: usize = 0,
        fn get(context: *anyopaque, model: *Model, key: []const u8) ?*const config.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            return self.delegate.getValue(model, key);
        }
        fn update(context: *anyopaque, model: *Model, key: []const u8, value: ?config.Value, target: ?config.ConfigurationTarget) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try self.delegate.updateValue(model, key, value, target);
        }
    };
    var probe = Probe{ .delegate = previous };
    feature.configuration = .{ .context = &probe, .get_value = Probe.get, .update_value = Probe.update };
    defer feature.configuration = previous;
    viewport.timer.cancel();
    try std.testing.expect(editor.setScrollTop(5));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    const deadline = viewport.timer.at orelse return error.ExpectedViewportDeadline;
    for (0..1000) |_| {
        if (viewport.timer.at == null) break;
        _ = wb.window_events.dispatch(deadline);
    }
    try std.testing.expect(viewport.timer.at == null);
    try std.testing.expect(probe.calls > 0);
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
        fn open(ctx: *anyopaque, target: @import("../vs/workbench/services/host/browser/host.zig").WindowTarget) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expectEqualStrings(self.expected, target.file);
            self.called = true;
        }
    };
    const full_path = try @import("../vs/workbench/services/textfile/common/textFileService.zig").absolutePath(a, io, first);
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

    const encoded_path = try @import("../vs/workbench/services/textfile/common/textFileService.zig").absolutePath(a, io, utf16);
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
    const picker = wb.quick_access.inputService().pickerRef();
    try wb.commands.execute("explorer.newFolder");
    try picker.setValue("nested");
    picker.accept();
    try wb.bulk_edit_service.file_jobs.await(wb.window_events.io);
    pumpSidebarForTests(wb);
    var nested = try tmp.dir.openDir(io, "nested", .{});
    defer nested.close(io);
    try wb.commands.execute("explorer.newFile");
    try picker.setValue("new.txt");
    picker.accept();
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

test "Workbench: language hover preserves provider content and copies only the selected part" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const HoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    const Provider = struct {
        contents: []const languages.IMarkdownString,
        fn provide(context: *anyopaque, _: ITextModel, _: Position, _: CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .range = Range.init(1, 1, 1, 5), .contents = self.contents };
        }
    };
    const Find = struct {
        fn node(root: *ui.Node, attribute: []const u8, value: []const u8) ?*ui.Node {
            if (root.getAttribute(attribute)) |actual| if (std.mem.eql(u8, actual, value)) return root;
            var child = root.firstChild();
            while (child) |next| : (child = next.nextSibling()) if (node(next, attribute, value)) |found| return found;
            return null;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "hover-provider.zig", "type\n");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 100, 26);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    const editor = wb.activeTab().?.editor;
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    try editor.setCursorPosition(Position.init(1, 2));
    const controller = editor.getContribution(HoverController).?;
    try std.testing.expect(!wb.language_extensions.features.?.hover_provider.has(editor.model));
    try std.testing.expect(try wb.commands.platform.execute("editor.action.showHover"));
    try std.testing.expect(!controller.isVisible());
    controller.hideContentHover();

    // The exact markdown payload returned by ZLS 0.17.0 for a Zig type keyword.
    var zls: Provider = .{ .contents = &.{.{ .value = "```zig\ntype\n```\n```zig\n(type)\n```" }} };
    const registration = try wb.language_extensions.features.?.hover_provider.register(.{ .language = "zig" }, .{ .context = &zls, .provide_hover = Provider.provide });
    defer registration.dispose();
    try std.testing.expect(try wb.commands.platform.execute("editor.action.showHover"));
    const widget = controller.widget().widget;
    const rendered = widget.rendered orelse return error.MissingZlsHover;
    try std.testing.expectEqual(@as(usize, 1), rendered.parts.len);
    try std.testing.expectEqual(@as(usize, 0), rendered.status_bar.actions.items.len);
    const first_content = rendered.parts[0].accessible_content;
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, first_content, "type"));
    try std.testing.expect(std.mem.indexOf(u8, first_content, "Other") == null);
    try renderFrame(wb, &frame.writer);
    var root = widget.root orelse return error.MissingHoverRoot;
    var part = Find.node(root, "data-hover-part", "0") orelse return error.MissingHoverPart;
    var copy = Find.node(part, "data-hover-copy", "true") orelse return error.MissingCopyButton;
    try std.testing.expectEqual(.hidden, copy.computedStyle().visibility);
    _ = part.ownerDocument().setHoverTarget(part);
    var click: ui.MouseEvent = .{ .kind = .click, .button = .left, .x = 0, .y = 0 };
    copy.ownerDocument().dispatchMouse(copy, &click);
    try std.testing.expectEqualStrings(first_content, wb.clipboard_service.text orelse return error.NoClipboardAfterPointerCopy);

    controller.hideContentHover();
    var extra: Provider = .{ .contents = &.{.{ .value = "Second provider documentation" }} };
    const extra_registration = try wb.language_extensions.features.?.hover_provider.register(.{ .language = "zig" }, .{ .context = &extra, .provide_hover = Provider.provide });
    defer extra_registration.dispose();
    try std.testing.expect(try wb.commands.platform.execute("editor.action.showHover"));
    try renderFrame(wb, &frame.writer);
    const multi = widget.rendered orelse return error.MissingMultipleProviderHover;
    try std.testing.expectEqual(@as(usize, 2), multi.parts.len);
    try std.testing.expectEqual(@as(usize, 0), multi.status_bar.actions.items.len);
    controller.widget().focusHoverPartWithIndex(1);
    try renderFrame(wb, &frame.writer);
    root = widget.root orelse return error.MissingHoverRoot;
    part = Find.node(root, "data-hover-part", "1") orelse return error.MissingHoverPart;
    copy = Find.node(part, "data-hover-copy", "true") orelse return error.MissingCopyButton;
    try std.testing.expectEqual(.visible, copy.computedStyle().visibility);
    try std.testing.expect(part.ownerDocument().focus(part));
    _ = part.ownerDocument().dispatchKey(.tab, .{});
    try std.testing.expectEqual(copy, part.ownerDocument().activeElement().?);
    _ = copy.ownerDocument().dispatchKey(.enter, .{});
    try std.testing.expectEqualStrings(multi.parts[1].accessible_content, wb.clipboard_service.text orelse return error.NoClipboardAfterKeyboardCopy);
    try std.testing.expect(!std.mem.eql(u8, multi.parts[0].accessible_content, wb.clipboard_service.text.?));
}

test "Workbench: markdown selection in rendered preview copies only rendered text" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "selection-preview.md", "Hello **world**!\n\nSecond line.");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    try wb.markdown_previews.openDynamicPreview(true);
    const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 7, .y = 0 };
    var move: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = 12, .y = 0 };
    var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = 12, .y = 0 };
    _ = preview.handleMouse(&down);
    _ = preview.handleMouse(&move);
    _ = preview.handleMouse(&up);
    try renderFrame(wb, &frame.writer);
    try std.testing.expectEqual(preview, terminal_markdown_preview.fromTab(wb.activeTab().?).?);
    const copy: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    try std.testing.expectEqual(preview.body.element, wb.ui_window.document().focusedElement());
    try std.testing.expect(dispatchWindowKey(wb, &copy));
    try std.testing.expectEqualStrings("world", wb.clipboard_service.text.?);
    const grid = wb.ui_window.grid();
    const origin = preview.body.element.?.boundingRect();
    try std.testing.expect(grid.bg[grid.index(origin.x.snap() + 7, origin.y.snap())] != grid.bg[grid.index(origin.x.snap() + 6, origin.y.snap())]);
    // A later plain click collapses the selection.
    down.x = 1;
    _ = preview.handleMouse(&down);
    up.x = 1;
    _ = preview.handleMouse(&up);
    try std.testing.expect(!preview.selection.selection.nonempty());
}

test "Workbench: markdown selection in hover excludes controls and copies partial text" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const HoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    const Provider = struct {
        fn provide(_: *anyopaque, _: ITextModel, _: Position, _: CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
            return .{ .range = Range.init(1, 1, 1, 5), .contents = &.{.{ .value = "Hello **world**!" }} };
        }
    };
    const Find = struct {
        fn row(root: *ui.Node) ?*ui.Node {
            if (root.isSelectableTextRow()) return root;
            var child = root.firstChild();
            while (child) |node| : (child = node.nextSibling()) if (row(node)) |found| return found;
            return null;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(a, io, &tmp, "selection-hover.zig", "type\n");
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 100, 26);
    defer window.deinit();
    const wb = window.workbench;
    try wb.language_extensions.enable();
    var provider: u8 = 0;
    const registration = try wb.language_extensions.features.?.hover_provider.register(.{ .language = "zig" }, .{ .context = &provider, .provide_hover = Provider.provide });
    defer registration.dispose();
    const editor = wb.activeTab().?.editor;
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try renderFrame(wb, &frame.writer);
    try editor.setCursorPosition(Position.init(1, 2));
    try std.testing.expect(try wb.commands.platform.execute("editor.action.showHover"));
    try renderFrame(wb, &frame.writer);
    const controller = editor.getContribution(HoverController).?;
    const widget = controller.widget().widget;
    const row = Find.row(widget.root.?) orelse return error.MissingSelectableMarkdownRow;
    const x = row.boundingRect().x.snap();
    const y = row.boundingRect().y.snap();
    const Clicks = struct {
        count: usize = 0,
        fn record(context: ?*anyopaque, _: *ui.MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
        }
        fn stop(_: ?*anyopaque, event: *ui.MouseEvent) void {
            event.preventDefault();
            event.stopPropagation();
        }
    };
    var clicks = Clicks{};
    // A widget can own the press and still act on click, as Sticky Scroll
    // and the suggestion details affordance do.
    try widget.root.?.addEventListener(.{ .mouse_down = Clicks.stop });
    try widget.root.?.addEventListener(.{ .context = &clicks, .capture = true, .click = Clicks.record });
    inline for (.{ .down, .up }) |kind| {
        try dispatchWindowPointer(wb, .{ .kind = kind, .button = .left, .x = x + 6, .y = y });
    }
    try std.testing.expectEqual(@as(usize, 1), clicks.count);
    try std.testing.expect(widget.root.?.removeEventListener(.{ .mouse_down = Clicks.stop }));
    var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = x + 6, .y = y };
    row.ownerDocument().dispatchMouse(row, &down);
    // The default selection action must still see the original text row.
    try std.testing.expect(down.target == row);
    var move: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = x + 11, .y = y };
    row.ownerDocument().dispatchMouse(row, &move);
    var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = x + 11, .y = y };
    row.ownerDocument().dispatchMouse(row, &up);
    try std.testing.expect(widget.root.?.hasTextSelection());
    try renderFrame(wb, &frame.writer);
    try std.testing.expect(controller.isVisible());
    const current = Find.row(widget.root.?) orelse return error.MissingSelectableMarkdownRow;
    try std.testing.expect(current.textSelection() != null);
    var copy: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    try wb.activeTab().?.handleEditorKey(&copy, 0, null);
    try std.testing.expect(copy.default_prevented);
    try std.testing.expectEqualStrings("world", wb.clipboard_service.text.?);
    try std.testing.expect(editor.getSelection().isEmpty());
}

test "Workbench: quick pick input is painted with the side bar hidden" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(io, "first.txt", .{});
    try file.writeStreamingAll(io, "first");
    file.close(io);
    file = try tmp.dir.createFile(io, "second.txt", .{});
    try file.writeStreamingAll(io, "second");
    file.close(io);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setWorkspaceFolders(&.{root});
    try workbench.initSidebar(root);
    pumpSidebarForTests(workbench);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try renderFrame(workbench, &out.writer);
    try workbench.toggleSidebar();
    try renderFrame(workbench, &out.writer);
    try std.testing.expect(!workbench.geometry().sidebarShown());

    var ctrl_p = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    _ = try workbench.ensureGlobalService();
    workbench.ui_window.document().dispatchEvent(&ctrl_p);
    try std.testing.expect(ctrl_p.default_prevented);
    try std.testing.expect(workbench.isQuickAccessOpen());
    const picker = workbench.quick_access.controller.pickerRef();
    try picker.setValue("second.txt");
    var guard: usize = 0;
    while (picker.rows.items.len == 0 and guard < 2000) : (guard += 1) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (picker.rows.items.len == 0) time_compat.sleepMillis(std.testing.io, 1);
    }
    try renderFrame(workbench, &out.writer);

    // Hiding the side bar widens the editor but must not move the picker's
    // input row above the overlay's rounded frame.
    const layout = workbench.quick_access.widget.layout;
    const input_row_index = layout.y + layout.inset + layout.header_rows;
    const input_row = try workbench.ui_window.grid().rowText(allocator, input_row_index);
    defer allocator.free(input_row);
    try std.testing.expect(std.mem.indexOf(u8, input_row, "second.txt") != null);
}

test "Workbench: shared folder trust resolves once and detaches cancelled callers" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    const Subscriber = struct {
        choice: ?usize = null,
        completed: usize = 0,
        disposed: usize = 0,
        fn complete(ctx: *anyopaque, choice: ?usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.choice = choice;
            self.completed += 1;
        }
        fn dispose(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.disposed += 1;
        }
        fn handler(self: *@This()) @import("../vs/platform/dialogs/common/dialogs.zig").PromptHandler {
            return .{ .context = self, .complete = complete, .dispose = dispose };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buf);
    const path = buf[0..n];
    var first = Subscriber{};
    var second = Subscriber{};
    const handle = try wb.trust_request_api.requestResourcesTrust(path, null, first.handler());
    _ = try wb.trust_request_api.requestResourcesTrust(path, "Open repository", second.handler());
    try std.testing.expectEqual(1, wb.dialog_service.model.dialogs.items.len);
    handle.cancel();
    try std.testing.expectEqual(1, first.disposed);
    try std.testing.expectEqual(0, first.completed);
    wb.dialog_service.model.close(0);
    try std.testing.expectEqual(0, second.choice.?);
    try std.testing.expectEqual(1, second.completed);
    try std.testing.expectEqual(1, second.disposed);
    try std.testing.expectEqual(0, wb.trust_requests.pending.count());
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(try wb.trust_requests.management.isTrustedPath(arena.allocator(), path));
    wb.lifecycle.shutdown(.quit);
    try std.testing.expectEqual(0, wb.trust_request_api.on_did_initiate_resources_trust_request.listenerCount());
}

test "Workbench: terminal suggest requests belong to each terminal and detach on close" {
    const api = @import("../vs/workbench/contrib/terminalContrib/suggest/browser/terminalCompletionService.zig");
    const Suggest = @import("../vs/workbench/contrib/terminalContrib/suggest/browser/terminal.suggest.contribution.zig").TerminalSuggestContribution;
    const Instance = @import("../vs/workbench/contrib/terminal/browser/terminalInstance.zig").TerminalInstance;
    const Proxy = @import("../vs/workbench/contrib/terminal/browser/terminalProcessExtHostProxy.zig");
    const Request = struct {
        pending: ?api.Results = null,
        disposed: bool = false,
        fn provide(ctx: *anyopaque, _: *Instance, _: []const u8, _: usize, result: api.Results) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.pending = result;
        }
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.pending = null;
        }
        fn dispose(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(self.pending == null);
            self.disposed = true;
        }
        fn reply(self: *@This()) bool {
            const result = self.pending orelse return false;
            self.pending = null;
            result.accept(result.context, &.{});
            return true;
        }
    };
    const Provider = struct {
        requests: [2]Request = .{ .{}, .{} },
        count: usize = 0,
        fn create(context: *anyopaque) !api.Session {
            const self: *@This() = @ptrCast(@alignCast(context));
            const request = &self.requests[self.count];
            self.count += 1;
            return .{ .service = .{ .context = request, .provide = Request.provide, .cancel_fn = Request.cancel }, .disposable = .{ .context = request, .disposeFn = Request.dispose } };
        }
        fn process(_: *anyopaque, _: usize, _: Proxy.Request) !void {}
    };
    var provider = Provider{};
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
    defer window.deinit();
    const wb = window.workbench;
    const service = try wb.terminal_controller.ensureService();
    const host = Proxy.Host{ .context = &provider, .request = Provider.process };
    const a = try service.createExtensionTerminal(.{ .extension_pty = host, .name = "A" });
    const b = try service.createExtensionTerminal(.{ .extension_pty = host, .name = "B" });
    const first = a.getContribution(Suggest) orelse return error.MissingTerminalContribution;
    const second = b.getContribution(Suggest) orelse return error.MissingTerminalContribution;
    try std.testing.expect(first != second);
    const registration = try wb.terminal_controller.suggest.service.registerTerminalCompletionProvider(.{ .context = &provider, .create = Provider.create });
    try std.testing.expectEqual(0, provider.count);
    a.emulator.feed("\x1b]133;A\x07$ \x1b]133;B\x07git");
    b.emulator.feed("\x1b]133;A\x07$ \x1b]133;B\x07ls");
    try first.requestCompletions();
    try second.requestCompletions();
    try std.testing.expectEqual(2, provider.count);
    try std.testing.expect(provider.requests[0].pending != null);
    try std.testing.expect(provider.requests[1].pending != null);
    try std.testing.expect(service.disposePanelInstance(a.id, .user));
    try std.testing.expect(provider.requests[0].disposed);
    try std.testing.expect(!provider.requests[0].reply());
    try std.testing.expect(provider.requests[1].pending != null);
    registration.dispose();
    try std.testing.expect(provider.requests[1].disposed);
    try std.testing.expect(!provider.requests[1].reply());
    try std.testing.expectEqual(second, b.getContribution(Suggest).?);
}

test "Workbench: reopening an editor stores pane options and visibility follows the part" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try seedFile(allocator, io, &tmp, "pane_lifecycle_options.txt", "one\ntwo\nthree\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 80, 12);
    defer window.deinit();
    const wb = window.workbench;
    const tab = wb.activeTab().?;
    try std.testing.expect(tab.visible);
    try std.testing.expect(tab.options != null);
    try std.testing.expectEqual(true, tab.options.?.pinned.?);

    try wb.openPathWithOptions(path, .{ .selection_model = Range.init(2, 1, 2, 3) });
    try std.testing.expectEqual(tab, wb.activeTab().?);
    try std.testing.expect(tab.options.?.selection != null);
    try std.testing.expectEqual(@as(usize, 2), tab.options.?.selection.?.startLineNumber);
    try std.testing.expectEqual(@as(usize, 1), tab.options.?.selection.?.startColumn);
    try std.testing.expectEqual(@as(usize, 3), tab.options.?.selection.?.endColumn);

    try wb.part.setVisible(false);
    try std.testing.expect(!tab.visible);
    try wb.part.setVisible(true);
    try std.testing.expect(tab.visible);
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
    const query = wb.list_search_controller.label.node.?.firstChild().?.nextSibling().?;
    try std.testing.expect(wb.ui_window.document().focusedElement() == query);
    try std.testing.expect(wb.ui_window.document().text_cursor.?.owner == query);
    const caret = terminal_workbench.cursorCell(wb) orelse return error.MissingSearchCursor;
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

test "Workbench: GitHub publish reports a missing folder without starting a terminal" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.commands.execute("github.publish");
    const hint = wb.statusbar.model().findEntry("workbench.hint").?;
    try std.testing.expectEqualStrings("Open a folder to publish to GitHub", hint.item.text());
}

test "Workbench: Git diff reads the resolved working document without a file tab" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "working.txt", .data = "old\x00binary" });
    const path = try std.fs.path.join(allocator, &.{ root, "working.txt" });
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
    defer window.deinit();
    const wb = window.workbench;
    try wb.initSidebar(root);
    pumpSidebarForTests(wb);
    try git_fixture.init(wb);

    // Only the resolver holds a text document. A disk read would encounter
    // binary content and fail the comparison with the empty side.
    const uri = std.Uri{ .scheme = "file", .path = .{ .raw = path } };
    var reference = try wb.text_model_api.createModelFromText(uri, path, "live text\n", null, false);
    defer reference.dispose();
    try std.testing.expect(wb.findOpenInput(path) == null);
    try wb.openDiff(path, .empty, .working);
    try pumpDiffForTests(wb);
    const tab = wb.activeTab() orelse return error.MissingWorkingDiff;
    const diff = tab.diff orelse return error.MissingWorkingDiff;
    try std.testing.expectEqual(reference.object.textEditorModel, diff.widget.modified_editor.model);
    try expectLine(diff.widget.modified_editor.model, 1, "live text");
}

test "Workbench: copying a terminal editor opens an independent session in the target group" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const window = try TestWindow.init(allocator, io, &.{}, 120, 28);
    defer window.deinit();
    const wb = window.workbench;
    const service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
    try wb.terminal_controller.attachService(service);
    wb.commands.execute(terminal_ids.new) catch |err| switch (err) {
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };
    const instance = service.active().?;
    try wb.commands.execute(terminal_ids.move_to_editor);
    const source = wb.activePane().?;
    const original = source.activeTab().?;
    const target = try wb.part.addGroup(source, .RIGHT);
    const copy = try target.copyEditor(original, .{ .pinned = true }, wb.group_actions.transfer.copy);
    try std.testing.expectEqual(copy, target.activeTab().?);
    try std.testing.expectEqual(original, source.activeTab().?);
    const Input = @import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput;
    try std.testing.expect(Input.instanceOf(copy.input).? != instance);
    try std.testing.expectEqual(2, wb.terminal_controller.count());
    try wb.group_actions.closeEditor(target, copy);
    try std.testing.expectEqual(1, wb.terminal_controller.count());
    try std.testing.expectEqual(instance, Input.instanceOf(original.input).?);
}
