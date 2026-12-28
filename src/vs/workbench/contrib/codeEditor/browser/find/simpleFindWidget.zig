// Port of `src/vs/workbench/contrib/codeEditor/browser/find/simpleFindWidget.ts`.
//
// Terminal adaptation. The browser widget is a DOM overlay with a themed
// FindInput, a previous/next/close action bar, a result count and a Sash.
// Here the same overlay is built from `ui` nodes: the shared terminal
// InputBox, three one-cell controls (up/down/close glyphs; the terminal has no
// focusable Codicon buttons) and the same draggable left sash. Theme colors are
// resolved by the host (InputBox + inline styles) and hiding/showing is
// immediate because the terminal has no CSS transitions.
//
// The browser `FindInput`'s common toggles (`Aa`, `ab`, `.*`), history and IME
// composition state are not rendered: `WebviewFindWidget` is the only
// consumer and instantiates it with `showCommonFindToggles = false` and
// `showResultCount = false`. The callback shape is kept so a future consumer
// can enable result counts without changing the widget lifecycle.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const css = @import("simpleFindWidget_css.zig");
const theme_colors_mod = @import("../../../../browser/themeColors.zig");

pub const Options = struct {
    show_common_find_toggles: bool = false,
    check_ime_completion_state: bool = false,
    show_result_count: bool = false,
    matches_limit: usize = std.math.maxInt(usize),
    initial_width: usize = 0,
    enable_sash: bool = false,
};

pub const ResultCount = struct {
    result_index: usize = 0,
    result_count: usize = 0,
};

pub const Theme = struct {
    background: ui.Color = .{ .r = 45, .g = 45, .b = 55 },
    foreground: ui.Color = .{ .r = 230, .g = 230, .b = 230 },
    dim_foreground: ui.Color = .{ .r = 140, .g = 140, .b = 150 },
    hover_background: ui.Color = .{ .r = 72, .g = 72, .b = 92 },
    border: ui.Color = .{ .r = 69, .g = 69, .b = 69 },
    sash_hover_border: ?ui.Color = null,
    input_background: ui.Color = .{ .r = 30, .g = 30, .b = 35 },
    input_foreground: ui.Color = .{ .r = 230, .g = 230, .b = 230 },
    placeholder: ui.Color = .{ .r = 140, .g = 140, .b = 150 },

    pub fn dark() Theme {
        return .{};
    }

    pub fn resolve(palette: ?*const theme_colors_mod.ThemeColors) Theme {
        const colors = palette orelse return dark();
        const fallback: Theme = .{};
        return .{
            .background = colors.colorOr("editorWidget.background", fallback.background),
            .foreground = colors.colorOr("editorWidget.foreground", fallback.foreground),
            .dim_foreground = colors.colorOr("input.placeholderForeground", fallback.dim_foreground),
            .hover_background = colors.colorOr("toolbar.hoverBackground", fallback.hover_background),
            .border = colors.colorOr("widget.border", colors.colorOr("editorWidget.border", fallback.border)),
            .sash_hover_border = colors.colorOptional("sash.hoverBorder") orelse colors.colorOptional("focusBorder"),
            .input_background = colors.colorOr("input.background", fallback.input_background),
            .input_foreground = colors.colorOr("input.foreground", fallback.input_foreground),
            .placeholder = colors.colorOr("input.placeholderForeground", fallback.placeholder),
        };
    }
};

pub const Callbacks = struct {
    context: *anyopaque,
    /// WebviewFindWidget's `_onInputChanged`: called for each text change and
    /// returns whether the widget should show an active match button state.
    on_input_changed: *const fn (*anyopaque, []const u8) bool,
    /// Previous/next button or Enter/Shift+Enter.
    on_find: *const fn (*anyopaque, bool) void,
    /// Close button or Escape; the owner hides the widget (and for webviews
    /// stops find and returns focus to the page).
    on_close: *const fn (*anyopaque) void,
    on_visible_changed: ?*const fn (*anyopaque, bool) void = null,
    on_focus_changed: ?*const fn (*anyopaque, bool) void = null,
    on_state_changed: ?*const fn (*anyopaque) void = null,
    get_result_count: ?*const fn (*anyopaque) ?ResultCount = null,
};

const Control = enum { previous, next, close };
const control_count = 3;
const default_preferred_width: usize = 38;
const min_bar_width: usize = 16;

