// Port of `src/vs/workbench/test/browser/parts/editor/editorTypePicker.test.ts`.

const std = @import("std");
const actions_mod = @import("../../../../../base/common/actions.zig");
const SubmenuAction = actions_mod.SubmenuAction;
const DEFAULT_EDITOR_ASSOCIATION = @import("../../../../common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;
const picker = @import("../../../../browser/parts/editor/editorTypePicker.zig");
const resolver_common = @import("../../../../services/editor/common/editorResolverService.zig");
const EditorResolverService = @import("../../../../services/editor/browser/editorResolverService.zig").EditorResolverService;
const configuration = @import("../../../../../platform/configuration/common/configuration.zig");

const EmptyConfig = struct {
    user_associations: ?std.json.Value = null,
    arena: std.heap.ArenaAllocator,

    fn init(allocator: std.mem.Allocator) EmptyConfig {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }
    fn deinit(self: *EmptyConfig) void {
        self.arena.deinit();
    }
    fn interface(self: *EmptyConfig) configuration.IConfigurationService {
        return .{
            .context = self,
            .get_value = getValue,
            .inspect_fn = inspect,
            .update_resource_value = updateResourceValue,
        };
    }
    fn getValue(ctx: *anyopaque, key: []const u8) ?*const configuration.Value {
        const self: *EmptyConfig = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, key, resolver_common.editors_associations_setting_id)) {
            if (self.user_associations) |*v| return v;
        }
        return null;
    }
    fn inspect(ctx: *anyopaque, key: []const u8, _: configuration.Overrides) configuration.ConfigurationValue {
        const self: *EmptyConfig = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, key, resolver_common.editors_associations_setting_id)) {
            return .{ .user = if (self.user_associations) |*v| v else null };
        }
        return .{};
    }
    fn updateResourceValue(
        ctx: *anyopaque,
        key: []const u8,
        value: ?configuration.Value,
        _: configuration.Overrides,
        _: ?configuration.ConfigurationTarget,
    ) !void {
        const self: *EmptyConfig = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, key, resolver_common.editors_associations_setting_id)) return;
        self.user_associations = if (value) |v| try configuration.cloneValue(self.arena.allocator(), v) else null;
    }
};

test "editorTypePicker: inline custom diff editor is classified as a diff editor" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r1 = try service.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer r1.dispose();

    const r2 = try service.registerEditor("*.md", .{
        .id = "test.markdownEditor",
        .label = "Markdown Editor",
        .priority = .{ .editor = .option, .diff = .explicit, .merge = .option },
    }, .{}, true);
    defer r2.dispose();

    var available = (try picker.getAvailableEditorTypes(allocator, .{
        .resource = "/modified/test.md",
        .editor_id = "test.markdownEditor",
        .is_diff_editor = true,
        .original_resource = "/original/test.md",
        .modified_resource = "/modified/test.md",
    }, service.interface(), &.{})).?;
    defer available.deinit();

    try std.testing.expect(available.is_diff_editor);
    try std.testing.expectEqualStrings("/original/test.md", available.original_resource.?);
    try std.testing.expectEqualStrings("/modified/test.md", available.modified_resource.?);
    try std.testing.expectEqualStrings("test.markdownEditor", available.current_id);
    try std.testing.expectEqual(@as(usize, 2), available.editors.len);
}

test "editorTypePicker: hidden editor types are omitted unless currently active" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r1 = try service.registerEditor("*.md", .{
        .id = "test.markdownEditor",
        .label = "Markdown Editor",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer r1.dispose();
    const r2 = try service.registerEditor("*.md", .{
        .id = "vscode.markdown.preview.editor",
        .label = "Markdown Preview",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer r2.dispose();

    const hidden = [_][]const u8{"vscode.markdown.preview.editor"};
    {
        var available = (try picker.getAvailableEditorTypes(allocator, .{
            .resource = "/workspace/test.md",
            .editor_id = "test.markdownEditor",
        }, service.interface(), &hidden)).?;
        defer available.deinit();
        try std.testing.expectEqual(@as(usize, 2), available.editors.len);
        try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, available.editors[0].id);
        try std.testing.expectEqualStrings("test.markdownEditor", available.editors[1].id);
    }
    {
        var available = (try picker.getAvailableEditorTypes(allocator, .{
            .resource = "/workspace/test.md",
            .editor_id = "vscode.markdown.preview.editor",
        }, service.interface(), &hidden)).?;
        defer available.deinit();
        try std.testing.expectEqual(@as(usize, 3), available.editors.len);
    }
}

test "editorTypePicker: exclusive matches suppress the editor type picker" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r1 = try service.registerEditor("*.hex", .{
        .id = "test.hexEditor",
        .label = "Hex Editor",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.exclusive),
    }, .{}, false);
    defer r1.dispose();

    const available = try picker.getAvailableEditorTypes(allocator, .{
        .resource = "/workspace/test.hex",
        .editor_id = "test.hexEditor",
    }, service.interface(), &.{});
    try std.testing.expect(available == null);
}

