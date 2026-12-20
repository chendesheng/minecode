// Port of `src/vs/base/test/browser/ui/tree/dataTree.test.ts`.
//
// Terminal adaptation: AbstractTree stores a single focus row and a single
// selection row (upstream stores sets), so the view-state assertions compare
// one-element slices.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const data_tree = @import("../../../../browser/ui/tree/dataTree.zig");
const tree_mod = @import("../../../../browser/ui/tree/tree.zig");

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

fn identityGetId(_: *anyopaque, element: *const TestNode) []const u8 {
    return @as(*const [1]u8, @ptrCast(&element.label));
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

fn renderedLabels(tree: *Data, buffer: []u8) []const u8 {
    var len: usize = 0;
    for (tree.tree.view.rendered.items) |node| {
        const element = node.element orelse continue;
        buffer[len] = element.label;
        len += 1;
    }
    return buffer[0..len];
}

fn expectNavigation(tree: *Data, expected: []const *const TestNode) !void {
    var navigator = tree.navigate(null);
    for (expected) |element| {
        try testing.expectEqual(element, navigator.next() orelse return error.TestUnexpectedResult);
    }
    try testing.expect(navigator.next() == null);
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

test "DataTree: view state is lost implicitly" {
    const allocator = testing.allocator;
    var ten = TestNode{ .label = 'A' };
    var eleven = TestNode{ .label = 'B' };
    var twelve = TestNode{ .label = 'C' };
    var zero_children = [_]*const TestNode{ &ten, &eleven, &twelve };
    var zero = TestNode{ .label = '0', .children = &zero_children };
    var one = TestNode{ .label = '1' };
    var two = TestNode{ .label = '2' };
    var root_children = [_]*const TestNode{ &zero, &one, &two };
    var root = TestNode{ .label = 'r', .children = &root_children };
    var empty = TestNode{ .label = 'e' };

    var context: u8 = 0;
    const tree = try Data.init(allocator, "test", .{
        .context = &context,
        .get_children = getChildren,
        .has_children = hasChildren,
    }, false, .{});
    defer tree.deinit();
    tree.identity_provider = .{ .context = &context, .get_id = identityGetId };

    try tree.setInput(&root);
    try expectNavigation(tree, &.{ &zero, &ten, &eleven, &twelve, &one, &two });

    _ = try tree.collapse(&zero, false);
    try expectNavigation(tree, &.{ &zero, &one, &two });

    tree.setSelection(&.{&one});
    tree.setFocusElements(&.{&two});

    try tree.setInput(&empty);
    try tree.setInput(&root);
    try expectNavigation(tree, &.{ &zero, &ten, &eleven, &twelve, &one, &two });

    try testing.expectEqual(@as(usize, 0), tree.getSelection().len);
    try testing.expectEqual(@as(usize, 0), tree.getFocus().len);
}

test "DataTree: view state can be preserved" {
    const allocator = testing.allocator;
    var ten = TestNode{ .label = 'A' };
    var eleven = TestNode{ .label = 'B' };
    var twelve = TestNode{ .label = 'C' };
    var zero_children = [_]*const TestNode{ &ten, &eleven, &twelve };
    var zero = TestNode{ .label = '0', .children = &zero_children };
    var one = TestNode{ .label = '1' };
    var two = TestNode{ .label = '2' };
    var root_children = [_]*const TestNode{ &zero, &one, &two };
    var root = TestNode{ .label = 'r', .children = &root_children };
    var empty = TestNode{ .label = 'e' };

    var context: u8 = 0;
    const tree = try Data.init(allocator, "test", .{
        .context = &context,
        .get_children = getChildren,
        .has_children = hasChildren,
    }, false, .{});
    defer tree.deinit();
    tree.identity_provider = .{ .context = &context, .get_id = identityGetId };

    try tree.setInput(&root);
    try expectNavigation(tree, &.{ &zero, &ten, &eleven, &twelve, &one, &two });

    _ = try tree.collapse(&zero, false);
    try expectNavigation(tree, &.{ &zero, &one, &two });

    tree.setSelection(&.{&one});
    tree.setFocusElements(&.{&two});

    var view_state = try tree.getViewState();
    defer view_state.deinit();

    try tree.setInput(&empty);
    try tree.setInputWithViewState(&root, &view_state);
    try expectNavigation(tree, &.{ &zero, &one, &two });

    const selection = tree.getSelection();
    try testing.expectEqual(@as(usize, 1), selection.len);
    try testing.expectEqual(&one, selection[0]);
    const focus = tree.getFocus();
    try testing.expectEqual(@as(usize, 1), focus.len);
    try testing.expectEqual(&two, focus[0]);
}

test "DataTree: updateChildrenAt refreshes targeted subtree and preserves selection" {
    const allocator = testing.allocator;
    var ten = TestNode{ .label = 'A' };
    var eleven = TestNode{ .label = 'B' };
    var twelve = TestNode{ .label = 'C' };
    var zero_children = [_]*const TestNode{&ten};
    var zero = TestNode{ .label = '0', .children = &zero_children };
    var one = TestNode{ .label = '1' };
    var root_children = [_]*const TestNode{ &zero, &one };
    var root = TestNode{ .label = 'r', .children = &root_children };

    var context: u8 = 0;
    const tree = try Data.init(allocator, "test", .{
        .context = &context,
        .get_children = getChildren,
        .has_children = hasChildren,
    }, false, .{});
    defer tree.deinit();
    tree.setIdentityProvider(.{ .context = &context, .get_id = identityGetId });

    try tree.setInput(&root);
    tree.setSelection(&.{&one});
    try testing.expectEqual(@as(usize, 3), tree.count());

    var updated_children = [_]*const TestNode{ &ten, &eleven, &twelve };
    zero.children = &updated_children;
    try tree.updateChildrenAt(&zero);
    try expectNavigation(tree, &.{ &zero, &ten, &eleven, &twelve, &one });
    const selection = tree.getSelection();
    try testing.expectEqual(@as(usize, 1), selection.len);
    try testing.expectEqual(&one, selection[0]);
}

test "DataTree: sorter orders children and resort updates order" {
    const allocator = testing.allocator;
    var a = TestNode{ .label = 'a' };
    var b = TestNode{ .label = 'b' };
    var c = TestNode{ .label = 'c' };
    var root_children = [_]*const TestNode{ &c, &a, &b };
    var root = TestNode{ .label = 'r', .children = &root_children };

    const Sorter = struct {
        descending: bool = false,
        fn compare(ctx: *anyopaque, lhs: *const TestNode, rhs: *const TestNode) i32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const cmp: i32 = @as(i32, lhs.label) - @as(i32, rhs.label);
            return if (self.descending) -cmp else cmp;
        }
    };
    var sorter = Sorter{};
    var context: u8 = 0;
    const tree = try Data.init(allocator, "test", .{
        .context = &context,
        .get_children = getChildren,
        .has_children = hasChildren,
    }, false, .{});
    defer tree.deinit();
    tree.setSorter(.{ .context = &sorter, .compare = Sorter.compare });

    try tree.setInput(&root);
    try expectNavigation(tree, &.{ &a, &b, &c });

    sorter.descending = true;
    try tree.resort(null, true);
    try expectNavigation(tree, &.{ &c, &b, &a });
}
