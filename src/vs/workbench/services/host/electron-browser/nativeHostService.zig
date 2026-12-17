// Port of src/vs/workbench/services/host/electron-browser/nativeHostService.ts.
// Terminal focus reports replace native window focus events. In a single
// process the lifecycle service handles reload and quit directly. A modal
// dialog must finish before another close request can enter the veto chain.
const std = @import("std");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const IHostService = @import("../browser/host.zig").IHostService;
const IDialogService = @import("../../../../platform/dialogs/common/dialogs.zig").IDialogService;
const LifecycleService = @import("../../lifecycle/common/lifecycleService.zig").LifecycleService;

pub const WorkbenchHostService = struct {
    lifecycle: *LifecycleService,
    dialogs: IDialogService,
    focused: bool = true,
    on_did_change_focus: Emitter(bool),

    pub fn init(allocator: std.mem.Allocator, lifecycle: *LifecycleService, dialogs: IDialogService) WorkbenchHostService {
        return .{ .lifecycle = lifecycle, .dialogs = dialogs, .on_did_change_focus = .init(allocator) };
    }

    pub fn deinit(self: *WorkbenchHostService) void {
        self.on_did_change_focus.deinit();
    }

    pub fn interface(self: *WorkbenchHostService) IHostService {
        return .{
            .context = self,
            .has_focus = hasFocus,
            .on_did_change_focus = &self.on_did_change_focus,
            .request_shutdown = .{ .context = self, .run = shutdown },
            .request_reload = .{ .context = self, .run = reload },
        };
    }

    fn shutdown(context: *anyopaque) !void {
        const self: *WorkbenchHostService = @ptrCast(@alignCast(context));
        if (!self.dialogs.hasDialog()) self.lifecycle.shutdown(.quit);
    }

    fn reload(context: *anyopaque) !void {
        const self: *WorkbenchHostService = @ptrCast(@alignCast(context));
        if (!self.dialogs.hasDialog()) self.lifecycle.shutdown(.reload);
    }

    fn hasFocus(context: *anyopaque) bool {
        const self: *WorkbenchHostService = @ptrCast(@alignCast(context));
        return self.focused;
    }

    pub fn setFocus(self: *WorkbenchHostService, focused: bool) !void {
        if (self.focused == focused) return;
        self.focused = focused;
        try self.on_did_change_focus.fire(focused);
    }
};
