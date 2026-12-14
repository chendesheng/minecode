// Port of `src/vs/editor/contrib/middleScroll/browser/middleScrollController.ts`.
// Terminal cells supply the movement threshold. Window deadlines replace animation frames.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const ui = @import("ui");
const browser = @import("../../../browser/editorBrowser.zig");
const OverlayWidget = @import("../../../browser/observableCodeEditor.zig").OverlayWidget;
const Task = @import("../../../../base/common/windowDispatch.zig").Task;
const milliTimestamp = @import("../../../../base/common/timeCompat.zig").milliTimestamp;
pub const MiddleScrollController = struct {
    pub const ID = "editor.contrib.middleScroll";
    pub const widget_id = "scroll-editor-on-middle-click-dot";
    editor: *Editor,
    listeners: [5]?Subscription = @splat(null),
    overlay: OverlayWidget = undefined,
    frame: Task = .{},
    origin: ?browser.OverlayWidgetCoordinates = null,
    dx: f64 = 0,
    dy: f64 = 0,
    x: f64 = 0,
    y: f64 = 0,
    did_scroll: bool = false,
    last: i64 = 0,
    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor };
        try self.overlay.createOverlayWidget(editor, self);
        errdefer self.release();
        self.listeners[0] = try editor.on_did_mouse_event.listenDisposable(self, mouse);
        self.listeners[1] = try editor.on_did_key_down.listenSignal(self, stop);
        self.listeners[2] = try editor.on_did_change_configuration.listenSignal(self, options);
        self.listeners[3] = try editor.on_will_change_model.listenSignal(self, stop);
        self.listeners[4] = try editor.on_did_change_view_focus.listenSignal(self, stop);
        return self;
    }
    fn options(self: *@This()) !void {
        if (!self.editor.contribution_options.scroll_on_middle_click) try self.stop();
    }
    fn mouse(e: browser.EditorMouseEvent, self: *@This()) !void {
        const event = e.event;
        if (!self.editor.contribution_options.scroll_on_middle_click) return;
        if (event.kind == .down) {
            if (self.origin != null) return self.stop();
            if (event.button != .middle) return;
            event.stopPropagation();
            event.preventDefault();
            self.origin = .{ .left = event.x, .top = event.y };
            self.did_scroll = false;
            self.dx = 0;
            self.dy = 0;
            self.x = 0;
            self.y = 0;
            try self.overlay.setVisible(true);
            self.last = milliTimestamp(self.editor.clockIo());
            self.frame = .{ .queue = self.editor.window_queue, .context = self, .run = animate };
        } else if (self.origin) |o| {
            if (event.kind == .up and self.did_scroll) return self.stop();
            if (event.kind == .move) {
                self.dx = @as(f64, @floatFromInt(event.x)) - @as(f64, @floatFromInt(o.left));
                self.dy = @as(f64, @floatFromInt(event.y)) - @as(f64, @floatFromInt(o.top));
                if (self.frame.at == null) {
                    self.last = milliTimestamp(self.editor.clockIo());
                    self.frame.schedule(self.last + 16);
                }
                event.preventDefault();
            }
        }
    }
    fn animate(ctx: *anyopaque, now: i64, _: bool) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.origin == null or (self.dx == 0 and self.dy == 0)) return false;
        const factor = @as(f64, @floatFromInt(now - self.last)) / 32;
        self.last = now;
        self.did_scroll = true;
        self.frame.schedule(now + 16);
        const sx = self.x + self.dx * factor;
        const sy = self.y + self.dy * factor;
        self.x = sx - @trunc(sx);
        self.y = sy - @trunc(sy);
        const x = self.editor.setScrollLeft(@intFromFloat(@max(0, @as(f64, @floatFromInt(self.editor.scrollLeft())) + @trunc(sx))));
        return self.editor.setScrollTop(@intFromFloat(@max(0, @as(f64, @floatFromInt(self.editor.scrollTop())) + @trunc(sy)))) or x;
    }
    pub fn coordinates(self: *@This(), _: usize, _: usize, _: usize, _: usize) ?browser.OverlayWidgetCoordinates {
        return self.origin;
    }
    pub fn width(_: *@This(), _: usize) usize {
        return 1;
    }
    pub fn build(_: *@This(), doc: *ui.Document) !*ui.Node {
        const node = try doc.createElement(.div);
        try node.addClass(@import("middleScroll_css.zig").Class.scroll_editor_on_middle_click_dot);
        _ = try node.appendChild(try doc.createText("●"));
        return node;
    }
    fn stop(self: *@This()) !void {
        if (self.origin == null) return;
        self.frame.cancel();
        self.origin = null;
        try self.overlay.setVisible(false);
    }
    fn release(self: *@This()) void {
        self.frame.cancel();
        self.overlay.dispose();
        for (self.listeners) |l| if (l) |sub| sub.dispose();
    }
    pub fn dispose(self: *@This()) void {
        self.release();
        self.editor.allocator.destroy(self);
    }
};
