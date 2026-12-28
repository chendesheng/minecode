// Regression tests for the SashState enablement slice of
// `src/vs/base/test/browser/ui/sash/sash.test.ts`.

const std = @import("std");
const ui = @import("ui");
const sash = @import("../../../../browser/ui/sash/sash.zig");
const css = @import("../../../../browser/ui/sash/sash_css.zig");

const Boundary = enum { first };
const Container = sash.SashContainer(Boundary);

const Events = struct {
    downs: usize = 0,
    moves: usize = 0,
    ups: usize = 0,

    fn onMouse(context: *anyopaque, _: Boundary, event: *ui.MouseEvent) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        switch (event.kind) {
            .down => self.downs += 1,
            .move => self.moves += 1,
            .up => self.ups += 1,
            else => {},
        }
    }
};

const Fixture = struct {
    window: ui.Window,
    root: *ui.Node,
    events: Events = .{},
    container: Container = .{},

    fn init(self: *Fixture, allocator: std.mem.Allocator) !void {
        self.window = try ui.Window.init(allocator, .{ .cols = 12, .rows = 4 });
        errdefer self.window.deinit();
        const doc = self.window.document();
        _ = try doc.registerSheet(css.sheet);
        self.root = try doc.createElement(.div);
        try self.root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 12 },
            .height = .{ .cells = 4 },
        });
        doc.setRoot(self.root);
    }

    fn deinit(self: *Fixture, allocator: std.mem.Allocator) void {
        self.container.deinit(allocator);
        self.window.deinit();
    }

    fn layout(self: *Fixture, allocator: std.mem.Allocator, state: sash.SashState) !void {
        self.container.beginLayout(&self.events, Events.onMouse);
        defer self.container.endLayout();
        try self.container.layout(allocator, self.root, .first, ui.Rect.fromFloats(4, 0, 1, 4), .vertical, state);
    }

    fn dispatch(self: *Fixture, kind: ui.MouseKind, button: ui.MouseButton) !void {
        var event: ui.MouseEvent = .{ .kind = kind, .x = 4, .y = 1, .button = button };
        _ = try self.window.dispatchMouseAt(&event);
    }
};

test "SashState maps to upstream cursor classes" {
    try std.testing.expectEqual(css.Class.vertical_minimum, sash.stateClass(.vertical, .at_minimum).?);
    try std.testing.expectEqual(css.Class.vertical_maximum, sash.stateClass(.vertical, .at_maximum).?);
    try std.testing.expectEqual(css.Class.horizontal_minimum, sash.stateClass(.horizontal, .at_minimum).?);
    try std.testing.expectEqual(css.Class.horizontal_maximum, sash.stateClass(.horizontal, .at_maximum).?);
    try std.testing.expectEqual(css.Class.disabled, sash.stateClass(.vertical, .disabled).?);
    try std.testing.expectEqual(@as(?css.Class, null), sash.stateClass(.vertical, .enabled));

    try std.testing.expectEqual(ui.Pointer.ew_resize, sash.pointerFor(.vertical, .enabled));
    try std.testing.expectEqual(ui.Pointer.e_resize, sash.pointerFor(.vertical, .at_minimum));
    try std.testing.expectEqual(ui.Pointer.w_resize, sash.pointerFor(.vertical, .at_maximum));
    try std.testing.expectEqual(ui.Pointer.ns_resize, sash.pointerFor(.horizontal, .enabled));
    try std.testing.expectEqual(ui.Pointer.s_resize, sash.pointerFor(.horizontal, .at_minimum));
    try std.testing.expectEqual(ui.Pointer.n_resize, sash.pointerFor(.horizontal, .at_maximum));
    try std.testing.expectEqual(ui.Pointer.default, sash.pointerFor(.vertical, .disabled));
    try std.testing.expectEqual(ui.Pointer.default, sash.pointerFor(.horizontal, .disabled));
}

test "SashContainer: resize dividers accept pointer input without a focus hint" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = .{ .window = undefined, .root = undefined };
    try fixture.init(allocator);
    defer fixture.deinit(allocator);

    try fixture.layout(allocator, .enabled);
    try fixture.window.paintFrame();
    const targets = try ui.hint_overlay.collectDomTargets(allocator, fixture.window.document(), ui.Rect.fromFloats(0, 0, 12, 4), null);
    defer allocator.free(targets);
    try std.testing.expectEqual(0, targets.len);
    try fixture.dispatch(.down, .left);
    try fixture.dispatch(.move, .left);
    try fixture.dispatch(.up, .left);
    try std.testing.expectEqual(@as(usize, 1), fixture.events.downs);
    try std.testing.expectEqual(@as(usize, 1), fixture.events.moves);
    try std.testing.expectEqual(@as(usize, 1), fixture.events.ups);
}

