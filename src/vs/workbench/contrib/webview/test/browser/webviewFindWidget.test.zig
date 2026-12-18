// Port of `src/vs/workbench/contrib/webview/test/browser/webviewFindWidget.test.ts`.
//
// Terminal adaptation. The terminal InputBox has no browser IME composition
// session, so the upstream composition cases are exercised through ordinary
// text input: updates run the delegate search without stealing focus from the
// input, and a delivered find result restores focus without moving it to a
// button. The widget is mounted on a real `ui.Window` document so focus,
// key capture and hide/focus handoff use the same path as the workbench.
const std = @import("std");
const ui = @import("ui");
const webview_find = @import("../../browser/webviewFindWidget.zig");
const simple = @import("../../../codeEditor/browser/find/simpleFindWidget.zig");

const DelegateState = struct {
    updates: std.ArrayList([]u8) = .empty,
    find_values: std.ArrayList(FindCall) = .empty,
    stop_calls: usize = 0,
    last_stop_keep: bool = false,
    focus_calls: usize = 0,
    change_events: usize = 0,
    allocator: std.mem.Allocator,

    const FindCall = struct { value: []u8, previous: bool };

    fn deinit(self: *DelegateState) void {
        for (self.updates.items) |value| self.allocator.free(value);
        self.updates.deinit(self.allocator);
        for (self.find_values.items) |call| self.allocator.free(call.value);
        self.find_values.deinit(self.allocator);
    }

    fn delegate(self: *DelegateState) webview_find.WebviewFindDelegate {
        return .{
            .context = self,
            .check_ime_completion_state = true,
            .find = find,
            .update_find = updateFind,
            .stop_find = stopFind,
            .focus = focus,
        };
    }

    fn find(context: *anyopaque, value: []const u8, previous: bool) void {
        const self: *DelegateState = @ptrCast(@alignCast(context));
        const copy = self.allocator.dupe(u8, value) catch return;
        self.find_values.append(self.allocator, .{ .value = copy, .previous = previous }) catch {
            self.allocator.free(copy);
        };
    }

    fn updateFind(context: *anyopaque, value: []const u8) void {
        const self: *DelegateState = @ptrCast(@alignCast(context));
        const copy = self.allocator.dupe(u8, value) catch return;
        self.updates.append(self.allocator, copy) catch self.allocator.free(copy);
    }

    fn stopFind(context: *anyopaque, keep_selection: bool) void {
        const self: *DelegateState = @ptrCast(@alignCast(context));
        self.stop_calls += 1;
        self.last_stop_keep = keep_selection;
    }

    fn focus(context: *anyopaque) void {
        const self: *DelegateState = @ptrCast(@alignCast(context));
        self.focus_calls += 1;
    }
};

const EventState = struct {
    changes: usize = 0,
    fn changed(context: *anyopaque) void {
        const self: *EventState = @ptrCast(@alignCast(context));
        self.changes += 1;
    }
};

fn typeText(doc: *ui.Document, text: []const u8) void {
    var key = ui.KeyEvent{ .key = .{ .text = text } };
    _ = ui.event.dispatchEventInFocusScope(doc, &key, null);
}

test "WebviewFindWidget: text input updates search and keeps focus in the input" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    var delegate_state = DelegateState{ .allocator = allocator };
    defer delegate_state.deinit();
    var event_state = EventState{};
    const widget = try webview_find.WebviewFindWidget.init(allocator, delegate_state.delegate(), .{
        .context = &event_state,
        .changed = EventState.changed,
    }, simple.Theme.dark());
    defer widget.deinit();
    try widget.mount(root);
    widget.layout(40);
    widget.reveal(null, false);
    widget.focusFindBox();
    try std.testing.expect(widget.isVisible());
    try std.testing.expect(widget.isFocused());
    const input_node = widget.focusInputNode().?;
    try std.testing.expectEqual(input_node, doc.focusedElement());
    try std.testing.expect(event_state.changes > 0);

    typeText(doc, "안");
    try std.testing.expectEqual(@as(usize, 1), delegate_state.updates.items.len);
    try std.testing.expectEqualStrings("안", delegate_state.updates.items[0]);
    try std.testing.expectEqual(input_node, doc.focusedElement());

    widget.setHasFindResult(true);
    try std.testing.expectEqual(input_node, doc.focusedElement());
    try std.testing.expect(widget.base.found_match);
}

test "WebviewFindWidget: navigation keys call the delegate and Escape hides and restores focus" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    var delegate_state = DelegateState{ .allocator = allocator };
    defer delegate_state.deinit();
    var event_state = EventState{};
    const widget = try webview_find.WebviewFindWidget.init(allocator, delegate_state.delegate(), .{
        .context = &event_state,
        .changed = EventState.changed,
    }, simple.Theme.dark());
    defer widget.deinit();
    try widget.mount(root);
    widget.layout(40);
    widget.reveal(null, false);
    widget.focusFindBox();
    typeText(doc, "hello");
    widget.setHasFindResult(true);

    var enter = ui.KeyEvent{ .key = .enter };
    _ = ui.event.dispatchEventInFocusScope(doc, &enter, null);
    try std.testing.expectEqual(@as(usize, 1), delegate_state.find_values.items.len);
    try std.testing.expectEqualStrings("hello", delegate_state.find_values.items[0].value);
    try std.testing.expect(!delegate_state.find_values.items[0].previous);

    var shift_enter = ui.KeyEvent{ .key = .enter, .mods = .{ .shift = true } };
    _ = ui.event.dispatchEventInFocusScope(doc, &shift_enter, null);
    try std.testing.expectEqual(@as(usize, 2), delegate_state.find_values.items.len);
    try std.testing.expect(delegate_state.find_values.items[1].previous);

    var escape = ui.KeyEvent{ .key = .escape };
    _ = ui.event.dispatchEventInFocusScope(doc, &escape, null);
    try std.testing.expect(!widget.isVisible());
    try std.testing.expectEqual(@as(usize, 1), delegate_state.stop_calls);
    try std.testing.expect(delegate_state.last_stop_keep);
    try std.testing.expectEqual(@as(usize, 1), delegate_state.focus_calls);
}

test "WebviewFindWidget: emptying the input stops find and empty values do not navigate" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    var delegate_state = DelegateState{ .allocator = allocator };
    defer delegate_state.deinit();
    var event_state = EventState{};
    const widget = try webview_find.WebviewFindWidget.init(allocator, delegate_state.delegate(), .{
        .context = &event_state,
        .changed = EventState.changed,
    }, simple.Theme.dark());
    defer widget.deinit();
    try widget.mount(root);
    widget.layout(40);
    widget.reveal(null, false);
    widget.focusFindBox();

    widget.find(false);
    try std.testing.expectEqual(@as(usize, 0), delegate_state.find_values.items.len);
    typeText(doc, "x");
    var backspace = ui.KeyEvent{ .key = .backspace };
    _ = ui.event.dispatchEventInFocusScope(doc, &backspace, null);
    try std.testing.expectEqual(@as(usize, 1), delegate_state.stop_calls);
    try std.testing.expect(!delegate_state.last_stop_keep);
}
