// Port of the terminal-adapted cases from
// `src/vs/workbench/test/browser/parts/statusbar/statusbarPart.test.ts`.
//
// The upstream file focuses on DOM styling, window focus and floating-panel
// layout. The terminal has no theme/window/floating-panel services, so this
// file covers the portable part behavior: accessors, visibility, overrides,
// item layout, hit testing, focus and the plain-text tooltip.

const std = @import("std");
const ui = @import("ui");
const part_mod = @import("../../../../browser/parts/statusbar/statusbarPart.zig");
const StatusbarPart = part_mod.StatusbarPart;
const item_mod = @import("../../../../browser/parts/statusbar/statusbarItem.zig");
const StatusbarItem = item_mod.StatusbarItem;
const statusbar = @import("../../../../services/statusbar/browser/statusbar.zig");

fn rowText(grid: *ui.CellGrid, row: usize) ![]u8 {
    return grid.rowText(std.testing.allocator, row);
}

test "StatusbarPart: left/right order, compact location and hit testing" {
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();

    const left = try part.addEntry(.{ .name = "left", .text = "L" }, "left", .left, .{ .number = 3 });
    _ = left;
    const right = try part.addEntry(.{ .name = "right", .text = "R" }, "right", .right, .{ .number = 1 });
    _ = right;
    const compact = try part.addEntry(.{ .name = "compact", .text = "C" }, "compact", .left, .{
        .location = .{
            .location = .{ .id = "left", .priority = 0 },
            .alignment = .left,
            .compact = true,
        },
    });
    _ = compact;

    var grid = try ui.CellGrid.init(std.testing.allocator, 24, 1);
    defer grid.deinit();
    try part.render(&grid, .{ .x = 0, .y = 0, .w = 24, .h = 1 }, .{});

    const row = try rowText(&grid, 0);
    defer std.testing.allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "L") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "C") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "R") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "C").? < std.mem.indexOf(u8, row, "L").?);
    try std.testing.expect(std.mem.lastIndexOfScalar(u8, row, 'R').? >= 20);

    try std.testing.expect(try part.hitAt(1, 0) != null);
    try std.testing.expect(try part.hitAt(23, 0) != null);
    try std.testing.expect(try part.hitAt(24, 0) == null);
}

test "StatusbarPart: visibility, overrides and duplicate-id disposal" {
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();

    const first = try part.addEntry(.{ .name = "first", .text = "A" }, "same", .left, .{ .number = 2 });
    const second = try part.addEntry(.{ .name = "second", .text = "B" }, "same", .left, .{ .number = 1 });
    var grid = try ui.CellGrid.init(std.testing.allocator, 16, 1);
    defer grid.deinit();

    try part.render(&grid, .{ .x = 0, .y = 0, .w = 16, .h = 1 }, .{});
    var row = try rowText(&grid, 0);
    defer std.testing.allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "A") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "B") != null);

    part.updateEntryVisibility("same", false);
    try part.render(&grid, .{ .x = 0, .y = 0, .w = 16, .h = 1 }, .{});
    std.testing.allocator.free(row);
    row = try rowText(&grid, 0);
    try std.testing.expect(std.mem.indexOf(u8, row, "A") == null);
    try std.testing.expect(std.mem.indexOf(u8, row, "B") == null);

    part.updateEntryVisibility("same", true);
    const override = try part.overrideEntry("same", .{ .text = "OVR" });
    defer override.dispose();
    try part.render(&grid, .{ .x = 0, .y = 0, .w = 16, .h = 1 }, .{});
    std.testing.allocator.free(row);
    row = try rowText(&grid, 0);
    try std.testing.expect(std.mem.indexOf(u8, row, "OVR") != null);

    second.dispose();
    try part.render(&grid, .{ .x = 0, .y = 0, .w = 16, .h = 1 }, .{});
    std.testing.allocator.free(row);
    row = try rowText(&grid, 0);
    try std.testing.expect(std.mem.indexOf(u8, row, "OVR") != null);
    first.dispose();
}

