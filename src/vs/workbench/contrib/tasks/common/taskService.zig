// Port of the provider registration contract from `src/vs/workbench/contrib/tasks/common/taskService.ts`.
// The terminal task picker consumes the extension host's task DTOs.
const std = @import("std");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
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
    process_id: ?i64 = null,
    exit_code: ?i32 = null,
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
    fetch_tasks: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const std.json.Value,
    get_task: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror!std.json.Value,
    run_task: *const fn (*anyopaque, std.json.Value) anyerror!void,
    terminate: *const fn (*anyopaque, []const u8) anyerror!void,
    create_task_id: *const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror![]const u8,
    register_supported_executions: *const fn (*anyopaque, ?bool, ?bool, ?bool) void,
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

    pub fn registerSupportedExecutions(self: @This(), custom: ?bool, shell: ?bool, process: ?bool) void {
        self.register_supported_executions(self.context, custom, shell, process);
    }

    pub fn registerTaskProvider(self: @This(), provider: ITaskProvider, kind: []const u8) !IDisposable {
        return self.register_task_provider(self.context, provider, kind);
    }
};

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
