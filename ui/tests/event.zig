const std = @import("std");
const ui = @import("ui");
const dom = ui.dom;
const Phase = ui.event.Phase;
const KeyEvent = ui.event.KeyEvent;
const FocusEvent = ui.event.FocusEvent;
const MouseKind = ui.event.MouseKind;
const MouseEvent = ui.event.MouseEvent;
const Listener = ui.event.Listener;
const commonInclusiveAncestor = ui.event.commonInclusiveAncestor;
const canFocus = ui.event.canFocus;

const TestLog = struct {
    nodes: [32]?*dom.Node = @splat(null),
    phases: [32]Phase = @splat(.target),
    count: usize = 0,

    fn onKey(context: ?*anyopaque, event: *KeyEvent) void {
        const self: *TestLog = @ptrCast(@alignCast(context orelse return));
        if (self.count == self.nodes.len) return;
        self.nodes[self.count] = event.current_target;
        self.phases[self.count] = event.phase;
        self.count += 1;
    }
};

test "event: native control defaults follow bubbling and respect cancellation" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 10, .rows = 5 });
    defer window.deinit();
    const doc = window.document();
    const parent = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try parent.appendChild(child);
    doc.setRoot(parent);
    try std.testing.expect(doc.focus(child));

    const Control = struct {
        order: usize = 0,
        cancel: bool = false,
        fn listener(context: ?*anyopaque, event: *KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.order = 1;
            if (self.cancel) event.preventDefault();
        }
        fn inner(context: *anyopaque, event: *KeyEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (event.in_default_action) self.order = self.order * 10 + 2;
            return false;
        }
        fn detach(_: *anyopaque, event: *KeyEvent) bool {
            event.target.?.remove();
            return false;
        }
        fn outer(context: *anyopaque, _: *KeyEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.order = self.order * 10 + 3;
            return true;
        }
    };
    var control = Control{};
    try window.addEventListener(.{ .context = &control, .key_down = Control.listener });
    try child.setKeyDefaultAction(.{ .context = &control, .run = Control.inner });
    try parent.setKeyDefaultAction(.{ .context = &control, .run = Control.outer });
    var key = KeyEvent{ .key = .tab };
    try std.testing.expect(ui.event.dispatchEventInFocusScope(doc, &key, null));
    try std.testing.expectEqual(123, control.order);
    try std.testing.expect(!key.in_default_action and !key.default_prevented);
    try std.testing.expect(ui.event.dispatchSyntheticKey(child, &key));
    try std.testing.expectEqual(1, control.order);
    control.cancel = true;
    doc.dispatchEvent(&key);
    try std.testing.expectEqual(1, control.order);
    control.cancel = false;
    child.clearKeyDefaultAction();
    doc.dispatchEvent(&key);
    try std.testing.expectEqual(13, control.order);
    try child.setKeyDefaultAction(.{ .context = &control, .run = Control.detach });
    doc.dispatchEvent(&key);
    try std.testing.expectEqual(1, control.order);
    try std.testing.expect(key.target == null);
}

test "event: key dispatch runs capture, target and bubble" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const parent = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(parent);
    _ = try parent.appendChild(child);
    doc.setRoot(root);
    try std.testing.expect(doc.focus(child));

    var root_capture = TestLog{};
    var root_bubble = TestLog{};
    var parent_capture = TestLog{};
    var parent_bubble = TestLog{};
    var target_log = TestLog{};

    try root.addEventListener(.{ .context = &root_capture, .capture = true, .key_down = TestLog.onKey });
    try root.addEventListener(.{ .context = &root_bubble, .key_down = TestLog.onKey });
    try parent.addEventListener(.{ .context = &parent_capture, .capture = true, .key_down = TestLog.onKey });
    try parent.addEventListener(.{ .context = &parent_bubble, .key_down = TestLog.onKey });
    try child.addEventListener(.{ .context = &target_log, .key_down = TestLog.onKey });

    const dispatched = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(child, dispatched.target.?);
    try std.testing.expect(!dispatched.default_prevented);

    try std.testing.expectEqual(root, root_capture.nodes[0].?);
    try std.testing.expectEqual(Phase.capture, root_capture.phases[0]);
    try std.testing.expectEqual(parent, parent_capture.nodes[0].?);
    try std.testing.expectEqual(Phase.capture, parent_capture.phases[0]);
    try std.testing.expectEqual(child, target_log.nodes[0].?);
    try std.testing.expectEqual(Phase.target, target_log.phases[0]);
    try std.testing.expectEqual(parent, parent_bubble.nodes[0].?);
    try std.testing.expectEqual(Phase.bubble, parent_bubble.phases[0]);
    try std.testing.expectEqual(root, root_bubble.nodes[0].?);
    try std.testing.expectEqual(Phase.bubble, root_bubble.phases[0]);
    try std.testing.expectEqual(@as(usize, 1), target_log.count);
}

test "event: synthetic key targets its receiver and leaves focus and Tab defaults alone" {
    var doc = try dom.Document.init(std.testing.allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const first = try root.appendChild(try doc.createElement(.button));
    const second = try root.appendChild(try doc.createElement(.button));
    first.setFocusable(true);
    second.setFocusable(true);
    try std.testing.expect(first.focus());
    var log = TestLog{};
    try root.addEventListener(.{ .context = &log, .key_down = TestLog.onKey });
    var key = KeyEvent{ .key = .tab };
    try std.testing.expect(second.dispatchEvent(&key));
    try std.testing.expectEqual(second, key.target.?);
    try std.testing.expectEqual(Phase.bubble, log.phases[0]);
    try std.testing.expectEqual(first, doc.focusedElement().?);
    try root.addEventListener(.{ .key_down = struct {
        fn cancel(_: ?*anyopaque, e: *KeyEvent) void {
            e.preventDefault();
        }
    }.cancel });
    try std.testing.expect(!second.dispatchEvent(&key));
    try std.testing.expectEqual(first, doc.focusedElement().?);
}

test "event: dispatchEvent forwards a decoded event and resets flags" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);
    try std.testing.expect(doc.focus(child));

    var log = TestLog{};
    try child.addEventListener(.{ .context = &log, .key_down = TestLog.onKey });

    var event = KeyEvent{
        .key = .{ .char = 'x' },
        .default_prevented = true,
        .propagation_stopped = true,
    };
    doc.dispatchEvent(&event);

    try std.testing.expectEqual(child, event.target.?);
    try std.testing.expectEqual(@as(usize, 1), log.count);
    try std.testing.expect(!event.default_prevented);
    try std.testing.expect(!event.propagation_stopped);
}

test "event: stopPropagation and preventDefault" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const first = try doc.createElement(.div);
    const second = try doc.createElement(.div);
    first.setFocusable(true);
    second.setFocusable(true);
    _ = try root.appendChild(first);
    _ = try root.appendChild(second);
    doc.setRoot(root);
    try std.testing.expect(doc.focus(first));

    var root_log = TestLog{};
    try root.addEventListener(.{ .context = &root_log, .key_down = TestLog.onKey });

    _ = doc.dispatchKey(.tab, .{});
    try std.testing.expectEqual(second, doc.activeElement().?);

    // preventDefault on the target keeps Tab from moving focus.
    const Blocker = struct {
        fn onKey(_: ?*anyopaque, event: *KeyEvent) void {
            if (event.key == .tab) event.preventDefault();
        }
    };
    try second.addEventListener(.{ .key_down = Blocker.onKey });
    const prevented = doc.dispatchKey(.tab, .{});
    try std.testing.expect(prevented.default_prevented);
    try std.testing.expectEqual(second, doc.activeElement().?);

    // stopPropagation at the target keeps the root listener from running.
    const Stopper = struct {
        fn onKey(_: ?*anyopaque, event: *KeyEvent) void {
            event.stopPropagation();
        }
    };
    try second.addEventListener(.{ .key_down = Stopper.onKey });
    root_log.count = 0;
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 0), root_log.count);
}

const FocusLog = struct {
    focus_count: usize = 0,
    blur_count: usize = 0,
    focus_in_count: usize = 0,
    focus_out_count: usize = 0,
    last_related: ?*dom.Node = null,

    fn listener(self: *FocusLog) Listener {
        return .{
            .context = self,
            .focus = onFocus,
            .blur = onBlur,
            .focus_in = onFocusIn,
            .focus_out = onFocusOut,
        };
    }

    fn onFocus(context: ?*anyopaque, event: *FocusEvent) void {
        const self: *FocusLog = @ptrCast(@alignCast(context orelse return));
        self.focus_count += 1;
        self.last_related = event.related_target;
    }

    fn onBlur(context: ?*anyopaque, event: *FocusEvent) void {
        const self: *FocusLog = @ptrCast(@alignCast(context orelse return));
        self.blur_count += 1;
        self.last_related = event.related_target;
    }

    fn onFocusIn(context: ?*anyopaque, event: *FocusEvent) void {
        const self: *FocusLog = @ptrCast(@alignCast(context orelse return));
        self.focus_in_count += 1;
        self.last_related = event.related_target;
    }

    fn onFocusOut(context: ?*anyopaque, event: *FocusEvent) void {
        const self: *FocusLog = @ptrCast(@alignCast(context orelse return));
        self.focus_out_count += 1;
        self.last_related = event.related_target;
    }
};

