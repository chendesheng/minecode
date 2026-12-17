// Terminal lifecycle coverage for the owner tested in
// `src/vs/workbench/test/browser/parts/paneCompositePart.test.ts`.
// These exercise retained terminal bodies and focus. Browser CSS sizing
// and fractional device-pixel ratios are outside these cases.
const std = @import("std");
const ui = @import("ui");
const pane = @import("../../../browser/parts/paneCompositePart.zig");
const PaneCompositePart = pane.PaneCompositePart;
const CompositeLayout = pane.CompositeLayout;
const CompositeBarPosition = pane.CompositeBarPosition;
const OpenEvent = pane.OpenEvent;

test "paneCompositePart: retry failed creation and reuse a registered body" {
    var part = PaneCompositePart.init(std.testing.allocator, "sidebar", "sidebar", .sidebar);
    defer part.deinit();
    const Probe = struct {
        part: *PaneCompositePart,
        attempts: usize = 0,

        fn create(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.attempts += 1;
            if (self.attempts == 1) return error.TestCreationFailed;
            try self.part.registerBody("lazy", .{ .context = self, .layout = layout });
        }

        fn layout(_: *anyopaque, _: *ui.Node, _: CompositeLayout) !bool {
            return true;
        }
    };
    var probe = Probe{ .part = &part };
    try part.addPaneComposite(.{ .id = "lazy", .name = "Lazy" });
    try part.registerCompositeFactory("lazy", .{ .context = &probe, .create = Probe.create });
    try std.testing.expectEqual(0, probe.attempts);
    try std.testing.expectError(error.TestCreationFailed, part.openPaneComposite("lazy", false));
    try std.testing.expect(part.active_id == null);
    _ = try part.openPaneComposite("lazy", false);
    _ = try part.hideActiveComposite();
    _ = try part.openPaneComposite("lazy", true);
    try std.testing.expectEqual(2, probe.attempts);
    part.unregisterCompositeFactory("lazy");
    try std.testing.expect(part.getPaneComposite("lazy").?.factory == null);
}

test "paneCompositePart: switching detaches hidden content and reuses the same DOM" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var part = PaneCompositePart.init(allocator, "panel", "panel", .panel);
    defer part.deinit();
    try part.addPaneComposite(.{ .id = "first", .name = "First", .order = 0 });
    try part.addPaneComposite(.{ .id = "second", .name = "Second", .order = 1 });
    _ = try part.openPaneComposite("first", false);
    const parent = try part.createContentArea(root);
    const first = part.activeContainer().?;
    const Probe = struct {
        calls: usize = 0,

        fn layout(context: *anyopaque, node: *ui.Node, options: CompositeLayout) !bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            try node.setTextContent(if (options.focused) "A" else "a");
            return true;
        }
    };
    var probe = Probe{};
    try part.registerBody("first", .{ .context = &probe, .layout = Probe.layout });
    const options = CompositeLayout{ .content = .{}, .focused = true, .palette = null };
    try std.testing.expect(try part.layoutActiveComposite(options));
    _ = try part.openPaneComposite("second", false);
    try std.testing.expect(first.parent == null);
    const second = part.activeContainer().?;
    try std.testing.expect(!try part.layoutActiveComposite(options));
    try std.testing.expectEqual(1, probe.calls);
    try second.setTextContent("B");
    try window.paintFrame();
    try std.testing.expectEqual(@as(u32, 'B'), window.grid().cluster[0]);
    _ = try part.openPaneComposite("first", false);
    try std.testing.expect(second.parent == null);
    try std.testing.expectEqual(first, part.activeContainer().?);
    try std.testing.expectEqual(first, parent.lastChild().?);
    try std.testing.expect(try part.layoutActiveComposite(options));
    try std.testing.expectEqual(2, probe.calls);
    try window.paintFrame();
    try std.testing.expectEqual(@as(u32, 'A'), window.grid().cluster[0]);
    try part.hideActivePaneComposite();
    try std.testing.expect(parent.firstChild() == null);
}

