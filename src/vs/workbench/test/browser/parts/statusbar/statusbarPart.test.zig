// Port of the terminal-adapted cases from
// `src/vs/workbench/test/browser/parts/statusbar/statusbarPart.test.ts`.
//
// The mounted terminal cases cover focused navigation, visibility, entry
// actions and tooltips. Separate window chrome and CSS are not exercised.

const std = @import("std");
const ui = @import("ui");
const part_mod = @import("../../../../browser/parts/statusbar/statusbarPart.zig");
const StatusbarPart = part_mod.StatusbarPart;
const item_mod = @import("../../../../browser/parts/statusbar/statusbarItem.zig");
const StatusbarItem = item_mod.StatusbarItem;
const statusbar = @import("../../../../services/statusbar/browser/statusbar.zig");

fn rowText(window: *ui.Window, row: usize) ![]u8 {
    return window.grid().rowText(std.testing.allocator, row);
}

test "StatusbarPart: horizontal padding stays outside entry hit and hover areas" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 24, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);
    const left = try part.addEntry(.{ .name = "left", .text = "L" }, "left", .left, .{ .number = 1 });
    const right = try part.addEntry(.{ .name = "right", .text = "R" }, "right", .right, .{ .number = 1 });
    _ = try part.addEntry(.{ .name = "second right", .text = "X" }, "other", .right, .{ .number = 2 });

    const background = ui.cell.packColor(.{ .r = 0, .g = 122, .b = 204 });
    for ([_]usize{ 24, 5, 2, 1 }) |width| {
        for ([_]@TypeOf(left.handle){ left.handle, right.handle }) |handle| {
            part.setHovered(handle);
            try part.render(ui.Rect.fromFloats(0, 0, @floatFromInt(width), 1), .{});
            try window.paintFrame();
            const row = try rowText(&window, 0);
            defer std.testing.allocator.free(row);
            for ([_]usize{ 0, width - 1 }) |column| {
                try std.testing.expectEqual(@as(u8, ' '), row[column]);
                try std.testing.expectEqual(background, window.grid().bg[window.grid().index(column, 0)]);
                try std.testing.expectEqual(@as(part_mod.Hit, .part), (try part.hitAt(column, 0)).?);
            }
            if (width == 24) {
                try std.testing.expectEqual(@as(u8, 'L'), row[1]);
                try std.testing.expectEqual(@as(u8, 'R'), row[22]);
                try std.testing.expectEqual(part_mod.Hit{ .entry = left.handle }, (try part.hitAt(1, 0)).?);
                try std.testing.expectEqual(part_mod.Hit{ .entry = right.handle }, (try part.hitAt(22, 0)).?);
            }
        }
    }
}

test "StatusbarPart: left/right order, compact location and hit testing" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 24, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);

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

    try part.render(ui.Rect.fromFloats(0, 0, 24, 1), .{});

    try window.paintFrame();

    const row = try rowText(&window, 0);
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
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 16, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);

    const first = try part.addEntry(.{ .name = "first", .text = "A" }, "same", .left, .{ .number = 2 });
    const second = try part.addEntry(.{ .name = "second", .text = "B" }, "same", .left, .{ .number = 1 });

    try part.render(ui.Rect.fromFloats(0, 0, 16, 1), .{});

    try window.paintFrame();
    var row = try rowText(&window, 0);
    defer std.testing.allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "A") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "B") != null);

    part.updateEntryVisibility("same", false);
    try part.render(ui.Rect.fromFloats(0, 0, 16, 1), .{});
    try window.paintFrame();
    std.testing.allocator.free(row);
    row = try rowText(&window, 0);
    try std.testing.expect(std.mem.indexOf(u8, row, "A") == null);
    try std.testing.expect(std.mem.indexOf(u8, row, "B") == null);

    part.updateEntryVisibility("same", true);
    const override = try part.overrideEntry("same", .{ .text = "OVR" });
    defer override.dispose();
    try part.render(ui.Rect.fromFloats(0, 0, 16, 1), .{});
    try window.paintFrame();
    std.testing.allocator.free(row);
    row = try rowText(&window, 0);
    try std.testing.expect(std.mem.indexOf(u8, row, "OVR") != null);

    second.dispose();
    try part.render(ui.Rect.fromFloats(0, 0, 16, 1), .{});
    try window.paintFrame();
    std.testing.allocator.free(row);
    row = try rowText(&window, 0);
    try std.testing.expect(std.mem.indexOf(u8, row, "OVR") != null);
    first.dispose();
}

