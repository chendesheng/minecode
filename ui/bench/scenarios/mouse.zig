//! Core mouse events: hover motion, pointer-shape resolution, hit testing,
//! press-to-focus, common ancestor lookup, and click capture/bubble dispatch.

const std = @import("std");
const ui = @import("ui");
const harness = @import("../harness.zig");
const fixtures = @import("../fixtures.zig");

const rows = 40;
const cols_per_row = 5;

const Counter = struct {
    moves: usize = 0,
    downs: usize = 0,
    clicks: usize = 0,

    fn onMove(ctx: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *Counter = @ptrCast(@alignCast(ctx orelse return));
        self.moves += 1;
    }

    fn onDown(ctx: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *Counter = @ptrCast(@alignCast(ctx orelse return));
        self.downs += 1;
    }

    fn onClick(ctx: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *Counter = @ptrCast(@alignCast(ctx orelse return));
        self.clicks += 1;
    }
};

const State = struct {
    allocator: std.mem.Allocator,
    surface: *ui.Surface,
    counter: *Counter,

    fn init(allocator: std.mem.Allocator) !State {
        const surface = try allocator.create(ui.Surface);
        errdefer allocator.destroy(surface);
        surface.* = try ui.Surface.init(allocator, .{ .cols = 100, .rows = rows });
        errdefer surface.deinit();

        const counter = try allocator.create(Counter);
        errdefer allocator.destroy(counter);
        counter.* = .{};

        const doc = surface.document();
        const root = try fixtures.fullScreenRoot(doc);
        try root.addEventListener(.{
            .context = counter,
            .capture = true,
            .mouse_move = Counter.onMove,
            .mouse_down = Counter.onDown,
            .click = Counter.onClick,
        });
        try root.addEventListener(.{
            .context = counter,
            .mouse_move = Counter.onMove,
            .mouse_down = Counter.onDown,
            .click = Counter.onClick,
        });

        for (0..rows) |r| {
            const row_el = try doc.createElement(.div);
            try row_el.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(r) },
                .width = .{ .percent = 100 },
                .height = .{ .cells = 1 },
                .background = fixtures.rowBackground(r),
                .overflow = .hidden,
            });
            try row_el.setHoverStyle(.{ .background = .{ .r = 42, .g = 46, .b = 58 } });
            _ = try root.appendChild(row_el);

            for (0..cols_per_row) |c| {
                const cell_el = try doc.createElement(.div);
                try cell_el.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(c * 20) },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = 19 },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .pointer = if (c % 2 == 0) .pointer else .text,
                });
                cell_el.asElement().focusable = (c % 2 == 0);
                try cell_el.setHoverStyle(.{ .color = .{ .r = 255, .g = 220, .b = 140 }, .bold = true });
                try cell_el.addEventListener(.{
                    .context = counter,
                    .mouse_move = Counter.onMove,
                    .click = Counter.onClick,
                });
                var buf: [24]u8 = undefined;
                const label = std.fmt.bufPrint(&buf, "item {d}:{d}", .{ r, c }) catch "item";
                _ = try cell_el.appendChild(try doc.createText(label));
                _ = try row_el.appendChild(cell_el);
            }
        }

        return .{ .allocator = allocator, .surface = surface, .counter = counter };
    }

    fn deinit(self: *State) void {
        self.surface.deinit();
        self.allocator.destroy(self.surface);
        self.allocator.destroy(self.counter);
    }
};

fn moveStep(state: *State, index: usize) !void {
    // 25 pointer motion samples sweeping across rows and cells.
    for (0..25) |i| {
        const col = ((index * 11 + i * 7) % 100);
        const row = ((index + i * 3) % rows);
        _ = try state.surface.updateHoverAt(col, row);
        const ptr = try state.surface.pointerAt(col, row);
        if (ptr == null) return error.MissingPointer;
        const target = (try state.surface.elementFromPoint(col, row)) orelse return error.MissingHit;
        var ev = ui.MouseEvent{ .kind = .move, .x = col, .y = row, .button = .none };
        state.surface.document().dispatchMouse(target, &ev);
    }
    try state.surface.paintFrame();
}

fn clickStep(state: *State, index: usize) !void {
    const doc = state.surface.document();
    for (0..10) |i| {
        const row = (index + i * 4) % rows;
        const down_col = (i * 20 + 3) % 100;
        const up_col = ((i * 20 + 3) + (i % 2) * 20) % 100;
        const down_target = (try state.surface.elementFromPoint(down_col, row)) orelse return error.MissingHit;
        const up_target = (try state.surface.elementFromPoint(up_col, row)) orelse return error.MissingHit;

        var down = ui.MouseEvent{ .kind = .down, .x = down_col, .y = row, .button = .left };
        doc.dispatchMouse(down_target, &down);

        var up = ui.MouseEvent{ .kind = .up, .x = up_col, .y = row, .button = .left };
        doc.dispatchMouse(up_target, &up);

        const click_target = ui.event.commonInclusiveAncestor(down_target, up_target) orelse up_target;
        var click = ui.MouseEvent{ .kind = .click, .x = up_col, .y = row, .button = .left };
        doc.dispatchMouse(click_target, &click);
    }
    try state.surface.paintFrame();
}

pub const scenario = harness.Scenario{
    .name = "mouse",
    .description = "Mouse motion, hover chains, pointer resolution and press/click dispatch",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var state = try State.init(ctx.allocator);
    defer state.deinit();
    try state.surface.paintFrame();
    try ctx.measure("mouse: move, hover and hit test", &state, moveStep);
    try ctx.measure("mouse: press, release and click dispatch", &state, clickStep);
}