test "event: focus moves fire blur/focusout then focus/focusin" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const first = try doc.createElement(.div);
    const second = try doc.createElement(.div);
    first.setFocusable(true);
    second.setFocusable(true);
    _ = try root.appendChild(first);
    _ = try root.appendChild(second);
    doc.setRoot(root);

    var root_log = FocusLog{};
    var first_log = FocusLog{};
    var second_log = FocusLog{};
    try root.addEventListener(root_log.listener());
    try first.addEventListener(first_log.listener());
    try second.addEventListener(second_log.listener());

    try std.testing.expect(doc.activeElement() == root);
    try std.testing.expect(doc.focus(first));
    try std.testing.expectEqual(first, doc.activeElement().?);
    try std.testing.expectEqual(@as(usize, 1), first_log.focus_count);
    try std.testing.expectEqual(@as(usize, 1), first_log.focus_in_count);
    try std.testing.expectEqual(@as(usize, 0), first_log.blur_count);
    try std.testing.expectEqual(@as(usize, 1), root_log.focus_in_count);
    try std.testing.expect(first_log.last_related == null);

    // Focusing the active element is a no-op.
    try std.testing.expect(doc.focus(first));
    try std.testing.expectEqual(@as(usize, 1), first_log.focus_count);

    try std.testing.expect(doc.focus(second));
    try std.testing.expectEqual(second, doc.activeElement().?);
    try std.testing.expectEqual(@as(usize, 1), first_log.blur_count);
    try std.testing.expectEqual(@as(usize, 1), first_log.focus_out_count);
    try std.testing.expectEqual(second, first_log.last_related.?);
    try std.testing.expectEqual(@as(usize, 1), second_log.focus_count);
    try std.testing.expectEqual(first, second_log.last_related.?);
    try std.testing.expectEqual(@as(usize, 2), root_log.focus_in_count);
    try std.testing.expectEqual(@as(usize, 1), root_log.focus_out_count);

    doc.blur();
    try std.testing.expect(doc.activeElement() == root);
    try std.testing.expectEqual(@as(usize, 1), second_log.blur_count);
    try std.testing.expectEqual(@as(usize, 1), second_log.focus_out_count);
    try std.testing.expect(second_log.last_related == null);
    try std.testing.expectEqual(@as(usize, 2), root_log.focus_out_count);
}

test "event: focus requires a connected, rendered, focusable element" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const plain = try doc.createElement(.div);
    const hidden = try doc.createElement(.div);
    try hidden.setStyle(.{ .display = .none });
    hidden.setFocusable(true);
    _ = try root.appendChild(plain);
    _ = try root.appendChild(hidden);
    doc.setRoot(root);

    try std.testing.expect(!doc.focus(plain));
    try std.testing.expect(!doc.focus(hidden));

    const detached = try doc.createElement(.div);
    detached.setFocusable(true);
    try std.testing.expect(!doc.focus(detached));

    // A negative tab index is programmatically focusable, just not a tab stop.
    plain.setFocusable(true);
    try plain.setTabIndex(-1);
    try std.testing.expect(doc.focus(plain));
    try std.testing.expectEqual(plain, doc.activeElement().?);
    // It is the only focusable element and not a tab stop, so Tab finds none.
    try std.testing.expect(!doc.moveFocus(.forward));
    try std.testing.expectEqual(plain, doc.activeElement().?);
}

test "event: Tab follows tabindex groups and skips display none" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const two = try doc.createElement(.div);
    const zero = try doc.createElement(.div);
    const group = try doc.createElement(.div);
    const one = try doc.createElement(.div);
    const hidden_group = try doc.createElement(.div);
    try hidden_group.setStyle(.{ .display = .none });
    const hidden = try doc.createElement(.div);
    const negative = try doc.createElement(.div);
    const last_zero = try doc.createElement(.div);

    two.setFocusable(true);
    try two.setTabIndex(2);
    zero.setFocusable(true);
    one.setFocusable(true);
    try one.setTabIndex(1);
    hidden.setFocusable(true);
    negative.setFocusable(true);
    try negative.setTabIndex(-5);
    last_zero.setFocusable(true);

    _ = try root.appendChild(two);
    _ = try root.appendChild(zero);
    _ = try group.appendChild(one);
    _ = try hidden_group.appendChild(hidden);
    _ = try root.appendChild(group);
    _ = try root.appendChild(hidden_group);
    _ = try root.appendChild(negative);
    _ = try root.appendChild(last_zero);
    doc.setRoot(root);

    // Positive tabindex values first, ascending, then zero in tree order.
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(one, doc.activeElement().?);
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(two, doc.activeElement().?);
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(zero, doc.activeElement().?);
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(last_zero, doc.activeElement().?);
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(one, doc.activeElement().?);

    try std.testing.expect(doc.moveFocus(.backward));
    try std.testing.expectEqual(last_zero, doc.activeElement().?);
    try std.testing.expect(doc.moveFocus(.backward));
    try std.testing.expectEqual(zero, doc.activeElement().?);

    // A negative tabindex is not a tab stop, so Tab uses DOM order from that
    // element rather than restarting at the first tab stop or using tabindex
    // order. Forward continues at the next tab stop in tree order.
    try std.testing.expect(doc.focus(negative));
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(last_zero, doc.activeElement().?);

    // Backward finds the nearest tab stop before the negative element in tree
    // order, which is the nested tabindex=1 element, not the first stop.
    try std.testing.expect(doc.focus(negative));
    try std.testing.expect(doc.moveFocus(.backward));
    try std.testing.expectEqual(one, doc.activeElement().?);
}

test "event: removing a focused subtree clears focus silently" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const branch = try doc.createElement(.div);
    const focused = try doc.createElement(.div);
    focused.setFocusable(true);
    _ = try branch.appendChild(focused);
    _ = try root.appendChild(branch);
    doc.setRoot(root);

    var log = FocusLog{};
    try focused.addEventListener(log.listener());

    try std.testing.expect(doc.focus(focused));
    root.removeChild(branch).release();
    try std.testing.expect(doc.activeElement() == root);
    try std.testing.expectEqual(@as(usize, 0), log.blur_count);
    try std.testing.expectEqual(@as(usize, 0), log.focus_out_count);
}

test "event: listener removal and immediate propagation" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);
    try std.testing.expect(doc.focus(child));

    var first = TestLog{};
    var second = TestLog{};
    const listener = Listener{ .context = &first, .key_down = TestLog.onKey };
    try child.addEventListener(listener);
    try child.addEventListener(.{ .context = &second, .key_down = TestLog.onKey });

    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 1), first.count);
    try std.testing.expectEqual(@as(usize, 1), second.count);
    try std.testing.expect(child.removeEventListener(listener));
    try std.testing.expect(!child.removeEventListener(listener));
    first.count = 0;
    second.count = 0;
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 0), first.count);
    try std.testing.expectEqual(@as(usize, 1), second.count);

    const Stopper = struct {
        fn onKey(_: ?*anyopaque, event: *KeyEvent) void {
            event.stopImmediatePropagation();
        }
    };
    _ = child.removeEventListener(.{ .context = &second, .key_down = TestLog.onKey });
    try child.addEventListener(.{ .key_down = Stopper.onKey });
    second.count = 0;
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 0), second.count);
}

test "event: moving a focused node keeps focus" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const first = try doc.createElement(.div);
    const second = try doc.createElement(.div);
    const item = try doc.createElement(.div);
    item.setFocusable(true);
    _ = try first.appendChild(item);
    _ = try root.appendChild(first);
    _ = try root.appendChild(second);
    doc.setRoot(root);

    try std.testing.expect(doc.focus(item));
    _ = try second.appendChild(item);
    try std.testing.expectEqual(item, doc.activeElement().?);
    try std.testing.expectEqual(second, item.parent.?);
}

const MouseLog = struct {
    kinds: [16]MouseKind = @splat(.down),
    nodes: [16]?*dom.Node = @splat(null),
    phases: [16]Phase = @splat(.target),
    details: [16]usize = @splat(0),
    count: usize = 0,

    fn record(self: *MouseLog, event: *MouseEvent) void {
        if (self.count == self.kinds.len) return;
        self.kinds[self.count] = event.kind;
        self.nodes[self.count] = event.current_target;
        self.phases[self.count] = event.phase;
        self.details[self.count] = event.detail;
        self.count += 1;
    }

    fn onDown(context: ?*anyopaque, event: *MouseEvent) void {
        const self: *MouseLog = @ptrCast(@alignCast(context orelse return));
        self.record(event);
    }

    fn onClick(context: ?*anyopaque, event: *MouseEvent) void {
        const self: *MouseLog = @ptrCast(@alignCast(context orelse return));
        self.record(event);
    }

    fn onDblClick(context: ?*anyopaque, event: *MouseEvent) void {
        const self: *MouseLog = @ptrCast(@alignCast(context orelse return));
        self.record(event);
    }

    fn onWheel(context: ?*anyopaque, event: *MouseEvent) void {
        const self: *MouseLog = @ptrCast(@alignCast(context orelse return));
        self.record(event);
    }
};