test "StatusbarPart: focus skips hidden entries and tooltip paints above" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 24, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);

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

    part.setHovered(first.handle);
    try part.render(ui.Rect.fromFloats(0, 1, 24, 1), .{});
    try window.paintFrame();
    const tooltip = try rowText(&window, 0);
    defer std.testing.allocator.free(tooltip);
    try std.testing.expect(std.mem.indexOf(u8, tooltip, "first tooltip") != null);

    const root = part.tooltip orelse return error.MissingTooltipBox;
    try std.testing.expectEqual(doc, root.ownerDocument());
    const root_style = root.computedStyle();
    try std.testing.expectEqual(ui.Position.absolute, root_style.position);
    try std.testing.expectEqual(ui.ComputedDimension{ .cells = ui.LayoutUnit.one }, root_style.height());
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
        window.grid().bg[window.grid().index(1, 0)],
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
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 30, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);
    _ = try part.addEntry(.{ .name = "left", .text = "L" }, "left", .left, .{ .number = 1 });
    _ = try part.addEntry(.{ .name = "r1", .text = "R1" }, "r1", .right, .{ .number = 3 });
    _ = try part.addEntry(.{ .name = "r2", .text = "R2" }, "r2", .right, .{ .number = 2 });
    _ = try part.addEntry(.{ .name = "r3", .text = "R3" }, "r3", .right, .{ .number = 1 });

    try part.render(ui.Rect.fromFloats(0, 0, 30, 1), .{});

    try window.paintFrame();
    const row = try rowText(&window, 0);
    defer std.testing.allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "R1") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "R2") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "R3") != null);
}

test "StatusbarPart: hover background covers only the hovered item" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 20, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);
    _ = try part.addEntry(.{ .name = "a", .text = "A" }, "a", .right, .{ .number = 3 });
    const middle = try part.addEntry(.{ .name = "b", .text = "B" }, "b", .right, .{ .number = 2 });
    _ = try part.addEntry(.{ .name = "c", .text = "C" }, "c", .right, .{ .number = 1 });

    part.setHovered(middle.handle);
    try part.render(ui.Rect.fromFloats(0, 0, 20, 1), .{});
    try window.paintFrame();

    const row = try rowText(&window, 0);
    defer std.testing.allocator.free(row);
    const middle_column = std.mem.indexOfScalar(u8, row, 'B').?;
    const hover_bg = ui.cell.packColor(StatusbarItem.init(.{
        .name = "b",
        .text = "B",
    }).labelBackground(true));

    var hover_start: ?usize = null;
    var hover_cells: usize = 0;
    for (0..window.grid().cols) |column| {
        if (window.grid().bg[window.grid().index(column, 0)] != hover_bg) continue;
        if (hover_start == null) hover_start = column;
        hover_cells += 1;
    }

    // The hover surface is the label content ("B"), not the item's one-cell
    // padding; a padded cell beside a one-cell icon reads as a misplaced
    // background in the terminal.
    try std.testing.expectEqual(@as(usize, 1), hover_cells);
    try std.testing.expectEqual(middle_column, hover_start.?);
    try std.testing.expect(window.grid().bg[window.grid().index(middle_column - 1, 0)] != hover_bg);
    try std.testing.expect(window.grid().bg[window.grid().index(middle_column + 1, 0)] != hover_bg);
}

