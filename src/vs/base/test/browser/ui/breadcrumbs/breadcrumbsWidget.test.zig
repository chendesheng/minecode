// Port of `src/vs/base/test/browser/ui/breadcrumbs/breadcrumbsWidget.test.ts`.
//
// The upstream test drives a DOM widget and a fake measure scheduler. The
// terminal adaptation exercises the same item/focus/reveal state machine and
// reads the painted cell row instead of a DOM tree.

const std = @import("std");
const ui = @import("ui");
const widget_mod = @import("../../../../browser/ui/breadcrumbs/breadcrumbsWidget.zig");
const BreadcrumbsWidget = widget_mod.BreadcrumbsWidget;
const Item = widget_mod.Item;
const Style = widget_mod.Style;

const TestRow = struct {
    surface: ui.Window,
    width: usize,

    /// Must be called on a stable address: the document points back at the
    /// surface, so a by-value return would leave every node's document
    /// pointer dangling.
    fn init(self: *TestRow, allocator: std.mem.Allocator, width: usize) !void {
        self.* = .{ .surface = try ui.Window.init(allocator, .{ .cols = width, .rows = 1 }), .width = width };
        errdefer self.surface.deinit();
        const doc = self.surface.document();
        const root = try doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
        });
        doc.setRoot(root);
    }

    fn deinit(self: *TestRow) void {
        self.surface.deinit();
    }

    fn draw(self: *TestRow, widget: *BreadcrumbsWidget, style: Style, focused: bool) !void {
        const doc = self.surface.document();
        const root = doc.root.?;
        root.clearChildren();
        try widget.drawDom(doc, root, 0, self.width, style, focused);
        try self.surface.paintFrame();
    }
};

test "breadcrumbsWidget draws items, separators and hits" {
    const allocator = std.testing.allocator;
    var row: TestRow = undefined;
    try row.init(allocator, 40);
    defer row.deinit();

    var widget = BreadcrumbsWidget.init(allocator);
    defer widget.deinit();
    const items = [_]Item{
        .{ .label = "src", .kind = .folder },
        .{ .label = "file.ts", .kind = .file, .icon = .{ .text = "TS" } },
        .{ .label = "main", .kind = .symbol, .icon = .{ .text = "ƒ" } },
    };
    try widget.setItems(&items);
    const style = Style{
        .background = .{},
        .item = .{},
        .focused = .{ .underline = true },
        .focused_selected = .{ .underline = true },
        .hovered = .{ .underline = true },
        .separator = .{},
        .icon = .{},
    };
    try row.draw(&widget, style, true);

    const text = try row.surface.grid().rowText(allocator, 0);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "src") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "file.ts") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "main") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ">") != null);
    try std.testing.expect(widget.hitAt(widget.hitStart(0).?) == 0);
    try std.testing.expect(widget.hitAt(widget.hitStart(2).?) == 2);

    // An outline result may arrive between the last paint and the mouse
    // press on the unchanged file prefix.
    const file_x = widget.hitStart(1).?;
    try widget.setItems(items[0..2]);
    try std.testing.expectEqual(@as(?usize, 1), widget.hitAt(file_x));
    try widget.setItems(&items);
    try std.testing.expectEqual(@as(?usize, 1), widget.hitAt(file_x));
}

