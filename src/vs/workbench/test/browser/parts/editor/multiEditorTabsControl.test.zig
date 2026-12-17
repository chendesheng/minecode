// Terminal visual and hit-test coverage for the portable subset of
// src/vs/workbench/test/browser/parts/editor/multiEditorTabsControl.test.ts.
// The existing terminal regression cases preserve fixed-cell sizing and
// pointer semantics; upstream DOM-specific browser fixtures are not copied.
// The strip is built as DOM under a `ui.Window` root and read back through
// `surface.grid()` after `paintFrame()`.
const std = @import("std");
const ui = @import("ui");
const tabs_control = @import("../../../../browser/parts/editor/multiEditorTabsControl.zig");
const file_icon = @import("../../../../services/themes/browser/fileIconThemeData.zig");
const TabInfo = tabs_control.TabInfo;
const Action = @import("../../../../../base/common/actions.zig").Action;
const ToolbarHit = @import("../../../../browser/parts/editor/editorTitleControl.zig").ToolbarHit;
const Hit = tabs_control.Hit;
const TabDom = tabs_control.TabDom;
const hitAt = tabs_control.hitAt;
const closeHitAt = tabs_control.closeHitAt;
const dropIndexAt = tabs_control.dropIndexAt;
const tabCloseButtonVisible = tabs_control.tabCloseButtonVisible;

/// A one-row surface whose document root is the strip container, the same
/// contract the group title node gives the workbench strip.
const Strip = struct {
    allocator: std.mem.Allocator,
    surface: *ui.Window,
    root: *ui.Node,

    fn init(allocator: std.mem.Allocator, cols: usize, cell_borders: bool) !Strip {
        const surface = try allocator.create(ui.Window);
        errdefer allocator.destroy(surface);
        surface.* = try ui.Window.init(allocator, .{
            .cols = cols,
            .rows = 1,
            .cell_borders = cell_borders,
        });
        errdefer surface.deinit();
        const dom_doc = surface.document();
        const root = try dom_doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(cols) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .background = ui.cell.unpackColor(tabs_control.stripBackground(null).bg),
        });
        dom_doc.setRoot(root);
        return .{ .allocator = allocator, .surface = surface, .root = root };
    }

    fn deinit(self: *Strip) void {
        self.surface.deinit();
        self.allocator.destroy(self.surface);
    }

    fn document(self: *Strip) *ui.Document {
        return self.surface.document();
    }

    fn draw(
        self: *Strip,
        tabs: []const TabInfo,
        active: usize,
        hits: *std.array_list.Managed(Hit),
        options: tabs_control.DrawOptions,
    ) !void {
        const dom_doc = self.document();
        self.root.clearChildren();
        var dom = TabDom.init(dom_doc, self.root, 0, 0, dom_doc.cols, 1);
        try dom.drawDom(tabs, active, hits, options, null);
        try self.surface.paintFrame();
    }
};

const test_file_icon = file_icon.Icon{ .glyph = 0xF15B, .color = .{ .r = 180, .g = 180, .b = 180 } };
const test_ts_icon = file_icon.Icon{ .glyph = 0xE628, .color = .{ .r = 49, .g = 120, .b = 198 } };

test "tabBar draws labels, active state and hits" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 32, false);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "a.txt", .icon = test_file_icon },
        .{ .label = "b.ts", .icon = test_ts_icon, .dirty = true },
        .{ .label = "c.md", .icon = test_file_icon },
    };
    try strip.draw(&tabs, 1, &hits, .{});

    try std.testing.expectEqual(@as(usize, 3), hits.items.len);
    try std.testing.expectEqual(@as(usize, 1), hitAt(hits.items, hits.items[1].start).?);
    try std.testing.expectEqual(@as(?usize, null), hitAt(hits.items, hits.items[0].end));

    const text = try strip.surface.grid().rowText(allocator, 0);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "a.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "b.ts") != null);
    try std.testing.expectEqual(@as(u32, 0xE628), strip.surface.grid().cluster[strip.surface.grid().index(hits.items[1].start + 1, 0)]);
    // The dirty tab paints its dot in the close cell.
    try std.testing.expect(std.mem.indexOf(u8, text, "\u{25CF}") != null);

    // Tabs are pointer targets in the DOM strip.
    const pointer = (try strip.surface.pointerAt(hits.items[1].start + 1, 0)).?;
    try std.testing.expectEqual(ui.Pointer.pointer, pointer);
}

