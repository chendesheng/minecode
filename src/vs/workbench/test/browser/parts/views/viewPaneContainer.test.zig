// Terminal coverage for the PaneView layout, focus, toolbar, and drag paths.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const views = @import("../../../../common/views.zig");
const model_mod = @import("../../../../services/views/common/viewContainerModel.zig");
const container_mod = @import("../../../../browser/parts/views/viewPaneContainer.zig");
const sash_css = @import("../../../../../base/browser/ui/sash/sash_css.zig");

const TestPane = struct {
    renders: usize = 0,
    actions_run: usize = 0,
    actions_list: []const views.TitleAction = &.{},

    fn render(context: *anyopaque, _: ui.Rect, _: bool) anyerror!void {
        const self: *TestPane = @ptrCast(@alignCast(context));
        self.renders += 1;
    }
    fn key(_: *anyopaque, _: *ui.KeyEvent) anyerror!bool {
        return false;
    }
    fn mouse(_: *anyopaque, _: *const ui.MouseEvent, _: ui.Rect) anyerror!bool {
        return false;
    }
    fn runAction(context: *anyopaque, _: []const u8) void {
        const self: *TestPane = @ptrCast(@alignCast(context));
        self.actions_run += 1;
    }
    fn actions(context: *anyopaque) []const views.TitleAction {
        const self: *TestPane = @ptrCast(@alignCast(context));
        return self.actions_list;
    }
};

test "ViewPaneContainer: mounted body events and sash capture follow the DOM across redraw" {
    const dom_list = @import("../../../../../base/browser/ui/list/listView.zig");
    const Probe = struct {
        moves: usize = 0,
        wheels: usize = 0,
        wheel_index: ?usize = null,
        fn mount(_: *anyopaque, parent: *ui.Node) !void {
            if (parent.firstChild() != null) return;
            const child = try parent.appendChild(try parent.ownerDocument().createElement(.div));
            child.setFocusable(true);
            try dom_list.setRowIndex(child, 42);
            const label = try child.appendChild(try parent.ownerDocument().createElement(.span));
            label.setFocusable(true);
            _ = try label.appendText("row");
        }
        fn mouse(context: *anyopaque, event: *const ui.MouseEvent, _: ui.Rect) !bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (event.kind == .move) self.moves += 1;
            if (event.kind == .wheel) {
                self.wheel_index = null;
                var current = event.target;
                while (current) |node| : (current = node.parent) {
                    if (!node.isElement()) continue;
                    const value = node.getAttribute("data-index") orelse continue;
                    self.wheel_index = std.fmt.parseUnsigned(usize, value, 10) catch continue;
                    break;
                }
                self.wheels += 1;
            }
            return true;
        }
        fn render(_: *anyopaque, _: ui.Rect, _: bool) !void {}
        fn actions(_: *anyopaque) []const views.TitleAction {
            return &.{};
        }
    };
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "scm", .title = "Source Control", .icon = "" });
    defer model.deinit();
    var first: Probe = .{};
    var second: Probe = .{};
    const panes = [_]container_mod.Pane{
        .{ .id = "changes", .title = "Changes", .context = &first, .mount = Probe.mount, .render_body = Probe.render, .handle_key = TestPane.key, .handle_mouse = Probe.mouse, .title_actions = Probe.actions },
        .{ .id = "graph", .title = "Graph", .context = &second, .mount = Probe.mount, .render_body = Probe.render, .handle_key = TestPane.key, .handle_mouse = Probe.mouse, .title_actions = Probe.actions },
    };
    for (panes, 0..) |pane, index| try model.addView(.{ .id = pane.id, .name = pane.title, .order = @intCast(index), .weight = 40 });
    var window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 12 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect = ui.Rect.fromFloats(0, 0, 20, 12);
    try container.create(root);
    container.setVisible(true);
    try container.render(rect, true, null);
    const retained_sash_layer = container.sash_body.element.?;
    const retained_sash = if (container.sash_nodes.items.len > 0) container.sash_nodes.items[0] else null;
    const retained_sash_span = if (retained_sash) |node| node.firstChild() else null;
    // A same-size repaint and a width/height resize keep the sash layer and
    // the first separator's node, span and text node alive.
    const resized_rect = ui.Rect.fromFloats(0, 0, 24, 11);
    try container.render(resized_rect, true, null);
    try testing.expectEqual(retained_sash_layer, container.sash_body.element.?);
    if (retained_sash) |node| {
        try testing.expectEqual(node, container.sash_nodes.items[0]);
        try testing.expectEqual(retained_sash_span, node.firstChild());
    }
    try container.render(rect, true, null);
    try testing.expectEqual(retained_sash_layer, container.sash_body.element.?);
    if (retained_sash) |node| try testing.expectEqual(node, container.sash_nodes.items[0]);
    const graph_y = container.bodyRect("graph").?.y.snap();
    const child = (try window.elementFromPoint(1, graph_y)).?;
    _ = child.focus();
    try testing.expectEqualStrings("graph", model.activeView().?);
    var wheel: ui.MouseEvent = .{ .kind = .wheel, .x = 1, .y = graph_y, .delta_y = 1 };
    _ = try window.dispatchMouseAt(&wheel);
    try testing.expectEqual(@as(usize, 1), second.wheels);
    try testing.expectEqual(@as(usize, 0), first.wheels);
    try testing.expectEqual(@as(?usize, 42), second.wheel_index);

    const captures = doc.active_capture_listeners;
    var header: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 2, .y = container.sections.items[0].header_rect.y.snap() };
    _ = try window.dispatchMouseAt(&header);
    try testing.expectEqual(captures + 1, doc.active_capture_listeners);
    try container.render(rect, true, null);
    var release_header: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = header.x, .y = header.y };
    _ = try window.dispatchMouseAt(&release_header);
    try testing.expectEqual(captures, doc.active_capture_listeners);
    try testing.expect(model.isCollapsed("changes"));
    _ = doc.dispatchKey(.right, .{});
    try testing.expect(!model.isCollapsed("changes"));
    try container.render(rect, true, null);
    const sash_y = container.sashes.items[0].rect.y.snap();
    try window.ensureLayout();
    const targets = try ui.hint_overlay.collectDomTargets(allocator, doc, rect, null);
    defer allocator.free(targets);
    for (targets) |target| try testing.expect(target.node != container.sash_nodes.items[0]);
    var press: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 1, .y = sash_y };
    _ = try window.dispatchMouseAt(&press);
    try testing.expect(container.sash_dragging != null);
    try testing.expectEqual(captures + 1, doc.active_capture_listeners);
    try container.render(rect, true, null);
    var move: ui.MouseEvent = .{ .kind = .move, .x = 1, .y = graph_y };
    _ = try window.dispatchMouseAt(&move);
    try testing.expectEqual(@as(usize, 0), second.moves);
    var release: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = 1, .y = graph_y };
    _ = try window.dispatchMouseAt(&release);
    try testing.expect(container.sash_dragging == null);
    try testing.expectEqual(captures, doc.active_capture_listeners);
    try container.render(rect, true, null);
    try testing.expect(container.sashes.items[0].rect.y.snap() > sash_y);
    press.y = container.sashes.items[0].rect.y.snap();
    _ = try window.dispatchMouseAt(&press);
    try testing.expect(container.sash_dragging != null);
    const graph_rect_before = container.bodyRect("graph").?;
    const focused_graph = (try window.elementFromPoint(graph_rect_before.x.snap(), graph_rect_before.y.snap())).?;
    _ = focused_graph.focus();
    try testing.expectEqual(@as(?*ui.Node, focused_graph), doc.focusedElement());
    model.removeView("graph");
    container.removePane("graph");
    try testing.expectEqual(captures, doc.active_capture_listeners);
    try testing.expect(container.sash_dragging == null);
    try container.render(rect, true, null);
    try testing.expect(doc.focusedElement() == null);
    if (try window.elementFromPoint(graph_rect_before.x.snap(), graph_rect_before.y.snap())) |hit| {
        try testing.expect(hit != focused_graph);
    }
    try window.paintFrame();
    const removed_row = try window.grid().rowText(allocator, graph_rect_before.y.snap());
    defer allocator.free(removed_row);
    try testing.expect(std.mem.trim(u8, removed_row, " ").len == 0);
    _ = try window.dispatchMouseAt(&wheel);
    try testing.expectEqual(@as(usize, 1), second.wheels);
    try testing.expectEqual(@as(usize, 1), first.wheels);
}

