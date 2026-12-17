// Port of src/vs/workbench/test/browser/parts/editor/editorDropTarget.test.ts.
// The terminal delivers pointer capture and SGR mouse reports in place of
// browser drag events. Exercise the real drop overlay and group operations.
const std = @import("std");
const ui = @import("ui");

/// Mounted cases use the desktop factory supplied by the TUI test root.
pub fn Tests(comptime Host: type, comptime createView: anytype, comptime native: type) type {
    const fixture = @import("../../workbenchTestServices.zig");
    const TestWindow = fixture.TestWindow(Host.TerminalWorkbench, createView);
    const sendDragMouse = native.sendDragMouse;
    const seedFile = fixture.seedFile;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const dispatchCapturedPointer = TestWindow.dispatchCapturedPointer;
    const dispatchDomPointer = TestWindow.dispatchDomPointer;
    const renderFrame = Host.renderFrame;
    const builtin = @import("builtin");
    const DropZone = @import("../../../../browser/parts/editor/editorDropTarget.zig").Zone;
    const Tab = @import("../../../../browser/parts/editor/editorPane.zig").Tab;
    const workbench_css = @import("../../../../browser/workbenchCss.zig");

    return struct {
        test "Workbench: dragging a tab into a pane moves it there" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "drag_move_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "drag_move_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);
            try workbench.commands.execute("workbench.action.splitEditorRight");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const source = workbench.part.group_views.items[1];
            const target = workbench.part.group_views.items[0];
            const tab_x = source.hits.items[0].start;
            const tab_y = source.rect.y.snap();
            var down = ui.MouseEvent{ .kind = .down, .x = tab_x, .y = tab_y, .button = .left };
            try std.testing.expect(dispatchDomPointer(workbench, &down));

            var move = ui.MouseEvent{
                .kind = .move,
                .x = target.rect.x.snap() + target.rect.w.snap() / 2,
                .y = target.rect.y.snap() + target.rect.h.snap() / 2,
                .button = .left,
            };
            try std.testing.expect(dispatchCapturedPointer(workbench, &move));
            try std.testing.expect(workbench.editor_drop_target.editor_drag.active);

            var up = move;
            up.kind = .up;
            try std.testing.expect(dispatchCapturedPointer(workbench, &up));

            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 1), workbench.part.group_views.items.len);
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
        }

        test "Workbench: dragging over a tab strip previews the insertion and reorders on drop" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "strip_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "strip_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            workbench.setCellBorders(true);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            const tab_y = pane.rect.y.snap();
            var down = ui.MouseEvent{ .kind = .down, .x = pane.hits.items[0].start, .y = tab_y, .button = .left };
            try std.testing.expect(dispatchDomPointer(workbench, &down));

            // Right half of the second tab: insert after it, not a top-edge split.
            const second = pane.hits.items[1];
            var move = ui.MouseEvent{
                .kind = .move,
                .x = second.start + (second.end - second.start) / 2 + 1,
                .y = tab_y,
                .button = .left,
            };
            try std.testing.expect(dispatchCapturedPointer(workbench, &move));
            try std.testing.expect(workbench.editor_drop_target.editor_drag.active);
            try std.testing.expect(workbench.editor_drop_target.drag_target == null);
            try std.testing.expect(workbench.editor_drop_target.drag_tab_drop != null);
            try std.testing.expect(workbench.editor_drop_target.drag_tab_drop.?.pane == pane);
            try std.testing.expectEqual(@as(usize, 2), workbench.editor_drop_target.drag_tab_drop.?.index);

            // The strip paints upstream's drop-target-right line at the last tab edge.
            try renderFrame(workbench, &out.writer);
            const last = pane.hits.items[pane.hits.items.len - 1];
            const border = workbench.ui_window.grid().borderSetAt(last.end - 1, tab_y);
            try std.testing.expect(border.strokeAt(ui.cell_border.Segment.right) != null);

            var up = move;
            up.kind = .up;
            try std.testing.expect(dispatchCapturedPointer(workbench, &up));

            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            var ordered: std.ArrayList(*Tab) = .empty;
            defer ordered.deinit(allocator);
            try pane.orderedTabs(allocator, &ordered);
            try std.testing.expectEqual(@as(usize, 2), ordered.items.len);
            try std.testing.expect(std.mem.endsWith(u8, ordered.items[0].editor.path, "strip_b.txt"));
            try std.testing.expect(std.mem.endsWith(u8, ordered.items[1].editor.path, "strip_a.txt"));
        }

        test "Workbench: dropping a tab on another strip inserts at the previewed index" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "strip_insert_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "strip_insert_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(1);
            try workbench.commands.execute("workbench.action.splitEditorRight");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());

            // The source group starts with A and B; close B so moving A empties it.
            const source = workbench.part.group_views.items[0];
            const target = workbench.part.group_views.items[1];
            workbench.service.activateGroup(source.group);
            try source.activateTab(source.tabs.items[1]);
            _ = try workbench.closeActive();
            workbench.service.activateGroup(target.group);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const source_y = source.rect.y.snap();
            var down = ui.MouseEvent{ .kind = .down, .x = source.hits.items[0].start, .y = source_y, .button = .left };
            try std.testing.expect(dispatchDomPointer(workbench, &down));

            // The right half of the target's only tab inserts after it.
            const target_y = target.rect.y.snap();
            const target_hit = target.hits.items[0];
            var move = ui.MouseEvent{
                .kind = .move,
                .x = target_hit.end - 1,
                .y = target_y,
                .button = .left,
            };
            try std.testing.expect(dispatchCapturedPointer(workbench, &move));
            try std.testing.expect(workbench.editor_drop_target.drag_tab_drop != null);
            try std.testing.expect(workbench.editor_drop_target.drag_tab_drop.?.pane == target);
            try std.testing.expectEqual(@as(usize, 1), workbench.editor_drop_target.drag_tab_drop.?.index);

            var up = move;
            up.kind = .up;
            try std.testing.expect(dispatchCapturedPointer(workbench, &up));

            // The source group empties and collapses; the target keeps the insert order.
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            const remaining = workbench.part.group_views.items[0];
            var ordered: std.ArrayList(*Tab) = .empty;
            defer ordered.deinit(allocator);
            try remaining.orderedTabs(allocator, &ordered);
            try std.testing.expectEqual(@as(usize, 2), ordered.items.len);
            try std.testing.expect(std.mem.endsWith(u8, ordered.items[0].editor.path, "strip_insert_b.txt"));
            try std.testing.expect(std.mem.endsWith(u8, ordered.items[1].editor.path, "strip_insert_a.txt"));
        }

        test "Workbench: editor drag moves, copies, and merges a whole group" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(b);
            const c = try seedFile(allocator, io, &tmp, "c.txt", "gamma");
            defer allocator.free(c);
            const workbench_window = try TestWindow.init(allocator, io, &.{ a, b, c }, 120, 30);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const original = workbench.activePane().?;
            const y = original.rect.y.snap();
            const center_y = ui.cell.snap(original.rect.floatY() + original.rect.floatH() / 2);
            const far_right = original.rect.right().snap() - 1;
            try sendDragMouse(workbench, 0, original.hits.items[0].start, y, false);
            try sendDragMouse(workbench, 32, far_right, center_y, false);
            try sendDragMouse(workbench, 0, far_right, center_y, true);
            const group = workbench.activePane().?;
            const id = group.group.id;
            const original_left = original.rect.x.snap();
            try renderFrame(workbench, &out.writer);

            try sendDragMouse(workbench, 0, group.rect.right().snap() - 2, group.rect.y.snap(), false);
            try sendDragMouse(workbench, 32, original_left, center_y, false);
            try std.testing.expect(workbench.editor_drop_target.editor_drag.source.?.tab == null);
            try sendDragMouse(workbench, 0, original_left, center_y, true);
            try std.testing.expectEqual(id, workbench.activePane().?.group.id);
            try std.testing.expect(group.rect.floatX() < original.rect.floatX());
            try renderFrame(workbench, &out.writer);

            const copy_mod: usize = if (builtin.os.tag == .macos) 8 else 16;
            try sendDragMouse(workbench, 0, group.rect.right().snap() - 2, group.rect.y.snap(), false);
            try sendDragMouse(workbench, 32 + copy_mod, far_right, center_y, false);
            try sendDragMouse(workbench, copy_mod, far_right, center_y, true);
            const copied = workbench.activePane().?;
            try std.testing.expect(copied.group.id != id and copied != original);
            try std.testing.expectEqual(@as(usize, 3), workbench.groupCount());
            try std.testing.expect(copied.activeTab().?.editor.model == group.activeTab().?.editor.model);
            try renderFrame(workbench, &out.writer);

            const center_x = ui.cell.snap(original.rect.floatX() + original.rect.floatW() / 2);
            try sendDragMouse(workbench, 0, copied.rect.right().snap() - 2, copied.rect.y.snap(), false);
            try sendDragMouse(workbench, 32, center_x, center_y, false);
            try sendDragMouse(workbench, 0, center_x, center_y, true);
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 3), original.tabs.items.len);
        }

        test "Workbench: editor drag opens the hovered tab only after its deadline" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(b);
            const workbench_window = try TestWindow.init(allocator, io, &.{ a, b }, 100, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const pane = workbench.activePane().?;
            const y = pane.rect.y.snap();

            try sendDragMouse(workbench, 0, pane.hits.items[0].start, y, false);
            try sendDragMouse(workbench, 32, pane.hits.items[1].start, y, false);
            const hover = workbench.editor_drop_target.drag_hover orelse return error.MissingDragHover;
            const deadline = hover.deadline.?;
            // Drive the same scheduler the terminal uses; other contributions may
            // have already registered earlier deadlines on this window.
            for (0..256) |_| {
                if (workbench.window_events.nextTimeout(deadline - 1, 1) != 0) break;
                _ = workbench.window_events.dispatch(deadline - 1);
            }
            try std.testing.expect(workbench.activeTab() != hover.tab);
            try std.testing.expectEqual(deadline, workbench.editor_drop_target.drag_task.at.?);
            for (0..256) |_| {
                if (workbench.editor_drop_target.drag_task.at == null) break;
                _ = workbench.window_events.dispatch(deadline);
            }
            try std.testing.expect(workbench.activeTab() == hover.tab);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .escape }));
            try std.testing.expect(workbench.window_events.pointer_capture == null);
            try std.testing.expect(workbench.editor_drop_target.drag_hover == null and workbench.editor_drop_target.drag_tab_drop == null);
        }

        test "Workbench: dropping a tab on a pane edge tiles a new pane" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "drag_split_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "drag_split_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            workbench.setCellBorders(true);
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            const tab_x = pane.hits.items[0].start;
            const tab_y = pane.rect.y.snap();
            var down = ui.MouseEvent{ .kind = .down, .x = tab_x, .y = tab_y, .button = .left };
            try std.testing.expect(dispatchDomPointer(workbench, &down));

            var move = ui.MouseEvent{
                .kind = .move,
                .x = pane.rect.right().snap() - 1,
                .y = pane.rect.y.snap() + pane.rect.h.snap() / 2,
                .button = .left,
            };
            try std.testing.expect(dispatchCapturedPointer(workbench, &move));
            try std.testing.expect(workbench.editor_drop_target.drag_target != null);
            try std.testing.expectEqual(DropZone.right, workbench.editor_drop_target.drag_target.?.zone);

            var up = move;
            up.kind = .up;
            try std.testing.expect(dispatchCapturedPointer(workbench, &up));

            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.part.group_views.items.len);
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            const first = workbench.part.group_views.items[0];
            const second = workbench.part.group_views.items[1];
            try std.testing.expectEqual(first.rect.right().snap(), second.rect.x.snap());
        }

        test "Workbench: editor drag paints all four destinations and uses the release coordinates" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "preview_a.txt", "alpha");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "preview_b.txt", "beta");
            defer allocator.free(b);

            const zones = [_]DropZone{ .right, .left, .top, .bottom };
            for (zones, 0..) |zone, index| {
                const borders = index % 2 == 0;
                const workbench_window = try TestWindow.init(allocator, io, &.{ a, b }, 110, 28);
                const workbench = workbench_window.workbench;
                defer workbench_window.deinit();
                workbench.setCellBorders(borders);
                var out: std.Io.Writer.Allocating = .init(allocator);
                defer out.deinit();
                try renderFrame(workbench, &out.writer);

                const pane = workbench.activePane().?;
                const left = pane.rect.x.snap();
                const top = pane.rect.y.snap();
                const right = pane.rect.right().snap();
                const bottom = pane.rect.bottom().snap();
                const center_x = (left + right) / 2;
                const center_y = (top + bottom) / 2;
                const tab_x = pane.hits.items[0].start;
                const dragged = pane.tabAtIndex(allocator, pane.hits.items[0].index).?;
                const edge_x = switch (zone) {
                    .left => left,
                    .right => right - 1,
                    else => center_x,
                };
                const edge_y = switch (zone) {
                    .top => top + pane.titleHeight(),
                    .bottom => bottom - 1,
                    else => center_y,
                };
                const before = workbench.ui_window.grid().bg[workbench.ui_window.grid().index(center_x, center_y)];

                try sendDragMouse(workbench, 0, tab_x, top, false);
                try sendDragMouse(workbench, 32, edge_x, edge_y, false);
                if (workbench.editor_drop_target.drag_target) |*overlay| overlay.fade_start -= 150;
                const overlay = workbench.editor_drop_target.drag_target orelse return error.MissingDropOverlay;
                try std.testing.expectEqual(zone, overlay.zone);

                // The drag image and the drop zone are retained overlay DOM nodes, not
                // cell grids, and the drop zone paints under the ghost.
                const overlays = workbench.ui_window.document();
                try std.testing.expect(workbench.editor_drop_target.before_paint != null);
                const ghost = workbench.editor_drop_target.drag_ghost orelse return error.MissingDragGhost;
                try std.testing.expect(workbench.editor_drop_target.editor_drag.data_transfer.image == null);
                try std.testing.expect(ghost.parent == overlays.root);
                try std.testing.expectEqual(@as(f64, 1), ghost.style().height.?.cells);
                try std.testing.expectEqual(ui.Pointer.grabbing, workbench.pointerShape());
                try renderFrame(workbench, &out.writer);

                // The drop zone is a sibling overlay box that paints under the ghost.
                const preview = workbench.editor_drop_target.drop_preview orelse return error.MissingDropPreview;
                try std.testing.expect(preview.parent == overlays.root);
                try std.testing.expect(preview.nextSibling() == ghost);
                try std.testing.expect(preview.hasClass(workbench_css.editor_drop_target.Class.editor_drop_overlay));
                try std.testing.expect(ghost.hasClass(workbench_css.editor_drop_target.Class.editor_drop_overlay));
                try std.testing.expectEqual(overlay.rect.floatW(), preview.style().width.?.cells);

                // DOM geometry follows the drag pointer and viewport clamp.
                const ghost_width: usize = @intFromFloat(ghost.style().width.?.cells);
                try std.testing.expectEqual(@as(f64, @floatFromInt(@min(edge_x, workbench.cols - ghost_width))), ghost.style().left.?.cells);
                try std.testing.expectEqual(@as(f64, @floatFromInt(edge_y)), ghost.style().top.?.cells);

                const sample_x = ui.cell.snap(overlay.rect.floatX() + overlay.rect.floatW() / 3);
                const sample_y = ui.cell.snap(overlay.rect.floatY() + overlay.rect.floatH() / 3);
                const highlighted = workbench.ui_window.grid().bg[workbench.ui_window.grid().index(sample_x, sample_y)];
                try std.testing.expect(highlighted != before);

                if (zone == .right) {
                    // Release on the opposite edge without an intervening move.
                    try sendDragMouse(workbench, 0, left, center_y, true);
                    const destination = workbench.activePane().?;
                    try std.testing.expect(destination.activeTab() == dragged);
                    try std.testing.expect(destination.rect.floatX() < pane.rect.floatX());
                } else {
                    try sendDragMouse(workbench, 0, edge_x, edge_y, true);
                    const destination = workbench.activePane().?;
                    try std.testing.expect(destination.activeTab() == dragged);
                    try std.testing.expectEqual(overlay.rect.floatX(), destination.rect.floatX());
                    try std.testing.expectEqual(overlay.rect.floatW(), destination.rect.floatW());
                    try std.testing.expectEqual(overlay.rect.floatBottom(), destination.rect.floatBottom());
                }
                try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
                try std.testing.expect(workbench.editor_drop_target.drag_target == null and workbench.editor_drop_target.editor_drag.source == null);
                try std.testing.expect(workbench.editor_drop_target.drag_ghost == null and workbench.editor_drop_target.drop_preview == null);
                try std.testing.expect(workbench.editor_drop_target.before_paint == null);
            }
        }

        test "Workbench: editor drag keeps range selection and cancels on source removal" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "a.txt", "alpha");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "b.txt", "beta");
            defer allocator.free(b);
            const c = try seedFile(allocator, io, &tmp, "c.txt", "gamma");
            defer allocator.free(c);
            const workbench_window = try TestWindow.init(allocator, io, &.{ a, b, c }, 100, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.activePane().?;
            const y = pane.rect.y.snap();
            try sendDragMouse(workbench, 0, pane.hits.items[0].start, y, false);
            try sendDragMouse(workbench, 0, pane.hits.items[0].start, y, true);
            try sendDragMouse(workbench, 4, pane.hits.items[1].start, y, false);
            try sendDragMouse(workbench, 4, pane.hits.items[1].start, y, true);

            const edge_x = pane.rect.right().snap() - 1;
            const center_y = ui.cell.snap(pane.rect.floatY() + pane.rect.floatH() / 2);
            try sendDragMouse(workbench, 0, pane.hits.items[1].start, y, false);
            try sendDragMouse(workbench, 32, edge_x, center_y, false);
            const dragged = workbench.editor_drop_target.editor_drag.data_transfer.payload.?;
            try std.testing.expectEqual(@as(usize, 2), dragged.len);
            try std.testing.expect(dragged[0] == pane.tabAtIndex(allocator, 0).?);
            try std.testing.expect(dragged[1] == pane.tabAtIndex(allocator, 1).?);
            try sendDragMouse(workbench, 0, edge_x, center_y, true);
            const destination = workbench.activePane().?;
            try std.testing.expectEqual(@as(usize, 2), destination.tabs.items.len);
            try std.testing.expectEqualStrings("a.txt", destination.tabAtIndex(allocator, 0).?.input.getName());
            try std.testing.expectEqualStrings("b.txt", destination.tabAtIndex(allocator, 1).?.input.getName());

            workbench.editor_drop_target.last_tab_click = null;
            try renderFrame(workbench, &out.writer);
            const source_tab = destination.tabAtIndex(allocator, 0).?;
            const hit = destination.hits.items[0];
            try sendDragMouse(workbench, 0, hit.start, destination.rect.y.snap(), false);
            try sendDragMouse(workbench, 32, edge_x, center_y, false);
            try std.testing.expect(workbench.editor_drop_target.editor_drag.active);
            _ = try workbench.closeTab(destination, source_tab);
            try std.testing.expect(workbench.editor_drop_target.editor_drag.source == null and workbench.editor_drop_target.drag_target == null);
            try sendDragMouse(workbench, 0, edge_x, center_y, true);
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
        }
    };
}
