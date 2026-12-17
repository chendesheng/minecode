// Port of the anchored view delegate from src/vs/platform/contextview/browser/contextView.ts.
const ui = @import("ui");

pub const Delegate = struct {
    context: *anyopaque,
    render: *const fn (*anyopaque, *ui.Node) anyerror!void,
    layout: ?*const fn (*anyopaque, *ui.Node) anyerror!void = null,
    on_hide: *const fn (*anyopaque) void,
    /// ContextView.onDOMEvent, bound for the lifetime of this delegate.
    /// The terminal view covers the viewport so an outside press can
    /// dismiss the picker without also activating the underlying control.
    on_dom_event: ?ui.Listener = null,
};

pub const IContextViewService = struct {
    context: *anyopaque,
    show: *const fn (*anyopaque, Delegate) anyerror!void,
    hide: *const fn (*anyopaque) void,

    pub fn showContextView(self: @This(), delegate: Delegate) !void {
        try self.show(self.context, delegate);
    }

    pub fn hideContextView(self: @This()) void {
        self.hide(self.context);
    }
};

pub const context_view_service_id = @import("../../instantiation/common/instantiation.zig").ServiceIdentifier(IContextViewService, "contextViewService");