test "event: mouse dispatch runs capture, target and bubble" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const parent = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    parent.setFocusable(true);
    _ = try root.appendChild(parent);
    _ = try parent.appendChild(child);
    doc.setRoot(root);

    var root_capture = MouseLog{};
    var root_bubble = MouseLog{};
    var target_log = MouseLog{};
    try root.addEventListener(.{ .context = &root_capture, .capture = true, .mouse_down = MouseLog.onDown });
    try root.addEventListener(.{ .context = &root_bubble, .mouse_down = MouseLog.onDown });
    try child.addEventListener(.{ .context = &target_log, .mouse_down = MouseLog.onDown });

    var down = MouseEvent{ .kind = .down, .x = 2, .y = 1, .button = .left };
    doc.dispatchMouse(child, &down);

    try std.testing.expectEqual(child, down.target.?);
    try std.testing.expect(!down.default_prevented);
    try std.testing.expectEqual(root, root_capture.nodes[0].?);
    try std.testing.expectEqual(Phase.capture, root_capture.phases[0]);
    try std.testing.expectEqual(child, target_log.nodes[0].?);
    try std.testing.expectEqual(Phase.target, target_log.phases[0]);
    try std.testing.expectEqual(root, root_bubble.nodes[0].?);
    try std.testing.expectEqual(Phase.bubble, root_bubble.phases[0]);
    // A press focuses the nearest focusable ancestor.
    try std.testing.expectEqual(parent, doc.activeElement().?);
}

test "event: mouse default focus can be canceled and blur is the fallback" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const focusable = try doc.createElement(.div);
    const plain = try doc.createElement(.div);
    focusable.setFocusable(true);
    _ = try root.appendChild(focusable);
    _ = try root.appendChild(plain);
    doc.setRoot(root);

    const Blocker = struct {
        fn onDown(_: ?*anyopaque, event: *MouseEvent) void {
            event.preventDefault();
        }
    };
    var down = MouseEvent{ .kind = .down, .x = 1, .y = 1 };
    doc.dispatchMouse(plain, &down);
    try std.testing.expectEqual(root, doc.activeElement().?);

    try std.testing.expect(doc.focus(focusable));
    try plain.addEventListener(.{ .mouse_down = Blocker.onDown });
    doc.dispatchMouse(plain, &down);
    try std.testing.expectEqual(focusable, doc.activeElement().?);

    // An uncanceled press on plain content blurs.
    try std.testing.expect(plain.removeEventListener(.{ .mouse_down = Blocker.onDown }));
    doc.dispatchMouse(plain, &down);
    try std.testing.expectEqual(root, doc.activeElement().?);

    // Wheel is cancelable and never changes focus.
    var root_log = MouseLog{};
    try root.addEventListener(.{ .context = &root_log, .wheel = MouseLog.onWheel });
    var wheel = MouseEvent{ .kind = .wheel, .x = 1, .y = 1, .delta_y = 3 };
    doc.dispatchMouse(plain, &wheel);
    try std.testing.expectEqual(@as(usize, 1), root_log.count);
    try std.testing.expectEqual(MouseKind.wheel, root_log.kinds[0]);
    try std.testing.expectEqual(@as(i32, 0), wheel.delta_x);

    const WheelBlocker = struct {
        fn onWheel(_: ?*anyopaque, event: *MouseEvent) void {
            event.preventDefault();
        }
    };
    try plain.addEventListener(.{ .wheel = WheelBlocker.onWheel });
    doc.dispatchMouse(plain, &wheel);
    try std.testing.expect(wheel.default_prevented);
}

test "event: click listeners run only for click and common ancestors are found" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const left = try doc.createElement(.div);
    const right = try doc.createElement(.div);
    _ = try root.appendChild(left);
    _ = try root.appendChild(right);
    doc.setRoot(root);

    var log = MouseLog{};
    try root.addEventListener(.{ .context = &log, .click = MouseLog.onClick });

    var down = MouseEvent{ .kind = .down, .x = 1, .y = 1 };
    doc.dispatchMouse(left, &down);
    try std.testing.expectEqual(@as(usize, 0), log.count);

    var click = MouseEvent{ .kind = .click, .x = 1, .y = 1, .button = .left };
    doc.dispatchMouse(root, &click);
    try std.testing.expectEqual(@as(usize, 1), log.count);
    try std.testing.expectEqual(MouseKind.click, log.kinds[0]);

    try std.testing.expectEqual(root, commonInclusiveAncestor(left, right).?);
    try std.testing.expectEqual(left, commonInclusiveAncestor(left, left).?);
    try std.testing.expectEqual(root, commonInclusiveAncestor(left, root).?);
}

test "event: click tracker counts consecutive presses at one cell" {
    var tracker = ui.ClickTracker{};
    try std.testing.expectEqual(@as(usize, 1), tracker.press(1000, 2, 3, .left));
    try std.testing.expectEqual(@as(usize, 2), tracker.press(1200, 2, 3, .left));
    try std.testing.expectEqual(@as(usize, 3), tracker.press(1300, 2, 3, .left));
    try std.testing.expectEqual(@as(usize, 4), tracker.press(1800, 2, 3, .left));

    // The interval is inclusive, then a new sequence starts.
    try std.testing.expectEqual(@as(usize, 1), tracker.press(2301, 2, 3, .left));
    // A different cell or button resets, and time never counts backwards.
    try std.testing.expectEqual(@as(usize, 1), tracker.press(2400, 3, 3, .left));
    try std.testing.expectEqual(@as(usize, 1), tracker.press(2500, 3, 3, .right));
    try std.testing.expectEqual(@as(usize, 1), tracker.press(2400, 3, 3, .right));

    var down = MouseEvent{ .kind = .down, .x = 4, .y = 5, .button = .left };
    var up = MouseEvent{ .kind = .up, .x = 4, .y = 5, .button = .left };
    var move = MouseEvent{ .kind = .move, .x = 4, .y = 5 };
    tracker.reset();
    tracker.stamp(3000, &down);
    try std.testing.expectEqual(@as(usize, 1), down.detail);
    tracker.stamp(3100, &up);
    try std.testing.expectEqual(@as(usize, 1), up.detail);
    tracker.stamp(3150, &move);
    try std.testing.expectEqual(@as(usize, 0), move.detail);
    tracker.stamp(3200, &down);
    try std.testing.expectEqual(@as(usize, 2), down.detail);
    try std.testing.expectEqual(@as(usize, 2), tracker.current());
}

test "event: an even click count dispatches dblclick after the click" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    _ = try root.appendChild(child);
    doc.setRoot(root);

    var log = MouseLog{};
    try root.addEventListener(.{
        .context = &log,
        .click = MouseLog.onClick,
        .dblclick = MouseLog.onDblClick,
    });

    var click = MouseEvent{ .kind = .click, .x = 1, .y = 1, .button = .left, .detail = 1 };
    doc.dispatchMouse(child, &click);
    try std.testing.expectEqual(@as(usize, 1), log.count);

    click.detail = 2;
    doc.dispatchMouse(child, &click);
    try std.testing.expectEqual(@as(usize, 3), log.count);
    try std.testing.expectEqual(MouseKind.click, log.kinds[1]);
    try std.testing.expectEqual(MouseKind.dblclick, log.kinds[2]);
    try std.testing.expectEqual(@as(usize, 2), log.details[1]);
    try std.testing.expectEqual(@as(usize, 2), log.details[2]);
    try std.testing.expectEqual(Phase.bubble, log.phases[2]);

    // Three clicks have no dblclick; four do.
    click.detail = 3;
    doc.dispatchMouse(child, &click);
    try std.testing.expectEqual(@as(usize, 4), log.count);
    click.detail = 4;
    doc.dispatchMouse(child, &click);
    try std.testing.expectEqual(@as(usize, 6), log.count);
    try std.testing.expectEqual(MouseKind.dblclick, log.kinds[5]);

    // Only the main button can double-click.
    click.button = .right;
    click.detail = 2;
    doc.dispatchMouse(child, &click);
    try std.testing.expectEqual(@as(usize, 7), log.count);
}

test "event: canceling the click does not suppress dblclick" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    _ = try root.appendChild(child);
    doc.setRoot(root);

    const Canceller = struct {
        fn onClick(_: ?*anyopaque, event: *MouseEvent) void {
            event.preventDefault();
            event.stopPropagation();
        }
    };
    var log = MouseLog{};
    try child.addEventListener(.{ .click = Canceller.onClick });
    try root.addEventListener(.{ .context = &log, .dblclick = MouseLog.onDblClick });

    var click = MouseEvent{ .kind = .click, .x = 1, .y = 1, .button = .left, .detail = 2 };
    doc.dispatchMouse(child, &click);
    try std.testing.expect(click.default_prevented);
    try std.testing.expectEqual(@as(usize, 1), log.count);
    try std.testing.expectEqual(MouseKind.dblclick, log.kinds[0]);
}

