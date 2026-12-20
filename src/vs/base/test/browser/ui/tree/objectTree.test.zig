// Port of the core ObjectTree view cases of
// `src/vs/base/test/browser/ui/tree/objectTree.test.ts`.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const object_tree = @import("../../../../browser/ui/tree/objectTree.zig");
const tree_contract = @import("../../../../browser/ui/tree/tree.zig");
const tree_defaults = @import("../../../../browser/ui/tree/treeDefaults.zig");
const tree_css = @import("../../../../browser/ui/tree/media/tree_css.zig");
const list_css = @import("../../../../browser/ui/list/media/list_css.zig");

const Tree = object_tree.ObjectTree(i32);
const Element = object_tree.ObjectTreeElement(i32);

var renderer_context: u8 = 0;

fn textTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    return @ptrCast(try container.appendChild(try container.ownerDocument().createText("")));
}

fn objectElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    details: list.DomRowDetails,
) anyerror!void {
    const node: *const Tree.Model.Node = @ptrCast(@alignCast(element));
    const value = node.element orelse return;
    var buffer: [16]u8 = undefined;
    const text = if (details.sticky)
        std.fmt.bufPrint(&buffer, "{d} S", .{value}) catch return error.InvalidCodepoint
    else
        std.fmt.bufPrint(&buffer, "{d}", .{value}) catch return error.InvalidCodepoint;
    const label: *ui.Node = @ptrCast(@alignCast(template));
    try label.setTextContent(text);
}

fn objectDomRenderer() list.DomRenderer {
    return .{
        .context = @ptrCast(&renderer_context),
        .template_id = 1,
        .render_template = textTemplate,
        .render_element = objectElement,
    };
}

var navigator_filter_context: u8 = 0;

fn evenElementFilter(_: *anyopaque, element: i32, _: tree_contract.TreeVisibility) tree_contract.TreeVisibility {
    return if (@mod(element, 2) == 0) .visible else .hidden;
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
};

fn paintTree(fixture: *WindowFixture, tree: anytype, rect: ui.Rect) !void {
    try tree.renderDom(fixture.window.document(), fixture.root, rect, null);
    try fixture.window.paintFrame();
}

const DomTreeCounter = struct {
    templates: usize = 0,
    elements: usize = 0,
    rows: usize = 0,
};

fn domTreeTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const counter: *DomTreeCounter = @ptrCast(@alignCast(context));
    counter.templates += 1;
    return @ptrCast(try container.appendChild(try container.ownerDocument().createText("")));
}

fn domTreeElement(
    context: *anyopaque,
    element: list.Element,
    _: usize,
    template_ptr: *anyopaque,
    details: list.DomRowDetails,
) anyerror!void {
    const counter: *DomTreeCounter = @ptrCast(@alignCast(context));
    counter.elements += 1;
    const node: *const Tree.Model.Node = @ptrCast(@alignCast(element));
    const value = node.element orelse return;
    const label: *ui.Node = @ptrCast(@alignCast(template_ptr));
    var buffer: [16]u8 = undefined;
    const text = if (details.sticky)
        try std.fmt.bufPrint(&buffer, "S{d}", .{value})
    else
        try std.fmt.bufPrint(&buffer, "{d}", .{value});
    try label.setTextContent(text);
}

test "ObjectTree: setChildren renders through AbstractTree" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", false, .{});
    tree.setDomRenderer(objectDomRenderer());

    const nested = [_]Element{.{ .element = 2 }};
    try tree.setChildren(null, &.{
        .{ .element = 0 },
        .{ .element = 1, .children = &nested },
    });
    try testing.expectEqual(@as(usize, 3), tree.count());
    try testing.expect(tree.hasElement(1));

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer tree.deinit();
    try paintTree(&fixture, tree, ui.Rect.fromFloats(0, 0, 10, 3));
    const grid = fixture.window.grid();
    try testing.expectEqual(@as(u32, '0'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(@as(u32, '1'), grid.cluster[grid.index(0, 1)]);
    try testing.expectEqual(@as(u32, '2'), grid.cluster[grid.index(0, 2)]);

    try testing.expect(try tree.setCollapsed(1, true, false));
    try testing.expectEqual(@as(usize, 2), tree.count());
}

test "ObjectTree: applies renderer row class names" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", false, .{});
    var renderer = objectDomRenderer();
    renderer.row_class = @backingInt(tree_css.Class.monaco_tl_row);
    tree.setDomRenderer(renderer);
    try tree.setChildren(null, &.{ .{ .element = 0 }, .{ .element = 1 } });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 2);
    defer fixture.deinit();
    defer tree.deinit();
    try paintTree(&fixture, tree, ui.Rect.fromFloats(0, 0, 10, 2));
    const host = tree.view.widget.view.dom_host orelse return error.MissingRowHost;
    var matching: usize = 0;
    for (host.rows.items) |row| {
        if (row.node.hasClass(@backingInt(tree_css.Class.monaco_tl_row))) matching += 1;
    }
    try testing.expectEqual(@as(usize, 2), matching);
}

test "ObjectTree: reports the flattened visible render count" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", false, .{});
    defer tree.deinit();

    try tree.setChildren(null, &.{
        .{
            .element = 0,
            .collapsible = true,
            .collapsed = false,
            .children = &.{
                .{ .element = 10 },
                .{ .element = 11 },
            },
        },
        .{
            .element = 1,
            .collapsible = true,
            .collapsed = true,
            .children = &.{
                .{ .element = 20 },
            },
        },
        .{ .element = 2 },
    });

    const expanded_root = try tree.getListRenderCount(null);
    const expanded_subtree = try tree.getListRenderCount(0);
    _ = try tree.setCollapsed(0, true, false);

    try testing.expectEqual(@as(usize, 5), expanded_root);
    try testing.expectEqual(@as(usize, 3), expanded_subtree);
    try testing.expectEqual(@as(usize, 3), try tree.getListRenderCount(null));
    try testing.expectEqual(@as(usize, 1), try tree.getListRenderCount(0));
}

