// Port of the terminal view-container registration in
// src/vs/workbench/contrib/terminal/browser/terminal.contribution.ts.
// "terminal" is the native alias for the upstream TERMINAL_VIEW_ID.
const views = @import("../../../common/views.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");

pub const container_id = "terminal";

pub fn registerViews(registry: *views.ViewsRegistry) !void {
    try registry.registerViews(&.{.{ .id = container_id, .name = "Terminal" }}, container_id);
}

pub fn registerViewContainer(registry: *views.ViewContainersRegistry) !void {
    _ = try registry.register(.{
        .id = container_id,
        .title = "Terminal",
        .icon = terminal_icon.codicon(codicons.Codicon.terminal, ">"),
        .hide_if_empty = true,
        .order = 3,
        .storage_id = container_id,
    }, .panel, .{ .is_default = true, .do_not_register_open_command = true });
}
