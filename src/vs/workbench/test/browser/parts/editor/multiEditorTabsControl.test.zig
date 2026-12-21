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
        hits: *std.ArrayList(Hit),
        options: tabs_control.DrawOptions,
    ) !void {
        const dom_doc = self.document();
        self.root.clearChildren();
        var dom = TabDom.init(dom_doc, self.root, 0, 0, dom_doc.cols, 1);
        try dom.drawDom(tabs, active, self.allocator, hits, options, null);
        try self.surface.paintFrame();
    }
};

const test_file_icon = file_icon.Icon{ .glyph = 0xF15B, .color = .{ .r = 180, .g = 180, .b = 180 } };
const test_ts_icon = file_icon.Icon{ .glyph = 0xE628, .color = .{ .r = 49, .g = 120, .b = 198 } };

test "tabBar draws labels, active state and hits" {
    const allocator = std.testing.allocator;
    var strip = try Strip.init(allocator, 32, false);
    defer strip.deinit();

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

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

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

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

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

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

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);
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

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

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

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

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
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

    const tabs = [_]TabInfo{
        .{ .label = "a.md", .icon = test_file_icon },
        .{ .label = "b.md", .icon = test_file_icon },
    };
    var action = Action.init(allocator, "open", "Open Preview", "open-preview", true, null, &hits);
    defer action.deinit();
    var toolbar: std.ArrayList(ToolbarHit) = .empty;
    defer toolbar.deinit(allocator);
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
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);
    const tabs = [_]TabInfo{.{ .label = "long terminal title", .icon_text = "❯" }};
    for ([_]usize{ 12, 15, 32 }) |cols| {
        var strip = try Strip.init(allocator, cols, false);
        defer strip.deinit();
        var primary = Action.init(allocator, "new", "New Terminal", "plus", true, null, &hits);
        defer primary.deinit();
        var toolbar: std.ArrayList(ToolbarHit) = .empty;
        defer toolbar.deinit(allocator);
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

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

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

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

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

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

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

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);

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