test "ViewPaneContainer: sash enablement follows pane minimums and blocks disabled drags" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "scm", .title = "Source Control", .icon = "" });
    defer model.deinit();
    var first: TestPane = .{};
    var second: TestPane = .{};
    const panes = [_]container_mod.Pane{
        .{ .id = "changes", .title = "Changes", .context = &first, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "graph", .title = "Graph", .context = &second, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    try model.addView(.{ .id = "changes", .name = "Changes", .order = 0, .weight = 1 });
    try model.addView(.{ .id = "graph", .name = "Graph", .order = 1, .weight = 1000 });
    var window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 12 });
    defer window.deinit();
    const doc = window.document();
    _ = try doc.registerSheet(sash_css.sheet);
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect = ui.Rect.fromFloats(0, 0, 20, 12);
    try container.create(root);
    container.setVisible(true);
    try container.render(rect, true, null);

    // The first pane is at its minimum: only growing it remains possible.
    try testing.expect(container.body_rows.items[0] == 1);
    try testing.expect(container.body_rows.items[1] > 1);
    try testing.expect(container.sash_nodes.items[0].hasClass(sash_css.Class.horizontal_minimum));
    const sash_y = container.sashes.items[0].rect.y.snap();
    try window.paintFrame();
    const at = window.grid().index(1, sash_y);
    const idle_color = window.grid().fg[at];
    var move: ui.MouseEvent = .{ .kind = .move, .x = 1, .y = sash_y };
    _ = try window.dispatchMouseAt(&move);
    try testing.expectEqual(ui.Pointer.s_resize, container.sashPointer().?);
    try container.render(rect, true, null);
    try window.paintFrame();
    try testing.expectEqual(idle_color, window.grid().fg[at]);

    var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 1, .y = sash_y };
    _ = try window.dispatchMouseAt(&down);
    try testing.expect(container.sash_dragging != null);
    try container.render(rect, true, null);
    try window.paintFrame();
    try testing.expect(window.grid().fg[at] != idle_color);
    var blocked: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = 1, .y = sash_y -| 4 };
    _ = try window.dispatchMouseAt(&blocked);
    try testing.expectEqual(@as(usize, 1), container.body_rows.items[0]);
    var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = 1, .y = sash_y };
    _ = try window.dispatchMouseAt(&up);
    try testing.expect(container.sash_dragging == null);

    // The second pane at its minimum makes the boundary AtMaximum.
    for (model.views.items, 0..) |*descriptor, index| {
        descriptor.size = null;
        descriptor.weight = if (index == 0) 1000 else 1;
    }
    try container.render(rect, true, null);
    try testing.expect(container.body_rows.items[1] == 1);
    try testing.expect(container.sash_nodes.items[0].hasClass(sash_css.Class.horizontal_maximum));
    try testing.expectEqual(ui.Pointer.n_resize, container.sashPointer().?);

    // Both panes at their minimums: the boundary is disabled and blocks a drag.
    for (model.views.items) |*descriptor| {
        descriptor.size = null;
        descriptor.weight = 40;
    }
    const compact = ui.Rect.fromFloats(0, 0, 20, 5);
    try container.render(compact, true, null);
    try testing.expect(container.body_rows.items[0] == 1 and container.body_rows.items[1] == 1);
    try testing.expect(container.sash_nodes.items[0].hasClass(sash_css.Class.disabled));
    try testing.expect(container.sashPointer() == null);
    const captures = doc.active_capture_listeners;
    down = .{ .kind = .down, .button = .left, .x = 1, .y = container.sashes.items[0].rect.y.snap() };
    _ = try window.dispatchMouseAt(&down);
    try testing.expect(container.sash_dragging == null);
    try testing.expectEqual(captures, doc.active_capture_listeners);
    try testing.expect(container.sash_nodes.items[0].hasClass(sash_css.Class.disabled));
}

test "ViewPaneContainer: splits rows by weight and collapses to a header" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "scm", .title = "Source Control", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "changes", .name = "Changes", .order = 1, .weight = 40 });
    try model.addView(.{ .id = "graph", .name = "Graph", .order = 2, .weight = 40 });

    var first = TestPane{};
    var second = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "changes", .title = "Changes", .context = &first, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "graph", .title = "Graph", .context = &second, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions, .show_actions = .when_expanded },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }

    const rect = ui.Rect.fromFloats(0, 0, 20, 10);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 2), container.sections.items.len);
    try testing.expectEqual(@as(f64, 1), container.sections.items[0].header_rect.floatH());
    try testing.expectEqual(@as(f64, 4), container.sections.items[0].body_rect.floatH());
    try testing.expectEqual(@as(f64, 3), container.sections.items[1].body_rect.floatH());
    const changes_body = container.sections.items[0].body_rect.floatH();
    const graph_body = container.sections.items[1].body_rect.floatH();

    model.setCollapsed("graph", true);
    try container.layout(rect);
    try testing.expectEqual(@as(f64, 0), container.sections.items[1].body_rect.floatH());
    try testing.expect(container.sections.items[0].body_rect.floatH() > changes_body);
    try testing.expect(container.sections.items[0].body_rect.floatH() >= changes_body + graph_body - 1);

    // Clicking the (now bottom) Graph header toggles it.
    const graph_header_y = ui.cell.snap(container.sections.items[1].header_rect.floatY());
    const header_hit = container.hitTest(rect, 1, graph_header_y);
    try testing.expect(header_hit != null);
    var click = ui.MouseEvent{ .kind = .click, .x = 1, .y = graph_header_y, .button = .left };
    try testing.expect(try container.handleMouse(&click, rect));
    try testing.expect(!model.isCollapsed("graph"));
}

test "ViewPaneContainer: pointer motion over a header never toggles the section" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "scm", .title = "Source Control", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "changes", .name = "Changes", .order = 1, .weight = 40 });
    try model.addView(.{ .id = "graph", .name = "Graph", .order = 2, .weight = 40 });

    var first = TestPane{};
    var graph_actions = [_]views.TitleAction{
        .{ .id = "graph.refresh", .label = "Refresh", .glyph = '\u{27F3}' },
    };
    var second = TestPane{ .actions_list = &graph_actions };
    const panes = [_]container_mod.Pane{
        .{ .id = "changes", .title = "Changes", .context = &first, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "graph", .title = "Graph", .context = &second, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions, .show_actions = .when_expanded },
    };
    var ui_window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 10 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }

    const rect = ui.Rect.fromFloats(0, 0, 20, 10);
    try container.create(parent);
    try container.render(rect, false, null);
    try ui_window.paintFrame();

    const header_y = ui.cell.snap(container.sections.items[1].header_rect.floatY());
    const action_node = blk: {
        for (container.headers.items[1].nodes.items) |entry| {
            if (entry.id.len != 0) break :blk entry.node;
        }
        return error.TestUnexpectedResult;
    };
    var over_title = ui.MouseEvent{ .kind = .move, .x = 1, .y = header_y };
    try testing.expect(try container.handleMouse(&over_title, rect));
    try testing.expect(!model.isCollapsed("graph"));
    try testing.expect(!action_node.isHovered());

    // Motion over a title action marks it hovered (the ui library paints the
    // declared HoverStyle) but never runs it or toggles the section.
    var action_x: ?usize = null;
    var x: usize = 19;
    while (x > 0) : (x -= 1) {
        const hit = container.hitTest(rect, x, header_y) orelse continue;
        if (std.meta.activeTag(hit) == .action) {
            action_x = x;
            break;
        }
    }
    try testing.expect(action_x != null);
    container.setHoveredAt(action_x.?, header_y);
    try testing.expect(action_node.isHovered());
    var over_action = ui.MouseEvent{ .kind = .move, .x = action_x.?, .y = header_y };
    try testing.expect(try container.handleMouse(&over_action, rect));
    try testing.expect(!model.isCollapsed("graph"));

    // Leaving the header clears the action hover.
    container.setHoveredAt(1, header_y + 1);
    try testing.expect(!action_node.isHovered());
    container.setHoveredAt(action_x.?, header_y);
    try testing.expect(action_node.isHovered());
    container.clearHover();
    try testing.expect(parent.ownerDocument().hoverTarget() == null);
    try testing.expect(!action_node.isHovered());

    // A header rebuild (here: activation + focus changes the signature) keeps
    // the pointer cell; the surface re-resolves it against the new nodes.
    container.setHoveredAt(action_x.?, header_y);
    container.setActive("graph");
    try container.render(rect, true, null);
    try ui_window.paintFrame();
    const rebuilt_action = blk: {
        for (container.headers.items[1].nodes.items) |entry| {
            if (entry.id.len != 0) break :blk entry.node;
        }
        return error.TestUnexpectedResult;
    };
    try testing.expect(rebuilt_action.isHovered());
    container.clearHover();

    // Releasing the pointer or a non-left press does not toggle either.
    var release = ui.MouseEvent{ .kind = .up, .x = 1, .y = header_y, .button = .left };
    try testing.expect(try container.handleMouse(&release, rect));
    try testing.expect(!model.isCollapsed("graph"));
    var right_press = ui.MouseEvent{ .kind = .down, .x = 1, .y = header_y, .button = .right };
    try testing.expect(try container.handleMouse(&right_press, rect));
    try testing.expect(!model.isCollapsed("graph"));

    // The left click (upstream's header click listener) toggles.
    var click = ui.MouseEvent{ .kind = .click, .x = 1, .y = header_y, .button = .left };
    try testing.expect(try container.handleMouse(&click, rect));
    try testing.expect(model.isCollapsed("graph"));
}

test "ViewPaneContainer: a single visible view merges into the container" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "scm", .title = "Source Control", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "changes", .name = "Changes", .order = 1, .weight = 40 });
    try model.addView(.{ .id = "graph", .name = "Graph", .order = 2, .weight = 40, .visible = false });

    var first = TestPane{};
    var second = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "changes", .title = "Changes", .context = &first, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "graph", .title = "Graph", .context = &second, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions, .show_actions = .when_expanded },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }

    const rect = ui.Rect.fromFloats(0, 0, 20, 10);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 1), container.sections.items.len);
    try testing.expectEqual(@as(f64, 0), container.sections.items[0].header_rect.floatH());
    try testing.expectEqual(@as(f64, 10), container.sections.items[0].body_rect.floatH());
    try testing.expectEqualStrings("changes", container.sections.items[0].id);
}

