// Port of the portable visibility/selection cases of
// `src/vs/workbench/test/browser/parts/editor/breadcrumbsControl.test.ts`.
//
// Browser-only cases (context-view pickers, DOM focus, editor-type dropdown,
// untitled inputs) are replaced by the terminal host callbacks and the quick
// pick; this file covers item construction and the control's visibility.

const std = @import("std");
const WorkspaceContextService = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const control_mod = @import("../../../../browser/parts/editor/breadcrumbsControl.zig");
const BreadcrumbsControl = control_mod.BreadcrumbsControl;
const Host = control_mod.Host;
const Selection = control_mod.Selection;
const SelectMode = control_mod.SelectMode;
const OutlineEditor = @import("../../../../services/outline/browser/outline.zig").OutlineEditor;
const IOutline = @import("../../../../services/outline/browser/outline.zig").IOutline;
const file_icon = @import("../../../../services/themes/browser/fileIconThemeData.zig");

test "BreadcrumbsControl: labels and item kinds from a path model" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();

    const HostImpl = struct {
        var resource: []const u8 = "/repo/src/file.ts";
        fn activeResource(_: *anyopaque) ?[]const u8 {
            return resource;
        }
        fn activeLanguage(_: *anyopaque) []const u8 {
            return "typescript";
        }
        fn outlineEditor(_: *anyopaque) ?OutlineEditor {
            return null;
        }
        fn fileIcon(_: *anyopaque) ?file_icon.Icon {
            return (file_icon.FileIconThemeData{}).forFile("file.ts", null);
        }
        fn symbol(_: *anyopaque, _: ?u32) []const u8 {
            return "ƒ";
        }
        fn open(_: *anyopaque, _: Selection, _: SelectMode, _: control_mod.Anchor) !void {}
        fn reveal(_: *anyopaque, _: *IOutline, _: *anyopaque) !void {}
        fn render(_: *anyopaque) void {}
        fn focus(_: *anyopaque) void {}
    };
    var host_context: HostImpl = .{};
    const host = Host{
        .context = @ptrCast(&host_context),
        .active_resource = HostImpl.activeResource,
        .active_language = HostImpl.activeLanguage,
        .outline_editor = HostImpl.outlineEditor,
        .file_icon = HostImpl.fileIcon,
        .symbol_icon = HostImpl.symbol,
        .open_element = HostImpl.open,
        .reveal_element = HostImpl.reveal,
        .request_render = HostImpl.render,
        .focus_editor = HostImpl.focus,
    };
    const control = try BreadcrumbsControl.init(allocator, host, workspace, null, null);
    defer control.deinit();

    try std.testing.expect(control.isVisible());
    try std.testing.expectEqual(@as(usize, 2), control.widget.itemCount());
    try std.testing.expectEqualStrings("src", control.widget.items.items[0].label);
    try std.testing.expectEqualStrings("file.ts", control.widget.items.items[1].label);
    const file_icon_item = switch (control.widget.items.items[1].icon) {
        .glyph => |glyph| glyph,
        else => return error.TestUnexpectedResult,
    };
    const expected = (file_icon.FileIconThemeData{}).forFile("file.ts", null).?;
    try std.testing.expectEqual(expected.glyph, file_icon_item.codepoint);
    try std.testing.expectEqual(expected.color, file_icon_item.color);

    const Counter = struct {
        var selected: ?usize = null;
        var focus_changed: ?bool = null;
        fn select(index: usize, ctx: *@This()) !void {
            _ = ctx;
            selected = index;
        }
        fn focus(focused: bool, ctx: *@This()) !void {
            _ = ctx;
            focus_changed = focused;
        }
    };
    var counter: Counter = .{};
    _ = try control.widget.on_did_select_item.listen(&counter, Counter.select);
    _ = try control.widget.on_did_change_focus.listen(&counter, Counter.focus);
    control.setFocused(false);
    try std.testing.expectEqual(@as(?bool, null), Counter.focus_changed);
    _ = try control.selectIndex(0);
    try std.testing.expectEqual(@as(?usize, 0), Counter.selected);
    control.setFocused(true);
    try std.testing.expectEqual(@as(?bool, true), Counter.focus_changed);
    try std.testing.expect(control.escapeFocus());
    try std.testing.expectEqual(@as(?bool, false), Counter.focus_changed);
}