test "paneCompositePart: focus on open precedes the event and reopening can restore focus" {
    const Probe = struct {
        calls: usize = 0,
        opened: usize = 0,

        fn focus(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }

        fn onOpen(event: OpenEvent, self: *@This()) !void {
            if (event.focus) try std.testing.expectEqual(1, self.calls);
            self.opened += 1;
        }
    };
    var probe = Probe{};
    var part = PaneCompositePart.init(std.testing.allocator, "panel", "panel", .panel);
    defer part.deinit();
    try part.addPaneComposite(.{ .id = "first", .name = "First" });
    try part.registerBody("first", .{ .context = &probe, .focus = Probe.focus });
    _ = try part.on_did_pane_composite_open.listen(&probe, Probe.onOpen);
    _ = try part.openPaneComposite("first", true);
    _ = try part.openPaneComposite("first", false);
    try std.testing.expectEqual(1, probe.calls);
    _ = try part.openPaneComposite("first", true);
    try std.testing.expectEqual(2, probe.calls);
    try std.testing.expectEqual(1, probe.opened);
}

test "paneCompositePart: open, hide and last active" {
    const allocator = std.testing.allocator;
    var part = PaneCompositePart.init(allocator, "workbench.registry.view.containers.panel", "workbench.parts.panel", .panel);
    defer part.deinit();

    try part.addPaneComposite(.{ .id = "workbench.panel.markers", .name = "Problems", .order = 0 });
    try part.addPaneComposite(.{ .id = "terminal", .name = "Terminal", .order = 3 });

    try std.testing.expect(!part.isVisible());
    const opened = try part.openPaneComposite("workbench.panel.markers", true);
    try std.testing.expectEqualStrings("workbench.panel.markers", opened.?.id);
    try std.testing.expect(part.isVisible());
    try std.testing.expectEqualStrings("workbench.panel.markers", part.getActivePaneComposite().?.id);
    try std.testing.expectEqualStrings("Problems", part.title_label.title);

    _ = try part.openPaneComposite("terminal", false);
    // `showComposite` remembers the composite that is now active.
    try std.testing.expectEqualStrings("terminal", part.getLastActivePaneCompositeId());
    try std.testing.expectEqualStrings("Terminal", part.title_label.title);

    try part.hideActivePaneComposite();
    try std.testing.expect(!part.isVisible());
    try std.testing.expectEqualStrings("terminal", part.getLastActivePaneCompositeId());
    try std.testing.expectEqualStrings("", part.title_label.title);
    try std.testing.expect(!part.has_actions);

    try std.testing.expect(try part.setPaneCompositeVisible("terminal", false));
    try std.testing.expect(part.bar.findItemConst("terminal").?.visible == false);
    // Opening a hidden composite re-shows it, like the browser bar.
    try std.testing.expect(try part.openPaneComposite("terminal", false) != null);
    const missing = try part.openPaneComposite("missing", false);
    try std.testing.expect(missing == null);
}

test "paneCompositePart: title actions and composite bar position" {
    const allocator = std.testing.allocator;
    var part = PaneCompositePart.init(allocator, "workbench.contributions.viewlets", "workbench.parts.sidebar", .sidebar);
    defer part.deinit();

    try part.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 0 });
    try part.addPaneComposite(.{ .id = "search", .name = "Search", .order = 1 });

    // `snap` allows closing the part and dragging it open while it contains
    // visible view containers, whether or not it hosts the composite bar.
    try std.testing.expect(part.snap());
    try std.testing.expectEqual(@as(usize, 0), (try part.getVisiblePaneCompositeIds(allocator)).len);

    try std.testing.expect(try part.setCompositeBar(true, .title));
    try std.testing.expect(part.snap());
    try std.testing.expectEqual(CompositeBarPosition.title, part.getCompositeBarPosition().?);
    const visible = try part.getVisiblePaneCompositeIds(allocator);
    defer allocator.free(visible);
    try std.testing.expectEqual(@as(usize, 2), visible.len);
    try std.testing.expectEqualStrings("explorer", visible[0]);

    _ = try part.openPaneComposite("search", true);
    try std.testing.expectEqualStrings("Search", part.title_label.title);

    try part.setTitleActions(&.{.{ .id = "search.action.clearSearchResults", .label = "Clear Search Results", .glyph = 'x' }}, &.{});
    try std.testing.expect(part.has_actions);

    // Updates for an inactive composite are ignored.
    try part.onTitleAreaUpdate("explorer", "Explorer (renamed)", &.{}, &.{});
    try std.testing.expectEqualStrings("Search", part.title_label.title);
    try std.testing.expectEqualStrings("search.action.clearSearchResults", part.primary_actions.items[0].id);

    try part.onTitleAreaUpdate("search", "Search (renamed)", &.{}, &.{});
    try std.testing.expectEqualStrings("Search (renamed)", part.title_label.title);
    try std.testing.expect(!part.has_actions);
}

