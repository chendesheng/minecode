// Port of the portable click/drag/selection state machine from
// `src/vs/editor/browser/controller/mouseHandler.ts`.
//
// Upstream the scrollable element, not the pointer handler, owns the mouse
// wheel; the terminal host routes wheel events to the editor scrollbar before
// this handler sees them. The browser handler owns pointer capture, DOM
// listeners and browser hit testing. The terminal host feeds decoded pointer events and supplies the
// target node, line mapping and editor selection operations through
// `TerminalMouseHost`; the press/drag/click order and selection behavior stay
// upstream-shaped.

const std = @import("std");
const ui = @import("ui");

const Position = @import("../../common/core/position.zig").Position;

pub const MousePress = struct {
    x: usize,
    y: usize,
};

/// The terminal surface/view operations the handler needs.
pub const TerminalMouseHost = struct {
    context: *anyopaque,

    element_from_point: *const fn (context: *anyopaque, x: usize, y: usize) ?*ui.Node,
    root_node: *const fn (context: *anyopaque) ?*ui.Node,
    is_scrollbar_hit: *const fn (context: *anyopaque, x: usize, y: usize) bool,
    begin_scrollbar_drag: *const fn (context: *anyopaque, x: usize, y: usize) void,
    end_scrollbar_drag: *const fn (context: *anyopaque) void,
    scrollbar_dragging: *const fn (context: *anyopaque) bool,
    drag_scrollbar: *const fn (context: *anyopaque, x: usize, y: usize) void,
    toggle_fold: *const fn (context: *anyopaque, x: usize, y: usize) anyerror!bool,
    focus_text_area: *const fn (context: *anyopaque) void,
    dispatch_navigation: *const fn (context: *anyopaque, data: @import("../view/viewController.zig").IMouseDispatchData) void,
    select_on_line_numbers: *const fn (context: *anyopaque) bool,
    now_ms: *const fn (context: *anyopaque) i64,
    dispatch_click: *const fn (
        context: *anyopaque,
        press_x: usize,
        press_y: usize,
        x: usize,
        y: usize,
        mods: ui.Modifiers,
        detail: usize,
    ) void,
};

/// Port of MouseDownState: terminal mouse reports do not carry the browser's
/// click detail, so derive it using the same 400ms/position boundary. This
/// state still drives editor word/line selection; the UI host's click count
/// is forwarded separately to the synthesized click event.
pub const MouseDownState = struct {
    mods: ui.Modifiers = .{},
    button: ui.MouseButton = .none,
    started_on_line_numbers: bool = false,
    last_position: ?Position = null,
    last_time: i64 = 0,
    count: usize = 0,

    pub fn trySetCount(self: *MouseDownState, now: i64, position: Position, previous_press_active: bool) void {
        if (previous_press_active or now - self.last_time > 400 or
            (if (self.last_position) |last| !last.equals(position) else true))
        {
            self.count = 1;
        } else self.count += 1;
        self.last_position = position;
        self.last_time = now;
    }
};

const MouseTarget = @import("../editorBrowser.zig").MouseTarget;
const controller = @import("../view/viewController.zig");