test "breadcrumbsWidget: text icons can carry their own color" {
    const allocator = std.testing.allocator;
    var row: TestRow = undefined;
    try row.init(allocator, 32);
    defer row.deinit();

    var widget = BreadcrumbsWidget.init(allocator);
    defer widget.deinit();
    const symbol_color = ui.Color{ .r = 177, .g = 128, .b = 215 };
    const plain_color = ui.Color{ .r = 180, .g = 180, .b = 180 };
    const items = [_]Item{
        .{ .label = "method", .kind = .symbol, .icon = .{ .text = "ƒ" }, .icon_color = symbol_color },
        .{ .label = "plain", .kind = .symbol, .icon = .{ .text = "·" } },
    };
    try widget.setItems(&items);
    const style = Style{
        .background = .{},
        .item = .{},
        .focused = .{},
        .focused_selected = .{},
        .hovered = .{},
        .separator = .{},
        .icon = .{ .color = plain_color },
    };
    try row.draw(&widget, style, true);

    const grid = row.surface.grid();
    var saw_symbol = false;
    var saw_plain = false;
    for (0..grid.cols) |col| {
        const index = grid.index(col, 0);
        switch (grid.cluster[index]) {
            0x192 => {
                try std.testing.expectEqual(ui.cell.packColor(symbol_color), grid.fg[index]);
                saw_symbol = true;
            },
            0xB7 => {
                try std.testing.expectEqual(ui.cell.packColor(plain_color), grid.fg[index]);
                saw_plain = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_symbol and saw_plain);
}

test "breadcrumbsWidget: separator belongs to the item container" {
    const allocator = std.testing.allocator;
    var row: TestRow = undefined;
    try row.init(allocator, 24);
    defer row.deinit();

    var widget = BreadcrumbsWidget.init(allocator);
    defer widget.deinit();
    const items = [_]Item{
        .{ .label = "src", .kind = .folder },
        .{ .label = "file.ts", .kind = .file },
    };
    try widget.setItems(&items);
    const hover_color = ui.Color{ .r = 200, .g = 210, .b = 220 };
    const style = Style{
        .background = .{},
        .item = .{},
        .focused = .{},
        .focused_selected = .{},
        .hovered = .{ .color = hover_color },
        .separator = .{},
        .icon = .{},
    };
    try row.draw(&widget, style, true);

    const separator = widget.hitStart(0).? + widget_mod.itemWidth(items[0]);
    // Upstream appends the separator to the item node, so all three cells of
    // its slot hit the preceding item. The next item starts after the slot.
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(separator));
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(separator + 1));
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(separator + 2));
    try std.testing.expectEqual(separator + widget_mod.separator_width, widget.hitStart(1).?);
    try std.testing.expectEqual(widget.hitStart(1).?, widget.hitEnd(0).?);

    const target = (try row.surface.elementFromPoint(separator + 1, 0)) orelse return error.TestUnexpectedResult;
    var inside_item = false;
    var current: ?*ui.Node = target;
    while (current) |node| : (current = node.parent) {
        if (node == widget.item_nodes.items[0]) inside_item = true;
    }
    try std.testing.expect(inside_item);
    const event: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = separator + 1, .y = 0, .target = target };
    try std.testing.expectEqual(@as(?usize, 0), widget.itemIndexAtEvent(&event));

    // Hovering the separator applies the owning item's color to both the item
    // and its separator, matching the item node's inherited CSS color.
    widget.hovered = 0;
    try row.draw(&widget, style, true);
    const grid = row.surface.grid();
    var separator_glyph: ?usize = null;
    for (0..row.width) |x| {
        if (grid.cluster[grid.index(x, 0)] == '>') separator_glyph = x;
    }
    try std.testing.expectEqual(ui.cell.packColor(hover_color), grid.fg[grid.index(separator_glyph.?, 0)]);

    // setItems leaves the painted item nodes behind until the next drawDom;
    // the geometry fallback must still resolve the separator to its item.
    try widget.setItems(&items);
    try std.testing.expectEqual(@as(?usize, 0), widget.itemIndexAtEvent(&event));
    widget.setEnabled(false);
    try std.testing.expect(widget.itemIndexAtEvent(&event) == null);
}

