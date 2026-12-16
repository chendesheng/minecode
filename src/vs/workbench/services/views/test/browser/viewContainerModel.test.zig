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