pub const SimpleFindWidget = struct {
    allocator: Allocator,
    options: Options,
    callbacks: Callbacks,
    theme: Theme = Theme.dark(),
    input: ui.InputBox,
    visible: bool = false,
    found_match: bool = false,
    focused: bool = false,
    available_width: usize = 0,
    preferred_width: usize = default_preferred_width,
    bar_width: usize = 0,
    input_width: usize = 1,
    window_root: ?*ui.Node = null,
    inner: ?*ui.Node = null,
    input_holder: ?*ui.Node = null,
    button_nodes: [control_count]?*ui.Node = @splat(null),
    button_text_nodes: [control_count]?*ui.Node = @splat(null),
    sash: ?*ui.Node = null,
    hover_control: ?Control = null,
    document_root: ?*ui.Node = null,
    resizing: bool = false,
    resize_start_x: usize = 0,
    resize_start_width: usize = 0,
    suppress_input_callback: bool = false,

    pub fn init(allocator: Allocator, options: Options, callbacks: Callbacks, theme: Theme) !*SimpleFindWidget {
        const self = try allocator.create(SimpleFindWidget);
        errdefer allocator.destroy(self);
        const preferred = if (options.initial_width > 0) @max(options.initial_width, default_preferred_width) else default_preferred_width;
        self.* = .{
            .allocator = allocator,
            .options = options,
            .callbacks = callbacks,
            .theme = theme,
            .input = ui.InputBox.init(allocator),
            .preferred_width = preferred,
        };
        self.initInput();
        return self;
    }

    pub fn deinit(self: *SimpleFindWidget) void {
        if (self.window_root) |root| {
            if (self.document_root) |doc_root| {
                _ = doc_root.removeEventListener(self.documentListener());
                self.document_root = null;
            }
            if (root.parent != null) root.remove();
            self.window_root = null;
        }
        self.inner = null;
        self.input_holder = null;
        self.button_nodes = @splat(null);
        self.button_text_nodes = @splat(null);
        self.sash = null;
        self.input.deinit();
        self.allocator.destroy(self);
    }

    fn initInput(self: *SimpleFindWidget) void {
        self.input.placeholder = "Find";
        self.input.placeholder_when_focused = true;
        self.input.borderless = true;
        self.input.color = self.theme.input_foreground;
        self.input.placeholder_color = self.theme.placeholder;
        self.input.background = self.theme.input_background;
        self.input.callback_context = self;
        self.input.on_change = onInputChanged;
    }

    fn applyInputTheme(self: *SimpleFindWidget) void {
        self.input.color = self.theme.input_foreground;
        self.input.placeholder_color = self.theme.placeholder;
        self.input.background = self.theme.input_background;
        self.input.selection_background = null;
        self.input.selection_foreground = null;
    }

    pub fn setTheme(self: *SimpleFindWidget, theme: Theme) void {
        self.theme = theme;
        self.applyInputTheme();
        self.applyChromeStyles() catch {};
        self.renderInput() catch {};
        self.notifyState();
    }

    pub fn isVisible(self: *const SimpleFindWidget) bool {
        return self.visible;
    }

    pub fn isFocused(self: *const SimpleFindWidget) bool {
        return self.focused;
    }

    pub fn inputValue(self: *const SimpleFindWidget) []const u8 {
        return self.input.getValue();
    }

    pub fn rootNode(self: *const SimpleFindWidget) ?*ui.Node {
        return self.window_root;
    }

    pub fn focusInputNode(self: *const SimpleFindWidget) ?*ui.Node {
        return self.input.currentNode();
    }

    fn registerSheet(self: *SimpleFindWidget, doc: *ui.Document) !void {
        _ = self;
        // Dense class tables pad gaps with empty declarations, so a lookup is
        // not an existence check. Re-registering the range is idempotent and
        // keeps the widget working when another sheet reserves a higher block.
        _ = try doc.registerSheet(css.sheet);
    }

    fn documentListener(self: *const SimpleFindWidget) ui.Listener {
        return .{
            .context = @constCast(self),
            .capture = true,
            .mouse_move = onDocumentMouseMove,
            .mouse_up = onDocumentMouseUp,
        };
    }

    /// Creates or re-attaches the overlay under the webview body. The preview
    /// keeps this node outside its rebuilt content root.
    pub fn mount(self: *SimpleFindWidget, parent: *ui.Node) !void {
        const doc = parent.ownerDocument();
        try self.registerSheet(doc);
        if (self.window_root) |root| {
            if (root.parent != parent) _ = try parent.appendChild(root);
            try self.applyChromeStyles();
            return;
        }
        const root = try doc.createElement(.div);
        try root.setClasses(&.{css.Class.wrapper});
        try root.addEventListener(.{
            .context = self,
            .capture = true,
            .key_down = onKeyCapture,
            .focus_in = onFocusIn,
            .focus_out = onFocusOut,
        });
        self.window_root = root;
        const inner = try doc.createElement(.div);
        try inner.setClasses(&.{css.Class.inner});
        try inner.addEventListener(.{
            .context = self,
            .mouse_down = stopMouseAtBar,
            .mouse_move = stopMouseAtBar,
            .mouse_up = stopMouseAtBar,
            .click = stopMouseAtBar,
            .wheel = stopMouseAtBar,
        });
        self.inner = inner;
        _ = try root.appendChild(inner);

        const holder = try doc.createElement(.div);
        try holder.setClasses(&.{css.Class.input_holder});
        self.input_holder = holder;
        _ = try inner.appendChild(holder);
        const input_node = try self.input.build(doc, self.input_width);
        _ = try holder.appendChild(input_node);

        try self.buildButton(doc, inner, .previous, "\u{2191}");
        try self.buildButton(doc, inner, .next, "\u{2193}");
        try self.buildButton(doc, inner, .close, "\u{00D7}");

        if (self.options.enable_sash) {
            const sash = try doc.createElement(.div);
            try sash.setAttribute("data-hint-ignore-self", "");
            try sash.setClasses(&.{css.Class.sash});
            try sash.addEventListener(.{ .context = self, .mouse_down = onSashDown });
            self.sash = sash;
            _ = try inner.appendChild(sash);
        }
        if (doc.root) |doc_root| {
            self.document_root = doc_root;
            try doc_root.addEventListener(self.documentListener());
        }
        _ = try parent.appendChild(root);
        try self.applyChromeStyles();
        try self.updateButtons(self.found_match);
        try self.renderInput();
    }

    fn buildButton(self: *SimpleFindWidget, doc: *ui.Document, parent: *ui.Node, control: Control, glyph: []const u8) !void {
        const node = try doc.createElement(.div);
        try node.setClasses(&.{css.Class.button});
        _ = try parent.appendChild(node);
        const text = try doc.createText(glyph);
        _ = try node.appendChild(text);
        self.button_nodes[@backingInt(control)] = node;
        self.button_text_nodes[@backingInt(control)] = text;
        try node.addEventListener(.{
            .context = self,
            .mouse_down = onControlMouseDown,
            .mouse_up = onControlMouseUp,
        });
        try self.styleButton(control);
    }

    fn controlFor(self: *const SimpleFindWidget, target: ?*ui.Node) ?Control {
        var current = target;
        while (current) |node| : (current = node.parent) {
            for (self.button_nodes, 0..) |maybe, index| {
                const button = maybe orelse continue;
                if (button == node) return @fromBackingInt(@intCast(@as(u2, @intCast(index))));
            }
        }
        return null;
    }

    fn controlEnabled(self: *const SimpleFindWidget, control: Control) bool {
        return switch (control) {
            .previous, .next => self.visible and self.found_match and self.inputValue().len > 0,
            .close => true,
        };
    }

    fn styleButton(self: *SimpleFindWidget, control: Control) !void {
        const index = @backingInt(control);
        const node = self.button_nodes[index] orelse return;
        const text = self.button_text_nodes[index] orelse return;
        const enabled = self.controlEnabled(control);
        const hovered = enabled and self.hover_control != null and self.hover_control.? == control;
        if (enabled) {
            try node.setClasses(&.{css.Class.button});
        } else {
            try node.setClasses(&.{ css.Class.button, css.Class.disabled });
        }
        try text.setStyle(.{
            .color = if (!enabled) self.theme.dim_foreground else if (hovered) self.theme.foreground else self.theme.dim_foreground,
            .background = if (hovered) self.theme.hover_background else null,
        });
    }

    pub fn updateButtons(self: *SimpleFindWidget, found_match: bool) !void {
        self.found_match = found_match;
        try self.styleButton(.previous);
        try self.styleButton(.next);
        try self.styleButton(.close);
        if (self.hover_control) |control| {
            if (!self.controlEnabled(control)) self.hover_control = null;
        }
        self.notifyState();
    }

    fn applyChromeStyles(self: *SimpleFindWidget) !void {
        if (self.inner) |inner| {
            if (self.visible) {
                try inner.setClasses(&.{ css.Class.inner, css.Class.visible });
            } else {
                try inner.setClasses(&.{css.Class.inner});
            }
            try inner.setStyle(.{
                .width = .{ .cells = @floatFromInt(self.bar_width) },
                .margin = .{ .right = .{ .cells = 2 } },
                .background = self.theme.background,
                .color = self.theme.foreground,
            });
        }
        if (self.input_holder) |holder| {
            try holder.setStyle(.{ .background = self.theme.input_background });
        }
        for ([_]Control{ .previous, .next, .close }) |control| try self.styleButton(control);
        if (self.sash) |sash| {
            try sash.setStyle(.{
                .background = if (self.resizing) self.theme.sash_hover_border else null,
            });
        }
    }

    fn computeLayout(self: *SimpleFindWidget) void {
        const available = self.available_width;
        if (available == 0) {
            self.bar_width = self.preferred_width;
        } else {
            const max_width = @max(1, available -| 2);
            const min_width = @min(min_bar_width, max_width);
            self.bar_width = @min(max_width, @max(min_width, @min(self.preferred_width, max_width)));
        }
        self.input_width = @max(1, self.bar_width -| 5);
    }

    pub fn layout(self: *SimpleFindWidget, width: usize) void {
        self.available_width = width;
        self.computeLayout();
        self.applyChromeStyles() catch {};
        self.renderInput() catch {};
    }

    fn renderInput(self: *SimpleFindWidget) !void {
        if (self.input.currentNode() == null) return;
        try self.input.render(self.input_width);
    }

    pub fn reveal(self: *SimpleFindWidget, initial_input: ?[]const u8, animated: bool) void {
        _ = animated;
        if (initial_input) |value| {
            if (!self.visible) self.setInputValue(value) catch {};
        }
        if (self.visible) {
            self.input.selectAll();
            self.applyChromeStyles() catch {};
            self.renderInput() catch {};
            return;
        }
        self.visible = true;
        self.computeLayout();
        self.applyChromeStyles() catch {};
        self.updateButtons(self.found_match) catch {};
        self.notifyVisible(true);
        self.notifyState();
    }

    pub fn show(self: *SimpleFindWidget, initial_input: ?[]const u8) void {
        if (initial_input) |value| {
            if (!self.visible) self.setInputValue(value) catch {};
        }
        self.visible = true;
        self.computeLayout();
        self.applyChromeStyles() catch {};
        self.updateButtons(self.found_match) catch {};
        self.notifyVisible(true);
        self.notifyState();
    }

    /// Hides the DOM and updates button state. Owners with webview semantics
    /// call `delegate.stopFind` and `delegate.focus` around this method.
    pub fn hide(self: *SimpleFindWidget, animated: bool) void {
        _ = animated;
        if (!self.visible) return;
        self.visible = false;
        self.hover_control = null;
        self.resizing = false;
        if (self.window_root) |root| {
            const doc = root.ownerDocument();
            if (doc.focusedElement()) |active| {
                if (root.contains(active)) doc.blur();
            }
        }
        self.applyChromeStyles() catch {};
        self.updateButtons(self.found_match) catch {};
        self.notifyVisible(false);
        self.notifyState();
    }

    pub fn find(self: *SimpleFindWidget, previous: bool) void {
        if (self.inputValue().len > 0) self.callbacks.on_find(self.callbacks.context, previous);
    }

    pub fn setHasFindResult(self: *SimpleFindWidget, has_result: bool) void {
        self.updateButtons(has_result) catch {};
        if (self.visible) self.focusFindBox();
    }

    pub fn focusFindBox(self: *SimpleFindWidget) void {
        const node = self.input.currentNode() orelse return;
        if (!node.isFocusable()) return;
        if (node.focus()) {
            self.renderInput() catch {};
        }
    }

    fn setInputValue(self: *SimpleFindWidget, value: []const u8) !void {
        self.suppress_input_callback = true;
        defer self.suppress_input_callback = false;
        try self.input.setValue(value);
    }

    fn notifyVisible(self: *const SimpleFindWidget, visible: bool) void {
        if (self.callbacks.on_visible_changed) |callback| callback(self.callbacks.context, visible);
    }

    fn notifyFocus(self: *const SimpleFindWidget, focused: bool) void {
        if (self.callbacks.on_focus_changed) |callback| callback(self.callbacks.context, focused);
    }

    fn notifyState(self: *const SimpleFindWidget) void {
        if (self.callbacks.on_state_changed) |callback| callback(self.callbacks.context);
    }

    fn onInputChanged(context: ?*anyopaque, _: []const u8) void {
        const self: *SimpleFindWidget = @ptrCast(@alignCast(context orelse return));
        if (self.suppress_input_callback) return;
        const value = self.input.getValue();
        self.found_match = self.callbacks.on_input_changed(self.callbacks.context, value);
        self.updateButtons(self.found_match) catch {};
        self.focusFindBox();
        self.notifyState();
    }

    fn onKeyCapture(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *SimpleFindWidget = @ptrCast(@alignCast(context orelse return));
        switch (event.key) {
            .escape => {
                self.callbacks.on_close(self.callbacks.context);
                event.stopPropagation();
                event.preventDefault();
            },
            .enter => {
                if (event.mods.ctrl or event.mods.alt) return;
                self.find(event.mods.shift);
                event.stopPropagation();
                event.preventDefault();
            },
            else => {},
        }
    }

    fn onFocusIn(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *SimpleFindWidget = @ptrCast(@alignCast(context orelse return));
        if (self.focused) return;
        self.focused = true;
        self.notifyFocus(true);
        self.notifyState();
    }

    fn onFocusOut(context: ?*anyopaque, event: *ui.FocusEvent) void {
        const self: *SimpleFindWidget = @ptrCast(@alignCast(context orelse return));
        const root = self.window_root orelse return;
        if (event.related_target) |next| {
            if (root.contains(next)) return;
        }
        if (!self.focused) return;
        self.focused = false;
        self.notifyFocus(false);
        self.notifyState();
    }

    fn stopMouseAtBar(_: ?*anyopaque, event: *ui.MouseEvent) void {
        event.stopPropagation();
    }

    fn onDocumentMouseMove(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *SimpleFindWidget = @ptrCast(@alignCast(context orelse return));
        if (self.resizing) {
            const current_x: isize = @intCast(event.x);
            const start_x: isize = @intCast(self.resize_start_x);
            const delta = start_x - current_x;
            const max_width: isize = @intCast(@max(1, self.available_width -| 2));
            const min_width: isize = @intCast(@min(min_bar_width, @as(usize, @intCast(@max(1, max_width)))));
            const width: isize = @min(max_width, @max(min_width, @as(isize, @intCast(self.resize_start_width)) + delta));
            self.preferred_width = @intCast(width);
            self.computeLayout();
            self.applyChromeStyles() catch {};
            self.renderInput() catch {};
            self.notifyState();
            return;
        }
        const candidate = self.controlFor(event.target);
        const hovered: ?Control = if (candidate) |control| (if (self.controlEnabled(control)) control else null) else null;
        if (hovered == self.hover_control) return;
        self.hover_control = hovered;
        for ([_]Control{ .previous, .next, .close }) |control| self.styleButton(control) catch {};
        self.notifyState();
    }

    fn onDocumentMouseUp(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *SimpleFindWidget = @ptrCast(@alignCast(context orelse return));
        if (!self.resizing) return;
        self.resizing = false;
        self.applyChromeStyles() catch {};
        self.notifyState();
    }

    fn onSashDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *SimpleFindWidget = @ptrCast(@alignCast(context orelse return));
        if (event.button != .left) return;
        self.resizing = true;
        self.resize_start_x = event.x;
        self.resize_start_width = self.bar_width;
        event.preventDefault();
    }

    fn onControlMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *SimpleFindWidget = @ptrCast(@alignCast(context orelse return));
        if (event.button != .left) return;
        const control = self.controlFor(event.target) orelse return;
        if (!self.controlEnabled(control)) return;
        // Keep the find input's keyboard focus while clicking a control.
        event.preventDefault();
    }

    fn onControlMouseUp(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *SimpleFindWidget = @ptrCast(@alignCast(context orelse return));
        if (event.button != .left) return;
        const control = self.controlFor(event.target) orelse return;
        if (!self.controlEnabled(control)) return;
        switch (control) {
            .previous => self.callbacks.on_find(self.callbacks.context, true),
            .next => self.callbacks.on_find(self.callbacks.context, false),
            .close => self.callbacks.on_close(self.callbacks.context),
        }
    }
};