test "StatusbarPart: focus skips hidden entries and tooltip paints above" {
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();

    const first = try part.addEntry(.{
        .name = "first",
        .text = "A",
        .tooltip = "first tooltip",
    }, "first", .left, .{ .number = 2 });
    _ = try part.addEntry(.{ .name = "second", .text = "B" }, "second", .left, .{ .number = 1 });
    part.updateEntryVisibility("second", false);

    const focused = part.focusNextEntry().?;
    try std.testing.expectEqualStrings("first", focused.id);
    try std.testing.expect(part.focusNextEntry() == null);

    var grid = try ui.CellGrid.init(std.testing.allocator, 24, 2);
    defer grid.deinit();
    part.setHovered(first.handle);
    try part.render(&grid, .{ .x = 0, .y = 1, .w = 24, .h = 1 }, .{});
    const tooltip = try rowText(&grid, 0);
    defer std.testing.allocator.free(tooltip);
    try std.testing.expect(std.mem.indexOf(u8, tooltip, "first tooltip") != null);

    // The tooltip is a DOM box in its own one-row widget document, positioned
    // absolutely above the bar and filled with the editor-widget colors.
    const surface = &part.tooltip_surface.?;
    const doc = surface.document();
    const frame = doc.root orelse return error.MissingTooltipRoot;
    try std.testing.expectEqual(ui.Position.absolute, frame.computedStyle().position);
    try std.testing.expectEqual(ui.Dimension{ .cells = 1 }, frame.computedStyle().height);
    const root = frame.first_child orelse return error.MissingTooltipBox;
    const root_style = root.computedStyle();
    try std.testing.expectEqual(ui.Position.absolute, root_style.position);
    try std.testing.expectEqual(ui.Dimension{ .cells = 1 }, root_style.height);
    try std.testing.expectEqual(
        ui.cell.packColor(ui.Color{ .r = 37, .g = 37, .b = 38 }),
        ui.cell.packColor(root_style.background.?),
    );
    const content = try root.textContentAlloc(std.testing.allocator);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("first tooltip", content);

    // The tooltip cells above the bar are filled with the widget background.
    try std.testing.expectEqual(
        ui.cell.packColor(ui.Color{ .r = 37, .g = 37, .b = 38 }),
        grid.bg[grid.index(1, 0)],
    );
    // Hover still drives hit testing and focus is unchanged.
    try std.testing.expectEqualStrings("first", part.focusedEntry().?.id);
}

test "StatusbarPart: style override priority" {
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    const low = try part.overrideStyle(.{ .priority = 10, .background = .{ 1, 2, 3 } });
    defer low.dispose();
    const high = try part.overrideStyle(.{ .priority = 1, .background = .{ 4, 5, 6 } });
    defer high.dispose();
    const active = part.activeStyleOverride().?;
    try std.testing.expectEqual(@as(f64, 1), active.priority);
    try std.testing.expectEqual([3]u8{ 4, 5, 6 }, active.background.?);
}

test "StatusbarPart: multiple right entries stay on the row" {
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    _ = try part.addEntry(.{ .name = "left", .text = "L" }, "left", .left, .{ .number = 1 });
    _ = try part.addEntry(.{ .name = "r1", .text = "R1" }, "r1", .right, .{ .number = 3 });
    _ = try part.addEntry(.{ .name = "r2", .text = "R2" }, "r2", .right, .{ .number = 2 });
    _ = try part.addEntry(.{ .name = "r3", .text = "R3" }, "r3", .right, .{ .number = 1 });

    var grid = try ui.CellGrid.init(std.testing.allocator, 30, 1);
    defer grid.deinit();
    try part.render(&grid, .{ .x = 0, .y = 0, .w = 30, .h = 1 }, .{});
    const row = try rowText(&grid, 0);
    defer std.testing.allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "R1") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "R2") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "R3") != null);
}

test "StatusbarPart: hover background covers only the hovered item" {
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    _ = try part.addEntry(.{ .name = "a", .text = "A" }, "a", .right, .{ .number = 3 });
    const middle = try part.addEntry(.{ .name = "b", .text = "B" }, "b", .right, .{ .number = 2 });
    _ = try part.addEntry(.{ .name = "c", .text = "C" }, "c", .right, .{ .number = 1 });

    var grid = try ui.CellGrid.init(std.testing.allocator, 20, 1);
    defer grid.deinit();
    part.setHovered(middle.handle);
    try part.render(&grid, .{ .x = 0, .y = 0, .w = 20, .h = 1 }, .{});

    const row = try rowText(&grid, 0);
    defer std.testing.allocator.free(row);
    const middle_column = std.mem.indexOfScalar(u8, row, 'B').?;
    const hover_bg = ui.cell.packColor(StatusbarItem.init(.{
        .name = "b",
        .text = "B",
    }).labelBackground(true));

    var hover_start: ?usize = null;
    var hover_cells: usize = 0;
    for (0..grid.cols) |column| {
        if (grid.bg[grid.index(column, 0)] != hover_bg) continue;
        if (hover_start == null) hover_start = column;
        hover_cells += 1;
    }

    // "B" is a middle entry, so it has one cell of padding on each side.
    try std.testing.expectEqual(@as(usize, 3), hover_cells);
    const start = hover_start.?;
    try std.testing.expect(start <= middle_column);
    try std.testing.expect(middle_column < start + hover_cells);
    for (start..start + hover_cells) |column| {
        try std.testing.expectEqual(hover_bg, grid.bg[grid.index(column, 0)]);
    }
}
