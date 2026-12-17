// Port of the local task service from
// `src/vs/workbench/contrib/tasks/browser/abstractTaskService.ts`.
//
// The workbench owns this service independently of the Node extension host.
// The terminal registers palette metadata before Restored. Handlers resolve
// the same task service on invocation, including commands with arguments.
// It loads configured workspace/user tasks, resolves contributed providers
// through the extension host hooks, and starts process/shell/custom tasks in
// the shared TerminalTaskSystem. Terminal persistence/reconnection, the
// remaining provider timeout/caching details and the full quick-pick hierarchy
// are documented task-system gaps.
const std = @import("std");
const files = @import("../../../../platform/files/common/files.zig");
const support_sort = @import("../../../../../support/sort.zig");
const contracts = @import("../common/taskService.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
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
const QuickItem = @import("../../../../platform/quickinput/common/quickInput.zig").Item;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const configuration_variables = @import("../../../../platform/configuration/common/configurationVariables.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const platform_commands = @import("../../../../platform/commands/common/commands.zig");
const Allocator = std.mem.Allocator;
const Window = @import("../../../../base/common/windowDispatch.zig");
const TerminalInstance = @import("../../terminal/browser/terminalInstance.zig").TerminalInstance;
const PtyExit = @import("../../../../platform/terminal/node/pty.zig").Exit;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const time_compat = @import("../../../../base/common/timeCompat.zig");
const OutputService = @import("../../output/browser/outputServices.zig").OutputService;
const Value = std.json.Value;
const run_command = "workbench.action.tasks.runTask";
const build_command = "workbench.action.tasks.build";
const test_command = "workbench.action.tasks.test";
const terminate_command = "workbench.action.tasks.terminate";
const show_tasks_command = "workbench.action.tasks.showTasks";
const restart_command = "workbench.action.tasks.restartTask";
const rerun_command = "workbench.action.tasks.reRunTask";
const rerun_all_command = "workbench.action.tasks.rerunAllRunningTasks";
const configure_command = "workbench.action.tasks.configureTaskRunner";
const configure_default_build_command = "workbench.action.tasks.configureDefaultBuildTask";
const configure_default_test_command = "workbench.action.tasks.configureDefaultTestTask";
const toggle_problems_command = "workbench.action.tasks.toggleProblems";
const allow_automatic_command = "workbench.action.tasks.allowAutomaticTasks";
const disallow_automatic_command = "workbench.action.tasks.disallowAutomaticTasks";
const manage_automatic_command = "workbench.action.tasks.manageAutomaticRunning";
const open_user_tasks_command = "workbench.action.tasks.openUserTasks";
const open_workspace_tasks_command = "workbench.action.tasks.openWorkspaceFileTasks";
const show_log_command = "workbench.action.tasks.showLog";
const workspace_tasks_type = "$workspace";
const recent_tasks_type = "$recent";
/// Default launch boundary for tests that only exercise selection. Real
/// services supply the workbench terminal launcher.
fn customLaunch(_: *anyopaque, _: Allocator, _: Value) anyerror!?*TerminalInstance {
    return error.UnsupportedTask;
}

/// The native/workbench side of task execution. The extension host supplies
/// its activation and CustomExecution hooks separately so configured tasks run
/// without a Node host and extension tasks attach when the host starts.
pub const Host = struct {
    file_service: ?files.IFileService = null,
    context: *anyopaque,
    window: ?*Window.Queue = null,
    workspace: ?struct { context: *WorkspaceContext, io: std.Io } = null,
    marker_service: ?*MarkerService = null,
    user_tasks_path: ?[]const u8 = null,
    output: ?*OutputService = null,
    configuration_service: ?configuration.IConfigurationService = null,
    activate: ?*const fn (*anyopaque, Allocator, []const u8) anyerror!void = null,
    run_terminal: *const fn (*anyopaque, Allocator, Value) anyerror!?*TerminalInstance = customLaunch,
    /// Relaunches the task's previous terminal when `presentation` permits
    /// reuse. Returning null falls back to `run_terminal`.
    reuse_terminal: ?*const fn (*anyopaque, Allocator, Value) anyerror!?*TerminalInstance = null,
    terminate_terminal: ?*const fn (*anyopaque, usize) anyerror!void = null,
    show_terminal: ?*const fn (*anyopaque, usize, bool) anyerror!void = null,
    open_tasks_config: ?*const fn (*anyopaque, TaskConfigFile) anyerror!void = null,
    /// Resolves `${config:key}` from the workbench configuration service.
    resolve_config: ?*const fn (*anyopaque, Allocator, []const u8) anyerror!?[]const u8 = null,
    /// Loads/stores the most recently run tasks as JSON values.
    recent_tasks_get: ?*const fn (*anyopaque, Allocator) anyerror!?[]const Value = null,
    recent_tasks_store: ?*const fn (*anyopaque, []const Value) anyerror!void = null,
    /// Answers whether a resource is open for matcher `applyTo` filtering.
    is_resource_open: ?*const fn (?*anyopaque, []const u8) bool = null,
    /// Saves dirty editors before a task process starts.
    save_all: ?*const fn (*anyopaque) anyerror!void = null,
    /// Writes a task setting to the user configuration.
    set_configuration: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
    /// True while the command palette or another quick-access picker owns the
    /// overlay.
    is_quick_input_visible: ?*const fn (*anyopaque) bool = null,
};

pub const ExtensionHooks = struct {
    context: *anyopaque,
    activate: *const fn (*anyopaque, Allocator, []const u8) anyerror!void,
    custom_execution_terminal: *const fn (*anyopaque, Allocator, Value) anyerror!?*TerminalInstance,
};

pub const TaskConfigFile = enum { workspace, user };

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
    pending_dependencies: std.ArrayList(*PendingDependency) = .empty,
    pending_input: ?*InputRun = null,
    next_handle: usize = 0,
    next_execution_id: usize = 1,
    on_did_change_task_config: Emitter(void),
    // The terminal reads workspace tasks on demand instead of keeping the
    // browser's workspace tasks promise. Remember when it first became live.
    tasks_initialized: bool = false,
    configuration_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    files_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    choose_task: Window.Task = .{},
    choose_pending: bool = false,
    execution_context: contracts.ExecutionContext = .{},
    pending: ?std.Io.Future(anyerror!void) = null,
    completion: Window.Task = .{},
    /// Last task selected by a user run, retained for "Rerun Last Task".
    last_task: Value = .null,
    last_arena: std.heap.ArenaAllocator,
    recent_arena: std.heap.ArenaAllocator,
    recent_tasks: std.ArrayList(Value) = .empty,
    running_key: ?contextkey.IContextKey = null,
    tasks_available_key: ?contextkey.IContextKey = null,
    commands_registered_key: ?contextkey.IContextKey = null,
    active_action: enum { terminate, show, restart } = .terminate,
    active_picks: []*ActiveTask = &.{},
    /// Set by the extension host while it is running. Cleared on host stop so
    /// provider activation and CustomExecution cannot reach a disposed host.
    extension_hooks: ?ExtensionHooks = null,

    const ActiveTask = struct {
        owner: *AbstractTaskService,
        arena: std.heap.ArenaAllocator,
        id: []const u8,
        execution_id: []const u8,
        sequence: usize,
        task: Value,
        terminal: *TerminalInstance,
        exit_listener: ?Subscription = null,
        ready_listener: ?Subscription = null,
        process_started: bool = false,
        restart_after_exit: bool = false,
        terminated: bool = false,
        started_at_ms: i64 = 0,
        custom: bool = false,
        dispose_listener: ?Subscription = null,
        line_listener: ?Subscription = null,
        group: task_types.TaskGroupKind = .none,
        has_problem_matchers: bool = false,
        problem_collectors: []StartStopProblemCollector = &.{},

        fn destroy(self: *ActiveTask) void {
            if (self.exit_listener) |listener| listener.dispose();
            if (self.ready_listener) |listener| listener.dispose();
            if (self.dispose_listener) |listener| listener.dispose();
            if (self.line_listener) |listener| {
                listener.dispose();
                self.terminal.emulator.line_data_enabled = false;
            }
            for (self.problem_collectors) |*collector| collector.deinit();
            if (self.problem_collectors.len > 0) self.owner.allocator.free(self.problem_collectors);
            self.arena.deinit();
            self.owner.allocator.destroy(self);
        }

        fn fire(self: *ActiveTask, kind: @FieldType(contracts.TaskEvent, "kind"), code: ?i32) void {
            self.owner.on_did_state_change.fire(.{
                .kind = kind,
                .group = self.group,
                .has_problem_matchers = self.has_problem_matchers,
                .id = self.id,
                .execution_id = self.execution_id,
                .task = self.task,
                .terminal_id = self.terminal.id,
                .process_id = if (kind == .process_started) self.terminal.taskProcessId() else null,
                .exit_code = code,
                .duration_ms = switch (kind) {
                    .process_ended, .inactive, .end, .terminated => self.durationMs(),
                    else => null,
                },
                .has_errors = kind == .problem_matcher_ended and blk: {
                    for (self.problem_collectors) |collector| if (collector.hasErrors()) break :blk true;
                    break :blk false;
                },
            }) catch {};
        }

        fn durationMs(self: *const ActiveTask) ?u64 {
            if (self.started_at_ms == 0) return null;
            const io = if (self.owner.host.window) |window| window.io else return null;
            const now = time_compat.milliTimestamp(io);
            const elapsed = now - self.started_at_ms;
            if (elapsed <= 0) return 0;
            return @intCast(elapsed);
        }

        fn finish(self: *ActiveTask, code: ?i32) void {
            _ = self.owner.active.remove(self.execution_id);
            self.fire(.changed, null);
            if (self.owner.active.count() == 0) self.owner.setRunning(false);
            self.signalProcessStarted();
            self.fire(.process_ended, code);
            self.fire(.inactive, code);
            if (self.problem_collectors.len > 0) self.fire(.problem_matcher_ended, code);
            for (self.problem_collectors) |*collector| collector.done() catch |err| std.log.warn("Cannot deliver task diagnostics: {s}", .{@errorName(err)});
            if (self.terminated) self.fire(.terminated, code);
            if (self.custom) self.fire(.custom_finished, code);
            self.fire(.end, code);
            if (self.restart_after_exit) {
                self.restart_after_exit = false;
                // The task arena is still live; `runTask` normalizes into a new
                // arena before this snapshot is released.
                runTask(@ptrCast(self.owner), self.task) catch self.owner.logOutput("Task system: restart failed\n");
            }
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

        fn onBackgroundState(context: ?*anyopaque, active: bool) void {
            const self: *ActiveTask = @ptrCast(@alignCast(context orelse return));
            self.fire(if (active) .active else .inactive, null);
        }

        fn lineData(line: []const u8, self: *ActiveTask) !void {
            for (self.problem_collectors) |*collector| try collector.processLine(line);
        }

        fn exited(exit: PtyExit, self: *ActiveTask) !void {
            self.finish(exit.code);
        }

        fn disposed(_: *TerminalInstance, self: *ActiveTask) !void {
            self.finish(null);
        }
    };

    const PendingDependency = struct {
        owner: *AbstractTaskService,
        arena: std.heap.ArenaAllocator,
        parent_json: []const u8,
        labels: []const []const u8,
        chain: []const []const u8,
        index: usize = 0,
        sequence: bool = true,
        current_id: ?[]const u8 = null,
        waiting_ids: std.ArrayList([]const u8) = .empty,
        pending_count: usize = 0,
        failed: bool = false,
        finished: bool = false,
        listener: ?Subscription = null,

        fn dispose(self: *PendingDependency) void {
            if (self.listener) |listener| listener.dispose();
            self.listener = null;
            const owner = self.owner;
            self.arena.deinit();
            owner.allocator.destroy(self);
            for (owner.pending_dependencies.items, 0..) |candidate, index| {
                if (candidate == self) {
                    _ = owner.pending_dependencies.swapRemove(index);
                    break;
                }
            }
        }

        /// Starts the parent without re-entering the dependsOn graph. The
        /// dependencies have already completed; re-running `runTask` here
        /// would execute them a second time.
        fn startParent(self: *PendingDependency) void {
            if (self.finished) return;
            self.finished = true;
            const owner = self.owner;
            var arena = std.heap.ArenaAllocator.init(owner.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const task = std.json.parseFromSliceLeaky(Value, a, self.parent_json, .{}) catch {
                self.dispose();
                return;
            };
            if (task_types.field(task, "execution") == .null) {
                owner.completeCompound(task);
            } else {
                startTask(@ptrCast(owner), task) catch {
                    owner.logOutput("Task system: the task could not be started\n");
                };
            }
            self.dispose();
        }

        fn onEvent(event: contracts.TaskEvent, self: *PendingDependency) anyerror!void {
            if (event.kind != .end) return;
            if (!self.sequence) {
                for (self.waiting_ids.items, 0..) |id, index| {
                    if (!std.mem.eql(u8, event.id, id)) continue;
                    _ = self.waiting_ids.orderedRemove(index);
                    if (self.pending_count > 0) self.pending_count -= 1;
                    if (event.exit_code) |code| {
                        if (code != 0) self.failed = true;
                    }
                    if (self.pending_count == 0) {
                        if (self.failed) {
                            self.owner.logOutput("Task system: dependency failed; dependent task was not started\n");
                            self.dispose();
                        } else {
                            self.startParent();
                        }
                    }
                    return;
                }
                return;
            }
            const current = self.current_id orelse return;
            if (!std.mem.eql(u8, event.id, current)) return;
            if (event.exit_code) |code| {
                if (code != 0) {
                    self.owner.logOutput("Task system: dependency failed; dependent task was not started\n");
                    self.dispose();
                    return;
                }
            }
            try self.startNext();
        }

        fn startNext(self: *PendingDependency) anyerror!void {
            const owner = self.owner;
            if (owner.host.workspace == null) {
                self.dispose();
                return;
            }
            while (self.index < self.labels.len) {
                const label = self.labels[self.index];
                self.index += 1;
                const cycle = for (self.chain) |ancestor| {
                    if (std.mem.eql(u8, ancestor, label)) break true;
                } else false;
                if (cycle) {
                    owner.logOutput("Task system: dependency cycle ignored\n");
                    continue;
                }
                var load_arena = std.heap.ArenaAllocator.init(owner.allocator);
                defer load_arena.deinit();
                const configured = owner.getWorkspaceTasks(load_arena.allocator()) catch continue;
                var found: ?Value = null;
                for (configured) |task| {
                    const name = task_types.string(task, "name") orelse continue;
                    if (!std.mem.eql(u8, name, label)) continue;
                    found = task;
                    break;
                }
                const task = found orelse {
                    owner.logOutput("Task system: a dependent task could not be resolved\n");
                    continue;
                };
                const a = self.arena.allocator();
                const normalized = owner.normalize(a, task) catch continue;
                const id = task_types.string(normalized, "_id") orelse continue;
                if (self.sequence) {
                    self.current_id = try a.dupe(u8, id);
                    if (owner.taskInstanceCount(id) > 0) return;
                    if (task_types.field(normalized, "execution") == .null and task_types.field(normalized, "dependsOn") == .null) {
                        owner.completeCompound(normalized);
                        return;
                    }
                    runTask(@ptrCast(owner), normalized) catch |err| switch (err) {
                        error.TaskAlreadyRunning => return,
                        else => {
                            owner.logOutput("Task system: a dependent task could not be started\n");
                            continue;
                        },
                    };
                    return;
                }
                try self.waiting_ids.append(a, try a.dupe(u8, id));
                self.pending_count += 1;
                if (owner.taskInstanceCount(id) > 0) continue;
                if (task_types.field(normalized, "execution") == .null and task_types.field(normalized, "dependsOn") == .null) {
                    owner.completeCompound(normalized);
                    continue;
                }
                runTask(@ptrCast(owner), normalized) catch |err| switch (err) {
                    error.TaskAlreadyRunning => continue,
                    else => {
                        owner.logOutput("Task system: a dependent task could not be started\n");
                        if (self.pending_count > 0) self.pending_count -= 1;
                        if (self.waiting_ids.items.len > 0) _ = self.waiting_ids.pop();
                        continue;
                    },
                };
            }
            if (!self.sequence and self.pending_count > 0) return;
            self.startParent();
        }
    };

    fn cloneValue(a: Allocator, value: Value) !Value {
        const raw = try std.json.Stringify.valueAlloc(a, value, .{});
        return std.json.parseFromSliceLeaky(Value, a, raw, .{});
    }

    /// One interactive `${input:...}` prompt. The task snapshot and prompt
    /// strings live in the arena until the answer is applied.
    const InputRun = struct {
        owner: *AbstractTaskService,
        arena: std.heap.ArenaAllocator,
        task: Value,
        name: []const u8,
        default: ?[]const u8 = null,
        values: []const []const u8 = &.{},

        fn destroy(self: *InputRun) void {
            const owner = self.owner;
            self.arena.deinit();
            owner.allocator.destroy(self);
        }

        fn apply(self: *InputRun, answer: ?[]const u8) !void {
            self.owner.pending_input = null;
            defer self.destroy();
            const value = answer orelse return;
            const effective = if (value.len == 0) self.default orelse "" else value;
            const replaced = try replaceInputValue(self.arena.allocator(), self.task, self.name, effective);
            try runTask(@ptrCast(self.owner), replaced);
        }

        fn onString(context: *anyopaque, value: ?[]const u8) !void {
            const self: *InputRun = @ptrCast(@alignCast(context));
            try self.apply(value);
        }

        fn onPick(context: *anyopaque, item: ?*const QuickItem) !void {
            const self: *InputRun = @ptrCast(@alignCast(context));
            const selected = item orelse return self.apply(null);
            const index = std.fmt.parseInt(usize, selected.id, 10) catch return self.apply(null);
            if (index >= self.values.len) return self.apply(null);
            try self.apply(self.values[index]);
        }
    };

    fn inputNameAt(text: []const u8, from: usize) ?struct { name: []const u8, end: usize } {
        const start_tag = "${input:";
        const start = std.mem.indexOfPos(u8, text, from, start_tag) orelse return null;
        const name_start = start + start_tag.len;
        const close = std.mem.indexOfScalarPos(u8, text, name_start, '}') orelse return null;
        if (close == name_start) return null;
        return .{ .name = text[name_start..close], .end = close };
    }

    fn collectInputNames(a: Allocator, value: Value, names: *std.ArrayList([]const u8)) !void {
        switch (value) {
            .string => |text| {
                var offset: usize = 0;
                while (inputNameAt(text, offset)) |found| {
                    var seen = false;
                    for (names.items) |existing| if (std.mem.eql(u8, existing, found.name)) {
                        seen = true;
                        break;
                    };
                    if (!seen) try names.append(a, try a.dupe(u8, found.name));
                    offset = found.end + 1;
                }
            },
            .array => |array| for (array.items) |entry| try collectInputNames(a, entry, names),
            .object => |object| for (object.keys(), object.values()) |key, entry| {
                if (std.mem.eql(u8, key, "__inputs")) continue;
                try collectInputNames(a, entry, names);
            },
            else => {},
        }
    }

    fn replaceInputValue(a: Allocator, value: Value, name: []const u8, replacement: []const u8) !Value {
        return switch (value) {
            .string => |text| blk: {
                const needle = try std.fmt.allocPrint(a, "${{input:{s}}}", .{name});
                break :blk .{ .string = try std.mem.replaceOwned(u8, a, text, needle, replacement) };
            },
            .array => |array| blk: {
                var result = std.json.Array.init(a);
                for (array.items) |entry| try result.append(try replaceInputValue(a, entry, name, replacement));
                break :blk .{ .array = result };
            },
            .object => |object| blk: {
                var result: std.json.ObjectMap = .empty;
                for (object.keys(), object.values()) |key, entry| {
                    if (std.mem.eql(u8, key, "__inputs")) {
                        try result.put(a, key, entry);
                    } else {
                        try result.put(a, key, try replaceInputValue(a, entry, name, replacement));
                    }
                }
                break :blk .{ .object = result };
            },
            else => value,
        };
    }

    fn findInputDefinition(task: Value, name: []const u8) ?Value {
        const inputs = task_types.field(task, "__inputs");
        if (inputs != .array) return null;
        for (inputs.array.items) |entry| {
            if (task_types.string(entry, "id")) |id| if (std.mem.eql(u8, id, name)) return entry;
        }
        return null;
    }

    /// Starts one interactive prompt for the first resolvable `${input:...}`.
    /// Returns true when a prompt was started; the answer re-enters `runTask`.
    fn beginInputResolution(self: *@This(), value: Value) !bool {
        if (value != .object) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        var transferred = false;
        defer if (!transferred) arena.deinit();
        const cloned = try cloneValue(arena.allocator(), value);
        var names: std.ArrayList([]const u8) = .empty;
        try collectInputNames(arena.allocator(), cloned, &names);
        for (names.items) |name| {
            const definition = findInputDefinition(cloned, name) orelse continue;
            const kind = task_types.string(definition, "type") orelse continue;
            const prompt = try self.allocator.create(InputRun);
            prompt.* = .{
                .owner = self,
                .arena = arena,
                .task = cloned,
                .name = name,
                .default = task_types.string(definition, "default"),
            };
            transferred = true;
            errdefer prompt.destroy();
            // Names and definition strings already belong to the snapshot.
            // Further allocations must update the arena the callback frees.
            const a = prompt.arena.allocator();
            if (std.mem.eql(u8, kind, "promptString")) {
                const description = task_types.string(definition, "description") orelse prompt.name;
                const placeholder = if (prompt.default) |default|
                    try std.fmt.allocPrint(a, "{s} (default: {s})", .{ description, default })
                else
                    description;
                try self.quick_input.input(placeholder, InputRun.onString, prompt);
                self.pending_input = prompt;
                return true;
            }
            if (std.mem.eql(u8, kind, "pickString")) {
                const options = task_types.field(definition, "options");
                if (options != .array) {
                    prompt.destroy();
                    return false;
                }
                var items: std.ArrayList(Item) = .empty;
                var values: std.ArrayList([]const u8) = .empty;
                for (options.array.items) |option| {
                    const value_text = if (option == .string) option.string else task_types.string(option, "value") orelse continue;
                    const label = if (option == .object) task_types.string(option, "label") orelse value_text else value_text;
                    const index = try std.fmt.allocPrint(a, "{d}", .{values.items.len});
                    try items.append(a, .{ .item = .{ .id = index, .label = label, .description = value_text } });
                    try values.append(a, value_text);
                }
                prompt.values = values.items;
                var active_id: ?[]const u8 = null;
                if (prompt.default) |default| {
                    for (values.items, 0..) |candidate_value, index| {
                        if (!std.mem.eql(u8, candidate_value, default)) continue;
                        active_id = items.items[index].item.id;
                        break;
                    }
                }
                if (items.items.len == 0) {
                    prompt.destroy();
                    return false;
                }
                const description = task_types.string(definition, "description") orelse "Select a value";
                try self.quick_input.pick(items.items, .{ .placeholder = description, .active_id = active_id }, InputRun.onPick, prompt);
                self.pending_input = prompt;
                return true;
            }
            // Command input and unknown input kinds remain unresolved.
            prompt.destroy();
            return false;
        }
        return false;
    }

    fn replaceConfigVariables(self: *@This(), a: Allocator, value: Value) !Value {
        return switch (value) {
            .string => |text| .{ .string = try self.replaceConfigText(a, text) },
            .array => |array| blk: {
                var result = std.json.Array.init(a);
                for (array.items) |entry| try result.append(try self.replaceConfigVariables(a, entry));
                break :blk .{ .array = result };
            },
            .object => |object| blk: {
                var result: std.json.ObjectMap = .empty;
                for (object.keys(), object.values()) |key, entry| try result.put(a, key, try self.replaceConfigVariables(a, entry));
                break :blk .{ .object = result };
            },
            else => value,
        };
    }

    fn replaceConfigText(self: *@This(), a: Allocator, text: []const u8) ![]const u8 {
        const resolve = self.host.resolve_config orelse return text;
        if (std.mem.indexOf(u8, text, "${config:") == null) return text;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var offset: usize = 0;
        while (offset < text.len) {
            const parsed = configuration_variables.parseConfigurationVariable(text, offset) orelse {
                try out.append(a, text[offset]);
                offset += 1;
                continue;
            };
            var replaced = false;
            if (std.mem.eql(u8, parsed.replacement.name, "config")) {
                if (parsed.replacement.arg) |key| {
                    if (resolve(self.host.context, a, key) catch null) |value| {
                        try out.appendSlice(a, value);
                        replaced = true;
                    }
                }
            }
            if (!replaced) try out.appendSlice(a, parsed.replacement.id);
            offset = parsed.end + 1;
        }
        return out.toOwnedSlice(a);
    }

    const Entry = struct { kind: []const u8, provider: contracts.ITaskProvider };
    const Registration = struct {
        service: *AbstractTaskService,
        handle: usize,

        fn dispose(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const service = self.service;
            if (service.providers.fetchOrderedRemove(self.handle)) |entry| service.allocator.free(entry.value.kind);
            service.allocator.destroy(self);
            service.on_did_change_task_providers.fire({}) catch {};
        }
    };

    /// Standalone callers own both command registration and service.
    pub fn init(self: *@This(), allocator: Allocator, commands: *CommandRegistry, input: *QuickInputService, extensions: []const manager.ExtensionDescription, host: Host) !void {
        try self.initService(allocator, commands, input, extensions, host);
        errdefer self.deinit();
        try registerCommands(commands, self, ready);
    }

    fn ready(self: *@This()) !*AbstractTaskService {
        return self;
    }

    pub fn initService(self: *@This(), allocator: Allocator, commands: *CommandRegistry, input: *QuickInputService, extensions: []const manager.ExtensionDescription, host: Host) !void {
        self.* = .{
            .allocator = allocator,
            .commands = commands,
            .quick_input = input,
            .extensions = extensions,
            .host = host,
            .choices = .init(allocator),
            .last_arena = .init(allocator),
            .recent_arena = .init(allocator),
            .on_did_change_task_providers = .init(allocator),
            .on_did_state_change = .init(allocator),
            .on_did_change_task_config = .init(allocator),
        };
        self.completion = .{ .queue = host.window, .context = self, .run = completed, .progress = true };
        self.choose_task = .{ .queue = host.window, .context = self, .run = runDeferredChooseType, .progress = true };
        errdefer self.deinit();
        if (host.configuration_service) |service| {
            if (service.on_did_change_configuration) |changes| self.configuration_listener = try changes.listenDisposable(self, onConfigurationChanged);
        }
        if (host.file_service) |file_service| self.files_listener = try file_service.on_did_files_change.listenDisposable(self, filesChanged);
    }

    fn onConfigurationChanged(change: configuration.Change, self: *AbstractTaskService) !void {
        if (!self.tasks_initialized or !configuration.affectsConfiguration(change, "tasks")) return;
        try self.workspaceTasksChanged();
    }

    fn workspaceTasksChanged(self: *AbstractTaskService) !void {
        if (self.tasks_initialized) {
            if (self.host.output) |output| output.clearChannel(@import("../../../services/output/common/output.zig").TASKS_OUTPUT_CHANNEL_ID) catch {};
        }
        try self.on_did_change_task_config.fire({});
    }

    // Local tasks.json is read by taskConfiguration, outside the settings
    // model. Translate file events into the task service's configuration event.
    fn filesChanged(changes: files.FileChangesEvent, self: *AbstractTaskService) !void {
        const workspace = self.host.workspace orelse return;
        var temp = std.heap.ArenaAllocator.init(self.allocator);
        defer temp.deinit();
        for (workspace.context.getWorkspace().folders.items) |folder| {
            const path = try @import("../../../services/configuration/common/configuration.zig").folderConfigPath(temp.allocator(), folder.resource, "tasks.json");
            if (changes.affects(path, &.{})) return self.workspaceTasksChanged();
        }
    }

    pub fn deinit(self: *@This()) void {
        if (self.files_listener) |listener| listener.dispose();
        if (self.configuration_listener) |listener| listener.dispose();
        self.cancelPending();
        self.choose_task.cancel();
        self.execution_context.deinit();
        // input() and pick() wrap the callback context in a one-shot bridge.
        if (self.pending_input != null or self.quick_input.handler_context == @as(*anyopaque, self)) self.quick_input.hide();
        unregisterCommands(self.commands, self);
        std.debug.assert(self.providers.count() == 0);
        self.providers.deinit(self.allocator);
        while (self.pending_dependencies.items.len > 0) self.pending_dependencies.items[self.pending_dependencies.items.len - 1].dispose();
        self.pending_dependencies.deinit(self.allocator);
        var running = self.active.valueIterator();
        while (running.next()) |task| task.*.destroy();
        self.active.deinit(self.allocator);
        if (self.running_key) |key| key.dispose();
        if (self.tasks_available_key) |key| key.dispose();
        if (self.commands_registered_key) |key| key.dispose();
        self.on_did_state_change.deinit();
        self.on_did_change_task_config.deinit();
        self.on_did_change_task_providers.deinit();
        self.choices.deinit();
        self.last_arena.deinit();
        self.recent_tasks.deinit(self.allocator);
        self.recent_arena.deinit();
    }

    pub fn bindContextKeys(self: *@This(), service: contextkey.IContextKeyService) !void {
        try self.execution_context.bind(service);
        self.running_key = try service.createKey("taskRunning", .{ .boolean = false });
        self.tasks_available_key = try service.createKey("tasksAvailable", .{ .boolean = false });
        self.commands_registered_key = try service.createKey("taskCommandsRegistered", .{ .boolean = false });
        self.commands_registered_key.?.set(.{ .boolean = true });
    }

    fn setRunning(self: *@This(), running: bool) void {
        if (self.running_key) |key| key.set(.{ .boolean = running });
    }

    fn setTasksAvailable(self: *@This(), available: bool) void {
        if (self.tasks_available_key) |key| key.set(.{ .boolean = available });
    }

    pub fn interface(self: *@This()) contracts.ITaskService {
        return .{
            .context = self,
            .register_supported_executions = registerSupportedExecutions,
            .register_task_provider = registerTaskProvider,
            .create_task_id = createTaskId,
            .on_did_state_change = &self.on_did_state_change,
            .on_did_change_task_config = &self.on_did_change_task_config,
            .get_workspace_tasks = workspaceTasks,
            .fetch_tasks = fetchTasks,
            .get_active_tasks = getActiveTasks,
            .get_task = getTask,
            .run_task = runTask,
            .terminate = terminateTask,
            .extension_callback_task_complete = extensionCallbackTaskComplete,
        };
    }

    fn workspaceTasks(context: *anyopaque, arena: Allocator) ![]const Value {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.getWorkspaceTasks(arena);
    }

    const task_commands = [_]struct { id: []const u8, title: []const u8, run: *const fn (*anyopaque) anyerror!void }{
        .{ .id = run_command, .title = "Run Task", .run = chooseType },
        .{ .id = build_command, .title = "Run Build Task", .run = runBuild },
        .{ .id = test_command, .title = "Run Test Task", .run = runTest },
        .{ .id = terminate_command, .title = "Terminate Task", .run = terminateCommand },
        .{ .id = show_tasks_command, .title = "Show Running Tasks", .run = showTasksCommand },
        .{ .id = restart_command, .title = "Restart Running Task", .run = restartCommand },
        .{ .id = rerun_command, .title = "Rerun Last Task", .run = rerunCommand },
        .{ .id = rerun_all_command, .title = "Rerun All Running Tasks", .run = rerunAllCommand },
        .{ .id = configure_command, .title = "Configure Tasks", .run = configureCommand },
        .{ .id = configure_default_build_command, .title = "Configure Default Build Task", .run = configureDefaultBuildCommand },
        .{ .id = configure_default_test_command, .title = "Configure Default Test Task", .run = configureDefaultTestCommand },
        .{ .id = toggle_problems_command, .title = "Toggle Problems", .run = toggleProblemsCommand },
        .{ .id = allow_automatic_command, .title = "Allow Automatic Tasks", .run = allowAutomaticTasksCommand },
        .{ .id = disallow_automatic_command, .title = "Disallow Automatic Tasks", .run = disallowAutomaticTasksCommand },
        .{ .id = manage_automatic_command, .title = "Manage Automatic Tasks", .run = manageAutomaticTasksCommand },
        .{ .id = open_user_tasks_command, .title = "Open User Tasks", .run = openUserTasksCommand },
        .{ .id = open_workspace_tasks_command, .title = "Open Workspace Tasks", .run = openWorkspaceTasksCommand },
        .{ .id = show_log_command, .title = "Show Task Log", .run = showLogCommand },
    };

    pub fn registerCommands(registry: *CommandRegistry, owner: anytype, comptime resolve: fn (@TypeOf(owner)) anyerror!*AbstractTaskService) !void {
        errdefer unregisterCommands(registry, owner);
        inline for (task_commands) |command| {
            const Handler = struct {
                fn run(context: *anyopaque) !void {
                    return command.run(try resolve(@ptrCast(@alignCast(context))));
                }
                fn withArgument(context: *anyopaque, argument: platform_commands.CommandArgument) !void {
                    return runTaskArgument(try resolve(@ptrCast(@alignCast(context))), argument);
                }
            };
            try registry.registerCommand(.{
                .id = command.id,
                .context = owner,
                .run = Handler.run,
                .run_with_argument = if (comptime std.mem.eql(u8, command.id, run_command)) Handler.withArgument else null,
            }, .{ .id = command.id, .title = command.title, .category = "Tasks" }, .{});
        }
    }

    pub fn unregisterCommands(registry: *CommandRegistry, owner: *anyopaque) void {
        for (task_commands) |entry| {
            if (registry.get(entry.id)) |command| {
                if (command.context == owner) registry.unregister(entry.id);
            }
        }
    }

    fn runBuild(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.runGroup("build");
    }

    fn runTest(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.runGroup("test");
    }

    fn showLogCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.showTaskOutput();
    }

    fn configureCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.openConfig(.workspace);
    }

    fn configureDefaultBuildCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.openConfig(.workspace);
    }

    fn configureDefaultTestCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.openConfig(.workspace);
    }

    fn toggleProblemsCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        _ = try self.commands.execute("workbench.actions.view.toggleProblems");
    }

    fn setAutomaticTasks(self: *@This(), enabled: bool) !void {
        const set = self.host.set_configuration orelse return error.UnsupportedTask;
        try set(self.host.context, "task.allowAutomaticTasks", if (enabled) "on" else "off");
    }

    fn allowAutomaticTasksCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.setAutomaticTasks(true);
        try self.on_did_change_task_config.fire({});
    }

    fn disallowAutomaticTasksCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.setAutomaticTasks(false);
    }

    const ManageAutomatic = struct {
        allocator: std.mem.Allocator,
        service: *AbstractTaskService,

        fn selected(context: *anyopaque, picker: *QuickPick) !void {
            const self: *ManageAutomatic = @ptrCast(@alignCast(context));
            defer self.allocator.destroy(self);
            const choice = picker.selectedItem() orelse return;
            if (std.mem.eql(u8, choice.id, "allow")) {
                try self.service.setAutomaticTasks(true);
            } else {
                try self.service.setAutomaticTasks(false);
            }
        }
    };

    fn manageAutomaticTasksCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        _ = self.choices.reset(.retain_capacity);
        const arena = self.choices.allocator();
        const items = [_]Item{
            .{ .item = .{ .id = "allow", .label = "Allow Automatic Tasks", .description = "Run folder-open tasks" } },
            .{ .item = .{ .id = "disallow", .label = "Disallow Automatic Tasks", .description = "Do not run folder-open tasks" } },
        };
        const state = try self.allocator.create(ManageAutomatic);
        state.* = .{ .allocator = self.allocator, .service = self };
        try self.quick_input.showPick(&items, .{ .placeholder = "Manage Automatic Tasks", .no_results_label = "No options" }, ManageAutomatic.selected, state);
        _ = arena;
    }

    fn openUserTasksCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.openConfig(.user);
    }

    fn openWorkspaceTasksCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.openConfig(.workspace);
    }

    fn openConfig(self: *@This(), file: TaskConfigFile) !void {
        const open = self.host.open_tasks_config orelse return error.UnsupportedTask;
        open(self.host.context, file) catch |err| {
            self.logOutput(if (file == .workspace) "Task system: could not open workspace tasks\n" else "Task system: could not open user tasks\n");
            return err;
        };
    }

    /// Workspace-folder tasks plus the profile's user tasks. User tasks are
    /// parsed against the first folder so workspace variables still resolve;
    /// their source label is changed to User for the picker.
    fn loadConfiguredTasks(self: *@This(), a: Allocator, workspace: anytype) ![]const Value {
        var result: std.ArrayList(Value) = .empty;
        const configured = try self.getWorkspaceTasks(a);
        try result.appendSlice(a, configured);
        const path = self.host.user_tasks_path orelse return result.items;
        const bytes = std.Io.Dir.cwd().readFileAlloc(workspace.io, path, a, .unlimited) catch return result.items;
        const folders = workspace.context.getWorkspace().folders.items;
        if (folders.len == 0) return result.items;
        const folder: @import("../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = folders[0].resource, .name = folders[0].name };
        const parsed = task_configuration.parse(a, bytes, folder, &.{folder}) catch return result.items;
        for (parsed) |task| {
            if (task == .object) {
                if (task.object.getPtr("source")) |source| {
                    if (source.* == .object) try source.object.put(a, "label", .{ .string = "User" });
                }
            }
            try result.append(a, task);
        }
        return result.items;
    }

    fn runGroup(self: *@This(), group: []const u8) !void {
        const workspace = self.host.workspace orelse {
            self.logOutput("Task system: no workspace for task group\n");
            self.showTaskOutput();
            return;
        };
        _ = self.choices.reset(.retain_capacity);
        self.tasks = &.{};
        const arena = self.choices.allocator();
        const configured = try self.loadConfiguredTasks(arena, workspace);
        var items: std.ArrayList(Item) = .empty;
        var selected: std.ArrayList(Value) = .empty;
        var default_task: ?Value = null;
        var default_count: usize = 0;
        for (configured) |task| {
            const group_value = task_types.field(task, "group");
            const id = task_types.string(group_value, "_id") orelse continue;
            if (!std.mem.eql(u8, id, group)) continue;
            const normalized = try self.normalize(arena, task);
            const index = try std.fmt.allocPrint(arena, "{d}", .{selected.items.len});
            try items.append(arena, .{ .item = .{
                .id = index,
                .label = task_types.string(normalized, "name") orelse continue,
                .description = if (task_types.string(normalized, "detail")) |detail| detail else "",
            } });
            try selected.append(arena, normalized);
            if (task_types.field(group_value, "isDefault") == .bool and task_types.field(group_value, "isDefault").bool) {
                default_task = normalized;
                default_count += 1;
            }
        }
        self.tasks = selected.items;
        self.setTasksAvailable(selected.items.len > 0);
        if (default_task) |task| {
            if (default_count == 1) {
                self.rememberLastTask(task) catch {};
                return runTask(@ptrCast(self), task);
            }
            return self.quick_input.showPick(items.items, .{ .placeholder = if (std.mem.eql(u8, group, "build")) "Select the default build task" else "Select the default test task", .no_results_label = "No tasks found" }, run, self);
        }
        if (selected.items.len == 1) {
            self.rememberLastTask(selected.items[0]) catch {};
            return runTask(@ptrCast(self), selected.items[0]);
        }
        if (selected.items.len > 1) {
            return self.quick_input.showPick(items.items, .{ .placeholder = if (std.mem.eql(u8, group, "build")) "Select the build task to run" else "Select the test task to run", .no_results_label = "No tasks found" }, run, self);
        }
        self.logOutput(if (std.mem.eql(u8, group, "build")) "No build task found. Configure a build task.\n" else "No test task found. Configure a test task.\n");
        self.showTaskOutput();
    }

    fn rememberLastTask(self: *@This(), task: Value) !void {
        _ = self.last_arena.reset(.retain_capacity);
        const raw = try std.json.Stringify.valueAlloc(self.last_arena.allocator(), task, .{});
        self.last_task = try std.json.parseFromSliceLeaky(Value, self.last_arena.allocator(), raw, .{});
    }

    fn rerunCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.last_task == .null) return chooseType(context);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        if (task_types.Task.fromJson(a, self.last_task) catch null) |typed| {
            if (typed.run_options.reevaluate_on_rerun and typed.id != null) {
                if (try self.reloadTaskById(a, typed.id.?)) |fresh| {
                    self.rememberLastTask(fresh) catch {};
                    return runTask(context, fresh);
                }
            }
        }
        try runTask(context, self.last_task);
    }

    /// Re-resolves a configured task by id for `reevaluateOnRerun`.
    fn reloadTaskById(self: *@This(), a: Allocator, id: []const u8) !?Value {
        const workspace = self.host.workspace orelse return null;
        const configured = self.loadConfiguredTasks(a, workspace) catch return null;
        for (configured) |task| {
            const normalized = self.normalize(a, task) catch continue;
            if (task_types.string(normalized, "_id")) |candidate| if (std.mem.eql(u8, candidate, id)) return normalized;
        }
        return null;
    }

    fn rerunAllCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const arena = self.choices.allocator();
        _ = self.choices.reset(.retain_capacity);
        var running: std.ArrayList(*ActiveTask) = .empty;
        var it = self.active.valueIterator();
        while (it.next()) |active| try running.append(arena, active.*);
        for (running.items) |active| {
            active.restart_after_exit = true;
            self.terminateActiveInstance(active) catch {
                active.restart_after_exit = false;
            };
        }
    }

    fn terminateCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.pickActive(.terminate);
    }

    fn showTasksCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.pickActive(.show);
    }

    fn restartCommand(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.pickActive(.restart);
    }

    fn pickActive(self: *@This(), action: @TypeOf(self.active_action)) !void {
        if (self.active.count() == 0) {
            self.logOutput("No task is currently running\n");
            self.showTaskOutput();
            return;
        }
        _ = self.choices.reset(.retain_capacity);
        const arena = self.choices.allocator();
        self.active_action = action;
        var picks: std.ArrayList(*ActiveTask) = .empty;
        var items: std.ArrayList(Item) = .empty;
        var it = self.active.valueIterator();
        while (it.next()) |active| {
            const index = try std.fmt.allocPrint(arena, "{d}", .{picks.items.len});
            const typed = task_types.Task.fromJson(arena, active.*.task) catch null;
            const name = if (typed) |task| task.name else active.*.id;
            const label = try std.fmt.allocPrint(arena, "{s}", .{name});
            const description = try std.fmt.allocPrint(arena, "{s} (terminal {d})", .{ active.*.id, active.*.terminal.id });
            try items.append(arena, .{ .item = .{ .id = index, .label = label, .description = description } });
            try picks.append(arena, active.*);
        }
        self.active_picks = picks.items;
        try self.quick_input.showPick(items.items, .{ .placeholder = "Select a task", .no_results_label = "No running tasks" }, activeSelected, self);
    }

    fn activeSelected(context: *anyopaque, picker: *QuickPick) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const item = picker.selectedItem() orelse return;
        const index = std.fmt.parseInt(usize, item.id, 10) catch return;
        if (index >= self.active_picks.len) return;
        const active = self.active_picks[index];
        switch (self.active_action) {
            .terminate => try self.terminateActiveInstance(active),
            .show => {
                if (self.host.show_terminal) |show| try show(self.host.context, active.terminal.id, true);
            },
            .restart => {
                active.restart_after_exit = true;
                self.terminateActiveInstance(active) catch {
                    active.restart_after_exit = false;
                };
            },
        }
    }

    /// The extension host attaches itself while it is running. When it stops,
    /// configured workspace tasks remain available and contributed providers
    /// disappear with the host.
    pub fn attachExtensionHost(self: *@This(), extensions: []const manager.ExtensionDescription, hooks: ExtensionHooks) void {
        self.extensions = extensions;
        self.extension_hooks = hooks;
    }

    pub fn detachExtensionHost(self: *@This()) void {
        self.extension_hooks = null;
        self.extensions = &.{};
        const handles = self.allocator.dupe(usize, self.providers.keys()) catch return;
        defer self.allocator.free(handles);
        for (handles) |handle| {
            const entry = self.providers.fetchOrderedRemove(handle) orelse continue;
            self.allocator.free(entry.value.kind);
        }
        self.on_did_change_task_providers.fire({}) catch {};
    }

    fn activateType(self: *@This(), arena: Allocator, event: []const u8) !void {
        if (self.extension_hooks) |hooks| return hooks.activate(hooks.context, arena, event);
        if (self.host.activate) |activate| return activate(self.host.context, arena, event);
        // Configured workspace tasks do not need a Node host. There is no
        // provider to activate until the host attaches.
    }

    fn runExtensionTerminal(self: *@This(), arena: Allocator, task: Value) !?*TerminalInstance {
        const hooks = self.extension_hooks orelse return error.ExtensionHostUnavailable;
        return hooks.custom_execution_terminal(hooks.context, arena, task);
    }

    pub fn logOutput(self: *@This(), message: []const u8) void {
        if (self.host.output) |output| output.append("tasks", message) catch {};
    }

    pub fn showTaskOutput(self: *@This()) void {
        const output = self.host.output orelse return;
        _ = output.showChannel(@import("../../../services/output/common/output.zig").TASKS_OUTPUT_CHANNEL_ID, true) catch return;
    }

    fn registerSupportedExecutions(context: *anyopaque, custom: ?bool, shell: ?bool, process: ?bool) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.execution_context.register(custom, shell, process);
    }

    fn providerTaskMatches(kind: []const u8, task: Value) bool {
        const task_kind = task_types.string(task_types.field(task, "definition"), "type") orelse task_types.string(task, "type") orelse return true;
        return std.mem.eql(u8, task_kind, kind);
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
                const configured = try self.loadConfiguredTasks(arena, workspace);
                for (configured) |task| {
                    const kind = task_types.string(task_types.field(task, "definition"), "type") orelse continue;
                    if (requested_type) |requested| if (!std.mem.eql(u8, requested, kind)) continue;
                    try result.append(arena, try self.normalize(arena, task));
                }
            }
        }
        for (kinds.keys()) |kind| {
            const event = try std.fmt.allocPrint(arena, "onTaskType:{s}", .{kind});
            try self.activateType(arena, event);
            var types: std.json.ObjectMap = .empty;
            try types.put(arena, kind, .{ .bool = true });
            const handles = try arena.dupe(usize, self.providers.keys());
            for (handles) |handle| {
                if (self.host.window) |window| try window.io.checkCancel();
                const entry = self.providers.get(handle) orelse continue;
                if (!std.mem.eql(u8, entry.kind, kind)) continue;
                const provided = entry.provider.provide_tasks(entry.provider.context, arena, .{ .object = types }) catch {
                    self.logOutput("Task system: a task provider failed or timed out\n");
                    continue;
                };
                for (provided) |task| {
                    if (task != .object) continue;
                    if (!providerTaskMatches(entry.kind, task)) {
                        self.logOutput("Task system: a task provider returned a task of an unexpected type\n");
                        continue;
                    }
                    try result.append(arena, normalize(self, arena, task) catch continue);
                }
            }
        }
        self.setTasksAvailable(result.items.len > 0);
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
        if (task_types.string(value, "name") != null) {
            const normalized = try self.normalize(arena, value);
            if (task_types.field(normalized, "execution") == .null) {
                if (try self.resolveContributed(arena, normalized)) |resolved| return resolved;
            }
            return normalized;
        }
        const id = task_types.string(value, "id") orelse return error.InvalidTask;
        // A handle returned by fetchTasks is re-resolved from its provider
        // before execution, rather than running a stale cached command.
        const provided = try fetchTasks(self, arena, value);
        for (provided) |task| {
            if (task_types.string(task, "_id")) |task_id| if (std.mem.eql(u8, id, task_id)) return task;
        }
        return error.TaskNotFound;
    }

    /// Public run entry point. Tasks with `dependsOn` wait for their
    /// dependencies through task lifecycle events before the task itself is
    /// started, preserving upstream's parallel/sequence ordering.
    fn runTask(context: *anyopaque, value: Value) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (try self.beginInputResolution(value)) return;
        var inspect_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer inspect_arena.deinit();
        const a = inspect_arena.allocator();
        const task = self.normalize(a, value) catch return startTask(context, value);
        const typed_task = task_types.Task.fromJson(a, task) catch return startTask(context, value);
        const labels = typed_task.depends_on;
        if (labels.len == 0) {
            if (typed_task.execution == .none) return self.completeCompound(task);
            return startTask(context, value);
        }
        const pending = try self.allocator.create(PendingDependency);
        var committed = false;
        errdefer if (!committed) {
            pending.arena.deinit();
            self.allocator.destroy(pending);
        };
        pending.* = .{
            .owner = self,
            .arena = .init(self.allocator),
            .parent_json = undefined,
            .labels = undefined,
            .chain = undefined,
        };
        const pending_arena = pending.arena.allocator();
        pending.parent_json = try std.json.Stringify.valueAlloc(pending_arena, task, .{});
        const owned_labels = try pending_arena.alloc([]const u8, labels.len);
        for (labels, owned_labels) |label, *owned| owned.* = try pending_arena.dupe(u8, label);
        pending.labels = owned_labels;
        const parent_name = task_types.string(task, "name") orelse "";
        const chain = try pending_arena.alloc([]const u8, 1);
        chain[0] = try pending_arena.dupe(u8, parent_name);
        pending.chain = chain;
        pending.sequence = if (task_types.string(task, "dependsOrder")) |order| std.mem.eql(u8, order, "sequence") else false;
        try self.pending_dependencies.append(self.allocator, pending);
        pending.listener = try self.on_did_state_change.listenDisposable(pending, PendingDependency.onEvent);
        committed = true;
        pending.startNext() catch |err| {
            pending.dispose();
            return err;
        };
    }

    /// Resolves a configuring task through the provider that owns its
    /// definition. Mirrors `AbstractTaskService.tryResolveTask`.
    fn resolveContributed(self: *@This(), arena: Allocator, task: Value) !?Value {
        const definition = task_types.field(task, "definition");
        const kind = task_types.string(definition, "type") orelse return null;
        const handles = try arena.dupe(usize, self.providers.keys());
        for (handles) |handle| {
            const entry = self.providers.get(handle) orelse continue;
            if (!std.mem.eql(u8, entry.kind, kind)) continue;
            const resolve = entry.provider.resolve_task orelse continue;
            const resolved = (try resolve(entry.provider.context, arena, task)) orelse continue;
            const normalized = try self.normalize(arena, resolved);
            if (task_types.field(normalized, "execution") == .null) return null;
            return normalized;
        }
        return null;
    }

    /// Completes a compound task (dependsOn only) after its dependencies.
    /// It has no terminal, but still emits the lifecycle events consumers use.
    fn completeCompound(self: *@This(), task: Value) void {
        const id = task_types.string(task, "_id") orelse return;
        self.on_did_state_change.fire(.{ .kind = .start, .id = id, .task = task, .terminal_id = 0 }) catch {};
        self.on_did_state_change.fire(.{ .kind = .active, .id = id, .task = task, .terminal_id = 0 }) catch {};
        self.on_did_state_change.fire(.{ .kind = .end, .id = id, .task = task, .terminal_id = 0, .duration_ms = 0, .has_errors = false }) catch {};
    }

    fn taskInstanceCount(self: *const @This(), id: []const u8) usize {
        var count: usize = 0;
        var it = self.active.valueIterator();
        while (it.next()) |active| if (std.mem.eql(u8, active.*.id, id)) {
            count += 1;
        };
        return count;
    }

    fn getActiveTasks(context: *anyopaque, allocator: Allocator) ![]const Value {
        const self: *@This() = @ptrCast(@alignCast(context));
        // Only instances with a terminal enter the active map.
        const instances = try self.taskInstances(allocator, null);
        defer allocator.free(instances);
        const tasks = try allocator.alloc(Value, instances.len);
        for (instances, tasks) |instance, *task| task.* = instance.task;
        return tasks;
    }

    fn taskInstances(self: *const @This(), a: Allocator, id: ?[]const u8) ![]*ActiveTask {
        var list: std.ArrayList(*ActiveTask) = .empty;
        errdefer list.deinit(a);
        var it = self.active.valueIterator();
        while (it.next()) |active| {
            if (id) |filter| if (!std.mem.eql(u8, active.*.id, filter)) continue;
            try list.append(a, active.*);
        }
        support_sort.unstable(*ActiveTask, list.items, {}, struct {
            fn lessThan(_: void, lhs: *ActiveTask, rhs: *ActiveTask) bool {
                return lhs.sequence < rhs.sequence;
            }
        }.lessThan);
        return list.toOwnedSlice(a);
    }

    fn deinitProblemCollectors(self: *@This(), collectors: []StartStopProblemCollector) void {
        for (collectors) |*collector| collector.deinit();
        if (collectors.len > 0) self.allocator.free(collectors);
    }

    fn startTask(context: *anyopaque, value: Value) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var task = try self.normalize(a, value);
        self.tasks_initialized = true;
        self.rememberLastTask(task) catch {};
        self.rememberRecentTask(task);
        if (self.host.resolve_config != null) task = try self.replaceConfigVariables(a, task);
        const typed_task = task_types.Task.fromJson(a, task) catch return error.InvalidTask;
        const id = task_types.string(task, "_id").?;
        const instance_limit = typed_task.run_options.instance_limit orelse 1;
        if (self.taskInstanceCount(id) >= instance_limit) {
            const instances = try self.taskInstances(a, id);
            switch (typed_task.run_options.instance_policy) {
                .silent => return,
                .warn => {
                    self.logOutput("The instance limit for this task has been reached.\n");
                    return;
                },
                .terminate_newest => {
                    const running = instances[instances.len - 1];
                    return self.terminateAndRestart(running);
                },
                .terminate_oldest => {
                    const running = instances[0];
                    return self.terminateAndRestart(running);
                },
                .prompt => return self.promptInstanceTermination(typed_task.name, instances),
            }
        }
        self.saveEditorsBeforeRun() catch |err| {
            self.logOutput("Task system: editors could not be saved before running the task\n");
            return err;
        };
        const execution_id = try std.fmt.allocPrint(a, "{s}#{d}", .{ id, self.next_execution_id });
        const sequence = self.next_execution_id;
        self.next_execution_id += 1;
        try self.active.ensureUnusedCapacity(self.allocator, 1);
        const active = try self.allocator.create(ActiveTask);
        errdefer self.allocator.destroy(active);
        const collectors: []StartStopProblemCollector = if (self.host.marker_service) |service| try StartStopProblemCollector.collectorsForTask(self.allocator, service, task, self.extensions) else &.{};
        var collectors_owned = true;
        errdefer if (collectors_owned) self.deinitProblemCollectors(collectors);
        for (collectors) |*collector| if (self.host.is_resource_open) |is_open| {
            collector.resource_context = self.host.context;
            collector.resource_open = is_open;
        };
        const custom = typed_task.execution == .custom;
        if (custom) self.on_did_state_change.fire(.{ .kind = .custom_accepted, .id = id, .execution_id = execution_id, .task = task, .terminal_id = 0 }) catch {};
        errdefer if (custom) self.on_did_state_change.fire(.{ .kind = .end, .id = id, .execution_id = execution_id, .task = task, .terminal_id = 0 }) catch {};
        const launched = if (custom)
            try self.runExtensionTerminal(a, task)
        else if (self.host.reuse_terminal) |reuse| (try reuse(self.host.context, a, task)) orelse try self.host.run_terminal(self.host.context, a, task) else try self.host.run_terminal(self.host.context, a, task);
        const terminal = launched orelse {
            // The portable picker test supplies a recording launch boundary.
            self.logOutput("Task system: failed to launch terminal\n");
            self.showTaskOutput();
            self.allocator.destroy(active);
            self.deinitProblemCollectors(collectors);
            arena.deinit();
            return;
        };
        active.* = .{
            .owner = self,
            .id = id,
            .execution_id = execution_id,
            .sequence = sequence,
            .task = task,
            .arena = arena,
            .terminal = terminal,
            .group = typed_task.group.kind,
            .has_problem_matchers = typed_task.problem_matchers.len != 0,
            .problem_collectors = collectors,
            .custom = custom,
            .started_at_ms = self.nowMs(),
        };
        collectors_owned = false;
        errdefer active.destroy();
        if (typed_task.is_background) {
            for (active.problem_collectors) |*problem_collector| {
                if (problem_collector.matcher.background != null) {
                    problem_collector.state_context = active;
                    problem_collector.on_state_change = ActiveTask.onBackgroundState;
                }
            }
        }
        if (active.problem_collectors.len > 0) if (terminal.onLineData) |*event| {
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
        self.active.putAssumeCapacityNoClobber(execution_id, active);
        self.setRunning(true);
        active.fire(.start, null);
        active.fire(.active, null);
        active.fire(.changed, null);
        if (active.problem_collectors.len > 0) active.fire(.problem_matcher_started, null);
        if (terminal.taskProcessId() != null) active.signalProcessStarted();
    }

    fn extensionCallbackTaskComplete(context: *anyopaque, id: []const u8, result: ?i32) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        _ = result;
        // The extension-owned terminal's close event drives the actual task
        // end; this callback only validates that the execution is still live.
        if (self.taskInstanceCount(id) == 0 and !self.active.contains(id)) return error.TaskNotFound;
    }

    fn nowMs(self: *@This()) i64 {
        const window = self.host.window orelse return 0;
        return time_compat.milliTimestamp(window.io);
    }

    fn terminateActiveInstance(self: *@This(), active: *ActiveTask) !void {
        const terminate = self.host.terminate_terminal orelse return error.UnsupportedTask;
        active.terminated = true;
        terminate(self.host.context, active.terminal.id) catch |err| {
            active.terminated = false;
            return err;
        };
    }

    fn terminateTask(context: *anyopaque, task_id: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.active.get(task_id)) |active| return self.terminateActiveInstance(active);
        var chosen: ?*ActiveTask = null;
        var it = self.active.valueIterator();
        while (it.next()) |active| {
            if (!std.mem.eql(u8, active.*.id, task_id)) continue;
            if (chosen == null or active.*.sequence > chosen.?.sequence) chosen = active.*;
        }
        return self.terminateActiveInstance(chosen orelse return error.TaskNotFound);
    }

    fn createTaskId(context: *anyopaque, arena: Allocator, task: std.json.Value) ![]const u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        const typed = task_types.Task.fromJson(arena, task) catch return error.InvalidTask;
        if (typed.execution == .custom) {
            if (typed.id) |id| if (id.len != 0) return arena.dupe(u8, id);
        }
        const extension_id = typed.source.extension_id orelse return error.InvalidTask;
        const definition = typed.definition;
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

    pub fn getWorkspaceTasks(self: *@This(), a: Allocator) ![]const Value {
        const workspace = self.host.workspace orelse return &.{};
        self.tasks_initialized = true;
        return task_configuration.load(a, workspace.io, workspace.context);
    }

    fn saveEditorsBeforeRun(self: *@This()) !void {
        if (self.host.resolve_config) |resolve| {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const value = resolve(self.host.context, arena.allocator(), "task.saveBeforeRun") catch null;
            if (value) |text| if (std.mem.eql(u8, text, "never")) return;
        }
        const save = self.host.save_all orelse return;
        try save(self.host.context);
    }

    fn quickOpenSkipEnabled(self: *@This()) bool {
        const resolve = self.host.resolve_config orelse return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const value = resolve(self.host.context, arena.allocator(), "task.quickOpen.skip") catch return false;
        return if (value) |text| std.mem.eql(u8, text, "true") else false;
    }

    fn quickOpenDetailEnabled(self: *@This()) bool {
        const resolve = self.host.resolve_config orelse return true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const value = resolve(self.host.context, arena.allocator(), "task.quickOpen.detail") catch return true;
        return if (value) |text| !std.mem.eql(u8, text, "false") else true;
    }

    fn autoDetectEnabled(self: *@This()) bool {
        const resolve = self.host.resolve_config orelse return true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const value = resolve(self.host.context, arena.allocator(), "task.autoDetect") catch return true;
        return if (value) |text| !std.mem.eql(u8, text, "off") else true;
    }

    fn recentHistoryLimit(self: *@This()) usize {
        const resolve = self.host.resolve_config orelse return 30;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const value = resolve(self.host.context, arena.allocator(), "task.quickOpen.history") catch return 30;
        const text = value orelse return 30;
        return @min(@max(std.fmt.parseInt(usize, text, 10) catch 30, 1), 100);
    }

    fn rememberRecentTask(self: *@This(), task: Value) void {
        const id = task_types.string(task, "_id") orelse return;
        var fresh = std.heap.ArenaAllocator.init(self.allocator);
        errdefer fresh.deinit();
        const a = fresh.allocator();
        const cloned = cloneValue(a, task) catch {
            fresh.deinit();
            return;
        };
        var next: std.ArrayList(Value) = .empty;
        next.append(a, cloned) catch {
            fresh.deinit();
            return;
        };
        const limit = self.recentHistoryLimit();
        var seen: usize = 1;
        for (self.recent_tasks.items) |previous| {
            if (seen >= limit) break;
            if (task_types.string(previous, "_id")) |previous_id| if (std.mem.eql(u8, previous_id, id)) continue;
            next.append(a, cloneValue(a, previous) catch continue) catch continue;
            seen += 1;
        }
        const old = self.recent_arena;
        self.recent_arena = fresh;
        old.deinit();
        self.recent_tasks.clearRetainingCapacity();
        self.recent_tasks.appendSlice(self.allocator, next.items) catch {
            // Keep the in-memory list consistent even if the metadata append fails.
            self.recent_arena.deinit();
            self.recent_arena = .init(self.allocator);
            return;
        };
        if (self.host.recent_tasks_store) |store| store(self.host.context, self.recent_tasks.items) catch {};
    }

    pub fn loadRecentTasks(self: *@This()) void {
        const get = self.host.recent_tasks_get orelse return;
        const a = self.recent_arena.allocator();
        const loaded = (get(self.host.context, a) catch return) orelse return;
        self.recent_tasks.clearRetainingCapacity();
        for (loaded) |task| if (task == .object) self.recent_tasks.append(self.allocator, task) catch break;
    }

    fn collectRecentTasks(self: *AbstractTaskService) !void {
        const arena = self.choices.allocator();
        var items: std.ArrayList(Item) = .empty;
        var selected: std.ArrayList(Value) = .empty;
        for (self.recent_tasks.items) |task| {
            const typed = task_types.Task.fromJson(arena, task) catch continue;
            if (typed.hide) continue;
            const index = try std.fmt.allocPrint(arena, "{d}", .{selected.items.len});
            try items.append(arena, .{ .item = .{ .id = index, .label = typed.name, .description = "recent" } });
            try selected.append(arena, task);
        }
        self.tasks = selected.items;
        try self.quick_input.showPick(items.items, .{ .placeholder = "Select a task to run", .no_results_label = "No recent tasks" }, run, self);
    }

    fn terminateAndRestart(self: *@This(), running: *ActiveTask) !void {
        const terminate = self.host.terminate_terminal orelse return error.UnsupportedTask;
        running.restart_after_exit = true;
        terminate(self.host.context, running.terminal.id) catch |err| {
            running.restart_after_exit = false;
            return err;
        };
    }

    fn promptInstanceTermination(self: *@This(), name: []const u8, instances: []*ActiveTask) !void {
        _ = self.choices.reset(.retain_capacity);
        const arena = self.choices.allocator();
        var items: std.ArrayList(Item) = .empty;
        for (instances, 0..) |running, index| {
            try items.append(arena, .{ .item = .{
                .id = try std.fmt.allocPrint(arena, "{d}", .{index}),
                .label = name,
                .description = try std.fmt.allocPrint(arena, "terminal {d} (#{d})", .{ running.terminal.id, running.sequence }),
            } });
        }
        const picks = try arena.dupe(*ActiveTask, instances);
        self.active_picks = picks;
        try self.quick_input.showPick(items.items, .{ .placeholder = "Select an instance to terminate", .no_results_label = "No instance is currently running" }, promptInstanceSelected, self);
    }

    fn promptInstanceSelected(context: *anyopaque, picker: *QuickPick) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const item = picker.selectedItem() orelse return;
        const index = std.fmt.parseInt(usize, item.id, 10) catch return;
        if (index >= self.active_picks.len) return;
        return self.terminateAndRestart(self.active_picks[index]);
    }

    /// `workbench.action.tasks.runTask` accepts the upstream string label or
    /// `{ type, task }` object argument from extension commands.
    fn runTaskArgument(context: *anyopaque, argument: platform_commands.CommandArgument) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const value = argument.as(std.json.Value) orelse return error.InvalidArgument;
        const selected = if (value.* == .array and value.array.items.len > 0) value.array.items[0] else return error.InvalidArgument;
        var type_filter: ?[]const u8 = null;
        var label: ?[]const u8 = null;
        if (selected == .string) {
            label = selected.string;
        } else if (selected == .object) {
            type_filter = task_types.string(selected, "type");
            label = task_types.string(selected, "task");
        }
        if (label == null) return error.InvalidArgument;
        const workspace = self.host.workspace orelse return error.TaskNotFound;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const configured = try self.loadConfiguredTasks(a, workspace);
        for (configured) |configured_task| {
            const typed = task_types.Task.fromJson(a, configured_task) catch continue;
            if (!std.mem.eql(u8, typed.name, label.?)) continue;
            if (type_filter) |kind| {
                const task_kind = task_types.string(typed.definition, "type") orelse "";
                if (!std.mem.eql(u8, task_kind, kind)) continue;
            }
            return runTask(self, configured_task);
        }
        self.logOutput("Task system: the requested task could not be found\n");
        self.showTaskOutput();
        return error.TaskNotFound;
    }

    fn chooseType(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        // Quick access keeps the new picker visible when an accepted command
        // opens it from inside the command palette's accept callback.
        try self.openTypePicker();
    }

    fn runDeferredChooseType(context: *anyopaque, _: i64, _: bool) bool {
        const self: *AbstractTaskService = @ptrCast(@alignCast(context));
        if (!self.choose_pending) return false;
        if (self.host.is_quick_input_visible) |is_visible| {
            if (is_visible(self.host.context)) {
                // Leave a render turn for the command palette to finish
                // closing; reposting immediately can starve the frame loop.
                self.choose_task.schedule(@import("../../../../base/common/timeCompat.zig").milliTimestamp(self.host.window.?.io) + 50);
                return true;
            }
        }
        self.choose_pending = false;
        self.openTypePicker() catch {
            self.logOutput("Task system: could not open the task picker\n");
        };
        return true;
    }

    fn openTypePicker(self: *@This()) !void {
        self.cancelPending();
        _ = self.choices.reset(.retain_capacity);
        self.tasks = &.{};
        const arena = self.choices.allocator();
        if (self.quickOpenSkipEnabled() and self.extensions.len == 0) if (self.host.workspace) |workspace| {
            const configured = self.loadConfiguredTasks(arena, workspace) catch &.{};
            var only: ?Value = null;
            for (configured) |task| {
                const typed = task_types.Task.fromJson(arena, task) catch continue;
                if (typed.hide) continue;
                if (only != null) {
                    only = null;
                    break;
                }
                only = task;
            }
            if (only) |task| return runTask(@ptrCast(self), task);
        };
        var items: std.ArrayList(Item) = .empty;
        if (self.autoDetectEnabled()) for (self.extensions) |extension| {
            for (definitions(extension) orelse continue) |definition| {
                const kind = string(definition, "type") orelse continue;
                try items.append(arena, .{ .item = .{ .id = kind, .label = kind } });
            }
        };
        if (self.recent_tasks.items.len > 0) {
            try items.append(arena, .{ .item = .{ .id = recent_tasks_type, .label = "Recent tasks" } });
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
        if (std.mem.eql(u8, kind, recent_tasks_type)) return self.collectRecentTasks();
        if (std.mem.eql(u8, kind, workspace_tasks_type)) {
            const workspace = self.host.workspace orelse return error.TaskNotFound;
            const configured = try self.loadConfiguredTasks(arena, workspace);
            var items: std.ArrayList(Item) = .empty;
            var selected: std.ArrayList(Value) = .empty;
            for (configured) |task| {
                const typed = task_types.Task.fromJson(arena, task) catch continue;
                if (typed.hide) continue;
                const index = try std.fmt.allocPrint(arena, "{d}", .{selected.items.len});
                try items.append(arena, .{ .item = .{ .id = index, .label = typed.name, .description = if (self.quickOpenDetailEnabled()) typed.detail orelse "Workspace" else "" } });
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
        try self.activateType(arena, event);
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
            const results = entry.provider.provide_tasks(entry.provider.context, arena, .{ .object = types }) catch {
                self.logOutput("Task system: a task provider failed or timed out\n");
                continue;
            };
            for (results) |task| {
                if (!providerTaskMatches(entry.kind, task)) {
                    self.logOutput("Task system: a task provider returned a task of an unexpected type\n");
                    continue;
                }
                const typed = task_types.Task.fromJson(arena, task) catch continue;
                if (typed.execution == .none) continue;
                const id = try std.fmt.allocPrint(arena, "{d}", .{tasks.items.len});
                try items.append(arena, .{ .item = .{ .id = id, .label = typed.name, .description = if (self.quickOpenDetailEnabled()) typed.detail orelse "" else "" } });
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
        runTask(self, self.tasks[index]) catch |err| {
            std.log.scoped(.tasks).warn("run selected task failed: {s}", .{@errorName(err)});
            self.logOutput("Task system: failed to run the selected task\n");
            return err;
        };
    }

    fn string(value: std.json.Value, key: []const u8) ?[]const u8 {
        if (value != .object) return null;
        const found = value.object.get(key) orelse return null;
        return if (found == .string) found.string else null;
    }
};
