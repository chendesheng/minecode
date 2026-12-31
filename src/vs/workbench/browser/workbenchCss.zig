//! Registry for the workbench-owned, hand-ported VSCode CSS files.
//!
//! The editor registry (`src/vs/editor/browser/editorCss.zig`) owns editor
//! view-part sheets. Workbench chrome, parts and views register here, from
//! `renderWorkbench`, so a workbench document never has to import every
//! individual `_css.zig` file. Each sheet owns a disjoint `u16` class-ID block
//! (see `docs/css.md`); the document stores the styles and nodes only carry
//! integer class IDs.

const std = @import("std");
const ui = @import("ui");

pub const workbench = @import("media/style_css.zig");
pub const part = @import("media/part_css.zig");
pub const gridview = @import("../../base/browser/ui/grid/gridview_css.zig");
pub const splitview = @import("../../base/browser/ui/splitview/splitview_css.zig");
pub const editor_drop_target = @import("parts/editor/media/editordroptarget_css.zig");
pub const views = @import("parts/views/media/views_css.zig");
pub const pane_viewlet = @import("parts/views/media/paneviewlet_css.zig");
pub const modal_editor = @import("parts/editor/media/modalEditorPart_css.zig");
pub const editor_group = @import("parts/editor/media/editorgroupview_css.zig");
pub const notifications_list = @import("parts/notifications/media/notificationsList_css.zig");
pub const notifications_actions = @import("parts/notifications/media/notificationsActions_css.zig");
pub const notifications_center = @import("parts/notifications/media/notificationsCenter_css.zig");
const quick_input_css = @import("../../platform/quickinput/browser/media/quickInput_css.zig");

/// Registers every workbench sheet. Safe to call once per document;
/// `Document.clear` keeps the stylesheet. Themed sheets re-register their own
/// range in place.
pub fn register(doc: *ui.Document) !void {
    _ = try doc.registerSheet(workbench.sheet);
    _ = try doc.registerSheet(part.sheet);
    _ = try doc.registerSheet(gridview.sheet);
    _ = try doc.registerSheet(splitview.sheet);
    _ = try doc.registerSheet(editor_group.sheet);
    _ = try doc.registerSheet(modal_editor.sheet);
    _ = try doc.registerSheet(editor_drop_target.sheet);
    _ = try doc.registerSheet(pane_viewlet.sheet);
    _ = try doc.registerSheet(views.sheet);
    _ = try doc.registerSheet(notifications_list.sheet);
    _ = try doc.registerSheet(notifications_actions.sheet);
    _ = try doc.registerSheet(notifications_center.sheet);
    if (doc.viewport.mode == .gui) {
        try registerGuiChrome(doc);
    }
}

/// Applies GUI-mode proportional typography (`.system_ui`) to workbench chrome
/// and subtle corner radii/elevation shadows to floating surfaces.
pub fn registerGuiChrome(doc: *ui.Document) !void {
    const wb_styles = [_]ui.Style{
        .{
            .position = .relative,
            .overflow = .hidden,
            .z_index = 1,
            .font_family = .system_ui,
            .font_size = 13.0,
        },
        .{},
        .{},
        .{},
        .{},
    };
    _ = try doc.registerSheet(.{ .base = workbench.base, .styles = &wb_styles });

    var qi_styles: [quick_input_css.sheet.styles.len]ui.Style = undefined;
    @memcpy(&qi_styles, quick_input_css.sheet.styles);
    const widget_idx = @backingInt(quick_input_css.Class.widget) - quick_input_css.base;
    qi_styles[widget_idx].border_radius = ui.CornerRadiiDecl.all(6.0);
    qi_styles[widget_idx].box_shadow = .{
        .offset_y = 6.0,
        .blur_radius = 18.0,
        .color = .{ .r = 0, .g = 0, .b = 0, .a = 128 },
    };
    _ = try doc.registerSheet(.{ .base = quick_input_css.base, .styles = &qi_styles });
}

