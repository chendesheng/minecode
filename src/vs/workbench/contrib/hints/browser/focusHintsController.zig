// Minecode focus hints combine controls and mounted editor words in one
// workbench action. Helix selection extension stays local to its editor.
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
    pane: *Group,
    view: *IEditorView,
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
    word_mode: enum { jump, select, extend } = .jump,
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

    fn appendView(self: *const Controller, views: *std.ArrayList(WordView), pane: *Group, view: *IEditorView) !void {
        if (!view.isMounted() or view.surfaceContext().surface != self.window or !view.editor.hasModel()) return;
        try views.append(self.allocator, .{ .pane = pane, .view = view });
    }

    fn visibleViews(self: *const Controller) !std.ArrayList(WordView) {
        var views: std.ArrayList(WordView) = .empty;
        errdefer views.deinit(self.allocator);
        for (self.editors.group_views.items) |pane| {
            if (!pane.visible or pane.rect.isEmpty()) continue;
            const tab = pane.activeTab() orelse continue;
            if (tab.multi_diff) |multi| {
                for (multi.widget.impl.manager.items) |item| if (item.binding()) |binding| if (binding.editor) |widget| {
                    try self.appendView(&views, pane, widget.original_view);
                    try self.appendView(&views, pane, widget.modified_view);
                };
            } else if (tab.diff) |diff| {
                try self.appendView(&views, pane, diff.widget.original_view);
                try self.appendView(&views, pane, diff.widget.modified_view);
            } else if (tab.codeEditorControl() != null) {
                try self.appendView(&views, pane, tab.view);
            }
        }
        return views;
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
                var views = try self.visibleViews();
                defer views.deinit(self.allocator);
                for (views.items) |target| {
                    if (target.view != word.view) continue;
                    const editor = target.view.editor;
                    if (editor.model.getVersionId() != word.version) return;
                    self.editors.service.activateGroup(target.pane.group);
                    self.layout_service.focusPart(.editor);
                    target.view.focusEditor();
                    switch (self.word_mode) {
                        .jump => try editor.setCursorPosition(word.range.getStartPosition()),
                        .select => try word_hints.selectWord(editor, word.range),
                        .extend => try word_hints.extendToWord(editor, word.range),
                    }
                    return;
                }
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

    pub fn focusHintsAction(self: *Controller) actions.Action2 {
        const id = "minecode.action.focusHints";
        return .{
            .command = .{ .id = id, .title = "Show Focus Hints" },
            .f1 = true,
            .keybindings = &.{.{
                .id = id,
                .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib),
                .bindings = .{ .primary = @backingInt(keys.KeyCode.F4) },
            }},
            .context = self,
            .run_fn = showFocusHints,
            .run_with_argument_fn = showFocusHintsWithArgument,
        };
    }

    fn showFocusHints(context: *anyopaque, _: ServicesAccessor) !void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.word_mode = .jump;
        try self.startFocusHints();
    }

    fn wordModeFromArgument(argument: @import("../../../../platform/commands/common/commands.zig").CommandArgument) ?[]const u8 {
        if (argument.jsonArguments()) |values| {
            if (values.len > 0 and values[0] == .string) return values[0].string;
        }
        if (argument.as(std.json.Value)) |value| {
            if (value.* == .string) return value.string;
        }
        return null;
    }

    fn showFocusHintsWithArgument(context: *anyopaque, _: ServicesAccessor, argument: @import("../../../../platform/commands/common/commands.zig").CommandArgument) !void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (wordModeFromArgument(argument)) |mode| {
            if (std.mem.eql(u8, mode, "extend")) return self.startExtendWordHints();
            self.word_mode = if (std.mem.eql(u8, mode, "select")) .select else .jump;
        } else {
            self.word_mode = .jump;
        }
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

    pub fn startExtendWordHints(self: *Controller) !void {
        if (self.isBlocked()) return;
        const pane = self.editors.activeView() orelse return;
        const tab = pane.activeTab() orelse return;
        if (tab.codeEditorControl() == null or !tab.view.isMounted()) return;
        self.word_mode = .extend;
        var overlay = try self.beginOverlay();
        errdefer overlay.close();
        const nodes = try hints.buildWordHintTargets(overlay.allocator(), tab.view);
        if (nodes.len == 0) return overlay.close();
        try overlay.show(nodes);
        self.window.requestPresentation();
    }

    fn startFocusHints(self: *Controller) !void {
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
        var views = try self.visibleViews();
        defer views.deinit(self.allocator);
        for (views.items) |target| {
            const words = try hints.buildWordHintTargets(overlay.allocator(), target.view);
            try targets.appendSlice(overlay.allocator(), words);
        }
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
