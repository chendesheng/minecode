// Replays Helix split/buffer cassettes through the real terminal workbench.

const std = @import("std");
const ui = @import("ui");
const BuiltinExtensionHost = @import("../../../../api/browser/builtinExtensionHost.zig").BuiltinExtensionHost;
const helix_extension = @import("../../browser/helixExtension.zig");
const oracle = @import("../../../../../editor/test/common/oracleCassette.zig");
const window_cassette = @import("../../../../test/common/windowCassette.zig");
const cassettes = @import("../../../../../editor/contrib/helix/test/browser/helixWindowCassettes.generated.zig");
const Position = @import("../../../../../editor/common/core/position.zig").Position;

pub fn Tests(comptime terminal_window_type: type, comptime factory: anytype) type {
    return struct {
        const TestWindow = @import("../../../../test/browser/workbenchTestServices.zig").TestWindow(terminal_window_type, factory);

        test "Helix window cassettes: splits and buffer switches" {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            for (cassettes.files) |file| {
                const case = window_cassette.parseCase(arena.allocator(), file.name, file.data) catch |err| {
                    std.debug.print("window cassette {s}: parse failed: {s}\n", .{ file.name, @errorName(err) });
                    return err;
                };
                if (!std.mem.eql(u8, case.engine, "helix")) return error.InvalidCassette;
                runCase(arena.allocator(), case) catch |err| {
                    std.debug.print("WINDOW_CASSETTE_FAILED Helix {s}: {s}\n", .{ case.case, @errorName(err) });
                    return err;
                };
            }
        }

        fn runCase(allocator: std.mem.Allocator, case: window_cassette.Case) !void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_storage = try allocator.alloc([std.Io.Dir.max_path_bytes]u8, case.seed.buffers.len);
            const paths = try allocator.alloc([]const u8, case.seed.buffers.len);
            for (case.seed.buffers, 0..) |buffer, index| {
                try tmp.dir.writeFile(io, .{ .sub_path = buffer.name, .data = buffer.text });
                const len = try tmp.dir.realPathFile(io, buffer.name, &path_storage[index]);
                paths[index] = path_storage[index][0..len];
            }

            const workbench_window = try TestWindow.init(allocator, io, paths, case.width, case.height);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            if (case.seed.active >= case.seed.buffers.len) return error.InvalidCassette;
            try workbench.activateIndex(case.seed.active);

            for (workbench.part.group_views.items) |pane| {
                for (pane.tabs.items) |tab| {
                    const name = tab.input.getName();
                    for (case.seed.buffers) |seed| {
                        if (std.mem.eql(u8, name, seed.name)) {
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

            const state = case.states[case.states.len - 1];
            const active_tab = workbench.activeTab() orelse return error.NoActiveTab;
            const active_name = active_tab.input.getName();
            var actual_text = try active_tab.editor.model.getValue(.LF, false);
            defer actual_text.deinit();
            const cursor = active_tab.editor.modelCursorPosition();
            if (!std.mem.eql(u8, active_name, state.active_file) or
                !std.mem.eql(u8, actual_text.items, state.active_text) or
                cursor.lineNumber != state.active_cursor[0] or
                cursor.column != state.active_cursor[1] or
                workbench.groupCount() != state.windows)
            {
                std.debug.print(
                    "Helix window mismatch: {s} active={s} cursor={d}:{d} groups={d}\n  expected active={s} cursor={d}:{d} groups={d}\n",
                    .{
                        case.case,
                        active_name,
                        cursor.lineNumber,
                        cursor.column,
                        workbench.groupCount(),
                        state.active_file,
                        state.active_cursor[0],
                        state.active_cursor[1],
                        state.windows,
                    },
                );
                return error.CassetteMismatch;
            }

            const active_pane = workbench.activePane() orelse return error.NoActiveTab;
            var active_index: ?usize = null;
            for (workbench.part.group_views.items, 0..) |pane, index| {
                if (pane == active_pane) active_index = index;
            }
            if (active_index.? != state.active_window) return error.CassetteMismatch;

            for (state.buffers) |expected| {
                var found = false;
                for (workbench.part.group_views.items) |pane| {
                    for (pane.tabs.items) |tab| {
                        if (!std.mem.eql(u8, tab.input.getName(), expected.name)) continue;
                        var text = try tab.editor.model.getValue(.LF, false);
                        defer text.deinit();
                        if (!std.mem.eql(u8, text.items, expected.text)) return error.CassetteMismatch;
                        found = true;
                    }
                }
                if (!found) return error.CassetteMismatch;
            }
        }
    };
}