test "BreadcrumbsControl: focus, selection and escape return focus to the editor" {
    const allocator = std.testing.allocator;
    const State = struct {
        var focused_editor: usize = 0;
        var opened: usize = 0;
        fn activeResource(_: *anyopaque) ?[]const u8 {
            return "/repo/src/file.ts";
        }
        fn activeLanguage(_: *anyopaque) []const u8 {
            return "typescript";
        }
        fn outlineEditor(_: *anyopaque) ?OutlineEditor {
            return null;
        }
        fn fileIcon(_: *anyopaque) ?file_icon.Icon {
            return (file_icon.FileIconThemeData{}).forFile("file.ts", null);
        }
        fn symbol(_: *anyopaque, _: ?u32) []const u8 {
            return "ƒ";
        }
        fn open(_: *anyopaque, _: Selection, _: SelectMode, _: control_mod.Anchor) !void {
            opened += 1;
        }
        fn reveal(_: *anyopaque, _: *IOutline, _: *anyopaque) !void {}
        fn render(_: *anyopaque) void {}
        fn focusEditor(_: *anyopaque) void {
            focused_editor += 1;
        }
    };
    var context: u8 = 0;
    var workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();
    const host = Host{
        .context = @ptrCast(&context),
        .active_resource = State.activeResource,
        .active_language = State.activeLanguage,
        .outline_editor = State.outlineEditor,
        .file_icon = State.fileIcon,
        .symbol_icon = State.symbol,
        .open_element = State.open,
        .reveal_element = State.reveal,
        .request_render = State.render,
        .focus_editor = State.focusEditor,
    };
    const control = try BreadcrumbsControl.init(allocator, host, workspace, null, null);
    defer control.deinit();

    try std.testing.expect(control.focusAndSelect());
    try std.testing.expect(control.isFocused());
    try std.testing.expectEqual(@as(usize, 1), control.widget.getFocused().?);
    try std.testing.expect(control.escapeFocus());
    try std.testing.expect(!control.isFocused());
    try std.testing.expectEqual(@as(usize, 1), State.focused_editor);
}