/// Port of MouseHandler/MouseDownOperation for decoded terminal pointer events.
/// The widget/scrollbar handling stays at their native boundary; selection
/// decisions are delegated to ViewController with a single classified target.
pub const TerminalMouseHandler = struct {
    press: ?MousePress = null,
    mouse_state: MouseDownState = .{},
    active: bool = false,
    last_position: ?Position = null,
    drag_moved: bool = false,

    pub fn reset(self: *TerminalMouseHandler) void {
        self.press = null;
        self.active = false;
        self.last_position = null;
        self.drag_moved = false;
        self.mouse_state = .{};
    }

    fn dispatchNavigation(self: *TerminalMouseHandler, host: TerminalMouseHost, target: MouseTarget, in_selection_mode: bool) bool {
        const position = target.view_position orelse return false;
        host.dispatch_navigation(host.context, .{
            .position = position,
            .mouseColumn = target.mouse_column,
            .revealType = .minimal,
            .startedOnLineNumbers = self.mouse_state.started_on_line_numbers,
            .inSelectionMode = in_selection_mode,
            .mouseDownCount = self.mouse_state.count,
            .altKey = self.mouse_state.mods.alt,
            .ctrlKey = self.mouse_state.mods.ctrl,
            .metaKey = false,
            .shiftKey = self.mouse_state.mods.shift,
            .leftButton = self.mouse_state.button == .left,
            .middleButton = self.mouse_state.button == .middle,
            .onInjectedText = if (target.detail) |detail| detail == .content_text and detail.content_text.injected_text != null else false,
        });
        self.last_position = position;
        return true;
    }

    pub fn dispatch(self: *TerminalMouseHandler, host: TerminalMouseHost, event: *ui.MouseEvent, target: MouseTarget) !bool {
        switch (event.kind) {
            .down => {
                if (event.button == .left and host.is_scrollbar_hit(host.context, event.x, event.y)) {
                    self.reset();
                    if (!event.default_prevented) host.begin_scrollbar_drag(host.context, event.x, event.y);
                    return false;
                }
                host.end_scrollbar_drag(host.context);
                if (event.button == .left and !event.default_prevented and target.type != .content_widget and
                    target.type != .overlay_widget and try host.toggle_fold(host.context, event.x, event.y))
                {
                    self.reset();
                    return true;
                }
                const previous_active = self.press != null;
                if (event.button == .left) self.press = .{ .x = event.x, .y = event.y };
                self.active = false;
                self.drag_moved = false;
                self.last_position = null;
                const content = target.type == .content_text or target.type == .content_empty;
                const line_numbers = target.type == .gutter_line_numbers and host.select_on_line_numbers(host.context);
                const button = event.button == .left or event.button == .middle;
                const mac_ctrl_click = @import("builtin").os.tag == .macos and event.button == .left and event.mods.ctrl;
                if (!event.default_prevented and button and !mac_ctrl_click and (content or line_numbers)) {
                    // MouseHandler._onMouseDown focuses the editor before
                    // selection listeners can replace the pressed line.
                    event.preventDefault();
                    host.focus_text_area(host.context);
                    if (target.view_position) |position| {
                        self.mouse_state.mods = event.mods;
                        self.mouse_state.button = event.button;
                        self.mouse_state.started_on_line_numbers = line_numbers;
                        self.mouse_state.trySetCount(host.now_ms(host.context), position, previous_active);
                        self.active = true;
                        return self.dispatchNavigation(host, target, event.mods.shift);
                    }
                } else if (target.type == .gutter_glyph_margin or target.type == .gutter_line_decorations or target.type == .gutter_line_numbers) {
                    event.preventDefault();
                }
                self.mouse_state.count = 0;
                return false;
            },
            .move => {
                if (host.scrollbar_dragging(host.context)) {
                    host.drag_scrollbar(host.context, event.x, event.y);
                    return false;
                }
                if (self.active and (event.button == .left or event.button == .middle)) {
                    if (target.view_position) |position| {
                        if (self.last_position == null or !self.last_position.?.equals(position)) {
                            self.mouse_state.mods = event.mods;
                            self.drag_moved = true;
                            return self.dispatchNavigation(host, target, true);
                        }
                    }
                }
                return false;
            },
            .up => {
                if (host.scrollbar_dragging(host.context)) {
                    host.end_scrollbar_drag(host.context);
                    return false;
                }
                self.active = false;
                self.last_position = null;
                if (event.button == .left) {
                    if (self.press) |press| {
                        self.press = null;
                        const drag_moved = self.drag_moved;
                        self.drag_moved = false;
                        if (!drag_moved and !event.default_prevented) host.dispatch_click(host.context, press.x, press.y, event.x, event.y, event.mods, event.detail);
                    }
                }
                return false;
            },
            .cancel => {
                host.end_scrollbar_drag(host.context);
                self.reset();
                return false;
            },
            .wheel, .click, .dblclick => return false,
        }
    }
};