test "ObjectTree: TreeNavigator should be able to navigate" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", false, .{});
    defer tree.deinit();

    try tree.setChildren(null, &.{
        .{ .element = 0, .children = &.{
            .{ .element = 10 },
            .{ .element = 11 },
            .{ .element = 12 },
        } },
        .{ .element = 1 },
        .{ .element = 2 },
    });

    var navigator = tree.navigate(null);

    try testing.expectEqual(@as(?i32, null), navigator.current());
    try testing.expectEqual(@as(?i32, 0), navigator.next());
    try testing.expectEqual(@as(?i32, 0), navigator.current());
    try testing.expectEqual(@as(?i32, 10), navigator.next());
    try testing.expectEqual(@as(?i32, 10), navigator.current());
    try testing.expectEqual(@as(?i32, 11), navigator.next());
    try testing.expectEqual(@as(?i32, 11), navigator.current());
    try testing.expectEqual(@as(?i32, 12), navigator.next());
    try testing.expectEqual(@as(?i32, 12), navigator.current());
    try testing.expectEqual(@as(?i32, 1), navigator.next());
    try testing.expectEqual(@as(?i32, 1), navigator.current());
    try testing.expectEqual(@as(?i32, 2), navigator.next());
    try testing.expectEqual(@as(?i32, 2), navigator.current());
    try testing.expectEqual(@as(?i32, 1), navigator.previous());
    try testing.expectEqual(@as(?i32, 1), navigator.current());
    try testing.expectEqual(@as(?i32, 12), navigator.previous());
    try testing.expectEqual(@as(?i32, 11), navigator.previous());
    try testing.expectEqual(@as(?i32, 10), navigator.previous());
    try testing.expectEqual(@as(?i32, 0), navigator.previous());
    try testing.expectEqual(@as(?i32, null), navigator.previous());
    try testing.expectEqual(@as(?i32, 0), navigator.next());
    try testing.expectEqual(@as(?i32, 10), navigator.next());
    try testing.expectEqual(@as(?i32, 0), navigator.first());
    try testing.expectEqual(@as(?i32, 2), navigator.last());
}

test "ObjectTree: TreeNavigator should skip collapsed nodes" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", false, .{});
    defer tree.deinit();

    try tree.setChildren(null, &.{
        .{ .element = 0, .collapsed = true, .children = &.{
            .{ .element = 10 },
            .{ .element = 11 },
            .{ .element = 12 },
        } },
        .{ .element = 1 },
        .{ .element = 2 },
    });

    var navigator = tree.navigate(null);

    try testing.expectEqual(@as(?i32, null), navigator.current());
    try testing.expectEqual(@as(?i32, 0), navigator.next());
    try testing.expectEqual(@as(?i32, 1), navigator.next());
    try testing.expectEqual(@as(?i32, 2), navigator.next());
    try testing.expectEqual(@as(?i32, null), navigator.next());
    try testing.expectEqual(@as(?i32, 2), navigator.previous());
    try testing.expectEqual(@as(?i32, 1), navigator.previous());
    try testing.expectEqual(@as(?i32, 0), navigator.previous());
    try testing.expectEqual(@as(?i32, null), navigator.previous());
    try testing.expectEqual(@as(?i32, 0), navigator.next());
    try testing.expectEqual(@as(?i32, 0), navigator.first());
    try testing.expectEqual(@as(?i32, 2), navigator.last());

    // A start node that is hidden by a collapsed ancestor has no list index,
    // matching upstream `getListIndex`'s revealed check.
    var hidden = tree.navigate(10);
    try testing.expectEqual(@as(?i32, null), hidden.current());
}

test "ObjectTree: TreeNavigator should skip filtered elements" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", false, .{});
    defer tree.deinit();

    try tree.setFilter(.{
        .context = @ptrCast(&navigator_filter_context),
        .filter = evenElementFilter,
    });
    try tree.setChildren(null, &.{
        .{ .element = 0, .children = &.{
            .{ .element = 10 },
            .{ .element = 11 },
            .{ .element = 12 },
        } },
        .{ .element = 1 },
        .{ .element = 2 },
    });

    var navigator = tree.navigate(null);

    try testing.expectEqual(@as(?i32, null), navigator.current());
    try testing.expectEqual(@as(?i32, 0), navigator.next());
    try testing.expectEqual(@as(?i32, 10), navigator.next());
    try testing.expectEqual(@as(?i32, 12), navigator.next());
    try testing.expectEqual(@as(?i32, 2), navigator.next());
    try testing.expectEqual(@as(?i32, null), navigator.next());
    try testing.expectEqual(@as(?i32, 2), navigator.previous());
    try testing.expectEqual(@as(?i32, 12), navigator.previous());
    try testing.expectEqual(@as(?i32, 10), navigator.previous());
    try testing.expectEqual(@as(?i32, 0), navigator.previous());
    try testing.expectEqual(@as(?i32, null), navigator.previous());
    try testing.expectEqual(@as(?i32, 0), navigator.next());
    try testing.expectEqual(@as(?i32, 10), navigator.next());
    try testing.expectEqual(@as(?i32, 0), navigator.first());
    try testing.expectEqual(@as(?i32, 2), navigator.last());

    // A filtered-out start node has no list index.
    var filtered = tree.navigate(11);
    try testing.expectEqual(@as(?i32, null), filtered.current());
}

test "ObjectTree: TreeNavigator should be able to start from node" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", false, .{});
    defer tree.deinit();

    try tree.setChildren(null, &.{
        .{ .element = 0, .children = &.{
            .{ .element = 10 },
            .{ .element = 11 },
            .{ .element = 12 },
        } },
        .{ .element = 1 },
        .{ .element = 2 },
    });

    var navigator = tree.navigate(1);

    try testing.expectEqual(@as(?i32, 1), navigator.current());
    try testing.expectEqual(@as(?i32, 2), navigator.next());
    try testing.expectEqual(@as(?i32, 2), navigator.current());
    try testing.expectEqual(@as(?i32, 1), navigator.previous());
    try testing.expectEqual(@as(?i32, 1), navigator.current());
    try testing.expectEqual(@as(?i32, 12), navigator.previous());
    try testing.expectEqual(@as(?i32, 11), navigator.previous());
    try testing.expectEqual(@as(?i32, 10), navigator.previous());
    try testing.expectEqual(@as(?i32, 0), navigator.previous());
    try testing.expectEqual(@as(?i32, null), navigator.previous());
    try testing.expectEqual(@as(?i32, 0), navigator.next());
    try testing.expectEqual(@as(?i32, 10), navigator.next());
    try testing.expectEqual(@as(?i32, 0), navigator.first());
    try testing.expectEqual(@as(?i32, 2), navigator.last());
}

