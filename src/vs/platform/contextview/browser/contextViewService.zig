// Port of src/vs/platform/contextview/browser/contextViewService.ts and the
// absolute-positioned ContextView from base/browser/ui/contextview/contextview.ts.
// Delegates lay out anchored content in terminal cells in the active container.
const ui = @import("ui");
const api = @import("contextView.zig");

pub const ContextViewService = struct {
    pub const before_paint_order: i32 = 86;

    layout_service: @import("../../layout/browser/layoutService.zig").ILayoutService,
    element: ?*ui.Node = null,
    delegate: ?api.Delegate = null,
    ui_window: ?*ui.Window = null,
    before_paint: ?ui.Window.BeforePaintRegistration = null,

    pub fn interface(self: *@This()) api.IContextViewService {
        return .{ .context = self, .show = show, .hide = hide };
    }

    fn show(context: *anyopaque, delegate: api.Delegate) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const parent = self.layout_service.activeContainer() orelse return error.MissingContainer;
        hide(self);
        const view = self.element orelse blk: {
            const view = try parent.ownerDocument().createElement(.div);
            try view.setAttribute("data-overlay", "context-view");
            _ = try parent.appendChild(view);
            self.element = view.retain();
            break :blk view;
        };
        if (view.parent != parent) _ = try parent.appendChild(view);
        view.clearChildren();
        try view.setStyle(.{
            .position = .absolute,
            .z_index = 2575,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
        });
        view.setPointerEvents(delegate.on_dom_event != null);
        if (delegate.on_dom_event) |listener| try view.addEventListener(listener);
        self.delegate = delegate;
        errdefer hide(self);
        if (ui.Window.windowOf(parent.ownerDocument())) |win| {
            self.ui_window = win;
            self.before_paint = win.addBeforePaint(.{
                .context = self,
                .run = beforePaint,
                .order = before_paint_order,
            }) catch null;
        }
        try delegate.render(delegate.context, view);
    }

    fn beforePaint(context: *anyopaque) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const delegate = self.delegate orelse return;
        const view = self.element orelse return;
        try delegate.render(delegate.context, view);
    }

    fn hide(context: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.before_paint) |reg| {
            self.before_paint = null;
            if (self.ui_window) |win| win.removeBeforePaint(reg);
        }
        self.ui_window = null;
        const delegate = self.delegate orelse return;
        self.delegate = null;
        if (delegate.on_dom_event) |listener| _ = self.element.?.removeEventListener(listener);
        // The visible view already owns its inline style allocation.
        self.element.?.setStyle(.{ .display = .none }) catch unreachable;
        delegate.on_hide(delegate.context);
    }

    pub fn deinit(self: *@This()) void {
        hide(self);
        if (self.element) |view| {
            view.remove();
            view.release();
        }
        self.element = null;
    }
};