test "ViewPaneContainer: CSS action visibility and keyboard focus follow pane state" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "scm", .title = "Source Control", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "changes", .name = "Changes", .order = 1 });
    try model.addView(.{ .id = "graph", .name = "Graph", .order = 2 });
    var first = TestPane{ .actions_list = &.{.{ .id = "changes.refresh", .label = "Refresh", .glyph = '↻' }} };
    var second = TestPane{ .actions_list = &.{.{ .id = "graph.refresh", .label = "Refresh", .glyph = '↻' }} };
    const panes = [_]container_mod.Pane{
        .{ .id = "changes", .title = "Changes", .context = &first, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions, .run_title_action = TestPane.runAction },
        .{ .id = "graph", .title = "Graph", .context = &second, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions, .show_actions = .when_expanded },
    };
    var ui_window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 12 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect: ui.Rect = ui.Rect.fromFloats(0, 0, 20, 12);
    try container.create(parent);
    try container.render(rect, false, null);
    try ui_window.paintFrame();
    try testing.expectEqual(@as(usize, 0), container.headers.items[0].actions.len);
    try testing.expectEqual(@as(usize, 1), container.headers.items[1].actions.len);
    container.always_show_header_actions = true;
    try container.render(rect, false, null);
    try testing.expectEqual(@as(usize, 1), container.headers.items[0].actions.len);
    container.always_show_header_actions = false;

    container.setHoveredAt(3, 2); // Hovering the body also reveals the header toolbar.
    try container.render(rect, false, null);
    try testing.expectEqual(@as(usize, 1), container.headers.items[0].actions.len);
    container.clearHover();

    var key: ui.KeyEvent = .{ .key = .backtab };
    try testing.expect(try container.handleKey(&key));
    try testing.expectEqualStrings("changes", container.focused_header.?);
    key.key = .tab;
    try testing.expect(try container.handleKey(&key));
    key.key = .enter;
    try testing.expect(try container.handleKey(&key));
    try testing.expectEqual(@as(usize, 1), first.actions_run);
    try testing.expect(!model.isCollapsed("changes"));

    key.key = .backtab;
    try testing.expect(try container.handleKey(&key));
    key.key = .down;
    try testing.expect(try container.handleKey(&key));
    try testing.expectEqualStrings("graph", container.focused_header.?);
    key.key = .left;
    try testing.expect(try container.handleKey(&key));
    try container.render(rect, true, null);
    try testing.expect(model.isCollapsed("graph"));
    try testing.expectEqual(@as(usize, 0), container.headers.items[1].actions.len);
    key.key = .right;
    try testing.expect(try container.handleKey(&key));
    try testing.expect(!model.isCollapsed("graph"));
}

test "ViewPaneContainer: a sash resizes the nearest expanded panes and dragging a header moves it" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "a", .name = "A", .order = 1 });
    try model.addView(.{ .id = "b", .name = "B", .order = 2 });
    try model.addView(.{ .id = "c", .name = "C", .order = 3 });

    var first = TestPane{};
    var second = TestPane{};
    var third = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "a", .title = "A", .context = &first, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "b", .title = "B", .context = &second, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "c", .title = "C", .context = &third, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    var ui_window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 20 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }

    const rect: ui.Rect = ui.Rect.fromFloats(0, 0, 20, 20);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 2), container.sashes.items.len);
    const first_size = container.bodyRect("a").?.h;
    const middle_size = container.bodyRect("b").?.h;
    var event: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 3, .y = ui.cell.snap(container.sashes.items[1].rect.floatY()) };
    try testing.expect(container.handleSashMouse(&event));
    event.kind = .up;
    event.y += 2;
    try testing.expect(container.handleSashMouse(&event));
    try container.layout(rect);
    try testing.expectEqual(first_size, container.bodyRect("a").?.h);
    try testing.expectEqual(middle_size.add(ui.LayoutUnit.fromInt(2)), container.bodyRect("b").?.h);

    event.kind = .down;
    event.y = ui.cell.snap(container.sections.items[2].header_rect.floatY());
    try testing.expect(try container.handleMouse(&event, rect));
    const source_y = event.y;
    try container.create(parent);
    try container.render(rect, true, null);
    try ui_window.paintFrame();
    const upper_body_y: usize = 1;
    const lower_body_y = ui.cell.snap(container.sections.items[0].body_rect.floatBottom()) - 1;
    const upper_bg = ui_window.grid().bg[ui_window.grid().index(event.x, upper_body_y)];
    const lower_bg = ui_window.grid().bg[ui_window.grid().index(event.x, lower_body_y)];
    const header_bg = ui_window.grid().bg[ui_window.grid().index(event.x, 0)];
    event.kind = .move;
    event.y = upper_body_y;
    try testing.expect(try container.handleMouse(&event, rect));
    try container.render(rect, true, null);
    try ui_window.paintFrame();
    try testing.expect(upper_bg != ui_window.grid().bg[ui_window.grid().index(event.x, upper_body_y)]);
    try testing.expectEqual(lower_bg, ui_window.grid().bg[ui_window.grid().index(event.x, lower_body_y)]);
    event.y = lower_body_y;
    try testing.expect(try container.handleMouse(&event, rect));
    try container.render(rect, true, null);
    try ui_window.paintFrame();
    try testing.expectEqual(header_bg, ui_window.grid().bg[ui_window.grid().index(event.x, 0)]);
    try testing.expectEqual(upper_bg, ui_window.grid().bg[ui_window.grid().index(event.x, upper_body_y)]);
    try testing.expect(lower_bg != ui_window.grid().bg[ui_window.grid().index(event.x, lower_body_y)]);
    event.y = source_y;
    try testing.expect(try container.handleMouse(&event, rect));
    try testing.expect(container.drop_target == null);
    event.y = lower_body_y;
    event.kind = .up;
    try testing.expect(try container.handleMouse(&event, rect));
    try container.layout(rect);
    try testing.expectEqualStrings("a", container.sections.items[0].id);
    try testing.expectEqualStrings("c", container.sections.items[1].id);
    try testing.expect(container.drop_target == null);

    event.kind = .down;
    event.y = ui.cell.snap(container.sections.items[1].header_rect.floatY());
    try testing.expect(try container.handleMouse(&event, rect));
    event.kind = .move;
    event.y = 0;
    try testing.expect(try container.handleMouse(&event, rect));
    event.kind = .up;
    try testing.expect(try container.handleMouse(&event, rect));
    try container.layout(rect);
    try testing.expectEqualStrings("c", container.sections.items[0].id);
    try testing.expect(!model.isCollapsed("c"));

    model.setCollapsed("a", true);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 2), container.sashes.items.len);
    try testing.expectEqual(@as(usize, 0), container.sashes.items[0].first);
    try testing.expectEqual(@as(usize, 2), container.sashes.items[0].second);
}

test "ViewPaneContainer: body visibility follows collapse, descriptor and composite events without layout" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "first", .name = "First", .order = 0 });
    try model.addView(.{ .id = "second", .name = "Second", .order = 1, .collapsed = true });
    const Probe = struct {
        visible: bool = false,
        body: bool = false,
        changes: usize = 0,
        fn visibleChanged(context: *anyopaque, visible: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.visible = visible;
        }
        fn bodyChanged(context: *anyopaque, visible: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.body = visible;
            self.changes += 1;
        }
        fn render(_: *anyopaque, _: ui.Rect, _: bool) !void {}
        fn actions(_: *anyopaque) []const views.TitleAction {
            return &.{};
        }
    };
    var first = Probe{};
    var second = Probe{};
    const panes = [_]container_mod.Pane{
        .{ .id = "first", .title = "First", .context = &first, .render_body = Probe.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = Probe.actions, .set_visible = Probe.visibleChanged, .set_body_visible = Probe.bodyChanged },
        .{ .id = "second", .title = "Second", .context = &second, .render_body = Probe.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = Probe.actions, .set_visible = Probe.visibleChanged, .set_body_visible = Probe.bodyChanged },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const views_api = @import("../../../../services/views/common/viewsService.zig");
    const Observer = struct {
        second: *Probe,
        count: usize = 0,
        consistent: bool = true,

        focus: std.ArrayList(bool) = .empty,

        fn onFocus(change: views_api.ViewFocusChange, self: *@This()) !void {
            if (std.mem.eql(u8, change.id, "second")) try self.focus.append(testing.allocator, change.focused);
        }

        fn changed(change: views_api.ViewVisibilityChange, self: *@This()) !void {
            if (!std.mem.eql(u8, change.id, "second")) return;
            self.count += 1;
            self.consistent = self.consistent and self.second.body == change.visible;
        }
    };
    var observer = Observer{ .second = &second };
    var sidebar = @import("../../../../browser/parts/sidebar/sidebarPart.zig").SidebarPart.init(allocator, std.testing.io);
    defer sidebar.deinit();
    defer observer.focus.deinit(allocator);
    _ = try sidebar.pane.on_did_change_view_focus.listen(&observer, Observer.onFocus);
    _ = try sidebar.pane.on_did_change_view_visibility.listen(&observer, Observer.changed);
    try sidebar.registerViewPaneContainer(container);
    container.setVisible(true);
    try testing.expect(first.visible and first.body);
    try testing.expect(second.visible and !second.body);
    model.setCollapsed("second", false);
    try testing.expect(second.body);
    container.setActive("second");
    container.setFocused(true);
    container.setFocused(true);
    model.setCollapsed("second", true);
    try testing.expect(!second.body);
    try testing.expectEqualSlices(bool, &.{ true, false }, observer.focus.items);
    container.setFocused(false);
    model.setVisible("first", false);
    try testing.expect(!first.visible and !first.body);
    // A single merged view has no collapsible header.
    try testing.expect(second.visible and second.body);
    container.setVisible(false);
    try testing.expect(!second.visible and !second.body);
    const changes = second.changes;
    try container.layout(ui.Rect.fromFloats(0, 0, 20, 10));
    try testing.expectEqual(changes, second.changes);
    container.setVisible(true);
    try testing.expect(second.visible and second.body);
    // updateViewHeaders expands the merged pane despite its stored collapse.
    try testing.expect(model.isCollapsed("second"));
    container.setFocused(true);
    try testing.expectEqualSlices(bool, &.{ true, false, true }, observer.focus.items);
    sidebar.unregisterViewPaneContainer(container);
    try testing.expectEqualSlices(bool, &.{ true, false, true, false }, observer.focus.items);
    try testing.expectEqual(second.changes, observer.count);
    try testing.expect(observer.consistent);
    const count = observer.count;
    container.setVisible(true);
    try testing.expectEqual(count, observer.count);
}