test "workbench css: registers the part and search sheets" {
    var doc = try ui.Document.init(std.testing.allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();

    try register(&doc);

    const main = doc.classStyle(@backingInt(workbench.Class.monaco_workbench)).?;
    try std.testing.expectEqual(ui.Position.relative, main.position.?);
    try std.testing.expectEqual(1, main.z_index.?);
    const filter = doc.classStyle(@backingInt(views.Class.viewpane_filter)).?;
    try std.testing.expectEqual(ui.Position.absolute, filter.position.?);
    try std.testing.expect(doc.classStyle(@backingInt(views.Class.checked)).?.bold.?);
    try std.testing.expect(doc.classStyle(@backingInt(views.Class.focused)).?.reverse.?);
    const header = doc.classStyle(@backingInt(pane_viewlet.Class.pane_header)).?;
    try std.testing.expectEqual(ui.Display.flex, header.display.?);
    const drop = doc.classStyle(@backingInt(editor_drop_target.Class.editor_drop_overlay)).?;
    try std.testing.expectEqual(10000, drop.z_index.?);
    try std.testing.expect(drop.pointer_events.? == .none);
    const part_style = doc.classStyle(@backingInt(part.Class.part)).?;
    try std.testing.expectEqual(ui.Overflow.hidden, part_style.overflow.?);
    const editor_group_style = doc.classStyle(@backingInt(editor_group.Class.editor_group_container)).?;
    try std.testing.expect(editor_group_style.height != null);
    try std.testing.expect(doc.classStyle(@backingInt(modal_editor.Class.modal_editor_title)).?.bold.?);
    const block = doc.classStyle(@backingInt(modal_editor.Class.monaco_modal_editor_block)).?;
    try std.testing.expectEqual(2540, block.z_index.?);
    try std.testing.expectEqual(ui.Overflow.hidden, block.overflow.?);
}

const editor_css = @import("../../editor/browser/editorCss.zig");

test "workbench css: editor and split layout rules register together" {
    var doc = try ui.Document.init(std.testing.allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();
    try editor_css.register(&doc);
    try register(&doc);

    const root = doc.classStyle(@backingInt(workbench.Class.monaco_workbench)).?;
    try std.testing.expectEqual(ui.Position.relative, root.position.?);
    try std.testing.expectEqual(ui.Overflow.hidden, doc.classStyle(@backingInt(part.Class.part)).?.overflow.?);
    const grid = doc.classStyle(@backingInt(gridview.Class.monaco_grid_view)).?;
    try std.testing.expectEqual(ui.Overflow.hidden, grid.overflow.?);
    const split = doc.classStyle(@backingInt(splitview.Class.split_view_view)).?;
    try std.testing.expectEqual(ui.Position.absolute, split.position.?);
    const hidden = doc.classStyle(@backingInt(splitview.Class.hidden_view)).?;
    try std.testing.expectEqual(ui.Display.none, hidden.display.?);
    const instance = doc.classStyle(@backingInt(editor_group.Class.editor_instance)).?;
    try std.testing.expectEqual(ui.Dimension{ .percent = 100 }, instance.height.?);
}

// The desktop shares a document between core editor parts and lazily
// mounted views. A later sheet can silently overwrite an earlier range.
// Keep this list in the order of the class table in docs/css.md.
test "workbench css: shared class ranges are disjoint" {
    @setEvalBranchQuota(4000);
    const contrib = @import("../../editor/contrib/editorContribCss.zig");
    const modules = .{
        editor_css.block_decorations,
        editor_css.view_lines,
        editor_css.overlay_widgets,
        @import("../../base/browser/ui/sash/sash_css.zig"),
        editor_css.folding,
        gridview,
        splitview,
        editor_group,
        editor_css.code_editor,
        @import("../contrib/search/browser/media/searchview_css.zig"),
        @import("../contrib/searchEditor/browser/media/searchEditor_css.zig"),
        @import("../contrib/scm/browser/media/scm_css.zig"),
        workbench,
        part,
        editor_css.diff_editor,
        contrib.codelens,
        contrib.zone_widget,
        contrib.peek_view,
        editor_css.multi_diff_editor,
        editor_css.hover_widget,
        contrib.hover,
        contrib.light_bulb,
        contrib.message,
        contrib.goto_error,
        contrib.parameter_hints,
        contrib.rename,
        @import("../contrib/files/browser/media/explorerviewlet_css.zig"),
        @import("../contrib/extensions/browser/media/extensionsViewlet_css.zig"),
        @import("../../base/browser/ui/list/media/list_css.zig"),
        @import("../../base/browser/ui/tree/media/tree_css.zig"),
        @import("../../platform/quickinput/browser/media/quickInput_css.zig"),
        @import("../contrib/preferences/browser/media/settingsEditor2_css.zig"),
        modal_editor,
        editor_css.accessible_diff_viewer,
        contrib.suggest,
        @import("../../editor/contrib/placeholderText/browser/placeholderText_css.zig"),
        @import("../../editor/contrib/middleScroll/browser/middleScroll_css.zig"),
        @import("../../editor/contrib/dnd/browser/dnd_css.zig"),
        @import("../../editor/contrib/floatingMenu/browser/floatingMenu_css.zig"),
        @import("../../editor/contrib/unicodeHighlighter/browser/bannerController_css.zig"),
        @import("../../editor/contrib/colorPicker/browser/colorPicker_css.zig"),
        pane_viewlet,
        editor_drop_target,
        contrib.post_edit,
        views,
        @import("../contrib/codeEditor/browser/find/simpleFindWidget_css.zig"),
        contrib.references_widget,
        notifications_list,
        notifications_actions,
        notifications_center,
        @import("../contrib/extensions/browser/media/extensionEditor_css.zig"),
        editor_css.markdown,
        @import("../contrib/testing/browser/media/testing_css.zig"),
        @import("../../base/browser/ui/keybindingLabel/keybindingLabel_css.zig"),
    };
    var next: usize = 0;
    inline for (modules) |module| {
        const sheet = module.sheet;
        const start = sheet.base.?;
        if (start < next) {
            std.debug.print("{s} starts at {x} before previous sheet ends at {x}\n", .{ @typeName(module), start, next });
            return error.OverlappingClassRange;
        }
        try std.testing.expectEqual(sheet.styles.len, std.enums.values(module.Class).len);
        for (std.enums.values(module.Class), 0..) |class, index| {
            try std.testing.expectEqual(start + index, @backingInt(class));
        }
        next = start + sheet.styles.len;
    }
}
