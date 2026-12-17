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

/// Updates the text span at `index` in place, or appends it when the parent
/// has fewer children. This is the reusable counterpart of `append`: repeated
/// renders keep the span and text node identities while changing geometry,
/// text and paint. An existing span that no longer fits is hidden instead of
/// removed so a later resize can reuse it.
pub fn updateAt(
    doc: *ui.Document,
    parent: *ui.Node,
    index: usize,
    left: usize,
    top: usize,
    max_width: usize,
    text: []const u8,
    paint: Paint,
) !usize {
    const fitted = fit(doc, text, max_width);
    var child = parent.firstChild();
    var current: usize = 0;
    while (current < index) : (current += 1) {
        child = if (child) |node| node.nextSibling() else null;
    }
    if (fitted.width == 0) {
        if (child) |span| try span.setStyle(.{ .display = .none });
        return 0;
    }
    const span = child orelse blk: {
        const node = try doc.createElement(.span);
        _ = try parent.appendChild(node);
        break :blk node;
    };
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(fitted.width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .background = paint.background,
        .pointer = paint.pointer,
    });
    const node = span.firstChild() orelse blk: {
        const created = try doc.createText(fitted.text);
        _ = try span.appendChild(created);
        break :blk created;
    };
    try node.setTextContent(fitted.text);
    try node.setStyle(.{
        .color = paint.color,
        .bold = paint.bold,
        .dim = paint.dim,
        .underline = paint.underline,
    });
    return fitted.width;
}

/// Hides every child at or after `first`, keeping the nodes and their text
/// objects available for the next render.
pub fn hideFrom(parent: *ui.Node, first: usize) void {
    var child = parent.firstChild();
    var index: usize = 0;
    while (child) |node| : (child = node.nextSibling()) {
        if (index >= first) node.setStyle(.{ .display = .none }) catch {};
        index += 1;
    }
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

test "domText: updateAt keeps span and text identities through repaint and reuse" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 12, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 12 },
        .height = .{ .cells = 2 },
    });
    doc.setRoot(root);

    _ = try updateAt(doc, root, 0, 0, 0, 12, "first", .{ .color = .{ .r = 1, .g = 2, .b = 3 } });
    _ = try updateAt(doc, root, 1, 0, 1, 12, "second", .{});
    const first_span = root.firstChild().?;
    const second_span = first_span.nextSibling().?;
    const first_text = first_span.firstChild().?;
    const second_text = second_span.firstChild().?;

    _ = try updateAt(doc, root, 0, 0, 0, 12, "changed", .{ .color = .{ .r = 4, .g = 5, .b = 6 } });
    try std.testing.expectEqual(first_span, root.firstChild().?);
    try std.testing.expectEqual(first_text, first_span.firstChild().?);
    try std.testing.expectEqualStrings("changed", first_text.textData());

    // A row that no longer fits is hidden, then the same node and text child
    // are reused when a later width fits it again.
    try std.testing.expectEqual(@as(usize, 0), try updateAt(doc, root, 1, 0, 1, 0, "second", .{}));
    try std.testing.expect(second_span.style().display == .none);
    _ = try updateAt(doc, root, 1, 0, 1, 12, "again", .{});
    try std.testing.expectEqual(second_span, first_span.nextSibling().?);
    try std.testing.expectEqual(second_text, second_span.firstChild().?);
    try std.testing.expectEqualStrings("again", second_text.textData());
    try std.testing.expect(second_span.style().display != .none);
    try std.testing.expect(second_span.nextSibling() == null);

    hideFrom(root, 1);
    try std.testing.expect(second_span.style().display == .none);
}

pub const Segment = struct {
    input: bool = false,
    x: usize,
    text: []const u8,
    color: ui.Color,
};

pub fn textCellWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        offset += decoded.len;
        width += ui.dom.defaultMeasureWidth(decoded.cp);
    }
    return width;
}

/// Retained DOM overlay label mounted in an owning part container. Keeps both
/// its root and child segment nodes alive across frames and hides in place when
/// inactive.
pub const RetainedOverlayLabel = struct {
    node: ?*ui.Node = null,

    pub fn update(
        self: *RetainedOverlayLabel,
        parent: *ui.Node,
        bounds: ui.Rect,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        background: ui.Color,
        segments: []const Segment,
    ) !void {
        const doc = parent.ownerDocument();
        var root: *ui.Node = undefined;
        var created = false;
        if (self.node) |existing| {
            if (existing.parent == parent) {
                root = existing;
            } else {
                existing.remove();
                existing.release();
                self.node = null;
                root = try doc.createElement(.div);
                created = true;
            }
        } else {
            root = try doc.createElement(.div);
            created = true;
        }
        errdefer if (created) root.remove();
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x -| bounds.x.snap()) },
            .top = .{ .cells = @floatFromInt(y -| bounds.y.snap()) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .background = background,
        });
        if (created) _ = try parent.appendChild(root);
        var child = root.firstChild();
        for (segments) |segment| {
            if (segment.x >= width) continue;
            const elem = blk: {
                if (child) |existing| {
                    if (existing.isTag(if (segment.input) .input else .div)) {
                        child = existing.nextSibling();
                        break :blk existing;
                    }
                }
                const created_child = try doc.createElement(if (segment.input) .input else .div);
                _ = try root.insertBefore(created_child, child);
                break :blk created_child;
            };
            try elem.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(segment.x) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(width -| segment.x) },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .overflow = .hidden,
                .color = segment.color,
            });
            if (elem.firstChild()) |text_node| {
                try text_node.setTextContent(segment.text);
            } else if (segment.text.len > 0) {
                _ = try elem.appendChild(try doc.createText(segment.text));
            }
        }
        while (child) |extra| {
            const next = extra.nextSibling();
            extra.remove();
            child = next;
        }
        if (created) self.node = root.retain();
    }

    pub fn hide(self: *RetainedOverlayLabel) void {
        if (self.node) |node| {
            if (node.parent != null and node.style().display == null) node.setStyleField(.display, .none) catch {};
        }
    }

    pub fn deinit(self: *RetainedOverlayLabel) void {
        if (self.node) |node| {
            node.remove();
            node.release();
            self.node = null;
        }
    }
};