test "editorTypePicker: untitled files in a custom editor only offer other editors while their text model exists" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r0 = try service.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer r0.dispose();
    const r1 = try service.registerEditor("*.png", .{
        .id = "test.imagePreview",
        .label = "Image Preview",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.default),
    }, .{}, false);
    defer r1.dispose();

    try std.testing.expect((try picker.getAvailableEditorTypes(allocator, .{
        .resource = "untitled:example.png",
        .editor_id = "test.imagePreview",
        .is_untitled = true,
        .has_text_model = false,
    }, service.interface(), &.{})) == null);

    var with_model = (try picker.getAvailableEditorTypes(allocator, .{
        .resource = "untitled:example.png",
        .editor_id = "test.imagePreview",
        .is_untitled = true,
        .has_text_model = true,
    }, service.interface(), &.{})).?;
    defer with_model.deinit();
    try std.testing.expectEqual(@as(usize, 2), with_model.editors.len);
}

test "editorTypePicker: unconfigured universal optional matches only make the picker visible while active" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r1 = try service.registerEditor("*", .{
        .id = "test.universalPreview",
        .label = "Universal Preview",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer r1.dispose();

    try std.testing.expect((try picker.getAvailableEditorTypes(allocator, .{
        .resource = "/workspace/test.md",
        .editor_id = DEFAULT_EDITOR_ASSOCIATION.id,
    }, service.interface(), &.{})) == null);

    var active = (try picker.getAvailableEditorTypes(allocator, .{
        .resource = "/workspace/test.md",
        .editor_id = "test.universalPreview",
    }, service.interface(), &.{})).?;
    defer active.deinit();
    try std.testing.expectEqual(@as(usize, 2), active.editors.len);
}

test "editorTypePicker: set default uses effective default scope, omits Built-in detail and supports open to side" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r0 = try service.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer r0.dispose();
    const r1 = try service.registerEditor("*.component.html", .{
        .id = "test.componentEditor",
        .label = "Component Editor",
        .detail = "Extension",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.default),
    }, .{}, false);
    defer r1.dispose();

    const resource = "/workspace/example.component.html";
    var available = (try picker.getAvailableEditorTypes(allocator, .{
        .resource = resource,
        .editor_id = DEFAULT_EDITOR_ASSOCIATION.id,
    }, service.interface(), &.{})).?;
    defer available.deinit();

    const Recorder = struct {
        reopened: ?[]const u8 = null,
        side_opened: ?[]const u8 = null,
        default_set: ?[]const u8 = null,
        resolver: resolver_common.IEditorResolverService,

        fn reopen(ctx: *anyopaque, editor_id: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reopened = editor_id;
        }
        fn openToSide(ctx: *anyopaque, editor_id: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.side_opened = editor_id;
        }
        fn setDefault(ctx: *anyopaque, res: []const u8, editor_id: []const u8, is_diff: bool) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.default_set = editor_id;
            try self.resolver.setDefaultEditor(res, editor_id, is_diff);
        }
    };
    var recorder = Recorder{ .resolver = service.interface() };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const actions = try picker.createEditorTypeActions(arena.allocator(), &available, true, true, .{
        .context = &recorder,
        .reopen_active_editor_with = Recorder.reopen,
        .open_to_side = Recorder.openToSide,
        .set_default_editor = Recorder.setDefault,
    });

    // Sorted by priority descending: Component Editor (.default, rank 4) before Text Editor (.builtin, rank 3).
    try std.testing.expectEqualStrings("Component Editor - Extension", actions[0].label());
    try std.testing.expectEqual(@as(?bool, false), actions[0].checked());
    try std.testing.expectEqualStrings("Component Editor - Extension (Open to the Side)", actions[0].alt.?.label());
    try std.testing.expectEqualStrings("Text Editor", actions[1].label());
    try std.testing.expectEqual(@as(?bool, true), actions[1].checked());
    // Current singleton editor has no side-open alternative.
    try std.testing.expect(actions[1].alt == null);

    const submenu = SubmenuAction.from(actions[3]).?;
    try std.testing.expectEqualStrings("Set Default for '*.component.html'", submenu.label);
    try std.testing.expectEqual(@as(?bool, true), submenu.actions[0].checked());
    try std.testing.expectEqual(@as(?bool, false), submenu.actions[1].checked());

    try submenu.actions[1].execute(null);
    try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, recorder.default_set.?);
    try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, recorder.reopened.?);

    try actions[0].alt.?.execute(null);
    try std.testing.expectEqualStrings("test.componentEditor", recorder.side_opened.?);
}

const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Io = std.Io;
const ui = @import("ui");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const Workbench = Desktop.TerminalWorkbench;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const dispatchDomPointer = TestWindow.dispatchDomPointer;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    return struct {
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
    };
}
