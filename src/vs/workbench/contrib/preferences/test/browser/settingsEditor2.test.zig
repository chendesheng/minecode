// Port of the SettingsEditor2 view harness in
// `src/vs/workbench/contrib/preferences/test/browser/settingsEditor2.test.ts`.
// The terminal view mounts its DOM under a test-owned `ui.Window`; the tests
// read the presented grid after `Window.paintFrame`.
const std = @import("std");
const ui = @import("ui");
const configuration = @import("../../../../../platform/configuration/common/configuration.zig");
const registry_mod = @import("../../../../../platform/configuration/common/configurationRegistry.zig");
const preferencesModels = @import("../../../../services/preferences/common/preferencesModels.zig");
const preferencesEditorInput = @import("../../../../services/preferences/common/preferencesEditorInput.zig");
const editor_service = @import("../../../../services/editor/common/editorService.zig");
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const editor_common = @import("../../../../common/editor.zig");
const event = @import("../../../../../base/common/event.zig");
const SettingsEditor2 = @import("../../browser/settingsEditor2.zig").SettingsEditor2;

const ConfigStub = struct {
    fn get(_: *anyopaque, _: []const u8) ?*const configuration.Value {
        return null;
    }

    fn inspect(_: *anyopaque, _: []const u8, _: configuration.Overrides) configuration.ConfigurationValue {
        return .{};
    }
};

const EditorStub = struct {
    fn pane(_: *anyopaque) ?editor_common.IVisibleEditorPane {
        return null;
    }
    fn active(_: *anyopaque) ?*EditorInput {
        return null;
    }
    fn open(_: *anyopaque, _: []const u8, _: editor_service.OpenOptions) !void {}
    fn requestOpen(_: *anyopaque, _: []const u8, _: editor_service.OpenOptions, _: editor_service.EditorTarget) !void {}
    fn getEditors(_: *anyopaque, allocator: std.mem.Allocator) ![]editor_service.IEditorIdentifier {
        return allocator.alloc(editor_service.IEditorIdentifier, 0);
    }
    fn replace(_: *anyopaque, _: []const editor_service.EditorReplacement, _: editor_common.GroupIdentifier) !void {}
};

fn rowText(allocator: std.mem.Allocator, window: *ui.Window, row: usize) ![]u8 {
    return window.grid().rowText(allocator, row);
}

fn containsAnyRow(allocator: std.mem.Allocator, window: *ui.Window, needle: []const u8) !bool {
    for (0..window.grid().rows) |row| {
        const text = try rowText(allocator, window, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, needle) != null) return true;
    }
    return false;
}

test "SettingsEditor2: mounted pane renders, scrolls and detaches through the owning window" {
    const allocator = std.testing.allocator;
    var registry = try registry_mod.ConfigurationRegistry.init(allocator);
    defer registry.deinit();

    var keys: [24][32]u8 = undefined;
    var descriptions: [24][48]u8 = undefined;
    var properties: [24]registry_mod.PropertySchema = undefined;
    for (&properties, 0..) |*property, index| {
        const key = std.fmt.bufPrint(&keys[index], "editor.setting{d}", .{index}) catch unreachable;
        const description = std.fmt.bufPrint(&descriptions[index], "Controls setting number {d}.", .{index}) catch unreachable;
        property.* = .{
            .key = key,
            .value_type = "number",
            .default = .{ .integer = @intCast(index) },
            .description = description,
        };
    }
    try registry.registerConfigurationNode(.{
        .id = "editor",
        .title = "Text Editor",
        .order = 1,
        .properties = &properties,
    });

    const defaults = try preferencesModels.DefaultSettings.init(allocator, registry);
    defer defaults.deinit();
    const model = try preferencesModels.Settings2EditorModel.init(allocator, defaults, false);
    defer model.deinit();

    var config_context: u8 = 0;
    const config_api = configuration.IConfigurationService{
        .context = &config_context,
        .get_value = ConfigStub.get,
        .inspect_fn = ConfigStub.inspect,
    };

    var on_active_change = event.Emitter(?*EditorInput).init(allocator);
    defer on_active_change.deinit();
    var on_visible_change = event.Emitter(void).init(allocator);
    defer on_visible_change.deinit();
    var on_close = event.Emitter(editor_service.IEditorCloseEvent).init(allocator);
    defer on_close.deinit();
    var editor_context: u8 = 0;
    const editors_api = editor_service.IEditorService{
        .context = &editor_context,
        .active_editor_pane_fn = EditorStub.pane,
        .active_editor_fn = EditorStub.active,
        .open_editor_fn = EditorStub.open,
        .request_open_editor = EditorStub.requestOpen,
        .get_editors = EditorStub.getEditors,
        .replace_editors = EditorStub.replace,
        .on_did_active_editor_change = &on_active_change,
        .on_did_visible_editors_change = &on_visible_change,
        .on_did_close_editor = &on_close,
    };

    const input = try preferencesEditorInput.SettingsEditor2Input.init(allocator, model, config_api, null, editors_api);
    defer input.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 12 });
    defer window.deinit();
    const root = try window.document().createElement(.div);
    window.document().setRoot(root);

    const pane = try SettingsEditor2.init(allocator, std.testing.io, input, null);
    var disposed = false;
    defer if (!disposed) pane.deinit();
    try pane.mount(root);
    try pane.paint(0, 0, 60, 12);
    try window.paintFrame();

    try std.testing.expect(try containsAnyRow(allocator, &window, "Search settings"));
    try std.testing.expect(try containsAnyRow(allocator, &window, "Text Editor"));
    try std.testing.expect(try containsAnyRow(allocator, &window, "Setting0"));

    // Search through the mounted search input; the deadline/search result is
    // flushed before the tree receives focus.
    try pane.search_box.setValue("setting");
    _ = try pane.handleKey(&.{ .key = .tab });
    try std.testing.expect(pane.searchFocused() == false);
    try std.testing.expect(pane.rows.items.len > 10);

    try pane.paint(0, 0, 60, 12);
    try window.paintFrame();
    const before_scroll = try rowText(allocator, &window, 2);
    defer allocator.free(before_scroll);
    for (0..3) |_| _ = try pane.handleKey(&.{ .key = .page_down });
    try std.testing.expect(pane.scroll_top > 0);
    try pane.paint(0, 0, 60, 12);
    try window.paintFrame();
    const after_scroll = try window.grid().rowText(allocator, 2);
    defer allocator.free(after_scroll);
    try std.testing.expect(!std.mem.eql(u8, before_scroll, after_scroll));

    // A width change rebuilds the row projection and repaints in place.
    try pane.paint(0, 0, 40, 12);
    try window.paintFrame();
    try std.testing.expectEqual(@as(usize, 40), pane.width);
    try std.testing.expect(try containsAnyRow(allocator, &window, "setting"));

    pane.deinit();
    disposed = true;
    try window.paintFrame();
    for (0..12) |row| {
        const text = try window.grid().rowText(allocator, row);
        defer allocator.free(text);
        try std.testing.expectEqual(@as(usize, 0), std.mem.trim(u8, text, " ").len);
    }
}

