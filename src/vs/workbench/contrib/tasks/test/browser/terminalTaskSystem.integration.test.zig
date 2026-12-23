// Terminal integration: configured workspace tasks run through the shared
// TerminalTaskSystem lifecycle without a Node extension host.
const std = @import("std");
const builtin = @import("builtin");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const contracts = @import("../../common/taskService.zig");
const workbench_test_services = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn Tests(comptime Workbench: type, comptime createView: anytype) type {
    const TestWindow = workbench_test_services.TestWindow(Workbench, createView);
    return struct {
        test "Tasks: a workspace shell task runs, reports its lifecycle and exits cleanly" {
            if (builtin.os.tag == .windows) return error.SkipZigTest; // The integrated terminal PTY is not ported on Windows.
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, ".minecode");
            try tmp.dir.writeFile(io, .{
                .sub_path = ".minecode/tasks.json",
                .data = "{\"version\":\"2.0.0\",\"tasks\":[{\"label\":\"probe\",\"type\":\"shell\",\"command\":\"echo probe-ok\"}]}",
            });
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(root);
            // forkpty is unavailable in some sandboxes; the task system itself is
            // exercised by the unit/collector suites there.
            var pty_probe = @import("../../../../../platform/terminal/node/pty.zig").PtyProcess.spawn(a, .{
                .executable = "/bin/sh",
                .args = &.{ "-c", "exit 0" },
                .cols = 80,
                .rows = 24,
            }) catch |err| switch (err) {
                error.PtyOpenFailed => return error.SkipZigTest,
                else => return err,
            };
            pty_probe.deinit();
            const window = try TestWindow.initWithOptions(a, io, &.{}, 100, 30, .{ .initial_workspace_folders = &.{root} }, null);
            defer window.deinit();
            const wb = window.workbench;
            try wb.lifecycle.setPhase(.Restored);
            while (wb.contributions.idle_phase != null) _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            const status = &wb.statusbar.main_part.model;
            try std.testing.expect(status.findEntry("status.runningTasks") == null);

            const Recorder = struct {
                kinds: std.ArrayList(contracts.TaskEventKind),
                exit_code: ?i32 = null,
                ended: bool = false,
                fn changed(event: contracts.TaskEvent, self: *@This()) !void {
                    try self.kinds.append(std.testing.allocator, event.kind);
                    if (event.kind == .process_ended) self.exit_code = event.exit_code;
                    if (event.kind == .end) self.ended = true;
                }
            };
            var recorder: Recorder = .{ .kinds = .empty };
            defer recorder.kinds.deinit(a);
            const service = wb.task_host.?.service.?;
            const api = try wb.instantiation.invokeFunction(struct {
                fn get(accessor: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !*contracts.ITaskService {
                    return accessor.get(contracts.task_service_id);
                }
            }.get, .{});
            try std.testing.expect(api.on_did_state_change == &service.on_did_state_change);
            const listener = try api.on_did_state_change.listen(&recorder, Recorder.changed);
            defer api.on_did_state_change.unlisten(listener);

            try wb.commands.execute("workbench.action.tasks.runTask");
            for (0..20) |_| {
                time_compat.sleepMillis(io, 5);
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.quick_access.inputService().isVisible()) break;
            }
            const picker = wb.quick_access.inputService().pickerRef();
            try std.testing.expect(picker.isVisible());
            try std.testing.expectEqualStrings("Workspace tasks", picker.activeItem().?.label);
            picker.accept();

            const pick_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < pick_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (picker.isVisible()) {
                    for (picker.items.items, 0..) |item, index| {
                        if (item == .item and std.mem.eql(u8, item.item.label, "probe")) {
                            picker.setActiveIndex(index);
                            picker.accept();
                            break;
                        }
                    }
                }
                if (service.active.count() > 0) break;
                time_compat.sleepMillis(io, 5);
            }
            {
                const running = try api.getActiveTasks(a);
                defer a.free(running);
                try std.testing.expectEqual(1, running.len);
                try std.testing.expectEqualStrings(service.last_task.object.get("_id").?.string, running[0].object.get("_id").?.string);
            }
            try std.testing.expect(status.findEntry("status.runningTasks") != null);

            const deadline = time_compat.milliTimestamp(io) + 10_000;
            var first_disposed = false;
            while ((!recorder.ended or !first_disposed) and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.terminal_controller.service) |terminal_service| {
                    if (terminal_service.active()) |instance| {
                        _ = try instance.feedOutput();
                        instance.flushInput();
                        if (instance.waitForExit(0)) {
                            instance.onProcessExit();
                            try wb.terminal_controller.disposeExitedTerminal(instance);
                            first_disposed = true;
                        }
                    }
                }
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(recorder.ended);
            try std.testing.expect(status.findEntry("status.runningTasks") == null);
            const finished = try api.getActiveTasks(a);
            defer a.free(finished);
            try std.testing.expectEqual(0, finished.len);
            try std.testing.expectEqual(2, std.mem.countScalar(contracts.TaskEventKind, recorder.kinds.items, .changed));
            try std.testing.expectEqual(@as(?i32, 0), recorder.exit_code);

            var saw_start = false;
            var saw_active = false;
            var saw_process = false;
            var saw_ended = false;
            var saw_end = false;
            for (recorder.kinds.items) |kind| {
                if (kind == .start) saw_start = true;
                if (kind == .active and saw_start) saw_active = true;
                if (kind == .process_started and saw_active) saw_process = true;
                if (kind == .process_ended and saw_process) saw_ended = true;
                if (kind == .end and saw_ended) saw_end = true;
            }
            try std.testing.expect(saw_start and saw_active and saw_process and saw_ended and saw_end);

            // A second run reuses the exited task terminal instead of opening a new
            // panel instance. The process was kept mounted by `disposeExitedTerminal`.
            const before = wb.terminal_controller.service.?.instanceCount();
            std.debug.print("task-test terminal count before rerun: {d}\n", .{before});
            const task = service.last_task;
            recorder.ended = false;
            recorder.exit_code = null;
            try service.interface().runTask(task);
            const rerun_deadline = time_compat.milliTimestamp(io) + 10_000;
            var second_disposed = false;
            while ((!recorder.ended or !second_disposed) and time_compat.milliTimestamp(io) < rerun_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.terminal_controller.service) |terminal_service| {
                    if (terminal_service.active()) |instance| {
                        _ = try instance.feedOutput();
                        instance.flushInput();
                        if (instance.waitForExit(0)) {
                            instance.onProcessExit();
                            try wb.terminal_controller.disposeExitedTerminal(instance);
                            second_disposed = true;
                        }
                    }
                }
                time_compat.sleepMillis(io, 5);
            }
            std.debug.print("task-test terminal count after rerun: {d}\n", .{wb.terminal_controller.service.?.instanceCount()});
            try std.testing.expect(recorder.ended);
            if (wb.terminal_controller.service.?.instanceCount() != before) return error.TaskTerminalNotReused;
        }

        test "Tasks: Show Task Log selects the tasks output channel and reveals the panel" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            try std.testing.expect(wb.task_host.?.service == null);
            try std.testing.expect(wb.commands.get("workbench.action.tasks.showLog") != null);
            try wb.commands.execute("workbench.action.tasks.showLog");
            const service = wb.task_host.?.service.?;
            try std.testing.expect(wb.core.context_keys.getContextKeyValue("taskCommandsRegistered").boolean);
            try std.testing.expect(!wb.core.context_keys.getContextKeyValue("taskRunning").boolean);
            try std.testing.expect(!wb.core.context_keys.getContextKeyValue("tasksAvailable").boolean);
            try std.testing.expect(service == try wb.task_host.?.getService());
            try std.testing.expect(wb.output_service.active != null);
            try std.testing.expectEqualStrings("tasks", wb.output_service.active.?.descriptor.id);
            try std.testing.expect(wb.views_api.isViewVisible(@import("../../../../services/output/common/output.zig").OUTPUT_VIEW_ID));
            try wb.output_service.append("tasks", "diagnostic\n");
            try std.testing.expectEqualStrings("diagnostic\n", wb.output_service.getChannel("tasks").?.model.content);
        }

        test "Output: preserving focus still reveals an already active channel" {
            const window = try TestWindow.initWithOptions(std.testing.allocator, std.testing.io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            const id = @import("../../../../services/output/common/output.zig").OUTPUT_VIEW_ID;
            try std.testing.expect(try wb.output_service.setActiveChannel("tasks"));
            const View = @import("../../../output/browser/outputView.zig").OutputViewPane;
            try std.testing.expect(wb.views_api.getViewWithId(View) == null);
            try std.testing.expect(!wb.views_api.isViewVisible(id));
            try std.testing.expect(try wb.output_service.showChannel("tasks", true));
            const original = wb.views_api.getActiveViewWithId(View).?;
            try std.testing.expect(wb.output_service.visible);
            try wb.views_api.closeView(id);
            try std.testing.expect(!wb.output_service.visible);
            try std.testing.expect(try wb.output_service.showChannel("tasks", true));
            try std.testing.expectEqual(original, wb.views_api.getActiveViewWithId(View).?);
            try std.testing.expect(wb.output_service.visible);
            try std.testing.expect(wb.views_api.isViewVisible(id));
            try std.testing.expect(!wb.panel_part.hasCompositeFocus(id));
            try std.testing.expect(try wb.output_service.showChannel("tasks", false));
            try std.testing.expect(wb.panel_part.hasCompositeFocus(id));
        }

        test "Output: Show Output Channels selects a registered channel" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            _ = try wb.output_service.registerChannel(.{ .id = "other", .label = "Other" });
            try std.testing.expect(try wb.output_service.setActiveChannel("other"));
            _ = try wb.output_service.registerChannel(.{ .id = "extension", .label = "Extension", .extension_id = "example.test" });
            try wb.commands.execute("workbench.action.output.showOutputChannels");
            const picker = wb.quick_access.inputService().pickerRef();
            try std.testing.expect(picker.isVisible());
            try std.testing.expectEqualStrings("extension", picker.items.items[0].item.id);
            try std.testing.expect(picker.items.items[1] == .separator);
            var found = false;
            for (picker.items.items, 0..) |item, index| {
                if (item != .item or !std.mem.eql(u8, item.item.label, "Tasks")) continue;
                picker.setActiveIndex(index);
                picker.accept();
                found = true;
                break;
            }
            try std.testing.expect(found);
            try std.testing.expect(wb.output_service.active != null);
            try std.testing.expectEqualStrings("tasks", wb.output_service.active.?.descriptor.id);
            try std.testing.expect(wb.views_api.isViewVisible(@import("../../../../services/output/common/output.zig").OUTPUT_VIEW_ID));
        }

        test "Output: Ctrl+F filters the active channel" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            _ = try wb.output_service.setActiveChannel("tasks");
            try wb.output_service.append("tasks", "keep this\nskip that\n");
            const view = (try wb.views_api.openView(@import("../../../output/browser/outputView.zig").OutputViewPane, true)).?;
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try @import("../../../../electron-browser/terminalHost.zig").renderFrame(wb, &out.writer);
            const event: @import("ui").KeyEvent = .{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(try view.handleKey(&event));
            const filter_widget = view.filter_widget orelse return error.ExpectedOutputFilter;
            try std.testing.expect(filter_widget.hasFocus());
            try filter_widget.setFilterText("keep");
            const task = &filter_widget.delayed_filter_update;
            const due = task.at orelse return error.MissingFilterDeadline;
            for (0..256) |_| {
                if (task.at == null) break;
                _ = try wb.window_events.dispatchChecked(due);
            }
            try std.testing.expectEqualStrings("keep", wb.output_service.filterText().?);
            const escape: @import("ui").KeyEvent = .{ .key = .escape };
            try std.testing.expect(try view.handleKey(&escape));
            try std.testing.expect(wb.output_service.filterText() == null);
        }

        test "Output: log-level filter command toggles the active channel filter" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            try std.testing.expect(wb.output_service.filter_info);
            try wb.commands.execute("workbench.actions.workbench.panel.output.toggle.info");
            try std.testing.expect(!wb.output_service.filter_info);
            try wb.commands.execute("workbench.actions.workbench.panel.output.toggle.info");
            try std.testing.expect(wb.output_service.filter_info);
        }

        test "Output: Clear Output Filter command resets text filtering" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            try wb.output_service.setFilterText("error");
            try wb.commands.execute("workbench.actions.workbench.panel.output.clearFilterText");
            try std.testing.expect(wb.output_service.filterText() == null);
        }

        test "Tasks: instanceLimit allows concurrent instances of the same task" {
            if (builtin.os.tag == .windows) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, ".minecode");
            try tmp.dir.writeFile(io, .{
                .sub_path = ".minecode/tasks.json",
                .data =
                \\{"version":"2.0.0","tasks":[{"label":"wait","type":"shell","command":"sleep 0.4",
                \\ "runOptions":{"instanceLimit":2,"instancePolicy":"prompt"}}]}
                ,
            });
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(root);
            var pty_probe = @import("../../../../../platform/terminal/node/pty.zig").PtyProcess.spawn(a, .{
                .executable = "/bin/sh",
                .args = &.{ "-c", "exit 0" },
                .cols = 80,
                .rows = 24,
            }) catch |err| switch (err) {
                error.PtyOpenFailed => return error.SkipZigTest,
                else => return err,
            };
            pty_probe.deinit();
            const window = try TestWindow.initWithOptions(a, io, &.{}, 100, 30, .{ .initial_workspace_folders = &.{root} }, null);
            defer window.deinit();
            const wb = window.workbench;
            const service = try wb.task_host.?.getService();
            var task_arena = std.heap.ArenaAllocator.init(a);
            defer task_arena.deinit();
            const configured = try @import("../../common/taskConfiguration.zig").load(task_arena.allocator(), io, wb.workspace);
            try service.interface().runTask(configured[0]);
            try service.interface().runTask(configured[0]);
            try std.testing.expectEqual(@as(usize, 2), service.active.count());
            const deadline = time_compat.milliTimestamp(io) + 10_000;
            while (service.active.count() > 0 and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.terminal_controller.service) |terminal_service| {
                    for (terminal_service.group.instances.items) |instance| {
                        _ = try instance.feedOutput();
                        instance.flushInput();
                        if (instance.waitForExit(0)) {
                            instance.onProcessExit();
                            try wb.terminal_controller.disposeExitedTerminal(instance);
                        }
                    }
                }
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expectEqual(@as(usize, 0), service.active.count());
        }

        test "Output: Open Active Log Output File is a safe no-op for memory channels" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            _ = try wb.output_service.setActiveChannel("tasks");
            try wb.commands.execute("workbench.action.openActiveLogOutputFile");
        }

        test "Output: Save Active Output As writes the active channel" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(dir);
            const path = try std.fs.path.join(a, &.{ dir, "saved-output.log" });
            defer a.free(path);
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            _ = try wb.output_service.setActiveChannel("tasks");
            try wb.output_service.append("tasks", "saved output\n");
            try wb.commands.execute("workbench.action.saveActiveLogOutputAs");
            // The picker can outlive an active-channel change. The request
            // belongs to the channel selected when the action started.
            _ = try wb.output_service.registerChannel(.{ .id = "other", .label = "Other" });
            try std.testing.expect(try wb.output_service.setActiveChannel("other"));
            try wb.output_service.append("other", "different output");
            const picker = wb.quick_access.inputService().pickerRef();
            try std.testing.expect(picker.isVisible());
            try picker.setValue(path);
            picker.accept();
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024));
            defer a.free(bytes);
            try std.testing.expectEqualStrings("saved output\n", bytes);
        }

        test "Output: Toggle Output Auto Scroll updates view state" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            const view = (try wb.views_api.openView(@import("../../../output/browser/outputView.zig").OutputViewPane, true)).?;
            try std.testing.expect(!view.scroll_lock);
            try wb.commands.execute("workbench.output.action.toggleAutoScroll");
            try std.testing.expect(view.scroll_lock);
            try wb.commands.execute("workbench.output.action.toggleAutoScroll");
            try std.testing.expect(!view.scroll_lock);
        }

        test "Output: Enter opens the channel picker" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            _ = try wb.output_service.registerChannel(.{ .id = "other", .label = "Other" });
            _ = try wb.output_service.setActiveChannel("tasks");
            const view = (try wb.views_api.openView(@import("../../../output/browser/outputView.zig").OutputViewPane, true)).?;
            try std.testing.expect(try view.handleKey(&.{ .key = .enter }));
            const picker = wb.quick_access.inputService().pickerRef();
            try std.testing.expect(picker.isVisible());
            for (picker.items.items, 0..) |item, index| {
                if (item != .item or !std.mem.eql(u8, item.item.id, "other")) continue;
                picker.setActiveIndex(index);
                picker.accept();
                break;
            }
            try std.testing.expectEqualStrings("other", wb.output_service.active.?.descriptor.id);
        }

        test "Output: file links are detected in output lines" {
            const links = @import("../../../../contrib/output/browser/outputView.zig");
            try std.testing.expectEqualStrings("src/app.zig", links.linkTarget("src/app.zig:3:4: error").?);
            try std.testing.expectEqualStrings("/tmp/app.ts", links.linkTarget("/tmp/app.ts(10,2): error").?);
            try std.testing.expect(links.linkTarget("[error] no file") == null);
            try std.testing.expect(links.linkTarget("just some text") == null);
        }

        test "Output: Clear Output empties the active channel" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            _ = try wb.output_service.setActiveChannel("tasks");
            try wb.output_service.append("tasks", "content\n");
            try wb.commands.execute("workbench.output.action.clearOutput");
            try std.testing.expectEqual(@as(usize, 0), wb.output_service.getChannel("tasks").?.model.content.len);
        }

        test "Output: task configuration changes clear the Tasks channel" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(settings);
            const settings_path = try std.fs.path.join(a, &.{ settings, "settings.json" });
            defer a.free(settings_path);
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}" });
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings_path});
            try wb.output_service.append("tasks", "stale\n");
            const tasks = try wb.task_host.?.getService();
            try wb.setUserConfigurationValue("tasks.quickOpen.history", .{ .integer = 3 });
            try std.testing.expectEqualStrings("stale\n", wb.output_service.getChannel("tasks").?.model.content);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            _ = try tasks.getWorkspaceTasks(arena.allocator());
            try wb.setUserConfigurationValue("tasks.quickOpen.history", .{ .integer = 5 });
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            try std.testing.expectEqual(@as(usize, 0), wb.output_service.getChannel("tasks").?.model.content.len);
        }

        test "Output: clearing a file-backed channel resumes at the current end" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "old\n" });
            const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(dir);
            const path = try std.fs.path.join(a, &.{ dir, "log.txt" });
            defer a.free(path);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const encoded = try @import("../../../../../base/common/stdUri.zig").encodedResource(arena.allocator(), .{ .scheme = "file", .path = .{ .raw = path } });
            const window = try TestWindow.initWithOptions(a, io, &.{}, 80, 24, .{}, null);
            defer window.deinit();
            const wb = window.workbench;
            _ = try wb.output_service.registerChannel(.{ .id = "file-log", .label = "File Log", .source = try std.Uri.parse(encoded) });
            _ = try wb.output_service.setActiveChannel("file-log");
            try wb.output_service.update("file-log", .Append, null);
            try std.testing.expectEqualStrings("old\n", wb.output_service.getChannel("file-log").?.model.content);
            try wb.commands.execute("workbench.output.action.clearOutput");
            try std.testing.expectEqual(@as(usize, 0), wb.output_service.getChannel("file-log").?.model.content.len);
            try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "old\nnew\n" });
            try wb.output_service.update("file-log", .Append, null);
            try std.testing.expectEqualStrings("new\n", wb.output_service.getChannel("file-log").?.model.content);
        }

        test "Tasks: Run Task from the command palette leaves the task picker visible" {
            if (builtin.os.tag == .windows) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, ".minecode");
            try tmp.dir.writeFile(io, .{
                .sub_path = ".minecode/tasks.json",
                .data = "{\"version\":\"2.0.0\",\"tasks\":[{\"label\":\"palette-task\",\"type\":\"shell\",\"command\":\"echo palette\"}]}",
            });
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(root);
            const window = try TestWindow.initWithOptions(a, io, &.{}, 100, 30, .{ .initial_workspace_folders = &.{root} }, null);
            defer window.deinit();
            const wb = window.workbench;
            try wb.quick_access.showCommandPicker();
            const commands = wb.quick_access.controller.pickerRef();
            try commands.setValue(">Tasks: Run Task");
            try std.testing.expectEqualStrings("Tasks: Run Task", commands.activeItem().?.label);
            for (commands.items.items, 0..) |item, index| {
                if (item != .item or !std.mem.eql(u8, item.item.label, "Tasks: Run Task")) continue;
                commands.setActiveIndex(index);
                commands.accept();
                break;
            }
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            const picker = wb.quick_access.inputService().pickerRef();
            try std.testing.expect(picker.isVisible());
            try std.testing.expectEqualStrings("Workspace tasks", picker.activeItem().?.label);
        }
    };
}
