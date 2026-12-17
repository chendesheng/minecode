// Port of the delayed-show lifecycle in src/vs/platform/hover/browser/hoverService.ts.
// Each terminal list owns its targets and hover DOM. The list's one active
// hover uses a cancellable window deadline in place of timeout(). Nested
// web hovers and sticky markdown controls are outside this subset.
const dispatch = @import("../../../base/common/windowDispatch.zig");
const configuration = @import("../../configuration/common/configuration.zig");
const time = @import("../../../base/common/timeCompat.zig");

pub const DelayedHover = struct {
    deadline: dispatch.Task = .{},
    visible: bool = false,
    context: *anyopaque = undefined,
    on_show: ?*const fn (*anyopaque) void = null,

    pub fn bind(self: *DelayedHover, window: ?*dispatch.Queue, context: *anyopaque, on_show: ?*const fn (*anyopaque) void) void {
        self.hideHover();
        self.deadline = .{ .queue = window, .context = self, .run = show };
        self.context = context;
        self.on_show = on_show;
    }

    // Called on entry to a new target. The owner identifies same-target
    // events before replacing any borrowed row data.
    pub fn showDelayedHover(self: *DelayedHover, config: ?*const configuration.IConfigurationService) void {
        const window = self.deadline.queue orelse return;
        self.visible = false;
        var delay: i64 = if (@import("builtin").os.tag == .macos) 1500 else 500;
        if (config) |service| {
            if (service.getValue("workbench.hover.delay")) |value| {
                if (value.* == .integer) delay = @max(0, value.integer);
            }
        }
        self.deadline.schedule(time.milliTimestamp(window.io) +| delay);
    }

    fn show(context: *anyopaque, _: i64, _: bool) bool {
        const self: *DelayedHover = @ptrCast(@alignCast(context));
        self.visible = true;
        if (self.on_show) |notify| notify(self.context);
        return true;
    }

    pub fn showInstantHover(self: *DelayedHover) void {
        self.deadline.cancel();
        self.visible = true;
        if (self.on_show) |notify| notify(self.context);
    }

    pub fn hideHover(self: *DelayedHover) void {
        self.deadline.cancel();
        self.visible = false;
    }
};