test "ViewPaneContainer: merged title actions follow descriptor and title area events" {
    const allocator = testing.allocator;
    const SidebarPart = @import("../../../../browser/parts/sidebar/sidebarPart.zig").SidebarPart;
    var sidebar = SidebarPart.init(allocator, std.testing.io);
    defer sidebar.deinit();
    try sidebar.pane.addPaneComposite(.{ .id = "test", .name = "Views", .order = 1 });
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "first", .name = "First", .order = 0 });
    try model.addView(.{ .id = "second", .name = "Second", .order = 1 });
    var first = TestPane{ .actions_list = &.{
        .{ .id = "first.refresh", .label = "Refresh", .glyph = 'R' },
        .{ .id = "first.overflow", .label = "More", .glyph = '…' },
    } };
    var second = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "first", .title = "First", .context = &first, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions, .overflow_action_id = "first.overflow" },
        .{ .id = "second", .title = "Second", .context = &second, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    try sidebar.registerViewPaneContainer(container);
    defer sidebar.unregisterViewPaneContainer(container);
    container.setContainerMenuAction(.{ .id = "test.overflow", .label = "More", .glyph = '…' });
    try testing.expect(try sidebar.openPaneComposite("test"));
    try testing.expectEqual(@as(usize, 0), sidebar.pane.primary_actions.items.len);
    try testing.expectEqualStrings("test.overflow", sidebar.pane.secondary_actions.items[0].id);
    model.setVisible("second", false);
    try testing.expectEqual(@as(usize, 1), sidebar.pane.primary_actions.items.len);
    try testing.expectEqualStrings("first.refresh", sidebar.pane.primary_actions.items[0].id);
    first.actions_list = &.{.{ .id = "first.collapse", .label = "Collapse", .glyph = 'C' }};
    container.updateTitleArea();
    try testing.expectEqualStrings("first.collapse", sidebar.pane.primary_actions.items[0].id);
    model.setVisible("second", true);
    try testing.expectEqual(@as(usize, 0), sidebar.pane.primary_actions.items.len);
    try testing.expectEqualStrings("test.overflow", sidebar.pane.secondary_actions.items[0].id);
}

test "ViewPaneContainer: late descriptor mounts and removes a pane before rendering" {
    const a = testing.allocator;
    var model = model_mod.ViewContainerModel.init(a, .{ .id = "custom", .title = "Custom", .icon = "" });
    defer model.deinit();
    const container = try container_mod.ViewPaneContainer.init(a, testing.io, &model, &.{});
    defer {
        container.deinit();
        a.destroy(container);
    }
    const Probe = struct {
        visible: bool = false,
        events: usize = 0,
        fn visibility(context: *anyopaque, visible: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.visible = visible;
            self.events += 1;
        }
        fn render(_: *anyopaque, _: ui.Rect, _: bool) !void {}
        fn actions(_: *anyopaque) []const views.TitleAction {
            return &.{};
        }
    };
    var probe: Probe = .{};
    container.setVisible(true);
    try model.addView(.{ .id = "late", .name = "Late" });
    try container.addPane(.{
        .id = "late",
        .title = "Late",
        .context = &probe,
        .render_body = Probe.render,
        .handle_key = TestPane.key,
        .handle_mouse = TestPane.mouse,
        .title_actions = Probe.actions,
        .set_body_visible = Probe.visibility,
    });
    try testing.expect(probe.visible);
    try testing.expect(container.isBodyVisible("late"));
    try testing.expectEqual(@as(usize, 1), probe.events);
    try container.layout(ui.Rect.fromFloats(0, 0, 25, 10));
    model.removeView("late");
    container.removePane("late");
    try testing.expect(!probe.visible);
    try testing.expect(!container.isBodyVisible("late"));
    try testing.expectEqual(@as(usize, 2), probe.events);
    try testing.expectEqual(@as(usize, 0), container.sections.items.len);
}

const tree_view_mod = @import("../../../../browser/parts/views/treeView.zig");
const tree_css = @import("../../../../../base/browser/ui/tree/media/tree_css.zig");
const IDisposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;

const TreeViewFixture = struct {
    fn activate(_: *anyopaque, _: []const u8) void {}
    fn changed(_: *anyopaque) void {}
    fn visibility(_: *anyopaque, _: *tree_view_mod.CustomTreeView, _: bool) void {}
    fn selection(_: *anyopaque, _: *tree_view_mod.CustomTreeView, _: ?[]const u8) void {}
    fn expansion(_: *anyopaque, _: *tree_view_mod.CustomTreeView, _: []const u8, _: bool) void {}
    fn checkbox(_: *anyopaque, _: *tree_view_mod.CustomTreeView, _: []const u8, _: bool) void {}
    fn execute(_: *anyopaque, _: *const tree_view_mod.Item) void {}

    const ProviderContext = struct {
        root_items: [2]*tree_view_mod.Item = undefined,
    };

    fn requestChildren(
        context: *anyopaque,
        view: *tree_view_mod.CustomTreeView,
        parent: ?[]const u8,
        completion: tree_view_mod.Completion,
    ) anyerror!IDisposable {
        const provider: *ProviderContext = @ptrCast(@alignCast(context));
        if (parent == null) {
            provider.root_items[0] = try view.intern("one", .{ .label = "Alpha", .description = "first", .collapsible_state = .collapsed });
            provider.root_items[1] = try view.intern("two", .{ .label = "Beta", .checked = true });
            completion.complete(completion.context, .{ .items = &provider.root_items });
        } else {
            completion.complete(completion.context, .{ .items = &.{} });
        }
        return IDisposable.none;
    }
};

test "Tree View: DOM rows keep selection, hover and message output" {
    const allocator = testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var host_context: u8 = 0;
    const view = try tree_view_mod.CustomTreeView.create(allocator, "dom.tree", "DOM Tree", .{
        .context = &host_context,
        .activate = TreeViewFixture.activate,
        .changed = TreeViewFixture.changed,
    });
    defer view.deinit();

    var provider_context: TreeViewFixture.ProviderContext = .{};
    view.body_visible = true;
    try view.setDataProvider(.{
        .context = &provider_context,
        .request_children = TreeViewFixture.requestChildren,
        .visibility = TreeViewFixture.visibility,
        .selection = TreeViewFixture.selection,
        .expansion = TreeViewFixture.expansion,
        .checkbox = TreeViewFixture.checkbox,
        .execute = TreeViewFixture.execute,
    }, false);
    try testing.expectEqual(@as(usize, 2), view.tree.count());

    const one = view.items.get("one") orelse return error.ExpectedItem;
    view.tree.setSelectionElement(one);
    view.tree.setFocus(true);

    const pane = view.pane();
    const rect = ui.Rect.fromFloats(0, 0, 40, 6);
    try pane.mount.?(pane.context, parent);
    try pane.render_body(pane.context, rect, true);
    try ui_window.paintFrame();

    const first_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(first_row);
    try testing.expect(std.mem.indexOf(u8, first_row, "Alpha") != null);
    try testing.expect(std.mem.indexOf(u8, first_row, "first") != null);
    try testing.expectEqual(@as(u32, '▸'), ui_window.grid().cluster[ui_window.grid().index(1, 0)]);

    // A contributed tree uses the same product-icon presenter as Explorer;
    // the provider cannot force the old hard-coded triangle.
    const icons = @import("../../../../../platform/theme/common/iconPresentation.zig");
    const Presenter = struct {
        fn resolve(_: *anyopaque, value: icons.Icon) []const u8 {
            return if (std.mem.eql(u8, value.theme_icon.id, "chevron-right")) "\u{eab6}" else value.fallback;
        }
    };
    pane.set_icon_presenter.?(pane.context, .{ .context = &host_context, .resolve = Presenter.resolve });
    try pane.render_body(pane.context, rect, true);
    try ui_window.paintFrame();
    try testing.expectEqual(@as(u32, 0xeab6), ui_window.grid().cluster[ui_window.grid().index(1, 0)]);
    pane.set_icon_presenter.?(pane.context, null);
    try pane.render_body(pane.context, rect, true);
    try ui_window.paintFrame();
    const second_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(second_row);
    try testing.expect(std.mem.indexOf(u8, second_row, "Beta") != null);
    try testing.expect(std.mem.indexOf(u8, second_row, "☑") != null);

    // Structure: the first row is a retained DOM row node carrying the ported
    // tree row class and living under the view body's row host.
    const body = view.body.element.?;
    const host = &(view.row_host orelse return error.ExpectedRowHost);
    var row_node: ?*ui.Node = null;
    for (host.rows.items) |row| {
        if (row.index == 0) row_node = row.node;
    }
    const first_row_node = row_node orelse return error.ExpectedRow;
    try testing.expect(body.contains(first_row_node));
    try testing.expect(std.mem.indexOfScalar(
        u16,
        first_row_node.classList(),
        @backingInt(tree_css.Class.monaco_tl_row),
    ) != null);

    // Focused selection background.
    const selected_bg = ui.cell.packColor(ui.Color{ .r = 4, .g = 57, .b = 94 });
    try testing.expectEqual(selected_bg, ui_window.grid().bg[ui_window.grid().index(0, 0)]);

    // Hover uses the list's hover row state; indent guides follow the list's
    // hover state too, exactly like the cell renderer.
    view.tree.tree.view.widget.view.hovered = 1;
    view.tree.tree.view.widget.view.mouse_inside = true;
    try pane.render_body(pane.context, rect, true);
    try ui_window.paintFrame();
    const hover_bg = ui.cell.packColor(ui.Color{ .r = 42, .g = 46, .b = 46 });
    try testing.expectEqual(hover_bg, ui_window.grid().bg[ui_window.grid().index(0, 1)]);

    // The empty/limit message sits above the rows instead of replacing them.
    try view.setMessage("No tree data");
    try pane.render_body(pane.context, rect, true);
    try ui_window.paintFrame();
    const message_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(message_row);
    try testing.expect(std.mem.indexOf(u8, message_row, "No tree data") != null);
    const shifted_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(shifted_row);
    try testing.expect(std.mem.indexOf(u8, shifted_row, "Alpha") != null);
}

