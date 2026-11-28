// Port of the provider registration contract from `src/vs/workbench/contrib/tasks/common/taskService.ts`.
// The terminal task picker consumes the extension host's task DTOs.
const std = @import("std");
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;

pub const ITaskProvider = struct {
    context: *anyopaque,
    provide_tasks: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const std.json.Value,
};

pub const TaskEvent = struct {
    kind: enum { custom_accepted, start, process_started, process_ended, end },
    id: []const u8,
    task: std.json.Value,
    terminal_id: usize,
    process_id: ?u32 = null,
    exit_code: ?i32 = null,
};

pub const ITaskService = struct {
    context: *anyopaque,
    on_did_state_change: *@import("../../../../base/common/event.zig").Emitter(TaskEvent),
    fetch_tasks: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const std.json.Value,
    get_task: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror!std.json.Value,
    run_task: *const fn (*anyopaque, std.json.Value) anyerror!void,
    terminate: *const fn (*anyopaque, []const u8) anyerror!void,
    create_task_id: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const u8,
    register_task_provider: *const fn (*anyopaque, ITaskProvider, []const u8) anyerror!IDisposable,

    pub fn fetchTasks(self: @This(), arena: std.mem.Allocator, filter: std.json.Value) ![]const std.json.Value {
        return self.fetch_tasks(self.context, arena, filter);
    }

    pub fn getTask(self: @This(), arena: std.mem.Allocator, value: std.json.Value) !std.json.Value {
        return self.get_task(self.context, arena, value);
    }

    pub fn runTask(self: @This(), task: std.json.Value) !void {
        try self.run_task(self.context, task);
    }

    pub fn terminateTask(self: @This(), id: []const u8) !void {
        try self.terminate(self.context, id);
    }

    pub fn createTaskId(self: @This(), arena: std.mem.Allocator, task: std.json.Value) ![]const u8 {
        return self.create_task_id(self.context, arena, task);
    }

    pub fn registerTaskProvider(self: @This(), provider: ITaskProvider, kind: []const u8) !IDisposable {
        return self.register_task_provider(self.context, provider, kind);
    }
};