test "event: motion updates the hover target, other mouse events do not" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    _ = try root.appendChild(child);
    doc.setRoot(root);

    var move = MouseEvent{ .kind = .move, .x = 1, .y = 1 };
    doc.dispatchMouse(child, &move);
    try std.testing.expectEqual(child, doc.hoverTarget().?);

    // A press or wheel at another target leaves the hover chain alone: only
    // motion moves the pointer.
    var down = MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left };
    doc.dispatchMouse(root, &down);
    try std.testing.expectEqual(child, doc.hoverTarget().?);

    var wheel = MouseEvent{ .kind = .wheel, .x = 1, .y = 1, .delta_y = 1 };
    doc.dispatchMouse(root, &wheel);
    try std.testing.expectEqual(child, doc.hoverTarget().?);

    var leave = MouseEvent{ .kind = .move, .x = 9, .y = 4 };
    doc.dispatchMouse(root, &leave);
    try std.testing.expectEqual(root, doc.hoverTarget().?);
    try std.testing.expect(root.isHovered());
    try std.testing.expect(!child.isHovered());
}

test "event: class display none makes an element unfocusable" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const Class = enum(u16) { hidden };
    _ = try doc.registerSheet(.{ .styles = &.{.{ .display = .none }} });

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    try child.addClass(Class.hidden);
    _ = try root.appendChild(child);

    try std.testing.expect(!doc.focus(child));
    try std.testing.expect(!canFocus(&doc, child));
}

test "event: removing listeners during focus and key dispatch is safe" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);

    const Remover = struct {
        node: *dom.Node,
        listener: Listener = .{},
        focus_in: usize = 0,
        key: usize = 0,

        fn onFocusIn(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.focus_in += 1;
            _ = self.node.removeEventListener(self.listener);
        }

        fn onKey(context: ?*anyopaque, _: *KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.key += 1;
            _ = self.node.removeEventListener(self.listener);
        }
    };

    const Counter = struct {
        focus_in: usize = 0,
        key: usize = 0,

        fn onFocusIn(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.focus_in += 1;
        }

        fn onKey(context: ?*anyopaque, _: *KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.key += 1;
        }
    };

    var remover = Remover{ .node = child };
    var counter = Counter{};
    remover.listener = .{ .context = &remover, .focus_in = Remover.onFocusIn };
    try child.addEventListener(remover.listener);
    try child.addEventListener(.{ .context = &counter, .focus_in = Counter.onFocusIn });

    try std.testing.expect(doc.focus(child));
    try std.testing.expectEqual(@as(usize, 1), remover.focus_in);
    try std.testing.expectEqual(@as(usize, 1), counter.focus_in);

    remover.listener = .{ .context = &remover, .key_down = Remover.onKey };
    try child.addEventListener(remover.listener);
    try child.addEventListener(.{ .context = &counter, .key_down = Counter.onKey });
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 1), remover.key);
    try std.testing.expectEqual(@as(usize, 1), counter.key);
}

test "event: focus is cleared during blur and a redirect aborts the pending target" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const a = try doc.createElement(.div);
    const b = try doc.createElement(.div);
    const c = try doc.createElement(.div);
    a.setFocusable(true);
    b.setFocusable(true);
    c.setFocusable(true);
    _ = try root.appendChild(a);
    _ = try root.appendChild(b);
    _ = try root.appendChild(c);
    doc.setRoot(root);

    var a_log = FocusLog{};
    var b_log = FocusLog{};
    var c_log = FocusLog{};
    try a.addEventListener(a_log.listener());
    try b.addEventListener(b_log.listener());
    try c.addEventListener(c_log.listener());

    const Redirect = struct {
        doc: *dom.Document,
        target: *dom.Node,
        seen_active: ?*dom.Node = null,

        fn onBlur(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.seen_active = self.doc.activeElement();
            _ = self.doc.focus(self.target);
        }
    };
    var redirect = Redirect{ .doc = &doc, .target = c };
    try a.addEventListener(.{ .context = &redirect, .blur = Redirect.onBlur });

    try std.testing.expect(doc.focus(a));
    a_log = .{};
    b_log = .{};
    c_log = .{};

    // The blur handler focuses c. B must not receive focus/focusin, and the
    // active element during blur is the root/body fallback.
    try std.testing.expect(!doc.focus(b));
    try std.testing.expectEqual(c, doc.activeElement().?);
    try std.testing.expect(redirect.seen_active == root);
    try std.testing.expectEqual(@as(usize, 1), a_log.blur_count);
    try std.testing.expectEqual(@as(usize, 1), a_log.focus_out_count);
    try std.testing.expectEqual(@as(usize, 0), b_log.focus_count);
    try std.testing.expectEqual(@as(usize, 0), b_log.focus_in_count);
    try std.testing.expectEqual(@as(usize, 1), c_log.focus_count);
    try std.testing.expectEqual(@as(usize, 1), c_log.focus_in_count);
}

test "event: focus and focusin handlers can redirect focus" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const a = try doc.createElement(.div);
    const b = try doc.createElement(.div);
    const c = try doc.createElement(.div);
    a.setFocusable(true);
    b.setFocusable(true);
    c.setFocusable(true);
    _ = try root.appendChild(a);
    _ = try root.appendChild(b);
    _ = try root.appendChild(c);
    doc.setRoot(root);

    var b_log = FocusLog{};
    var c_log = FocusLog{};
    try b.addEventListener(b_log.listener());
    try c.addEventListener(c_log.listener());

    const Redirect = struct {
        doc: *dom.Document,
        target: *dom.Node,

        fn onFocus(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            _ = self.doc.focus(self.target);
        }
    };
    var redirect = Redirect{ .doc = &doc, .target = c };
    try b.addEventListener(.{ .context = &redirect, .focus = Redirect.onFocus });

    try std.testing.expect(doc.focus(a));
    b_log = .{};
    c_log = .{};

    // B receives focus, redirects to c, then loses focus; focusin is not
    // delivered for the aborted transition.
    try std.testing.expect(!doc.focus(b));
    try std.testing.expectEqual(c, doc.activeElement().?);
    try std.testing.expectEqual(@as(usize, 1), b_log.focus_count);
    try std.testing.expectEqual(@as(usize, 1), b_log.blur_count);
    try std.testing.expectEqual(@as(usize, 1), b_log.focus_out_count);
    try std.testing.expectEqual(@as(usize, 0), b_log.focus_in_count);
    try std.testing.expectEqual(@as(usize, 1), c_log.focus_count);
    try std.testing.expectEqual(@as(usize, 1), c_log.focus_in_count);

    try std.testing.expect(b.removeEventListener(.{ .context = &redirect, .focus = Redirect.onFocus }));
    try b.addEventListener(.{ .context = &redirect, .focus_in = Redirect.onFocus });
    try std.testing.expect(!doc.focus(b));
    try std.testing.expectEqual(c, doc.focusedElement().?);
}

test "event: target focus runs capture listeners before bubble listeners" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);

    const Recorder = struct {
        order: *std.ArrayListUnmanaged([2]u8),
        allocator: std.mem.Allocator,

        fn push(self: *@This(), value: []const u8) void {
            self.order.append(self.allocator, .{ value[0], value[1] }) catch {};
        }
        fn bubble1(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.push("b1");
        }
        fn capture(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.push("c2");
        }
        fn bubble3(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.push("b3");
        }
        fn stopCapture(context: ?*anyopaque, event: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.push("s0");
            event.stopPropagation();
        }
    };

    var order: std.ArrayListUnmanaged([2]u8) = .empty;
    defer order.deinit(allocator);
    var recorder = Recorder{ .order = &order, .allocator = allocator };
    try child.addEventListener(.{ .context = &recorder, .focus = Recorder.bubble1 });
    try child.addEventListener(.{ .context = &recorder, .capture = true, .focus = Recorder.capture });
    try child.addEventListener(.{ .context = &recorder, .focus = Recorder.bubble3 });

    try std.testing.expect(doc.focus(child));
    try std.testing.expectEqualSlices([2]u8, &.{ "c2".*, "b1".*, "b3".* }, order.items);

    order.clearRetainingCapacity();
    _ = doc.blur();
    var stopper = Recorder{ .order = &order, .allocator = allocator };
    try child.addEventListener(.{ .context = &stopper, .capture = true, .focus = Recorder.stopCapture });
    try std.testing.expect(doc.focus(child));
    try std.testing.expectEqualSlices([2]u8, &.{ "c2".*, "s0".* }, order.items);
}

const PhaseLog = struct {
    nodes: [16]?*dom.Node = @splat(null),
    phases: [16]Phase = @splat(.target),
    count: usize = 0,

    fn onFocusIn(context: ?*anyopaque, event: *FocusEvent) void {
        const self: *@This() = @ptrCast(@alignCast(context orelse return));
        if (self.count == self.nodes.len) return;
        self.nodes[self.count] = event.current_target;
        self.phases[self.count] = event.phase;
        self.count += 1;
    }
};