test "paneCompositePart: removing the active composite opens the next visible one" {
    const allocator = std.testing.allocator;
    var part = PaneCompositePart.init(allocator, "workbench.contributions.viewlets", "workbench.parts.sidebar", .sidebar);
    defer part.deinit();

    try part.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 0 });
    try part.addPaneComposite(.{ .id = "search", .name = "Search", .order = 1 });
    _ = try part.openPaneComposite("explorer", false);

    try part.removePaneComposite("explorer");
    try std.testing.expectEqualStrings("search", part.getActivePaneComposite().?.id);

    try part.removePaneComposite("search");
    try std.testing.expect(part.getActivePaneComposite() == null);
    try std.testing.expect(!part.isVisible());
}

test "paneCompositePart: deregistering the last composite hides its retained message" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const PanelPart = @import("../../../browser/parts/panel/panelPart.zig").PanelPart;
    var panel = PanelPart.init(allocator);
    defer panel.deinit();
    try panel.base.create(root);
    panel.base.layout(30, 4, 0, 0);
    const part = &panel.pane;
    try part.addPaneComposite(.{ .id = "empty", .name = "Empty" });
    _ = try part.openPaneComposite("empty", false);
    const placement = CompositeLayout{ .content = ui.Rect.fromFloats(0, 1, 30, 3), .focused = false, .palette = null };
    part.layoutComposite(&panel.base, placement, null);
    const message = panel.base.placeholder.node orelse return error.MissingEmptyMessage;
    try std.testing.expect(message.style().display == null);
    try part.removePaneComposite("empty");
    try std.testing.expect(!part.isVisible());
    try std.testing.expect(message.style().display == .none);
    try part.addPaneComposite(.{ .id = "replacement", .name = "Replacement" });
    _ = try part.openPaneComposite("replacement", false);
    try std.testing.expectEqual(message, panel.base.placeholder.node.?);
    try std.testing.expect(message.style().display == null);
}

test "paneCompositePart: retained controls receive size on attach, resize and reveal without presentation" {
    const Probe = struct {
        widths: [3]usize = undefined,
        count: usize = 0,

        fn controls(context: *anyopaque, _: *ui.Node, _: ui.Rect, options: CompositeLayout) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.widths[self.count] = options.content.w.snap();
            self.count += 1;
        }

        fn present(_: *anyopaque, _: *ui.Node, _: CompositeLayout) !bool {
            return true;
        }
    };
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const PanelPart = @import("../../../browser/parts/panel/panelPart.zig").PanelPart;
    var panel = PanelPart.init(allocator);
    defer panel.deinit();
    try panel.base.create(root);
    panel.base.layout(30, 4, 0, 0);
    const part = &panel.pane;
    try part.addPaneComposite(.{ .id = "first", .name = "First" });
    try part.addPaneComposite(.{ .id = "second", .name = "Second" });
    _ = try part.openPaneComposite("first", false);
    var options = CompositeLayout{ .content = ui.Rect.fromFloats(0, 1, 30, 3), .focused = false, .palette = null };
    part.layoutComposite(&panel.base, options, null);
    var probe = Probe{};
    try part.registerBody("first", .{ .context = &probe, .layout = Probe.present, .layout_controls = Probe.controls });
    try std.testing.expect(try part.layoutActiveComposite(options));
    try std.testing.expectEqual(1, probe.count);
    options.content.w = .fromUsize(20);
    part.layoutComposite(&panel.base, options, null);
    _ = try part.openPaneComposite("second", false);
    options.content.w = .fromUsize(25);
    part.layoutComposite(&panel.base, options, null);
    try std.testing.expectEqual(2, probe.count);
    _ = try part.openPaneComposite("first", false);
    try std.testing.expectEqualSlices(usize, &.{ 30, 20, 25 }, probe.widths[0..probe.count]);
}

