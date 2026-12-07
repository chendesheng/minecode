//! Workbench-style pane compositing (`blitRows` + `ansi.encode` delta) and
//! multi-class stylesheet cascade rebuilds (3-4 stacked classes per element).

const std = @import("std");
const ui = @import("ui");
const harness = @import("../harness.zig");
const fixtures = @import("../fixtures.zig");

const BlitState = struct {
    allocator: std.mem.Allocator,
    sidebar: ui.CellGrid,
    editor: ui.CellGrid,
    panel: ui.CellGrid,
    prev: ui.CellGrid,
    next: ui.CellGrid,

    fn init(allocator: std.mem.Allocator) !BlitState {
        var sidebar = try ui.CellGrid.init(allocator, 26, 40);
        errdefer sidebar.deinit();
        var editor = try ui.CellGrid.init(allocator, 114, 30);
        errdefer editor.deinit();
        var panel = try ui.CellGrid.init(allocator, 114, 10);
        errdefer panel.deinit();
        var prev = try ui.CellGrid.init(allocator, 140, 40);
        errdefer prev.deinit();
        var next = try ui.CellGrid.init(allocator, 140, 40);
        errdefer next.deinit();

        const fg = ui.cell.packColor(.{ .r = 212, .g = 212, .b = 212 });
        sidebar.fillRect(0, 0, 26, 40, .{ .fg = fg, .bg = ui.cell.packColor(.{ .r = 24, .g = 26, .b = 32 }) });
        editor.fillRect(0, 0, 114, 30, .{ .fg = fg, .bg = ui.cell.packColor(.{ .r = 18, .g = 19, .b = 24 }) });
        panel.fillRect(0, 0, 114, 10, .{ .fg = fg, .bg = ui.cell.packColor(.{ .r = 22, .g = 24, .b = 30 }) });

        for (0..30) |r| {
            for (0..90) |c| {
                editor.putCodepoint(c, r, @intCast('a' + (c + r) % 26), 1, .{
                    .fg = ui.cell.packColor(fixtures.accent(r + c / 8)),
                    .bg = ui.cell.packColor(.{ .r = 18, .g = 19, .b = 24 }),
                });
            }
        }
        try prev.blitRows(&sidebar, 0, 0, 0, 26, 40);
        try prev.blitRows(&editor, 26, 0, 0, 114, 30);
        try prev.blitRows(&panel, 26, 30, 0, 114, 10);
        try next.blit(&prev, 0, 0, 140, 40);

        return .{
            .allocator = allocator,
            .sidebar = sidebar,
            .editor = editor,
            .panel = panel,
            .prev = prev,
            .next = next,
        };
    }

    fn deinit(self: *BlitState) void {
        self.sidebar.deinit();
        self.editor.deinit();
        self.panel.deinit();
        self.prev.deinit();
        self.next.deinit();
    }
};

fn blitStep(state: *BlitState, index: usize) !void {
    const dirty_row = index % 30;
    const ch: u21 = @intCast('A' + (index % 26));
    state.editor.putCodepoint(4, dirty_row, ch, 1, .{
        .fg = ui.cell.packColor(.{ .r = 255, .g = 210, .b = 120 }),
        .bg = ui.cell.packColor(.{ .r = 18, .g = 19, .b = 24 }),
    });

    try state.next.blitRows(&state.sidebar, 0, 0, 0, 26, 40);
    try state.next.blitRows(&state.editor, 26, 0, 0, 114, 30);
    try state.next.blitRows(&state.panel, 26, 30, 0, 114, 10);

    const encoded = try ui.ansi.encode(state.allocator, &state.prev, &state.next, .{});
    defer state.allocator.free(encoded);
    if (encoded.len == 0) return error.EmptyCompositeDelta;
    std.mem.swap(ui.CellGrid, &state.prev, &state.next);
}

const Class = enum(u16) {
    row = 0,
    even = 1,
    odd = 2,
    padded = 3,
    accent = 4,
    bold = 5,
    dim = 6,
    active = 7,
};

const CascadeState = struct {
    allocator: std.mem.Allocator,
    surface: *ui.Surface,

    fn init(allocator: std.mem.Allocator) !CascadeState {
        const surface = try allocator.create(ui.Surface);
        errdefer allocator.destroy(surface);
        surface.* = try ui.Surface.init(allocator, .{ .cols = 100, .rows = 40 });
        errdefer surface.deinit();

        const doc = surface.document();
        _ = try doc.registerSheet(.{ .styles = &.{
            .{ .width = .{ .percent = 100 }, .height = .{ .cells = 1 }, .white_space = .pre, .overflow = .hidden },
            .{ .background = .{ .r = 20, .g = 22, .b = 28 } },
            .{ .background = .{ .r = 26, .g = 28, .b = 36 } },
            .{ .padding = .{ .left = 1, .right = 1 } },
            .{ .color = .{ .r = 140, .g = 180, .b = 250 } },
            .{ .bold = true },
            .{ .dim = true },
            .{ .background = .{ .r = 55, .g = 75, .b = 130 }, .underline = true },
        } });
        const root = try fixtures.fullScreenRoot(doc);
        var buf: [96]u8 = undefined;
        for (0..500) |i| {
            const line = try doc.createElement(.div);
            try line.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(i) },
            });
            const parity: Class = if (i % 2 == 0) .even else .odd;
            const weight: Class = if (i % 3 == 0) .bold else .dim;
            if (i % 10 == 0) {
                try line.setClasses(&.{ Class.row, parity, Class.padded, Class.accent, Class.active });
            } else {
                try line.setClasses(&.{ Class.row, parity, Class.padded, weight });
            }
            _ = try line.appendChild(try doc.createText(fixtures.lineText(&buf, i)));
            _ = try root.appendChild(line);
        }
        return .{ .allocator = allocator, .surface = surface };
    }

    fn deinit(self: *CascadeState) void {
        self.surface.deinit();
        self.allocator.destroy(self.surface);
    }
};

fn cascadeStep(state: *CascadeState, _: usize) !void {
    state.surface.box_tree.markFullRebuild();
    try state.surface.paintFrame();
    if (state.surface.grid().cluster[1] == 0) return error.MissingContent;
}

pub const scenario = harness.Scenario{
    .name = "composite",
    .description = "Workbench pane blitting + delta encode and multi-class cascade rebuild",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var blit = try BlitState.init(ctx.allocator);
    defer blit.deinit();
    try ctx.measure("composite: blit panes and render delta", &blit, blitStep);

    var cascade = try CascadeState.init(ctx.allocator);
    defer cascade.deinit();
    try cascade.surface.paintFrame();
    try ctx.measure("composite: multi-class cascade rebuild", &cascade, cascadeStep);
}