test "event: focusin runs capture, target and bubble and honors stopPropagation" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const parent = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(parent);
    _ = try parent.appendChild(child);
    doc.setRoot(root);

    var root_capture = PhaseLog{};
    var parent_capture = PhaseLog{};
    var parent_bubble = PhaseLog{};
    var root_bubble = PhaseLog{};
    try root.addEventListener(.{ .context = &root_capture, .capture = true, .focus_in = PhaseLog.onFocusIn });
    try parent.addEventListener(.{ .context = &parent_capture, .capture = true, .focus_in = PhaseLog.onFocusIn });
    try parent.addEventListener(.{ .context = &parent_bubble, .focus_in = PhaseLog.onFocusIn });
    try root.addEventListener(.{ .context = &root_bubble, .focus_in = PhaseLog.onFocusIn });

    var target_log = PhaseLog{};
    try child.addEventListener(.{ .context = &target_log, .focus_in = PhaseLog.onFocusIn });

    try std.testing.expect(doc.focus(child));
    try std.testing.expectEqual(@as(usize, 1), root_capture.count);
    try std.testing.expectEqual(Phase.capture, root_capture.phases[0]);
    try std.testing.expectEqual(@as(usize, 1), parent_capture.count);
    try std.testing.expectEqual(Phase.capture, parent_capture.phases[0]);
    try std.testing.expectEqual(@as(usize, 1), target_log.count);
    try std.testing.expectEqual(Phase.target, target_log.phases[0]);
    try std.testing.expectEqual(@as(usize, 1), parent_bubble.count);
    try std.testing.expectEqual(Phase.bubble, parent_bubble.phases[0]);
    try std.testing.expectEqual(@as(usize, 1), root_bubble.count);
    try std.testing.expectEqual(Phase.bubble, root_bubble.phases[0]);

    // stopPropagation at the target suppresses the ancestors but not the
    // remaining listeners on the target.
    const Stopper = struct {
        fn onFocusIn(_: ?*anyopaque, event: *FocusEvent) void {
            event.stopPropagation();
        }
    };
    try child.addEventListener(.{ .focus_in = Stopper.onFocusIn });
    var after_stop = PhaseLog{};
    try child.addEventListener(.{ .context = &after_stop, .focus_in = PhaseLog.onFocusIn });
    root_bubble.count = 0;
    parent_bubble.count = 0;
    target_log.count = 0;
    try std.testing.expect(doc.focus(child));
    // Already focused: no event at all.
    try std.testing.expectEqual(@as(usize, 0), target_log.count);

    _ = doc.blur();
    try std.testing.expect(doc.focus(child));
    try std.testing.expectEqual(@as(usize, 1), target_log.count);
    try std.testing.expectEqual(@as(usize, 1), after_stop.count);
    try std.testing.expectEqual(@as(usize, 0), parent_bubble.count);
    try std.testing.expectEqual(@as(usize, 0), root_bubble.count);
}

test "event: focusin path is fixed before dispatch" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const first_parent = try doc.createElement(.div);
    const second_parent = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try first_parent.appendChild(child);
    _ = try root.appendChild(first_parent);
    _ = try root.appendChild(second_parent);
    doc.setRoot(root);

    const Move = struct {
        child: *dom.Node,
        new_parent: *dom.Node,
        fn onFocusIn(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            _ = self.new_parent.appendChild(self.child) catch {};
        }
    };
    var move = Move{ .child = child, .new_parent = second_parent };
    try child.addEventListener(.{ .context = &move, .focus_in = Move.onFocusIn });

    var first_bubble = PhaseLog{};
    var second_bubble = PhaseLog{};
    try first_parent.addEventListener(.{ .context = &first_bubble, .focus_in = PhaseLog.onFocusIn });
    try second_parent.addEventListener(.{ .context = &second_bubble, .focus_in = PhaseLog.onFocusIn });

    try std.testing.expect(doc.focus(child));
    try std.testing.expectEqual(second_parent, child.parent.?);
    try std.testing.expectEqual(@as(usize, 1), first_bubble.count);
    try std.testing.expectEqual(@as(usize, 0), second_bubble.count);

    doc.blur();
    const container = try first_parent.appendChild(try doc.createElement(.div));
    _ = try container.appendChild(child);
    move.child = container;
    try std.testing.expect(doc.focus(child));
    try std.testing.expectEqual(second_parent, container.parent.?);
    try std.testing.expectEqual(@as(usize, 2), first_bubble.count);
    try std.testing.expectEqual(@as(usize, 0), second_bubble.count);
}

test "event: Tab continues from the last pressed tree position" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const first = try doc.createElement(.div);
    const spacer = try doc.createElement(.div);
    const last = try doc.createElement(.div);
    first.setFocusable(true);
    last.setFocusable(true);
    _ = try root.appendChild(first);
    _ = try root.appendChild(spacer);
    _ = try root.appendChild(last);
    doc.setRoot(root);

    // Without a press, Tab starts at the first tab stop.
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(first, doc.activeElement().?);

    _ = doc.blur();
    var down = MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left };
    doc.dispatchMouse(spacer, &down);
    try std.testing.expect(doc.focusedElement() == null);
    try std.testing.expectEqual(spacer, doc.focus_start.?);
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(last, doc.activeElement().?);
}

test "event: hiding the focused element keeps focus, as in the browser" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);

    var keys: usize = 0;
    const Counter = struct {
        fn onKey(context: ?*anyopaque, _: *KeyEvent) void {
            const count: *usize = @ptrCast(@alignCast(context orelse return));
            count.* += 1;
        }
    };
    try child.addEventListener(.{ .context = &keys, .key_down = Counter.onKey });

    try std.testing.expect(doc.focus(child));
    try child.setStyle(.{ .display = .none });
    // Chrome keeps the hidden element focused and continues routing keys to
    // it; only removing the node clears focus.
    try std.testing.expectEqual(child, doc.activeElement().?);
    try std.testing.expect(!canFocus(&doc, child));
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 1), keys);
}

test "event: a blur handler may install the pending target itself" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const a = try doc.createElement(.div);
    const b = try doc.createElement(.div);
    a.setFocusable(true);
    b.setFocusable(true);
    _ = try root.appendChild(a);
    _ = try root.appendChild(b);
    doc.setRoot(root);

    var b_log = FocusLog{};
    try b.addEventListener(b_log.listener());

    const Install = struct {
        doc: *dom.Document,
        target: *dom.Node,
        fn onBlur(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            _ = self.doc.focus(self.target);
        }
    };
    var install = Install{ .doc = &doc, .target = b };
    try a.addEventListener(.{ .context = &install, .blur = Install.onBlur });

    try std.testing.expect(doc.focus(a));
    b_log = .{};
    // The handler already focused b during a's blur, so the outer call
    // succeeds without dispatching focus/focusin a second time.
    try std.testing.expect(doc.focus(b));
    try std.testing.expectEqual(b, doc.activeElement().?);
    try std.testing.expectEqual(@as(usize, 1), b_log.focus_count);
    try std.testing.expectEqual(@as(usize, 1), b_log.focus_in_count);
}

