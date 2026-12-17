// Window-level lifecycle for the Minecode focus-hints contribution. The
// overlay, its word/F4 entry points, action dispatch and cancellation live
// with the hints owner; TerminalWorkbench supplies only the narrow host
// operations for focus, editor words and chrome hit targets.
const std = @import("std");
const ui = @import("ui");
const hints = @import("focusHints.zig");
const layout = @import("../../../services/layout/browser/layoutService.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const keys = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const word_hints = @import("../../../../editor/contrib/hints/browser/wordHints.zig");
const IEditorView = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").IEditorView;

pub const WordView = struct {
    view: *IEditorView,
    origin_x: usize,
    origin_y: usize,
};

pub const Host = struct {
    context: *anyopaque,
    window: *ui.Window,
    is_blocked: *const fn (*anyopaque) bool,
    theme_colors: *const fn (*anyopaque, foreground: *ui.Color, background: *ui.Color) void,
    active_word_view: *const fn (*anyopaque) ?WordView,
    append_chrome_targets: *const fn (*anyopaque, *std.ArrayList(*hints.HintNode), std.mem.Allocator) anyerror!void,
    layout_service: *const layout.IWorkbenchLayoutService,
    events: *ui.WindowQueue,
    report_error: *const fn (*anyopaque, anyerror) void,
};

pub const Controller = struct {
    allocator: std.mem.Allocator,
    host: Host,
    overlay: ?hints.Overlay = null,
    return_part: layout.Parts = .editor,
    resize_listener: ?ui.window_queue.WindowEventSubscription = null,

    pub fn deinit(self: *Controller) void {
        if (self.resize_listener) |listener| listener.dispose();
        self.resize_listener = null;
        if (self.overlay) |*overlay| overlay.deinit();
        self.overlay = null;
    }

    pub fn isActive(self: *const Controller) bool {
        const overlay = &(self.overlay orelse return false);
        return overlay.active;
    }

    fn focusedPart(self: *const Controller) layout.Parts {
        for ([_]layout.Parts{ .activitybar, .sidebar, .panel, .statusbar }) |part| {
            if (self.host.layout_service.hasFocus(part)) return part;
        }
        return .editor;
    }

    fn applyAction(self: *Controller, action: hints.Action) !void {
        switch (action) {
            .none => {},
            .area => |area| self.host.layout_service.focusPart(switch (area) {
                .activitybar => .activitybar,
                .sidebar => .sidebar,
                .editor => .editor,
                .panel => .panel,
                .statusbar => .statusbar,
            }),
            .word => |word| {
                const active = self.host.active_word_view(self.host.context) orelse return;
                self.host.layout_service.focusPart(.editor);
                try word_hints.selectWord(active.view.editor, word);
            },
            .click => |rect| try self.activate(rect, false),
            .dom => |target| try self.activate(target.rect, true),
        }
    }

    fn activate(self: *Controller, rect: ui.Rect, focus: bool) !void {
        const x: usize = @intFromFloat(@max(rect.floatX() + rect.floatW() / 2, 0));
        const y: usize = @intFromFloat(@max(rect.floatY() + rect.floatH() / 2, 0));
        if (focus) {
            if (self.host.window.document().elementFromPoint(x, y)) |node| {
                if (node.isFocusable() and node.focus()) return;
            }
        }
        inline for (.{ .down, .up }) |kind| {
            var event = ui.MouseEvent{ .kind = kind, .x = x, .y = y, .button = .left };
            _ = try self.host.events.dispatchPointerInput(self.host.window, &event);
        }
    }

    // Minecode-only shortcut. Keep the command out of the palette.
    pub fn focusHintsAction(self: *Controller) actions.Action2 {
        const id = "minecode.action.focusHints";
        return .{
            .command = .{ .id = id, .title = "Show Focus Hints" },
            .keybindings = &.{.{
                .id = id,
                .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib),
                .bindings = .{ .primary = @backingInt(keys.KeyCode.F4) },
            }},
            .context = self,
            .run_fn = showFocusHints,
        };
    }

    fn showFocusHints(context: *anyopaque, _: ServicesAccessor) !void {
        const self: *Controller = @ptrCast(@alignCast(context));
        try self.startFocusHints();
    }

    fn onWindowEvent(event: ui.window_queue.WindowEvent, self: *Controller) !void {
        if (event == .resize) self.cancel();
    }

    fn beginOverlay(self: *Controller) !*hints.Overlay {
        if (self.resize_listener == null) {
            if (self.host.events.window_events) |*events| {
                self.resize_listener = try events.listenDisposable(self, onWindowEvent);
            }
        }
        if (self.overlay == null) self.overlay = hints.Overlay.init(self.allocator);
        var overlay = &self.overlay.?;
        var foreground: ui.Color = undefined;
        var background: ui.Color = undefined;
        self.host.theme_colors(self.host.context, &foreground, &background);
        const document = self.host.window.document();
        // The Activity Bar owns DOM focus independently of the active pane.
        // Remember it before start takes focus and close blurs the overlay.
        if (!overlay.active) self.return_part = self.focusedPart();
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
        self.host.window.requestPresentation();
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
        self.host.window.requestPresentation();
    }

    /// Returns the overlay to the part that owned focus before hints opened.
    fn restoreHintFocus(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        // The overlay commits before it closes. Detach the action before
        // restoring focus, which can itself cause nested input or disposal.
        const action = self.overlay.?.takeAction();
        self.host.layout_service.focusPart(self.return_part);
        if (action) |selected| self.applyAction(selected) catch |err| self.host.report_error(self.host.context, err);
        self.host.window.requestPresentation();
    }

    fn onWheel(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *Controller = @ptrCast(@alignCast(context.?));
        event.preventDefault();
        event.stopPropagation();
        self.cancel();
    }

    pub fn cancel(self: *Controller) void {
        if (self.overlay) |*overlay| {
            if (overlay.active) overlay.close();
        }
    }
};