test "ObjectTree: DOM templates reuse rows and keep sticky rows in the row host" {
    const allocator = testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 5 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 5 },
    });
    doc.setRoot(root);

    const tree = try Tree.init(allocator, "test", false, .{ .enable_sticky_scroll = true, .sticky_scroll_max_item_count = 1 });
    defer tree.deinit();

    var counter = DomTreeCounter{};
    tree.setDomRenderer(.{
        .context = &counter,
        .render_template = domTreeTemplate,
        .render_element = domTreeElement,
    });
    const children = [_]Element{ .{ .element = 1 }, .{ .element = 2 }, .{ .element = 3 }, .{ .element = 4 }, .{ .element = 5 }, .{ .element = 6 } };
    try tree.setChildren(null, &.{.{ .element = 0, .children = &children }});

    const rect = ui.Rect.fromFloats(0, 0, 10, 5);
    try tree.renderDom(doc, root, rect, null);
    try window.paintFrame();
    try testing.expectEqual(@as(usize, 5), counter.templates);
    try testing.expectEqual(@as(usize, 5), counter.elements);
    try testing.expectEqual(@as(usize, 5), tree.view.widget.view.domRowCount());
    const first = try window.grid().rowText(allocator, 0);
    defer allocator.free(first);
    try testing.expect(std.mem.startsWith(u8, first, "0"));

    // An unchanged repaint reuses the row templates and nodes.
    try tree.renderDom(doc, root, rect, null);
    try testing.expectEqual(@as(usize, 5), counter.templates);
    try testing.expectEqual(@as(usize, 10), counter.elements);

    // Scrolling projects the sticky ancestor into a separate overlay and
    // recycles the row that left the viewport.
    tree.view.widget.view.setScrollTop(1);
    try tree.renderDom(doc, root, rect, null);
    try window.paintFrame();
    try testing.expectEqual(@as(usize, 6), counter.templates);
    try testing.expectEqual(@as(usize, 1), tree.view.widget.view.dom_host.?.stickyRowCount());
    const sticky = tree.view.widget.view.dom_host.?.sticky_root.?.firstChild().?;
    try testing.expectEqualStrings("0", sticky.getAttribute("data-index").?);
    try testing.expectEqualStrings("0", sticky.getAttribute("data-sticky-index").?);
    const sticky_row = try window.grid().rowText(allocator, 0);
    defer allocator.free(sticky_row);
    try testing.expect(std.mem.startsWith(u8, sticky_row, "S0"));
}

fn moduloIdentityGetId(_: *anyopaque, element: i32) []const u8 {
    return switch (@mod(element, 100)) {
        0 => "0",
        1 => "1",
        2 => "2",
        3 => "3",
        else => unreachable,
    };
}

fn collectRenderedSelection(
    allocator: std.mem.Allocator,
    tree: *Tree,
    out: *std.array_list.Managed(i32),
) !void {
    out.clearRetainingCapacity();
    for (0..tree.count()) |index| {
        const node = tree.view.widget.view.domElement(index) orelse continue;
        if (!node.hasClass(@backingInt(list_css.Class.selected))) continue;
        const text = try node.textContentAlloc(allocator);
        defer allocator.free(text);
        try out.append(try std.fmt.parseInt(i32, text, 10));
    }
}

fn valuesIdentityGetId(_: *anyopaque, element: i32) []const u8 {
    return switch (@mod(element, 100)) {
        1 => "1",
        2 => "2",
        3 => "3",
        11 => "11",
        12 => "12",
        13 => "13",
        21 => "21",
        22 => "22",
        31 => "31",
        32 => "32",
        else => unreachable,
    };
}

test "ObjectTree: traits are preserved according to string identity" {
    const allocator = testing.allocator;
    var context: u8 = 0;
    const tree = try Tree.init(allocator, "test", false, .{
        .identity_provider = .{ .context = &context, .get_id = moduloIdentityGetId },
    });
    defer tree.deinit();

    try tree.setChildren(null, &.{
        .{ .element = 0 },
        .{ .element = 1 },
        .{ .element = 2 },
        .{ .element = 3 },
    });
    tree.view.setFocusNode(try tree.model.getNode(1));
    try testing.expectEqual(@as(?i32, 1), tree.view.focusedElement());

    try tree.setChildren(null, &.{
        .{ .element = 100 },
        .{ .element = 101 },
        .{ .element = 102 },
        .{ .element = 103 },
    });
    try testing.expectEqual(@as(?i32, 101), tree.view.focusedElement());

    tree.view.setSelectionNode(try tree.model.getNode(102));
    tree.view.setFocusNode(try tree.model.getNode(101));
    try testing.expectEqual(@as(?i32, 102), tree.view.selectedElement());
    try testing.expectEqual(@as(?i32, 101), tree.view.focusedElement());

    // A reorder still follows the traits by id rather than by row index.
    try tree.setChildren(null, &.{
        .{ .element = 202 },
        .{ .element = 203 },
        .{ .element = 200 },
        .{ .element = 201 },
    });
    try testing.expectEqual(@as(?i32, 202), tree.view.selectedElement());
    try testing.expectEqual(@as(?i32, 201), tree.view.focusedElement());
}

