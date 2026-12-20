// Replays named Helix buffers through the terminal workbench. Helix records
// document text verbatim, including CRLF line endings.

const std = @import("std");
const ui = @import("ui");
const BuiltinExtensionHost = @import("../../../vs/workbench/api/browser/builtinExtensionHost.zig").BuiltinExtensionHost;
const helix_extension = @import("../src/helixExtension.zig");
const oracle = @import("../../../vs/editor/test/common/oracleCassette.zig");
const cassettes = @import("../../../vs/editor/contrib/helix/test/browser/helixCassettes.generated.zig");
const Position = @import("../../../vs/editor/common/core/position.zig").Position;

pub fn Tests(comptime terminal_window_type: type, comptime factory: anytype) type {
    return struct {
        const TestWindow = @import("../../../vs/workbench/test/browser/workbenchTestServices.zig").TestWindow(terminal_window_type, factory);

        test "Helix window cassettes: editing, splits and buffer switches" {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            for (cassettes.files) |file| {
                const item = oracle.parseCase(arena.allocator(), file.name, file.data) catch |err| {
                    std.debug.print("window cassette {s}: parse failed: {s}\n", .{ file.name, @errorName(err) });
                    return err;
                };
                const case = item.case;
                if (case.kind != .workbench) continue;
                if (!std.mem.eql(u8, case.engine, "helix")) return error.InvalidCassette;
                runCase(arena.allocator(), case) catch |err| {
                    std.debug.print("WINDOW_CASSETTE_FAILED Helix {s}: {s}\n", .{ case.case, @errorName(err) });
                    return err;
                };
            }
        }

        fn runCase(allocator: std.mem.Allocator, case: oracle.Case) !void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_storage = try allocator.alloc([std.Io.Dir.max_path_bytes]u8, case.seed.buffers.len);
            const paths = try allocator.alloc([]const u8, case.seed.buffers.len);
            for (case.seed.buffers, 0..) |buffer, index| {
                const name = buffer.name orelse return error.MissingBufferName;
                try tmp.dir.writeFile(io, .{ .sub_path = name, .data = buffer.text });
                const len = try tmp.dir.realPathFile(io, name, &path_storage[index]);
                paths[index] = path_storage[index][0..len];
            }

            const workbench_window = try TestWindow.init(allocator, io, paths, case.width, case.height);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.group_actions.activateIndex(case.seed.active);

            for (workbench.part.group_views.items) |pane| {
                for (pane.tabs.items) |tab| {
                    const name = tab.input.getName();
                    for (case.seed.buffers) |seed| {
                        const seed_name = seed.name orelse continue;
                        if (std.mem.eql(u8, name, seed_name)) {
                            try tab.editor.setCursorPosition(Position.init(seed.cursor[0], seed.cursor[1]));
                            break;
                        }
                    }
                }
            }

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            for (case.keys) |token| {
                var event = oracle.keyEvent(token) catch return error.InvalidKeyToken;
                if (!host.dispatchKey(&event)) return error.UnhandledKey;
            }

            const snapshot = case.states[case.states.len - 1];
            const layout = snapshot.layout orelse return error.MissingLayout;
            const expected = snapshot.buffers[snapshot.active];
            try oracle.checkCommandLine(expected, workbench.statusbar.main_part.activeInput());
            const expected_name = expected.name orelse return error.MissingBufferName;
            const expected_cursor = expected.cursor orelse return error.MissingCursor;

            workbench.layout_api.layout();
            try checkLayout(workbench, layout);

            const active_tab = workbench.activeTab() orelse return error.NoActiveTab;
            const active_name = active_tab.input.getName();
            var actual_text = try active_tab.editor.model.getValue(null, false);
            defer actual_text.deinit();
            const cursor = active_tab.editor.modelCursorPosition();
            if (!std.mem.eql(u8, active_name, expected_name) or
                !std.mem.eql(u8, actual_text.items, expected.text) or
                cursor.lineNumber != expected_cursor[0] or
                cursor.column != expected_cursor[1] or
                workbench.groupCount() != layout.groups.len)
            {
                std.debug.print(
                    "Helix window mismatch: {s} active={s} cursor={d}:{d} groups={d}\n  expected active={s} cursor={d}:{d} groups={d}\n",
                    .{
                        case.case,
                        active_name,
                        cursor.lineNumber,
                        cursor.column,
                        workbench.groupCount(),
                        expected_name,
                        expected_cursor[0],
                        expected_cursor[1],
                        layout.groups.len,
                    },
                );
                return error.CassetteMismatch;
            }

            const active_pane = workbench.activePane() orelse return error.NoActiveTab;
            var active_index: ?usize = null;
            for (workbench.part.group_views.items, 0..) |pane, index| {
                if (pane == active_pane) active_index = index;
            }
            if (active_index.? != layout.active_group) return error.CassetteMismatch;

            for (snapshot.buffers) |buffer| {
                const name = buffer.name orelse return error.MissingBufferName;
                var found = false;
                for (workbench.part.group_views.items) |pane| {
                    for (pane.tabs.items) |tab| {
                        if (!std.mem.eql(u8, tab.input.getName(), name)) continue;
                        var text = try tab.editor.model.getValue(null, false);
                        defer text.deinit();
                        if (!std.mem.eql(u8, text.items, buffer.text)) return error.CassetteMismatch;
                        found = true;
                    }
                }
                if (!found) return error.CassetteMismatch;
            }
        }

        const GroupInfo = struct {
            pane: *@import("../../../vs/workbench/browser/parts/editor/editorGroupView.zig").EditorGroupView(*@import("../../../vs/workbench/browser/parts/editor/editorPane.zig").Tab),
            x: i32,
            y: i32,
        };

        fn checkLayout(workbench: *terminal_window_type, layout: oracle.Layout) !void {
            var groups: std.ArrayList(GroupInfo) = .empty;
            defer groups.deinit(std.testing.allocator);
            for (workbench.part.group_views.items) |pane| {
                try groups.append(std.testing.allocator, .{
                    .pane = pane,
                    .x = @intCast(ui.cell.snap(pane.rect.x)),
                    .y = @intCast(ui.cell.snap(pane.rect.y)),
                });
            }
            std.mem.sort(GroupInfo, groups.items, {}, struct {
                fn lessThan(_: void, lhs: GroupInfo, rhs: GroupInfo) bool {
                    if (lhs.y != rhs.y) return lhs.y < rhs.y;
                    return lhs.x < rhs.x;
                }
            }.lessThan);
            if (groups.items.len != layout.groups.len) return error.CassetteMismatch;

            const split: oracle.Split = if (groups.items.len == 1)
                .none
            else blk: {
                var distinct_x = false;
                var distinct_y = false;
                for (groups.items[1..]) |group| {
                    distinct_x = distinct_x or group.x != groups.items[0].x;
                    distinct_y = distinct_y or group.y != groups.items[0].y;
                }
                if (distinct_x and !distinct_y) break :blk .vertical;
                if (distinct_y and !distinct_x) break :blk .horizontal;
                break :blk .mixed;
            };
            if (split != layout.split) return error.CassetteMismatch;

            for (layout.groups, 0..) |expected_group, group_index| {
                const pane = groups.items[group_index].pane;
                if (pane.tabs.items.len != expected_group.tabs.len) return error.CassetteMismatch;
                for (pane.tabs.items, 0..) |tab, tab_index| {
                    if (!std.mem.eql(u8, tab.input.getName(), expected_group.tabs[tab_index])) {
                        return error.CassetteMismatch;
                    }
                }
                const active = pane.activeTab() orelse return error.NoActiveTab;
                var active_tab_index: ?usize = null;
                for (pane.tabs.items, 0..) |tab, tab_index| {
                    if (tab == active) active_tab_index = tab_index;
                }
                if (active_tab_index.? != expected_group.active_tab) return error.CassetteMismatch;
            }

            const active_pane = workbench.activePane() orelse return error.NoActiveTab;
            var active_group: ?usize = null;
            for (groups.items, 0..) |group, group_index| {
                if (group.pane == active_pane) active_group = group_index;
            }
            if (active_group.? != layout.active_group) return error.CassetteMismatch;
        }
    };
}
