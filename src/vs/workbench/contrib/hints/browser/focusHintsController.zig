// Window-level lifecycle for the Minecode focus-hints contribution. The
// overlay, its word/F4 entry points, action dispatch and cancellation live
// with the hints owner; TerminalWorkbench supplies only the narrow host
// operations for focus, editor words and chrome hit targets.
const std = @import("std");
const ui = @import("ui");
const hints = @import("focusHints.zig");
const Range = @import("../../../../editor/common/core/range.zig").Range;
const IEditorView = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").IEditorView;

pub const WordView = struct {
    view: *IEditorView,
    origin_x: usize,
    origin_y: usize,
};

pub const Host = struct {
    context: *anyopaque,
    allocator: std.mem.Allocator,
    window: *ui.Window,
    is_blocked: *const fn (*anyopaque) bool,
    theme_colors: *const fn (*anyopaque, foreground: *ui.Color, background: *ui.Color) void,
    active_word_view: *const fn (*anyopaque) ?WordView,
    select_word: *const fn (*anyopaque, Range) anyerror!void,
    append_chrome_targets: *const fn (*anyopaque, *std.ArrayList(*hints.HintNode), std.mem.Allocator) anyerror!void,
    restore_focus: *const fn (*anyopaque) void,
    focus_area: *const fn (*anyopaque, hints.Area) void,
    request_frame: *const fn (*anyopaque) void,
};

pub const Controller = struct {
    allocator: std.mem.Allocator,
    host: Host,
    overlay: ?hints.Overlay = null,

    pub fn deinit(self: *Controller) void {
        if (self.overlay) |*overlay| overlay.deinit();
        self.overlay = null;
    }

    pub fn isActive(self: *const Controller) bool {
        const overlay = &(self.overlay orelse return false);
        return overlay.active;
    }

    pub fn applyAction(self: *Controller, action: hints.Action, click: ?hints.HintClick) !void {
        switch (action) {
            .none => {},
            .area => |area| self.host.focus_area(self.host.context, area),
            .word => |word| try self.host.select_word(self.host.context, word),
            .click => |rect| {
                if (click) |callback| {
                    const x: usize = @intFromFloat(@max(rect.floatX() + rect.floatW() / 2, 0));
                    const y: usize = @intFromFloat(@max(rect.floatY() + rect.floatH() / 2, 0));
                    try callback.dispatch(callback.context, x, y);
                }
            },
            .dom => |target| {
                const x: usize = @intFromFloat(@max(target.rect.floatX() + target.rect.floatW() / 2, 0));
                const y: usize = @intFromFloat(@max(target.rect.floatY() + target.rect.floatH() / 2, 0));
                const doc = self.host.window.document();
                if (doc.elementFromPoint(x, y)) |node| {
                    if (node.isFocusable() and node.focus()) return;
                }
                if (click) |callback| try callback.dispatch(callback.context, x, y);
            },
        }
    }

    pub fn handleFocusHintsShortcut(self: *Controller, event: *const ui.KeyEvent) !bool {
        if (event.key != .f4 or event.mods.ctrl or event.mods.alt or event.mods.shift) return false;
        try self.startFocusHints();
        return true;
    }

    fn beginOverlay(self: *Controller) !*hints.Overlay {
        if (self.overlay == null) self.overlay = hints.Overlay.init(self.allocator);
        var overlay = &self.overlay.?;
        var foreground: ui.Color = undefined;
        var background: ui.Color = undefined;
        self.host.theme_colors(self.host.context, &foreground, &background);
        const document = self.host.window.document();
        try overlay.start(document, document.cols, document.rows, foreground, background);
        overlay.setCloseListener(self, restoreHintFocus);
        errdefer overlay.close();
        try overlay.root.?.addEventListener(.{ .context = self, .wheel = onWheel });
        overlay.min_label_len = 2;
        return overlay;
    }

    pub fn startWordHints(self: *Controller) !void {
        if (self.host.is_blocked(self.host.context)) return;
        const active = self.host.active_word_view(self.host.context) orelse return;
        var overlay = try self.beginOverlay();
        errdefer overlay.close();
        const nodes = try hints.buildWordHintTargets(
            overlay.allocator(),
            active.view,
            active.origin_x,
            active.origin_y,
        );
        if (nodes.len == 0) {
            overlay.close();
            return;
        }
        try overlay.show(nodes);
        self.host.request_frame(self.host.context);
    }

    pub fn startFocusHints(self: *Controller) !void {
        if (self.host.is_blocked(self.host.context)) return;
        var overlay = try self.beginOverlay();
        errdefer overlay.close();
        const document = self.host.window.document();
        const viewport = ui.Rect.fromFloats(0, 0, @floatFromInt(document.cols), @floatFromInt(document.rows));
        const flat = try hints.buildFlatTargets(overlay.allocator(), document, viewport);
        var targets: std.ArrayList(*hints.HintNode) = .empty;
        defer targets.deinit(overlay.allocator());
        try targets.appendSlice(overlay.allocator(), flat);
        try self.host.append_chrome_targets(self.host.context, &targets, overlay.allocator());
        if (targets.items.len == 0) {
            overlay.close();
            return;
        }
        try overlay.show(try targets.toOwnedSlice(overlay.allocator()));
        self.host.request_frame(self.host.context);
    }

    /// Returns the overlay to the part that owned focus before hints opened.
    fn restoreHintFocus(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.host.restore_focus(self.host.context);
        self.host.request_frame(self.host.context);
    }

    fn onWheel(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *Controller = @ptrCast(@alignCast(context.?));
        event.preventDefault();
        event.stopPropagation();
        self.cancel();
    }

    pub fn cancel(self: *Controller) void {
        if (self.overlay) |*overlay| {
            if (overlay.active) {
                overlay.close();
                self.host.request_frame(self.host.context);
            }
        }
    }

    pub fn takeAction(self: *Controller) ?hints.Action {
        const overlay = &(self.overlay orelse return null);
        return overlay.takeAction();
    }
};
