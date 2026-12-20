// Port of the core IndexTree view cases of
// `src/vs/base/test/browser/ui/tree/indexTree.test.ts` (upstream keeps the
// model tests in indexTreeModel.test.ts; this covers the terminal view adapter).

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const index_tree = @import("../../../../browser/ui/tree/indexTree.zig");

const Tree = index_tree.IndexTree(i32);
const Element = @import("../../../../browser/ui/tree/tree.zig").TreeElement(i32);

var renderer_context: u8 = 0;

fn domTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    return @ptrCast(try container.appendChild(try container.ownerDocument().createText("")));
}

fn domElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const node: *const Tree.Node = @ptrCast(@alignCast(element));
    const glyph: u21 = @intCast('0' + @as(u8, @intCast(node.element)));
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(glyph, &buffer) catch return error.InvalidCodepoint;
    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(buffer[0..len]);
}

fn domRenderer() list.DomRenderer {
    return .{
        .context = @ptrCast(&renderer_context),
        .template_id = 1,
        .render_template = domTemplate,
        .render_element = domElement,
    };
}

test "IndexTree: splice renders the node projection" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", -1);
    tree.setDomRenderer(domRenderer());

    const nested = [_]Element{.{ .element = 2 }};
    try tree.splice(&.{0}, 0, &.{
        .{ .element = 0 },
        .{ .element = 1, .children = &nested },
    });
    try testing.expectEqual(@as(usize, 3), tree.count());

    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 3 });
    defer window.deinit();
    defer tree.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);
    try tree.renderDom(doc, root, ui.Rect.fromFloats(0, 0, 10, 3), null);
    try window.paintFrame();
    const grid = window.grid();
    try testing.expectEqual(@as(u32, '0'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(@as(u32, '1'), grid.cluster[grid.index(0, 1)]);
    try testing.expectEqual(@as(u32, '2'), grid.cluster[grid.index(0, 2)]);
}

test "IndexTree: right expands and left collapses" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", -1);
    defer tree.deinit();

    const nested = [_]Element{.{ .element = 2 }};
    try tree.splice(&.{0}, 0, &.{.{ .element = 1, .children = &nested }});
    tree.setFocus(true);
    tree.view.widget.view.setSelection(0);

    var left = ui.KeyEvent{ .key = .left };
    try testing.expect(tree.handleKey(&left));
    try testing.expectEqual(@as(usize, 1), tree.count());

    var right = ui.KeyEvent{ .key = .right };
    try testing.expect(tree.handleKey(&right));
    try testing.expectEqual(@as(usize, 2), tree.count());
}

test "IndexTree: collapse and expand keep the selected row" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", -1);
    defer tree.deinit();

    const nested = [_]Element{.{ .element = 2 }};
    try tree.splice(&.{0}, 0, &.{ .{ .element = 0 }, .{ .element = 1, .children = &nested }, .{ .element = 3 } });
    tree.setFocus(true);
    tree.view.widget.view.setSelection(1);

    var left = ui.KeyEvent{ .key = .left };
    try testing.expect(tree.handleKey(&left));
    try testing.expectEqual(@as(?usize, 1), tree.view.widget.selection());
    var right = ui.KeyEvent{ .key = .right };
    try testing.expect(tree.handleKey(&right));
    try testing.expectEqual(@as(?usize, 1), tree.view.widget.selection());
}