test "Tree View: retained rows keep identity across repaint and resize; changed rows rebind" {
    const allocator = testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var host_context: u8 = 0;
    const view = try tree_view_mod.CustomTreeView.create(allocator, "retained.tree", "Retained Tree", .{
        .context = &host_context,
        .activate = TreeViewFixture.activate,
        .changed = TreeViewFixture.changed,
    });
    defer view.deinit();

    const Provider = struct {
        handles: [3][]const u8 = .{ "one", "two", "three" },
        labels: [3][]const u8 = .{ "Alpha", "Beta", "Gamma" },
        items: [3]*tree_view_mod.Item = undefined,
        count: usize = 3,

        fn requestChildren(
            context: *anyopaque,
            tree: *tree_view_mod.CustomTreeView,
            parent_handle: ?[]const u8,
            completion: tree_view_mod.Completion,
        ) anyerror!IDisposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (parent_handle == null) {
                for (0..self.count) |index| {
                    self.items[index] = try tree.intern(self.handles[index], .{ .label = self.labels[index] });
                }
                completion.complete(completion.context, .{ .items = self.items[0..self.count] });
            } else {
                completion.complete(completion.context, .{ .items = &.{} });
            }
            return IDisposable.none;
        }
    };
    var provider: Provider = .{};
    view.body_visible = true;
    try view.setDataProvider(.{
        .context = &provider,
        .request_children = Provider.requestChildren,
        .visibility = TreeViewFixture.visibility,
        .selection = TreeViewFixture.selection,
        .expansion = TreeViewFixture.expansion,
        .checkbox = TreeViewFixture.checkbox,
        .execute = TreeViewFixture.execute,
    }, false);
    try testing.expectEqual(@as(usize, 3), view.tree.count());

    const pane = view.pane();
    const rect = ui.Rect.fromFloats(0, 0, 40, 6);
    try pane.mount.?(pane.context, parent);
    try pane.render_body(pane.context, rect, true);
    try ui_window.paintFrame();

    const host = &(view.row_host orelse return error.ExpectedRowHost);
    try testing.expectEqual(@as(usize, 3), host.rowCount());
    var row_one_node: ?*ui.Node = null;
    var row_one_template: ?*anyopaque = null;
    for (host.rows.items) |row| {
        if (row.index == 1) {
            row_one_node = row.node;
            row_one_template = row.template;
        }
    }
    try testing.expect(row_one_node != null);

    // A repaint with the same geometry reuses the visible rows.
    try pane.render_body(pane.context, rect, true);
    try ui_window.paintFrame();
    try testing.expectEqual(@as(usize, 3), view.row_host.?.rowCount());
    var repainted = false;
    for (view.row_host.?.rows.items) |row| {
        if (row.index == 1) {
            try testing.expect(row.node == row_one_node.?);
            try testing.expect(row.template == row_one_template.?);
            repainted = true;
        }
    }
    try testing.expect(repainted);

    // Width and height changes update the same row host without replacing the
    // row node or its template while the same row stays visible.
    const resized = ui.Rect.fromFloats(0, 0, 25, 3);
    try pane.render_body(pane.context, resized, true);
    try ui_window.paintFrame();
    try testing.expectEqual(@as(usize, 3), view.row_host.?.rowCount());
    var resized_row_reused = false;
    for (view.row_host.?.rows.items) |row| {
        if (row.index == 1) {
            try testing.expect(row.node == row_one_node.?);
            try testing.expect(row.template == row_one_template.?);
            resized_row_reused = true;
        }
    }
    try testing.expect(resized_row_reused);

    // DOM-dispatched row targets resolve through data-index, while
    // coordinate-only pointer input still uses the tree's range map.
    var row_target_click = ui.MouseEvent{
        .kind = .down,
        .button = .left,
        .x = 0,
        .y = 0,
        .target = row_one_node.?,
    };
    try testing.expect(try pane.handle_mouse(pane.context, &row_target_click, resized));
    try testing.expect(view.tree.selectionElement() == provider.items[1]);
    var coordinate_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = 2, .y = 0 };
    try testing.expect(try pane.handle_mouse(pane.context, &coordinate_click, resized));
    try testing.expect(view.tree.selectionElement() == provider.items[0]);

    // Replacing the element at index 0 rebinds that row while the unchanged
    // index 1 row keeps its template and node.
    provider.handles[0] = "replacement";
    provider.labels[0] = "Delta";
    try view.refresh();
    try pane.render_body(pane.context, resized, true);
    try ui_window.paintFrame();
    try testing.expect(view.items.get("one") == null);
    try testing.expect(view.items.get("replacement") != null);
    try testing.expectEqual(@as(usize, 3), view.row_host.?.rowCount());
    var kept = false;
    var rebound = false;
    for (view.row_host.?.rows.items) |row| {
        if (row.index == 1) {
            try testing.expect(row.node == row_one_node.?);
            try testing.expect(row.template == row_one_template.?);
            kept = true;
        }
        if (row.index == 0) rebound = true;
    }
    try testing.expect(kept);
    try testing.expect(rebound);
    const rebound_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(rebound_row);
    try testing.expect(std.mem.indexOf(u8, rebound_row, "Delta") != null);
    try testing.expect(std.mem.indexOf(u8, rebound_row, "Alpha") == null);

    // Removing the last element removes its row from the host and from paint.
    provider.count = 2;
    try view.refresh();
    try pane.render_body(pane.context, resized, true);
    try ui_window.paintFrame();
    try testing.expect(view.items.get("three") == null);
    try testing.expectEqual(@as(usize, 2), view.row_host.?.rowCount());
    var retained_row_one = false;
    for (view.row_host.?.rows.items) |row| {
        try testing.expect(row.index < 2);
        if (row.index == 1) {
            try testing.expect(row.node == row_one_node.?);
            try testing.expect(row.template == row_one_template.?);
            retained_row_one = true;
        }
    }
    try testing.expect(retained_row_one);
    const removed_row = try ui_window.grid().rowText(allocator, 2);
    defer allocator.free(removed_row);
    try testing.expect(std.mem.indexOf(u8, removed_row, "Gamma") == null);
}

test "ViewPaneContainer: expansion state events fire once per transition and before body visibility" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "first", .name = "First", .order = 0 });
    try model.addView(.{ .id = "second", .name = "Second", .order = 1, .collapsed = true });

    const Probe = struct {
        expansion_events: [8]bool = undefined,
        expansion_count: usize = 0,
        order: [16]u8 = undefined,
        order_count: usize = 0,

        fn expansion(context: *anyopaque, expanded: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.expansion_events[self.expansion_count] = expanded;
            self.expansion_count += 1;
            self.order[self.order_count] = 1;
            self.order_count += 1;
        }
        fn body(context: *anyopaque, visible: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = visible;
            self.order[self.order_count] = 2;
            self.order_count += 1;
        }
        fn render(_: *anyopaque, _: ui.Rect, _: bool) !void {}
        fn actions(_: *anyopaque) []const views.TitleAction {
            return &.{};
        }
    };
    var first = Probe{};
    var second = Probe{};
    const panes = [_]container_mod.Pane{
        .{ .id = "first", .title = "First", .context = &first, .render_body = Probe.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = Probe.actions, .set_body_visible = Probe.body, .on_did_change_expansion_state = Probe.expansion },
        .{ .id = "second", .title = "Second", .context = &second, .render_body = Probe.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = Probe.actions, .set_body_visible = Probe.body, .on_did_change_expansion_state = Probe.expansion },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const Recorder = struct {
        events: [8]container_mod.ExpansionStateChange = undefined,
        count: usize = 0,
        fn record(event: container_mod.ExpansionStateChange, self: *@This()) anyerror!void {
            self.events[self.count] = event;
            self.count += 1;
        }
    };
    var recorder = Recorder{};
    _ = try container.on_did_change_expansion_state.listen(&recorder, Recorder.record);

    // Initial construction and making the composite visible do not report an
    // expansion transition; the collapsed pane starts unexpanded.
    try testing.expectEqual(@as(usize, 0), first.expansion_count);
    try testing.expectEqual(@as(usize, 0), second.expansion_count);
    container.setVisible(true);
    try testing.expectEqual(@as(usize, 0), first.expansion_count);
    try testing.expectEqual(@as(usize, 0), second.expansion_count);
    try testing.expectEqual(@as(usize, 0), recorder.count);

    model.setCollapsed("second", false);
    try testing.expectEqual(@as(usize, 1), second.expansion_count);
    try testing.expect(second.expansion_events[0]);
    try testing.expectEqual(@as(usize, 1), recorder.count);
    try testing.expectEqualStrings("second", recorder.events[0].id);
    try testing.expect(recorder.events[0].expanded);
    try testing.expectEqual(@as(u8, 1), second.order[0]);
    try testing.expectEqual(@as(u8, 2), second.order[1]);

    // A repeated value is not a transition and fires nothing.
    model.setCollapsed("second", false);
    try testing.expectEqual(@as(usize, 1), second.expansion_count);
    try testing.expectEqual(@as(usize, 1), recorder.count);

    model.setCollapsed("second", true);
    try testing.expectEqual(@as(bool, false), second.expansion_events[1]);
    try testing.expectEqual(@as(usize, 2), recorder.count);

    // Merging the sole visible pane hides its header and expands it, matching
    // ViewPaneContainer.updateViewHeaders; unmerging restores its collapse.
    model.setVisible("first", false);
    try testing.expectEqual(@as(usize, 3), second.expansion_count);
    try testing.expect(second.expansion_events[2]);
    try testing.expectEqualStrings("second", recorder.events[2].id);
    model.setVisible("first", true);
    try testing.expectEqual(@as(usize, 4), second.expansion_count);
    try testing.expect(!second.expansion_events[3]);
    try testing.expectEqual(@as(usize, 4), recorder.count);
    try testing.expectEqual(@as(usize, 0), first.expansion_count);
}