test "focus scope yields at both boundaries without wrapping into another native container" {
    var doc = try ui.Document.init(std.testing.allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    const scope = try doc.createElement(.div);
    const first = try doc.createElement(.div);
    const last = try doc.createElement(.div);
    const adjacent = try doc.createElement(.div);
    for ([_]*ui.Node{ first, last, adjacent }) |node| node.setFocusable(true);
    _ = try scope.appendChild(first);
    _ = try scope.appendChild(last);
    _ = try root.appendChild(scope);
    _ = try root.appendChild(adjacent);
    doc.setRoot(root);
    try std.testing.expect(doc.moveFocusWithin(scope, .forward));
    try std.testing.expectEqual(first, doc.activeElement().?);
    var forward: ui.KeyEvent = .{ .key = .tab };
    try std.testing.expect(doc.dispatchEventInFocusScope(&forward, scope));
    try std.testing.expectEqual(last, doc.activeElement().?);
    try std.testing.expect(!doc.dispatchEventInFocusScope(&forward, scope));
    try std.testing.expectEqual(last, doc.activeElement().?);
    // The enclosing owner can now advance to the adjacent container.
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(adjacent, doc.activeElement().?);
    try std.testing.expect(doc.moveFocusWithin(scope, .backward));
    try std.testing.expectEqual(last, doc.activeElement().?);
    var backward: ui.KeyEvent = .{ .key = .backtab };
    try std.testing.expect(doc.dispatchEventInFocusScope(&backward, scope));
    try std.testing.expectEqual(first, doc.activeElement().?);
    try std.testing.expect(!doc.dispatchEventInFocusScope(&backward, scope));
    try std.testing.expectEqual(first, doc.activeElement().?);
}

test "event: focus traversal respects visibility override and display none subtrees" {
    var doc = try ui.Document.init(std.testing.allocator, .{ .cols = 20, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const hidden_branch = try doc.createElement(.div);
    try hidden_branch.setStyle(.{ .visibility = .hidden });
    const invisible_leaf = try doc.createElement(.div);
    invisible_leaf.setFocusable(true);
    const visible_override = try doc.createElement(.div);
    visible_override.setFocusable(true);
    try visible_override.setStyle(.{ .visibility = .visible });
    _ = try hidden_branch.appendChild(invisible_leaf);
    _ = try hidden_branch.appendChild(visible_override);

    const none_branch = try doc.createElement(.div);
    try none_branch.setStyle(.{ .display = .none });
    const none_leaf = try doc.createElement(.div);
    none_leaf.setFocusable(true);
    try none_leaf.setStyle(.{ .visibility = .visible });
    _ = try none_branch.appendChild(none_leaf);

    const trailing = try doc.createElement(.div);
    trailing.setFocusable(true);

    _ = try root.appendChild(hidden_branch);
    _ = try root.appendChild(none_branch);
    _ = try root.appendChild(trailing);
    doc.setRoot(root);

    try std.testing.expect(!doc.focus(invisible_leaf));
    try std.testing.expect(!doc.focus(none_leaf));
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(visible_override, doc.activeElement().?);
    try std.testing.expect(doc.moveFocus(.forward));
    try std.testing.expectEqual(trailing, doc.activeElement().?);
    try std.testing.expect(doc.moveFocus(.backward));
    try std.testing.expectEqual(visible_override, doc.activeElement().?);
}

test "event: keyboard events are browser-shaped" {
    const keyboardEventFor = ui.event.keyboardEventFor;

    const lower_j = keyboardEventFor(.{ .text = "j" }, .{});
    try std.testing.expectEqualStrings("j", lower_j.key);
    try std.testing.expectEqualStrings("KeyJ", lower_j.code);
    try std.testing.expectEqual(@as(u32, 74), lower_j.key_code);
    try std.testing.expectEqual(@as(u32, 74), lower_j.which);
    try std.testing.expectEqual(@as(u32, 0), lower_j.char_code);
    try std.testing.expect(!lower_j.shift_key);

    const upper_j = keyboardEventFor(.{ .text = "J" }, .{});
    try std.testing.expectEqualStrings("KeyJ", upper_j.code);
    try std.testing.expectEqual(@as(u32, 74), upper_j.key_code);
    try std.testing.expect(upper_j.shift_key);

    const slash = keyboardEventFor(.{ .text = "/" }, .{});
    try std.testing.expectEqualStrings("Slash", slash.code);
    try std.testing.expectEqual(@as(u32, 191), slash.key_code);
    try std.testing.expect(!slash.shift_key);

    const question = keyboardEventFor(.{ .text = "?" }, .{});
    try std.testing.expectEqualStrings("Slash", question.code);
    try std.testing.expectEqual(@as(u32, 191), question.key_code);
    try std.testing.expect(question.shift_key);

    const up = keyboardEventFor(.up, .{});
    try std.testing.expectEqualStrings("ArrowUp", up.key);
    try std.testing.expectEqualStrings("ArrowUp", up.code);
    try std.testing.expectEqual(@as(u32, 38), up.key_code);

    const backtab = keyboardEventFor(.backtab, .{});
    try std.testing.expectEqualStrings("Tab", backtab.key);
    try std.testing.expectEqual(@as(u32, 9), backtab.key_code);
    try std.testing.expect(backtab.shift_key);

    const ctrl_j = keyboardEventFor(.{ .char = 'j' }, .{ .ctrl = true });
    try std.testing.expectEqualStrings("j", ctrl_j.key);
    try std.testing.expectEqual(@as(u32, 74), ctrl_j.key_code);
    try std.testing.expect(ctrl_j.ctrl_key);

    const key_event = KeyEvent{ .key = .enter, .mods = .{ .shift = true } };
    const enter = key_event.asKeyboardEvent();
    try std.testing.expectEqualStrings("Enter", enter.key);
    try std.testing.expect(enter.shift_key);
}

const OracleNode = struct {
    node: *dom.Node,
    tab_index: i32,
    order: usize,
    is_stop: bool,
};

fn oracleCollect(doc: *const dom.Document, node: *dom.Node, list: *std.ArrayList(OracleNode), allocator: std.mem.Allocator) !void {
    if (node.isElement()) {
        const tab_idx = node.tabIndex();
        const is_stop = tab_idx >= 0 and canFocus(doc, node);
        try list.append(allocator, .{
            .node = node,
            .tab_index = tab_idx,
            .order = list.items.len,
            .is_stop = is_stop,
        });
    }
    var child = node.firstChild();
    while (child) |c| : (child = c.next) {
        if (c.isElement()) try oracleCollect(doc, c, list, allocator);
    }
}

fn oracleBefore(a: OracleNode, b: OracleNode) bool {
    const a_pos = a.tab_index > 0;
    const b_pos = b.tab_index > 0;
    if (a_pos != b_pos) return a_pos;
    if (a_pos and a.tab_index != b.tab_index) return a.tab_index < b.tab_index;
    return a.order < b.order;
}

fn oracleExpectedTarget(
    doc: *const dom.Document,
    root: *dom.Node,
    direction: ui.FocusDirection,
    wrap: bool,
    use_start: bool,
    allocator: std.mem.Allocator,
) !?*dom.Node {
    var nodes: std.ArrayList(OracleNode) = .empty;
    defer nodes.deinit(allocator);
    try oracleCollect(doc, root, &nodes, allocator);

    const forward = direction == .forward;
    const current = doc.active_element;
    const start_node = if (use_start) current orelse doc.focus_start else null;
    var start_info: ?OracleNode = null;
    if (start_node) |wanted| {
        for (nodes.items) |item| {
            if (item.node == wanted) {
                start_info = item;
                break;
            }
        }
    }

    var edge: ?OracleNode = null;
    var chosen: ?OracleNode = null;
    var dom_chosen: ?OracleNode = null;
    for (nodes.items) |item| {
        if (!item.is_stop) continue;
        if (edge == null or (if (forward) oracleBefore(item, edge.?) else oracleBefore(edge.?, item))) {
            edge = item;
        }
        if (start_info) |start| {
            if (start.is_stop) {
                if (item.node == current) continue;
                const past = if (forward) oracleBefore(start, item) else oracleBefore(item, start);
                if (past) {
                    if (chosen == null or (if (forward) oracleBefore(item, chosen.?) else oracleBefore(chosen.?, item))) {
                        chosen = item;
                    }
                }
            } else {
                if (item.node == start.node) continue;
                const after = if (forward) start.order < item.order else item.order < start.order;
                if (!after) continue;
                if (dom_chosen == null or (if (forward) item.order < dom_chosen.?.order else item.order > dom_chosen.?.order)) {
                    dom_chosen = item;
                }
            }
        }
    }

    const picked = if (start_info) |start|
        (if (start.is_stop) chosen else dom_chosen) orelse (if (wrap) edge else null)
    else
        edge;
    return if (picked) |p| p.node else null;
}

test "event: Tab focus traversal matches naive reference oracle across mixed tabindex, visibility, details and scopes" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 10 });
    defer doc.deinit();

    const Class = enum(u16) { hidden_cls };
    _ = try doc.registerSheet(.{ .styles = &.{.{ .display = .none }} });

    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const a_zero = try root.appendChild(try doc.createElement(.div));
    a_zero.setFocusable(true);

    const a_pos2 = try root.appendChild(try doc.createElement(.div));
    a_pos2.setFocusable(true);
    try a_pos2.setTabIndex(2);

    const a_neg = try root.appendChild(try doc.createElement(.div));
    a_neg.setFocusable(true);
    try a_neg.setTabIndex(-1);

    const plain = try root.appendChild(try doc.createElement(.div));

    // Sub-scope with nested visibility, display:none (inline + class), details/summary, positive & zero tabindex.
    const scope = try root.appendChild(try doc.createElement(.div));

    const s_zero1 = try scope.appendChild(try doc.createElement(.div));
    s_zero1.setFocusable(true);

    const vis_hidden = try scope.appendChild(try doc.createElement(.div));
    try vis_hidden.setStyle(.{ .visibility = .hidden });
    const vis_invis = try vis_hidden.appendChild(try doc.createElement(.div));
    vis_invis.setFocusable(true);
    const vis_child_wrap = try vis_hidden.appendChild(try doc.createElement(.div));
    const vis_override = try vis_child_wrap.appendChild(try doc.createElement(.div));
    vis_override.setFocusable(true);
    try vis_override.setStyle(.{ .visibility = .visible });

    const disp_none_inline = try scope.appendChild(try doc.createElement(.div));
    try disp_none_inline.setStyle(.{ .display = .none });
    const none_child = try disp_none_inline.appendChild(try doc.createElement(.div));
    none_child.setFocusable(true);

    const disp_none_cls = try scope.appendChild(try doc.createElement(.div));
    try disp_none_cls.addClass(Class.hidden_cls);
    const none_cls_child = try disp_none_cls.appendChild(try doc.createElement(.div));
    none_cls_child.setFocusable(true);

    const closed_details = try scope.appendChild(try doc.createElement(.details));
    const first_summary = try closed_details.appendChild(try doc.createElement(.summary));
    const second_summary = try closed_details.appendChild(try doc.createElement(.summary));
    const closed_body = try closed_details.appendChild(try doc.createElement(.div));
    closed_body.setFocusable(true);

    const open_details = try scope.appendChild(try doc.createElement(.details));
    try open_details.setAttribute("open", "");
    const open_summary = try open_details.appendChild(try doc.createElement(.summary));
    const open_body = try open_details.appendChild(try doc.createElement(.div));
    open_body.setFocusable(true);

    const s_pos1 = try scope.appendChild(try doc.createElement(.div));
    s_pos1.setFocusable(true);
    try s_pos1.setTabIndex(1);

    const s_pos200 = try scope.appendChild(try doc.createElement(.div));
    s_pos200.setFocusable(true);
    try s_pos200.setTabIndex(200);

    const s_zero2 = try scope.appendChild(try doc.createElement(.div));
    s_zero2.setFocusable(true);

    const trailing_pos2 = try root.appendChild(try doc.createElement(.div));
    trailing_pos2.setFocusable(true);
    try trailing_pos2.setTabIndex(2);

    const trailing_zero = try root.appendChild(try doc.createElement(.div));
    trailing_zero.setFocusable(true);

    const all_nodes = [_]?*dom.Node{
        null,         root,          a_zero,         a_pos2,        a_neg,
        plain,        scope,         s_zero1,        vis_hidden,    vis_invis,
        vis_override, none_child,    none_cls_child, first_summary, second_summary,
        closed_body,  open_summary,  open_body,      s_pos1,        s_pos200,
        s_zero2,      trailing_pos2, trailing_zero,
    };

    const directions = [_]ui.FocusDirection{ .forward, .backward };

    // Exhaustively check full-document moveFocus (wrap=true) from every node as active_element and as focus_start.
    for (all_nodes) |start_node| {
        for (directions) |dir| {
            // Case A: start_node as active_element (even if hidden/non-focusable, matching browser hiding active element).
            doc.active_element = start_node;
            doc.focus_start = null;
            const expected_a = try oracleExpectedTarget(&doc, root, dir, true, true, allocator);
            const moved_a = doc.moveFocus(dir);
            try std.testing.expectEqual(expected_a != null, moved_a);
            if (expected_a) |exp| try std.testing.expectEqual(exp, doc.active_element.?);

            // Case B: start_node as focus_start with no active_element.
            doc.active_element = null;
            doc.focus_start = start_node;
            const expected_b = try oracleExpectedTarget(&doc, root, dir, true, true, allocator);
            const moved_b = doc.moveFocus(dir);
            try std.testing.expectEqual(expected_b != null, moved_b);
            if (expected_b) |exp| try std.testing.expectEqual(exp, doc.active_element.?);

            // Case C: non-wrapping moveFocusWithin(scope).
            doc.active_element = start_node;
            doc.focus_start = null;
            const expected_c = try oracleExpectedTarget(&doc, scope, dir, false, true, allocator);
            const moved_c = doc.moveFocusWithin(scope, dir);
            try std.testing.expectEqual(expected_c != null, moved_c);
            if (expected_c) |exp| try std.testing.expectEqual(exp, doc.active_element.?);
        }
    }

    // Also verify focusScopeEdge (use_start = false).
    for (directions) |dir| {
        doc.active_element = trailing_zero;
        doc.focus_start = a_zero;
        const expected = try oracleExpectedTarget(&doc, scope, dir, false, false, allocator);
        try std.testing.expect(doc.focusScopeEdge(scope, dir));
        try std.testing.expectEqual(expected.?, doc.active_element.?);
    }
}