/// Exercise the mounted group with the same desktop bootstrap as the TUI.
/// The standalone strip tests above remain in the workbench test layer.
pub fn Tests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const Workbench = Desktop.TerminalWorkbench;
    const fixture = @import("../../workbenchTestServices.zig");
    const TestWindow = fixture.TestWindow(Workbench, createView);
    const seedFile = fixture.seedFile;
    const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
    const renderFrame = Desktop.renderFrame;
    const finishConfigurationUpdates = native.finishConfigurationUpdates;
    return struct {
        const dispatchDomPointer = TestWindow.dispatchDomPointer;

        test "Shift-click keeps the selection anchor in each group" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(a, std.testing.io, &tmp, "a.txt", "a");
            defer a.free(first);
            const middle = try seedFile(a, std.testing.io, &tmp, "b.txt", "b");
            defer a.free(middle);
            const last = try seedFile(a, std.testing.io, &tmp, "c.txt", "c");
            defer a.free(last);
            const window = try TestWindow.init(a, std.testing.io, &.{ first, middle, last }, 160, 24);
            defer window.deinit();
            const wb = window.workbench;
            const left = wb.activePane().?;
            try wb.group_actions.activateIndex(1);
            try wb.commands.execute("workbench.action.splitEditorRight");
            const right = wb.activePane().?;
            const click = struct {
                fn run(w: *Workbench, pane: anytype, index: usize, shift: bool) !void {
                    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
                    defer out.deinit();
                    try renderFrame(w, &out.writer);
                    try std.testing.expect(pane.hits.items.len > index);
                    var event = ui.MouseEvent{
                        .kind = .down,
                        .x = pane.hits.items[index].start + 1,
                        .y = pane.rect.y.snap(),
                        .button = .left,
                        .mods = .{ .shift = shift },
                    };
                    var release = event;
                    release.kind = .up;
                    _ = try w.window_events.dispatchPointerInput(w.ui_window, &event);
                    _ = try w.window_events.dispatchPointerInput(w.ui_window, &release);
                    try std.testing.expectEqual(pane, w.activePane().?);
                }
            }.run;
            try click(wb, left, 2, true);
            try std.testing.expectEqual(2, left.group.model.selection.items.len);
            try click(wb, right, 0, false);
            try click(wb, left, 0, true);
            try std.testing.expectEqual(2, left.group.model.selection.items.len);
            try std.testing.expect(left.group.model.isSelected(.{ .editor = left.tabs.items[1].input }));
            try std.testing.expect(!left.group.model.isSelected(.{ .editor = left.tabs.items[2].input }));
        }

        test "Workbench: deleted file tab follows removal and recreation" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const time = @import("../../../../../base/common/timeCompat.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "Z file.txt", .data = "before" });
            const path = try tmp.dir.realPathFileAlloc(io, "Z file.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 80, 10);
            defer window.deinit();
            const wb = window.workbench;
            const settings = try seedFile(a, io, &tmp, "settings.json", "{}");
            defer a.free(settings);
            try wb.setUserSettingsPaths(&.{settings});
            try wb.setWorkspaceFolders(&.{std.fs.path.dirname(path).?});
            try TestWindow.restoreContributions(wb);
            const ready = time.milliTimestamp(io) + 5000;
            while (!wb.disk_resource_provider.isWatchReady()) {
                if (time.milliTimestamp(io) >= ready) return error.WatcherNotReady;
                _ = wb.window_events.dispatch(time.milliTimestamp(io));
                try io.sleep(.fromMilliseconds(5), .awake);
            }
            const model = wb.text_file_model_manager.get(wb.activeTab().?.editor.model.uri()).?;
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const grid = wb.ui_window.grid();
            const start = grid.index(0, wb.activePane().?.rect.y.snap());
            const label = start + (std.mem.indexOfScalar(u32, grid.cluster[start..][0..80], 'Z') orelse return error.MissingTab);
            const normal = grid.fg[label];
            try std.testing.expect(grid.attrs[label] & ui.cell.Attr.strikethrough == 0);

            try tmp.dir.deleteFile(io, "Z file.txt");
            const until = time.milliTimestamp(io) + 5000;
            while (!model.isOrphaned()) {
                if (time.milliTimestamp(io) >= until) return error.NoDeleteEvent;
                _ = wb.window_events.dispatch(time.milliTimestamp(io));
                try io.sleep(.fromMilliseconds(5), .awake);
            }
            try renderFrame(wb, &out.writer);
            const deleted = wb.ui_window.grid();
            try std.testing.expect(deleted.attrs[label] & ui.cell.Attr.strikethrough != 0);
            const error_color: ui.Color = if (wb.theme_controller.theme_palette) |palette|
                palette.colorOptional("list.errorForeground") orelse return error.MissingErrorColor
            else
                .{ .r = 248, .g = 128, .b = 112 };
            try std.testing.expectEqual(ui.cell.packColor(error_color), deleted.fg[label]);
            try std.testing.expect(deleted.fg[label] != normal);
            try std.testing.expect(deleted.attrs[label - 1] & ui.cell.Attr.strikethrough == 0);
            try std.testing.expect(!wb.activeTab().?.editor.isDirty());

            try wb.setUserConfigurationValue("workbench.editor.decorations.colors", .{ .bool = false });
            try renderFrame(wb, &out.writer);
            try std.testing.expect(wb.ui_window.grid().attrs[label] & ui.cell.Attr.strikethrough != 0);
            try std.testing.expectEqual(normal, wb.ui_window.grid().fg[label]);
            try wb.setUserConfigurationValue("workbench.editor.decorations.colors", .{ .bool = true });
            try tmp.dir.writeFile(io, .{ .sub_path = "Z file.txt", .data = "after" });
            const recreated = time.milliTimestamp(io) + 5000;
            while (model.isOrphaned()) {
                if (time.milliTimestamp(io) >= recreated) return error.NoRecreationEvent;
                _ = wb.window_events.dispatch(time.milliTimestamp(io));
                try io.sleep(.fromMilliseconds(5), .awake);
            }
            try renderFrame(wb, &out.writer);
            const restored = wb.ui_window.grid();
            try std.testing.expect(restored.attrs[label] & ui.cell.Attr.strikethrough == 0);
            try std.testing.expectEqual(normal, restored.fg[label]);
        }

        test "Workbench: duplicate tab labels show their directories" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "a/same.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "b/same.txt", "beta");
            defer allocator.free(path_b);

            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 80, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings});
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            const row = try workbench.ui_window.grid().rowText(allocator, pane.rect.y.snap());
            defer allocator.free(row);
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, row, "same.txt"));
            try std.testing.expect(std.mem.indexOf(u8, row, "a") != null);
            try std.testing.expect(std.mem.indexOf(u8, row, "b") != null);

            // One inactive editor changing its label can disambiguate both tabs.
            // The two model events in this turn share a single presentation.
            var requests: usize = 0;
            workbench.ui_window.setPresentationScheduler(.{ .context = &requests, .request = struct {
                fn request(context: *anyopaque) void {
                    const count: *usize = @ptrCast(@alignCast(context));
                    count.* += 1;
                }
            }.request });
            defer workbench.ui_window.setPresentationScheduler(null);
            const inactive = if (pane.activeTab() == pane.tabs.items[0]) pane.tabs.items[1] else pane.tabs.items[0];
            const input = inactive.input;
            const original = input.get_name_fn;
            defer input.get_name_fn = original;
            input.get_name_fn = struct {
                fn name(_: *const EditorInput) []const u8 {
                    return "renamed.txt";
                }
            }.name;
            // A presentation without a label event keeps the group's current labels.
            try renderFrame(workbench, &out.writer);
            const retained = try workbench.ui_window.grid().rowText(allocator, pane.rect.y.snap());
            defer allocator.free(retained);
            try std.testing.expectEqualStrings(row, retained);
            try input.fireLabel();
            try std.testing.expect(pane.title_control.tab_labels == null);
            try pane.activeTab().?.input.fireLabel();
            try std.testing.expectEqual(@as(usize, 1), requests);
            try renderFrame(workbench, &out.writer);
            const updated = try workbench.ui_window.grid().rowText(allocator, pane.rect.y.snap());
            defer allocator.free(updated);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, updated, "same.txt"));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, updated, "renamed.txt"));

            try workbench.setUserConfigurationValue("workbench.editor.labelFormat", .{ .string = "short" });
            try std.testing.expectEqual(.short, pane.title_control.label_format);
            try renderFrame(workbench, &out.writer);
            const described = try workbench.ui_window.grid().rowText(allocator, pane.rect.y.snap());
            defer allocator.free(described);
            try std.testing.expect(std.mem.indexOf(u8, described, "same.txt ") != null);
            try std.testing.expect(!std.mem.eql(u8, updated, described));
            try workbench.setUserConfigurationValue("workbench.editor.labelFormat", .{ .string = "default" });
            try std.testing.expectEqual(.default, pane.title_control.label_format);
        }

        test "Workbench: tab overflow lists clipped tabs" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "overflow_a.txt", "a");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "overflow_b.txt", "b");
            defer allocator.free(path_b);
            const path_c = try seedFile(allocator, io, &tmp, "overflow_c.txt", "c");
            defer allocator.free(path_c);
            const path_d = try seedFile(allocator, io, &tmp, "overflow_d.txt", "d");
            defer allocator.free(path_d);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b, path_c, path_d }, 28, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            try std.testing.expect(pane.hits.items.len > 0);
            try std.testing.expect(pane.hits.items.len < pane.tabs.items.len);
            const first_hit = pane.hits.items[0].start;
            try std.testing.expect(first_hit > 0);

            var down = ui.MouseEvent{
                .kind = .down,
                .x = pane.rect.x.snap(),
                .y = pane.rect.y.snap(),
                .button = .left,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &down));
            try std.testing.expect(!workbench.isQuickAccessOpen());
            try std.testing.expect(workbench.context_menu_service.current != null);
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
            const hidden_name = try allocator.dupe(u8, workbench.context_menu_service.current.?.popup.?.focusedItem().?.label);
            defer allocator.free(hidden_name);

            var enter = ui.KeyEvent{ .key = .enter };
            _ = workbench.context_menu_service.handleKey(&enter);
            try std.testing.expectEqualStrings(hidden_name, workbench.activeTab().?.input.getName());
        }

        test "Workbench: tab context menu closes the tab" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "menu_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "menu_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            var down = ui.MouseEvent{
                .kind = .down,
                .x = pane.hits.items[0].start + 1,
                .y = pane.rect.y.snap(),
                .button = .right,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &down));
            try std.testing.expect(!workbench.isQuickAccessOpen());
            try std.testing.expect(workbench.context_menu_service.current != null);
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
            try std.testing.expectEqualStrings("Close", workbench.context_menu_service.current.?.popup.?.focusedItem().?.label);

            var enter = ui.KeyEvent{ .key = .enter };
            _ = workbench.context_menu_service.handleKey(&enter);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
        }

        test "Workbench: tab context menu closes to the right" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "right_a.txt", "a");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "right_b.txt", "b");
            defer allocator.free(path_b);
            const path_c = try seedFile(allocator, io, &tmp, "right_c.txt", "c");
            defer allocator.free(path_c);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b, path_c }, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            var down = ui.MouseEvent{
                .kind = .down,
                .x = pane.hits.items[0].start + 1,
                .y = pane.rect.y.snap(),
                .button = .right,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &down));
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
            for (0..2) |_| try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .down }));
            var enter = ui.KeyEvent{ .key = .enter };
            _ = workbench.context_menu_service.handleKey(&enter);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
        }

        test "Workbench: tab context menu splits the captured tab" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "split_a.txt", "a");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "split_b.txt", "b");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            var down = ui.MouseEvent{
                .kind = .down,
                .x = pane.hits.items[0].start + 1,
                .y = pane.rect.y.snap(),
                .button = .right,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &down));
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
            for (0..6) |_| try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .down }));
            var enter = ui.KeyEvent{ .key = .enter };
            _ = workbench.context_menu_service.handleKey(&enter);

            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqualStrings("split_a.txt", workbench.activeTab().?.input.getName());
        }

        test "Workbench: tab context menu closes saved tabs" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "saved_a.txt", "a");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "saved_b.txt", "b");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            var down = ui.MouseEvent{
                .kind = .down,
                .x = pane.hits.items[0].start + 1,
                .y = pane.rect.y.snap(),
                .button = .right,
            };
            try std.testing.expect(dispatchDomPointer(workbench, &down));
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
            for (0..3) |_| try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .down }));
            var enter = ui.KeyEvent{ .key = .enter };
            _ = workbench.context_menu_service.handleKey(&enter);
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
        }

        const dispatchCapturedPointer = TestWindow.dispatchCapturedPointer;

        fn dispatchTabPointer(workbench: *Workbench, mouse: *const ui.MouseEvent) bool {
            var event = mouse.*;
            return workbench.window_events.dispatchPointerInput(workbench.ui_window, &event) catch false;
        }

        test "Workbench: focused DOM tabs navigate, retain focus across redraw and open their menu" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(b);
            const window = try TestWindow.init(allocator, io, &.{ a, b }, 80, 10);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.group_actions.activateIndex(0);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            const root = pane.tab_dom_root.?;
            const doc = root.ownerDocument();
            var child = root.firstChild();
            while (child) |node| : (child = node.nextSibling()) {
                const index = node.getAttribute("data-tab") orelse continue;
                if (std.mem.eql(u8, index, "0")) {
                    _ = node.focus();
                    break;
                }
            } else return error.MissingTab;
            var right = ui.KeyEvent{ .key = .right };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &right, null));
            try std.testing.expectEqual(pane.tabAtIndex(allocator, 1), pane.activeTab());
            try workbench.resize(95, 12);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(root, pane.tab_dom_root.?);
            try std.testing.expectEqualStrings("1", doc.focusedElement().?.getAttribute("data-tab").?);
            var edge = ui.KeyEvent{ .key = .right };
            try std.testing.expect(!ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &edge, null));
            var home = ui.KeyEvent{ .key = .home };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &home, null));
            try std.testing.expectEqual(pane.tabAtIndex(allocator, 0), pane.activeTab());
            var menu = ui.KeyEvent{ .key = .f10, .mods = .{ .shift = true } };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &menu, null));
            try std.testing.expect(workbench.context_menu_service.current != null);
        }

        test "Workbench: double click pins a preview tab and toggles a pinned group" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "dblclick.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 40, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.openPreviewPath(path);
            try workbench.activeTab().?.ensureControllers();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.activePane().?;
            const hit = pane.hits.items[0];
            const x = hit.start + 1;
            const y = pane.rect.y.snap();
            var first = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try std.testing.expect(dispatchTabPointer(workbench, &first));
            try std.testing.expect(!pane.group.model.isPinned(.{ .editor = workbench.activeTab().?.input }));
            // A real terminal also delivers the release between the two presses.
            var up = ui.MouseEvent{ .kind = .up, .x = x, .y = y, .button = .left };
            try std.testing.expect(dispatchTabPointer(workbench, &up));
            // Simulate a slow second click caused by the first activation's work.
            workbench.editor_drop_target.last_tab_click.?.at_ms -= 700;
            var second = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try std.testing.expect(dispatchTabPointer(workbench, &second));
            try std.testing.expect(pane.group.model.isPinned(.{ .editor = workbench.activeTab().?.input }));
            try std.testing.expect(workbench.part.maximized_group == null);

            // The UI repaints the now-pinned label without italics.
            try renderFrame(workbench, &out.writer);
            const hit_after = pane.hits.items[0];
            var col = hit_after.start;
            while (col < hit_after.end) : (col += 1) {
                try std.testing.expect(fixture.isItalic(workbench.ui_window, col, y) == false);
            }

            // A second double click on the now-pinned tab expands the group.
            var third = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try std.testing.expect(dispatchTabPointer(workbench, &third));
            var fourth = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try std.testing.expect(dispatchTabPointer(workbench, &fourth));
            try std.testing.expect(workbench.part.maximized_group == pane);

            // And another double click restores the split layout.
            try renderFrame(workbench, &out.writer);
            var fifth = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try std.testing.expect(dispatchTabPointer(workbench, &fifth));
            var sixth = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try std.testing.expect(dispatchTabPointer(workbench, &sixth));
            try std.testing.expect(workbench.part.maximized_group == null);
        }

        test "Workbench: double click still pins after a jittery drag starts" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "jitter.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 40, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.openPreviewPath(path);
            try workbench.activeTab().?.ensureControllers();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.activePane().?;
            const hit = pane.hits.items[0];
            const x = hit.start + 1;
            const y = pane.rect.y.snap();
            var first = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try std.testing.expect(dispatchDomPointer(workbench, &first));

            // Hand jitter turns the pending click into a drag before the second press.
            var jitter = ui.MouseEvent{ .kind = .move, .x = x + 3, .y = y, .button = .left };
            try std.testing.expect(dispatchCapturedPointer(workbench, &jitter));
            try std.testing.expect(workbench.editor_drop_target.editor_drag.active);

            var second = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try std.testing.expect(!dispatchCapturedPointer(workbench, &second));
            try std.testing.expect(dispatchDomPointer(workbench, &second));
            try std.testing.expect(pane.group.model.isPinned(.{ .editor = workbench.activeTab().?.input }));
        }

        test "Workbench: right click on a tab neither closes nor activates it" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "right_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "right_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            const tab_x = pane.hits.items[0].start + 1;
            const tab_y = pane.rect.y.snap();
            var down = ui.MouseEvent{ .kind = .down, .x = tab_x, .y = tab_y, .button = .right };
            try std.testing.expect(dispatchDomPointer(workbench, &down));
            try std.testing.expect(!workbench.isQuickAccessOpen());
            try std.testing.expect(workbench.context_menu_service.current != null);
            var release = down;
            release.kind = .up;
            try std.testing.expect(workbench.context_menu_service.handleMouse(&release, &workbench.ui_window.pointer));
            try std.testing.expect(workbench.context_menu_service.current != null);
            try std.testing.expectEqual(tab_x, workbench.context_menu_service.current.?.popup.?.options.x.?);
            try std.testing.expectEqual(tab_y, workbench.context_menu_service.current.?.popup.?.options.y.?);
            var escape = ui.KeyEvent{ .key = .escape };
            _ = workbench.context_menu_service.handleKey(&escape);

            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            try std.testing.expectEqualStrings("right_b.txt", workbench.activeTab().?.input.getName());
        }

        test "Workbench: hiding the tab row reclaims it for content" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "hidden_tabs.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const pane = workbench.part.group_views.items[0];
            pane.setBreadcrumbsVisible(false);
            pane.setTabsVisible(false);
            pane.layout();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const row = try workbench.ui_window.grid().rowText(allocator, pane.rect.y.snap());
            defer allocator.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "alpha") != null);
            try std.testing.expect(std.mem.indexOf(u8, row, "hidden_tabs.txt") == null);
        }

        test "duplicate tab names with identical parent names show their distinguishing directory" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const left = try seedFile(allocator, io, &tmp, "left/src/main.txt", "left");
            defer allocator.free(left);
            const right = try seedFile(allocator, io, &tmp, "right/src/main.txt", "right");
            defer allocator.free(right);
            const workbench_window = try TestWindow.init(allocator, io, &.{ left, right }, 180, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var writer: std.Io.Writer.Allocating = .init(allocator);
            defer writer.deinit();
            try renderFrame(workbench, &writer.writer);
            const title_y = ui.cell.snap(workbench.part.activeView().?.rect.floatY());
            const titles = try workbench.ui_window.grid().rowText(allocator, title_y);
            defer allocator.free(titles);
            try std.testing.expect(std.mem.indexOf(u8, titles, "left") != null);
            try std.testing.expect(std.mem.indexOf(u8, titles, "right") != null);
            _ = try workbench.closeActive();
            try renderFrame(workbench, &writer.writer);
            const remaining = try workbench.ui_window.grid().rowText(allocator, title_y);
            defer allocator.free(remaining);
            try std.testing.expect(std.mem.indexOf(u8, remaining, "main.txt") != null);
            try std.testing.expect(std.mem.indexOf(u8, remaining, "left") == null);
            try std.testing.expect(std.mem.indexOf(u8, remaining, "right") == null);
        }

        test "Missing commands: tab navigation uses the group actions and layout settings" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(allocator, io, &tmp, "first.txt", "first");
            defer allocator.free(first);
            const second = try seedFile(allocator, io, &tmp, "second.txt", "second");
            defer allocator.free(second);
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            const window = try TestWindow.init(allocator, io, &.{ first, second }, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.commands.execute("workbench.action.firstEditorInGroup");
            try std.testing.expectEqualStrings(first, wb.activeTab().?.editor.path);
            try wb.commands.execute("workbench.action.nextEditor");
            try std.testing.expectEqualStrings(second, wb.activeTab().?.editor.path);
            try wb.commands.execute("workbench.action.nextEditorInGroup");
            try std.testing.expectEqualStrings(first, wb.activeTab().?.editor.path);
            try wb.commands.execute("workbench.action.openEditorAtIndex2");
            try std.testing.expectEqualStrings(second, wb.activeTab().?.editor.path);
            try wb.commands.execute("workbench.action.previousEditorInGroup");
            try std.testing.expectEqualStrings(first, wb.activeTab().?.editor.path);
            const keys = &wb.context_keys;
            try wb.commands.execute("workbench.action.hideEditorTabs");
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqualStrings("none", keys.getValue("config.workbench.editor.showTabs").string);
            try wb.commands.execute("workbench.action.showEditorTab");
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqualStrings("single", keys.getValue("config.workbench.editor.showTabs").string);
            try wb.commands.execute("workbench.action.showMultipleEditorTabs");
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqualStrings("multiple", keys.getValue("config.workbench.editor.showTabs").string);
            try wb.commands.execute("workbench.action.moveSideBarRight");
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqualStrings("right", keys.getValue("config.workbench.sideBar.location").string);
            try wb.commands.execute("workbench.action.toggleSidebarPosition");
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqualStrings("left", keys.getValue("config.workbench.sideBar.location").string);
            try wb.commands.execute("workbench.action.toggleStatusbarVisibility");
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!keys.getValue("config.workbench.statusBar.visible").boolean);
        }
    };
}

const Io = std.Io;
