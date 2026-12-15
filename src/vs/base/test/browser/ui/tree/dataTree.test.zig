// Port of the synchronous input/children cases of
// `src/vs/base/test/browser/ui/tree/dataTree.test.ts`.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const data_tree = @import("../../../../browser/ui/tree/dataTree.zig");

const TestNode = struct {
    label: u8,
    children: []const *const TestNode = &.{},
};

const Data = data_tree.DataTree(*const TestNode);

fn getChildren(_: *anyopaque, element: *const TestNode) []const *const TestNode {
    return element.children;
}

fn hasChildren(_: *anyopaque, element: *const TestNode) bool {
    return element.children.len > 0;
}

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
    const node: *const Data.Node = @ptrCast(@alignCast(element));
    const value = node.element orelse return;
    const text: *ui.Node = @ptrCast(@alignCast(template));
    const buffer = [_]u8{value.label};
    try text.setTextContent(&buffer);
}

fn domRenderer() list.DomRenderer {
    return .{
        .context = @ptrCast(&renderer_context),
        .template_id = 1,
        .render_template = domTemplate,
        .render_element = domElement,
    };
}

test "DataTree: setInput resolves children" {
    const allocator = testing.allocator;
    var c = TestNode{ .label = 'c' };
    var a_children = [_]*const TestNode{&c};
    var a = TestNode{ .label = 'a', .children = &a_children };
    var root_children = [_]*const TestNode{ &a, undefined };
    var b = TestNode{ .label = 'b' };
    root_children[1] = &b;
    var root = TestNode{ .label = 'r', .children = &root_children };

    var context: u8 = 0;
    _ = &context;
    const tree = try Data.init(allocator, "test", .{
        .context = &context,
        .get_children = getChildren,
        .has_children = hasChildren,
    }, false, .{});
    tree.setDomRenderer(domRenderer());

    try tree.setInput(&root);
    try testing.expectEqual(@as(usize, 3), tree.count());

    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 3 });
    defer window.deinit();
    defer tree.deinit();
    const doc = window.document();
    const root_node = try doc.createElement(.div);
    try root_node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root_node);
    try tree.renderDom(doc, root_node, ui.Rect.fromFloats(0, 0, 10, 3), null);
    try window.paintFrame();
    const grid = window.grid();
    try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(@as(u32, 'c'), grid.cluster[grid.index(0, 1)]);
    try testing.expectEqual(@as(u32, 'b'), grid.cluster[grid.index(0, 2)]);

    try tree.setInput(null);
    try testing.expectEqual(@as(usize, 0), tree.count());
}
