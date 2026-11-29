// Replays Helix split/buffer cassettes through the real terminal workbench.

const std = @import("std");
const ui = @import("ui");
const BuiltinExtensionHost = @import("../../../../api/browser/builtinExtensionHost.zig").BuiltinExtensionHost;
const helix_extension = @import("../../browser/helixExtension.zig");
const oracle = @import("../../../../../editor/test/common/oracleCassette.zig");
const cassettes = @import("../../../../../editor/contrib/helix/test/browser/helixCassettes.generated.zig");
const Position = @import("../../../../../editor/common/core/position.zig").Position;

pub fn Tests(comptime terminal_window_type: type, comptime factory: anytype) type {
    return struct {
        const TestWindow = @import("../../../../test/browser/workbenchTestServices.zig").TestWindow(terminal_window_type, factory);

        test "Helix window cassettes: splits and buffer switches" {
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
            try workbench.activateIndex(case.seed.active);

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
            const expected = snapshot.buffers[snapshot.active];
            const expected_name = expected.name orelse return error.MissingBufferName;
            const expected_cursor = expected.cursor orelse return error.MissingCursor;
            const expected_windows = snapshot.windows orelse return error.MissingWindows;
            const expected_active_window = snapshot.active_window orelse return error.MissingWindows;

            const active_tab = workbench.activeTab() orelse return error.NoActiveTab;
            const active_name = active_tab.input.getName();
            var actual_text = try active_tab.editor.model.getValue(.LF, false);
            defer actual_text.deinit();
            const cursor = active_tab.editor.modelCursorPosition();
            if (!std.mem.eql(u8, active_name, expected_name) or
                !std.mem.eql(u8, actual_text.items, expected.text) or
                cursor.lineNumber != expected_cursor[0] or
                cursor.column != expected_cursor[1] or
                workbench.groupCount() != expected_windows)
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
                        expected_windows,
                    },
                );
                return error.CassetteMismatch;
            }

            const active_pane = workbench.activePane() orelse return error.NoActiveTab;
            var active_index: ?usize = null;
            for (workbench.part.group_views.items, 0..) |pane, index| {
                if (pane == active_pane) active_index = index;
            }
            if (active_index.? != expected_active_window) return error.CassetteMismatch;

            for (snapshot.buffers) |buffer| {
                const name = buffer.name orelse return error.MissingBufferName;
                var found = false;
                for (workbench.part.group_views.items) |pane| {
                    for (pane.tabs.items) |tab| {
                        if (!std.mem.eql(u8, tab.input.getName(), name)) continue;
                        var text = try tab.editor.model.getValue(.LF, false);
                        defer text.deinit();
                        if (!std.mem.eql(u8, text.items, buffer.text)) return error.CassetteMismatch;
                        found = true;
                    }
                }
                if (!found) return error.CassetteMismatch;
            }
        }
    };
}
