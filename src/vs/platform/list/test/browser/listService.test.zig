// Tests of the port of ListService in src/vs/platform/list/browser/listService.ts.
const std = @import("std");
const mod = @import("../../browser/listService.zig");

const NoopList = struct {
    selected: bool = false,
    focus: mod.ListFocus,

    fn init(allocator: std.mem.Allocator, selected: bool) NoopList {
        return .{ .selected = selected, .focus = mod.ListFocus.init(allocator) };
    }

    fn deinit(self: *NoopList) void {
        self.focus.deinit();
    }

    fn run(_: *anyopaque, _: mod.Navigation) !void {}

    fn hasSelection(context: *anyopaque) bool {
        const self: *NoopList = @ptrCast(@alignCast(context));
        return self.selected;
    }
};

test "ListService remembers last focused list across blur and forgets disposed widget" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = mod.ListFocus.init(std.testing.allocator);
    defer first.deinit();
    var second = mod.ListFocus.init(std.testing.allocator);
    const noop = struct {
        fn run(_: *anyopaque, _: mod.Navigation) !void {}
    }.run;
    try service.register(.{ .context = &first, .focus = &first, .run = noop });
    try service.register(.{ .context = &second, .focus = &second, .run = noop });
    try std.testing.expect(service.lastFocusedList() == null);
    first.setFocused(true);
    first.setFocused(false);
    try std.testing.expect(service.lastFocusedList().?.focus == &first);
    second.setFocused(true);
    try std.testing.expect(service.lastFocusedList().?.focus == &second);
    second.deinit();
    try std.testing.expect(service.lastFocusedList() == null);
}

test "ListService notifies focus changes for registered list focus handles" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = mod.ListFocus.init(std.testing.allocator);
    defer first.deinit();
    var changes: usize = 0;
    const Counter = struct {
        fn changed(_: void, count: *usize) !void {
            count.* += 1;
        }
    };
    const listener = try service.on_did_change_focus.listen(&changes, Counter.changed);
    defer service.on_did_change_focus.unlisten(listener);
    const noop = struct {
        fn run(_: *anyopaque, _: mod.Navigation) !void {}
    }.run;
    try service.register(.{ .context = &first, .focus = &first, .run = noop });
    first.setFocused(true);
    first.setFocused(true);
    first.setFocused(false);
    try std.testing.expectEqual(@as(usize, 2), changes);
    try std.testing.expect(service.lastFocusedList().?.focus == &first);
}

test "WorkbenchList evaluates listHasSelectionOrFocus from selection and focus" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = NoopList.init(std.testing.allocator, false);
    defer first.deinit();
    var second = NoopList.init(std.testing.allocator, true);
    defer second.deinit();
    try service.register(.{
        .context = &first,
        .focus = &first.focus,
        .run = NoopList.run,
        .has_selection = NoopList.hasSelection,
    });
    try service.register(.{
        .context = &second,
        .focus = &second.focus,
        .run = NoopList.run,
        .has_selection = NoopList.hasSelection,
    });

    try std.testing.expect(!service.hasSelectionOrFocus());
    first.focus.setFocused(true);
    try std.testing.expect(service.hasSelectionOrFocus());
    first.focus.setFocused(false);
    try std.testing.expect(!service.hasSelectionOrFocus());

    first.selected = true;
    try std.testing.expect(service.hasSelectionOrFocus());
    second.focus.setFocused(true);
    second.selected = false;
    try std.testing.expect(service.hasSelectionOrFocus());
    second.focus.setFocused(false);
    try std.testing.expect(!service.hasSelectionOrFocus());
    first.focus.setFocused(true);
    first.focus.setFocused(false);
    try std.testing.expect(service.hasSelectionOrFocus());
}

test "WorkbenchList selection changes notify the list service" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var list = NoopList.init(std.testing.allocator, false);
    defer list.deinit();
    var changes: usize = 0;
    const Counter = struct {
        fn changed(_: void, count: *usize) !void {
            count.* += 1;
        }
    };
    const listener = try service.on_did_change_selection.listen(&changes, Counter.changed);
    defer service.on_did_change_selection.unlisten(listener);
    try service.register(.{
        .context = &list,
        .focus = &list.focus,
        .run = NoopList.run,
        .has_selection = NoopList.hasSelection,
    });
    try std.testing.expect(!service.hasSelectionOrFocus());
    list.focus.setFocused(true);
    try std.testing.expect(service.hasSelectionOrFocus());
    try std.testing.expectEqual(@as(usize, 0), changes);
    list.selected = true;
    list.focus.notifySelectionChanged();
    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expect(service.hasSelectionOrFocus());
    list.focus.setFocused(false);
    try std.testing.expect(service.hasSelectionOrFocus());
    list.selected = false;
    list.focus.notifySelectionChanged();
    try std.testing.expectEqual(@as(usize, 2), changes);
    try std.testing.expect(!service.hasSelectionOrFocus());
}
