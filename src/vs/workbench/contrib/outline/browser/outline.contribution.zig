// Port of the view registration in src/vs/workbench/contrib/outline/browser/outline.contribution.ts.
// The terminal uses the native outline ID and explicit pane factory.
const views = @import("../../../common/views.zig");

const OutlineView = @import("outlinePane.zig").OutlineView;

pub fn registerViews(registry: *views.ViewsRegistry, owner: *OutlineView) !void {
    try registry.registerViews(&.{.{ .id = "outline", .ctor_descriptor = views.ViewFactory.bind(owner, OutlineView.pane), .name = "Outline", .order = 2, .weight = 30, .collapsed = true }}, "explorer");
}