/// These cases mount the real editor using the TUI root's desktop factory.
pub fn Tests(comptime Host: type, comptime createView: anytype) type {
    const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
    const Workbench = Host.TerminalWorkbench;
    const TestWindow = fixture.TestWindow(Workbench, createView);
    const seedFile = fixture.seedFile;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const dispatchCapturedPointer = TestWindow.dispatchCapturedPointer;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    const renderFrame = Host.renderFrame;
    const cursorCell = Host.cursorCell;
    const settings_editor = @import("../../browser/settingsEditor2.zig");
    const color_utils = @import("../../../../../platform/theme/common/colorUtils.zig");
    const editor_options = @import("../../../../../editor/common/config/editorOptions.zig");
    const theme_colors_mod = @import("../../../../browser/themeColors.zig");
    return struct {
        fn dispatchSettingsPointer(pane: *SettingsEditor2, sample: *const ui.MouseEvent) !bool {
            const window = pane.body.?.ownerDocument().defaultView().?;
            var mouse = sample.*;
            mouse.x += pane.origin_x;
            mouse.y += pane.origin_y;
            const changed = try window.dispatchMouseAt(&mouse);
            return changed or mouse.default_prevented or mouse.propagation_stopped;
        }

        fn paintSettingsPane(workbench: *Workbench, pane: *SettingsEditor2, width: usize, height: usize) !void {
            const window = workbench.ui_window;
            try workbench.resize(width, height);
            // Isolated Settings tests use the entire active layer as their viewport.
            try pane.mount(workbench.part.modal.backdrop orelse workbench.layout.main_container.?);
            try pane.paint(0, 0, width, height);
            try window.paintFrame();
        }

        test "Workbench: Settings modal routes clicks and Escape over an empty group" {
            const a = std.testing.allocator;
            const window = try TestWindow.init(a, std.testing.io, &.{}, 140, 40);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{});
            const main = wb.activePane().?;
            var keys = try ui.input.decodeKeys(a, "\x1b[44;5u");
            defer keys.deinit(a);
            try std.testing.expectEqual(1, keys.items.len);
            try std.testing.expect(dispatchWindowKey(wb, &keys.items[0]));
            const view = wb.part.modal.view orelse return error.MissingModal;
            try std.testing.expect(wb.context_keys.getValue("editorPartModal").boolean);
            // A queued key belongs to the new search field before its first paint.
            const settings = settings_editor.fromTab(wb.activeTab().?).?;
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .char = 'z' } }));
            try std.testing.expectEqualStrings("z", settings.search_box.getValue());
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .backspace }));
            try std.testing.expectEqualStrings("", settings.search_box.getValue());
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const header = wb.part.modal.header orelse return error.MissingHeader;
            try std.testing.expect(header.label.hasClass(@import("../../../../browser/workbenchCss.zig").modal_editor.Class.modal_editor_title));
            const title = wb.part.modal.bounds;
            const grid = wb.ui_window.grid();
            const label = grid.index(title.x + 2, title.y);
            try std.testing.expectEqual(@as(u32, 'S'), grid.cluster[label]);
            try std.testing.expect(grid.attrs[label] & ui.cell.Attr.bold != 0);
            try std.testing.expectEqual(@as(u32, '×'), grid.cluster[grid.index(title.x + title.width - 2, title.y)]);
            const search_row = try grid.rowText(a, view.rect.y.snap());
            defer a.free(search_row);
            try std.testing.expect(std.mem.indexOf(u8, search_row, "Search settings") != null);
            try std.testing.expect(grid.cluster[grid.index(view.rect.right().snap() - 2, view.rect.y.snap())] > ' ');
            const caret = cursorCell(wb) orelse return error.MissingSearchCursor;
            try std.testing.expectEqual(view.rect.y.snap(), caret.row);
            try std.testing.expect(caret.col >= view.rect.x.snap() and caret.col < view.rect.right().snap());
            const click = ui.MouseEvent{ .kind = .down, .button = .left, .x = view.rect.x.snap() + 4, .y = view.rect.y.snap() };
            try dispatchWindowPointer(wb, click);
            try std.testing.expectEqual(view, wb.part.modal.view.?);
            const input = settings.search_box.currentNode() orelse return error.MissingSearchInput;
            try std.testing.expectEqual(input, wb.ui_window.document().focusedElement() orelse return error.MissingSearchFocus);
            const bounds = view.dom.?.editor_container.boundingRect();
            try std.testing.expectEqual(4, click.x - bounds.x.snap());
            try std.testing.expectEqual(0, click.y - bounds.y.snap());
            const before = view.rect.w.snap();
            try dispatchWindowPointer(wb, .{ .kind = .dblclick, .button = .left, .x = title.x + 4, .y = title.y });
            try std.testing.expect(view.rect.w.snap() > before);
            try renderFrame(wb, &out.writer);
            const enlarged = wb.part.modal.bounds;
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = enlarged.x + enlarged.width - 5, .y = enlarged.y });
            try std.testing.expectEqual(before, view.rect.w.snap());
            try renderFrame(wb, &out.writer);

            // The resize owns the pointer while it leaves the original bounds.
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = title.x + title.width - 1, .y = title.y + 3 });
            try std.testing.expect(dispatchCapturedPointer(wb, &.{ .kind = .move, .button = .left, .x = 139, .y = title.y + 3 }));
            try std.testing.expect(view.rect.w.snap() > before);
            try std.testing.expect(dispatchCapturedPointer(wb, &.{ .kind = .up, .button = .left, .x = 0, .y = 0 }));
            try std.testing.expect(wb.window_events.pointer_capture == null);
            try renderFrame(wb, &out.writer);
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = title.x + 5, .y = title.y });
            try std.testing.expect(wb.part.modal.drag != null);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .escape }));
            try std.testing.expect(wb.part.modal.drag == null);
            try std.testing.expect(wb.window_events.pointer_capture == null);
            try std.testing.expectEqual(view, wb.part.modal.view.?);
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = title.x + 5, .y = title.y });
            try std.testing.expect(wb.part.modal.drag != null);
            try wb.host_service.setFocus(false);
            try std.testing.expect(wb.part.modal.drag == null);
            try std.testing.expect(wb.window_events.pointer_capture == null);
            try wb.host_service.setFocus(true);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .escape }));
            try std.testing.expect(wb.part.modal.view == null);
            try std.testing.expectEqual(main, wb.activePane().?);
            try std.testing.expect(!wb.context_keys.getValue("editorPartModal").boolean);
            try wb.commands.execute("workbench.action.openSettings2");
            try renderFrame(wb, &out.writer);
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = 0, .y = 0 });
            try std.testing.expect(wb.part.modal.view == null);
            try std.testing.expectEqual(main, wb.activePane().?);
            try renderFrame(wb, &out.writer);
            try std.testing.expect(cursorCell(wb) == null);
        }

        test "Workbench: Settings modal respects off and explicit UI selection" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, std.testing.io, &tmp, "settings.json", "{\"workbench.editor.useModal\":\"off\",\"workbench.settings.editor\":\"json\"}");
            defer a.free(path);
            const window = try TestWindow.init(a, std.testing.io, &.{}, 110, 32);
            defer window.deinit();
            const wb = window.workbench;
            const main = wb.activePane().?;
            try wb.setUserSettingsPaths(&.{path});
            try wb.commands.execute("workbench.action.openSettings");
            try std.testing.expectEqualStrings(path, wb.activeTab().?.editor.path);
            try wb.commands.execute("workbench.action.openSettings2");
            try std.testing.expectEqualStrings("Settings", wb.activeTab().?.input.getName());
            try std.testing.expectEqual(main, wb.activePane().?);
            try std.testing.expectEqual(2, main.tabs.items.len);
            try std.testing.expect(wb.part.modal.view == null);
        }

        test "Workbench: Settings editor opens, renders and persists a setting" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const profile_settings = try seedFile(allocator, io, &tmp, "profile-settings.json", "{\n    // profile comment\n    \"editor.tabSize\": 2\n}\n");
            defer allocator.free(profile_settings);
            const settings_path = try seedFile(allocator, io, &tmp, "config/settings.json", "{\n    // keep this comment\n    \"editor.tabSize\": 2,\n    \"editor.insertSpaces\": true\n}\n");
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 110, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{ profile_settings, settings_path });

            try workbench.commands.execute("workbench.action.openSettings");
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            const tab = workbench.activeTab().?;
            const pane = settings_editor.fromTab(tab) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("Settings", tab.input.getName());
            const settings_keys = workbench.core.context_keys;
            try std.testing.expect(settings_keys.getContextKeyValue("inSettingsEditor").boolean);
            try std.testing.expect(settings_keys.getContextKeyValue("inSettingsSearch").boolean);
            pane.setOptions("font", .user);
            try std.testing.expect(settings_keys.getContextKeyValue("settingsSearchHasValue").boolean);
            try pane.clearSearchResults();
            try std.testing.expect(!settings_keys.getContextKeyValue("settingsSearchHasValue").boolean);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "Settings") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "Commonly Used") != null);
            try std.testing.expectEqual(pane.search_box.currentNode().?, workbench.ui_window.document().text_cursor.?.owner);
            try std.testing.expect(tab.codeEditorControl() == null);
            try std.testing.expect(tab.interface().getControl() == null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "Ln 1, Col 1") == null);
            const activity_bar = pane.catalog.getSetting("workbench.activityBar.location") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@import("../../../../services/preferences/common/preferences.zig").SettingValueType.enum_value, activity_bar.value_type);
            try std.testing.expect(activity_bar.description.len > 0);
            const whitespace = pane.catalog.getSetting("editor.renderWhitespace") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(usize, 5), whitespace.enum_values.?.len);
            const scrollback = pane.catalog.getSetting("terminal.integrated.scrollback") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@import("../../../../services/preferences/common/preferences.zig").SettingValueType.number, scrollback.value_type);
            try std.testing.expect(pane.catalog.getSetting("search.exclude") != null);
            try std.testing.expect(pane.catalog.getSetting("scm.diffDecorations") != null);
            const show_tabs = pane.catalog.getSetting("workbench.editor.showTabs") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(usize, 3), show_tabs.enum_values.?.len);
            try std.testing.expect(pane.catalog.getSetting("workbench.tree.renderIndentGuides") != null);
            try std.testing.expect(pane.catalog.getSetting("workbench.sideBar.location") != null);

            try pane.updateValue("editor.tabSize", .{ .integer = 6 });
            const written = try workbench.text_file_service.read(settings_path, allocator);
            defer allocator.free(written);
            try std.testing.expect(std.mem.indexOf(u8, written, "// keep this comment") != null);
            try std.testing.expect(std.mem.indexOf(u8, written, "\"editor.tabSize\": 6") != null);
            try std.testing.expect(std.mem.indexOf(u8, written, "\"editor.tabSize\": 2") == null);
            try std.testing.expect(std.mem.indexOf(u8, written, "\"editor.insertSpaces\": true") != null);

            // A second update keeps the JSONC document valid and the tab singular.
            try workbench.commands.execute("workbench.action.openSettings");
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
        }

        test "Workbench: Diff Editor settings category and controls update a mounted comparison" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "file.txt", "two\n");
            defer a.free(path);
            const settings = try seedFile(a, io, &tmp, "settings.json", "{\n// preserve\n}");
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{}, 140, 40);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\n", "two\n", "left", "right");
            try std.testing.expect(wb.context_keys.getValue("textCompareEditorActive").boolean);
            try std.testing.expect(wb.context_keys.getValue("textCompareEditorVisible").boolean);
            const widget = wb.activeTab().?.diff.?.widget;
            try wb.commands.execute("workbench.action.openSettings");
            try std.testing.expect(!wb.context_keys.getValue("textCompareEditorActive").boolean);
            // The modal owns focus while the comparison remains visible underneath.
            try std.testing.expect(wb.part.modal.view != null);
            try std.testing.expect(wb.context_keys.getValue("textCompareEditorVisible").boolean);
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            try paintSettingsPane(wb, pane, 115, 36);
            const editor = for (pane.toc.rows.items, 0..) |row, i| {
                if (std.mem.eql(u8, row.group.id, "editor")) break i;
            } else return error.MissingEditorCategory;
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .x = 0, .y = 2 + editor }));
            const category = for (pane.toc.rows.items, 0..) |row, i| {
                if (std.mem.eql(u8, row.group.id, "editor/diffEditor")) break i;
            } else return error.MissingDiffEditorCategory;
            try std.testing.expectEqual(@as(usize, 20), pane.toc.rows.items[category].group.count);
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .x = 6, .y = 2 + category }));
            try paintSettingsPane(wb, pane, 115, 36);
            try std.testing.expectEqualStrings("editor/diffEditor", pane.toc.selected.?);
            try std.testing.expectEqualStrings("editor", pane.rows.items[0].element.id);
            try std.testing.expectEqualStrings("editor/diffEditor", pane.rows.items[1].element.id);
            try std.testing.expectEqual(@as(usize, 22), pane.rows.items.len);
            for (pane.rows.items[2..]) |row| try std.testing.expect(std.mem.startsWith(u8, row.element.id, "diffEditor."));
            try std.testing.expect(pane.catalog.getSetting("diffEditor.experimental.verifyDiffSampleRate") == null);
            try std.testing.expectEqual(.complex, pane.catalog.getSetting("diffEditor.hideOriginalLineNumbers").?.value_type);

            pane.focusSearch();
            const breakpoint_key = "diffEditor.renderSideBySideInlineBreakpoint";
            try std.testing.expectEqual(@as(i64, 80), wb.configuration.?.getValue(breakpoint_key, .{}).?.integer);
            widget.layout(80, 10);
            try std.testing.expect(widget.inlineMode());
            widget.layout(81, 10);
            try std.testing.expect(widget.sideBySide());
            pane.setOptions("@id:" ++ breakpoint_key, .user);
            try pane.updateValue(breakpoint_key, .{ .integer = 100 });
            widget.layout(100, 10);
            try std.testing.expect(widget.inlineMode());
            widget.layout(101, 10);
            try std.testing.expect(widget.sideBySide());

            pane.setOptions("@id:diffEditor.renderSideBySide", .user);
            try paintSettingsPane(wb, pane, 115, 36);
            try std.testing.expect(pane.checkboxes.contains(0));
            try std.testing.expect(try pane.handleKey(&.{ .key = .tab }));
            try std.testing.expect(widget.currentOptions().render_side_by_side);
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try std.testing.expect(!widget.currentOptions().render_side_by_side);

            pane.setOptions("@id:diffEditor.wordWrap", .user);
            try paintSettingsPane(wb, pane, 115, 36);
            const wrap = pane.enum_controls.get(0).?;
            try std.testing.expectEqual(@as(usize, 3), wrap.optionCount());
            try std.testing.expectEqualStrings("default", wrap.items.items[2].decorator_right);
            try std.testing.expect(std.mem.indexOf(u8, wrap.items.items[2].description, "Word Wrap") != null);
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try std.testing.expect(try pane.handleKey(&.{ .key = .home }));
            try std.testing.expect(try pane.handleKey(&.{ .key = .down }));
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try std.testing.expectEqual(.on, widget.currentOptions().diff_word_wrap);
            try paintSettingsPane(wb, pane, 115, 36);
            const updated = pane.enum_controls.get(0).?;
            try std.testing.expectEqual(updated.currentElement().?, wb.ui_window.document().focusedElement().?);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .enter }));
            try std.testing.expect(updated.isOpen());
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .escape }));
            try std.testing.expect(!updated.isOpen());

            pane.setOptions("@id:diffEditor.diffAlgorithm", .user);
            try paintSettingsPane(wb, pane, 115, 36);
            const algorithm = pane.enum_controls.get(0).?;
            try std.testing.expectEqual(@as(usize, 4), algorithm.optionCount());
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try std.testing.expect(try pane.handleKey(&.{ .key = .home }));
            try paintSettingsPane(wb, pane, 115, 36);
            const details = algorithm.popup.?.lastChild().?.boundingRect();
            const detail_text = try wb.ui_window.grid().rowText(a, details.y.snap());
            defer a.free(detail_text);
            try std.testing.expect(std.mem.indexOf(u8, detail_text, "Uses the legacy diffing algorithm.") != null);
            try std.testing.expectEqual(.advanced, widget.currentOptions().diff_algorithm);
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try std.testing.expectEqual(.legacy, widget.currentOptions().diff_algorithm);

            pane.setOptions("@id:diffEditor.maxComputationTime", .user);
            try paintSettingsPane(wb, pane, 115, 36);
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try pane.edit_box.setValue("1234.5");
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try std.testing.expectEqual(@as(i64, 1234), widget.currentOptions().max_computation_time_ms);

            const count_key = "diffEditor.hideUnchangedRegions.contextLineCount";
            pane.setOptions("@id:" ++ count_key, .user);
            try pane.updateValue(count_key, .{ .integer = 0 });
            try std.testing.expect(pane.status_message != null);
            try std.testing.expectEqual(@as(usize, 3), widget.currentOptions().hide_unchanged_regions_context_line_count);
            try pane.updateValue(count_key, .{ .integer = 5 });
            try std.testing.expectEqual(@as(usize, 5), widget.currentOptions().hide_unchanged_regions_context_line_count);
            const written = try wb.text_file_service.read(settings, a);
            defer a.free(written);
            try std.testing.expect(std.mem.indexOf(u8, written, "// preserve") != null);
            try std.testing.expect(std.mem.indexOf(u8, written, "\"diffEditor.renderSideBySide\": false") != null);
            try std.testing.expect(std.mem.indexOf(u8, written, "\"diffEditor.wordWrap\": \"on\"") != null);

            try wb.commands.execute("workbench.action.closeModalEditor");
            try std.testing.expect(wb.context_keys.getValue("textCompareEditorActive").boolean);
            try std.testing.expect(!wb.context_keys.getValue("inSettingsEditor").boolean);
            try std.testing.expect(!wb.context_keys.getValue("settingsSearchHasValue").boolean);
        }

        test "Workbench: Settings paints section headings and hovers the entire setting row" {
            const allocator = std.testing.allocator;
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 100, 36);
            defer window.deinit();
            const wb = window.workbench;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, std.testing.io, &tmp, "settings.json", "{}");
            defer allocator.free(path);
            try wb.setUserSettingsPaths(&.{path});
            try wb.commands.execute("workbench.action.openSettings");
            const tab = wb.activeTab().?;
            const pane = settings_editor.fromTab(tab).?;
            try paintSettingsPane(wb, pane, 80, 32);
            const grid = wb.ui_window.grid();
            const group = pane.rows.items[0];
            const setting = pane.rows.items[1];
            try std.testing.expectEqual(.group, group.kind);
            try std.testing.expectEqual(.setting, setting.kind);
            try std.testing.expectEqual(group.title.len + 1, setting.top);
            try std.testing.expect(grid.cluster[grid.index(1, 2 + group.title.len)] <= ' ');
            const title_y = 2 + setting.top;
            const title_cell = grid.index(1, title_y);
            const padding_cell = grid.index(70, title_y + setting.height - 1);
            const next_cell = grid.index(1, title_y + setting.height);
            try std.testing.expect(grid.fg[grid.index(1, 2)] != grid.fg[title_cell]);
            const normal = grid.bg[padding_cell];
            const selected_before = pane.selected_row;
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .move, .x = 1, .y = title_y }));
            try paintSettingsPane(wb, pane, 80, 32);
            const hovered = grid.bg[padding_cell];
            try std.testing.expect(hovered != normal);
            try std.testing.expectEqual(hovered, grid.bg[title_cell]);
            try std.testing.expectEqual(normal, grid.bg[next_cell]);
            try std.testing.expectEqual(selected_before, pane.selected_row);
            _ = try dispatchSettingsPointer(pane, &.{ .kind = .down, .button = .left, .x = 1, .y = title_y });
            try paintSettingsPane(wb, pane, 80, 32);
            const focused = grid.bg[padding_cell];
            try std.testing.expect(focused != hovered);
            _ = try dispatchSettingsPointer(pane, &.{ .kind = .move, .x = 1, .y = title_y + setting.height });
            try paintSettingsPane(wb, pane, 80, 32);
            try std.testing.expectEqual(focused, grid.bg[padding_cell]);
            try std.testing.expectEqual(hovered, grid.bg[next_cell]);
            var outside = ui.MouseEvent{ .kind = .move, .x = wb.cols, .y = title_y };
            _ = try wb.ui_window.dispatchMouseAt(&outside);
            try paintSettingsPane(wb, pane, 80, 32);
            try std.testing.expectEqual(normal, grid.bg[next_cell]);
        }

        test "Workbench: Settings category selection preserves the navigator and filters only the list" {
            const allocator = std.testing.allocator;
            var registry = color_utils.ColorRegistry.init(allocator);
            defer registry.deinit();
            const Theme = @import("../../../../services/themes/common/colorThemeData.zig").ColorThemeData;
            const theme = try Theme.createUnloadedTheme(allocator, &registry, "vs-dark", &.{});
            defer theme.deinit();
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 140, 36);
            defer window.deinit();
            const wb = window.workbench;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, std.testing.io, &tmp, "settings.json", "{}");
            defer allocator.free(path);
            try wb.setUserSettingsPaths(&.{path});
            wb.theme_controller.theme_palette = try allocator.create(theme_colors_mod.ThemeColors);
            wb.theme_controller.theme_palette.?.* = theme_colors_mod.ThemeColors.init(theme).withIcons(wb.theme_controller.icon_presentation.interface());
            wb.theme_controller.icon_presentation.font_mode = .nerd;
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            try paintSettingsPane(wb, pane, 115, 32);
            try std.testing.expectEqualStrings("commonlyUsed", pane.toc.selected.?);
            const editor_index = for (pane.toc.rows.items, 0..) |row, i| {
                try std.testing.expect(row.group.count > 0);
                if (std.mem.eql(u8, row.group.id, "editor")) break i;
            } else return error.TestUnexpectedResult;
            const arrow_cell = wb.ui_window.grid().index(0, 2 + editor_index);
            try std.testing.expectEqual(@as(u32, 0xeab6), wb.ui_window.grid().cluster[arrow_cell]);
            wb.theme_controller.icon_presentation.font_mode = .plain;
            try paintSettingsPane(wb, pane, 115, 32);
            try std.testing.expectEqual(@as(u32, '▸'), wb.ui_window.grid().cluster[arrow_cell]);
            const siblings = pane.toc.rows.items.len;
            const editor_count = pane.toc.rows.items[editor_index].group.count;
            const expectEditorCount = struct {
                fn check(surface: *ui.Window, index: usize, count: usize) !void {
                    const grid = surface.grid();
                    var buf: [32]u8 = undefined;
                    const label = try std.fmt.bufPrint(&buf, "Text Editor ({d})", .{count});
                    for (label, 0..) |byte, column| {
                        try std.testing.expectEqual(@as(u32, byte), grid.cluster[grid.index(2 + column, 2 + index)]);
                    }
                }
            }.check;
            try expectEditorCount(wb.ui_window, editor_index, editor_count);
            const last_count = pane.toc.rows.items[siblings - 1].group.count;
            const select_editor = ui.MouseEvent{ .kind = .down, .x = 5, .y = 2 + editor_index };
            try std.testing.expect(try dispatchSettingsPointer(pane, &select_editor));
            try std.testing.expectEqualStrings("editor", pane.rows.items[0].element.id);
            try std.testing.expectEqual(siblings, pane.toc.rows.items.len);
            try std.testing.expectEqual(last_count, pane.toc.rows.items[siblings - 1].group.count);
            const list_rows = pane.rows.items.len;
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .x = 28, .y = 2 }));
            try std.testing.expectEqual(list_rows, pane.rows.items.len);
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .x = 0, .y = 2 + editor_index }));
            try std.testing.expect(pane.toc.rows.items.len > siblings);
            try std.testing.expect(pane.toc.rows.items[editor_index + 1].depth > 0);
            try std.testing.expect(try pane.handleKey(&.{ .key = .down }));
            try std.testing.expectEqualStrings("editor", pane.rows.items[0].element.id);
            try std.testing.expectEqualStrings(pane.toc.rows.items[editor_index + 1].group.id, pane.rows.items[1].element.id);
            try std.testing.expectEqual(editor_count, pane.toc.rows.items[editor_index].group.count);
            try paintSettingsPane(wb, pane, 115, 32);
            try std.testing.expectEqual(@as(u32, '▾'), wb.ui_window.grid().cluster[arrow_cell]);
            wb.theme_controller.icon_presentation.font_mode = .nerd;
            try paintSettingsPane(wb, pane, 115, 32);
            try std.testing.expectEqual(@as(u32, 0xeab4), wb.ui_window.grid().cluster[arrow_cell]);
            try std.testing.expect(!pane.search_box.focused);
            try expectEditorCount(wb.ui_window, editor_index, editor_count);
            pane.setOptions("@id:editor.insertSpaces", .user);
            try paintSettingsPane(wb, pane, 115, 32);
            for (pane.toc.rows.items, 0..) |entry, i| {
                if (std.mem.eql(u8, entry.group.id, "editor")) {
                    try expectEditorCount(wb.ui_window, i, 1);
                    break;
                }
            } else return error.TestUnexpectedResult;
        }

        test "Workbench: Settings repaints a default after the configuration registry grows" {
            const allocator = std.testing.allocator;
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 80, 32);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{});
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            pane.setOptions("@id:editor.tabSize", .user);
            try paintSettingsPane(wb, pane, 80, 32);

            // Extension registration can relocate the properties between two frames.
            const properties = wb.configuration.?.registry.getConfigurationProperties();
            const original = @intFromPtr(properties.getPtr("editor.tabSize").?);
            try properties.ensureTotalCapacity(properties.capacity() + 1);
            try std.testing.expect(original != @intFromPtr(properties.getPtr("editor.tabSize").?));
            try paintSettingsPane(wb, pane, 80, 32);
            const y = 2 + pane.rows.items[0].control_line;
            try std.testing.expectEqual(@as(u32, '4'), wb.ui_window.grid().cluster[wb.ui_window.grid().index(1, y)]);
        }

        test "Workbench: Settings shows the ported Zen Mode configuration" {
            const allocator = std.testing.allocator;
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 140, 40);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{});
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;

            const zen_keys = [_][]const u8{
                "zenMode.centerLayout",
                "zenMode.fullScreen",
                "zenMode.hideActivityBar",
                "zenMode.hideLineNumbers",
                "zenMode.hideStatusBar",
                "zenMode.restore",
                "zenMode.showTabs",
                "zenMode.silentNotifications",
            };
            for (zen_keys) |key| {
                const element = pane.tree.elements_by_key.get(key) orelse return error.MissingZenModeSetting;
                const group = element.parent orelse return error.MissingZenModeGroup;
                try std.testing.expectEqualStrings("workbench/zenmode", group.id);
                try std.testing.expectEqualStrings("Zen Mode", group.label);
                try std.testing.expectEqual(@as(usize, zen_keys.len), group.count);
            }

            pane.setOptions("@id:zenMode.*", .user);
            try std.testing.expectEqual(@as(usize, zen_keys.len), pane.settings_count);
            for (zen_keys) |key| {
                var found = false;
                for (pane.rows.items) |row| {
                    if (row.element.setting != null and std.mem.eql(u8, row.element.id, key)) found = true;
                }
                try std.testing.expect(found);
            }
            try paintSettingsPane(wb, pane, 140, 40);
            try std.testing.expect(try containsAnyRow(allocator, wb.ui_window, "Zen Mode"));
            try std.testing.expect(try containsAnyRow(allocator, wb.ui_window, "Show Tabs"));
        }

        test "Workbench: Settings wraps linked descriptions, reveals the target and commits an enum choice" {
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, std.testing.io, &tmp, "settings.json", "{}");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 120, 40);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{path});
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            pane.setOptions("@id:editor.tabSize", .user);
            try paintSettingsPane(wb, pane, 46, 36);
            const row = pane.rows.items[0];
            try std.testing.expect(row.description.len > 1);
            outer: for (row.description, 0..) |line, i| {
                var col: usize = 1;
                for (line) |span| {
                    if (std.mem.eql(u8, span.link orelse "", "#editor.detectIndentation")) {
                        try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .x = col, .y = 2 + row.title.len + i }));
                        break :outer;
                    }
                    col += @import("../../../../../editor/common/markdown/markdownTerminalRenderer.zig").textWidth(span.text);
                }
            } else return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("editor.detectIndentation", pane.rows.items[pane.selected_row].element.id);
            pane.setOptions("@id:editor.renderWhitespace", .user);
            try paintSettingsPane(wb, pane, 46, 36);
            const ctrl = pane.rows.items[0].control_line;
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .button = .left, .x = 5, .y = 2 + ctrl }));
            // The terminal read loop refreshes the active tab after each input batch.
            try wb.activeTab().?.refresh();
            const select = pane.enum_controls.get(pane.selected_row) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(ui.dom.Tag.select, select.currentElement().?.tag());
            try std.testing.expectEqual(@as(usize, 5), select.optionCount());
            try std.testing.expect(try pane.handleKey(&.{ .key = .end }));
            try paintSettingsPane(wb, pane, 46, 36);
            try std.testing.expect(select.isOpen());
            // Moving to another option transfers the highlight without saving it.
            const last = select.popup_rows.items[4].boundingRect();
            const hovered = select.popup_rows.items[2].boundingRect();
            const x = hovered.x.snap() + 1;
            const y = hovered.y.snap();
            const last_cell = wb.ui_window.grid().index(x, last.y.snap());
            const hovered_cell = wb.ui_window.grid().index(x, y);
            const highlight = wb.ui_window.grid().bg[last_cell];
            const background = wb.ui_window.grid().bg[hovered_cell];
            try std.testing.expect(highlight != background);
            const selected = select.selectedIndex();
            // The host routes the popup above the pane, while the control itself
            // still belongs to the pane.
            var move = ui.MouseEvent{ .kind = .move, .x = 5, .y = 2 + ctrl };
            try std.testing.expect(!try TestWindow.dispatchOverlayPointer(wb, &move));
            move = .{ .kind = .move, .x = x, .y = y };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &move));
            try std.testing.expectEqual(ui.Pointer.pointer, wb.ui_window.pointer);
            try paintSettingsPane(wb, pane, 46, 36);
            try std.testing.expectEqual(@as(?usize, 2), select.active);
            try std.testing.expectEqual(selected, select.selectedIndex());
            try std.testing.expectEqual(highlight, wb.ui_window.grid().bg[hovered_cell]);
            try std.testing.expectEqual(background, wb.ui_window.grid().bg[last_cell]);
            const before = try wb.text_file_service.read(path, allocator);
            defer allocator.free(before);
            try std.testing.expectEqualStrings("{}", before);
            try std.testing.expect(try pane.handleKey(&.{ .key = .escape }));
            try std.testing.expect(!select.isOpen());
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try std.testing.expect(try pane.handleKey(&.{ .key = .end }));
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try std.testing.expectEqualStrings("all", wb.configuration_api.getString("editor.renderWhitespace").?);

            try paintSettingsPane(wb, pane, 46, 36);
            const press = ui.MouseEvent{ .kind = .down, .button = .left, .x = 5, .y = 2 + pane.rows.items[0].control_line };
            try std.testing.expect(try dispatchSettingsPointer(pane, &press));
            const reopened = pane.enum_controls.get(pane.selected_row).?;
            try std.testing.expect(reopened.isOpen());
            try paintSettingsPane(wb, pane, 46, 36);
            const option = reopened.popup_rows.items[2].boundingRect();
            const choice = try allocator.dupe(u8, reopened.items.items[2].value.?);
            defer allocator.free(choice);
            var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = option.x.snap() + 1, .y = option.y.snap() };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &click));
            try std.testing.expect(!reopened.isOpen());
            try std.testing.expectEqualStrings(choice, wb.configuration_api.getString("editor.renderWhitespace").?);
        }

        test "Workbench: Settings bracket pair guides persist typed choices and update the editor" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings = try seedFile(a, io, &tmp, "settings.json", "{\n    // preserve\n    \"editor.tabSize\": 4\n}");
            defer a.free(settings);
            const path = try seedFile(a, io, &tmp, "guides.zig", "fn root() {\n    if (foo) {\n        while (bar) {\n            baz();\n        }\n    }\n}\n");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 120, 32);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            const editor_tab = wb.activeTab().?;
            const key = "editor.guides.bracketPairs";
            const GuideSetting = editor_options.GuideSetting;
            try std.testing.expectEqual(GuideSetting.off, editor_tab.view.terminal_view_host.options.get(.guides).bracket_pairs);
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            pane.setOptions("bracket", .user);
            try paintSettingsPane(wb, pane, 100, 28);
            try std.testing.expect(for (pane.rows.items) |row| {
                if (std.mem.eql(u8, row.element.id, key)) break true;
            } else false);
            pane.setOptions("@id:editor.guides.bracketPairs", .user);
            try std.testing.expect(try pane.handleKey(&.{ .key = .tab }));
            const choices = [_]struct { index: usize, json: std.json.Value, runtime: GuideSetting }{
                .{ .index = 0, .json = .{ .bool = true }, .runtime = .on },
                .{ .index = 1, .json = .{ .string = "active" }, .runtime = .active },
                .{ .index = 2, .json = .{ .bool = false }, .runtime = .off },
            };
            for (choices) |choice| {
                try paintSettingsPane(wb, pane, 100, 28);
                const control = pane.enum_controls.get(0).?;
                try std.testing.expectEqual(@as(usize, 3), control.optionCount());
                try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
                try std.testing.expect(control.isOpen());
                try std.testing.expect(try pane.handleKey(&.{ .key = .home }));
                for (0..choice.index) |_| try std.testing.expect(try pane.handleKey(&.{ .key = .down }));
                try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
                const saved = wb.configuration_api.getValue(key).?;
                try std.testing.expect(@import("../../../../../platform/configuration/common/configuration.zig").jsonValuesEqual(choice.json, saved.*));
                try std.testing.expectEqual(choice.runtime, editor_tab.view.terminal_view_host.options.get(.guides).bracket_pairs);
                const written = try wb.text_file_service.read(settings, a);
                defer a.free(written);
                try std.testing.expect(std.mem.indexOf(u8, written, "// preserve") != null);
                const literal = try std.json.Stringify.valueAlloc(a, choice.json, .{});
                defer a.free(literal);
                const expected = try std.fmt.allocPrint(a, "\"{s}\": {s}", .{ key, literal });
                defer a.free(expected);
                // A default-valued choice may remove the explicit user setting.
                if (choice.runtime != .off) try std.testing.expect(std.mem.indexOf(u8, written, expected) != null);
            }
            try paintSettingsPane(wb, pane, 100, 28);
            try std.testing.expect(try pane.handleKey(&.{ .key = .f9, .mods = .{ .shift = true } }));
            try chooseContextMenuItem(wb, "Reset Setting");
            try std.testing.expectEqual(GuideSetting.off, editor_tab.view.terminal_view_host.options.get(.guides).bracket_pairs);
            const reset = try wb.text_file_service.read(settings, a);
            defer a.free(reset);
            try std.testing.expect(std.mem.indexOf(u8, reset, key) == null);
        }

        test "Workbench: Settings trees scroll independently and clamp to their content" {
            const allocator = std.testing.allocator;
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 120, 36);
            defer window.deinit();
            const wb = window.workbench;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, std.testing.io, &tmp, "settings.json", "{}");
            defer allocator.free(path);
            try wb.setUserSettingsPaths(&.{path});
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            try paintSettingsPane(wb, pane, 100, 5);
            try std.testing.expect(pane.results_view.?.hasVerticalScrollbar());
            try std.testing.expect(pane.toc_view.?.hasVerticalScrollbar());
            const grid = wb.ui_window.grid();
            const thumb_color = grid.bg[grid.index(99, 2)];
            try std.testing.expect(thumb_color != grid.bg[grid.index(99, 4)]);
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .wheel, .x = 4, .y = 3, .delta_y = 2 }));
            try std.testing.expectEqual(@min(@as(usize, 2), pane.toc_view.?.maxScroll()), pane.toc.scroll);
            try std.testing.expectEqual(@as(usize, 0), pane.scroll_top);
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .button = .left, .x = 99, .y = 2 }));
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .move, .x = 80, .y = 4 }));
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .up, .x = 80, .y = 4 }));
            try std.testing.expectEqual(pane.results_view.?.maxScroll(), pane.scroll_top);
            try paintSettingsPane(wb, pane, 100, 5);
            try std.testing.expectEqual(thumb_color, grid.bg[grid.index(99, 4)]);
            try std.testing.expectEqual(@min(@as(usize, 2), pane.toc_view.?.maxScroll()), pane.toc.scroll);
            pane.setOptions("@id:editor.insertSpaces", .user);
            try paintSettingsPane(wb, pane, 100, 32);
            try std.testing.expect(!pane.results_view.?.hasVerticalScrollbar());
            try std.testing.expect(!pane.toc_view.?.hasVerticalScrollbar());
            try std.testing.expectEqual(@as(usize, 0), pane.scroll_top);
        }

        test "Workbench: Settings Boolean checkbox toggles from description and keyboard" {
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, std.testing.io, &tmp, "settings.json", "{\"editor.insertSpaces\":true}");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 90, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{path});
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            pane.setOptions("@id:editor.insertSpaces", .user);
            try paintSettingsPane(wb, pane, 80, 24);
            const checkbox = pane.checkboxes.get(0).?.node;
            try std.testing.expectEqual(ui.dom.Tag.input, checkbox.tag());
            try std.testing.expectEqualStrings("checkbox", checkbox.getAttribute("type").?);
            try std.testing.expect(checkbox.isChecked());
            try std.testing.expectEqualStrings("☑", checkbox.firstChild().?.textData());
            const rect = checkbox.boundingRect();
            const x = rect.x.snap();
            const y = rect.y.snap();
            const grid = wb.ui_window.grid();
            try std.testing.expectEqual(@as(u32, '☑'), grid.cluster[grid.index(x, y)]);
            try std.testing.expect(grid.cluster[grid.index(x + 1, y)] <= ' ');
            try std.testing.expectEqual(@as(u32, pane.rows.items[0].description[0][0].text[0]), grid.cluster[grid.index(x + 2, y)]);
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .button = .left, .x = x, .y = y }));
            try std.testing.expect(wb.configuration_api.getBool("editor.insertSpaces", false));
            try paintSettingsPane(wb, pane, 80, 24);
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .up, .button = .left, .x = x, .y = y }));
            try std.testing.expect(!wb.configuration_api.getBool("editor.insertSpaces", true));
            try paintSettingsPane(wb, pane, 80, 24);
            try std.testing.expect(try pane.handleKey(&.{ .key = .enter }));
            try std.testing.expect(wb.configuration_api.getBool("editor.insertSpaces", false));
            try paintSettingsPane(wb, pane, 80, 24);
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .button = .left, .x = x + 2, .y = y }));
            try paintSettingsPane(wb, pane, 80, 24);
            try std.testing.expectEqualStrings("☐", pane.checkboxes.get(0).?.node.firstChild().?.textData());
            try std.testing.expectEqual(false, wb.configuration_api.getBool("editor.insertSpaces", true));
            try std.testing.expect(try pane.handleKey(&.{ .key = .{ .char = ' ' } }));
            try std.testing.expectEqual(true, wb.configuration_api.getBool("editor.insertSpaces", false));
            // An update through another configuration consumer also replaces the model storage.
            try wb.configuration_api.updateResourceValue("editor.insertSpaces", .{ .bool = false }, .{}, .USER_LOCAL);
            try paintSettingsPane(wb, pane, 80, 24);
            try std.testing.expectEqualStrings("☐", pane.checkboxes.get(0).?.node.firstChild().?.textData());
            const other = try seedFile(allocator, std.testing.io, &tmp, "other-settings.json", "{}");
            defer allocator.free(other);
            try wb.setUserSettingsPaths(&.{other});
            try paintSettingsPane(wb, pane, 80, 24);
            try std.testing.expectEqualStrings("☑", pane.checkboxes.get(0).?.node.firstChild().?.textData());
            try std.testing.expectEqualStrings(other, pane.input.settingsPath().?);
        }

        test "Workbench: Settings row context menu resets a setting" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings_path = try seedFile(allocator, io, &tmp, "config/settings.json", "{\n    // reset comment\n    \"editor.insertSpaces\": true,\n    \"editor.tabSize\": 2\n}\n");
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 110, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;

            pane.setOptions("@id:editor.tabSize", .user);
            try paintSettingsPane(workbench, pane, 80, 24);
            const grid = workbench.ui_window.grid();
            const setting_row = pane.rows.items[0];
            for (2..2 + setting_row.height - 1) |y| try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(0, y)]);
            try std.testing.expect(grid.cluster[grid.index(0, 2 + setting_row.height - 1)] != '│');
            const input_y = 2 + setting_row.control_line;
            try std.testing.expect(grid.bg[grid.index(8, input_y)] != grid.bg[grid.index(40, input_y)]);

            // Keep exercising keyboard navigation, but locate the row by its stable
            // setting ID rather than assuming a fixed number of registered settings.
            const target = for (pane.rows.items, 0..) |row, index| {
                if (row.element.setting) |setting| {
                    if (std.mem.eql(u8, setting.key, "editor.tabSize")) break index;
                }
            } else return error.TestUnexpectedResult;
            var key = ui.KeyEvent{ .key = .tab };
            _ = try pane.handleKey(&key);
            for (0..target) |_| {
                key = .{ .key = .down };
                _ = try pane.handleKey(&key);
            }
            key = .{ .key = .f9, .mods = .{ .shift = true } };
            _ = try pane.handleKey(&key);
            try std.testing.expect(workbench.context_menu_service.current != null);
            try chooseContextMenuItem(workbench, "Reset Setting");
            try paintSettingsPane(workbench, pane, 80, 24);
            try std.testing.expect(!pane.rows.items[0].element.is_configured);
            try std.testing.expect(grid.cluster[grid.index(0, 3)] != '│');

            const written = try workbench.text_file_service.read(settings_path, allocator);
            defer allocator.free(written);
            try std.testing.expect(std.mem.indexOf(u8, written, "// reset comment") != null);
            try std.testing.expect(std.mem.indexOf(u8, written, "editor.tabSize") == null);
            try std.testing.expect(std.mem.indexOf(u8, written, "\"editor.insertSpaces\": true") != null);
        }

        test "Workbench: Settings list shows existing items and writes an accepted item inline" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings_path = try seedFile(allocator, io, &tmp, "config/settings.json", "{\n    \"files.watcherInclude\": [\n        \"**/.git\"\n    ]\n}\n");
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 110, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;

            var key = ui.KeyEvent{ .key = .{ .text = "@id:files.watcherInclude" } };
            _ = try pane.handleKey(&key);
            key = .{ .key = .tab };
            _ = try pane.handleKey(&key);
            try std.testing.expectEqual(@as(usize, 1), pane.rows.items.len);
            try std.testing.expectEqualStrings("files.watcherInclude", pane.rows.items[0].element.id);
            try paintSettingsPane(workbench, pane, 105, 24);
            try std.testing.expectEqual(@as(usize, 1), pane.rows.items[0].items.?.count());
            key = .{ .key = .enter };
            _ = try pane.handleKey(&key);
            try std.testing.expect(pane.list_widget != null);

            // Select the add row, create the item and accept the typed value.
            key = .{ .key = .down };
            _ = try pane.handleKey(&key);
            key = .{ .key = .enter };
            _ = try pane.handleKey(&key);
            key = .{ .key = .{ .text = "**/node_modules" } };
            _ = try pane.handleKey(&key);
            key = .{ .key = .enter };
            _ = try pane.handleKey(&key);
            try std.testing.expect(pane.list_widget == null);

            const written = try workbench.text_file_service.read(settings_path, allocator);
            defer allocator.free(written);
            try std.testing.expect(std.mem.indexOf(u8, written, "**/.git") != null);
            try std.testing.expect(std.mem.indexOf(u8, written, "**/node_modules") != null);
        }

        test "Workbench: Settings object edits a pattern inline at the clicked row" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings_path = try seedFile(allocator, io, &tmp, "config/settings.json", "{\n    \"search.exclude\": {\n        \"**/node_modules\": true\n    }\n}\n");
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 110, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;

            var key = ui.KeyEvent{ .key = .{ .text = "@id:search.exclude" } };
            _ = try pane.handleKey(&key);
            key = .{ .key = .tab };
            _ = try pane.handleKey(&key);
            try paintSettingsPane(workbench, pane, 105, 30);
            const row = pane.rows.items[0];
            try std.testing.expectEqualStrings("search.exclude", row.element.id);
            const items = row.items.?;
            try std.testing.expectEqualStrings("Add Pattern", items.addLabel());
            var add = ui.MouseEvent{ .kind = .down, .button = .left, .x = 30, .y = 2 + row.control_line + items.count() };
            const grid = workbench.ui_window.grid();
            try std.testing.expect(grid.bg[grid.index(add.x, add.y)] != grid.bg[grid.index(70, add.y)]);
            const surface = workbench.ui_window;
            const hit_button = (try surface.elementFromPoint(add.x, add.y)).?;
            try std.testing.expectEqual(ui.dom.Tag.button, hit_button.tag());
            try std.testing.expect(try dispatchSettingsPointer(pane, &add));
            try paintSettingsPane(workbench, pane, 105, 30);
            add.kind = .up;
            try std.testing.expect(try dispatchSettingsPointer(pane, &add));
            try std.testing.expectEqual(.key, pane.list_widget.?.field);
            key = .{ .key = .{ .text = "**/dist" } };
            _ = try pane.handleKey(&key);
            // Re-measuring the merged pattern list must preserve the in-progress draft.
            try paintSettingsPane(workbench, pane, 85, 25);
            key = .{ .key = .enter };
            _ = try pane.handleKey(&key);
            key = .{ .key = .enter };
            _ = try pane.handleKey(&key);
            try std.testing.expect(pane.list_widget == null);

            const written = try workbench.text_file_service.read(settings_path, allocator);
            defer allocator.free(written);
            try std.testing.expect(std.mem.indexOf(u8, written, "**/node_modules") != null);
            try std.testing.expect(std.mem.indexOf(u8, written, "**/dist") != null);
        }

        test "Workbench: Settings object headers align with values and language overrides mark only their target" {
            const allocator = std.testing.allocator;
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 90, 32);
            defer window.deinit();
            const wb = window.workbench;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, std.testing.io, &tmp, "settings.json",
                \\{"editor.tabSize": 2, "[zig]": {"editor.tabSize": 8}, "test.map": {"sample": "visible"}}
            );
            defer allocator.free(path);
            try wb.setUserSettingsPaths(&.{path});
            try wb.configuration.?.registry.registerConfiguration("test", &.{.{ .key = "test.map", .value_type = "object" }});
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            pane.setOptions("@id:test.map", .user);
            try paintSettingsPane(wb, pane, 80, 30);
            const y = 2 + pane.rows.items[0].control_line;
            const grid = wb.ui_window.grid();
            const value_x = 1 + 78 * 2 / 5;
            try std.testing.expectEqual(@as(u32, 'I'), grid.cluster[grid.index(1, y - 1)]);
            try std.testing.expectEqual(@as(u32, 'V'), grid.cluster[grid.index(value_x, y - 1)]);
            try std.testing.expectEqual(@as(u32, 's'), grid.cluster[grid.index(1, y)]);
            try std.testing.expectEqual(@as(u32, 'v'), grid.cluster[grid.index(value_x, y)]);
            pane.setOptions("@id:test.map", .workspace);
            try paintSettingsPane(wb, pane, 80, 30);
            const title = try grid.rowText(allocator, 2);
            defer allocator.free(title);
            const indicator = "(Modified in User)";
            const start = std.mem.indexOf(u8, title, indicator) orelse return error.TestUnexpectedResult;
            for (1..start) |x| try std.testing.expect(!fixture.isItalic(wb.ui_window, x, 2));
            for (start..start + indicator.len) |x| try std.testing.expect(fixture.isItalic(wb.ui_window, x, 2));
            pane.setOptions("@id:editor.tabSize @lang:zig @modified", .user);
            try std.testing.expectEqual(@as(usize, 1), pane.rows.items.len);
            try std.testing.expectEqual(@as(i64, 8), pane.rows.items[0].element.value.?.integer);
            pane.setOptions("@id:editor.tabSize @lang:python @modified", .user);
            try std.testing.expectEqual(@as(usize, 0), pane.rows.items.len);
        }

        test "Workbench: Settings search is debounced and flushes before navigation" {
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
            try workbench.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;
            const initial_count = pane.settings_count;
            try std.testing.expect(initial_count > 0);

            var key = ui.KeyEvent{ .key = .{ .text = "scrollback" } };
            _ = try pane.handleKey(&key);
            try std.testing.expect(pane.search_timer.isScheduled());
            try std.testing.expectEqual(initial_count, pane.settings_count);

            const deadline = pane.search_timer.pending.?.deadline_ms;
            // A window turn delivers one due task. Earlier startup tasks can precede
            // the search callback at this deadline.
            while (pane.window.?.nextTimeout(deadline, 1) == 0 and pane.search_timer.isScheduled()) {
                _ = pane.window.?.dispatch(deadline);
            }
            try std.testing.expect(!pane.search_timer.isScheduled());
            try std.testing.expect(pane.settings_count < initial_count);
            try std.testing.expectEqualStrings("scrollback", pane.query.items);
            var found = false;
            for (pane.rows.items) |row| {
                if (row.element.setting) |setting| {
                    if (std.mem.eql(u8, setting.key, "terminal.integrated.scrollback")) found = true;
                }
            }
            try std.testing.expect(found);
        }

        test "Workbench: settings search suggests and applies @ filters" {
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
            try workbench.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;

            var key = ui.KeyEvent{ .key = .{ .text = "scrollback @" } };
            _ = try pane.handleKey(&key);
            try std.testing.expect(pane.suggestion_visible);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "@modified") != null);
            // The upstream list is taller than this viewport. Navigate to the
            // language filter, then return to the first item before accepting.
            for (1..pane.suggestion_matches.len) |_| _ = try pane.handleKey(&.{ .key = .down });
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "@lang:") != null);
            for (1..pane.suggestion_matches.len) |_| _ = try pane.handleKey(&.{ .key = .up });

            key = .{ .key = .enter };
            _ = try pane.handleKey(&key);
            try std.testing.expect(!pane.suggestion_visible);
            try std.testing.expect(std.mem.indexOf(u8, pane.query.items, "@modified") != null);
            try std.testing.expect(std.mem.indexOf(u8, pane.query.items, "scrollback") != null);
        }

        test "Workbench: settings search actions clear pending input, preserve words and restore focus" {
            const a = std.testing.allocator;
            var registry = color_utils.ColorRegistry.init(a);
            defer registry.deinit();
            const Theme = @import("../../../../services/themes/common/colorThemeData.zig").ColorThemeData;
            const theme = try Theme.createUnloadedTheme(a, &registry, "vs-dark", &.{});
            defer theme.deinit();
            const window = try TestWindow.init(a, std.testing.io, &.{}, 110, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{});
            wb.theme_controller.theme_palette = try a.create(theme_colors_mod.ThemeColors);
            wb.theme_controller.theme_palette.?.* = theme_colors_mod.ThemeColors.init(theme).withIcons(wb.theme_controller.icon_presentation.interface());
            wb.theme_controller.icon_presentation.font_mode = .nerd;
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            try paintSettingsPane(wb, pane, 100, 24);
            const grid = wb.ui_window.grid();
            try std.testing.expectEqual(@as(u32, 0xeabf), grid.cluster[grid.index(95, 0)]);
            try std.testing.expectEqual(@as(u32, 0xeaf1), grid.cluster[grid.index(98, 0)]);
            try std.testing.expectEqual(ui.Pointer.default, (try pane.pointerAt(95, 0)).?);
            try std.testing.expectEqual(ui.Pointer.pointer, (try pane.pointerAt(98, 0)).?);
            try std.testing.expect(try pane.handleKey(&.{ .key = .{ .text = "scrollback @" } }));
            try std.testing.expect(pane.suggestion_visible);
            try std.testing.expectEqual(ui.Pointer.pointer, (try pane.pointerAt(95, 0)).?);
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .button = .left, .x = 95, .y = 0 }));
            try pane.flushSearch();
            try std.testing.expect(!pane.suggestion_visible);
            try std.testing.expectEqualStrings("", pane.search_box.getValue());
            try std.testing.expectEqualStrings("", pane.query.items);
            try std.testing.expectEqual(.search, pane.currentFocusContext());
            try std.testing.expect(pane.search_box.focused);

            pane.setOptions("scrollback @modified", .user);
            try paintSettingsPane(wb, pane, 100, 24);
            try std.testing.expectEqual(@as(usize, 0), pane.settings_count);
            const message = try grid.rowText(a, 2);
            defer a.free(message);
            try std.testing.expect(std.mem.indexOf(u8, message, "No Settings Found - Clear Filters") != null);
            try std.testing.expect(try dispatchSettingsPointer(pane, &.{ .kind = .down, .button = .left, .x = 22, .y = 2 }));
            try std.testing.expectEqualStrings("scrollback", pane.search_box.getValue());
            try pane.flushSearch();
            try std.testing.expect(pane.settings_count > 0);
            try wb.commands.execute("settings.action.clearSearchResults");
            try std.testing.expectEqualStrings("", pane.search_box.getValue());
            try std.testing.expect(try pane.handleKey(&.{ .key = .{ .text = "word wrap" } }));
            try std.testing.expect(try pane.handleKey(&.{ .key = .escape }));
            try std.testing.expectEqualStrings("", pane.search_box.getValue());
            wb.theme_controller.icon_presentation.font_mode = .plain;
            try paintSettingsPane(wb, pane, 34, 20);
            try std.testing.expectEqual(@as(u32, '×'), grid.cluster[grid.index(29, 0)]);
            try std.testing.expectEqual(@as(u32, '▽'), grid.cluster[grid.index(32, 0)]);
        }

        test "Workbench: settings filter menu applies a modified filter" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings_path = try seedFile(allocator, io, &tmp, "config/settings.json", "{\n    \"editor.tabSize\": 4\n}\n");
            defer allocator.free(settings_path);
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 110, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const click = ui.MouseEvent{ .kind = .down, .button = .left, .x = pane.width -| 2, .y = 0 };
            try std.testing.expect(try dispatchSettingsPointer(pane, &click));
            try std.testing.expect(workbench.context_menu_service.current != null);
            try chooseContextMenuItem(workbench, "Modified");
            try std.testing.expect(std.mem.indexOf(u8, pane.query.items, "@modified") != null);
            try std.testing.expect(pane.settings_count >= 1);
            var found = false;
            for (pane.rows.items) |row| {
                if (row.element.setting) |setting| {
                    if (std.mem.eql(u8, setting.key, "editor.tabSize")) found = true;
                }
            }
            try std.testing.expect(found);
            try std.testing.expectEqual(.search, pane.currentFocusContext());
            try std.testing.expect(try dispatchSettingsPointer(pane, &click));
            try std.testing.expect(workbench.context_menu_service.current.?.items.items[0].checked);
            try chooseContextMenuItem(workbench, "Modified");
            try std.testing.expectEqualStrings("", pane.search_box.getValue());
            try std.testing.expect(try dispatchSettingsPointer(pane, &click));
            try chooseContextMenuItem(workbench, "Language...");
            try std.testing.expect(pane.suggestion_visible);
            try std.testing.expect(std.mem.endsWith(u8, pane.search_box.getValue(), "@lang:"));
            // The first Escape dismisses the suggestion list, the second clears the query.
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .escape }));
            try std.testing.expect(!pane.suggestion_visible);
            try std.testing.expect(std.mem.endsWith(u8, pane.search_box.getValue(), "@lang:"));
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .escape }));
            try std.testing.expectEqualStrings("", pane.search_box.getValue());
            try std.testing.expect(try dispatchSettingsPointer(pane, &click));
            try chooseContextMenuItem(workbench, "Setting ID...");
            try std.testing.expect(!pane.suggestion_visible);
            try std.testing.expect(std.mem.endsWith(u8, pane.search_box.getValue(), "@id:"));
        }

        test "Workbench: invalid setting values are rejected before writing" {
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
            try workbench.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;

            try pane.updateValue("terminal.integrated.tabs.location", .{ .string = "sideways" });
            try std.testing.expect(pane.status_message != null);
            try std.testing.expect(std.mem.indexOf(u8, pane.status_message.?, "not accepted") != null);
            const unchanged = try workbench.text_file_service.read(settings_path, allocator);
            defer allocator.free(unchanged);
            try std.testing.expect(std.mem.indexOf(u8, unchanged, "tabs.location") == null);

            try pane.updateValue("terminal.integrated.tabs.location", .{ .string = "left" });
            const written = try workbench.text_file_service.read(settings_path, allocator);
            defer allocator.free(written);
            try std.testing.expect(std.mem.indexOf(u8, written, "\"left\"") != null);
        }

        test "Workbench: settings row menu opens the edit-in-JSON target" {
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
            try workbench.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;

            var key = ui.KeyEvent{ .key = .tab };
            _ = try pane.handleKey(&key);
            key = .{ .key = .down };
            _ = try pane.handleKey(&key);
            key = .{ .key = .f9, .mods = .{ .shift = true } };
            _ = try pane.handleKey(&key);
            try std.testing.expect(workbench.context_menu_service.current != null);
            try chooseContextMenuItem(workbench, "Edit in settings.json");
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            try std.testing.expectEqualStrings(settings_path, workbench.activeTab().?.editor.path);
        }

        test "Workbench: Settings select closes when its box is clicked while open" {
            const allocator = std.testing.allocator;
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 120, 36);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{});
            try wb.commands.execute("workbench.action.openSettings");
            const pane = settings_editor.fromTab(wb.activeTab().?).?;
            pane.setOptions("@id:editor.renderWhitespace", .user);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const select = pane.enum_controls.get(0) orelse return error.MissingSelect;
            const rect = select.currentElement().?.boundingRect();
            const x = rect.x.snap() + 2;
            const y = rect.y.snap();
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = x, .y = y });
            try std.testing.expect(select.isOpen());
            try std.testing.expectEqual(.setting_control, pane.currentFocusContext());
            try renderFrame(wb, &out.writer);
            pane.focus();
            try std.testing.expect(select.isOpen());
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = x, .y = y });
            try std.testing.expect(!select.isOpen());
            try std.testing.expectEqual(.setting_control, pane.currentFocusContext());
        }
    };
}
