// Minecode-only F4 and word hints. The controller binds to the active
// editor group and workbench layout. The terminal supplies the input queue
// and reports failures from dispatched actions.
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

const Group = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*@import("../../../browser/parts/editor/editorPane.zig").Tab);
const EditorPart = @import("../../../browser/parts/editor/editorPart.zig").EditorPart(Group);
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;

const WordView = struct {
    view: *IEditorView,
    origin_x: usize,
    origin_y: usize,
};

pub const Controller = struct {
    allocator: std.mem.Allocator,
    error_context: *anyopaque,
    window: *ui.Window,
    dialogs: *const @import("../../../../platform/dialogs/common/dialogs.zig").IDialogService,
    quick_access: *const @import("../../quickaccess/browser/quickAccess.zig").QuickAccessService,
    accessible_view: *const @import("../../accessibility/browser/accessibleView.zig").AccessibleViewService,
    theme: *const ?*ThemeColors,
    editors: *EditorPart,
    chrome: hints.Chrome,
    layout_service: *const layout.IWorkbenchLayoutService,
    events: *ui.WindowQueue,
    report_error: *const fn (*anyopaque, anyerror) void,
    overlay: ?hints.Overlay = null,
    return_part: layout.Parts = .editor,
    extend_word: bool = false,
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

    fn isBlocked(self: *const Controller) bool {
        return self.dialogs.hasDialog() or self.quick_access.isOpen() or self.accessible_view.visible();
    }

    fn activeWordView(self: *const Controller) ?WordView {
        const pane = self.editors.activeView() orelse return null;
        const tab = pane.activeTab() orelse return null;
        return .{
            .view = tab.view,
            .origin_x = pane.rect.x.snap(),
            .origin_y = pane.rect.y.snap() + pane.chromeHeight(),
        };
    }

    fn focusedPart(self: *const Controller) layout.Parts {
        for ([_]layout.Parts{ .activitybar, .sidebar, .panel, .statusbar }) |part| {
            if (self.layout_service.hasFocus(part)) return part;
        }
        return .editor;
    }

    fn applyAction(self: *Controller, action: hints.Action) !void {
        switch (action) {
            .none => {},
            .area => |area| self.layout_service.focusPart(switch (area) {
                .activitybar => .activitybar,
                .sidebar => .sidebar,
                .editor => .editor,
                .panel => .panel,
                .statusbar => .statusbar,
            }),
            .word => |word| {
                const active = self.activeWordView() orelse return;
                self.layout_service.focusPart(.editor);
                if (self.extend_word) try word_hints.extendToWord(active.view.editor, word) else try word_hints.selectWord(active.view.editor, word);
            },
            .click => |rect| try self.activate(rect, false),
            .dom => |target| try self.activate(target.rect, true),
        }
    }

    fn activate(self: *Controller, rect: ui.Rect, focus: bool) !void {
        const x: usize = @intFromFloat(@max(rect.floatX() + rect.floatW() / 2, 0));
        const y: usize = @intFromFloat(@max(rect.floatY() + rect.floatH() / 2, 0));
        if (focus) {
            if (self.window.document().elementFromPoint(x, y)) |node| {
                if (node.isFocusable() and node.focus()) return;
            }
        }
        inline for (.{ .down, .up }) |kind| {
            var event = ui.MouseEvent{ .kind = kind, .x = x, .y = y, .button = .left };
            _ = try self.events.dispatchPointerInput(self.window, &event);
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
            if (self.events.window_events) |*events| {
                self.resize_listener = try events.listenDisposable(self, onWindowEvent);
            }
        }
        if (self.overlay == null) self.overlay = hints.Overlay.init(self.allocator);
        var overlay = &self.overlay.?;
        var foreground = ui.Color{ .r = 0, .g = 0, .b = 0 };
        var background = ui.Color{ .r = 245, .g = 197, .b = 66 };
        if (self.theme.*) |theme| {
            foreground = theme.colorOr("badge.foreground", foreground);
            background = theme.colorOr("badge.background", background);
        }
        const document = self.window.document();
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
        try self.startWordHintsWithSelection(false);
    }

    pub fn startWordHintsWithSelection(self: *Controller, extend_word: bool) !void {
        self.extend_word = extend_word;
        if (self.isBlocked()) return;
        const active = self.activeWordView() orelse return;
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
        self.window.requestPresentation();
    }

    pub fn startFocusHints(self: *Controller) !void {
        if (self.isBlocked()) return;
        var overlay = try self.beginOverlay();
        errdefer overlay.close();
        const document = self.window.document();
        const viewport = ui.Rect.fromFloats(0, 0, @floatFromInt(document.cols), @floatFromInt(document.rows));
        const flat = try hints.buildFlatTargets(overlay.allocator(), document, viewport);
        var targets: std.ArrayList(*hints.HintNode) = .empty;
        defer targets.deinit(overlay.allocator());
        try targets.appendSlice(overlay.allocator(), flat);
        try self.chrome.appendTargets(&targets, overlay.allocator(), viewport);
        if (targets.items.len == 0) {
            overlay.close();
            return;
        }
        try overlay.show(try targets.toOwnedSlice(overlay.allocator()));
        self.window.requestPresentation();
    }

    /// Returns the overlay to the part that owned focus before hints opened.
    fn restoreHintFocus(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        // The overlay commits before it closes. Detach the action before
        // restoring focus, which can itself cause nested input or disposal.
        const action = self.overlay.?.takeAction();
        self.layout_service.focusPart(self.return_part);
        if (action) |selected| self.applyAction(selected) catch |err| self.report_error(self.error_context, err);
        self.window.requestPresentation();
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