test "StatusbarPart: compact hover highlights hovered item brighter, partners subtler, and hit boxes do not overlap" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);

    const branch = try part.addEntry(.{ .name = "Branch", .text = "main" }, "status.scm.0", .left, .{ .number = 10000 });
    const provider = try part.addEntry(.{ .name = "Provider", .text = "repo" }, "status.scm.provider", .left, .{
        .location = .{
            .location = .{ .id = "status.scm.0", .priority = 10000 },
            .alignment = .left,
            .compact = true,
        },
    });
    const sync = try part.addEntry(.{ .name = "Sync", .text = "S" }, "status.scm.1", .left, .{
        .location = .{
            .location = .{ .id = "status.scm.0", .priority = 10000 },
            .alignment = .right,
            .compact = true,
        },
    });
    const problems = try part.addEntry(.{ .name = "Problems", .text = "0 0" }, "status.problems", .left, .{ .number = 50 });

    const standard_hover = ui.cell.packColor(item_mod.Theme.dark().standard_hover_background);
    const compact_hover = ui.cell.packColor(item_mod.Theme.dark().compact_hover_background);
    const base_bg = ui.cell.packColor(.{ .r = 0, .g = 122, .b = 204 });

    // Hovering "main" paints "main" with compact_hover_background and its
    // partners ("repo" and "S") with standard_hover_background, leaving
    // "Problems" at the base bar background.
    part.setHovered(branch.handle);
    try part.render(ui.Rect.fromFloats(0, 0, 40, 1), .{});
    try window.paintFrame();

    const row = try rowText(&window, 0);
    defer std.testing.allocator.free(row);
    const repo_col = std.mem.indexOf(u8, row, "repo").?;
    const main_col = std.mem.indexOf(u8, row, "main").?;
    const sync_col = std.mem.indexOfScalarPos(u8, row, main_col + 4, 'S').?;
    const prob_col = std.mem.indexOf(u8, row, "0 0").?;

    // The far-left item starts after the bar padding. The hover surface is
    // the label content; the 1-cell seams between entries keep the bar
    // background so each highlight hugs its own text.
    try std.testing.expectEqual(@as(usize, 1), repo_col);
    try std.testing.expectEqual(standard_hover, window.grid().bg[window.grid().index(repo_col, 0)]);
    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(repo_col + 4, 0)]);

    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(main_col - 1, 0)]);
    try std.testing.expectEqual(compact_hover, window.grid().bg[window.grid().index(main_col, 0)]);
    try std.testing.expectEqual(compact_hover, window.grid().bg[window.grid().index(main_col + 3, 0)]);
    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(main_col + 4, 0)]);

    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(sync_col - 1, 0)]);
    try std.testing.expectEqual(standard_hover, window.grid().bg[window.grid().index(sync_col, 0)]);
    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(sync_col + 1, 0)]);

    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(prob_col - 1, 0)]);
    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(prob_col, 0)]);

    // Hit testing matches each item's exact container box without overlap.
    try std.testing.expectEqual(part_mod.Hit{ .entry = provider.handle }, (try part.hitAt(repo_col + 4, 0)).?);
    try std.testing.expectEqual(part_mod.Hit{ .entry = branch.handle }, (try part.hitAt(main_col - 1, 0)).?);
    try std.testing.expectEqual(part_mod.Hit{ .entry = branch.handle }, (try part.hitAt(main_col + 4, 0)).?);
    try std.testing.expectEqual(part_mod.Hit{ .entry = sync.handle }, (try part.hitAt(sync_col - 1, 0)).?);
    try std.testing.expectEqual(part_mod.Hit{ .entry = sync.handle }, (try part.hitAt(sync_col + 1, 0)).?);
    try std.testing.expectEqual(part_mod.Hit{ .entry = problems.handle }, (try part.hitAt(prob_col - 1, 0)).?);

    // Transitive compact group: hovering "repo" also lights "S".
    part.setHovered(provider.handle);
    try part.render(ui.Rect.fromFloats(0, 0, 40, 1), .{});
    try window.paintFrame();
    try std.testing.expectEqual(compact_hover, window.grid().bg[window.grid().index(repo_col, 0)]);
    try std.testing.expectEqual(standard_hover, window.grid().bg[window.grid().index(main_col, 0)]);
    try std.testing.expectEqual(standard_hover, window.grid().bg[window.grid().index(sync_col, 0)]);
    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(prob_col, 0)]);

    // Hovering "Problems" (last left-aligned item) highlights the text only,
    // leaving the seam before "S" and the trailing padding untouched.
    part.setHovered(problems.handle);
    try part.render(ui.Rect.fromFloats(0, 0, 40, 1), .{});
    try window.paintFrame();
    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(sync_col + 1, 0)]);
    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(prob_col - 1, 0)]);
    try std.testing.expectEqual(standard_hover, window.grid().bg[window.grid().index(prob_col, 0)]);
    try std.testing.expectEqual(standard_hover, window.grid().bg[window.grid().index(prob_col + 2, 0)]);
    try std.testing.expectEqual(base_bg, window.grid().bg[window.grid().index(prob_col + 3, 0)]);
}

test "StatusbarService: terminal hint retains its last complete message" {
    var service = try part_mod.StatusbarService.init(std.testing.allocator);
    defer service.deinit();
    try service.initStatusHint();
    const hint = service.model().findEntry("workbench.hint").?;
    try std.testing.expectEqual(.right, hint.alignment);
    try std.testing.expectEqual(0, hint.priority.primary.number);
    try std.testing.expectEqualStrings("", hint.item.text());

    var message = "ready".*;
    service.interface().showHint(&message);
    message[0] = 'X';
    try std.testing.expectEqualStrings("ready", hint.item.text());
    const long: [256]u8 = @splat('x');
    service.setStatusHint("Opening {s}", .{&long});
    try std.testing.expectEqualStrings("ready", hint.item.text());
    service.setStatusHint("Opening {s}", .{"file"});
    try std.testing.expectEqualStrings("Opening file", hint.item.text());
    service.showHint("");
    try std.testing.expectEqualStrings("", hint.item.text());
}

const Io = std.Io;
const Position = @import("../../../../../editor/common/core/position.zig").Position;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