test "paneCompositePart: preserve focus across reveals until blur or deregistration" {
    var keys = @import("../../../../platform/contextkey/common/contextkey.zig").ContextKeyService.init(std.testing.allocator);
    defer keys.deinit();
    var part = PaneCompositePart.init(std.testing.allocator, "panel", "panel", .panel);
    defer part.deinit();
    try part.bindContextKeys(keys.interface(), "activePanel", "panelFocus");
    try part.addPaneComposite(.{ .id = "one", .name = "One", .order = 0 });
    try part.addPaneComposite(.{ .id = "two", .name = "Two", .order = 1 });
    _ = try part.openPaneComposite("one", true);
    try std.testing.expect(keys.getValue("panelFocus").boolean);
    try part.setVisible(false);
    try std.testing.expect(!keys.getValue("panelFocus").boolean);
    try std.testing.expectEqualStrings("", keys.getValue("activePanel").string);
    try part.setVisible(true);
    try std.testing.expect(keys.getValue("panelFocus").boolean);
    try std.testing.expect(part.activeCompositeFocused());
    _ = try part.openPaneComposite("two", false);
    try std.testing.expectEqualStrings("two", keys.getValue("activePanel").string);
    try std.testing.expect(!keys.getValue("panelFocus").boolean);
    try std.testing.expect(!part.activeCompositeFocused());
    _ = try part.openPaneComposite("one", false);
    try std.testing.expect(part.activeCompositeFocused());
    part.setFocusTarget(false);
    try std.testing.expect(!part.activeCompositeFocused());
    _ = try part.openPaneComposite("one", true);
    try part.removePaneComposite("one");
    try std.testing.expect(part.focused_id == null);
    try std.testing.expect(!part.activeCompositeFocused());
}

test "paneCompositePart: hideIfEmpty observes active descriptors and disposes with its container" {
    const allocator = std.testing.allocator;
    var part = PaneCompositePart.init(allocator, "panel", "panel", .panel);
    defer part.deinit();
    try part.addPaneComposite(.{ .id = "test", .name = "Test", .order = 0 });
    var model = @import("../../../services/views/common/viewContainerModel.zig").ViewContainerModel.init(allocator, .{ .id = "test", .title = "Test", .icon = "" });
    defer model.deinit();
    var bar = @import("../../../browser/parts/paneCompositeBar.zig").PaneCompositeBar{};
    defer bar.deinit(allocator);
    try bar.onDidRegisterViewContainer(&part, &model);
    try std.testing.expect(!part.bar.findItem("test").?.visible);
    try model.addView(.{ .id = "hidden", .name = "Hidden", .visible = false });
    try std.testing.expect(part.bar.findItem("test").?.visible);
    model.setAvailable("hidden", false);
    try std.testing.expect(!part.bar.findItem("test").?.visible);
    _ = try part.openPaneComposite("test", false);
    try std.testing.expect(part.bar.findItem("test").?.visible);
    try part.hideActivePaneComposite();
    try std.testing.expect(!part.bar.findItem("test").?.visible);
    bar.onDidDeregisterViewContainer("test");
    model.setAvailable("hidden", true);
    try std.testing.expect(!part.bar.findItem("test").?.visible);
}
