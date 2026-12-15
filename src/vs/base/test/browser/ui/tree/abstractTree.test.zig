// Port of the core expand/collapse/selection cases of
// `src/vs/base/test/browser/ui/tree/objectTree.test.ts`, adapted to DOM rows
// painted through a test-owned `ui.Window`.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const object_tree = @import("../../../../browser/ui/tree/objectTreeModel.zig");
const abstract_tree = @import("../../../../browser/ui/tree/abstractTree.zig");

const Model = object_tree.ObjectTreeModel(i32);
const Tree = abstract_tree.AbstractTree(i32);
const Element = object_tree.ObjectTreeElement(i32);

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
    const node: *const Model.Node = @ptrCast(@alignCast(element));
    const value = node.element orelse return;
    const glyph: u21 = @intCast('0' + @as(u8, @intCast(value)));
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

const WindowFixture = struct {
    window: ui.Window,
    root: *ui.Node,

    fn init(self: *WindowFixture, allocator: std.mem.Allocator, cols: usize, rows: usize) !void {
        self.window = try ui.Window.init(allocator, .{ .cols = cols, .rows = rows });
        errdefer self.window.deinit();
        const doc = self.window.document();
        self.root = try doc.createElement(.div);
        try self.root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(cols) },
            .height = .{ .cells = @floatFromInt(rows) },
        });
        doc.setRoot(self.root);
    }

    fn deinit(self: *WindowFixture) void {
        self.window.deinit();
    }

    fn paint(self: *WindowFixture, tree: *Tree, rect: ui.Rect) !void {
        try tree.renderDom(self.window.document(), self.root, rect, null);
        try self.window.paintFrame();
    }
};

fn setup(allocator: std.mem.Allocator) !struct { model: *Model, tree: *Tree } {
    const model = try allocator.create(Model);
    model.* = try Model.init(allocator, "test", false);
    const tree = try Tree.init(allocator, model, .{});
    tree.setDomRenderer(domRenderer());
    return .{ .model = model, .tree = tree };
}

test "AbstractTree: renders the initial projection" {
    const allocator = testing.allocator;
    const model = try allocator.create(Model);
    model.* = try Model.init(allocator, "test", false);
    defer {
        model.deinit();
        allocator.destroy(model);
    }

    const nested = [_]Element{.{ .element = 2 }};
    try model.setChildren(null, &.{
        .{ .element = 0 },
        .{ .element = 1, .children = &nested },
    });

    const tree = try Tree.init(allocator, model, .{});
    tree.setDomRenderer(domRenderer());

    try testing.expectEqual(@as(usize, 3), tree.count());
    try testing.expectEqual(@as(i32, 0), tree.selectedElement().?);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer tree.deinit();
    try fixture.paint(tree, ui.Rect.fromFloats(0, 0, 10, 3));
    const grid = fixture.window.grid();
    try testing.expectEqual(@as(u32, '0'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(@as(u32, '1'), grid.cluster[grid.index(0, 1)]);
    try testing.expectEqual(@as(u32, '2'), grid.cluster[grid.index(0, 2)]);
}

test "AbstractTree: collapse and expand keys" {
    const allocator = testing.allocator;
    const model = try allocator.create(Model);
    model.* = try Model.init(allocator, "test", false);
    defer {
        model.deinit();
        allocator.destroy(model);
    }

    const nested = [_]Element{.{ .element = 2 }};
    try model.setChildren(null, &.{
        .{ .element = 0 },
        .{ .element = 1, .children = &nested },
    });

    const tree = try Tree.init(allocator, model, .{});
    defer tree.deinit();
    tree.setFocus(true);

    tree.setSelectionNode(try model.getNode(1));
    var left = ui.KeyEvent{ .key = .left };
    try testing.expect(tree.handleKey(&left));
    try testing.expectEqual(@as(usize, 2), tree.count());
    try testing.expect(model.isCollapsed(1));

    var right = ui.KeyEvent{ .key = .right };
    try testing.expect(tree.handleKey(&right));
    try testing.expectEqual(@as(usize, 3), tree.count());
    try testing.expect(!model.isCollapsed(1));
}

test "AbstractTree: enter activates the selected element" {
    const allocator = testing.allocator;
    const model = try allocator.create(Model);
    model.* = try Model.init(allocator, "test", false);
    defer {
        model.deinit();
        allocator.destroy(model);
    }

    try model.setChildren(null, &.{.{ .element = 7 }});
    const tree = try Tree.init(allocator, model, .{});
    defer tree.deinit();
    tree.setFocus(true);

    const State = struct {
        activated: ?i32 = null,
        fn activate(ctx: ?*anyopaque, element: i32) void {
            const state: *@This() = @ptrCast(@alignCast(ctx orelse return));
            state.activated = element;
        }
    };
    var state = State{};
    tree.setActivateHandler(&state, State.activate);

    var enter = ui.KeyEvent{ .key = .enter };
    try testing.expect(tree.handleKey(&enter));
    try testing.expectEqual(@as(?i32, 7), state.activated);
}

test "AbstractTree: identity view state restores collapsed nodes, selected element and scroll position after replacement" {
    const a = testing.allocator;
    var window_fixture: WindowFixture = undefined;
    try window_fixture.init(a, 10, 2);
    defer window_fixture.deinit();
    const fixture = try setup(a);
    defer {
        fixture.tree.deinit();
        fixture.model.deinit();
        a.destroy(fixture.model);
    }
    const Identity = struct {
        fn getId(_: *anyopaque, element: i32) []const u8 {
            const labels = [_][]const u8{ "zero", "one", "two", "three", "four", "five" };
            return labels[@intCast(element)];
        }
    };
    const identity: @import("../../../../browser/ui/tree/tree.zig").IdentityProvider(i32) = .{ .context = @constCast(&{}), .get_id = Identity.getId };
    try fixture.model.setChildren(null, &.{
        .{ .element = 0, .children = &.{.{ .element = 1 }} },
        .{ .element = 2, .children = &.{.{ .element = 3 }} },
        .{ .element = 4 },
        .{ .element = 5 },
    });
    _ = try fixture.model.setCollapsed(0, true, false);
    try fixture.tree.refresh();
    try window_fixture.paint(fixture.tree, ui.Rect.fromFloats(0, 0, 10, 2));
    fixture.tree.setSelectionNode(try fixture.model.getNode(3));
    fixture.tree.widget.view.setScrollTop(1);
    var state = try fixture.tree.getViewState(identity);
    defer state.deinit();
    try testing.expectEqualStrings("three", state.selection.?);
    try testing.expectEqual(false, state.expanded.get("zero").?);
    try testing.expectEqual(true, state.expanded.get("two").?);
    try fixture.model.setChildren(null, &.{.{ .element = 5 }});
    try fixture.tree.refresh();
    try fixture.model.setChildren(null, &.{
        .{ .element = 4 },
        .{ .element = 0, .children = &.{.{ .element = 1 }} },
        .{ .element = 2, .children = &.{.{ .element = 3 }} },
        .{ .element = 5 },
    });
    try fixture.tree.restoreViewState(identity, &state);
    try testing.expect(fixture.model.isCollapsed(0));
    try testing.expect(!fixture.model.isCollapsed(2));
    try testing.expectEqual(@as(i32, 3), fixture.tree.selectedElement().?);
    try testing.expectEqual(@as(f64, 1), fixture.tree.widget.view.scroll_top);
}