test "ObjectTree: rendered selection stays in sync with the tree selection when selected rows are spliced" {
    const allocator = testing.allocator;
    var identity_context: u8 = 0;
    const tree = try Tree.init(allocator, "test", false, .{
        .identity_provider = .{ .context = &identity_context, .get_id = valuesIdentityGetId },
        .multiple_selection_support = true,
    });
    tree.setDomRenderer(objectDomRenderer());

    const first_children = [_]Element{ .{ .element = 11 }, .{ .element = 12 } };
    const second_children = [_]Element{ .{ .element = 21 }, .{ .element = 22 } };
    const third_children = [_]Element{ .{ .element = 31 }, .{ .element = 32 } };
    try tree.setChildren(null, &.{
        .{ .element = 1, .children = &first_children },
        .{ .element = 2, .children = &second_children },
        .{ .element = 3, .children = &third_children },
    });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 12);
    defer fixture.deinit();
    defer tree.deinit();
    const rect = ui.Rect.fromFloats(0, 0, 20, 12);
    try paintTree(&fixture, tree, rect);

    tree.setSelection(&.{ 11, 21, 31 });
    try paintTree(&fixture, tree, rect);
    var rendered: std.array_list.Managed(i32) = .init(allocator);
    defer rendered.deinit();
    try collectRenderedSelection(allocator, tree, &rendered);
    try testing.expectEqualSlices(i32, &.{ 11, 21, 31 }, tree.getSelection());
    try testing.expectEqualSlices(i32, &.{ 11, 21, 31 }, rendered.items);

    const updated_children = [_]Element{ .{ .element = 11 }, .{ .element = 12 }, .{ .element = 13 } };
    try tree.setChildren(1, &updated_children);
    try paintTree(&fixture, tree, rect);
    try collectRenderedSelection(allocator, tree, &rendered);
    try testing.expectEqualSlices(i32, &.{ 11, 21, 31 }, tree.getSelection());
    try testing.expectEqualSlices(i32, &.{ 11, 21, 31 }, rendered.items);

    tree.rerender(31);
    tree.rerender(21);
    tree.rerender(11);
    try paintTree(&fixture, tree, rect);
    try collectRenderedSelection(allocator, tree, &rendered);
    try testing.expectEqualSlices(i32, &.{ 11, 21, 31 }, tree.getSelection());
    try testing.expectEqualSlices(i32, &.{ 11, 21, 31 }, rendered.items);

    const click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 0, .button = .left };
    try testing.expect(tree.handleMouse(&click));
    try paintTree(&fixture, tree, rect);
    try collectRenderedSelection(allocator, tree, &rendered);
    try testing.expectEqualSlices(i32, &.{1}, tree.getSelection());
    try testing.expectEqualSlices(i32, &.{1}, rendered.items);
}

test "ObjectTree: updateOptions preserves wrapped identity provider in view options" {
    const allocator = testing.allocator;
    var context: u8 = 0;
    const tree = try Tree.init(allocator, "test", false, .{
        .identity_provider = .{ .context = &context, .get_id = moduloIdentityGetId },
    });
    defer tree.deinit();

    try tree.setChildren(null, &.{
        .{ .element = 0 },
        .{ .element = 1 },
        .{ .element = 2 },
        .{ .element = 3 },
    });
    tree.view.prepareRender(ui.Rect.fromFloats(0, 0, 20, 4));
    const first_down = ui.MouseEvent{ .kind = .down, .x = 1, .y = 0, .button = .left };
    try testing.expect(tree.handleMouse(&first_down));
    try testing.expectEqual(@as(?i32, 0), tree.view.selectedElement());

    tree.updateOptions(.{ .indent = 12 });
    try testing.expect(tree.view.identity_provider != null);
    try testing.expectEqual(@as(usize, 12), tree.view.options.indent);

    const second_down = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left };
    try testing.expect(tree.handleMouse(&second_down));
    try testing.expectEqual(@as(?i32, 1), tree.view.selectedElement());

    // The provider is still wired into trait preservation after the update.
    tree.view.setFocusNode(try tree.model.getNode(1));
    try tree.setChildren(null, &.{
        .{ .element = 100 },
        .{ .element = 101 },
        .{ .element = 102 },
        .{ .element = 103 },
    });
    try testing.expectEqual(@as(?i32, 101), tree.view.focusedElement());
}

// Port of the `CompressibleObjectTree` cases of
// `src/vs/base/test/browser/ui/tree/objectTree.test.ts`.
//
// Terminal adaptation: rows are asserted from the window's presented cells
// instead of DOM text, and upstream `updateOptions({ compressionEnabled })` is
// `setCompressionEnabled`.

const compressible_tree = @import("../../../../browser/ui/tree/objectTree.zig");

const CompressibleTree = compressible_tree.CompressibleObjectTree(i32);
const CompressedElement = CompressibleTree.Element;

fn compressedElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    details: list.DomRowDetails,
) anyerror!void {
    const node: *const CompressibleTree.Node = @ptrCast(@alignCast(element));
    const compressed = node.element orelse return;
    var buffer: [128]u8 = undefined;
    var len: usize = 0;
    for (compressed.elements, 0..) |value, index| {
        if (index > 0) {
            if (len >= buffer.len) break;
            buffer[len] = '/';
            len += 1;
        }
        const part = std.fmt.bufPrint(buffer[len..], "{d}", .{value}) catch break;
        len += part.len;
    }
    if (details.sticky) {
        const suffix = " S";
        if (len + suffix.len <= buffer.len) {
            @memcpy(buffer[len..][0..suffix.len], suffix);
            len += suffix.len;
        }
    }
    const label: *ui.Node = @ptrCast(@alignCast(template));
    try label.setTextContent(buffer[0..len]);
}

fn compressedDomRenderer() list.DomRenderer {
    return .{
        .context = @ptrCast(&renderer_context),
        .template_id = 2,
        .render_template = textTemplate,
        .render_element = compressedElement,
    };
}

fn initCompressibleTree(allocator: std.mem.Allocator, enabled: bool) !*CompressibleTree {
    const tree = try CompressibleTree.init(allocator, "test", enabled, .{});
    tree.setDomRenderer(compressedDomRenderer());
    return tree;
}

fn expectCompressedRows(
    allocator: std.mem.Allocator,
    tree: *CompressibleTree,
    fixture: *WindowFixture,
    expected: []const []const u8,
) !void {
    try testing.expectEqual(expected.len, tree.count());
    if (expected.len == 0) return;

    try paintTree(fixture, tree, ui.Rect.fromFloats(0, 0, 24, @floatFromInt(expected.len)));
    for (expected, 0..) |want, y| {
        const text = try fixture.window.grid().rowText(allocator, y);
        defer allocator.free(text);
        try testing.expectEqualStrings(want, std.mem.trimEnd(u8, text, " "));
    }
}

test "CompressibleObjectTree: empty" {
    const allocator = testing.allocator;
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 24, 8);
    defer fixture.deinit();
    const tree = try initCompressibleTree(allocator, true);
    defer tree.deinit();

    try expectCompressedRows(allocator, tree, &fixture, &.{});
}

test "CompressibleObjectTree: simple" {
    const allocator = testing.allocator;
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 24, 8);
    defer fixture.deinit();
    const tree = try initCompressibleTree(allocator, true);
    defer tree.deinit();

    const nested = [_]CompressedElement{
        .{ .element = 10 },
        .{ .element = 11 },
        .{ .element = 12 },
    };
    try tree.setChildren(null, &.{
        .{ .element = 0, .children = &nested },
        .{ .element = 1 },
        .{ .element = 2 },
    });

    try expectCompressedRows(allocator, tree, &fixture, &.{ "0", "10", "11", "12", "1", "2" });
}

