const std = @import("std");
const ui = @import("ui");

test "button activates on click, Enter and Space and cancels an outside release" {
    var surface = try ui.Window.init(std.testing.allocator, .{ .cols = 30, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var activations: usize = 0;
    const Action = struct {
        fn run(context: ?*anyopaque, _: *ui.MouseEvent) void {
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
        }
    };
    const button = try ui.Button.create(root, "Add Item", .{ .width = .{ .cells = 8 }, .height = .{ .cells = 1 } }, .{ .r = 0, .g = 0, .b = 255 }, .{ .context = &activations, .click = Action.run });
    try std.testing.expect(doc.focus(button));
    _ = doc.dispatchKey(.enter, .{});
    _ = doc.dispatchKey(.{ .text = " " }, .{});
    try std.testing.expectEqual(@as(usize, 2), activations);
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 2, .y = 0 };
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 20, .y = 0 };
    _ = try surface.dispatchMouseAt(&down);
    _ = try surface.dispatchMouseAt(&up);
    try std.testing.expectEqual(@as(usize, 2), activations);
    up.x = down.x;
    _ = try surface.dispatchMouseAt(&down);
    _ = try surface.dispatchMouseAt(&up);
    try std.testing.expectEqual(@as(usize, 3), activations);
}

test "window mouse events and forwarded copies have distinct origins" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 20, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const Probe = struct {
        native: usize = 0,
        forwarded: usize = 0,

        fn observe(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (event.is_trusted) self.native += 1 else self.forwarded += 1;
        }
    };
    var probe = Probe{};
    try root.addEventListener(.{ .context = &probe, .mouse_down = Probe.observe, .click = Probe.observe, .dblclick = Probe.observe });
    const button = try doc.createElement(.button);
    try button.setStyle(.{ .width = .{ .cells = 8 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(button);
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .detail = 2 };
    _ = try window.dispatchMouseAt(&down);
    var copy = down;
    doc.dispatchMouse(button, &copy);
    try std.testing.expect(down.is_trusted);
    try std.testing.expect(!copy.is_trusted);
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .detail = 2 };
    _ = try window.dispatchMouseAt(&up);
    try std.testing.expectEqual(@as(usize, 3), probe.native);
    try std.testing.expectEqual(@as(usize, 1), probe.forwarded);
}

test "button: a double click carries its count and fires dblclick" {
    var surface = try ui.Window.init(std.testing.allocator, .{ .cols = 30, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const Log = struct {
        clicks: usize = 0,
        doubles: usize = 0,
        last_detail: usize = 0,
    };
    var log = Log{};
    const Action = struct {
        fn click(context: ?*anyopaque, _: *ui.MouseEvent) void {
            const self: *Log = @ptrCast(@alignCast(context.?));
            self.clicks += 1;
        }
        fn dblclick(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Log = @ptrCast(@alignCast(context.?));
            self.doubles += 1;
            self.last_detail = event.detail;
        }
    };
    const button = try ui.Button.create(root, "Add Item", .{ .width = .{ .cells = 8 }, .height = .{ .cells = 1 } }, .{ .r = 0, .g = 0, .b = 255 }, .{ .context = &log, .click = Action.click });
    try button.addEventListener(.{ .context = &log, .dblclick = Action.dblclick });

    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 2, .y = 0, .detail = 1 };
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 2, .y = 0, .detail = 1 };
    _ = try surface.dispatchMouseAt(&down);
    _ = try surface.dispatchMouseAt(&up);
    try std.testing.expectEqual(@as(usize, 1), log.clicks);
    try std.testing.expectEqual(@as(usize, 0), log.doubles);

    down.detail = 2;
    up.detail = 2;
    _ = try surface.dispatchMouseAt(&down);
    _ = try surface.dispatchMouseAt(&up);
    try std.testing.expectEqual(@as(usize, 2), log.clicks);
    try std.testing.expectEqual(@as(usize, 1), log.doubles);
    try std.testing.expectEqual(@as(usize, 2), log.last_detail);
}