test "tabBar close hits and hovered close" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 32, false);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "a.txt", .icon = test_file_icon },
        .{ .label = "b.txt", .icon = test_file_icon },
    };
    try strip.draw(&tabs, 0, &hits, .{ .hovered = 1 });
    try std.testing.expectEqual(@as(usize, 2), hits.items.len);
    // Inactive tab has no close glyph unless hovered/active.
    try std.testing.expect(hits.items[0].close_start != null);
    try std.testing.expect(hits.items[1].close_start != null);
    try std.testing.expectEqual(@as(?usize, 1), closeHitAt(hits.items, hits.items[1].close_start.?));
}

test "tabBar can place the close cell on the left" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 20, false);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "a.txt", .icon = test_file_icon },
    };
    try strip.draw(&tabs, 0, &hits, .{ .close_button_left = true });
    try std.testing.expectEqual(@as(usize, 1), hits.items.len);
    try std.testing.expectEqual(@as(?usize, 0), hits.items[0].close_start);
    try std.testing.expectEqual(@as(u32, 0x00D7), strip.surface.grid().cluster[strip.surface.grid().index(0, 0)]);
    try std.testing.expectEqual(@as(?usize, 0), closeHitAt(hits.items, 0));
}

test "tabBar supports fit, shrink and fixed sizing" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 40, false);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();
    const tabs = [_]TabInfo{
        .{ .label = "very-long-file-name-a.ts", .icon = test_ts_icon },
        .{ .label = "very-long-file-name-b.ts", .icon = test_ts_icon },
        .{ .label = "very-long-file-name-c.ts", .icon = test_ts_icon },
    };

    try strip.draw(&tabs, 0, &hits, .{ .tab_sizing = .fixed });
    try std.testing.expectEqual(@as(usize, 3), hits.items.len);
    try std.testing.expectEqual(@as(usize, 12), hits.items[0].end - hits.items[0].start);
    // The fixed-width label keeps its full text and clips with the shared
    // marker instead of ending in a hard cut.
    try strip.surface.paintFrame();
    const fixed_row = try strip.surface.grid().rowText(allocator, 0);
    defer allocator.free(fixed_row);
    try std.testing.expect(std.mem.indexOf(u8, fixed_row, "\u{2026}") != null);

    try strip.draw(&tabs, 0, &hits, .{ .tab_sizing = .fit });
    try std.testing.expectEqual(@as(usize, 3), hits.items.len);
    try std.testing.expect(hits.items[0].end - hits.items[0].start <= 13);
}

test "tabBar scrolls to keep the active tab visible" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 10, false);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "first.txt", .icon = test_file_icon },
        .{ .label = "second.txt", .icon = test_file_icon },
        .{ .label = "third.txt", .icon = test_file_icon },
    };
    try strip.draw(&tabs, 2, &hits, .{});

    try std.testing.expect(hits.items.len >= 1);
    try std.testing.expectEqual(@as(usize, 2), hits.items[hits.items.len - 1].index);
    try std.testing.expectEqual(@as(?usize, 2), hitAt(hits.items, hits.items[hits.items.len - 1].start));
}

test "tabBar italicizes preview tabs" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 24, false);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "p.ts", .icon = test_ts_icon, .pinned = false },
    };
    try strip.draw(&tabs, 0, &hits, .{});
    var col = hits.items[0].start;
    var found_italic = false;
    while (col < hits.items[0].end) : (col += 1) {
        if (strip.surface.grid().attrs[col] & ui.cell.Attr.italic != 0) found_italic = true;
    }
    try std.testing.expect(found_italic);
}

test "tabBar: title action reserves the right corner and reports its hit" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 30, false);
    defer strip.deinit();
    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "a.md", .icon = test_file_icon },
        .{ .label = "b.md", .icon = test_file_icon },
    };
    var action = Action.init(allocator, "open", "Open Preview", "open-preview", true, null, &hits);
    defer action.deinit();
    var toolbar = std.array_list.Managed(ToolbarHit).init(allocator);
    defer toolbar.deinit();
    try strip.draw(&tabs, 0, &hits, .{
        .primary_actions = &.{action.interface()},
        .toolbar_hits = &toolbar,
        .drop_index = 2,
    });
    const action_hit = toolbar.items[0];
    try std.testing.expectEqual(@as(usize, 27), action_hit.start);
    try std.testing.expectEqual(@as(usize, 30), action_hit.end);
    try std.testing.expectEqual(@as(u32, 0x25EB), strip.surface.grid().cluster[strip.surface.grid().index(28, 0)]);
    try std.testing.expectEqual(@as(u32, 0x2315), strip.surface.grid().cluster[strip.surface.grid().index(29, 0)]);
    for (hits.items) |hit| try std.testing.expect(hit.end <= 27);
}