test "CompressibleObjectTree: compressed" {
    const allocator = testing.allocator;
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 24, 8);
    defer fixture.deinit();
    const tree = try initCompressibleTree(allocator, true);
    defer tree.deinit();

    const leaves = [_]CompressedElement{
        .{ .element = 1111 },
        .{ .element = 1112 },
        .{ .element = 1113 },
    };
    const c111 = [_]CompressedElement{.{ .element = 111, .children = &leaves }};
    const c11 = [_]CompressedElement{.{ .element = 11, .children = &c111 }};
    try tree.setChildren(null, &.{.{ .element = 1, .children = &c11 }});

    try expectCompressedRows(allocator, tree, &fixture, &.{ "1/11/111", "1111", "1112", "1113" });

    // Selection resolves to the last element of the compressed group.
    tree.setSelectionElement(11);
    try testing.expectEqual(@as(i32, 111), tree.selectionElement().?);

    try tree.setChildren(11, &.{
        .{ .element = 111 },
        .{ .element = 112 },
        .{ .element = 113 },
    });
    try expectCompressedRows(allocator, tree, &fixture, &.{ "1/11", "111", "112", "113" });

    try tree.setChildren(113, &.{.{ .element = 1131 }});
    try expectCompressedRows(allocator, tree, &fixture, &.{ "1/11", "111", "112", "113/1131" });

    try tree.setChildren(1131, &.{.{ .element = 1132 }});
    try expectCompressedRows(allocator, tree, &fixture, &.{ "1/11", "111", "112", "113/1131/1132" });

    try tree.setChildren(1131, &.{
        .{ .element = 1132 },
        .{ .element = 1133 },
    });
    try expectCompressedRows(allocator, tree, &fixture, &.{ "1/11", "111", "112", "113/1131", "1132", "1133" });
}

test "CompressibleObjectTree: enableCompression" {
    const allocator = testing.allocator;
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 24, 8);
    defer fixture.deinit();
    const tree = try initCompressibleTree(allocator, true);
    defer tree.deinit();

    const leaves = [_]CompressedElement{
        .{ .element = 1111 },
        .{ .element = 1112 },
        .{ .element = 1113 },
    };
    const c111 = [_]CompressedElement{.{ .element = 111, .children = &leaves }};
    const c11 = [_]CompressedElement{.{ .element = 11, .children = &c111 }};
    try tree.setChildren(null, &.{.{ .element = 1, .children = &c11 }});

    try expectCompressedRows(allocator, tree, &fixture, &.{ "1/11/111", "1111", "1112", "1113" });

    try tree.setCompressionEnabled(false);
    try expectCompressedRows(allocator, tree, &fixture, &.{ "1", "11", "111", "1111", "1112", "1113" });

    try tree.setCompressionEnabled(true);
    try expectCompressedRows(allocator, tree, &fixture, &.{ "1/11/111", "1111", "1112", "1113" });
}

// Ports of the sticky-scroll cases of
// `src/vs/base/test/browser/ui/tree/objectTree.test.ts`.
//
// Terminal adaptation: row heights are whole cells, so a sticky node is one
// row and the widget is asserted from the window's presented cells rather than
// from DOM elements. The sticky renderer marks its rows with `S` in column 2.

const abstract_tree = @import("../../../../browser/ui/tree/abstractTree.zig");

fn initStickyTree(
    allocator: std.mem.Allocator,
    options: Tree.Options,
) !*Tree {
    const tree = try Tree.init(allocator, "test", false, options);
    tree.setDomRenderer(objectDomRenderer());
    return tree;
}

fn renderTreeRows(tree: *Tree, fixture: *WindowFixture, height: usize) !void {
    try paintTree(fixture, tree, ui.Rect.fromFloats(0, 0, 10, @floatFromInt(height)));
}

fn expectRowStartsWith(fixture: *WindowFixture, allocator: std.mem.Allocator, y: usize, want: []const u8) !void {
    const text = try fixture.window.grid().rowText(allocator, y);
    defer allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, want));
}

test "ObjectTree: shows the default sticky node after its source row starts scrolling out" {
    const allocator = testing.allocator;
    const tree = try initStickyTree(allocator, .{
        .enable_sticky_scroll = true,
        .sticky_scroll_max_item_count = 1,
    });

    const children = [_]Element{
        .{ .element = 1 },
        .{ .element = 2 },
        .{ .element = 3 },
        .{ .element = 4 },
        .{ .element = 5 },
        .{ .element = 6 },
    };
    try tree.setChildren(null, &.{.{ .element = 0, .children = &children }});

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer tree.deinit();

    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 0), tree.view.stickyScrollNodes().len);
    try expectRowStartsWith(&fixture, allocator, 0, "0");

    tree.view.widget.view.setScrollTop(1);
    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);
    const sticky = tree.view.stickyScrollNodes()[0];
    try testing.expectEqual(@as(f64, 0), sticky.position);
    try testing.expectEqual(@as(f64, 1), sticky.height);
    const grid = fixture.window.grid();
    // Row 0 is the sticky copy of element 0; the list row it covers (element
    // 1) is hidden underneath it.
    try expectRowStartsWith(&fixture, allocator, 0, "0");
    try testing.expectEqual(@as(u32, 'S'), grid.cluster[grid.index(2, 0)]);
    try expectRowStartsWith(&fixture, allocator, 1, "2");
    try testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(2, 1)]);
}

test "ObjectTree: sticky scroll follows runtime option updates" {
    const allocator = testing.allocator;
    const tree = try initStickyTree(allocator, .{
        .enable_sticky_scroll = true,
        .sticky_scroll_max_item_count = 1,
    });
    const children = [_]Element{
        .{ .element = 1 },
        .{ .element = 2 },
        .{ .element = 3 },
        .{ .element = 4 },
        .{ .element = 5 },
        .{ .element = 6 },
    };
    try tree.setChildren(null, &.{.{ .element = 0, .children = &children }});

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer tree.deinit();
    tree.view.widget.view.setScrollTop(1);
    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);

    tree.view.updateOptions(.{ .enable_sticky_scroll = false });
    try testing.expectEqual(@as(usize, 0), tree.view.stickyScrollNodes().len);
    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 0), tree.view.stickyScrollNodes().len);

    tree.view.updateOptions(.{ .enable_sticky_scroll = true });
    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);
}

