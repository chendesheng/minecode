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
pub const editor_group = @import("parts/editor/media/editorgroupview_css.zig");
pub const search_view = @import("../../workbench/contrib/search/browser/media/searchview_css.zig");
pub const search_editor = @import("../../workbench/contrib/searchEditor/browser/media/searchEditor_css.zig");
pub const scm = @import("../../workbench/contrib/scm/browser/media/scm_css.zig");

/// Registers every workbench sheet. Safe to call once per document;
/// `Document.clear` keeps the stylesheet. Themed sheets re-register their own
/// range in place.
pub fn register(doc: *ui.Document) !void {
    _ = try doc.registerSheet(workbench.sheet);
    _ = try doc.registerSheet(part.sheet);
    _ = try doc.registerSheet(gridview.sheet);
    _ = try doc.registerSheet(splitview.sheet);
    _ = try doc.registerSheet(editor_group.sheet);
    try registerSearchView(doc);
    _ = try doc.registerSheet(scm.sheet);
}

pub fn registerSearchView(doc: *ui.Document) !void {
    _ = try doc.registerSheet(search_view.sheet);
    _ = try doc.registerSheet(search_editor.sheet);
}

test "workbench css: registers the part and search sheets" {
    var doc = try ui.Document.init(std.testing.allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();

    try register(&doc);

    const main = doc.classStyle(@backingInt(workbench.Class.monaco_workbench)).?;
    try std.testing.expectEqual(ui.Position.relative, main.position.?);
    const part_style = doc.classStyle(@backingInt(part.Class.part)).?;
    try std.testing.expectEqual(ui.Overflow.hidden, part_style.overflow.?);
    const editor_group_style = doc.classStyle(@backingInt(editor_group.Class.editor_group_container)).?;
    try std.testing.expect(editor_group_style.height != null);
    const search = doc.classStyle(@backingInt(search_view.Class.search_view)).?;
    try std.testing.expect(search.position != null or search.display != null);
}

const editor_css = @import("../../editor/browser/editorCss.zig");

test "workbench css: editor and split layout rules register together" {
    var doc = try ui.Document.init(std.testing.allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();
    try editor_css.register(&doc);
    try @import("../../editor/contrib/editorContribCss.zig").register(&doc);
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
    const more = doc.classStyle(@backingInt(search_view.Class.more)).?;
    try std.testing.expectEqual(ui.Pointer.pointer, more.pointer.?);
}