test "ViewPaneContainer: getPaneSize and resizePane resize the pane and compensate others" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "a", .name = "A", .order = 0, .weight = 40 });
    try model.addView(.{ .id = "b", .name = "B", .order = 1, .weight = 40 });
    try model.addView(.{ .id = "c", .name = "C", .order = 2, .weight = 40 });

    var a = TestPane{};
    var b = TestPane{};
    var c = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "a", .title = "A", .context = &a, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "b", .title = "B", .context = &b, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "c", .title = "C", .context = &c, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect = ui.Rect.fromFloats(0, 0, 20, 20);
    try container.layout(rect);
    try testing.expectEqual(@as(?usize, 6), container.getPaneSize("a"));
    try testing.expectEqual(@as(?usize, 6), container.getPaneSize("b"));
    try testing.expectEqual(@as(?usize, 6), container.getPaneSize("c"));
    try testing.expect(container.getPaneSize("missing") == null);

    // 15 body rows are available; resizing a to 8 total rows makes its body 7
    // and proportionally shrinks the other two expanded panes to 4 rows each.
    try container.resizePane("a", 8);
    try testing.expectEqual(@as(?usize, 8), container.getPaneSize("a"));
    try testing.expectEqual(@as(?usize, 5), container.getPaneSize("b"));
    try testing.expectEqual(@as(?usize, 5), container.getPaneSize("c"));
    try testing.expectEqualStrings("a", container.sections.items[0].id);

    // The requested size is clamped to leave each other expanded pane one
    // body row, and the minimum is one body row below the header.
    try container.resizePane("a", 100);
    try testing.expectEqual(@as(?usize, 14), container.getPaneSize("a"));
    try testing.expectEqual(@as(?usize, 2), container.getPaneSize("b"));
    try testing.expectEqual(@as(?usize, 2), container.getPaneSize("c"));
    try container.resizePane("a", 0);
    try testing.expectEqual(@as(?usize, 2), container.getPaneSize("a"));
    try container.resizePane("missing", 10);
    try testing.expectEqual(@as(?usize, 2), container.getPaneSize("a"));

    // A collapsed pane has only its header and a resize request cannot expand
    // it; expanding it restores normal resizing.
    model.setCollapsed("b", true);
    try container.layout(rect);
    try testing.expectEqual(@as(?usize, 1), container.getPaneSize("b"));
    try container.resizePane("b", 10);
    try testing.expectEqual(@as(?usize, 1), container.getPaneSize("b"));
    model.setCollapsed("b", false);
    try container.layout(rect);
    try container.resizePane("b", 6);
    try testing.expectEqual(@as(?usize, 6), container.getPaneSize("b"));
    var total: usize = 0;
    for (container.sections.items) |section| total += section.header_rect.h.snap() + section.body_rect.h.snap();
    try testing.expectEqual(@as(usize, 18), total);
    try testing.expectEqual(@as(usize, 2), container.sashes.items.len);
}

test "ViewPaneContainer: movePane and boundary-sash hooks preserve container ordering and payload" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "a", .name = "A", .order = 0 });
    try model.addView(.{ .id = "b", .name = "B", .order = 1 });
    try model.addView(.{ .id = "c", .name = "C", .order = 2 });

    var a = TestPane{};
    var b = TestPane{};
    var c = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "a", .title = "A", .context = &a, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "b", .title = "B", .context = &b, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "c", .title = "C", .context = &c, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect = ui.Rect.fromFloats(0, 0, 20, 20);
    try container.layout(rect);

    // Dropping from before to after the target matches PaneView.movePane's
    // splice semantics: a moves after c; moving it back inserts before b.
    container.movePane("a", "c");
    try container.layout(rect);
    try testing.expectEqualStrings("b", container.sections.items[0].id);
    try testing.expectEqualStrings("c", container.sections.items[1].id);
    try testing.expectEqualStrings("a", container.sections.items[2].id);
    container.movePane("a", "b");
    try container.layout(rect);
    try testing.expectEqualStrings("a", container.sections.items[0].id);
    try testing.expectEqualStrings("b", container.sections.items[1].id);
    try testing.expectEqualStrings("c", container.sections.items[2].id);
    container.movePane("b", "a");
    try container.layout(rect);
    try testing.expectEqualStrings("b", container.sections.items[0].id);
    try testing.expectEqualStrings("a", container.sections.items[1].id);
    try testing.expectEqualStrings("c", container.sections.items[2].id);
    container.movePane("missing", "a");
    container.movePane("a", "missing");
    container.movePane("a", "a");
    try container.layout(rect);
    try testing.expectEqualStrings("b", container.sections.items[0].id);
    try testing.expectEqualStrings("a", container.sections.items[1].id);
    try testing.expectEqualStrings("c", container.sections.items[2].id);

    var marker: u8 = 0;
    container.setBoundarySashes(.{ .left = &marker, .bottom = &marker });
    try testing.expectEqual(@intFromPtr(&marker), @intFromPtr(container.boundary_sashes.?.left.?));
    try testing.expectEqual(@intFromPtr(&marker), @intFromPtr(container.boundary_sashes.?.bottom.?));
    try testing.expect(container.boundary_sashes.?.top == null);
}

test "ViewPaneContainer: Pane onDidChange reports expansion size and property transitions" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "a", .name = "A", .order = 0, .weight = 40 });
    try model.addView(.{ .id = "b", .name = "B", .order = 1, .weight = 40 });
    try model.addView(.{ .id = "c", .name = "C", .order = 2, .weight = 40 });

    const Probe = struct {
        expansions: [16]bool = undefined,
        expansion_count: usize = 0,
        changes: [24]?usize = undefined,
        change_count: usize = 0,
        order: [64]u8 = undefined,
        order_count: usize = 0,

        fn expansion(context: *anyopaque, expanded: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.expansions[self.expansion_count] = expanded;
            self.expansion_count += 1;
            self.order[self.order_count] = 1;
            self.order_count += 1;
        }
        fn change(context: *anyopaque, size: ?usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.changes[self.change_count] = size;
            self.change_count += 1;
            self.order[self.order_count] = 2;
            self.order_count += 1;
        }
        fn body(context: *anyopaque, visible: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = visible;
            self.order[self.order_count] = 3;
            self.order_count += 1;
        }
        fn render(_: *anyopaque, _: ui.Rect, _: bool) !void {}
        fn actions(_: *anyopaque) []const views.TitleAction {
            return &.{};
        }
    };
    var a = Probe{};
    var b = Probe{};
    var c = Probe{};
    const panes = [_]container_mod.Pane{
        .{ .id = "a", .title = "A", .context = &a, .render_body = Probe.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = Probe.actions, .set_body_visible = Probe.body, .on_did_change_expansion_state = Probe.expansion, .on_did_change = Probe.change },
        .{ .id = "b", .title = "B", .context = &b, .render_body = Probe.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = Probe.actions, .set_body_visible = Probe.body, .on_did_change_expansion_state = Probe.expansion, .on_did_change = Probe.change },
        .{ .id = "c", .title = "C", .context = &c, .render_body = Probe.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = Probe.actions, .set_body_visible = Probe.body, .on_did_change_expansion_state = Probe.expansion, .on_did_change = Probe.change },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const Recorder = struct {
        events: [32]container_mod.PaneChange = undefined,
        count: usize = 0,
        fn record(event: container_mod.PaneChange, self: *@This()) anyerror!void {
            self.events[self.count] = event;
            self.count += 1;
        }
    };
    var recorder = Recorder{};
    _ = try container.on_did_change.listen(&recorder, Recorder.record);

    try testing.expectEqual(@as(?usize, 1), container.getPaneMinimumBodySize("a"));
    try testing.expectEqual(@as(?usize, std.math.maxInt(usize)), container.getPaneMaximumBodySize("a"));
    try testing.expectEqual(@as(?bool, true), container.isPaneHeaderVisible("a"));
    try testing.expect(container.getPaneMinimumBodySize("missing") == null);
    try testing.expect(container.getPaneMaximumBodySize("missing") == null);
    try testing.expect(container.isPaneHeaderVisible("missing") == null);
    container.setVisible(true);
    const rect = ui.Rect.fromFloats(0, 0, 20, 20);
    try container.layout(rect);
    try testing.expectEqual(@as(?usize, 6), container.getPaneSize("b"));
    try testing.expectEqual(@as(usize, 0), recorder.count);
    try testing.expectEqual(@as(usize, 0), b.change_count);
    b.order_count = 0;

    // Collapse fires onDidChangeExpansionState, then onDidChange(undefined),
    // then body visibility. Expand reports the last laid out expanded size.
    model.setCollapsed("b", true);
    try testing.expectEqual(@as(usize, 1), b.expansion_count);
    try testing.expectEqual(@as(usize, 1), b.change_count);
    try testing.expect(b.changes[0] == null);
    try testing.expectEqual(@as(u8, 1), b.order[0]);
    try testing.expectEqual(@as(u8, 2), b.order[1]);
    try testing.expectEqual(@as(u8, 3), b.order[2]);
    try testing.expectEqual(@as(usize, 1), recorder.count);
    try testing.expectEqualStrings("b", recorder.events[0].id);
    try testing.expect(recorder.events[0].size == null);
    model.setCollapsed("b", false);
    try testing.expectEqual(@as(usize, 2), b.change_count);
    try testing.expectEqual(@as(?usize, 6), b.changes[1]);
    try testing.expectEqual(@as(usize, 2), recorder.count);
    try testing.expectEqual(@as(?usize, 6), recorder.events[1].size);

    // Layout updates expandedSize without firing; the next expansion reports
    // the resized value.
    const changes_before_layout = recorder.count;
    try container.resizePane("b", 10);
    try testing.expectEqual(@as(?usize, 10), container.getPaneSize("b"));
    try testing.expectEqual(changes_before_layout, recorder.count);
    model.setCollapsed("b", true);
    try testing.expectEqual(@as(usize, 3), b.change_count);
    try testing.expect(b.changes[2] == null);
    model.setCollapsed("b", false);
    try testing.expectEqual(@as(usize, 4), b.change_count);
    try testing.expectEqual(@as(?usize, 10), b.changes[3]);
    try testing.expectEqual(@as(usize, 4), recorder.count);

    // minimumBodySize/maximumBodySize setters fire undefined unconditionally;
    // headerVisible deduplicates and the unknown id is a no-op.
    container.setPaneMinimumBodySize("b", 2);
    try testing.expectEqual(@as(usize, 5), b.change_count);
    try testing.expect(b.changes[4] == null);
    try testing.expectEqual(@as(?usize, 2), container.getPaneMinimumBodySize("b"));
    container.setPaneMinimumBodySize("b", 2);
    try testing.expectEqual(@as(usize, 6), b.change_count);
    container.setPaneMaximumBodySize("b", 7);
    try testing.expectEqual(@as(usize, 7), b.change_count);
    try testing.expect(b.changes[6] == null);
    try testing.expectEqual(@as(?usize, 7), container.getPaneMaximumBodySize("b"));
    container.setPaneMaximumBodySize("b", 7);
    try testing.expectEqual(@as(usize, 8), b.change_count);
    container.setPaneHeaderVisible("b", false);
    try testing.expectEqual(@as(usize, 9), b.change_count);
    try testing.expectEqual(@as(?bool, false), container.isPaneHeaderVisible("b"));
    container.setPaneHeaderVisible("b", false);
    try testing.expectEqual(@as(usize, 9), b.change_count);
    container.setPaneHeaderVisible("b", true);
    try testing.expectEqual(@as(usize, 10), b.change_count);
    try testing.expectEqual(@as(?bool, true), container.isPaneHeaderVisible("b"));
    const events_before_unknown = recorder.count;
    container.setPaneMinimumBodySize("missing", 3);
    container.setPaneMaximumBodySize("missing", 3);
    container.setPaneHeaderVisible("missing", false);
    try testing.expectEqual(events_before_unknown, recorder.count);
    try testing.expectEqual(@as(usize, 10), b.change_count);
}

