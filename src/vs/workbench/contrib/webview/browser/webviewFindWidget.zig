// Port of `src/vs/workbench/contrib/webview/browser/webviewFindWidget.ts`.
//
// Terminal adaptation. Webview find is composed from the ported
// SimpleFindWidget (shared terminal InputBox + one-row action bar). The
// browser widget binds `webviewFindWidgetFocused` to a scoped context key
// service; the terminal widget reports visibility/focus changes through its
// Events callback so the active preview host can project the context keys.
// The composition state check is inert because terminal input decoding commits
// text after composition; the field remains for API fidelity.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const simple = @import("../../codeEditor/browser/find/simpleFindWidget.zig");
const SimpleFindWidget = simple.SimpleFindWidget;
const Theme = simple.Theme;

pub const WebviewFindDelegate = struct {
    context: *anyopaque,
    check_ime_completion_state: bool = false,
    find: *const fn (*anyopaque, value: []const u8, previous: bool) void,
    update_find: *const fn (*anyopaque, value: []const u8) void,
    stop_find: *const fn (*anyopaque, keep_selection: bool) void,
    focus: *const fn (*anyopaque) void,
};

pub const Events = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
};

pub const WebviewFindWidget = struct {
    allocator: Allocator,
    delegate: WebviewFindDelegate,
    events: Events,
    base: *SimpleFindWidget,

    pub fn init(allocator: Allocator, delegate: WebviewFindDelegate, events: Events, theme: Theme) !*WebviewFindWidget {
        const self = try allocator.create(WebviewFindWidget);
        errdefer allocator.destroy(self);
        const base = try SimpleFindWidget.init(allocator, .{
            .show_common_find_toggles = false,
            .check_ime_completion_state = delegate.check_ime_completion_state,
            .show_result_count = false,
            .enable_sash = true,
        }, .{
            .context = self,
            .on_input_changed = onInputChanged,
            .on_find = onFind,
            .on_close = onClose,
            .on_state_changed = onStateChanged,
        }, theme);
        errdefer base.deinit();
        self.* = .{
            .allocator = allocator,
            .delegate = delegate,
            .events = events,
            .base = base,
        };
        return self;
    }

    pub fn deinit(self: *WebviewFindWidget) void {
        self.base.deinit();
        self.allocator.destroy(self);
    }

    pub fn mount(self: *WebviewFindWidget, parent: *ui.Node) !void {
        try self.base.mount(parent);
    }

    pub fn layout(self: *WebviewFindWidget, width: usize) void {
        self.base.layout(width);
    }

    pub fn setTheme(self: *WebviewFindWidget, theme: Theme) void {
        self.base.setTheme(theme);
    }

    pub fn reveal(self: *WebviewFindWidget, initial_input: ?[]const u8, animated: bool) void {
        self.base.reveal(initial_input, animated);
        self.notifyChanged();
    }

    pub fn show(self: *WebviewFindWidget, initial_input: ?[]const u8) void {
        self.base.show(initial_input);
        self.notifyChanged();
    }

    pub fn hide(self: *WebviewFindWidget, animated: bool) void {
        self.base.hide(animated);
        self.delegate.stop_find(self.delegate.context, true);
        self.delegate.focus(self.delegate.context);
        self.notifyChanged();
    }

    /// Hides the widget when its editor stops being active without moving
    /// focus back into the hidden preview.
    pub fn suspendFind(self: *WebviewFindWidget, animated: bool) void {
        self.base.hide(animated);
        self.delegate.stop_find(self.delegate.context, true);
        self.notifyChanged();
    }

    pub fn find(self: *WebviewFindWidget, previous: bool) void {
        const value = self.base.inputValue();
        if (value.len > 0) self.delegate.find(self.delegate.context, value, previous);
    }

    pub fn focusFindBox(self: *WebviewFindWidget) void {
        self.base.focusFindBox();
    }

    pub fn setHasFindResult(self: *WebviewFindWidget, has_result: bool) void {
        self.base.setHasFindResult(has_result);
        self.notifyChanged();
    }

    /// Updates button enablement after a layout-driven re-search without
    /// moving focus to the find input (the browser does not emit a new
    /// did-find focus event for a layout change).
    pub fn refreshHasFindResult(self: *WebviewFindWidget, has_result: bool) void {
        self.base.updateButtons(has_result) catch {};
        self.notifyChanged();
    }

    pub fn onDidStopFind(self: *WebviewFindWidget) void {
        self.base.updateButtons(false) catch {};
    }

    pub fn isVisible(self: *const WebviewFindWidget) bool {
        return self.base.isVisible();
    }

    pub fn isFocused(self: *const WebviewFindWidget) bool {
        return self.base.isFocused();
    }

    pub fn rootNode(self: *const WebviewFindWidget) ?*ui.Node {
        return self.base.rootNode();
    }

    pub fn focusInputNode(self: *const WebviewFindWidget) ?*ui.Node {
        return self.base.focusInputNode();
    }

    pub fn inputValue(self: *const WebviewFindWidget) []const u8 {
        return self.base.inputValue();
    }

    fn notifyChanged(self: *WebviewFindWidget) void {
        self.events.changed(self.events.context);
    }

    fn onInputChanged(context: ?*anyopaque, value: []const u8) bool {
        const self: *WebviewFindWidget = @ptrCast(@alignCast(context orelse return false));
        if (value.len > 0) {
            self.delegate.update_find(self.delegate.context, value);
        } else {
            self.delegate.stop_find(self.delegate.context, false);
        }
        return false;
    }

    fn onFind(context: ?*anyopaque, previous: bool) void {
        const self: *WebviewFindWidget = @ptrCast(@alignCast(context orelse return));
        const value = self.base.inputValue();
        if (value.len > 0) self.delegate.find(self.delegate.context, value, previous);
    }

    fn onClose(context: ?*anyopaque) void {
        const self: *WebviewFindWidget = @ptrCast(@alignCast(context orelse return));
        self.hide(true);
    }

    fn onStateChanged(context: ?*anyopaque) void {
        const self: *WebviewFindWidget = @ptrCast(@alignCast(context orelse return));
        self.notifyChanged();
    }
};
