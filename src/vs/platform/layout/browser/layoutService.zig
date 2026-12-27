// Port of the active-container and focus subset of
// src/vs/platform/layout/browser/layoutService.ts.
// A terminal window has a single main container, unavailable until mounted.
const ui = @import("ui");

const Emitter = @import("../../../base/common/event.zig").Emitter;

/// Dimensions are in terminal cells.
pub const Dimension = struct { width: usize, height: usize };
pub const ContainerLayout = struct { container: *ui.Node, dimension: Dimension };
/// The embedded host also reports the horizontal clearance needed for
/// native window controls when quick input overlaps the title bar.
pub const LayoutOffsetInfo = struct {
    top: usize = 0,
    quick_pick_top: usize = 0,
    quick_pick_inset: usize = 0,
};

pub const ILayoutService = struct {
    on_did_layout_main_container: *Emitter(Dimension),
    on_did_layout_active_container: *Emitter(Dimension),
    on_did_layout_container: *Emitter(ContainerLayout),
    context: *anyopaque,
    active_container: *const fn (*anyopaque) ?*ui.Node,
    active_container_offset: *const fn (*anyopaque) LayoutOffsetInfo,
    focus_fn: *const fn (*anyopaque) void,

    pub fn activeContainer(self: ILayoutService) ?*ui.Node {
        return self.active_container(self.context);
    }

    pub fn activeContainerOffset(self: ILayoutService) LayoutOffsetInfo {
        return self.active_container_offset(self.context);
    }

    pub fn focus(self: ILayoutService) void {
        self.focus_fn(self.context);
    }
};