test "tabBar: narrow toolbar keeps both terminal dropdown buttons beside the active tab" {
    const allocator = std.testing.allocator;
    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();
    const tabs = [_]TabInfo{.{ .label = "long terminal title", .icon_text = "❯" }};
    for ([_]usize{ 12, 15, 32 }) |cols| {
        var strip = try Strip.init(allocator, cols, false);
        defer strip.deinit();
        var primary = Action.init(allocator, "new", "New Terminal", "plus", true, null, &hits);
        defer primary.deinit();
        var toolbar = std.array_list.Managed(ToolbarHit).init(allocator);
        defer toolbar.deinit();
        try strip.draw(&tabs, 0, &hits, .{ .primary_actions = &.{primary.interface()}, .toolbar_hits = &toolbar, .dropdown_action = "new" });
        const action = toolbar.items[0];
        try std.testing.expectEqual(cols - 5, action.start);
        try std.testing.expectEqual(cols - 2, action.dropdown_start.?);
        try std.testing.expectEqual(cols, action.end);
        try std.testing.expectEqual(@as(u32, '+'), strip.surface.grid().cluster[action.start + 1]);
        try std.testing.expectEqual(@as(u32, '⌄'), strip.surface.grid().cluster[action.end - 1]);
        try std.testing.expect(hits.items[0].end <= action.start);
    }
}

test "tabBar: strip paints the resolved file icons and leaves iconless tabs unpadded" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 70, false);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "app.js", .icon = test_file_icon },
        .{ .label = "app.ts", .icon = test_ts_icon },
        .{ .label = "notes.unknown", .icon = test_file_icon },
        .{ .label = "no-file", .icon = null },
    };
    try strip.draw(&tabs, 0, &hits, .{});

    const expected = [_]file_icon.Icon{
        test_file_icon,
        test_ts_icon,
        test_file_icon,
    };
    for (expected, 0..) |icon, index| {
        const icon_col = hits.items[index].start + 1;
        try std.testing.expectEqual(@as(u32, icon.glyph), strip.surface.grid().cluster[strip.surface.grid().index(icon_col, 0)]);
        try std.testing.expectEqual(ui.cell.packColor(icon.color), strip.surface.grid().fg[strip.surface.grid().index(icon_col, 0)]);
    }
    // The label starts in the first cell when the tab has no icon.
    try std.testing.expectEqual(@as(u32, 'n'), strip.surface.grid().cluster[strip.surface.grid().index(hits.items[3].start + 1, 0)]);
}

test "tabBar: drop index follows the tab halves" {
    const hits = [_]Hit{
        .{ .start = 2, .end = 10, .index = 0 },
        .{ .start = 11, .end = 20, .index = 1 },
    };
    try std.testing.expectEqual(@as(usize, 0), dropIndexAt(&hits, 2, 3));
    try std.testing.expectEqual(@as(usize, 0), dropIndexAt(&hits, 6, 3));
    try std.testing.expectEqual(@as(usize, 1), dropIndexAt(&hits, 7, 3));
    try std.testing.expectEqual(@as(usize, 1), dropIndexAt(&hits, 10, 3));
    try std.testing.expectEqual(@as(usize, 1), dropIndexAt(&hits, 15, 3));
    try std.testing.expectEqual(@as(usize, 2), dropIndexAt(&hits, 16, 3));
    try std.testing.expectEqual(@as(usize, 3), dropIndexAt(&hits, 25, 3));
    try std.testing.expectEqual(@as(usize, 0), dropIndexAt(&hits, 0, 3));
    try std.testing.expectEqual(@as(usize, 0), dropIndexAt(&[_]Hit{}, 0, 3));
}

test "tabBar: drop preview marks the insertion cell" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 30, false);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "a.txt", .icon = test_file_icon },
        .{ .label = "b.txt", .icon = test_file_icon },
    };

    try strip.draw(&tabs, 0, &hits, .{ .drop_index = 1 });
    try std.testing.expectEqual(@as(u32, 0x258F), strip.surface.grid().cluster[strip.surface.grid().index(hits.items[1].start, 0)]);

    // An end-of-strip insertion prefers the free cell after the last tab.
    try strip.draw(&tabs, 0, &hits, .{ .drop_index = 2 });
    try std.testing.expectEqual(@as(u32, 0x258F), strip.surface.grid().cluster[strip.surface.grid().index(hits.items[1].end, 0)]);
}