test "ObjectTree: evaluates a custom sticky source range once per scroll update" {
    const Calls = struct {
        count: usize = 0,
        last_element: i32 = -1,
        last_default_start: f64 = -1,
        last_default_end: f64 = -1,

        fn get(context: *anyopaque, element: *const anyopaque, default_range: abstract_tree.StickyScrollNodeSourceRange) ?abstract_tree.StickyScrollNodeSourceRange {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            self.last_element = @as(*const i32, @ptrCast(@alignCast(element))).*;
            self.last_default_start = default_range.start;
            self.last_default_end = default_range.end;
            return .{ .start = 1, .end = 2 };
        }
    };

    const allocator = testing.allocator;
    var calls = Calls{};
    const tree = try Tree.init(allocator, "test", false, .{
        .enable_sticky_scroll = true,
        .sticky_scroll_max_item_count = 1,
        .sticky_scroll_node_source_range_provider = .{
            .context = @ptrCast(&calls),
            .get = Calls.get,
        },
    });
    tree.setDomRenderer(objectDomRenderer());

    const children = [_]Element{
        .{ .element = 1 },
        .{ .element = 2 },
        .{ .element = 3 },
        .{ .element = 4 },
        .{ .element = 5 },
        .{ .element = 6 },
    };
    try tree.setChildren(null, &.{.{ .element = 0, .children = &children }});

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer tree.deinit();

    tree.view.widget.view.setScrollTop(1);
    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 0), tree.view.stickyScrollNodes().len);

    tree.view.widget.view.setScrollTop(2);
    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);
    try testing.expectEqual(@as(usize, 2), calls.count);
    try testing.expectEqual(@as(i32, 0), calls.last_element);
    try testing.expectEqual(@as(f64, 0), calls.last_default_start);
    try testing.expectEqual(@as(f64, 1), calls.last_default_end);
    try expectRowStartsWith(&fixture, allocator, 0, "0");
}

test "ObjectTree: shrinks a sticky node to its final pixel before the next root" {
    // Terminal adaptation: upstream rows are 20px tall, so its 1px, 59px and
    // 60px scroll offsets map to 0.05, 2.95 and 3 whole-cell rows. Sticky
    // positions and heights are therefore asserted in rows, with the final
    // visible sliver being 0.05 of a row (upstream's 1px).
    const allocator = testing.allocator;
    const tree = try initStickyTree(allocator, .{
        .enable_sticky_scroll = true,
        .sticky_scroll_max_item_count = 1,
    });

    try tree.setChildren(null, &.{
        .{ .element = 100, .children = &.{
            .{ .element = 1 },
            .{ .element = 10 },
        } },
        .{ .element = 2 },
        .{ .element = 3 },
        .{ .element = 4 },
        .{ .element = 5 },
        .{ .element = 6 },
    });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer tree.deinit();

    tree.view.widget.view.setScrollTop(0.05);
    try renderTreeRows(tree, &fixture, 5);
    tree.view.widget.view.setScrollTop(2.95);
    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);
    const sticky_before_boundary = tree.view.stickyScrollNodes()[0];
    try testing.expectApproxEqAbs(@as(f64, -0.95), sticky_before_boundary.position, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.0), sticky_before_boundary.height, 1e-9);
    try testing.expectApproxEqAbs(
        @as(f64, 0.05),
        sticky_before_boundary.position + sticky_before_boundary.height,
        1e-9,
    );

    tree.view.widget.view.setScrollTop(3.0);
    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 0), tree.view.stickyScrollNodes().len);
}

test "ObjectTree: sticky selection reveal reserves the sticky widget rows" {
    const allocator = testing.allocator;
    const tree = try initStickyTree(allocator, .{
        .enable_sticky_scroll = true,
    });

    const children = [_]Element{
        .{ .element = 1 },
        .{ .element = 2 },
        .{ .element = 3 },
        .{ .element = 4 },
        .{ .element = 5 },
        .{ .element = 6 },
    };
    try tree.setChildren(null, &.{.{ .element = 0, .children = &children }});

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer tree.deinit();
    tree.view.widget.view.setScrollTop(4);
    try renderTreeRows(tree, &fixture, 3);
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);

    // Selecting element 2 scrolls it under the row-0 sticky widget when the
    // padding is ignored; with the widget height reserved it lands on row 1.
    tree.view.setSelectionNode(try tree.model.getNode(2));
    try testing.expectEqual(@as(f64, 1), tree.view.widget.view.scroll_top);
    try renderTreeRows(tree, &fixture, 3);
    const grid = fixture.window.grid();
    try expectRowStartsWith(&fixture, allocator, 0, "0");
    try expectRowStartsWith(&fixture, allocator, 1, "2");
    try testing.expectEqual(@as(u32, 'S'), grid.cluster[grid.index(2, 0)]);
    try testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(2, 1)]);
}

