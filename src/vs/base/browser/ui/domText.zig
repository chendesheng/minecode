//! Terminal-adapted DOM text helpers shared by workbench chrome widgets that
//! were converted from direct cell painting.
//!
//! The cell painters wrote one glyph per cell at an absolute column and clipped
//! a run to the remaining cells (`grid.putCodepoint`/`drawText`). The DOM
//! conversion keeps the same geometry: `fit` trims the run to the caller's
//! cell budget with the document's own measurement (the same measurement the
//! layout and paint passes use), and `append` places the fitted run in an
//! absolutely positioned one-row span. There is no CSS `text-overflow`, so a
//! converted widget only adds an ellipsis where the cell painter did.

const std = @import("std");
const ui = @import("ui");

pub const Fitted = struct {
    text: []const u8,
    /// Display columns the fitted run occupies.
    width: usize,
};

/// Trims `text` to the longest prefix that fits in `max_width` terminal cells,
/// measured exactly like the document's text layout. Wide glyphs and combining
/// clusters are never split.
pub fn fit(doc: *const ui.Document, text: []const u8, max_width: usize) Fitted {
    if (max_width == 0 or text.len == 0) return .{ .text = text[0..0], .width = 0 };
    var offset: usize = 0;
    var fitted: Fitted = .{ .text = text[0..0], .width = 0 };
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        const end = offset + decoded.len;
        const width = doc.measureText(text[0..end]);
        if (width > max_width) break;
        offset = end;
        fitted = .{ .text = text[0..end], .width = width };
    }
    return fitted;
}

pub const Paint = struct {
    color: ?ui.Color = null,
    background: ?ui.Color = null,
    bold: bool = false,
    dim: bool = false,
    underline: bool = false,
    pointer: ui.Pointer = .default,
};

/// Appends a one-row absolutely positioned text span clipped to `max_width`
/// cells and returns the cells the fitted run occupies. The span owns the cell
/// box; the text node owns the paint attributes, matching the guide's
/// `span` + text-child row template.
pub fn append(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    top: usize,
    max_width: usize,
    text: []const u8,
    paint: Paint,
) !usize {
    const fitted = fit(doc, text, max_width);
    if (fitted.width == 0) return 0;
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(fitted.width) },
        .height = .{ .cells = 1 },
        // `pre` preserves every cell of the run (including leading and
        // repeated spaces) without wrapping, matching the cell painter; the
        // CSS `nowrap` value would collapse space runs.
        .white_space = .pre,
        .overflow = .hidden,
        .background = paint.background,
        .pointer = paint.pointer,
    });
    const node = try doc.createText(fitted.text);
    try node.setStyle(.{
        .color = paint.color,
        .bold = paint.bold,
        .dim = paint.dim,
        .underline = paint.underline,
    });
    _ = try span.appendChild(node);
    _ = try parent.appendChild(span);
    return fitted.width;
}

test "domText: fit never splits a wide glyph and append builds a retained span" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 2 },
    });
    doc.setRoot(root);

    const fitted = fit(doc, "ab漢字", 4);
    try std.testing.expectEqualStrings("ab漢", fitted.text);
    try std.testing.expectEqual(@as(usize, 4), fitted.width);

    const used = try append(doc, root, 1, 0, 4, "ab漢", .{ .color = .{ .r = 1, .g = 2, .b = 3 } });
    try std.testing.expectEqual(@as(usize, 4), used);
    const span = root.firstChild().?;
    try std.testing.expectEqual(ui.Position.absolute, span.computedStyle().position);
    try std.testing.expectEqual(ui.Pointer.default, span.computedStyle().pointer);
    const text = try root.firstChild().?.firstChild().?.textContentAlloc(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("ab漢", text);

    try surface.paintFrame();
    const row = try surface.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.startsWith(u8, row, "ab漢"));
}
