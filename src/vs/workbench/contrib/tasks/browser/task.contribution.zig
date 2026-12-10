// Port of the running-tasks status item and task settings in
// `src/vs/workbench/contrib/tasks/browser/task.contribution.ts`.
//
// Terminal adaptation: the browser status item is created by a workbench
// contribution. The TUI composes the same listener directly after the status
// bar and task service exist. Menubar/view-title contributions are not added
// because the terminal workbench has no VS Code task view-title toolbar.
const std = @import("std");
const statusbar_mod = @import("../../../browser/parts/statusbar/statusbarPart.zig");
const statusbar = @import("../../../services/statusbar/browser/statusbar.zig");
const contracts = @import("../common/taskService.zig");
const tasks_service = @import("abstractTaskService.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const TaskStatusBar = struct {
    allocator: std.mem.Allocator,
    statusbar: *statusbar_mod.StatusbarService,
    service: *tasks_service.AbstractTaskService,
    accessor: ?statusbar_mod.EntryAccessor = null,
    listener: ?Emitter(contracts.TaskEvent).ListenerId = null,
    text_buf: [64]u8 = undefined,
    aria_buf: [64]u8 = undefined,

    pub fn init(allocator: std.mem.Allocator, statusbar_service: *statusbar_mod.StatusbarService, service: *tasks_service.AbstractTaskService) !*TaskStatusBar {
        const self = try allocator.create(TaskStatusBar);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .statusbar = statusbar_service, .service = service };
        self.listener = try service.on_did_state_change.listen(self, onEvent);
        self.update();
        return self;
    }

    pub fn deinit(self: *TaskStatusBar) void {
        if (self.listener) |listener| self.service.on_did_state_change.unlisten(listener);
        self.listener = null;
        if (self.accessor) |accessor| accessor.dispose();
        self.accessor = null;
        self.allocator.destroy(self);
    }

    fn onEvent(event: contracts.TaskEvent, self: *TaskStatusBar) !void {
        switch (event.kind) {
            .start, .end, .terminated => self.update(),
            else => {},
        }
    }

    fn update(self: *TaskStatusBar) void {
        const count = self.service.active.count();
        if (count == 0) {
            if (self.accessor) |accessor| accessor.dispose();
            self.accessor = null;
            return;
        }
        const text = std.fmt.bufPrint(&self.text_buf, "⚙ {d}", .{count}) catch "⚙";
        const entry: statusbar.StatusbarEntry = .{
            .name = "Running Tasks",
            .text = text,
            .aria_label = std.fmt.bufPrint(&self.aria_buf, "{d} running tasks", .{count}) catch "Running tasks",
            .tooltip = "Show Running Tasks",
            .command = .{ .id = "workbench.action.tasks.showTasks" },
            .kind = .standard,
        };
        if (self.accessor) |accessor| {
            accessor.update(entry);
        } else {
            self.accessor = self.statusbar.addEntry(entry, "status.runningTasks", .left, .{ .number = 50 }) catch null;
        }
    }
};

pub const properties = [_]@import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{ .key = "task.autoDetect", .value_type = "string", .enum_values = &.{ .{ .string = "on" }, .{ .string = "off" } }, .default_json = "\"on\"", .description = "Controls enablement of provideTasks for all task provider extensions." },
    .{ .key = "task.saveBeforeRun", .value_type = "string", .enum_values = &.{ .{ .string = "always" }, .{ .string = "never" }, .{ .string = "prompt" } }, .default_json = "\"always\"", .description = "Save all dirty editors before running a task." },
    .{ .key = "task.problemMatchers.neverPrompt", .value_types = &.{ "boolean", "object" }, .default_json = "false", .description = "Controls whether to show the problem matcher prompt when running a task." },
    .{ .key = "task.quickOpen.history", .value_type = "number", .default_json = "30", .description = "Controls the number of recent items tracked in the task quick open dialog." },
    .{ .key = "task.quickOpen.detail", .value_type = "boolean", .default_json = "true", .description = "Controls whether to show task details in task quick picks." },
    .{ .key = "task.quickOpen.skip", .value_type = "boolean", .default_json = "false", .description = "Controls whether the task quick pick is skipped when only one task exists." },
    .{ .key = "task.quickOpen.showAll", .value_type = "boolean", .default_json = "false", .description = "Use the slower show-all task picker instead of grouped providers." },
    .{ .key = "task.allowAutomaticTasks", .value_type = "string", .enum_values = &.{ .{ .string = "on" }, .{ .string = "off" } }, .default_json = "\"off\"", .description = "Enable automatic tasks on folder open." },
    .{ .key = "task.reconnection", .value_type = "boolean", .default_json = "true", .description = "Reconnect to tasks that have problem matchers on window reload." },
    .{ .key = "task.verboseLogging", .value_type = "boolean", .default_json = "false", .description = "Enable verbose logging for tasks." },
};