test "ObjectTree: sticky widget keyboard focus follows upstream actions" {
    const allocator = testing.allocator;
    const tree = try initStickyTree(allocator, .{
        .enable_sticky_scroll = true,
        .sticky_scroll_max_item_count = 1,
    });
    tree.setFocus(true);

    const children = [_]Element{
        .{ .element = 1 },
        .{ .element = 2 },
        .{ .element = 3 },
        .{ .element = 4 },
        .{ .element = 5 },
        .{ .element = 6 },
    };
    try tree.setChildren(null, &.{.{ .element = 0, .children = &children }});

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer tree.deinit();
    tree.view.widget.view.setScrollTop(2);
    try renderTreeRows(tree, &fixture, 5);
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);

    // Clicking a sticky row reveals/selects the node in the tree
    // (`handleStickyScrollMouseEvent`), rather than focusing the widget.
    const down = ui.MouseEvent{ .kind = .down, .x = 3, .y = 0, .button = .left };
    try testing.expect(tree.handleMouse(&down));
    try testing.expect(!tree.view.stickyScrollFocused());
    try testing.expectEqual(@as(i32, 0), tree.view.selectedElement().?);
    try testing.expectEqual(@as(f64, 0), tree.view.widget.view.scroll_top);

    // Down from the keyboard-focused widget moves into the first child of the
    // last sticky node.
    tree.view.widget.view.setScrollTop(2);
    try renderTreeRows(tree, &fixture, 5);
    {
        const FocusEvents = struct {
            values: [2]bool = undefined,
            count: usize = 0,

            fn onChange(focused: bool, self: *@This()) !void {
                if (self.count >= self.values.len) return error.UnexpectedFocusChange;
                self.values[self.count] = focused;
                self.count += 1;
            }
        };
        var events: FocusEvents = .{};
        const subscription = try tree.view.on_did_change_sticky_scroll_focused.listenDisposable(&events, FocusEvents.onChange);
        defer subscription.dispose();
        try testing.expect(tree.view.focusStickyScroll());
        try testing.expect(tree.view.focusStickyScroll());
        try testing.expectEqual(1, events.count);
        var down_key = ui.KeyEvent{ .key = .down };
        try testing.expect(tree.handleKey(&down_key));
        try testing.expect(!tree.view.stickyScrollFocused());
        try testing.expectEqual(2, events.count);
        try testing.expectEqualSlices(bool, &.{ true, false }, &events.values);
    }
    try testing.expectEqual(@as(i32, 1), tree.view.selectedElement().?);

    // Enter on the sticky folder selects (reveals) it in the tree and returns
    // focus to the list, matching `list.stickyScrollselect`. Moving the focus
    // into the tree scrolled the list back to the top, so re-scroll first.
    tree.view.widget.view.setScrollTop(2);
    try renderTreeRows(tree, &fixture, 5);
    _ = tree.view.focusStickyScroll();
    var enter = ui.KeyEvent{ .key = .enter };
    try testing.expect(tree.handleKey(&enter));
    try testing.expect(!tree.view.stickyScrollFocused());
    try testing.expectEqual(@as(i32, 0), tree.view.selectedElement().?);

    // Left is `list.stickyScroll.collapse`: reveal then collapse.
    tree.view.widget.view.setScrollTop(2);
    try renderTreeRows(tree, &fixture, 5);
    _ = tree.view.focusStickyScroll();
    var left = ui.KeyEvent{ .key = .left };
    try testing.expect(tree.handleKey(&left));
    try testing.expect(tree.isCollapsed(0));
    try testing.expectEqual(@as(usize, 0), tree.view.stickyScrollNodes().len);
}

test "CompressibleObjectTree: sticky compression merges overflowing ancestors" {
    const allocator = testing.allocator;
    const tree = try CompressibleTree.init(allocator, "test", true, .{
        .enable_sticky_scroll = true,
    });
    tree.setDomRenderer(compressedDomRenderer());

    try tree.setChildren(null, &.{
        .{ .element = 1, .children = &.{
            .{ .element = 2, .children = &.{
                .{ .element = 3, .children = &.{
                    .{ .element = 4, .children = &.{
                        .{ .element = 5 },
                        .{ .element = 6 },
                    } },
                } },
                .{ .element = 7 },
            } },
        } },
        .{ .element = 8 },
        .{ .element = 9 },
    });
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 24, 5);
    defer fixture.deinit();
    try paintTree(&fixture, tree, ui.Rect.fromFloats(0, 0, 24, 5));
    try expectRowStartsWith(&fixture, allocator, 0, "1/2");
    try expectRowStartsWith(&fixture, allocator, 1, "3/4");
    try expectRowStartsWith(&fixture, allocator, 2, "5");

    tree.view.widget.view.setScrollTop(2);
    try paintTree(&fixture, tree, ui.Rect.fromFloats(0, 0, 24, 5));
    try testing.expectEqual(@as(usize, 2), tree.view.stickyScrollNodes().len);
    try expectRowStartsWith(&fixture, allocator, 0, "1/2");
    try expectRowStartsWith(&fixture, allocator, 1, "3/4");
    try expectRowStartsWith(&fixture, allocator, 2, "7");
    try expectRowStartsWith(&fixture, allocator, 3, "8");
    try expectRowStartsWith(&fixture, allocator, 4, "9");

    // With a one-row sticky limit, the two ancestor rows compress into one
    // `1/2/3/4` row, like `CompressibleStickyScrollDelegate`.
    const compressed = try CompressibleTree.init(allocator, "test", true, .{
        .enable_sticky_scroll = true,
        .sticky_scroll_max_item_count = 1,
    });
    compressed.setDomRenderer(compressedDomRenderer());
    try compressed.setChildren(null, &.{
        .{ .element = 1, .children = &.{
            .{ .element = 2, .children = &.{
                .{ .element = 3, .children = &.{
                    .{ .element = 4, .children = &.{
                        .{ .element = 5 },
                        .{ .element = 6 },
                    } },
                } },
                .{ .element = 7 },
            } },
        } },
        .{ .element = 8 },
        .{ .element = 9 },
    });
    var compressed_fixture: WindowFixture = undefined;
    try compressed_fixture.init(allocator, 24, 5);
    defer compressed_fixture.deinit();
    defer tree.deinit();
    defer compressed.deinit();
    try paintTree(&compressed_fixture, compressed, ui.Rect.fromFloats(0, 0, 24, 5));
    compressed.view.widget.view.setScrollTop(2);
    try paintTree(&compressed_fixture, compressed, ui.Rect.fromFloats(0, 0, 24, 5));
    try testing.expectEqual(@as(usize, 1), compressed.view.stickyScrollNodes().len);
    try expectRowStartsWith(&compressed_fixture, allocator, 0, "1/2/3/4");
    try expectRowStartsWith(&compressed_fixture, allocator, 1, "6");
    try expectRowStartsWith(&compressed_fixture, allocator, 2, "7");
    try expectRowStartsWith(&compressed_fixture, allocator, 3, "8");
    try expectRowStartsWith(&compressed_fixture, allocator, 4, "9");

    // Selecting element 2 (the compressed `1/2` row) descends into the
    // compressed group; its ancestor row count is used as reveal padding.
    const node = try tree.model.getNode(2);
    try testing.expectEqual(@as(f64, 0), tree.view.nodePositionTopBelowWidget(node));
}