test "tabBar: drop preview uses a cell-border stroke when available" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 30, true);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "a.txt", .icon = test_file_icon },
        .{ .label = "b.txt", .icon = test_file_icon },
    };
    try strip.draw(&tabs, 0, &hits, .{
        .drop_index = 1,
        .cell_borders = true,
    });
    const set = strip.surface.grid().borderSetAt(hits.items[1].start, 0);
    try std.testing.expect(set.strokeAt(ui.cell_border.Segment.left) != null);
}

test "tabBar: hover background and last-pinned separator" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 40, false);
    defer strip.deinit();

    var hits = std.array_list.Managed(Hit).init(allocator);
    defer hits.deinit();

    const tabs = [_]TabInfo{
        .{ .label = "a.txt", .icon = test_file_icon, .pinned = true },
        .{ .label = "b.txt", .icon = test_file_icon, .pinned = false },
    };
    try strip.draw(&tabs, 0, &hits, .{ .hovered = 1 });

    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 31, .g = 31, .b = 31 }),
        strip.surface.grid().bg[strip.surface.grid().index(hits.items[1].start + 1, 0)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 204, .g = 195, .b = 195 }),
        strip.surface.grid().fg[strip.surface.grid().index(hits.items[1].start - 1, 0)],
    );
}

test "tabBar: drag image renders the dragged tab as an overlay DOM row" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 24, true);
    defer strip.deinit();

    const doc = strip.document();
    const drop_css = @import("../../../../browser/parts/editor/media/editordroptarget_css.zig");
    _ = try doc.registerSheet(drop_css.sheet);
    const ghost = try doc.createElement(.div);
    try ghost.addClass(drop_css.Class.editor_drop_overlay);
    try ghost.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 12 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    });
    _ = try strip.root.appendChild(ghost);
    try tabs_control.drawDragImage(doc, ghost, .{
        .tab = .{ .label = "b.ts", .icon = test_ts_icon, .dirty = true },
        .width = 12,
    }, null, true);
    try strip.surface.paintFrame();

    const grid = strip.surface.grid();
    const text = try grid.rowText(allocator, 0);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "b.ts") != null);
    // The active tab background and its icon/label come from the strip theme.
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 30, .g = 30, .b = 30 }), grid.bg[grid.index(1, 0)]);
    try std.testing.expectEqual(@as(u32, 0xE628), grid.cluster[grid.index(1, 0)]);
    // A dirty tab shows its dot in the reserved close cell.
    try std.testing.expectEqual(@as(u32, 0x25CF), grid.cluster[grid.index(10, 0)]);
    // The image and its nested icon, label and dirty dot must leave the
    // underlying drop target reachable, even after the hit grid is cached.
    for (0..12) |x| {
        try std.testing.expectEqual(strip.root, (try strip.surface.elementFromPoint(x, 0)).?);
        try std.testing.expectEqual(ui.Pointer.default, (try strip.surface.pointerAt(x, 0)).?);
    }
    try std.testing.expect(ghost.style().border == null);
}

test "tabBar: label drag image truncates and uses the focus outline" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 14, true);
    defer strip.deinit();

    const doc = strip.document();
    const ghost = try doc.createElement(.div);
    try ghost.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    });
    _ = try strip.root.appendChild(ghost);
    try tabs_control.drawDragImage(doc, ghost, .{
        .label = "very-long-name.ts",
        .width = 10,
    }, null, true);
    try strip.surface.paintFrame();

    const grid = strip.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x2026), grid.cluster[grid.index(9, 0)]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 4, .g = 57, .b = 94 }), grid.bg[grid.index(1, 0)]);
    // The .monaco-drag-image outline becomes a one-cell protocol border.
    try std.testing.expectEqual(@as(f64, 1), ghost.style().border.?.top.?);
    try std.testing.expect(grid.borderSetAt(0, 0).strokeAt(ui.cell_border.Segment.top) != null);
    try std.testing.expect(grid.borderSetAt(9, 0).strokeAt(ui.cell_border.Segment.right) != null);
}

test "Workbench: tab close button honors the off setting" {
    try std.testing.expect(tabCloseButtonVisible("right"));
    try std.testing.expect(tabCloseButtonVisible("left"));
    try std.testing.expect(!tabCloseButtonVisible("off"));
}
