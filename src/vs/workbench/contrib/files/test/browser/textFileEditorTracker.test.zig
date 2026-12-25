// Mounted integration coverage for src/vs/workbench/contrib/files/test/browser/textFileEditorTracker.test.ts.

const std = @import("std");
const Io = std.Io;
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const Workbench = Desktop.TerminalWorkbench;
    const restoreContributions = TestWindow.restoreContributions;
    return struct {
        test "Workbench: standalone file watches follow tab and workspace changes" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "first" });
            try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "second" });
            const first = try tmp.dir.realPathFileAlloc(io, "first.txt", a);
            defer a.free(first);
            const second = try tmp.dir.realPathFileAlloc(io, "second.txt", a);
            defer a.free(second);

            const window = try TestWindow.init(a, io, &.{first}, 40, 9);
            defer window.deinit();
            const wb = window.workbench;
            const Watch = struct {
                fn has(workbench: *Workbench, path: []const u8) bool {
                    for (workbench.disk_resource_provider.watches.items) |entry| {
                        const request = entry.owned.requests[0];
                        if (!request.recursive and std.mem.eql(u8, request.path, path)) return true;
                    }
                    return false;
                }
            };
            try std.testing.expect(Watch.has(wb, first));
            try wb.openPath(second);
            try std.testing.expect(!Watch.has(wb, first));
            try std.testing.expect(Watch.has(wb, second));
            try wb.setWorkspaceFolders(&.{std.fs.path.dirname(second).?});
            try std.testing.expect(!Watch.has(wb, second));
            try wb.setWorkspaceFolders(&.{});
            try std.testing.expect(Watch.has(wb, second));
            _ = try wb.closeActive();
            try std.testing.expect(!Watch.has(wb, second));
        }

        test "Workbench: AfterRestored watcher reloads a clean editor" {
            try expectWatcherReload(.workspace);
        }

        test "Workbench: standalone file watcher reloads a clean editor" {
            try expectWatcherReload(.standalone);
        }

        test "Workbench: standalone file changes before native watch registration" {
            try expectWatcherReload(.standalone_before_ready);
        }

        fn expectWatcherReload(scenario: enum { workspace, standalone, standalone_before_ready }) !void {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "watched.txt", "before");
            defer allocator.free(path);
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const tab = workbench.activeTab().?;

            if (scenario == .workspace) try workbench.setWorkspaceFolders(&.{root});
            const disk = &workbench.disk_resource_provider;
            if (scenario == .standalone_before_ready) {
                // Write before dispatching the first idle slice or native watcher reply.
                try workbench.lifecycle.setPhase(.Restored);
                try std.testing.expect(!disk.isWatchReady());
            } else {
                try restoreContributions(workbench);
                const ready_deadline = time_compat.milliTimestamp(io) + 3000;
                while (time_compat.milliTimestamp(io) < ready_deadline and !disk.isWatchReady()) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                    io.sleep(.fromMilliseconds(10), .awake) catch {};
                }
                try std.testing.expect(disk.isWatchReady());
            }

            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "after" });

            const deadline = time_compat.milliTimestamp(std.testing.io) + 3000;
            var reloaded = false;
            while (time_compat.milliTimestamp(std.testing.io) < deadline and !reloaded) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                var value = tab.editor.model.getValue(.TextDefined, true) catch break;
                reloaded = std.mem.eql(u8, value.items, "after");
                value.deinit();
                if (!reloaded) io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
            try std.testing.expect(reloaded);
        }

        test "Workbench: external file changes reload clean editors only" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "external.txt", "before");
            defer allocator.free(path);
            const absolute = try tmp.dir.realPathFileAlloc(io, "external.txt", allocator);
            defer allocator.free(absolute);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const tab = workbench.activeTab().?;

            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "after" });
            workbench.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = absolute }});
            var reload_guard: usize = 0;
            while (workbench.editor_opening.reload_jobs.items.len != 0 and reload_guard < 2000) : (reload_guard += 1) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(reload_guard < 2000);
            var reloaded = try tab.editor.model.getValue(.TextDefined, true);
            defer reloaded.deinit();
            try std.testing.expectEqualStrings("after", reloaded.items);

            // Dirty editors keep the in-memory content.
            try tab.editor.insertText("local ");
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "external" });
            workbench.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = absolute }});
            var preserved = try tab.editor.model.getValue(.TextDefined, true);
            defer preserved.deinit();
            try std.testing.expectEqualStrings("local after", preserved.items);
            try std.testing.expect(tab.editor.hasConflict());
            try std.testing.expect(std.mem.indexOf(u8, tab.editor.message(), "Conflict") != null);
            try std.testing.expectError(error.FileModifiedSince, tab.editor.save());
            try std.testing.expect(tab.editor.isDirty());
            const disk_text = try tmp.dir.readFileAlloc(io, "external.txt", allocator, .unlimited);
            defer allocator.free(disk_text);
            try std.testing.expectEqualStrings("external", disk_text);
        }

        test "Workbench: external file change during in-flight reload queues follow-up reload" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "queued.txt", "initial");
            defer allocator.free(path);
            const absolute = try tmp.dir.realPathFileAlloc(io, "queued.txt", allocator);
            defer allocator.free(absolute);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const tab = workbench.activeTab().?;

            // Start a first reload with "first" on disk, wait for the worker
            // read to finish (before dispatching completion on the window),
            // then overwrite disk with "second" and emit a second change while
            // the first reload job is still tracked in `reload_jobs`.
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "first" });
            workbench.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = absolute }});
            try std.testing.expectEqual(@as(usize, 1), workbench.editor_opening.reload_jobs.items.len);
            const wait_deadline = time_compat.milliTimestamp(io) + 2000;
            while (workbench.editor_opening.reload_jobs.items[0].read.completion.at == null and time_compat.milliTimestamp(io) < wait_deadline) {
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "second" });
            workbench.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = absolute }});
            try std.testing.expect(workbench.editor_opening.reload_jobs.items[0].rerun);

            var guard: usize = 0;
            while (workbench.editor_opening.reload_jobs.items.len != 0 and guard < 2000) : (guard += 1) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(guard < 2000);
            var final_value = try tab.editor.model.getValue(.TextDefined, true);
            defer final_value.deinit();
            try std.testing.expectEqualStrings("second", final_value.items);
        }

        test "Workbench: external file change during async save reloads after save settles" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "save-race.txt", "before");
            defer allocator.free(path);
            const absolute = try tmp.dir.realPathFileAlloc(io, "save-race.txt", allocator);
            defer allocator.free(absolute);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const tab = workbench.activeTab().?;

            try tab.editor.insertText("saved ");
            try tab.editor.requestSave(null);
            // Advance the save fiber into the detached disk write so it writes
            // "saved before" to disk while the document is still marked dirty.
            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
            try std.testing.expect(tab.editor.document.hasPendingSave());
            const write_deadline = time_compat.milliTimestamp(io) + 2000;
            while (time_compat.milliTimestamp(io) < write_deadline) {
                const disk_now = tmp.dir.readFileAlloc(io, "save-race.txt", allocator, .unlimited) catch null;
                if (disk_now) |bytes| {
                    defer allocator.free(bytes);
                    if (std.mem.eql(u8, bytes, "saved before")) break;
                }
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }

            // Simulate an external edit arriving before SaveRequest.complete
            // clears dirty (e.g. a file edited while suspended right after Ctrl+S).
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "external-after-save" });
            workbench.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = absolute }});

            const settle_deadline = time_compat.milliTimestamp(io) + 2000;
            var reloaded = false;
            while (time_compat.milliTimestamp(io) < settle_deadline and !reloaded) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                var value = try tab.editor.model.getValue(.TextDefined, true);
                reloaded = std.mem.eql(u8, value.items, "external-after-save");
                value.deinit();
                if (!reloaded) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(reloaded);
            try std.testing.expect(!tab.editor.isDirty());
        }
    };
}