test "SashContainer: state classes and hover cursor follow SashState transitions" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = .{ .window = undefined, .root = undefined };
    try fixture.init(allocator);
    defer fixture.deinit(allocator);

    try fixture.layout(allocator, .enabled);
    const node = (try fixture.window.elementFromPoint(4, 1)).?;
    try std.testing.expect(node.hasClass(css.Class.sash));
    try std.testing.expect(node.hasClass(css.Class.vertical));
    try std.testing.expectEqual(sash.SashState.enabled, fixture.container.boundaryState(.first).?);
    try std.testing.expectEqual(@as(?ui.Pointer, null), fixture.container.pointer());

    try fixture.dispatch(.move, .none);
    try std.testing.expectEqual(ui.Pointer.ew_resize, fixture.container.pointer().?);

    try fixture.layout(allocator, .at_minimum);
    try std.testing.expect(node.hasClass(css.Class.vertical_minimum));
    try std.testing.expect(!node.hasClass(css.Class.vertical_maximum));
    try std.testing.expectEqual(ui.Pointer.e_resize, fixture.container.pointer().?);

    try fixture.layout(allocator, .at_maximum);
    try std.testing.expect(node.hasClass(css.Class.vertical_maximum));
    try std.testing.expect(!node.hasClass(css.Class.vertical_minimum));
    try std.testing.expectEqual(ui.Pointer.w_resize, fixture.container.pointer().?);

    try fixture.layout(allocator, .disabled);
    try std.testing.expect(node.hasClass(css.Class.disabled));
    try std.testing.expectEqual(@as(?ui.Pointer, null), fixture.container.pointer());
    try std.testing.expect((try fixture.window.elementFromPoint(4, 1)) != node);

    try fixture.layout(allocator, .enabled);
    try std.testing.expect(!node.hasClass(css.Class.disabled));
    try fixture.dispatch(.move, .none);
    try std.testing.expectEqual(ui.Pointer.ew_resize, fixture.container.pointer().?);
}

test "SashContainer: disabled sash suppresses hit testing and drag capture" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = .{ .window = undefined, .root = undefined };
    try fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.layout(allocator, .enabled);
    const node = (try fixture.window.elementFromPoint(4, 1)).?;
    try fixture.layout(allocator, .disabled);

    // The disabled CSS class disables pointer events, so neither the window
    // hit test nor a direct dispatch starts a drag or fires the handler.
    try std.testing.expect((try fixture.window.elementFromPoint(4, 1)) != node);
    var down: ui.MouseEvent = .{ .kind = .down, .x = 4, .y = 1, .button = .left };
    fixture.window.document().dispatchMouse(node, &down);
    try std.testing.expect(fixture.container.capture == null);
    try std.testing.expect(fixture.container.active == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.events.downs);

    try fixture.dispatch(.down, .left);
    try std.testing.expect(fixture.container.capture == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.events.downs);

    // A boundary is only partially blocked: AtMinimum still captures so the
    // owner can clamp or snap the resize, as upstream SplitView does.
    try fixture.layout(allocator, .at_minimum);
    try fixture.dispatch(.down, .left);
    try std.testing.expect(fixture.container.capture != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.events.downs);
    try fixture.dispatch(.move, .left);
    try fixture.dispatch(.up, .left);
    try std.testing.expect(fixture.container.capture == null);
    try std.testing.expectEqual(sash.SashState.at_minimum, fixture.container.boundaryState(.first).?);
    try std.testing.expectEqual(ui.Pointer.e_resize, fixture.container.pointer().?);
}

test "SashContainer: cancel and release preserve the boundary state" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = .{ .window = undefined, .root = undefined };
    try fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.layout(allocator, .at_minimum);

    try fixture.dispatch(.down, .left);
    try std.testing.expect(fixture.container.capture != null);
    // The owner may update enablement while the pointer is captured.
    try fixture.layout(allocator, .at_maximum);
    try std.testing.expectEqual(sash.SashState.at_maximum, fixture.container.boundaryState(.first).?);
    try std.testing.expectEqual(ui.Pointer.w_resize, fixture.container.pointer().?);
    try fixture.dispatch(.up, .left);
    try std.testing.expect(fixture.container.capture == null);
    try std.testing.expect(fixture.container.active == null);
    try std.testing.expectEqual(sash.SashState.at_maximum, fixture.container.boundaryState(.first).?);

    try fixture.layout(allocator, .at_minimum);
    try fixture.dispatch(.down, .left);
    try std.testing.expect(fixture.container.capture != null);
    fixture.container.cancel();
    try std.testing.expect(fixture.container.capture == null);
    try std.testing.expect(fixture.container.active == null);
    try std.testing.expect(fixture.container.hovered == null);
    try std.testing.expectEqual(sash.SashState.at_minimum, fixture.container.boundaryState(.first).?);
}