test "breadcrumbsWidget scrolls to reveal the last item" {
    const allocator = std.testing.allocator;
    var row: TestRow = undefined;
    try row.init(allocator, 16);
    defer row.deinit();

    var widget = BreadcrumbsWidget.init(allocator);
    defer widget.deinit();
    const items = [_]Item{
        .{ .label = "very", .kind = .folder },
        .{ .label = "long", .kind = .folder },
        .{ .label = "path", .kind = .folder },
        .{ .label = "file.ts", .kind = .file },
    };
    try widget.setItems(&items);
    widget.revealLast();
    const style = Style{
        .background = .{},
        .item = .{},
        .focused = .{},
        .focused_selected = .{},
        .hovered = .{},
        .separator = .{},
        .icon = .{},
    };
    try row.draw(&widget, style, true);
    const text = try row.surface.grid().rowText(allocator, 0);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "file.ts") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "…") == null);
    try std.testing.expectEqual(widget.scroll.maxOffset(), widget.scroll.offset);
    try std.testing.expect(widget.hitStart(0) == null);
    try std.testing.expect(widget.scrollBy(-100, 0));
    try row.draw(&widget, style, true);
    const at_start = try row.surface.grid().rowText(allocator, 0);
    defer allocator.free(at_start);
    try std.testing.expect(std.mem.indexOf(u8, at_start, "very") != null);
    try std.testing.expect(widget.hitStart(3) == null);
    try std.testing.expect(widget.scrollBy(0, 100));
    try row.draw(&widget, style, true);
    try std.testing.expectEqual(widget.scroll.maxOffset(), widget.scroll.offset);

    // A model update followed by keyboard selection can precede the next paint.
    const anchor = widget.hitStart(3).?;
    try widget.setItems(&items);
    widget.setFocused(3);
    try std.testing.expectEqual(@as(?usize, anchor), widget.hitStart(3));
}

test "breadcrumbsWidget paints a coloured file glyph" {
    const allocator = std.testing.allocator;
    var row: TestRow = undefined;
    try row.init(allocator, 20);
    defer row.deinit();

    var widget = BreadcrumbsWidget.init(allocator);
    defer widget.deinit();
    const color = ui.Color{ .r = 0x31, .g = 0x78, .b = 0xC6 };
    const items = [_]Item{
        .{ .label = "file.ts", .kind = .file, .icon = .{ .glyph = .{ .codepoint = 0xE628, .color = color } } },
    };
    try widget.setItems(&items);
    const style = Style{
        .background = .{},
        .item = .{},
        .focused = .{},
        .focused_selected = .{},
        .hovered = .{},
        .separator = .{},
        .icon = .{},
    };
    try row.draw(&widget, style, true);

    const icon_column = widget.hitStart(0).?;
    try std.testing.expectEqual(@as(u32, 0xE628), row.surface.grid().cluster[row.surface.grid().index(icon_column, 0)]);
    try std.testing.expectEqual(ui.cell.packColor(color), row.surface.grid().fg[row.surface.grid().index(icon_column, 0)]);
    try std.testing.expectEqual(@as(usize, 1 + 1 + "file.ts".len), widget_mod.itemWidth(items[0]));
}

