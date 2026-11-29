//! Keyboard input and InputBox widget: typing bursts, word navigation,
//! selection, deletion, undo/redo, DOM rebuild, plus mouse click/drag/wheel.

const std = @import("std");
const ui = @import("ui");
const harness = @import("../harness.zig");
const fixtures = @import("../fixtures.zig");

const State = struct {
    allocator: std.mem.Allocator,
    surface: *ui.Surface,
    root: *ui.Node,
    input_box: *ui.InputBox,

    fn init(allocator: std.mem.Allocator) !State {
        const surface = try allocator.create(ui.Surface);
        errdefer allocator.destroy(surface);
        surface.* = try ui.Surface.init(allocator, .{ .cols = 80, .rows = 6 });
        errdefer surface.deinit();

        const root = try fixtures.fullScreenRoot(surface.document());
        const input_box = try allocator.create(ui.InputBox);
        errdefer allocator.destroy(input_box);
        input_box.* = ui.InputBox.init(allocator);
        errdefer input_box.deinit();
        input_box.focused = true;
        input_box.placeholder = "Search workspace...";
        try input_box.setValue("src/vs/workbench/browser/parts/editor/editorPane.zig --query filter");
        const node = try input_box.build(surface.document(), 60);
        _ = try root.appendChild(node);
        _ = surface.document().focus(node);

        return .{
            .allocator = allocator,
            .surface = surface,
            .root = root,
            .input_box = input_box,
        };
    }

    fn deinit(self: *State) void {
        self.input_box.deinit();
        self.allocator.destroy(self.input_box);
        self.surface.deinit();
        self.allocator.destroy(self.surface);
    }

    fn rebuildAndPaint(self: *State) !void {
        const doc = self.surface.document();
        self.root.clearChildren();
        const node = try self.input_box.build(doc, 60);
        _ = try self.root.appendChild(node);
        _ = doc.focus(node);
        try self.surface.paintFrame();
    }
};

fn keyStep(state: *State, index: usize) !void {
    const doc = state.surface.document();
    const typed = [_][]const u8{ "a", "b", "c", " ", "test", "_", "1", "2" };
    for (typed) |chunk| {
        var ev = ui.KeyEvent{ .key = .{ .text = chunk } };
        doc.dispatchEvent(&ev);
    }
    // Word navigation, shift-select, delete, and undo/redo cycle.
    var nav_left = ui.KeyEvent{ .key = .left, .mods = .{ .ctrl = true } };
    doc.dispatchEvent(&nav_left);
    var sel_right = ui.KeyEvent{ .key = .right, .mods = .{ .shift = true, .ctrl = true } };
    doc.dispatchEvent(&sel_right);
    var bs = ui.KeyEvent{ .key = .backspace };
    doc.dispatchEvent(&bs);
    var undo = ui.KeyEvent{ .key = .{ .char = 'z' }, .mods = .{ .ctrl = true } };
    doc.dispatchEvent(&undo);
    if (index % 4 == 0) {
        var redo = ui.KeyEvent{ .key = .{ .char = 'y' }, .mods = .{ .ctrl = true } };
        doc.dispatchEvent(&redo);
    }
    // Keep value bounded across iterations.
    if (state.input_box.getValue().len > 140) {
        try state.input_box.setValue("src/vs/workbench/browser/parts/editor/editorPane.zig --query filter");
    }
    try state.rebuildAndPaint();
}

fn mouseStep(state: *State, index: usize) !void {
    const start_col = 4 + (index * 3) % 40;
    var down = ui.MouseEvent{ .kind = .down, .x = start_col, .y = 0, .button = .left };
    _ = state.input_box.handleMouse(&down);

    for (1..12) |dx| {
        var drag = ui.MouseEvent{ .kind = .move, .x = start_col + dx, .y = 0, .button = .left };
        _ = state.input_box.handleMouse(&drag);
    }
    var wheel_right = ui.MouseEvent{ .kind = .wheel, .x = 10, .y = 0, .delta_x = 4 };
    _ = state.input_box.handleMouse(&wheel_right);
    var wheel_left = ui.MouseEvent{ .kind = .wheel, .x = 10, .y = 0, .delta_x = -4 };
    _ = state.input_box.handleMouse(&wheel_left);

    try state.rebuildAndPaint();
}

pub const scenario = harness.Scenario{
    .name = "inputbox",
    .description = "InputBox keyboard editing, undo/redo, DOM rebuild and mouse selection",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var state = try State.init(ctx.allocator);
    defer state.deinit();
    try state.surface.paintFrame();
    try ctx.measure("inputbox: type, edit and build", &state, keyStep);
    try ctx.measure("inputbox: mouse click, drag select and wheel", &state, mouseStep);
}
