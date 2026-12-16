// Port of the running-tasks status item and task settings in
// `src/vs/workbench/contrib/tasks/browser/task.contribution.ts`.
//
// The registry constructs the task status listener at Restored. Terminal cells
// substitute a gear for the tools codicon.
const std = @import("std");
const statusbar_mod = @import("../../../browser/parts/statusbar/statusbarPart.zig");
const statusbar = @import("../../../services/statusbar/browser/statusbar.zig");
const contracts = @import("../common/taskService.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;

const ProgressService = @import("../../../services/progress/browser/progressService.zig").ProgressService;
pub const TaskStatusBar = struct {
    pub const Dependencies = struct { allocator: std.mem.Allocator, statusbar: *statusbar_mod.StatusbarService, progress: *ProgressService };
    pub fn createContribution(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, args: *Dependencies) !@import("../../../../base/common/lifecycle.zig").IDisposable {
        const service = try accessor.get(contracts.task_service_id);
        const self = try init(args.allocator, args.statusbar, service.*, args.progress);
        return .from(TaskStatusBar, self, deinit);
    }
    allocator: std.mem.Allocator,
    statusbar: *statusbar_mod.StatusbarService,
    service: contracts.ITaskService,
    progress: *ProgressService,
    building: ?*ProgressService.Task = null,
    active_tasks_count: usize = 0,
    accessor: ?statusbar_mod.EntryAccessor = null,
    listener: ?Emitter(contracts.TaskEvent).ListenerId = null,
    text_buf: [64]u8 = undefined,
    aria_buf: [64]u8 = undefined,

    pub fn init(allocator: std.mem.Allocator, statusbar_service: *statusbar_mod.StatusbarService, service: contracts.ITaskService, progress: *ProgressService) !*TaskStatusBar {
        const self = try allocator.create(TaskStatusBar);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .statusbar = statusbar_service, .service = service, .progress = progress };
        self.listener = try service.on_did_state_change.listen(self, onEvent);
        errdefer service.on_did_state_change.unlisten(self.listener.?);
        // The terminal can already be running a task when Restored fires.
        try self.update();
        return self;
    }

    pub fn deinit(self: *TaskStatusBar) void {
        if (self.listener) |listener| self.service.on_did_state_change.unlisten(listener);
        self.listener = null;
        self.endProgress();
        if (self.accessor) |accessor| accessor.dispose();
        self.accessor = null;
        self.allocator.destroy(self);
    }

    fn endProgress(self: *TaskStatusBar) void {
        if (self.building) |task| task.end();
        self.building = null;
    }

    fn onEvent(event: contracts.TaskEvent, self: *TaskStatusBar) !void {
        if (event.kind == .changed) return self.update();
        if (event.group != .build or !event.has_problem_matchers) return;
        switch (event.kind) {
            .active => {
                self.active_tasks_count += 1;
                if (self.active_tasks_count == 1) {
                    const progress = try self.progress.start(.{ .location = .Window, .command = "workbench.action.tasks.showTasks" }, null);
                    errdefer progress.end();
                    try progress.report("Building...", null);
                    self.building = progress;
                }
            },
            .inactive => {
                self.active_tasks_count -|= 1;
                if (self.active_tasks_count == 0) self.endProgress();
            },
            .terminated => {
                self.active_tasks_count = 0;
                self.endProgress();
            },
            else => {},
        }
    }

    fn update(self: *TaskStatusBar) !void {
        const running = try self.service.getActiveTasks(self.allocator);
        defer self.allocator.free(running);
        const count = running.len;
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
            self.accessor = self.statusbar.addEntry(entry, "status.runningTasks", .left, .{ .location = .{ .location = .{ .id = "status.problems", .priority = 50 }, .alignment = .right } }) catch null;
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
    .{ .key = "task.allowAutomaticTasks", .scope = .APPLICATION, .restricted = true, .value_type = "string", .enum_values = &.{ .{ .string = "on" }, .{ .string = "off" } }, .default_json = "\"off\"", .description = "Enable automatic tasks - note that tasks won't run in an untrusted workspace." },
    .{ .key = "task.reconnection", .value_type = "boolean", .default_json = "true", .description = "Reconnect to tasks that have problem matchers on window reload." },
    .{ .key = "task.verboseLogging", .value_type = "boolean", .default_json = "false", .description = "Enable verbose logging for tasks." },
};