test "ViewPaneContainer: minimum and maximum body sizes constrain layout, resizing and sash drags" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "a", .name = "A", .order = 0, .weight = 40 });
    try model.addView(.{ .id = "b", .name = "B", .order = 1, .weight = 40 });
    try model.addView(.{ .id = "c", .name = "C", .order = 2, .weight = 40 });

    var a = TestPane{};
    var b = TestPane{};
    var c = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "a", .title = "A", .context = &a, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "b", .title = "B", .context = &b, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "c", .title = "C", .context = &c, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect = ui.Rect.fromFloats(0, 0, 20, 20);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 5), container.body_rows.items[0]);
    try testing.expectEqual(@as(usize, 5), container.body_rows.items[1]);
    try testing.expectEqual(@as(usize, 5), container.body_rows.items[2]);

    // A sash drag cannot shrink a pane below its minimum body size.
    container.setPaneMinimumBodySize("a", 5);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 5), container.body_rows.items[0]);
    var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 1, .y = container.sashes.items[0].rect.y.snap() };
    try testing.expect(container.handleSashMouse(&down));
    try testing.expect(container.sash_dragging != null);
    var move = down;
    move.kind = .move;
    move.y -|= 3;
    _ = container.handleSashMouse(&move);
    try testing.expectEqual(@as(usize, 5), container.body_rows.items[0]);
    var up = move;
    up.kind = .up;
    _ = container.handleSashMouse(&up);
    try testing.expect(container.sash_dragging == null);

    // A larger minimum takes rows from the other expanded panes.
    container.setPaneMinimumBodySize("a", 6);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 6), container.body_rows.items[0]);
    try testing.expectEqual(@as(usize, 5), container.body_rows.items[1]);
    try testing.expectEqual(@as(usize, 4), container.body_rows.items[2]);
    try testing.expectEqual(@as(?usize, 7), container.getPaneSize("a"));
    try container.resizePane("a", 5);
    try testing.expectEqual(@as(?usize, 7), container.getPaneSize("a"));
    try container.resizePane("a", 8);
    try testing.expectEqual(@as(?usize, 8), container.getPaneSize("a"));
    try testing.expectEqual(@as(usize, 7), container.body_rows.items[0]);

    // A maximum clamps layout and resize requests while the other panes take
    // the released rows.
    container.setPaneMinimumBodySize("a", 1);
    container.setPaneMaximumBodySize("a", 5);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 5), container.body_rows.items[0]);
    try testing.expectEqual(@as(usize, 6), container.body_rows.items[1]);
    try testing.expectEqual(@as(usize, 4), container.body_rows.items[2]);
    try testing.expectEqual(@as(?usize, 6), container.getPaneSize("a"));
    try container.resizePane("a", 100);
    try testing.expectEqual(@as(?usize, 6), container.getPaneSize("a"));
    try container.resizePane("a", 3);
    try testing.expectEqual(@as(?usize, 3), container.getPaneSize("a"));
    var total: usize = 0;
    for (container.body_rows.items) |rows| total += rows;
    try testing.expectEqual(@as(usize, 15), total);
}

test "ViewPaneContainer: headerVisible hides the pane header and gives its row to the body" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "first", .name = "First", .order = 0, .weight = 40 });
    try model.addView(.{ .id = "second", .name = "Second", .order = 1, .weight = 40 });

    var first = TestPane{};
    var second = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "first", .title = "First", .context = &first, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "second", .title = "Second", .context = &second, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect = ui.Rect.fromFloats(0, 0, 20, 10);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 1), container.sections.items[0].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 4), container.sections.items[0].body_rect.h.snap());
    try testing.expectEqual(@as(usize, 1), container.sections.items[1].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 3), container.sections.items[1].body_rect.h.snap());

    container.setPaneHeaderVisible("first", false);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 0), container.sections.items[0].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 4), container.sections.items[0].body_rect.h.snap());
    try testing.expectEqual(@as(usize, 1), container.sections.items[1].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 4), container.sections.items[1].body_rect.h.snap());
    try testing.expectEqual(@as(?usize, 4), container.getPaneSize("first"));
    try testing.expectEqual(@as(?usize, 5), container.getPaneSize("second"));

    container.setPaneHeaderVisible("first", true);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 1), container.sections.items[0].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 4), container.sections.items[0].body_rect.h.snap());
    try testing.expectEqual(@as(usize, 3), container.sections.items[1].body_rect.h.snap());
}