test "breadcrumbs widget: reveal, focus cancellation and label ellipsis" {
    const allocator = std.testing.allocator;
    var widget = BreadcrumbsWidget.init(allocator);
    defer widget.deinit();
    try widget.setItems(&.{
        .{ .label = "folder" },
        .{ .label = "file.md" },
        .{ .label = "Long heading with more text", .kind = .symbol, .icon = .{ .text = "#" } },
    });
    var surface = try ui.Window.init(allocator, .{ .cols = 12, .rows = 1 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const style = Style{
        .background = .{},
        .item = .{},
        .focused = .{},
        .focused_selected = .{},
        .hovered = .{},
        .separator = .{},
        .icon = .{},
    };
    widget.revealLast();
    try std.testing.expect(widget.pending_reveal != null);
    try std.testing.expectEqual(@as(usize, 2), widget.pending_reveal.?.index);
    try std.testing.expect(!widget.pending_reveal.?.minimal);
    widget.reveal(0);
    try std.testing.expectEqual(@as(usize, 0), widget.pending_reveal.?.index);
    try std.testing.expect(!widget.pending_reveal.?.minimal);
    widget.setFocused(2); // cancels the previous deferred reveal
    try std.testing.expect(widget.pending_reveal.?.minimal);
    try widget.drawDom(doc, root, 0, 12, style, true);
    try std.testing.expect(widget.pending_reveal == null);
    try surface.paintFrame();
    try std.testing.expectEqual(widget.scroll.maxOffset(), widget.scroll.offset);
    const heading_start = widget.hitStart(2).?;
    try std.testing.expectEqual(@as(usize, 3), heading_start);
    try std.testing.expectEqual(@as(u32, '#'), surface.grid().cluster[surface.grid().index(heading_start, 0)]);
    try std.testing.expectEqual(@as(u32, '…'), surface.grid().cluster[surface.grid().index(11, 0)]);
    try std.testing.expectEqual(@as(?usize, 2), widget.hitAt(11));
    widget.focusPrev();
    try std.testing.expectEqual(@as(?usize, 1), widget.getFocused());
    try std.testing.expectEqual(@as(?usize, 0), widget.hitStart(1));
    widget.focusPrev();
    try std.testing.expectEqual(@as(?usize, 0), widget.getFocused());
    try std.testing.expectEqual(@as(?usize, 1), widget.hitStart(0));
    // A larger viewport restores all items without stale scroll offset.
    try surface.resize(80, 1);
    root.clearChildren();
    try widget.drawDom(doc, root, 0, 80, style, false);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(usize, 0), widget.scroll.offset);
    for (0..3) |index| {
        const start = widget.hitStart(index) orelse return error.ExpectedVisibleItem;
        try std.testing.expectEqual(@as(?usize, index), widget.hitAt(start));
    }
    const full_row = try surface.grid().rowText(allocator, 0);
    defer allocator.free(full_row);
    try std.testing.expect(std.mem.indexOf(u8, full_row, "Long heading with more text") != null);
    try std.testing.expect(std.mem.indexOf(u8, full_row, "…") == null);
}

test "breadcrumbs widget: minimal focus reveal keeps a partially visible item" {
    const allocator = std.testing.allocator;
    var row: TestRow = undefined;
    try row.init(allocator, 20);
    defer row.deinit();
    var widget = BreadcrumbsWidget.init(allocator);
    defer widget.deinit();
    try widget.setItems(&.{
        .{ .label = "0123456789abc" },
        .{ .label = "Long heading with more text", .kind = .symbol },
    });
    const style = Style{
        .background = .{},
        .item = .{},
        .focused = .{},
        .focused_selected = .{},
        .hovered = .{},
        .separator = .{},
        .icon = .{},
    };
    widget.setFocused(0);
    try row.draw(&widget, style, true);
    widget.focusNext();
    try row.draw(&widget, style, true);
    try std.testing.expectEqual(@as(?usize, 1), widget.getFocused());
    try std.testing.expectEqual(@as(usize, 0), widget.scroll.offset);
    try std.testing.expectEqual(@as(?usize, 17), widget.hitStart(1));
    try std.testing.expectEqual(@as(?usize, 20), widget.hitEnd(1));
    const clipped = try row.surface.grid().rowText(allocator, 0);
    defer allocator.free(clipped);
    try std.testing.expect(std.mem.endsWith(u8, clipped, "Lon"));

    // An explicit reveal, unlike keyboard focus, always scrolls to the tail.
    widget.revealLast();
    try row.draw(&widget, style, true);
    try std.testing.expectEqual(widget.scroll.maxOffset(), widget.scroll.offset);
    const revealed = try row.surface.grid().rowText(allocator, 0);
    defer allocator.free(revealed);
    try std.testing.expect(std.mem.indexOf(u8, revealed, "Long heading") != null);
    try std.testing.expect(std.mem.endsWith(u8, revealed, "…"));
}
