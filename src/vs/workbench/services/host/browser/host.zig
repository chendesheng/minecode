// Port of the window focus and shutdown subset of
// src/vs/workbench/services/host/browser/host.ts.
// Terminal windows supply the native launcher and workspace switch binding.
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");

pub const host_service_id = instantiation.ServiceIdentifier(IHostService, "hostService");

pub const WorkspaceTarget = struct {
    folders: []const []const u8,
    names: []const ?[]const u8 = &.{},
    configuration: ?[]const u8 = null,
};

pub const WindowTarget = union(enum) {
    file: []const u8,
    workspace: WorkspaceTarget,
};
pub const IHostService = struct {
    context: *anyopaque,
    has_focus: *const fn (*anyopaque) bool,
    on_did_change_focus: *Emitter(bool),
    request_shutdown: @import("../../../../base/common/async.zig").Continuation,

    request_reload: ?@import("../../../../base/common/async.zig").Continuation = null,
    /// TUI-only job control: asks the native window to stop the process and
    /// hand the terminal back to the shell. Browser windows have no equivalent.
    request_suspend: ?@import("../../../../base/common/async.zig").Continuation = null,
    open_window_context: ?*anyopaque = null,
    open_window_fn: ?*const fn (*anyopaque, WindowTarget) anyerror!void = null,

    pub fn openWindow(self: IHostService, target: WindowTarget) !void {
        try (self.open_window_fn orelse return error.WindowOpeningUnavailable)(self.open_window_context orelse self.context, target);
    }

    pub fn reload(self: IHostService) !void {
        try (self.request_reload orelse return error.WindowReloadUnavailable).call();
    }

    /// Stops the process for shell job control and returns after `SIGCONT`.
    /// The native window restores its terminal modes around the stop.
    pub fn suspendToBackground(self: IHostService) !void {
        try (self.request_suspend orelse return error.SuspendUnavailable).call();
    }

    pub fn shutdown(self: IHostService) !void {
        try self.request_shutdown.call();
    }

    pub fn hasFocus(self: IHostService) bool {
        return self.has_focus(self.context);
    }
};
