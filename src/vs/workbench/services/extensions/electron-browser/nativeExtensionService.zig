// Port of RestartExtensionHostAction from
// src/vs/workbench/services/extensions/electron-browser/nativeExtensionService.ts.
const actions = @import("../../../../platform/actions/common/actions.zig");
const extensions = @import("../common/extensions.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

pub const restart_extension_host: actions.Action2 = .{
    .command = .{ .id = "workbench.action.restartExtensionHost", .title = "Restart Extension Host", .category = "Developer" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = restart,
};

fn restart(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(extensions.extension_service_id);
    if (try service.stopExtensionHosts("An explicit request", false)) try service.startExtensionHosts();
}
