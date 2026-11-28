// Port of provider registration and contributed task selection from
// `src/vs/workbench/contrib/tasks/browser/abstractTaskService.ts`.
// The terminal host executes the selected process or shell task in its PTY.
const std = @import("std");
const contracts = @import("../common/taskService.zig");
const task_types = @import("../common/tasks.zig");
const task_configuration = @import("../common/taskConfiguration.zig");
const StartStopProblemCollector = @import("../common/problemCollectors.zig").StartStopProblemCollector;
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const WorkspaceContext = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const manager = @import("../../../services/extensions/common/extensionHostManager.zig");
const CommandRegistry = @import("../../../browser/commands.zig").CommandRegistry;
const QuickInputService = @import("../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const QuickPick = @import("../../../../platform/quickinput/browser/quickInput.zig").QuickPick;
const Item = @import("../../../../platform/quickinput/common/quickInput.zig").QuickPickItem;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Allocator = std.mem.Allocator;
const Window = @import("../../../../base/common/windowDispatch.zig");
const TerminalInstance = @import("../../terminal/browser/terminalInstance.zig").TerminalInstance;
const PtyExit = @import("../../../../platform/terminal/node/pty.zig").Exit;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const Value = std.json.Value;
const run_command = "workbench.action.tasks.runTask";
const workspace_tasks_type = "$workspace";

pub const Host = struct {
    context: *anyopaque,
    window: ?*Window.Queue = null,
    workspace: ?struct { context: *WorkspaceContext, io: std.Io } = null,
    marker_service: ?*MarkerService = null,
    activate: *const fn (*anyopaque, Allocator, []const u8) anyerror!void,
    run_terminal: *const fn (*anyopaque, Allocator, Value) anyerror!?*TerminalInstance,
    terminate_terminal: ?*const fn (*anyopaque, usize) anyerror!void = null,
};

pub const AbstractTaskService = struct {
    allocator: Allocator,
    commands: *CommandRegistry,
    quick_input: *QuickInputService,
    extensions: []const manager.ExtensionDescription,
    host: Host,
    choices: std.heap.ArenaAllocator,
    tasks: []const std.json.Value = &.{},
    providers: std.AutoArrayHashMapUnmanaged(usize, Entry) = .empty,
    on_did_change_task_providers: Emitter(void),
    on_did_state_change: Emitter(contracts.TaskEvent),
    active: std.StringHashMapUnmanaged(*ActiveTask) = .empty,
    next_handle: usize = 0,
    execution_context: contracts.ExecutionContext = .{},
    pending: ?std.Io.Future(anyerror!void) = null,
    completion: Window.Task = .{},

    const ActiveTask = struct {
        owner: *AbstractTaskService,
        arena: std.heap.ArenaAllocator,
        id: []const u8,
        task: Value,
        terminal: *TerminalInstance,
        exit_listener: ?Subscription = null,
        ready_listener: ?Subscription = null,
        process_started: bool = false,
        dispose_listener: ?Subscription = null,
        line_listener: ?Subscription = null,
        problem_collector: ?StartStopProblemCollector = null,

        fn destroy(self: *ActiveTask) void {
            if (self.exit_listener) |listener| listener.dispose();
            if (self.ready_listener) |listener| listener.dispose();
            if (self.dispose_listener) |listener| listener.dispose();
            if (self.line_listener) |listener| {
                listener.dispose();
                self.terminal.emulator.line_data_enabled = false;
            }
            if (self.problem_collector) |*collector| collector.deinit();
            self.arena.deinit();
            self.owner.allocator.destroy(self);
        }

        fn fire(self: *ActiveTask, kind: @FieldType(contracts.TaskEvent, "kind"), code: ?i32) void {
            self.owner.on_did_state_change.fire(.{
                .kind = kind,
                .id = self.id,
                .task = self.task,
                .terminal_id = self.terminal.id,
                .process_id = if (kind == .process_started) self.terminal.taskProcessId() else null,
                .exit_code = code,
            }) catch {};
        }

        fn finish(self: *ActiveTask, code: ?i32) void {
            _ = self.owner.active.remove(self.id);
            if (self.problem_collector) |*collector| collector.done() catch |err| std.log.warn("Cannot deliver task diagnostics: {s}", .{@errorName(err)});
            self.signalProcessStarted();
            self.fire(.process_ended, code);
            self.fire(.end, code);
            self.destroy();
        }

        fn signalProcessStarted(self: *ActiveTask) void {
            if (self.process_started) return;
            self.process_started = true;
            self.fire(.process_started, null);
        }

        fn ready(_: i64, self: *ActiveTask) !void {
            self.signalProcessStarted();
        }

        fn lineData(line: []const u8, self: *ActiveTask) !void {
            if (self.problem_collector) |*collector| try collector.processLine(line);
        }

        fn exited(exit: PtyExit, self: *ActiveTask) !void {
            self.finish(exit.code);
        }

        fn disposed(_: *TerminalInstance, self: *ActiveTask) !void {
            self.finish(null);
        }
    };

    const Entry = struct { kind: []const u8, provider: contracts.ITaskProvider };
    const Registration = struct {
        service: *AbstractTaskService,
        handle: usize,

        fn dispose(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const service = self.service;
            const entry = service.providers.fetchOrderedRemove(self.handle).?;
            service.allocator.free(entry.value.kind);
            service.allocator.destroy(self);
            service.on_did_change_task_providers.fire({}) catch {};
        }
    };

    pub fn init(self: *@This(), allocator: Allocator, commands: *CommandRegistry, input: *QuickInputService, extensions: []const manager.ExtensionDescription, host: Host) !void {
        self.* = .{
            .allocator = allocator,
            .commands = commands,
            .quick_input = input,
            .extensions = extensions,
            .host = host,
            .choices = .init(allocator),
            .on_did_change_task_providers = .init(allocator),
            .on_did_state_change = .init(allocator),
        };
        self.completion = .{ .queue = host.window, .context = self, .run = completed, .progress = true };
        const has_tasks = host.workspace != null or for (extensions) |extension| {
            if (definitions(extension) != null) break true;
        } else false;
        if (has_tasks) try commands.registerCommand(.{ .id = run_command, .context = self, .run = chooseType }, .{ .id = run_command, .title = "Run Task", .category = "Tasks" }, .{});
    }

    pub fn deinit(self: *@This()) void {
        self.cancelPending();
        self.execution_context.deinit();
        if (self.quick_input.isVisible() and self.quick_input.handler_context == @as(*anyopaque, self)) self.quick_input.hide();
        if (self.commands.get(run_command)) |command| {
            if (command.context == @as(*anyopaque, @ptrCast(self))) self.commands.unregister(run_command);
        }
        std.debug.assert(self.providers.count() == 0);
        self.providers.deinit(self.allocator);
        var running = self.active.valueIterator();
        while (running.next()) |task| task.*.destroy();
        self.active.deinit(self.allocator);
        self.on_did_state_change.deinit();
        self.on_did_change_task_providers.deinit();
        self.choices.deinit();
    }

    pub fn interface(self: *@This()) contracts.ITaskService {
        return .{ .context = self, .register_supported_executions = registerSupportedExecutions, .register_task_provider = registerTaskProvider, .create_task_id = createTaskId, .on_did_state_change = &self.on_did_state_change, .fetch_tasks = fetchTasks, .get_task = getTask, .run_task = runTask, .terminate = terminateTask };
    }

    fn registerSupportedExecutions(context: *anyopaque, custom: ?bool, shell: ?bool, process: ?bool) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.execution_context.register(custom, shell, process);
    }

    fn fetchTasks(context: *anyopaque, arena: Allocator, filter: Value) ![]const Value {
        const self: *@This() = @ptrCast(@alignCast(context));
        const requested_type = task_types.string(filter, "type");
        var kinds: std.StringArrayHashMapUnmanaged(void) = .empty;
        if (requested_type) |kind| {
            try kinds.put(arena, kind, {});
        } else {
            for (self.extensions) |extension| {
                for (definitions(extension) orelse continue) |definition| {
                    if (task_types.string(definition, "type")) |kind| try kinds.put(arena, kind, {});
                }
            }
            for (self.providers.values()) |provider| try kinds.put(arena, provider.kind, {});
        }
        var result: std.ArrayList(Value) = .empty;
        if (self.host.workspace) |workspace| {
            if (requested_type == null or std.mem.eql(u8, requested_type.?, "process") or std.mem.eql(u8, requested_type.?, "shell")) {
                const configured = try task_configuration.load(arena, workspace.io, workspace.context);
                for (configured) |task| {
                    const kind = task_types.string(task_types.field(task, "definition"), "type") orelse continue;
                    if (requested_type) |requested| if (!std.mem.eql(u8, requested, kind)) continue;
                    try result.append(arena, try self.normalize(arena, task));
                }
            }
        }
        for (kinds.keys()) |kind| {
            const event = try std.fmt.allocPrint(arena, "onTaskType:{s}", .{kind});
            try self.host.activate(self.host.context, arena, event);
            var types: std.json.ObjectMap = .empty;
            try types.put(arena, kind, .{ .bool = true });
            const handles = try arena.dupe(usize, self.providers.keys());
            for (handles) |handle| {
                if (self.host.window) |window| try window.io.checkCancel();
                const entry = self.providers.get(handle) orelse continue;
                if (!std.mem.eql(u8, entry.kind, kind)) continue;
                const provided = try entry.provider.provide_tasks(entry.provider.context, arena, .{ .object = types });
                for (provided) |task| {
                    if (task != .object) continue;
                    try result.append(arena, normalize(self, arena, task) catch continue);
                }
            }
        }
        return result.items;
    }

    fn normalize(self: *AbstractTaskService, a: Allocator, value: Value) !Value {
        if (value != .object) return error.InvalidTask;
        const raw = try std.json.Stringify.valueAlloc(a, value, .{});
        var task = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
        const id = try createTaskId(self, a, task);
        try task.object.put(a, "_id", .{ .string = id });
        return task;
    }

    fn getTask(context: *anyopaque, arena: Allocator, value: Value) !Value {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (task_types.string(value, "name") != null) return self.normalize(arena, value);
        const id = task_types.string(value, "id") orelse return error.InvalidTask;
        // A handle returned by fetchTasks is re-resolved from its provider
        // before execution, rather than running a stale cached command.
        const provided = try fetchTasks(self, arena, value);
        for (provided) |task| {
            if (task_types.string(task, "_id")) |task_id| if (std.mem.eql(u8, id, task_id)) return task;
        }
        return error.TaskNotFound;
    }

    fn runTask(context: *anyopaque, value: Value) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const task = try self.normalize(a, value);
        const id = task_types.string(task, "_id").?;
        if (self.active.contains(id)) return error.TaskAlreadyRunning;
        try self.active.ensureUnusedCapacity(self.allocator, 1);
        const active = try self.allocator.create(ActiveTask);
        errdefer self.allocator.destroy(active);
        var collector = if (self.host.marker_service) |service| try StartStopProblemCollector.forTask(self.allocator, service, task) else null;
        errdefer if (collector) |*value_collector| value_collector.deinit();
        const custom = task_types.string(task_types.field(task, "execution"), "customExecution") != null;
        if (custom) self.on_did_state_change.fire(.{ .kind = .custom_accepted, .id = id, .task = task, .terminal_id = 0 }) catch {};
        errdefer if (custom) self.on_did_state_change.fire(.{ .kind = .end, .id = id, .task = task, .terminal_id = 0 }) catch {};
        const terminal = (try self.host.run_terminal(self.host.context, a, task)) orelse {
            // The portable picker test supplies a recording launch boundary.
            self.allocator.destroy(active);
            if (collector) |*value_collector| value_collector.deinit();
            arena.deinit();
            return;
        };
        active.* = .{ .owner = self, .id = id, .task = task, .arena = arena, .terminal = terminal, .problem_collector = collector };
        if (active.problem_collector != null) if (terminal.onLineData) |*event| {
            active.line_listener = try event.listenDisposable(active, ActiveTask.lineData);
            terminal.emulator.line_data_enabled = true;
        };
        errdefer if (active.line_listener) |listener| {
            listener.dispose();
            terminal.emulator.line_data_enabled = false;
        };
        errdefer if (active.exit_listener) |listener| listener.dispose();
        errdefer if (active.ready_listener) |listener| listener.dispose();
        active.exit_listener = try terminal.onExit.listenDisposable(active, ActiveTask.exited);
        if (terminal.onDidProcessReady) |*event| active.ready_listener = try event.listenDisposable(active, ActiveTask.ready);
        if (terminal.onDidDispose) |*event| active.dispose_listener = try event.listenDisposable(active, ActiveTask.disposed);
        self.active.putAssumeCapacityNoClobber(id, active);
        active.fire(.start, null);
        if (terminal.taskProcessId() != null) active.signalProcessStarted();
    }

    fn terminateTask(context: *anyopaque, id: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const active = self.active.get(id) orelse return error.TaskNotFound;
        const terminate = self.host.terminate_terminal orelse return error.UnsupportedTask;
        try terminate(self.host.context, active.terminal.id);
    }

    fn createTaskId(context: *anyopaque, arena: Allocator, task: std.json.Value) ![]const u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        const source = task_types.field(task, "source");
        const execution = task_types.field(task, "execution");
        if (task_types.string(execution, "customExecution") != null) {
            if (task_types.string(task, "_id")) |id| if (id.len != 0) return arena.dupe(u8, id);
        }
        const extension_id = task_types.string(source, "extensionId") orelse return error.InvalidTask;
        const definition = task_types.field(task, "definition");
        const kind = task_types.string(definition, "type") orelse return error.InvalidTaskDefinition;
        var schema: ?std.json.Value = null;
        outer: for (self.extensions) |extension| {
            for (definitions(extension) orelse continue) |candidate| {
                const name = task_types.string(candidate, "type") orelse continue;
                if (std.mem.eql(u8, name, kind)) {
                    schema = candidate;
                    break :outer;
                }
            }
        }
        const key = try task_types.createTaskIdentifier(arena, definition, schema);
        return std.fmt.allocPrint(arena, "{s}.{s}", .{ extension_id, key });
    }

    fn registerTaskProvider(context: *anyopaque, provider: contracts.ITaskProvider, kind: []const u8) !IDisposable {
        const self: *@This() = @ptrCast(@alignCast(context));
        const registration = try self.allocator.create(Registration);
        errdefer self.allocator.destroy(registration);
        const owned = try self.allocator.dupe(u8, kind);
        errdefer self.allocator.free(owned);
        const handle = self.next_handle;
        try self.providers.put(self.allocator, handle, .{ .kind = owned, .provider = provider });
        self.next_handle += 1;
        registration.* = .{ .service = self, .handle = handle };
        self.on_did_change_task_providers.fire({}) catch {};
        return .{ .context = registration, .disposeFn = Registration.dispose };
    }

    fn definitions(extension: manager.ExtensionDescription) ?[]const std.json.Value {
        const contributes = extension.manifest.object.get("contributes") orelse return null;
        if (contributes != .object) return null;
        const defs = contributes.object.get("taskDefinitions") orelse return null;
        return if (defs == .array) defs.array.items else null;
    }

    fn chooseType(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.cancelPending();
        _ = self.choices.reset(.retain_capacity);
        self.tasks = &.{};
        const arena = self.choices.allocator();
        var items: std.ArrayList(Item) = .empty;
        for (self.extensions) |extension| {
            for (definitions(extension) orelse continue) |definition| {
                const kind = string(definition, "type") orelse continue;
                try items.append(arena, .{ .item = .{ .id = kind, .label = kind } });
            }
        }
        if (self.host.workspace) |workspace| if (workspace.context.getWorkspace().folders.items.len != 0) {
            try items.append(arena, .{ .item = .{ .id = workspace_tasks_type, .label = "Workspace tasks" } });
        };
        try self.quick_input.showPick(items.items, .{ .placeholder = "Select a task type" }, chooseTask, self);
    }

    fn chooseTask(context: *anyopaque, picker: *QuickPick) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const selection = picker.selectedItem() orelse return;
        const arena = self.choices.allocator();
        const kind = try arena.dupe(u8, selection.id);
        if (self.host.window) |window| {
            if (window.scheduler != null) {
                self.pending = try window.io.concurrent(loadTasks, .{ self, kind });
                return;
            }
        }
        try self.collectTasks(kind);
    }

    fn loadTasks(self: *AbstractTaskService, kind: []const u8) anyerror!void {
        defer self.completion.post();
        try self.collectTasks(kind);
    }

    pub fn cancelPending(self: *AbstractTaskService) void {
        if (self.pending) |*pending| pending.cancel(self.host.window.?.io) catch {};
        self.pending = null;
        self.completion.schedule(null);
    }

    fn completed(context: *anyopaque, _: i64, _: bool) bool {
        const self: *AbstractTaskService = @ptrCast(@alignCast(context));
        if (self.pending) |*pending| {
            pending.await(self.host.window.?.io) catch |err| {
                if (err != error.Canceled) {
                    if (self.quick_input.on_error) |report| report(self.quick_input.error_context orelse undefined, @errorName(err));
                }
            };
        }
        self.pending = null;
        return true;
    }

    fn collectTasks(self: *AbstractTaskService, kind: []const u8) !void {
        const arena = self.choices.allocator();
        if (std.mem.eql(u8, kind, workspace_tasks_type)) {
            const workspace = self.host.workspace orelse return error.TaskNotFound;
            const configured = try task_configuration.load(arena, workspace.io, workspace.context);
            var items: std.ArrayList(Item) = .empty;
            var selected: std.ArrayList(Value) = .empty;
            for (configured) |task| {
                const name = task_types.string(task, "name") orelse continue;
                const index = try std.fmt.allocPrint(arena, "{d}", .{selected.items.len});
                try items.append(arena, .{ .item = .{ .id = index, .label = name, .description = task_types.string(task, "detail") orelse "Workspace" } });
                try selected.append(arena, try self.normalize(arena, task));
            }
            if (self.host.window) |window| {
                try window.io.checkCancel();
                if (window.scheduler != null and self.quick_input.isVisible()) return;
            }
            self.tasks = selected.items;
            return self.quick_input.showPick(items.items, .{ .placeholder = "Select a task to run", .no_results_label = "No tasks found" }, run, self);
        }
        const event = try std.fmt.allocPrint(arena, "onTaskType:{s}", .{kind});
        try self.host.activate(self.host.context, arena, event);
        var types: std.json.ObjectMap = .empty;
        try types.put(arena, kind, .{ .bool = true });
        var items: std.ArrayList(Item) = .empty;
        var tasks: std.ArrayList(std.json.Value) = .empty;
        // Activation and subsequent provider calls can register new handles.
        const handles = try arena.dupe(usize, self.providers.keys());
        for (handles) |handle| {
            if (self.host.window) |window| try window.io.checkCancel();
            const entry = self.providers.get(handle) orelse continue;
            if (!std.mem.eql(u8, kind, entry.kind)) continue;
            const results = try entry.provider.provide_tasks(entry.provider.context, arena, .{ .object = types });
            for (results) |task| {
                const name = string(task, "name") orelse continue;
                const execution = task.object.get("execution") orelse continue;
                if (execution != .object or (!execution.object.contains("command") and !execution.object.contains("commandLine") and !execution.object.contains("process") and !execution.object.contains("customExecution"))) continue;
                const id = try std.fmt.allocPrint(arena, "{d}", .{tasks.items.len});
                try items.append(arena, .{ .item = .{ .id = id, .label = name, .description = string(task, "detail") orelse "" } });
                try tasks.append(arena, task);
            }
        }
        if (self.host.window) |window| {
            try window.io.checkCancel();
            if (window.scheduler != null and self.quick_input.isVisible()) return;
        }
        self.tasks = tasks.items;
        try self.quick_input.showPick(items.items, .{ .placeholder = "Select a task to run", .no_results_label = "No tasks found" }, run, self);
    }

    fn run(context: *anyopaque, picker: *QuickPick) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const item = picker.selectedItem() orelse return;
        const index = std.fmt.parseInt(usize, item.id, 10) catch return;
        if (index >= self.tasks.len) return;
        try runTask(self, self.tasks[index]);
    }

    fn string(value: std.json.Value, key: []const u8) ?[]const u8 {
        if (value != .object) return null;
        const found = value.object.get(key) orelse return null;
        return if (found == .string) found.string else null;
    }
};
