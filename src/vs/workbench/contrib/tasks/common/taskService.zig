// Port of the provider registration contract from `src/vs/workbench/contrib/tasks/common/taskService.ts`.
// The terminal task picker consumes the extension host's task DTOs.
const std = @import("std");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");

pub const ITaskProvider = struct {
    context: *anyopaque,
    provide_tasks: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const std.json.Value,
    /// Resolves a configuring task (a tasks.json entry without an execution)
    /// through the provider that owns its definition. Upstream `resolveTask`.
    resolve_task: ?*const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror!?std.json.Value = null,
};

pub const TaskEventKind = enum {
    changed,
    custom_accepted,
    custom_finished,
    start,
    active,
    inactive,
    process_started,
    process_ended,
    terminated,
    problem_matcher_started,
    problem_matcher_ended,
    end,
};

pub const TaskEvent = struct {
    kind: TaskEventKind,
    group: @import("tasks.zig").TaskGroupKind = .none,
    has_problem_matchers: bool = false,
    /// Task identity, used for dependency edges and task-scoped lookups.
    id: []const u8,
    /// Unique execution identity for this instance of the task.
    execution_id: ?[]const u8 = null,
    task: std.json.Value,
    terminal_id: usize,
    process_id: ?i64 = null,
    exit_code: ?i32 = null,
    duration_ms: ?u64 = null,
    has_errors: bool = false,
};

/// Context keys are updated from the extension host's supported-execution
/// registration, as on the upstream AbstractTaskService.
pub const ExecutionContext = struct {
    service: ?contextkey.IContextKeyService = null,
    custom: ?contextkey.IContextKey = null,
    shell: ?contextkey.IContextKey = null,
    process: ?contextkey.IContextKey = null,

    pub fn bind(self: *ExecutionContext, service: contextkey.IContextKeyService) !void {
        self.service = service;
        errdefer self.deinit();
        self.custom = try service.createKey("customExecutionSupported", .{ .boolean = false });
        self.shell = try service.createKey("shellExecutionSupported", .{ .boolean = false });
        self.process = try service.createKey("processExecutionSupported", .{ .boolean = false });
    }

    pub fn deinit(self: *ExecutionContext) void {
        if (self.custom) |key| key.dispose();
        if (self.shell) |key| key.dispose();
        if (self.process) |key| key.dispose();
        self.* = .{};
    }

    pub fn register(self: *ExecutionContext, custom: ?bool, shell: ?bool, process: ?bool) void {
        const service = self.service orelse return;
        const virtual = service.getContextKeyValue("virtualWorkspace");
        const is_virtual = virtual == .string and virtual.string.len > 0;
        if (custom) |supported| self.custom.?.set(.{ .boolean = supported });
        if (shell) |supported| self.shell.?.set(.{ .boolean = supported and !is_virtual });
        if (process) |supported| self.process.?.set(.{ .boolean = supported and !is_virtual });
    }
};

pub const ITaskService = struct {
    context: *anyopaque,
    on_did_state_change: *@import("../../../../base/common/event.zig").Emitter(TaskEvent),
    on_did_change_task_config: *@import("../../../../base/common/event.zig").Emitter(void),
    get_workspace_tasks: *const fn (*anyopaque, std.mem.Allocator) anyerror![]const std.json.Value,
    fetch_tasks: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const std.json.Value,
    get_active_tasks: *const fn (*anyopaque, std.mem.Allocator) anyerror![]const std.json.Value,
    get_task: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror!std.json.Value,
    run_task: *const fn (*anyopaque, std.json.Value) anyerror!void,
    terminate: *const fn (*anyopaque, []const u8) anyerror!void,
    create_task_id: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const u8,
    register_supported_executions: *const fn (*anyopaque, ?bool, ?bool, ?bool) void,
    register_task_provider: *const fn (*anyopaque, ITaskProvider, []const u8) anyerror!IDisposable,
    extension_callback_task_complete: ?*const fn (*anyopaque, []const u8, ?i32) anyerror!void = null,

    /// Workspace task DTOs, including their nested values, live in arena.
    pub fn getWorkspaceTasks(self: @This(), arena: std.mem.Allocator) ![]const std.json.Value {
        return self.get_workspace_tasks(self.context, arena);
    }

    pub fn fetchTasks(self: @This(), arena: std.mem.Allocator, filter: std.json.Value) ![]const std.json.Value {
        return self.fetch_tasks(self.context, arena, filter);
    }

    /// The caller owns the slice. Task values are borrowed until the next
    /// task state change, in terminal launch order.
    pub fn getActiveTasks(self: @This(), allocator: std.mem.Allocator) ![]const std.json.Value {
        return self.get_active_tasks(self.context, allocator);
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

    pub fn registerSupportedExecutions(self: @This(), custom: ?bool, shell: ?bool, process: ?bool) void {
        self.register_supported_executions(self.context, custom, shell, process);
    }

    pub fn registerTaskProvider(self: @This(), provider: ITaskProvider, kind: []const u8) !IDisposable {
        return self.register_task_provider(self.context, provider, kind);
    }

    pub fn extensionCallbackTaskComplete(self: @This(), id: []const u8, result: ?i32) !void {
        const callback = self.extension_callback_task_complete orelse return error.UnsupportedTask;
        return callback(self.context, id, result);
    }
};

pub const task_service_id = instantiation.ServiceIdentifier(ITaskService, "taskService");

test "Task execution registration updates supported contexts and respects virtual workspaces" {
    var keys = contextkey.ContextKeyService.init(std.testing.allocator);
    defer keys.deinit();
    var support: ExecutionContext = .{};
    defer support.deinit();
    const service = keys.interface();
    try support.bind(service);
    try std.testing.expectEqual(false, service.getContextKeyValue("shellExecutionSupported").boolean);
    support.register(true, true, true);
    try std.testing.expectEqual(true, service.getContextKeyValue("shellExecutionSupported").boolean);
    try std.testing.expectEqual(true, service.getContextKeyValue("processExecutionSupported").boolean);
    const virtual = try service.createKey("virtualWorkspace", .{ .string = "" });
    defer virtual.dispose();
    virtual.set(.{ .string = "fixture" });
    support.register(null, true, true);
    try std.testing.expectEqual(false, service.getContextKeyValue("shellExecutionSupported").boolean);
    try std.testing.expectEqual(false, service.getContextKeyValue("processExecutionSupported").boolean);
    try std.testing.expectEqual(true, service.getContextKeyValue("customExecutionSupported").boolean);
}