test "ViewPaneContainer: flipOrientation lays panes out horizontally and measures widths" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "a", .name = "A", .order = 0, .weight = 40 });
    try model.addView(.{ .id = "b", .name = "B", .order = 1, .weight = 40 });
    try model.addView(.{ .id = "c", .name = "C", .order = 2, .weight = 40 });

    var a = TestPane{};
    var b = TestPane{};
    var c = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "a", .title = "A", .context = &a, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "b", .title = "B", .context = &b, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "c", .title = "C", .context = &c, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect = ui.Rect.fromFloats(0, 0, 20, 20);
    try container.layout(rect);
    try testing.expect(container.orientation == .vertical);
    try testing.expectEqual(@as(usize, 1), container.sections.items[0].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 5), container.sections.items[0].body_rect.h.snap());
    try testing.expectEqual(@as(?usize, 6), container.getPaneSize("a"));
    try testing.expectEqual(@as(usize, 20), container.sashes.items[0].rect.w.snap());
    try testing.expectEqual(@as(usize, 1), container.sashes.items[0].rect.h.snap());

    try container.flipOrientation(20, 20);
    try testing.expect(container.orientation == .horizontal);
    try testing.expectEqual(@as(usize, 3), container.sections.items.len);
    try testing.expectEqual(@as(usize, 3), container.body_rows.items.len);
    try testing.expectEqual(@as(usize, 6), container.body_rows.items[0]);
    try testing.expectEqual(@as(usize, 6), container.body_rows.items[1]);
    try testing.expectEqual(@as(usize, 6), container.body_rows.items[2]);
    try testing.expectEqual(@as(usize, 0), container.sections.items[0].header_rect.x.snap());
    try testing.expectEqual(@as(usize, 6), container.sections.items[0].header_rect.w.snap());
    try testing.expectEqual(@as(usize, 1), container.sections.items[0].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 1), container.sections.items[0].body_rect.y.snap());
    try testing.expectEqual(@as(usize, 6), container.sections.items[0].body_rect.w.snap());
    try testing.expectEqual(@as(usize, 19), container.sections.items[0].body_rect.h.snap());
    try testing.expectEqual(@as(usize, 7), container.sections.items[1].header_rect.x.snap());
    try testing.expectEqual(@as(usize, 14), container.sections.items[2].header_rect.x.snap());
    try testing.expectEqual(@as(usize, 2), container.sashes.items.len);
    try testing.expectEqual(@as(usize, 6), container.sashes.items[0].rect.x.snap());
    try testing.expectEqual(@as(usize, 0), container.sashes.items[0].rect.y.snap());
    try testing.expectEqual(@as(usize, 1), container.sashes.items[0].rect.w.snap());
    try testing.expectEqual(@as(usize, 20), container.sashes.items[0].rect.h.snap());
    try testing.expectEqual(@as(usize, 13), container.sashes.items[1].rect.x.snap());
    try testing.expectEqual(@as(?usize, 6), container.getPaneSize("a"));
    try testing.expectEqual(@as(usize, 6), container.bodyRect("a").?.w.snap());
    try testing.expectEqual(@as(usize, 19), container.bodyRect("a").?.h.snap());

    // resizePane measures its target along the column axis.
    try container.resizePane("a", 8);
    try testing.expectEqual(@as(?usize, 8), container.getPaneSize("a"));
    try testing.expectEqual(@as(usize, 8), container.body_rows.items[0]);
    try testing.expectEqual(@as(usize, 5), container.body_rows.items[1]);
    try testing.expectEqual(@as(usize, 5), container.body_rows.items[2]);
    for (model.views.items) |*descriptor| descriptor.size = null;
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 6), container.body_rows.items[0]);

    // A collapsed horizontal pane keeps one header column; its body is gone
    // and the other columns take the released width.
    model.setCollapsed("b", true);
    try container.layout(rect);
    try testing.expect(container.sections.items[1].collapsed);
    try testing.expectEqual(@as(usize, 1), container.body_rows.items[1]);
    try testing.expectEqual(@as(usize, 1), container.sections.items[1].header_rect.w.snap());
    try testing.expectEqual(@as(usize, 1), container.sections.items[1].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 0), container.sections.items[1].body_rect.h.snap());
    try testing.expectEqual(@as(?usize, 1), container.getPaneSize("b"));
    try testing.expectEqual(@as(usize, 10), container.sections.items[1].header_rect.x.snap());
    model.setCollapsed("b", false);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 6), container.body_rows.items[1]);

    // Dragging a horizontal-layout sash changes widths, not heights, and the
    // pointer shape follows the vertical divider orientation.
    try testing.expect(container.hitTest(rect, 2, 0) != null);
    var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 6, .y = 2 };
    try testing.expect(container.handleSashMouse(&down));
    try testing.expect(container.sash_dragging != null);
    var move = down;
    move.kind = .move;
    move.x += 2;
    _ = container.handleSashMouse(&move);
    var up = move;
    up.kind = .up;
    _ = container.handleSashMouse(&up);
    try testing.expect(container.sash_dragging == null);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 8), container.body_rows.items[0]);
    try testing.expectEqual(@as(usize, 4), container.body_rows.items[1]);
    try testing.expectEqual(@as(usize, 6), container.body_rows.items[2]);
    try testing.expectEqual(@as(?usize, 8), container.getPaneSize("a"));
    try testing.expectEqual(@as(usize, 8), container.sections.items[0].body_rect.w.snap());
    try testing.expectEqual(@as(usize, 9), container.sections.items[1].header_rect.x.snap());
    var hover: ui.MouseEvent = .{ .kind = .move, .x = 8, .y = 2 };
    _ = container.handleSashMouse(&hover);
    try testing.expectEqual(ui.Pointer.ew_resize, container.sashPointer().?);
    const toggle = container.hitTest(rect, 2, 0).?;
    try testing.expectEqualStrings("a", toggle.toggle);
    const body_hit = container.hitTest(rect, 2, 5).?;
    try testing.expectEqualStrings("a", body_hit.body);

    // Horizontal header drags use the x axis for hit testing and drop position.
    var press: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 15, .y = 0 };
    _ = container.handleHeaderMouse(&press, rect);
    var drag = press;
    drag.kind = .move;
    drag.x = 2;
    _ = container.handleHeaderMouse(&drag, rect);
    var release = drag;
    release.kind = .up;
    _ = container.handleHeaderMouse(&release, rect);
    try container.layout(rect);
    try testing.expectEqualStrings("c", container.sections.items[0].id);
    try testing.expectEqualStrings("a", container.sections.items[1].id);
    try testing.expectEqualStrings("b", container.sections.items[2].id);

    try container.flipOrientation(20, 20);
    try testing.expect(container.orientation == .vertical);
    try testing.expectEqual(@as(usize, 20), container.sections.items[0].header_rect.w.snap());
    try testing.expectEqual(@as(usize, 1), container.sections.items[0].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 20), container.sashes.items[0].rect.w.snap());
    try testing.expectEqual(@as(usize, 1), container.sashes.items[0].rect.h.snap());
}

test "ViewPaneContainer: horizontal orientation renders headers and vertical sash strokes" {
    const allocator = testing.allocator;
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "a", .name = "A", .order = 0, .weight = 40 });
    try model.addView(.{ .id = "b", .name = "B", .order = 1, .weight = 40 });
    try model.addView(.{ .id = "c", .name = "C", .order = 2, .weight = 40 });

    var a = TestPane{};
    var b = TestPane{};
    var c = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "a", .title = "A", .context = &a, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "b", .title = "B", .context = &b, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "c", .title = "C", .context = &c, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    var ui_window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 20 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    _ = try ui_window.document().registerSheet(sash_css.sheet);
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect = ui.Rect.fromFloats(0, 0, 20, 20);
    try container.create(parent);
    try container.layout(rect);
    try container.flipOrientation(20, 20);
    try container.render(rect, false, null);
    try ui_window.paintFrame();
    try testing.expectEqual(@as(usize, 2), container.sash_nodes.items.len);
    try testing.expect(container.sash_nodes.items[0].hasClass(sash_css.Class.vertical));
    try testing.expect(!container.sash_nodes.items[0].hasClass(sash_css.Class.horizontal));
    const row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try testing.expect(std.mem.indexOf(u8, row, "A") != null);
    try testing.expect(std.mem.indexOf(u8, row, "B") != null);
    try testing.expect(std.mem.indexOf(u8, row, "C") != null);
    try testing.expectEqual(@as(u32, '│'), ui_window.grid().cluster[ui_window.grid().index(6, 1)]);
    try testing.expectEqual(@as(u32, '│'), ui_window.grid().cluster[ui_window.grid().index(13, 1)]);
}

test "ViewPaneContainer: uses the global pane header size" {
    const allocator = testing.allocator;
    defer container_mod.setGlobalPaneHeaderSize(container_mod.DEFAULT_PANE_HEADER_SIZE);
    container_mod.setGlobalPaneHeaderSize(container_mod.DEFAULT_PANE_HEADER_SIZE);
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "a", .name = "A", .order = 0, .weight = 40 });

    var a = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "a", .title = "A", .context = &a, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    container.merge_view_with_container_when_single_view = false;
    container.setPaneMinimumBodySize("a", 10);
    container.setPaneMaximumBodySize("a", 100);
    const rect = ui.Rect.fromFloats(0, 0, 20, 50);
    try container.layout(rect);
    const default_minimum = container.getPaneMinimumSize("a").?;
    const default_maximum = container.getPaneMaximumSize("a").?;
    const default_body_height = container.bodyRect("a").?.h.snap();
    const default_width = container.bodyRect("a").?.w.snap();
    const default_size = container.getPaneSize("a").?;

    container_mod.setGlobalPaneHeaderSize(2);
    try container.layout(rect);
    const override_minimum = container.getPaneMinimumSize("a").?;
    const override_maximum = container.getPaneMaximumSize("a").?;
    const override_body_height = container.bodyRect("a").?.h.snap();
    const override_size = container.getPaneSize("a").?;
    try testing.expectEqual(@as(usize, 2), container.sections.items[0].header_rect.h.snap());
    try testing.expectEqualStrings("a", container.hitTest(rect, 2, 1).?.toggle);

    container_mod.setGlobalPaneHeaderSize(container_mod.DEFAULT_PANE_HEADER_SIZE);
    try container.layout(rect);
    try testing.expectEqual(@as(usize, 1), container.sections.items[0].header_rect.h.snap());
    try testing.expectEqual(@as(usize, 49), container.bodyRect("a").?.h.snap());
    try testing.expectEqual(@as(?usize, 50), container.getPaneSize("a"));

    try testing.expectEqual(@as(usize, 11), default_minimum);
    try testing.expectEqual(@as(usize, 101), default_maximum);
    try testing.expectEqual(@as(usize, 49), default_body_height);
    try testing.expectEqual(@as(usize, 20), default_width);
    try testing.expectEqual(@as(usize, 50), default_size);
    try testing.expectEqual(@as(usize, 12), override_minimum);
    try testing.expectEqual(@as(usize, 102), override_maximum);
    try testing.expectEqual(@as(usize, 48), override_body_height);
    try testing.expectEqual(@as(usize, 50), override_size);
}

test "ViewPaneContainer: reclamps a collapsed pane when the global header size changes" {
    const allocator = testing.allocator;
    defer container_mod.setGlobalPaneHeaderSize(container_mod.DEFAULT_PANE_HEADER_SIZE);
    container_mod.setGlobalPaneHeaderSize(container_mod.DEFAULT_PANE_HEADER_SIZE);
    var model = model_mod.ViewContainerModel.init(allocator, .{ .id = "test", .title = "Views", .icon = "" });
    defer model.deinit();
    try model.addView(.{ .id = "a", .name = "A", .order = 0, .weight = 40, .collapsed = true });
    try model.addView(.{ .id = "b", .name = "B", .order = 1, .weight = 40 });

    var a = TestPane{};
    var b = TestPane{};
    const panes = [_]container_mod.Pane{
        .{ .id = "a", .title = "A", .context = &a, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
        .{ .id = "b", .title = "B", .context = &b, .render_body = TestPane.render, .handle_key = TestPane.key, .handle_mouse = TestPane.mouse, .title_actions = TestPane.actions },
    };
    const container = try container_mod.ViewPaneContainer.init(allocator, std.testing.io, &model, &panes);
    defer {
        container.deinit();
        allocator.destroy(container);
    }
    const rect = ui.Rect.fromFloats(0, 0, 20, 100);
    try container.layout(rect);
    const default_size = container.getPaneSize("a").?;

    container_mod.setGlobalPaneHeaderSize(2);
    try container.layout(rect);
    const override_size = container.getPaneSize("a").?;

    container_mod.setGlobalPaneHeaderSize(container_mod.DEFAULT_PANE_HEADER_SIZE);
    try container.layout(rect);
    const restored_size = container.getPaneSize("a").?;

    try testing.expectEqual(@as(usize, 1), default_size);
    try testing.expectEqual(@as(usize, 2), override_size);
    try testing.expectEqual(@as(usize, 1), restored_size);
    try testing.expectEqual(@as(usize, 0), container.sections.items[0].body_rect.h.snap());
}
