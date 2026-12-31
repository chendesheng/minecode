//! Public paint entry points for TUI (`CellGrid`) and GUI (`DisplayList`).
//!
//! Traversal lives in `paint_tree.zig`; terminal cell primitives live in
//! `cell_painter.zig`; backend-neutral GUI command recording lives in
//! `display_list.zig`.

const box = @import("../layout/box.zig");
const cell = @import("cell.zig");
const cell_border = @import("cell_border.zig");
const cell_painter = @import("cell_painter.zig");
const display_list = @import("display_list.zig");
const dom = @import("../dom/dom.zig");
const layout = @import("../layout/layout.zig");
const paint_tree = @import("paint_tree.zig");
const screen = @import("../terminal/screen.zig");
const style_mod = @import("../style/style.zig");

const CellGrid = cell.CellGrid;
const Rect = style_mod.Rect;
const Unit = style_mod.LayoutUnit;

pub const DisplayList = display_list.DisplayList;
pub const DisplayListRecorder = display_list.DisplayListRecorder;
pub const CellPainter = cell_painter.CellPainter;
pub const focusedTextCursor = cell_painter.focusedTextCursor;
pub const drawText = cell_painter.drawText;

/// One-shot convenience for tests: build the box tree, lay it out and paint.
pub fn paintDocument(doc: *dom.Document, grid: *CellGrid) !void {
    var tree = try box.BoxTree.init(doc.allocator);
    defer tree.deinit();
    try tree.rebuild(doc);
    try layout.layoutTree(&tree, doc);
    try paintTree(&tree, doc, grid);
}

pub fn paintTree(tree: *const box.BoxTree, doc: *const dom.Document, grid: *CellGrid) !void {
    try paintTreeWithBorderCapabilities(tree, doc, grid, .{});
    grid.text_cursor = focusedTextCursor(tree, doc, grid);
}

pub fn paintTreeWithBorderCapabilities(
    tree: *const box.BoxTree,
    doc: *const dom.Document,
    grid: *CellGrid,
    capabilities: cell_border.Capabilities,
) !void {
    var painter = CellPainter.init(grid, tree, capabilities);
    try paint_tree.paintTree(CellPainter, &painter, tree, doc);
}

/// Paint a mounted element in window coordinates for hosts with native cell layers.
pub fn paintElement(
    tree: *const box.BoxTree,
    node: *dom.Node,
    grid: *CellGrid,
    capabilities: cell_border.Capabilities,
) !void {
    var painter = CellPainter.init(grid, tree, capabilities);
    const viewport = Rect{ .w = Unit.fromUsize(grid.cols), .h = Unit.fromUsize(grid.rows) };
    try paint_tree.paintSubtreeElement(CellPainter, &painter, tree, node, viewport);
}

/// Paints `tree` into a backend-neutral `DisplayList` (including the focused
/// caret when active) for GPU/GUI renderers and headless tests.
pub fn paintDisplayList(
    tree: *const box.BoxTree,
    doc: *const dom.Document,
    list: *DisplayList,
) !void {
    return paintDisplayListWithCursor(tree, doc, list, null, false);
}

/// Like `paintDisplayList`, but honors host-registered cursor providers
/// (such as code editors and integrated terminals) and modal suppression.
pub fn paintDisplayListWithCursor(
    tree: *const box.BoxTree,
    doc: *const dom.Document,
    list: *DisplayList,
    fallback_cursor: ?screen.TextCursor,
    suppressed: bool,
) !void {
    var recorder = DisplayListRecorder.init(list, tree);
    try paint_tree.paintTree(DisplayListRecorder, &recorder, tree, doc);
    try recorder.emitFocusedCaretWithFallback(doc, fallback_cursor, suppressed);
}

/// One-shot convenience for GUI/headless tests: build, lay out, and record a
/// `DisplayList`.
pub fn paintDocumentDisplayList(doc: *dom.Document, list: *DisplayList) !void {
    var tree = try box.BoxTree.init(doc.allocator);
    defer tree.deinit();
    try tree.rebuild(doc);
    try layout.layoutTree(&tree, doc);
    try paintDisplayList(&tree, doc, list);
}