test "BreadcrumbsControl: editor-type dropdown appears for markdown files and handles hover/click" {
    const allocator = std.testing.allocator;
    const ui = @import("ui");
    const configuration = @import("../../../../../platform/configuration/common/configuration.zig");
    const DEFAULT_EDITOR_ASSOCIATION = @import("../../../../common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;
    const resolver_common = @import("../../../../services/editor/common/editorResolverService.zig");
    const EditorResolverService = @import("../../../../services/editor/browser/editorResolverService.zig").EditorResolverService;
    const editor_type_picker = @import("../../../../browser/parts/editor/editorTypePicker.zig");

    const EmptyConfig = struct {
        fn interface() configuration.IConfigurationService {
            return .{
                .context = @constCast(&{}),
                .get_value = struct {
                    fn get(_: *anyopaque, _: []const u8) ?*const configuration.Value {
                        return null;
                    }
                }.get,
            };
        }
    };
    var resolver = EditorResolverService.init(allocator, EmptyConfig.interface(), null);
    defer resolver.deinit();

    const r0 = try resolver.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer r0.dispose();
    const r1 = try resolver.registerEditor("*.md", .{
        .id = "vscode.markdown.preview.editor",
        .label = "Markdown Preview",
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer r1.dispose();

    const State = struct {
        resource: []const u8 = "/repo/README.md",
        editor_id: []const u8 = DEFAULT_EDITOR_ASSOCIATION.id,
        opened_anchor_x: ?usize = null,

        fn activeResource(ctx: *anyopaque) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.resource;
        }
        fn activeLanguage(ctx: *anyopaque) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return if (std.mem.endsWith(u8, self.resource, ".md")) "markdown" else "plaintext";
        }
        fn outlineEditor(_: *anyopaque) ?OutlineEditor {
            return null;
        }
        fn fileIcon(ctx: *anyopaque) ?file_icon.Icon {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return (file_icon.FileIconThemeData{}).forFile(std.fs.path.basename(self.resource), null);
        }
        fn symbol(_: *anyopaque, _: ?u32) []const u8 {
            return "◇";
        }
        fn open(_: *anyopaque, _: Selection, _: SelectMode, _: control_mod.Anchor) !void {}
        fn reveal(_: *anyopaque, _: *IOutline, _: *anyopaque) !void {}
        fn render(_: *anyopaque) void {}
        fn focus(_: *anyopaque) void {}
        fn activeEditorInfo(ctx: *anyopaque) ?editor_type_picker.ActiveEditorInfo {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return .{ .resource = self.resource, .editor_id = self.editor_id };
        }
        fn openEditorTypePicker(ctx: *anyopaque, anchor_x: usize, _: bool) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.opened_anchor_x = anchor_x;
        }
    };

    var workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();

    var state = State{};
    var surface = try ui.Window.init(allocator, .{ .cols = 60, .rows = 4 });
    defer surface.deinit();
    const control = try BreadcrumbsControl.init(allocator, .{
        .context = &state,
        .active_resource = State.activeResource,
        .active_language = State.activeLanguage,
        .outline_editor = State.outlineEditor,
        .file_icon = State.fileIcon,
        .symbol_icon = State.symbol,
        .open_element = State.open,
        .reveal_element = State.reveal,
        .request_render = State.render,
        .focus_editor = State.focus,
        .active_editor_info = State.activeEditorInfo,
        .open_editor_type_picker = State.openEditorTypePicker,
    }, workspace, null, null);
    defer control.deinit();

    control.editor_resolver = resolver.interface();
    try control.updateEditorTypeControl();
    try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);

    const doc = surface.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    try control.drawDom(doc, root, 0, 0, 60, true);
    const hit = control.editor_type_hit orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 60), hit.end);
    try std.testing.expect(hit.start > 0 and hit.start < 60);
    // Breadcrumbs item hit stops before the editor-type button.
    try std.testing.expect(control.widget.hitEnd(0).? <= hit.start);

    var motion = ui.MouseEvent{ .kind = .move, .x = hit.start, .y = 0 };
    _ = try surface.dispatchMouseAt(&motion);
    try std.testing.expect(control.editor_type_hovered);
    try std.testing.expect(control.isHoveredItem(hit.start));
    control.clearHover();
    try std.testing.expect(!control.editor_type_hovered);

    var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = hit.start, .y = 0 };
    _ = try surface.dispatchMouseAt(&press);
    try std.testing.expect(press.default_prevented);
    try std.testing.expectEqual(@as(?usize, hit.start), state.opened_anchor_x);

    // A narrow header clips only the editor-type label; the chevron stays.
    try control.drawDom(doc, root, 0, 0, 24, true);
    try surface.paintFrame();
    const narrow_row = try surface.grid().rowText(allocator, 0);
    defer allocator.free(narrow_row);
    try std.testing.expect(std.mem.indexOf(u8, narrow_row, "\u{2026}") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow_row, "⌄") != null);

    // Hiding via setting removes the dropdown.
    var hidden_settings = control.settings;
    hidden_settings.show_editor_type = false;
    try control.setSettings(hidden_settings);
    try std.testing.expect(control.editor_type_label == null);
    try control.drawDom(doc, root, 0, 0, 60, true);
    try std.testing.expect(control.editor_type_hit == null);

    // Non-markdown files have no dropdown even when show_editor_type is true.
    hidden_settings.show_editor_type = true;
    state.resource = "/repo/notes.txt";
    try control.setSettings(hidden_settings);
    try std.testing.expect(control.editor_type_label == null);
}