test "ObjectTree: sticky scroll with find filter mode stays in sync without panicking" {
    const allocator = testing.allocator;
    const tree = try initStickyTree(allocator, .{
        .enable_sticky_scroll = true,
        .sticky_scroll_max_item_count = 2,
    });

    const LabelProvider = struct {
        buf: [16]u8 = undefined,
        fn label(ctx: *anyopaque, raw: *const anyopaque) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const value: *const i32 = @ptrCast(@alignCast(raw));
            return std.fmt.bufPrint(&self.buf, "item-{d}", .{value.*}) catch "";
        }
    };
    var provider = LabelProvider{};
    tree.view.setFindLabelProvider(&provider, LabelProvider.label);

    const children = [_]Element{
        .{ .element = 10 },
        .{ .element = 11 },
        .{ .element = 20 },
        .{ .element = 21 },
        .{ .element = 22 },
        .{ .element = 23 },
    };
    try tree.setChildren(null, &.{
        .{ .element = 0, .children = &children },
        .{ .element = 1 },
        .{ .element = 2 },
    });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 16, 4);
    defer fixture.deinit();
    defer tree.deinit();

    tree.view.setFindMode(.filter);
    try tree.view.setFindPattern("item-2");
    try testing.expectEqual(@as(usize, 6), tree.count());

    tree.view.widget.view.setScrollTop(2);
    try renderTreeRows(tree, &fixture, 4);
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);
    try testing.expectEqual(@as(i32, 0), tree.view.stickyScrollNodes()[0].node.element.?);

    // Clearing pattern restores all 9 rows and keeps sticky scroll valid.
    try tree.view.setFindPattern("");
    try testing.expectEqual(@as(usize, 9), tree.count());
    try renderTreeRows(tree, &fixture, 4);
}

test "CompressibleObjectTree: clicking compressed overflow sticky row activates its source row" {
    const allocator = testing.allocator;
    const tree = try CompressibleTree.init(allocator, "test", true, .{
        .enable_sticky_scroll = true,
        .sticky_scroll_max_item_count = 1,
    });
    tree.setDomRenderer(compressedDomRenderer());
    tree.setFocus(true);

    try tree.setChildren(null, &.{
        .{ .element = 1, .children = &.{
            .{ .element = 2, .children = &.{
                .{ .element = 3, .children = &.{
                    .{ .element = 4, .children = &.{
                        .{ .element = 5 },
                        .{ .element = 6 },
                    } },
                } },
                .{ .element = 7 },
            } },
        } },
        .{ .element = 8 },
        .{ .element = 9 },
    });
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 24, 5);
    defer fixture.deinit();
    defer tree.deinit();

    tree.view.widget.view.setScrollTop(2);
    try paintTree(&fixture, tree, ui.Rect.fromFloats(0, 0, 24, 5));
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);

    // Clicking the synthesized compressed overflow sticky row (1/2/3/4)
    // must select row 0 (`1/2`) via `sticky.start_index` rather than failing.
    const click = ui.MouseEvent{ .kind = .down, .x = 2, .y = 0, .button = .left };
    try testing.expect(tree.handleMouse(&click));
    try testing.expectEqual(@as(i32, 2), tree.selectionElement().?);
}

test "CompressibleObjectTree: enabling sticky scroll dynamically merges overflow ancestors" {
    const allocator = testing.allocator;
    const tree = try CompressibleTree.init(allocator, "test", true, .{
        .enable_sticky_scroll = false,
        .sticky_scroll_max_item_count = 1,
    });
    tree.setDomRenderer(compressedDomRenderer());

    try tree.setChildren(null, &.{
        .{ .element = 1, .children = &.{
            .{ .element = 2, .children = &.{
                .{ .element = 3, .children = &.{
                    .{ .element = 4, .children = &.{
                        .{ .element = 5 },
                        .{ .element = 6 },
                    } },
                } },
                .{ .element = 7 },
            } },
        } },
        .{ .element = 8 },
        .{ .element = 9 },
    });
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 24, 5);
    defer fixture.deinit();
    defer tree.deinit();

    tree.view.widget.view.setScrollTop(2);
    try paintTree(&fixture, tree, ui.Rect.fromFloats(0, 0, 24, 5));
    try testing.expectEqual(@as(usize, 0), tree.view.stickyScrollNodes().len);

    tree.updateOptions(.{ .enable_sticky_scroll = true });
    try paintTree(&fixture, tree, ui.Rect.fromFloats(0, 0, 24, 5));
    try testing.expectEqual(@as(usize, 1), tree.view.stickyScrollNodes().len);
    try expectRowStartsWith(&fixture, allocator, 0, "1/2/3/4");
}

test "ObjectTree: right arrow skips hidden first child and selectAll selects all visible rows" {
    const allocator = testing.allocator;
    const tree = try Tree.init(allocator, "test", false, .{});
    defer tree.deinit();
    tree.setFocus(true);

    const Filter = struct {
        fn filter(_: *anyopaque, value: i32, _: tree_contract.TreeVisibility) tree_contract.TreeVisibility {
            if (value == 10) return .hidden;
            return .visible;
        }
    };
    var ctx: u8 = 0;
    try tree.setFilter(.{ .context = &ctx, .filter = Filter.filter });

    const children = [_]Element{
        .{ .element = 10 },
        .{ .element = 11 },
        .{ .element = 12 },
    };
    try tree.setChildren(null, &.{
        .{ .element = 0, .children = &children },
        .{ .element = 1 },
    });
    try testing.expectEqual(@as(usize, 4), tree.count());

    tree.setSelectionElement(0);
    var right = ui.KeyEvent{ .key = .right };
    try testing.expect(tree.handleKey(&right));
    try testing.expectEqual(@as(i32, 11), tree.selectionElement().?);

    // Selection trait survives collapsing and re-expanding ancestor.
    _ = try tree.setCollapsed(0, true, false);
    try testing.expectEqual(@as(usize, 2), tree.count());
    _ = try tree.setCollapsed(0, false, false);
    try testing.expectEqual(@as(usize, 4), tree.count());
    try testing.expectEqual(@as(i32, 11), tree.selectionElement().?);

    // Progressive scoped selectAll (matching upstream `list.selectAll`):
    // 1st: visible children under parent 0 ({11, 12}) -> 2
    // 2nd: include parent scope 0 ({0, 11, 12}) -> 3
    // 3rd: expand to root ({0, 11, 12, 1}) -> 4
    tree.view.selectAll();
    try testing.expectEqual(@as(usize, 2), tree.getSelection().len);
    tree.view.selectAll();
    try testing.expectEqual(@as(usize, 3), tree.getSelection().len);
    tree.view.selectAll();
    try testing.expectEqual(@as(usize, 4), tree.getSelection().len);

    // CollapseAllAction collapses every node and clears selection/focus.
    var collapse_all = tree_defaults.CollapseAllAction(Tree).init(tree, true);
    collapse_all.run();
    try testing.expect(tree.isCollapsed(0));
    try testing.expectEqual(@as(usize, 0), tree.getSelection().len);
    try testing.expectEqual(@as(usize, 2), tree.count());
}