test "terminal mouse handler tracks a press, drag and release" {
    const testing = std.testing;
    const State = struct {
        cursor: Position = Position.init(1, 1),
        selections: usize = 0,
        focused_at: ?Position = null,
        clicks: usize = 0,

        fn element(_: *anyopaque, _: usize, _: usize) ?*ui.Node {
            return null;
        }
        fn root(_: *anyopaque) ?*ui.Node {
            return null;
        }
        fn noScrollbar(_: *anyopaque, _: usize, _: usize) bool {
            return false;
        }
        fn noDrag(_: *anyopaque, _: usize, _: usize) void {}
        fn noEnd(_: *anyopaque) void {}
        fn notDragging(_: *anyopaque) bool {
            return false;
        }
        fn noWheel(_: *anyopaque, _: usize, _: usize) void {}
        fn noFold(_: *anyopaque, _: usize, _: usize) anyerror!bool {
            return false;
        }
        fn focus(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.focused_at = self.cursor;
        }
        fn navigate(context: *anyopaque, data: controller.IMouseDispatchData) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (data.inSelectionMode) self.selections += 1;
            self.cursor = data.position;
        }
        fn selectLines(_: *anyopaque) bool {
            return true;
        }
        fn now(_: *anyopaque) i64 {
            return 1;
        }
        fn click(context: *anyopaque, _: usize, _: usize, _: usize, _: usize, _: ui.Modifiers, _: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.clicks += 1;
        }
    };

    var state = State{};
    const host = TerminalMouseHost{
        .context = &state,
        .element_from_point = State.element,
        .root_node = State.root,
        .is_scrollbar_hit = State.noScrollbar,
        .begin_scrollbar_drag = State.noDrag,
        .end_scrollbar_drag = State.noEnd,
        .scrollbar_dragging = State.notDragging,
        .drag_scrollbar = State.noWheel,
        .toggle_fold = State.noFold,
        .focus_text_area = State.focus,
        .dispatch_navigation = State.navigate,
        .select_on_line_numbers = State.selectLines,
        .now_ms = State.now,
        .dispatch_click = State.click,
    };
    var handler = TerminalMouseHandler{};

    var down = ui.MouseEvent{ .kind = .down, .x = 2, .y = 0, .button = .left };
    try testing.expect(try handler.dispatch(host, &down, .{ .type = .content_text, .view_position = Position.init(1, down.x + 1), .mouse_column = down.x + 1 }));
    try testing.expect(down.default_prevented);
    try testing.expect(state.focused_at.?.equals(Position.init(1, 1)));
    try testing.expectEqual(@as(usize, 3), state.cursor.column);

    var move = ui.MouseEvent{ .kind = .move, .x = 5, .y = 0, .button = .left };
    try testing.expect(try handler.dispatch(host, &move, .{ .type = .content_text, .view_position = Position.init(1, move.x + 1), .mouse_column = move.x + 1 }));
    try testing.expectEqual(@as(usize, 1), state.selections);
    try testing.expect(handler.drag_moved);

    var up = ui.MouseEvent{ .kind = .up, .x = 5, .y = 0, .button = .left };
    try testing.expect(!try handler.dispatch(host, &up, .{}));
    try testing.expectEqual(@as(usize, 0), state.clicks);
    try testing.expect(handler.press == null);
}

test "terminal mouse handler forwards the click count to the synthesized click" {
    const testing = std.testing;
    const State = struct {
        detail: usize = 0,
        clicks: usize = 0,

        fn noElement(_: *anyopaque, _: usize, _: usize) ?*ui.Node {
            return null;
        }
        fn noRoot(_: *anyopaque) ?*ui.Node {
            return null;
        }
        fn noScrollbar(_: *anyopaque, _: usize, _: usize) bool {
            return false;
        }
        fn noDrag(_: *anyopaque, _: usize, _: usize) void {}
        fn noEnd(_: *anyopaque) void {}
        fn notDragging(_: *anyopaque) bool {
            return false;
        }
        fn noWheel(_: *anyopaque, _: usize, _: usize) void {}
        fn noFold(_: *anyopaque, _: usize, _: usize) anyerror!bool {
            return false;
        }
        fn noNavigation(_: *anyopaque, _: controller.IMouseDispatchData) void {}
        fn selectLines(_: *anyopaque) bool {
            return true;
        }
        fn now(_: *anyopaque) i64 {
            return 1;
        }
        fn click(context: *anyopaque, _: usize, _: usize, _: usize, _: usize, _: ui.Modifiers, detail: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.clicks += 1;
            self.detail = detail;
        }
    };

    var state = State{};
    const host = TerminalMouseHost{
        .context = &state,
        .element_from_point = State.noElement,
        .root_node = State.noRoot,
        .is_scrollbar_hit = State.noScrollbar,
        .begin_scrollbar_drag = State.noDrag,
        .end_scrollbar_drag = State.noEnd,
        .scrollbar_dragging = State.notDragging,
        .drag_scrollbar = State.noWheel,
        .toggle_fold = State.noFold,
        .focus_text_area = State.noEnd,
        .dispatch_navigation = State.noNavigation,
        .select_on_line_numbers = State.selectLines,
        .now_ms = State.now,
        .dispatch_click = State.click,
    };
    var handler = TerminalMouseHandler{};
    var down = ui.MouseEvent{ .kind = .down, .x = 2, .y = 0, .button = .left, .detail = 1 };
    var up = ui.MouseEvent{ .kind = .up, .x = 2, .y = 0, .button = .left, .detail = 2 };
    try testing.expect(try handler.dispatch(host, &down, .{ .type = .content_text, .view_position = Position.init(1, 3), .mouse_column = 3 }));
    try testing.expect(!try handler.dispatch(host, &up, .{}));
    try testing.expectEqual(@as(usize, 1), state.clicks);
    try testing.expectEqual(@as(usize, 2), state.detail);
}
