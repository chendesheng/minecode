// Port of the active-container and focus subset of
// src/vs/platform/layout/browser/layoutService.ts.
// A terminal window has a single main container, unavailable until mounted.
const ui = @import("ui");

pub const ILayoutService = struct {
    context: *anyopaque,
    active_container: *const fn (*anyopaque) ?*ui.Node,
    focus_fn: *const fn (*anyopaque) void,

    pub fn activeContainer(self: ILayoutService) ?*ui.Node {
        return self.active_container(self.context);
    }

    pub fn focus(self: ILayoutService) void {
        self.focus_fn(self.context);
    }
};