test "event: capture dynamically adding descendant listener, removing last listener, deep tree and focus_out hide" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const mid = try doc.createElement(.div);
    const leaf = try doc.createElement(.div);
    _ = try root.appendChild(mid);
    _ = try mid.appendChild(leaf);
    doc.setRoot(root);

    // 1. Capture listener on root dynamically attaches capture & bubble listeners to mid (which had 0 listeners).
    const Dynamic = struct {
        target: *dom.Node,
        cap_hits: usize = 0,
        bub_hits: usize = 0,

        fn onRootCapture(ctx: ?*anyopaque, _: *MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.target.addEventListener(.{ .context = self, .capture = true, .mouse_move = onMidCapture }) catch unreachable;
            self.target.addEventListener(.{ .context = self, .capture = false, .mouse_move = onMidBubble }) catch unreachable;
        }
        fn onMidCapture(ctx: ?*anyopaque, _: *MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.cap_hits += 1;
        }
        fn onMidBubble(ctx: ?*anyopaque, _: *MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.bub_hits += 1;
        }
    };
    var dyn = Dynamic{ .target = mid };
    const root_listener = Listener{ .context = &dyn, .capture = true, .mouse_move = Dynamic.onRootCapture };
    try root.addEventListener(root_listener);
    var mv = MouseEvent{ .kind = .move, .x = 0, .y = 0 };
    doc.dispatchMouse(leaf, &mv);
    try std.testing.expectEqual(@as(usize, 1), dyn.cap_hits);
    try std.testing.expectEqual(@as(usize, 1), dyn.bub_hits);

    // 2. Removing all capture listeners & destroying a node with capture listeners keeps counts consistent.
    try std.testing.expect(root.removeEventListener(root_listener));
    mid.remove();
    const fresh = try root.appendChild(try doc.createElement(.div));
    const Counter = struct {
        hits: usize = 0,
        fn onMove(ctx: ?*anyopaque, _: *MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.hits += 1;
        }
        fn onKey(ctx: ?*anyopaque, _: *KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.hits += 1;
        }
        fn onFocusIn(ctx: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.hits += 1;
        }
    };
    var counter = Counter{};
    try root.addEventListener(.{ .context = &counter, .capture = true, .mouse_move = Counter.onMove, .key_down = Counter.onKey, .focus_in = Counter.onFocusIn });
    doc.dispatchMouse(fresh, &mv);
    try std.testing.expectEqual(@as(usize, 1), counter.hits);

    // 3. Deep chain (> 64 levels) exercises fallback paths for capture, bubble, focusin and commonInclusiveAncestor.
    var deep = fresh;
    var depth_15: *dom.Node = fresh;
    for (0..80) |i| {
        const next = try deep.appendChild(try doc.createElement(.div));
        if (i == 15) depth_15 = next;
        deep = next;
    }
    const side_branch = try depth_15.appendChild(try doc.createElement(.div));
    deep.setFocusable(true);
    try deep.addEventListener(.{ .context = &counter, .mouse_move = Counter.onMove, .key_down = Counter.onKey });
    doc.dispatchMouse(deep, &mv);
    try std.testing.expectEqual(@as(usize, 3), counter.hits);
    try std.testing.expect(doc.focus(deep));
    try std.testing.expectEqual(@as(usize, 4), counter.hits);
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 6), counter.hits);

    try std.testing.expectEqual(depth_15, ui.event.commonInclusiveAncestor(deep, side_branch).?);
    try std.testing.expectEqual(depth_15, ui.event.commonInclusiveAncestor(side_branch, deep).?);
    try std.testing.expectEqual(deep, ui.event.commonInclusiveAncestor(deep, deep).?);

    // 4. focus_out capture listener on ancestor hiding the pending focus target aborts focus().
    const Hider = struct {
        target: *dom.Node,
        fn onFocusOut(ctx: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.target.setStyle(.{ .display = .none }) catch unreachable;
        }
    };
    const next_target = try root.appendChild(try doc.createElement(.div));
    next_target.setFocusable(true);
    var hider = Hider{ .target = next_target };
    try root.addEventListener(.{ .context = &hider, .capture = true, .focus_out = Hider.onFocusOut });
    try std.testing.expect(!doc.focus(next_target));
    try std.testing.expect(doc.focusedElement() == null);
}

test "mouse capture targets an element across viewport boundaries and releases on up or removal" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 30, .rows = 8 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const child = try root.appendChild(try doc.createElement(.div));
    _ = child.retain();
    defer child.release();
    const drop_target = try root.appendChild(try doc.createElement(.div));
    try drop_target.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 5 },
        .height = .{ .cells = 2 },
    });
    try child.setPointerCapture();
    try std.testing.expect(child.hasPointerCapture());
    // Capture retargets the mouse event, not hit testing. A listener can still
    // find the drop target under the pointer and motion outside the viewport
    // must not change that.
    try std.testing.expectEqual(drop_target, (try window.elementFromPoint(3, 2)).?);
    var captured: MouseEvent = .{ .kind = .move, .x = 3, .y = 2 };
    _ = try window.dispatchMouseAt(&captured);
    try std.testing.expect(captured.target == child);
    try std.testing.expectEqual(drop_target, (try window.elementFromPoint(3, 2)).?);
    try window.paintFrame();
    try std.testing.expect(child.hasPointerCapture());
    try std.testing.expectEqual(drop_target, (try window.elementFromPoint(3, 2)).?);
    root.releasePointerCapture();
    var move: MouseEvent = .{ .kind = .move, .x = 200, .y = 30 };
    _ = try window.dispatchMouseAt(&move);
    try std.testing.expect(move.target == child);
    try std.testing.expect(try window.elementFromPoint(move.x, move.y) == null);
    var up: MouseEvent = .{ .kind = .up, .button = .left, .x = 200, .y = 30 };
    _ = try window.dispatchMouseAt(&up);
    try std.testing.expect(up.target == child);
    try std.testing.expect(!child.hasPointerCapture());
    try child.setPointerCapture();
    child.remove();
    try std.testing.expect(!child.hasPointerCapture());
    try std.testing.expectError(error.InvalidState, child.setPointerCapture());
}