const EOL = @import("../../../../../editor/common/core/misc/eolCounter.zig").EOL;
pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const cursorCell = Desktop.cursorCell;
    const clickStatusEntry = TestWindow.clickStatusEntry;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const dispatchWindowShortcut = native.dispatchWindowShortcut;
    const setWideSidebar = native.setWideSidebar;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    return struct {
        test "Workbench: status bar context menu hides an entry" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "status_menu.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const model = &workbench.statusbar.main_part.model;
            const entry = if (model.findEntry("status.editor.mode")) |found| found else &model.entries()[0];
            const id = entry.id;
            try workbench.statusbar.main_part.showContextMenu(entry.handle, workbench.context_menu_api, .{ .x = 4, .y = 11, .opening_press = true }, .{ .layout_service = workbench.layout_api, .configuration_service = workbench.configuration_api });
            try std.testing.expect(!workbench.isQuickAccessOpen());
            try std.testing.expect(workbench.context_menu_service.current != null);
            for (workbench.context_menu_service.current.?.popup.?.items) |item| {
                if (item.type == .checkbox) try std.testing.expect(item.label.len > 0);
            }
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .end }));
            try std.testing.expect(std.mem.startsWith(u8, workbench.context_menu_service.current.?.popup.?.focusedItem().?.label, "Hide"));

            var enter = ui.KeyEvent{ .key = .enter };
            _ = workbench.context_menu_service.handleKey(&enter);
            try std.testing.expect(model.isHidden(id));
        }

        test "Workbench: status bar item visibility persists across profile reopens" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "status.txt", "alpha");
            defer allocator.free(path);
            const profile = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/profile.vscdb", .{tmp.sub_path});
            defer allocator.free(profile);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();

            // Hide the language, reopen and show it, then reopen once more.
            for ([_]bool{ true, false, true }, 0..) |visible, index| {
                const window = try TestWindow.initWithOptions(allocator, io, &.{path}, 120, 12, .{ .profile_storage_path = profile }, null);
                defer window.deinit();
                const wb = window.workbench;
                try renderFrame(wb, &out.writer);
                const row = try rowText(wb.ui_window, 11);
                defer allocator.free(row);
                try std.testing.expectEqual(visible, wb.statusbar.isEntryVisible("status.editor.mode"));
                try std.testing.expectEqual(visible, std.mem.indexOf(u8, row, "Plain Text") != null);
                try std.testing.expect(std.mem.indexOf(u8, row, "UTF-8") != null);
                if (index == 2) break;

                try wb.statusbar.main_part.showContextMenu(null, wb.context_menu_api, .{ .x = 4, .y = 11, .opening_press = true }, .{ .layout_service = wb.layout_api, .configuration_service = wb.configuration_api });
                try chooseContextMenuItem(wb, "Editor Language");
                try std.testing.expectEqual(!visible, wb.statusbar.isEntryVisible("status.editor.mode"));
                try wb.core.storage_api.flush(.shutdown);
            }
        }

        test "Workbench: status bar syncs visibility between open windows sharing a profile" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "sync.txt", "alpha");
            defer allocator.free(path);
            const profile = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/profile.vscdb", .{tmp.sub_path});
            defer allocator.free(profile);
            const options: window_fixture.WorkbenchOptions = .{ .profile_storage_path = profile };
            const a = try TestWindow.initWithOptions(allocator, io, &.{path}, 120, 12, options, null);
            defer a.deinit();
            const b = try TestWindow.initWithOptions(allocator, io, &.{path}, 120, 12, options, null);
            defer b.deinit();
            const now = @import("../../../../../base/common/timeCompat.zig").milliTimestamp;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            const id = "status.editor.mode";
            for ([_]bool{ false, true }) |visible| {
                const source = if (visible) b.workbench else a.workbench;
                const other = if (visible) a.workbench else b.workbench;
                try std.testing.expectEqual(!visible, other.statusbar.isEntryVisible(id));
                try source.statusbar.main_part.showContextMenu(null, source.context_menu_api, .{ .x = 4, .y = 11, .opening_press = true }, .{ .layout_service = source.layout_api, .configuration_service = source.configuration_api });
                try chooseContextMenuItem(source, "Editor Language");
                try std.testing.expectEqual(visible, source.statusbar.isEntryVisible(id));
                const deadline = now(io) + 5000;
                while (other.statusbar.isEntryVisible(id) != visible and now(io) < deadline) {
                    _ = source.window_events.dispatch(now(io));
                    _ = other.window_events.dispatch(now(io));
                    try std.Io.sleep(io, .fromMilliseconds(2), .awake);
                }
                try std.testing.expectEqual(visible, other.statusbar.isEntryVisible(id));
                try renderFrame(other, &out.writer);
                const row = try rowText(other.ui_window, 11);
                defer allocator.free(row);
                try std.testing.expectEqual(visible, std.mem.indexOf(u8, row, "Plain Text") != null);
            }
        }

        test "Workbench: status bar spans the window and shows editor state" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "status.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 120, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            try std.testing.expect(workbench.geometry().statusBarVisible());
            try std.testing.expectEqual(@as(usize, 9), ui.cell.snap(workbench.geometry().statusBarRect().y));

            const pane = workbench.part.group_views.items[0];
            try std.testing.expectEqual(@as(usize, 9), pane.rect.h.snap());
            try std.testing.expectEqual(@as(usize, 7), workbench.activeTab().?.editor.screen_height);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const status = try workbench.ui_window.grid().rowText(allocator, 9);
            defer allocator.free(status);
            // The status bar mirrors VS Code: no quit hint is rendered.
            try std.testing.expect(std.mem.indexOf(u8, status, "Alt-Q") == null);
            try std.testing.expect(std.mem.indexOf(u8, status, "status.txt") == null);
            try std.testing.expect(std.mem.indexOf(u8, status, "Ln 1, Col 1") != null);
            try std.testing.expect(std.mem.indexOf(u8, status, "Spaces: 4") != null);
            try std.testing.expect(std.mem.indexOf(u8, status, "LF") != null);
            try std.testing.expect(std.mem.indexOf(u8, status, "UTF-8") != null);
            try std.testing.expect(std.mem.indexOf(u8, status, "Plain Text") != null);

            // Active editor subscriptions update the status before the next frame,
            // without a workbench status refresh.
            try workbench.activeTab().?.editor.setCursorPosition(Position.init(1, 3));
            workbench.activeTab().?.editor.setEncoding("utf8_with_bom");
            try renderFrame(workbench, &out.writer);
            const updated_status = try workbench.ui_window.grid().rowText(allocator, 9);
            defer allocator.free(updated_status);
            try std.testing.expect(std.mem.indexOf(u8, updated_status, "Ln 1, Col 3") != null);
            try std.testing.expect(std.mem.indexOf(u8, updated_status, "UTF-8 with BOM") != null);

            workbench.focusStatusBar();
            try std.testing.expectEqual(.statusbar, workbench.focus);
            try std.testing.expect(workbench.statusbar.main_part.focusedHandle() != null);
            try std.testing.expect(workbench.ui_window.document().text_cursor == null);
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(cursorCell(workbench) == null);

            _ = try workbench.window_keybindings.get();
            var right = ui.KeyEvent{ .key = .right };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &right, null));
            try std.testing.expect(right.default_prevented);
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
            try std.testing.expect(workbench.statusbar.main_part.focusedHandle() == null);
            try std.testing.expect(workbench.statusbar.main_part.element == workbench.ui_window.document().focusedElement());

            var unbound = ui.KeyEvent{ .key = .{ .char = 'x' } };
            const status_target = workbench.statusbar.main_part.element;
            workbench.ui_window.document().dispatchEvent(&unbound);
            try std.testing.expectEqual(status_target, unbound.target);
            try std.testing.expect(!unbound.default_prevented);
            escape = .{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
            try std.testing.expectEqual(.editor, workbench.focus);
        }

        test "Workbench: clicking a status entry focuses it and runs its command" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "click.txt", "x");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 8);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const State = struct {
                hits: usize = 0,
                fn run(context: *anyopaque) anyerror!void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.hits += 1;
                }
            };
            var state = State{};
            try workbench.commands.registerCommand(.{ .id = "test.statusbar.command", .context = &state, .run = State.run }, .{ .id = "test.statusbar.command", .title = "Status Command" }, .{});
            const accessor = try workbench.statusbar.addEntry(.{
                .name = "Status command",
                .text = "CMD",
                .command = .{ .id = "test.statusbar.command" },
            }, "test.statusbar.command", .right, .{ .number = 50 });
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const y = ui.cell.snap(workbench.geometry().statusBarRect().y);
            var hit_x: ?usize = null;
            var x: usize = 0;
            while (x < 100) : (x += 1) {
                const hit = workbench.statusbar.main_part.hitAt(x, y) catch null;
                if (hit) |value| {
                    switch (value) {
                        .entry => |handle| if (handle == accessor.handle) {
                            hit_x = x;
                            break;
                        },
                        .part => {},
                    }
                }
            }
            const click_x = hit_x orelse return error.StatusEntryNotFound;
            var move = ui.MouseEvent{ .kind = .move, .x = click_x, .y = y };
            _ = try workbench.ui_window.dispatchMouseAt(&move);
            try std.testing.expectEqual(accessor.handle, workbench.statusbar.main_part.hovered.?);
            try renderFrame(workbench, &out.writer);
            _ = dispatchWindowKey(workbench, &.{ .key = .left });
            try std.testing.expect(workbench.statusbar.main_part.hovered == null);
            _ = try workbench.ui_window.dispatchMouseAt(&move);
            try std.testing.expectEqual(accessor.handle, workbench.statusbar.main_part.hovered.?);
            move.y -|= 1;
            _ = try workbench.ui_window.dispatchMouseAt(&move);
            try std.testing.expect(workbench.statusbar.main_part.hovered == null);

            var click = ui.MouseEvent{ .kind = .down, .x = click_x, .y = y, .button = .left };
            _ = try workbench.ui_window.dispatchMouseAt(&click);
            try std.testing.expectEqual(@as(usize, 0), state.hits);
            try renderFrame(workbench, &out.writer);
            click.kind = .up;
            _ = try workbench.ui_window.dispatchMouseAt(&click);
            try std.testing.expectEqual(@as(usize, 1), state.hits);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &enter, null));
            var space = ui.KeyEvent{ .key = .{ .char = ' ' } };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &space, null));
            try std.testing.expectEqual(@as(usize, 3), state.hits);
            try std.testing.expectEqual(.statusbar, workbench.focus);
            try std.testing.expectEqual(accessor.handle, workbench.statusbar.main_part.focusedHandle().?);
        }

        test "Workbench: status values open the matching pickers" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "pick.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 120, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.indentation"));
            try std.testing.expect(workbench.quick_access.isPickOpen());
            try std.testing.expectEqualStrings("Indent Using Spaces", workbench.quick_access.inputService().pickerRef().activeItem().?.label);
            var escape = ui.KeyEvent{ .key = .escape };
            workbench.ui_window.document().dispatchEvent(&escape);

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.encoding"));
            try std.testing.expect(workbench.quick_access.isPickOpen());
            try std.testing.expectEqualStrings("Reopen with Encoding", workbench.quick_access.inputService().pickerRef().activeItem().?.label);
            workbench.ui_window.document().dispatchEvent(&escape);

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.eol"));
            try std.testing.expect(workbench.quick_access.isPickOpen());
            try std.testing.expectEqualStrings("LF", workbench.quick_access.inputService().pickerRef().activeItem().?.label);
            workbench.ui_window.document().dispatchEvent(&escape);

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.mode"));
            try std.testing.expect(workbench.quick_access.isPickOpen());
            workbench.ui_window.document().dispatchEvent(&escape);

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.selection"));
            try std.testing.expect(workbench.quick_access.isPickOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.quick_access.inputService().pickerRef().items.items.len);
            workbench.ui_window.document().dispatchEvent(&escape);
            try std.testing.expect(!workbench.quick_access.isOpen());
        }

        test "Workbench: status bar escape clears the hover tooltip" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "status_escape.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const part = workbench.statusbar.main_part;
            const entry = part.model.entries()[0];
            workbench.focusStatusBar();
            part.setHovered(entry.handle);
            try std.testing.expect(part.hovered != null);

            _ = try workbench.window_keybindings.get();
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
            try std.testing.expect(part.hovered == null);
        }

        test "Workbench: status bar navigation uses upstream context-key command registration" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "status_focus.txt", "x");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 12);
            defer window.deinit();
            const wb = window.workbench;
            const context = wb.context_keys.interface();
            wb.focusEditor();
            try std.testing.expect(!context.getContextKeyValue("statusBarFocused").boolean);
            try std.testing.expect(wb.commands.get("workbench.statusBar.focusFirst") != null);
            try std.testing.expectEqualStrings("cursorHome", wb.window_keybindings.softDispatch(.{ .key = .home }).?.commandId.?);
            _ = dispatchWindowShortcut(wb, &.{ .key = .home });
            try std.testing.expect(!wb.statusbar.main_part.isEntryFocused());
            wb.focusStatusBar();
            try std.testing.expect(context.getContextKeyValue("statusBarFocused").boolean);
            try std.testing.expect(context.getContextKeyValue("statusBarFocus").boolean);
            try std.testing.expect(dispatchWindowShortcut(wb, &.{ .key = .end }));
            const last = wb.statusbar.main_part.focusedHandle().?;
            try std.testing.expect(dispatchWindowShortcut(wb, &.{ .key = .home }));
            try std.testing.expect(wb.statusbar.main_part.focusedHandle().? != last);
            // Both the upstream command and the legacy user-binding alias are
            // registered in the same command registry, not a native switch table.
            try wb.commands.execute("workbench.action.statusbar.focusLastEntry");
            try std.testing.expectEqual(last, wb.statusbar.main_part.focusedHandle().?);
            try wb.commands.execute("workbench.statusBar.clearFocus");
            try std.testing.expect(!wb.statusbar.main_part.isEntryFocused());
            try wb.commands.execute("workbench.statusBar.clearFocus");
            try std.testing.expectEqual(.editor, wb.focus);
            try std.testing.expect(!context.getContextKeyValue("statusBarFocused").boolean);
            try std.testing.expect(!context.getContextKeyValue("statusBarFocus").boolean);
        }

        test "Workbench: EOL and language pickers update the editor" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "pick-actions.txt", "alpha\nbeta\ngamma");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 120, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.encoding"));
            var down = ui.KeyEvent{ .key = .down };
            workbench.ui_window.document().dispatchEvent(&down);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expectEqualStrings("UTF-8", workbench.quick_access.inputService().pickerRef().activeItem().?.label);
            workbench.ui_window.document().dispatchEvent(&down);
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(workbench.activeTab().?.editor.hasTextFocus());
            try std.testing.expectEqualStrings(
                "utf8_with_bom",
                workbench.activeTab().?.editor.getEncoding(),
            );
            try std.testing.expectEqualStrings(
                "UTF-8 with BOM",
                workbench.statusbar.main_part.model.findEntry("status.editor.encoding").?.item.text(),
            );

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.eol"));
            workbench.ui_window.document().dispatchEvent(&down);
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(workbench.activeTab().?.editor.hasTextFocus());
            try std.testing.expect(!workbench.quick_access.isOpen());
            try std.testing.expectEqual(EOL.CRLF, workbench.activeTab().?.editor.model.getEOL());
            try std.testing.expectEqualStrings(
                "CRLF",
                workbench.statusbar.main_part.model.findEntry("status.editor.eol").?.item.text(),
            );

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.mode"));
            for ("zig") |ch| {
                var typed = ui.KeyEvent{ .key = .{ .char = ch } };
                workbench.ui_window.document().dispatchEvent(&typed);
            }
            try std.testing.expectEqualStrings("zig", workbench.quick_access.inputService().pickerRef().activeItem().?.id);
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(workbench.activeTab().?.editor.hasTextFocus());
            try std.testing.expectEqualStrings("zig", workbench.activeTab().?.editor.languageId());
            try std.testing.expectEqualStrings(
                "Zig",
                workbench.statusbar.main_part.model.findEntry("status.editor.mode").?.item.text(),
            );

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.selection"));
            for ("2:3") |ch| {
                var typed = ui.KeyEvent{ .key = .{ .char = ch } };
                workbench.ui_window.document().dispatchEvent(&typed);
            }
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(workbench.activeTab().?.editor.hasTextFocus());
            const selections = try workbench.activeTab().?.editor.getSelections();
            defer allocator.free(selections);
            try std.testing.expectEqual(@as(usize, 2), selections[0].startLineNumber);
            try std.testing.expectEqual(@as(usize, 3), selections[0].startColumn);

            try std.testing.expect(try clickStatusEntry(workbench, "status.editor.indentation"));
            workbench.ui_window.document().dispatchEvent(&down);
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(workbench.activeTab().?.editor.hasTextFocus());
            try std.testing.expect(!workbench.activeTab().?.editor.model.getOptions().insertSpaces);
            try std.testing.expectEqualStrings(
                "Tab Size: 4",
                workbench.statusbar.main_part.model.findEntry("status.editor.indentation").?.item.text(),
            );
        }

        test "Workbench: Settings Manage gear moves to the status bar with the horizontal activity bar" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            try tmp.dir.createDirPath(io, ".vscode");
            const path = try seedFile(allocator, io, &tmp, "top_bar.txt", "alpha\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const profile = try seedFile(allocator, io, &tmp, ".vscode/profile.json", "{\"workbench.activityBar.location\": \"top\"}");
            defer allocator.free(profile);
            try workbench.setUserSettingsPaths(&.{profile});
            try setWideSidebar(workbench);
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            // The rail is gone and the side bar starts at the first row.
            try std.testing.expectEqual(@as(usize, 0), ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w));
            try std.testing.expect(workbench.sidebar_part.shouldShowCompositeBar());
            try std.testing.expectEqual(@as(usize, 29), workbench.part.base.bounds.?.x.snap());
            try std.testing.expectEqual(@as(usize, 0), workbench.part.base.bounds.?.y.snap());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const grid = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, 'E'), grid.cluster[grid.index(1, 0)]);
            try std.testing.expectEqual(@as(u32, 'F'), grid.cluster[grid.index(4, 0)]);
            const title_row = try grid.rowText(allocator, 1);
            defer allocator.free(title_row);
            try std.testing.expect(std.mem.indexOf(u8, title_row, "EXPLORER") != null);
            var found_file = false;
            for (2..5) |row| {
                const content_row = try workbench.ui_window.grid().rowText(allocator, row);
                defer allocator.free(content_row);
                if (std.mem.indexOf(u8, content_row, "top_bar.txt") != null) found_file = true;
            }
            try std.testing.expect(found_file);

            // Clicking a composite bar item switches the view container.
            var search_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = 4, .y = 0 };
            try TestWindow.dispatchWindowPointer(workbench, search_click);
            search_click.kind = .up;
            try TestWindow.dispatchWindowPointer(workbench, search_click);
            try std.testing.expectEqual(@as(usize, 1), workbench.activeActivity());

            for ([_][]const u8{ "top", "bottom" }) |position| {
                if (std.mem.eql(u8, position, "bottom")) {
                    try workbench.configuration_api.updateResourceValue("workbench.activityBar.location", .{ .string = position }, .{}, .USER);
                }
                try std.testing.expectEqualStrings(position, @tagName(workbench.sidebar_part.activity_bar_position));
                try workbench.setSidebarVisible(false);
                try renderFrame(workbench, &out.writer);

                try std.testing.expectEqual(@as(usize, 0), workbench.part.base.bounds.?.y.snap());
                const gear_rect = workbench.statusbar.main_part.entryRect("status.manage").?;
                try std.testing.expectEqual(ui.cell.snap(workbench.geometry().statusBarRect().y), gear_rect.y.snap());
                const gear_row = try workbench.ui_window.grid().rowText(allocator, gear_rect.y.snap());
                defer allocator.free(gear_row);
                try std.testing.expect(std.mem.indexOf(u8, gear_row, "⚙") != null);
                try std.testing.expect(try clickStatusEntry(workbench, "status.manage"));
                try chooseContextMenuItem(workbench, "Settings");
                try std.testing.expectEqualStrings("Settings", workbench.activeTab().?.input.getName());

                // The Settings modal covers the workbench. Dismiss it before testing
                // the other activity bar location, just as the app's input loop does.
                try renderFrame(workbench, &out.writer);
                const backdrop = workbench.part.modal.backdrop.?;
                try std.testing.expect(backdrop.hasClass(@import("../../../../browser/parts/editor/media/modalEditorPart_css.zig").Class.monaco_modal_editor_block));
                try std.testing.expectEqual(backdrop, (try workbench.ui_window.elementFromPoint(68, 0)).?);
                const dismiss = ui.MouseEvent{ .kind = .down, .button = .left, .x = 68, .y = 0 };
                try TestWindow.dispatchWindowPointer(workbench, dismiss);
                try std.testing.expect(workbench.part.modal.view == null);
            }

            // Other activity-bar locations keep Manage in the rail/sidebar only.
            try workbench.configuration_api.updateResourceValue("workbench.activityBar.location", .{ .string = "hidden" }, .{}, .USER);
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(workbench.statusbar.main_part.entryRect("status.manage") == null);
            const status_row = try workbench.ui_window.grid().rowText(allocator, ui.cell.snap(workbench.geometry().statusBarRect().y));
            defer allocator.free(status_row);
            try std.testing.expect(std.mem.indexOf(u8, status_row, "⚙") == null);
        }

        test "Workbench: status bar Manage gear hovers and opens its menu above the icon" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            try tmp.dir.createDirPath(io, ".vscode");
            const path = try seedFile(allocator, io, &tmp, "status_gear.txt", "alpha\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const profile = try seedFile(allocator, io, &tmp, ".vscode/profile.json", "{\"workbench.activityBar.location\": \"top\"}");
            defer allocator.free(profile);
            try workbench.setUserSettingsPaths(&.{profile});
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const gear_rect = workbench.statusbar.main_part.entryRect("status.manage").?;
            const gear_x = gear_rect.x.snap();
            const gear_y = gear_rect.y.snap();
            const idle_background = workbench.ui_window.grid().bg[workbench.ui_window.grid().index(gear_x, gear_y)];

            // Hovering the gear paints the status bar item hover background.
            var move = ui.MouseEvent{ .kind = .move, .x = gear_x, .y = gear_y };
            _ = try workbench.ui_window.dispatchMouseAt(&move);
            try renderFrame(workbench, &out.writer);
            const hovered_background = workbench.ui_window.grid().bg[workbench.ui_window.grid().index(gear_x, gear_y)];
            try std.testing.expect(hovered_background != idle_background);

            // Leaving the gear clears the background again.
            move.x = 1;
            _ = try workbench.ui_window.dispatchMouseAt(&move);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(idle_background, workbench.ui_window.grid().bg[workbench.ui_window.grid().index(gear_x, gear_y)]);

            // The menu opens above the gear instead of covering the status bar.
            var manage = ui.MouseEvent{ .kind = .down, .button = .left, .x = gear_x, .y = gear_y };
            _ = try workbench.ui_window.dispatchMouseAt(&manage);
            try renderFrame(workbench, &out.writer);
            manage.kind = .up;
            _ = try workbench.ui_window.dispatchMouseAt(&manage);
            const popup = workbench.context_menu_service.current.?.popup.?;
            try renderFrame(workbench, &out.writer);
            const menu = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, '⚙'), menu.cluster[menu.index(gear_x, gear_y)]);
            const menu_rect = popup.levels.items[0].rect;
            try std.testing.expectEqual(gear_rect.right().snap(), menu_rect.x + menu_rect.width);
            try std.testing.expect(menu_rect.y + menu_rect.height <= gear_y);
        }
    };
}
