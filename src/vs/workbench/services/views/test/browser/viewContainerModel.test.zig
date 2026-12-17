// Port of `src/vs/workbench/services/views/test/browser/viewContainerModel.test.ts`.
//
// The terminal model uses synchronous view events and cell-based sizes.

const std = @import("std");
const views = @import("../../common/viewContainerModel.zig");
const ViewContainerModel = views.ViewContainerModel;

test "ViewContainerModel: visibility and active view" {
    const allocator = std.testing.allocator;
    var model = ViewContainerModel.init(allocator, .{
        .id = "explorer",
        .title = "Explorer",
        .icon = "files",
    });
    defer model.deinit();

    try model.addView(.{ .id = "files", .name = "Files" });
    try model.addView(.{ .id = "outline", .name = "Outline" });
    try std.testing.expectEqualStrings("files", model.activeView().?);

    model.setVisible("files", false);
    try std.testing.expect(!model.isVisible("files"));
    model.setActiveView("outline");
    try std.testing.expectEqualStrings("outline", model.activeView().?);

    const visible = try model.visibleViews(allocator);
    defer allocator.free(visible);
    try std.testing.expectEqual(@as(usize, 1), visible.len);
    try std.testing.expectEqualStrings("outline", visible[0].id);
}

test "ViewContainerModel: a public id resolves the active descriptor after a move" {
    var first = ViewContainerModel.init(std.testing.allocator, .{ .id = "first", .title = "First", .icon = "" });
    defer first.deinit();
    var second = ViewContainerModel.init(std.testing.allocator, .{ .id = "second", .title = "Second", .icon = "" });
    defer second.deinit();
    try first.addView(.{ .id = "graph", .view_id = "workbench.scm.history", .name = "Graph" });
    try second.addView(.{ .id = "graph", .view_id = "workbench.scm.history", .name = "Graph", .in_container = false });
    try std.testing.expectEqualStrings("workbench.scm.history", first.viewId("graph"));
    try std.testing.expect(second.activeViewDescriptor("workbench.scm.history") == null);
    try std.testing.expect(first.moveTo("graph", &second));
    try std.testing.expect(first.activeViewDescriptor("workbench.scm.history") == null);
    try std.testing.expectEqualStrings("graph", second.activeViewDescriptor("workbench.scm.history").?.id);
    second.setAvailable("graph", false);
    try std.testing.expect(!second.contains("workbench.scm.history"));
}

test "ViewContainerModel: active descriptors change independently of visibility" {
    var model = ViewContainerModel.init(std.testing.allocator, .{ .id = "test", .title = "Test", .icon = "" });
    defer model.deinit();
    const Probe = struct {
        events: std.ArrayList(u8) = .empty,
        fn active(event: ViewContainerModel.ActiveChange, self: *@This()) !void {
            try self.events.append(std.testing.allocator, if (event.added.len != 0) '+' else '-');
        }
        fn show(_: void, self: *@This()) !void {
            try self.events.append(std.testing.allocator, 's');
        }
        fn hide(_: void, self: *@This()) !void {
            try self.events.append(std.testing.allocator, 'h');
        }
    };
    var probe = Probe{};
    defer probe.events.deinit(std.testing.allocator);
    _ = try model.on_did_change_active_view_descriptors.listen(&probe, Probe.active);
    _ = try model.on_did_add_visible_view_descriptors.listen(&probe, Probe.show);
    _ = try model.on_did_remove_visible_view_descriptors.listen(&probe, Probe.hide);
    try model.addView(.{ .id = "template", .name = "Template", .in_container = false });
    try std.testing.expect(!model.hasActiveViewDescriptors());
    try model.addView(.{ .id = "a", .name = "A" });
    model.setVisible("a", false);
    try std.testing.expect(model.hasActiveViewDescriptors());
    model.setAvailable("a", false);
    try std.testing.expect(!model.hasActiveViewDescriptors());
    model.setVisible("a", true);
    model.setAvailable("a", true);
    model.removeView("a");
    try std.testing.expectEqualStrings("+sh-+sh-", probe.events.items);
}

const contexts = @import("../../../../../platform/contextkey/common/contextkey.zig");

test "ViewContainerModel: change visibility while activating a conditional view" {
    const Probe = struct {
        model: *ViewContainerModel,
        show: bool,
        activations: usize = 0,
        additions: usize = 0,

        fn active(event: ViewContainerModel.ActiveChange, self: *@This()) !void {
            if (event.added.len == 0) return;
            self.activations += 1;
            self.model.setVisible("view1", self.show);
        }
        fn added(_: void, self: *@This()) !void {
            self.additions += 1;
        }
    };
    for ([_]bool{ true, false }) |show| {
        var keys = contexts.ContextKeyService.init(std.testing.allocator);
        defer keys.deinit();
        const key = try keys.createKey("showview1", .{ .boolean = false });
        defer key.dispose();
        var model = ViewContainerModel.init(std.testing.allocator, .{ .id = "test", .title = "Test", .icon = "" });
        defer model.deinit();
        model.context = keys.asContext();
        const condition = contexts.Expr{ .Defined = "showview1" };
        try model.addView(.{ .id = "view1", .name = "Test View 1", .when = &condition });
        if (show) model.setVisible("view1", false);
        try std.testing.expect(!model.hasActiveViewDescriptors());
        var probe = Probe{ .model = &model, .show = show };
        _ = try model.on_did_change_active_view_descriptors.listen(&probe, Probe.active);
        _ = try model.on_did_add_visible_view_descriptors.listen(&probe, Probe.added);
        key.set(.{ .boolean = true });
        try std.testing.expectEqual(1, probe.activations);
        try std.testing.expectEqual(@as(usize, @intFromBool(show)), probe.additions);
        try std.testing.expectEqual(show, model.isVisible("view1"));
        key.reset();
        try std.testing.expect(!model.hasActiveViewDescriptors());
        model.removeView("view1");
        try std.testing.expect(model.context_listener == null);
        key.set(.{ .boolean = true });
        try std.testing.expectEqual(1, probe.activations);
    }
}