test "event: document and window key listeners participate in capture and bubble order" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 12, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);
    try std.testing.expect(doc.focus(child));

    const Recorder = struct {
        log: *std.ArrayList(u8),
        tag: u8,
        fn record(context: ?*anyopaque, _: *KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.log.append(std.testing.allocator, self.tag) catch {};
        }
    };
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(allocator);
    var window_capture = Recorder{ .log = &log, .tag = 'W' };
    var document_capture = Recorder{ .log = &log, .tag = 'D' };
    var root_capture = Recorder{ .log = &log, .tag = 'R' };
    var target = Recorder{ .log = &log, .tag = 'T' };
    var document_bubble = Recorder{ .log = &log, .tag = 'd' };
    var window_bubble = Recorder{ .log = &log, .tag = 'w' };
    try window.addEventListener(.{ .context = &window_capture, .capture = true, .key_down = Recorder.record });
    try doc.addEventListener(.{ .context = &document_capture, .capture = true, .key_down = Recorder.record });
    try root.addEventListener(.{ .context = &root_capture, .capture = true, .key_down = Recorder.record });
    try child.addEventListener(.{ .context = &target, .key_down = Recorder.record });
    try doc.addEventListener(.{ .context = &document_bubble, .key_down = Recorder.record });
    try window.addEventListener(.{ .context = &window_bubble, .key_down = Recorder.record });
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqualStrings("WDRTdw", log.items);

    log.clearRetainingCapacity();
    try std.testing.expect(window.removeEventListener(.{ .context = &window_capture, .capture = true, .key_down = Recorder.record }));
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqualStrings("DRTdw", log.items);
}

test "event: document and window mouse listeners participate in capture and bubble order" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 12, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    _ = try root.appendChild(child);
    doc.setRoot(root);

    const Recorder = struct {
        log: *std.ArrayList(u8),
        tag: u8,
        fn record(context: ?*anyopaque, _: *MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.log.append(std.testing.allocator, self.tag) catch {};
        }
    };
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(allocator);
    var window_capture = Recorder{ .log = &log, .tag = 'W' };
    var document_capture = Recorder{ .log = &log, .tag = 'D' };
    var root_capture = Recorder{ .log = &log, .tag = 'R' };
    var target = Recorder{ .log = &log, .tag = 'T' };
    var document_bubble = Recorder{ .log = &log, .tag = 'd' };
    var window_bubble = Recorder{ .log = &log, .tag = 'w' };
    try window.addEventListener(.{ .context = &window_capture, .capture = true, .mouse_down = Recorder.record });
    try doc.addEventListener(.{ .context = &document_capture, .capture = true, .mouse_down = Recorder.record });
    try root.addEventListener(.{ .context = &root_capture, .capture = true, .mouse_down = Recorder.record });
    try child.addEventListener(.{ .context = &target, .mouse_down = Recorder.record });
    try doc.addEventListener(.{ .context = &document_bubble, .mouse_down = Recorder.record });
    try window.addEventListener(.{ .context = &window_bubble, .mouse_down = Recorder.record });
    var down = MouseEvent{ .kind = .down, .button = .left, .x = 1, .y = 1 };
    doc.dispatchMouse(child, &down);
    try std.testing.expectEqualStrings("WDRTdw", log.items);
}

test "event: document and window focusin listeners participate in capture and bubble order" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 12, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);

    const Recorder = struct {
        log: *std.ArrayList(u8),
        tag: u8,
        fn record(context: ?*anyopaque, _: *FocusEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.log.append(std.testing.allocator, self.tag) catch {};
        }
    };
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(allocator);
    var window_capture = Recorder{ .log = &log, .tag = 'W' };
    var document_capture = Recorder{ .log = &log, .tag = 'D' };
    var target = Recorder{ .log = &log, .tag = 'T' };
    var document_bubble = Recorder{ .log = &log, .tag = 'd' };
    var window_bubble = Recorder{ .log = &log, .tag = 'w' };
    try window.addEventListener(.{ .context = &window_capture, .capture = true, .focus_in = Recorder.record });
    try doc.addEventListener(.{ .context = &document_capture, .capture = true, .focus_in = Recorder.record });
    try child.addEventListener(.{ .context = &target, .focus_in = Recorder.record });
    try doc.addEventListener(.{ .context = &document_bubble, .focus_in = Recorder.record });
    try window.addEventListener(.{ .context = &window_bubble, .focus_in = Recorder.record });
    try std.testing.expect(doc.focus(child));
    try std.testing.expectEqualStrings("WDTdw", log.items);
}

test "event: a document listener added during dispatch waits for the next event" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 12, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);
    try std.testing.expect(doc.focus(child));

    const State = struct {
        did_add: bool = false,
        added_calls: usize = 0,
        first_calls: usize = 0,
        doc: *ui.Document = undefined,
        fn added(context: ?*anyopaque, _: *KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.added_calls += 1;
        }
        fn first(context: ?*anyopaque, _: *KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.first_calls += 1;
            if (self.did_add) return;
            self.did_add = true;
            self.doc.addEventListener(.{ .context = self, .key_down = @This().added }) catch {};
        }
    };
    var state = State{ .doc = doc };
    try doc.addEventListener(.{ .context = &state, .key_down = State.first });
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 1), state.first_calls);
    try std.testing.expectEqual(@as(usize, 0), state.added_calls);
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 2), state.first_calls);
    try std.testing.expectEqual(@as(usize, 1), state.added_calls);
}

test "event: document listeners survive Document.clear" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    var calls: usize = 0;
    try doc.addEventListener(.{ .context = &calls, .key_down = struct {
        fn count(context: ?*anyopaque, _: *KeyEvent) void {
            const value: *usize = @ptrCast(@alignCast(context.?));
            value.* += 1;
        }
    }.count });
    doc.clear();
    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);
    try std.testing.expect(doc.focus(child));
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 1), calls);
}

test "mouse boundary events use both paths, skip shared ancestors and precede motion" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 30, .rows = 8 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const a = try root.appendChild(try doc.createElement(.div));
    const b = try root.appendChild(try doc.createElement(.div));
    const left = try a.appendChild(try doc.createElement(.div));
    const right = try b.appendChild(try doc.createElement(.div));
    const Log = struct {
        calls: [32]u8 = undefined,
        len: usize = 0,
        related: ?*dom.Node = null,
        fn log(ctx: ?*anyopaque, event: *MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls[self.len] = if (event.boundary) |kind| switch (kind) {
                .out => if (event.phase == .bubble) 'O' else 'o',
                .over => if (event.phase == .bubble) 'V' else 'v',
                .leave => 'l',
                .enter => 'e',
            } else 'm';
            self.len += 1;
            if (event.boundary == .enter) self.related = event.related_target;
        }
    };
    var log = Log{};
    for ([_]*dom.Node{ root, a, b, left, right }) |node| {
        try node.addEventListener(.{ .context = &log, .mouse_enter = Log.log, .mouse_leave = Log.log, .mouse_out = Log.log, .mouse_over = Log.log });
    }
    try root.addEventListener(.{ .context = &log, .mouse_move = Log.log });
    var move: MouseEvent = .{ .kind = .move };
    doc.dispatchMouse(left, &move);
    try std.testing.expectEqualStrings("vVVeeem", log.calls[0..log.len]);
    log.len = 0;
    doc.dispatchMouse(right, &move);
    try std.testing.expectEqualStrings("oOOllvVVeem", log.calls[0..log.len]);
    try std.testing.expectEqual(left, log.related.?);
    log.len = 0;
    doc.dispatchMouse(right, &move);
    try std.testing.expectEqualStrings("m", log.calls[0..log.len]);
    log.len = 0;
    move.x = 31;
    try std.testing.expect(try window.dispatchMouseAt(&move));
    try std.testing.expectEqualStrings("oOOlll", log.calls[0..log.len]);
    try std.testing.expect(doc.hoverTarget() == null);
}

test "mouse boundary callbacks can remove the incoming target before motion" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 30, .rows = 8 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const a = try root.appendChild(try doc.createElement(.div));
    const b = try root.appendChild(try doc.createElement(.div));
    const Actions = struct {
        fn remove(_: ?*anyopaque, event: *MouseEvent) void {
            event.related_target.?.remove();
        }
        fn moved(ctx: ?*anyopaque, _: *MouseEvent) void {
            const seen: *bool = @ptrCast(@alignCast(ctx.?));
            seen.* = true;
        }
    };
    var seen = false;
    try a.addEventListener(.{ .mouse_out = Actions.remove });
    try b.addEventListener(.{ .context = &seen, .mouse_move = Actions.moved });
    var move: MouseEvent = .{ .kind = .move };
    doc.dispatchMouse(a, &move);
    doc.dispatchMouse(b, &move);
    try std.testing.expect(!seen);
    try std.testing.expect(move.target == null);
    try std.testing.expect(doc.hoverTarget() == null);
}

test "window captures mouse leave without a target listener and can reset the document" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 12, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const old = try root.appendChild(try doc.createElement(.div));
    const next = try root.appendChild(try doc.createElement(.div));
    const Actions = struct {
        fn clear(ctx: ?*anyopaque, event: *MouseEvent) void {
            const seen: *bool = @ptrCast(@alignCast(ctx.?));
            seen.* = event.phase == .capture;
            event.document.?.clear();
        }
    };
    var seen = false;
    try doc.addWindowEventListener(.{ .capture = true, .context = &seen, .mouse_leave = Actions.clear });
    var move: MouseEvent = .{ .kind = .move };
    doc.dispatchMouse(old, &move);
    doc.dispatchMouse(next, &move);
    try std.testing.expect(seen);
    try std.testing.expect(move.target == null);
    try std.testing.expect(doc.hoverTarget() == null);
}
